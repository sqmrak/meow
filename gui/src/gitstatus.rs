//! reads Git status on a worker thread for the navigator
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::process::Command;

const MAX_ENTRIES: usize = 50_000;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mark {
    Modified,
    Added,
    Untracked,
    Deleted,
    Conflict,
}

impl Mark {
    pub fn letter(self) -> &'static str {
        match self {
            Mark::Modified => "M",
            Mark::Added => "A",
            Mark::Untracked => "U",
            Mark::Deleted => "D",
            Mark::Conflict => "!",
        }
    }
}

// absolute paths, so a lookup does not depend on where the project sits in the repository
#[derive(Default, Debug, PartialEq, Eq)]
pub struct Status {
    files: HashMap<PathBuf, Mark>,
    // folders git reports as one untracked entry, every file below is untracked
    untracked: HashSet<PathBuf>,
    // folders with a change somewhere below
    dirty_dirs: HashSet<PathBuf>,
}

impl Status {
    pub fn file(&self, path: &Path) -> Option<Mark> {
        if let Some(mark) = self.files.get(path) {
            return Some(*mark);
        }
        path.ancestors().skip(1).any(|a| self.untracked.contains(a)).then_some(Mark::Untracked)
    }

    pub fn dir_changed(&self, path: &Path) -> bool {
        self.dirty_dirs.contains(path) || self.untracked.contains(path) || path.ancestors().skip(1).any(|a| self.untracked.contains(a))
    }

    pub fn is_empty(&self) -> bool {
        self.files.is_empty() && self.untracked.is_empty()
    }
}

fn mark_of(x: u8, y: u8) -> Mark {
    if x == b'U' || y == b'U' || (x == b'A' && y == b'A') || (x == b'D' && y == b'D') {
        Mark::Conflict
    } else if x == b'?' {
        Mark::Untracked
    } else if x == b'A' {
        Mark::Added
    } else if x == b'D' || y == b'D' {
        Mark::Deleted
    } else {
        Mark::Modified
    }
}

pub fn parse(top: &Path, out: &[u8]) -> Status {
    let mut status = Status::default();
    let mut tokens = out.split(|b| *b == 0);
    let mut seen = 0;
    while let Some(entry) = tokens.next() {
        // "XY path", a rename or a copy is followed by the old path as its own token
        if entry.len() < 4 || entry[2] != b' ' {
            continue;
        }
        seen += 1;
        if seen > MAX_ENTRIES {
            break;
        }
        let (x, y) = (entry[0], entry[1]);
        if matches!(x, b'R' | b'C') || matches!(y, b'R' | b'C') {
            tokens.next();
        }
        let Ok(rel) = std::str::from_utf8(&entry[3..]) else { continue };
        let mark = mark_of(x, y);
        let path = top.join(rel.trim_end_matches('/'));
        if rel.ends_with('/') {
            status.untracked.insert(path.clone());
        } else {
            status.files.insert(path.clone(), mark);
        }
        for ancestor in path.ancestors().skip(1) {
            if !ancestor.starts_with(top) || ancestor == top {
                break;
            }
            status.dirty_dirs.insert(ancestor.to_path_buf());
        }
    }
    status
}

fn git(root: &Path, args: &[&str]) -> Result<Vec<u8>, String> {
    // avoid locking the index while the user runs git
    let out = Command::new("git").arg("-C").arg(root).args(args).env("GIT_OPTIONAL_LOCKS", "0").output().map_err(|e| format!("git: {}", e))?;
    if out.status.success() {
        Ok(out.stdout)
    } else {
        Err(String::from_utf8_lossy(&out.stderr).trim().to_string())
    }
}

// Err when git is missing or root is not in a repository, the navigator then shows no letters
pub fn read(root: &Path) -> Result<Status, String> {
    let top = git(root, &["rev-parse", "--show-toplevel"])?;
    let top = PathBuf::from(String::from_utf8_lossy(&top).trim_end_matches('\n').to_string());
    let out = git(root, &["status", "--porcelain=v1", "-z", "--untracked-files=normal"])?;
    Ok(parse(&top, &out))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_kind_of_entry() {
        let top = Path::new("/w");
        let out = b" M src/a.c\0?? new.c\0A  src/b.h\0R  moved.c\0old.c\0 D gone.c\0UU both.c\0MM two.c\0?? tool/\0";
        let s = parse(top, out);
        assert_eq!(s.file(Path::new("/w/src/a.c")), Some(Mark::Modified));
        assert_eq!(s.file(Path::new("/w/new.c")), Some(Mark::Untracked));
        assert_eq!(s.file(Path::new("/w/src/b.h")), Some(Mark::Added));
        assert_eq!(s.file(Path::new("/w/moved.c")), Some(Mark::Modified));
        assert_eq!(s.file(Path::new("/w/old.c")), None, "the old name of a rename is not an entry");
        assert_eq!(s.file(Path::new("/w/gone.c")), Some(Mark::Deleted));
        assert_eq!(s.file(Path::new("/w/both.c")), Some(Mark::Conflict));
        assert_eq!(s.file(Path::new("/w/two.c")), Some(Mark::Modified));
        assert_eq!(s.file(Path::new("/w/tool/deep/x.c")), Some(Mark::Untracked));
        assert_eq!(s.file(Path::new("/w/untouched.c")), None);
        assert!(s.dir_changed(Path::new("/w/src")));
        assert!(s.dir_changed(Path::new("/w/tool")));
        assert!(!s.dir_changed(Path::new("/w/other")));
        assert!(!s.dir_changed(Path::new("/w")), "the root is not a folder row");
    }

    #[test]
    fn empty_and_damaged_output() {
        let top = Path::new("/w");
        assert!(parse(top, b"").is_empty());
        assert!(parse(top, b"\0\0 M\0x\0").is_empty());
        // a rename cut off after the new name still counts the new name
        assert_eq!(parse(top, b"R  n.c\0").file(Path::new("/w/n.c")), Some(Mark::Modified));
        // a name that is not utf-8 is skipped, not a panic
        assert!(parse(top, b" M \xff\xfe.c\0").is_empty());
    }

    #[test]
    fn a_real_repository() {
        let dir = std::env::temp_dir().join(format!("meow-git-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("src")).unwrap();
        let run = |args: &[&str]| {
            let ok = Command::new("git").arg("-C").arg(&dir).args(args).env("GIT_CONFIG_GLOBAL", "/dev/null").env("GIT_CONFIG_SYSTEM", "/dev/null").status().map(|s| s.success()).unwrap_or(false);
            ok
        };
        if !run(&["init", "-q"]) {
            // no git on this machine, nothing to check
            let _ = std::fs::remove_dir_all(&dir);
            return;
        }
        std::fs::write(dir.join("src/a.c"), "int a;\n").unwrap();
        assert!(run(&["add", "."]));
        assert!(run(&["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "x"]));
        std::fs::write(dir.join("src/a.c"), "int a, b;\n").unwrap();
        std::fs::write(dir.join("src/n.c"), "int n;\n").unwrap();
        let s = read(&dir.join("src")).unwrap();
        let top = PathBuf::from(String::from_utf8(git(&dir, &["rev-parse", "--show-toplevel"]).unwrap()).unwrap().trim().to_string());
        assert_eq!(s.file(&top.join("src/a.c")), Some(Mark::Modified));
        assert_eq!(s.file(&top.join("src/n.c")), Some(Mark::Untracked));
        assert!(read(Path::new("/proc")).is_err(), "a folder outside a repository is an error");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
