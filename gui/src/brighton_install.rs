use std::ffi::OsString;
use std::fs::File;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Stdio};
use std::time::{Duration, Instant};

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

fn upload_command(kind: Kind, sizes: &[u64]) -> String {
    // Only generated arguments go to the guest shell. Keep the script in
    // the GUI so existing disks can use it with their original brighton_ctl.
    let script = include_str!("brighton_install.sh").replace("\r\n", "\n").replace('\'', "'\\''");
    let kind = if kind == Kind::Deb { "deb" } else { "ipa" };
    let sizes = sizes.iter().map(u64::to_string).collect::<Vec<_>>().join(" ");
    format!("exec /bin/bash -c '{script}' meow {kind} {sizes}")
}

fn upload(files: Vec<(impl Read, u64)>, mut input: impl Write) -> io::Result<()> {
    for (file, size) in files {
        if io::copy(&mut file.take(size), &mut input)? != size {
            return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "Incomplete package upload"));
        }
    }
    Ok(())
}

pub fn unmet_dependencies(details: &str) -> Vec<&str> {
    let mut missing = Vec::new();
    for line in details.lines() {
        // dpkg also reports versioned dependencies and alternatives here.
        if let Some((_, requirement)) = line.split_once(" depends on ") {
            if let Some(name) = requirement.strip_suffix("; however:") {
                if !missing.contains(&name) {
                    missing.push(name);
                }
            }
        }
    }
    missing
}

pub fn install_live(
    packages: &[Package],
    port: u16,
    known_hosts: &Path,
    executable: &Path,
    status: impl Fn(&'static str) + Sync,
) -> Result<(), String> {
    let kind = packages.first().ok_or("No packages selected.")?.kind;
    if (kind == Kind::Ipa && packages.len() != 1) || packages.iter().any(|p| p.kind != kind) {
        return Err("Select one IPA or a group of DEB files.".into());
    }
    let mut files = Vec::with_capacity(packages.len());
    for package in packages {
        let file = File::open(&package.path)
            .map_err(|error| format!("{}: {error}", package.path.display()))?;
        let info = file.metadata().map_err(|error| error.to_string())?;
        if !info.is_file() || info.len() == 0 || info.len() > (2 << 30) {
            return Err("The package size changed before transfer.".into());
        }
        files.push((file, info.len()));
    }
    let sizes: Vec<_> = files.iter().map(|(_, size)| *size).collect();
    let command = upload_command(kind, &sizes);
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
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|error| format!("Brighton package SSH: {error}"))?;
    let stdin = child.stdin.take().expect("piped stdin");
    let stdout = child.stdout.take().expect("piped stdout");
    let stderr = child.stderr.take().expect("piped stderr");
    let (result, sent, stdout, stderr) = std::thread::scope(|scope| {
        let writer = scope.spawn(move || upload(files, stdin));
        let output = scope.spawn(|| {
            let mut reader = BufReader::new(stdout);
            for (marker, phase) in [
                (b"meow-upload\n".as_slice(), "Uploading package…"),
                (b"meow-check\n".as_slice(), "Checking dependencies…"),
                (b"meow-install\n".as_slice(), "Installing package…"),
            ] {
                if kind == Kind::Ipa && marker == b"meow-check\n" {
                    continue;
                }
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
            writer.join().expect("SSH upload writer"),
            output.join().expect("SSH output reader"),
            errors.join().expect("SSH error reader"),
        )
    });
    let result = result.map_err(|error| error.to_string())?;
    let stdout = stdout.map_err(|error| error.to_string())?;
    let stderr = stderr.map_err(|error| error.to_string())?;
    if result.success() {
        sent.map_err(|error| format!("Brighton upload: {error}"))
    } else {
        Err(format!(
            "Guest installation failed ({result})\n{stderr}{stdout}"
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn upload_respects_file_boundaries_and_detects_truncation() {
        let mut bytes = Vec::new();
        upload(vec![(&b"abcXYZ"[..], 3), (&b"\0\xff"[..], 2)], &mut bytes).unwrap();
        assert_eq!(bytes, b"abc\0\xff");
        let error = upload(vec![(&b"a"[..], 2)], io::sink()).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::UnexpectedEof);
    }

    #[test]
    fn command_has_only_generated_arguments_and_unix_line_endings() {
        let cmd = upload_command(Kind::Deb, &[65536, 23, 2 << 30]);
        assert!(cmd.ends_with("' meow deb 65536 23 2147483648"));
        assert!(!cmd.contains('\r'));
        assert!(upload_command(Kind::Ipa, &[123]).ends_with("' meow ipa 123"));
    }

    #[test]
    fn reports_unique_dependencies_with_versions_and_alternatives() {
        let details = "dpkg: dependency problems prevent configuration of app:\n\
            app depends on library (>= 1.0); however:\r\n\
            Package library is not installed.\r\n\
            app depends on a | b; however:\n\
            other depends on library (>= 1.0); however:\n";
        assert_eq!(unmet_dependencies(details), ["library (>= 1.0)", "a | b"]);
        assert!(unmet_dependencies("dpkg: invalid format").is_empty());
    }
}
