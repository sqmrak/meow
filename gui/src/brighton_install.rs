use std::ffi::OsString;
use std::fs::File;
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Ipa,
    Deb,
}

pub struct Package {
    pub path: PathBuf,
    pub kind: Kind,
}

impl Package {
    pub fn kind(path: &Path) -> Option<Kind> {
        let extension = path.extension()?.to_str()?;
        if extension.eq_ignore_ascii_case("ipa") {
            Some(Kind::Ipa)
        } else if extension.eq_ignore_ascii_case("deb") {
            Some(Kind::Deb)
        } else {
            None
        }
    }

    pub fn open(path: &Path) -> Result<Self, String> {
        let kind = Self::kind(path).ok_or("Select an IPA or DEB package.")?;
        let path = path
            .canonicalize()
            .map_err(|error| format!("{}: {error}", path.display()))?;
        let info = path
            .metadata()
            .map_err(|error| format!("{}: {error}", path.display()))?;
        if !info.is_file() || info.len() == 0 || info.len() > (2 << 30) {
            return Err("The package must be a regular file between 1 byte and 2 GiB.".into());
        }
        Ok(Self { path, kind })
    }

    pub fn name(&self) -> String {
        self.path
            .file_name()
            .unwrap_or(self.path.as_os_str())
            .to_string_lossy()
            .into_owned()
    }
}

pub fn ssh_args(port: u16, known_hosts: &Path) -> Vec<OsString> {
    let null = if cfg!(windows) { "NUL" } else { "/dev/null" };
    let mut args: Vec<OsString> = [
        "-F",
        null,
        "-e",
        "none",
        "-o",
        "StrictHostKeyChecking=accept-new",
        "-o",
        "HostKeyAlias=meow-brighton-ios6",
        "-o",
        &format!("GlobalKnownHostsFile={null}"),
        "-o",
        "HostKeyAlgorithms=+ssh-rsa",
        "-o",
        "PubkeyAuthentication=no",
        "-o",
        "ConnectTimeout=5",
        "-o",
        "PasswordAuthentication=yes",
        "-o",
        "KbdInteractiveAuthentication=no",
        "-o",
    ]
    .into_iter()
    .map(OsString::from)
    .collect();
    let mut hosts = OsString::from("UserKnownHostsFile=");
    hosts.push(known_hosts);
    args.extend([
        hosts,
        "-p".into(),
        port.to_string().into(),
        "root@127.0.0.1".into(),
    ]);
    args
}

pub fn install_live(
    package: &Package,
    port: u16,
    known_hosts: &Path,
    executable: &Path,
    status: impl Fn(&'static str) + Sync,
) -> Result<(), String> {
    let file = File::open(&package.path)
        .map_err(|error| format!("{}: {error}", package.path.display()))?;
    let size = file.metadata().map_err(|error| error.to_string())?.len();
    if size == 0 || size > (2 << 30) {
        return Err("The package size changed before transfer.".into());
    }
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|error| error.to_string())?;
    let dir = format!(
        "/var/root/.meow-package-{}-{}",
        std::process::id(),
        stamp.as_nanos()
    );
    let operation = match package.kind {
        Kind::Ipa => "install-ipa",
        Kind::Deb => "install-deb",
    };
    // the guest shell receives only generated identifiers, the byte count and a fixed operation
    let command = format!(
        "set -e; export PATH=/usr/bin:/bin:/usr/sbin:/sbin; umask 077; \
         test -x /usr/libexec/brighton_ctl || {{ echo 'The guest has no brighton_ctl' >&2; exit 1; }}; \
         attempts=0; while [ -x /usr/libexec/brighton-cydia/bootstrap ] && [ ! -f /var/lib/brighton/cydia-ready ]; do \
         attempts=$((attempts + 1)); [ \"$attempts\" -lt 180 ] || {{ echo 'Cydia is still preparing the guest; see /var/log/brighton-cydia.log' >&2; exit 1; }}; sleep 1; done; \
         mkdir '{dir}'; trap 'rm -f {dir}/package; rmdir {dir}' 0; \
         printf 'meow-upload\\n'; cat > '{dir}/package'; \
         set -- $(ls -ln '{dir}/package'); [ \"${{5:-0}}\" -eq {size} ] || {{ echo 'Incomplete package upload' >&2; exit 1; }}; \
         printf 'meow-install\\n'; \
         /usr/libexec/brighton_ctl {operation} '{dir}/package'"
    );
    let mut ssh = Command::new("ssh");
    #[cfg(windows)]
    super::windows_background(&mut ssh);
    let mut child = ssh
        .args([
            "-T",
            "-o",
            "NumberOfPasswordPrompts=1",
            "-o",
            "ServerAliveInterval=10",
            "-o",
            "ServerAliveCountMax=3",
        ])
        .args(ssh_args(port, known_hosts))
        .arg(command)
        .env(super::ASKPASS, "1")
        .env("SSH_ASKPASS", executable)
        .env("SSH_ASKPASS_REQUIRE", "force")
        .env("LC_ALL", "C")
        .stdin(file)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|error| format!("Brighton package SSH: {error}"))?;
    let stdout = child.stdout.take().expect("piped stdout");
    let stderr = child.stderr.take().expect("piped stderr");
    let (result, stdout, stderr) = std::thread::scope(|scope| {
        let output = scope.spawn(|| {
            let mut reader = BufReader::new(stdout);
            for (marker, phase) in [
                (b"meow-upload\n".as_slice(), "Uploading package…"),
                (b"meow-install\n".as_slice(), "Installing package…"),
            ] {
                let mut line = Vec::new();
                (&mut reader).take(64).read_until(b'\n', &mut line)?;
                if line != marker {
                    return capture(line.as_slice().chain(reader));
                }
                status(phase);
            }
            capture(reader)
        });
        let errors = scope.spawn(|| capture(stderr));
        (
            wait_for_install(&mut child),
            output.join().expect("SSH output reader"),
            errors.join().expect("SSH error reader"),
        )
    });
    let result = result.map_err(|error| error.to_string())?;
    let stdout = stdout.map_err(|error| error.to_string())?;
    let stderr = stderr.map_err(|error| error.to_string())?;
    if result.success() {
        Ok(())
    } else {
        Err(format!(
            "Guest installation failed ({result})\n{stdout}{stderr}"
        ))
    }
}

fn wait_for_install(child: &mut Child) -> std::io::Result<ExitStatus> {
    let deadline = Instant::now() + Duration::from_secs(45 * 60);
    loop {
        if let Some(status) = child.try_wait()? {
            return Ok(status);
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            if let Err(error) = child.kill() {
                if let Some(status) = child.try_wait()? {
                    return Ok(status);
                }
                return Err(error);
            }
            child.wait()?;
            return Err(std::io::Error::new(std::io::ErrorKind::TimedOut, "Brighton package SSH timed out"));
        }
        std::thread::park_timeout(remaining.min(Duration::from_millis(100)));
    }
}

fn capture(mut input: impl Read) -> std::io::Result<String> {
    let mut bytes = Vec::new();
    (&mut input).take(16 << 10).read_to_end(&mut bytes)?;
    std::io::copy(&mut input, &mut std::io::sink())?;
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}
