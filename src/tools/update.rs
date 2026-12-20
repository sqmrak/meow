use std::fs;
use std::path::{Path, PathBuf};

pub const REPO: &str = "sqmrak/meow";

#[derive(Debug)]
pub struct Spec {
    pub check: bool,
    pub force: bool,
    pub version: Option<String>,
    pub to: Option<PathBuf>,
}

pub fn parse_args(args: &[String]) -> Result<Spec, String> {
    let mut spec = Spec { check: false, force: false, version: None, to: None };
    let mut i = 0;
    let take = |i: &mut usize, flag: &str| -> Result<String, String> {
        *i += 1;
        args.get(*i).cloned().ok_or_else(|| format!("update: {} needs a value", flag))
    };
    while i < args.len() {
        match args[i].as_str() {
            "--check" => spec.check = true,
            "--force" => spec.force = true,
            "--version" => spec.version = Some(take(&mut i, "--version")?),
            "--to" => spec.to = Some(PathBuf::from(take(&mut i, "--to")?)),
            other => return Err(format!("update: unknown argument {}", other)),
        }
        i += 1;
    }
    if let Some(version) = &spec.version {
        validate_tag(version)?;
    }
    Ok(spec)
}

// the asset suffix a release carries for one `os/arch` pair
pub fn asset_suffix(platform: &str) -> Result<&'static str, String> {
    let (os, arch) = platform.split_once('/').ok_or_else(|| format!("bad platform {:?}", platform))?;
    match (os, arch) {
        ("linux", "x86_64") => Ok("linux-x86_64.tar.gz"),
        ("linux", "aarch64") => Ok("linux-aarch64.tar.gz"),
        ("windows", "x86_64") => Ok("windows-x86_64.zip"),
        ("macos", "x86_64") => Ok("macos-x86_64.tar.gz"),
        ("macos", "aarch64") => Ok("macos-aarch64.tar.gz"),
        _ => Err(format!("there is no prebuilt binary for {}/{}", os, arch)),
    }
}

fn platform() -> String {
    format!("{}/{}", std::env::consts::OS, std::env::consts::ARCH)
}

fn validate_tag(tag: &str) -> Result<(), String> {
    let v = tag.strip_prefix('v').unwrap_or(tag);
    let version = v.strip_suffix("-stable").unwrap_or(v);
    if version.is_empty() || version.split('.').any(|part| {
        !part.bytes().all(|b| b.is_ascii_digit()) || part.parse::<u64>().is_err()
    }) {
        return Err(format!("invalid release version {:?}", tag));
    }
    Ok(())
}

fn newer(latest: &str, current: &str) -> bool {
    fn numbers(tag: &str) -> Vec<u64> {
        tag.trim_start_matches('v').trim_end_matches("-stable")
            .split('.').map(|part| part.parse().unwrap_or(0)).collect()
    }
    let (mut a, mut b) = (numbers(latest), numbers(current));
    a.resize(a.len().max(b.len()), 0);
    b.resize(a.len(), 0);
    a > b
}

// the hash for one file in a SHA256SUMS body, `sha256sum` writes "<hex>  <name>"
pub fn hash_for(sums: &str, name: &str) -> Option<String> {
    for line in sums.lines() {
        let mut parts = line.split_whitespace();
        let (Some(hash), Some(file)) = (parts.next(), parts.next()) else { continue };
        let file = file.trim_start_matches('*').trim_start_matches("./");
        if file == name && hash.len() == 64 && hash.chars().all(|c| c.is_ascii_hexdigit()) {
            return Some(hash.to_ascii_lowercase());
        }
    }
    None
}

fn curl(args: &[&str]) -> Result<Vec<u8>, String> {
    let output = std::process::Command::new("curl")
        .args(["-q", "-fsSL", "--proto", "=https", "--retry", "2"])
        .args(args).output().map_err(|e| format!("curl: {}", e))?;
    if !output.status.success() {
        return Err(format!("curl: {}", String::from_utf8_lossy(&output.stderr).trim()));
    }
    Ok(output.stdout)
}

fn latest_tag() -> Result<String, String> {
    let url = format!("https://github.com/{}/releases/latest", REPO);
    let null = if cfg!(windows) { "NUL" } else { "/dev/null" };
    let bytes = curl(&["-o", null, "-w", "%{url_effective}", &url])?;
    let location = String::from_utf8_lossy(&bytes);
    let tag = location.strip_prefix(&format!("https://github.com/{}/releases/tag/", REPO))
        .ok_or("no published meow release found")?;
    validate_tag(tag)?;
    Ok(tag.to_string())
}

fn install(archive: &[u8], member: &str, target: &Path) -> Result<(), String> {
    let parent = target.parent().ok_or("invalid update destination")?;
    let stage = parent.join(format!(".meow-update-{}", std::process::id()));
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(&stage).map_err(|e| format!("{}: {}", stage.display(), e))?;
    let result = (|| -> Result<(), String> {
        let path = stage.join("archive");
        fs::write(&path, archive).map_err(|e| e.to_string())?;
        let output = std::process::Command::new("tar")
            .arg("-xOf").arg(path).arg(member).output().map_err(|e| format!("tar: {}", e))?;
        if !output.status.success() || output.stdout.is_empty() {
            return Err(format!("cannot extract {}: {}", member, String::from_utf8_lossy(&output.stderr)));
        }
        let fresh = stage.join("meow");
        fs::write(&fresh, output.stdout).map_err(|e| e.to_string())?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&fresh, fs::Permissions::from_mode(0o755)).map_err(|e| e.to_string())?;
        }
        fs::rename(fresh, target).map_err(|e| format!("{}: {}", target.display(), e))
    })();
    fs::remove_dir_all(&stage).map_err(|e| format!("{}: {}", stage.display(), e))?;
    result
}

pub fn run(spec: &Spec) -> Result<(), String> {
    let suffix = asset_suffix(&platform())?;
    let tag = match &spec.version {
        Some(v) => format!("v{}", v.trim_start_matches('v')),
        None => latest_tag()?,
    };
    let current = crate::VERSION;
    if !spec.force && !newer(&tag, current) {
        println!("meow v{} is up to date (selected {})", current, tag);
        return Ok(());
    }
    if spec.check {
        println!("meow v{} -> {}", current, tag);
        return Ok(());
    }
    let base = format!("https://github.com/{}/releases/download/{}", REPO, tag);
    let asset = format!("meow-{}-{}", tag, suffix);
    let sums = curl(&[&format!("{}/SHA256SUMS", base)])?;
    let expected = hash_for(&String::from_utf8_lossy(&sums), &asset)
        .ok_or_else(|| format!("{} is missing from SHA256SUMS", asset))?;
    let archive = curl(&[&format!("{}/{}", base, asset)])?;
    if crate::sha::sha256_hex(&archive) != expected {
        return Err(format!("checksum mismatch for {}", asset));
    }
    let mut target = match &spec.to {
        Some(path) => path.clone(),
        None => std::env::current_exe().map_err(|e| e.to_string())?,
    };
    if cfg!(windows) && spec.to.is_none() {
        target.set_file_name("meow-new.exe");
        if target.exists() {
            return Err(format!("{} already exists", target.display()));
        }
    }
    let dir = asset.trim_end_matches(".tar.gz").trim_end_matches(".zip");
    let member = format!("{}/meow{}", dir, std::env::consts::EXE_SUFFIX);
    install(&archive, &member, &target)?;
    println!("wrote {} ({})", target.display(), tag);
    if cfg!(windows) && spec.to.is_none() {
        println!("close meow and replace meow.exe with meow-new.exe");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn assets_follow_the_release_names() {
        assert_eq!(asset_suffix("linux/x86_64").unwrap(), "linux-x86_64.tar.gz");
        assert_eq!(asset_suffix("linux/aarch64").unwrap(), "linux-aarch64.tar.gz");
        assert_eq!(asset_suffix("windows/x86_64").unwrap(), "windows-x86_64.zip");
        assert_eq!(asset_suffix("macos/aarch64").unwrap(), "macos-aarch64.tar.gz");
        assert!(asset_suffix("linux/riscv64").is_err());
        assert!(asset_suffix("linux").is_err());
    }

    #[test]
    fn versions_compare_by_number() {
        assert!(newer("v3.0.2-stable", "3.0.1-stable"));
        assert!(!newer("v3.0.1", "3.0.1"));
        assert!(newer("v3.1", "3.0.9"));
        assert!(newer("v10.0.0", "9.9.9"));
        assert!(!newer("v3.0.1", "v3.0.10"));
    }

    #[test]
    fn sums_pick_the_named_file() {
        let sums = "1111111111111111111111111111111111111111111111111111111111111111  meow-v3.0.2-linux-aarch64.tar.gz\n\
                    2222222222222222222222222222222222222222222222222222222222222222 *meow-v3.0.2-linux-x86_64.tar.gz\n";
        assert_eq!(
            hash_for(sums, "meow-v3.0.2-linux-x86_64.tar.gz").unwrap(),
            "2".repeat(64)
        );
        assert!(hash_for(sums, "meow-v3.0.2-windows-x86_64.zip").is_none());
        assert!(hash_for("not a checksum", "x").is_none());
    }

    #[test]
    fn arguments_are_checked() {
        let a = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let spec = parse_args(&a(&["--check", "--version", "v3.0.2", "--to", "/tmp/x"])).unwrap();
        assert!(spec.check);
        assert_eq!(spec.version.as_deref(), Some("v3.0.2"));
        assert!(parse_args(&a(&["--version"])).is_err());
        assert!(parse_args(&a(&["--nope"])).is_err());
        assert!(parse_args(&a(&["--version", "../x"])).is_err());
    }
}
