use meow::config::{self, Config};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum Kind {
    Target,
    Fat,
    Step,
    Deb,
    Ipa,
    Verify,
}

impl Kind {
    pub fn title(self) -> &'static str {
        match self {
            Kind::Target => "Targets",
            Kind::Fat => "Fat Outputs",
            Kind::Step => "Steps",
            Kind::Deb => "Debian Packages",
            Kind::Ipa => "iOS Apps",
            Kind::Verify => "Release Checks",
        }
    }

    pub fn singular(self) -> &'static str {
        match self {
            Kind::Target => "Target",
            Kind::Fat => "Fat output",
            Kind::Step => "Step",
            Kind::Deb => "Debian package",
            Kind::Ipa => "IPA",
            Kind::Verify => "Release check",
        }
    }
}

pub const KINDS: [Kind; 6] = [Kind::Target, Kind::Fat, Kind::Step, Kind::Deb, Kind::Ipa, Kind::Verify];

pub struct Project {
    pub root: PathBuf,
    pub path: PathBuf,
    pub cfg: Config,
}

impl Project {
    pub fn resolve(input: &Path) -> Result<PathBuf, String> {
        let path = input.canonicalize().map_err(|e| format!("{}: {}", input.display(), e))?;
        if path.is_dir() {
            if let Ok(file) = config::find_config(&path, "meow.toml") {
                return file.canonicalize().map_err(|e| format!("{}: {}", file.display(), e));
            }
        }
        Ok(path)
    }

    pub fn open(path: PathBuf) -> Result<Project, String> {
        if path.is_dir() {
            return Ok(Project { root: path.clone(), path, cfg: Config::default() });
        }
        let cfg = config::load(&path).map_err(|e| e.0)?;
        let root = path.parent().map(Path::to_path_buf).ok_or_else(|| format!("{} has no directory", path.display()))?;
        Ok(Project { root, path, cfg })
    }

    pub fn manifest(&self) -> Option<&Path> {
        (self.path != self.root).then_some(self.path.as_path())
    }

    pub fn name(&self) -> String {
        self.root.file_name().map_or_else(|| "project".to_string(), |n| n.to_string_lossy().into_owned())
    }

    pub fn package_output(&self, kind: Kind, name: &str) -> Result<PathBuf, String> {
        let (format, output) = match kind {
            Kind::Deb => ("deb", self.cfg.deb.get(name).map(|p| p.output.as_str())),
            Kind::Ipa => ("ipa", self.cfg.ipa.get(name).map(|p| p.output.as_str())),
            _ => return Err(format!("{name} is not a package")),
        };
        let output = output.ok_or_else(|| format!("Unknown {format} package {name}"))?;
        let mut scope = config::Scope::new(vec![&self.cfg.vars]).with_root(&self.root);
        scope.set(format, name);
        scope.expand(output).map(|path| self.root.join(path)).map_err(|error| error.0)
    }

    pub fn names(&self, kind: Kind) -> Vec<&str> {
        fn keys<V>(m: &std::collections::BTreeMap<String, V>) -> Vec<&str> {
            m.keys().map(String::as_str).collect()
        }
        let c = &self.cfg;
        match kind {
            Kind::Target => keys(&c.target),
            Kind::Fat => keys(&c.fat),
            Kind::Step => keys(&c.step),
            Kind::Deb => keys(&c.deb),
            Kind::Ipa => keys(&c.ipa),
            Kind::Verify => keys(&c.verify),
        }
    }

    pub fn kind_of(&self, name: &str) -> Option<Kind> {
        KINDS.into_iter().find(|&k| self.names(k).contains(&name))
    }

    // what a build with no scheme chosen starts from: the config default, else the first target
    pub fn default_scheme(&self) -> Option<String> {
        self.cfg
            .default
            .first()
            .cloned()
            .or_else(|| self.cfg.target.keys().next().cloned())
            .or_else(|| KINDS.into_iter().find_map(|k| self.names(k).first().map(|n| n.to_string())))
    }

    pub fn is_default(&self, name: &str) -> bool {
        self.cfg.default.iter().any(|d| d == name)
    }

    // slices a target builds, the only kind that can be limited to one
    pub fn slices_of(&self, name: &str) -> Vec<String> {
        self.cfg.target.get(name).map(|t| t.slices.clone()).unwrap_or_default()
    }
}

// folders and files of the sources a plan compiles, for the navigator
#[derive(Default, Debug, PartialEq, Eq)]
pub struct Dir {
    pub dirs: BTreeMap<String, Dir>,
    // (name, path as the plan gives it)
    pub files: Vec<(String, String)>,
}

impl Dir {
    // the open-state key of every folder below, the way the navigator names them
    pub fn folder_keys(&self, prefix: &str, out: &mut Vec<String>) {
        for (name, sub) in &self.dirs {
            let key = format!("{}/{}", prefix, name);
            sub.folder_keys(&key, out);
            out.push(key);
        }
    }
}

pub struct Entry {
    pub name: String,
    pub path: PathBuf,
    pub dir: bool,
}

// more than this in one folder is cut: a navigator row per entry must stay cheap
const LIST_MAX: usize = 4000;

// the files of one folder as the navigator shows them: folders first, then names without regard to case.
// .git holds objects, not files a person edits, and .DS_Store is noise
pub fn list_dir(dir: &Path) -> Result<Vec<Entry>, String> {
    let mut out = Vec::new();
    for item in std::fs::read_dir(dir).map_err(|e| format!("{}: {}", dir.display(), e))? {
        let item = item.map_err(|e| format!("{}: {}", dir.display(), e))?;
        let name = item.file_name().to_string_lossy().into_owned();
        if name == ".git" || name == ".DS_Store" {
            continue;
        }
        let path = item.path();
        // a link to a folder is a folder, a broken link is a file that fails when it is opened
        let dir = std::fs::metadata(&path).map(|m| m.is_dir()).unwrap_or(false);
        out.push(Entry { name, path, dir });
        if out.len() >= LIST_MAX {
            break;
        }
    }
    out.sort_by(|a, b| b.dir.cmp(&a.dir).then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()).then_with(|| a.name.cmp(&b.name))));
    Ok(out)
}

pub fn source_tree(sources: &[String]) -> Dir {
    let mut root = Dir::default();
    for path in sources {
        let parts: Vec<&str> = path.split('/').filter(|p| !p.is_empty() && *p != ".").collect();
        let Some((file, dirs)) = parts.split_last() else { continue };
        let mut at = &mut root;
        for d in dirs {
            at = at.dirs.entry(d.to_string()).or_default();
        }
        at.files.push((file.to_string(), path.clone()));
    }
    root
}

// where meow keeps what the user chose: the recent list and the appearance
pub fn state_dir() -> Option<PathBuf> {
    let base = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("APPDATA").map(PathBuf::from))
        .or_else(|| std::env::var_os("HOME").map(|h| Path::new(&h).join(".config")))?;
    let dir = base.join("meow");
    // the folder was called meow before, what the person chose moves with it
    let old = base.join("meow-gui");
    if old.exists() && !dir.exists() {
        if let Err(e) = std::fs::rename(&old, &dir) {
            eprintln!("meow: could not move {} to {}: {}", old.display(), dir.display(), e);
        }
    }
    Some(dir)
}

// the file that lists the projects opened last, MEOW_GUI_RECENT moves it
pub fn recent_file() -> Option<PathBuf> {
    if let Some(p) = std::env::var_os("MEOW_GUI_RECENT") {
        return Some(PathBuf::from(p));
    }
    Some(state_dir()?.join("recent"))
}

const RECENT_MAX: usize = 8;

pub fn load_recent(file: &Path) -> Vec<String> {
    // a missing file is the first run, anything else unreadable just starts the list over
    std::fs::read_to_string(file)
        .map(|t| t.lines().filter(|l| !l.is_empty()).take(RECENT_MAX).map(String::from).collect())
        .unwrap_or_default()
}

pub fn remember(file: &Path, project: &Path) -> Result<(), String> {
    let mut list = load_recent(file);
    let entry = project.to_string_lossy().into_owned();
    list.retain(|p| *p != entry);
    list.insert(0, entry);
    list.truncate(RECENT_MAX);
    if let Some(dir) = file.parent() {
        std::fs::create_dir_all(dir).map_err(|e| format!("{}: {}", dir.display(), e))?;
    }
    let tmp = file.with_extension("tmp");
    std::fs::write(&tmp, list.join("\n") + "\n").map_err(|e| format!("{}: {}", tmp.display(), e))?;
    std::fs::rename(&tmp, file).map_err(|e| format!("{}: {}", file.display(), e))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("meow-{}-{}", tag, std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn open_finds_the_config_in_a_parent_and_lists_names() {
        let d = tmp("open");
        std::fs::create_dir_all(d.join("src/deep")).unwrap();
        std::fs::write(
            d.join("meow.toml"),
            "default = [\"b\"]\n[slice.host]\ncc = \"cc\"\n[slice.other]\ncc = \"cc\"\n[target.a]\nslices = [\"host\", \"other\"]\noutput = \"build/a\"\n[target.b]\nslices = [\"host\"]\noutput = \"build/b\"\n[fat.f]\nfrom = \"a\"\noutput = \"build/f\"\n",
        )
        .unwrap();
        let p = Project::open(Project::resolve(&d.join("src/deep")).unwrap()).unwrap();
        assert_eq!(p.root, d.canonicalize().unwrap());
        assert_eq!(p.names(Kind::Target), ["a", "b"]);
        assert_eq!(p.kind_of("f"), Some(Kind::Fat));
        assert_eq!(p.kind_of("zzz"), None);
        assert_eq!(p.default_scheme().as_deref(), Some("b"));
        assert!(p.is_default("b") && !p.is_default("a"));
        assert_eq!(p.slices_of("a"), ["host", "other"]);
        assert!(p.slices_of("f").is_empty());
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn a_folder_lists_folders_first_and_hides_git() {
        let d = tmp("list");
        std::fs::create_dir_all(d.join(".git")).unwrap();
        std::fs::create_dir_all(d.join("zeta")).unwrap();
        std::fs::create_dir_all(d.join("Alpha")).unwrap();
        for f in ["b.png", "A.m", ".DS_Store", ".hidden"] {
            std::fs::write(d.join(f), "x").unwrap();
        }
        let names: Vec<String> = list_dir(&d).unwrap().into_iter().map(|e| e.name).collect();
        assert_eq!(names, ["Alpha", "zeta", ".hidden", "A.m", "b.png"]);
        assert!(list_dir(&d.join("none")).is_err());
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn the_source_tree_groups_by_folder() {
        let list: Vec<String> = ["src/b.m", "src/a.m", "./main.m", "src/ui/v.m", "../shared/s.c"].iter().map(|s| s.to_string()).collect();
        let t = source_tree(&list);
        assert_eq!(t.files, [("main.m".to_string(), "./main.m".to_string())]);
        assert_eq!(t.dirs.keys().collect::<Vec<_>>(), ["..", "src"]);
        let src = &t.dirs["src"];
        assert_eq!(src.files.iter().map(|f| f.0.as_str()).collect::<Vec<_>>(), ["b.m", "a.m"]);
        assert_eq!(src.dirs["ui"].files[0].1, "src/ui/v.m");
        assert_eq!(t.dirs[".."].dirs["shared"].files[0].0, "s.c");
        assert_eq!(source_tree(&[]), Dir::default());
        let mut keys = Vec::new();
        t.folder_keys("src", &mut keys);
        keys.sort();
        assert_eq!(keys, ["src/..", "src/../shared", "src/src", "src/src/ui"]);
    }

    #[test]
    fn a_broken_config_is_an_error_with_its_path() {
        let d = tmp("broken");
        std::fs::write(d.join("meow.toml"), "[target.a\n").unwrap();
        let e = Project::open(Project::resolve(&d).unwrap()).err().unwrap();
        assert!(e.contains("meow.toml"), "{}", e);
        assert!(Project::resolve(&d.join("missing")).is_err());
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn recent_list_keeps_the_newest_first_without_duplicates_and_is_bounded() {
        let d = tmp("recent");
        let file = d.join("state/recent");
        assert!(load_recent(&file).is_empty());
        for i in 0..12 {
            remember(&file, Path::new(&format!("/p/{}", i))).unwrap();
        }
        remember(&file, Path::new("/p/5")).unwrap();
        let list = load_recent(&file);
        assert_eq!(list.len(), RECENT_MAX);
        assert_eq!(list[0], "/p/5");
        assert_eq!(list.iter().filter(|p| *p == "/p/5").count(), 1);
        assert_eq!(list[1], "/p/11");
        std::fs::remove_dir_all(&d).unwrap();
    }
}
