use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

// a variable the person sets in the settings, it reaches every build, plan and new terminal of the window
#[derive(Clone, PartialEq, Eq, Debug, Default)]
pub struct EnvVar {
    pub name: String,
    pub value: String,
    pub enabled: bool,
}

// the variables the meow toolchain lookup reads, offered in the settings
pub const KNOWN: [&str; 18] = [
    "THEOS", "MEOW_TC", "MEOW_TOOLS", "MEOW_CLANG", "MEOW_LDID", "MEOW_LIPO", "MEOW_AR", "MEOW_STRIP", "MEOW_NM", "MEOW_SDK_ARMV6", "MEOW_SDK_ARMV7", "MEOW_SDK_ARM64",
    "MEOW_CRT_ARMV7", "MEOW_CACHE_DIR", "MEOW_CACHE", "MEOW_CACHE_MAX", "MEOW_NO_CACHE", "PATH",
];

pub fn valid_name(name: &str) -> bool {
    let mut chars = name.chars();
    chars.next().is_some_and(|c| c.is_ascii_alphabetic() || c == '_') && chars.all(|c| c.is_ascii_alphanumeric() || c == '_')
}

// a value the line format and the process environment can carry
pub fn valid_value(value: &str) -> bool {
    !value.contains(['\0', '\n', '\r'])
}

// keys and tokens are shown as dots until the person asks
pub fn is_secret(name: &str) -> bool {
    let n = name.to_ascii_uppercase();
    ["KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "CREDENTIAL"].iter().any(|w| n.contains(w))
}

// NAME=VALUE per line, a leading # keeps a variable in the list without applying it
pub fn parse(text: &str) -> Vec<EnvVar> {
    let mut out = Vec::new();
    for line in text.lines() {
        let (enabled, line) = match line.strip_prefix('#') {
            Some(rest) => (false, rest),
            None => (true, line),
        };
        let Some((name, value)) = line.split_once('=') else { continue };
        if valid_name(name) && valid_value(value) {
            out.push(EnvVar { name: name.to_string(), value: value.to_string(), enabled });
        }
    }
    out
}

pub fn render(vars: &[EnvVar]) -> String {
    let mut out = String::new();
    for v in vars.iter().filter(|v| valid_name(&v.name) && valid_value(&v.value)) {
        out.push_str(&format!("{}{}={}\n", if v.enabled { "" } else { "#" }, v.name, v.value));
    }
    out
}

// next to the settings, MEOW_GUI_ENV moves it
pub fn file() -> Option<PathBuf> {
    if let Some(p) = std::env::var_os("MEOW_GUI_ENV") {
        return Some(PathBuf::from(p));
    }
    crate::project::state_dir().map(|d| d.join("env"))
}

pub fn load(file: &Path) -> Vec<EnvVar> {
    // a missing file is the first run, an unreadable one starts the list over
    std::fs::read_to_string(file).map(|t| parse(&t)).unwrap_or_default()
}

// the file may hold keys, so only the owner can read it
pub fn save(file: &Path, vars: &[EnvVar]) -> Result<(), String> {
    use std::io::Write;
    if let Some(dir) = file.parent() {
        std::fs::create_dir_all(dir).map_err(|e| format!("{}: {}", dir.display(), e))?;
    }
    let tmp = file.with_extension("tmp");
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let mut f = options.open(&tmp).map_err(|e| format!("{}: {}", tmp.display(), e))?;
    f.write_all(render(vars).as_bytes()).map_err(|e| format!("{}: {}", tmp.display(), e))?;
    drop(f);
    std::fs::rename(&tmp, file).map_err(|e| format!("{}: {}", file.display(), e))
}

// what the list sets: enabled rows with a good name and a value, a later row wins over an earlier one of the same name
pub fn effective(vars: &[EnvVar]) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    for v in vars.iter().filter(|v| v.enabled && valid_name(&v.name) && !v.value.is_empty() && valid_value(&v.value)) {
        out.insert(v.name.clone(), v.value.clone());
    }
    out
}

// the environment of the process, behind a trait so the bookkeeping can be tested without touching it
pub trait Backend {
    fn get(&self, name: &str) -> Option<String>;
    fn set(&mut self, name: &str, value: &str);
    fn remove(&mut self, name: &str);
}

pub struct Process;

impl Backend for Process {
    fn get(&self, name: &str) -> Option<String> {
        std::env::var_os(name).map(|v| v.to_string_lossy().into_owned())
    }
    fn set(&mut self, name: &str, value: &str) {
        std::env::set_var(name, value);
    }
    fn remove(&mut self, name: &str) {
        std::env::remove_var(name);
    }
}

// what the window has put into the environment and what each name held before, so taking a variable
// out of the list gives the old value back instead of leaving the new one behind
#[derive(Default, Debug)]
pub struct Applied {
    set: BTreeMap<String, String>,
    original: BTreeMap<String, Option<String>>,
}

impl Applied {
    pub fn is_current(&self, want: &BTreeMap<String, String>) -> bool {
        self.set == *want
    }

    // the value a name had before the window set it, or the live one when the window did not
    pub fn inherited(&self, name: &str, env: &impl Backend) -> Option<String> {
        match self.original.get(name) {
            Some(v) => v.clone(),
            None => env.get(name),
        }
    }

    pub fn apply(&mut self, want: &BTreeMap<String, String>, env: &mut impl Backend) {
        let gone: Vec<String> = self.set.keys().filter(|k| !want.contains_key(*k)).cloned().collect();
        for name in gone {
            self.set.remove(&name);
            match self.original.remove(&name) {
                Some(Some(v)) => env.set(&name, &v),
                Some(None) => env.remove(&name),
                None => {}
            }
        }
        for (name, value) in want {
            if self.set.get(name) == Some(value) {
                continue;
            }
            if !self.set.contains_key(name) {
                self.original.insert(name.clone(), env.get(name));
            }
            env.set(name, value);
            self.set.insert(name.clone(), value.clone());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Default)]
    struct Fake(BTreeMap<String, String>);

    impl Backend for Fake {
        fn get(&self, name: &str) -> Option<String> {
            self.0.get(name).cloned()
        }
        fn set(&mut self, name: &str, value: &str) {
            self.0.insert(name.to_string(), value.to_string());
        }
        fn remove(&mut self, name: &str) {
            self.0.remove(name);
        }
    }

    fn var(name: &str, value: &str, enabled: bool) -> EnvVar {
        EnvVar { name: name.to_string(), value: value.to_string(), enabled }
    }

    #[test]
    fn names_and_values_are_checked() {
        for ok in ["THEOS", "_x", "a1", "MEOW_SDK_ARM64"] {
            assert!(valid_name(ok), "{}", ok);
        }
        for bad in ["", "1a", "a-b", "a b", "A=B", "é", "a\0"] {
            assert!(!valid_name(bad), "{:?}", bad);
        }
        assert!(valid_value("") && valid_value("/a b/c=d"));
        assert!(!valid_value("a\nb") && !valid_value("a\0b") && !valid_value("a\rb"));
    }

    #[test]
    fn secrets_are_found_by_name() {
        for s in ["ANTHROPIC_API_KEY", "gh_token", "MY_SECRET", "DB_PASSWORD"] {
            assert!(is_secret(s), "{}", s);
        }
        for s in ["THEOS", "PATH", "MEOW_TC"] {
            assert!(!is_secret(s), "{}", s);
        }
    }

    #[test]
    fn text_round_trip_keeps_disabled_rows_and_drops_junk() {
        let list = vec![var("THEOS", "/opt/theos", true), var("OLD", "1", false), var("EMPTY", "", true)];
        assert_eq!(parse(&render(&list)), list);
        let parsed = parse("A=1\n#B=2\nnot a line\n9X=3\nC D=4\nE=a=b\n=5\nF=bad\u{0}value\n");
        let names: Vec<_> = parsed.iter().map(|v| (v.name.as_str(), v.value.as_str(), v.enabled)).collect();
        assert_eq!(names, [("A", "1", true), ("B", "2", false), ("E", "a=b", true)]);
    }

    #[test]
    fn invalid_rows_are_not_written() {
        let text = render(&[var("A B", "1", true), var("OK", "x\ny", true), var("FINE", "v", true)]);
        assert_eq!(text, "FINE=v\n");
    }

    #[test]
    fn effective_skips_disabled_empty_and_invalid_and_the_last_duplicate_wins() {
        let list = vec![var("A", "1", true), var("B", "2", false), var("C", "", true), var("a b", "3", true), var("A", "9", true)];
        let got = effective(&list);
        assert_eq!(got.len(), 1);
        assert_eq!(got["A"], "9");
    }

    #[test]
    fn apply_sets_and_a_removed_variable_gives_the_old_value_back() {
        let mut env = Fake::default();
        env.set("KEPT", "mine");
        let mut applied = Applied::default();
        let want: BTreeMap<String, String> = [("KEPT", "new"), ("FRESH", "x")].iter().map(|(a, b)| (a.to_string(), b.to_string())).collect();
        assert!(!applied.is_current(&want));
        applied.apply(&want, &mut env);
        assert_eq!((env.get("KEPT").as_deref(), env.get("FRESH").as_deref()), (Some("new"), Some("x")));
        assert!(applied.is_current(&want));
        assert_eq!(applied.inherited("KEPT", &env).as_deref(), Some("mine"));
        assert_eq!(applied.inherited("FRESH", &env), None);

        // the same list again changes nothing, a new value replaces the old one without losing the original
        applied.apply(&want, &mut env);
        let want2: BTreeMap<String, String> = [("KEPT", "newer")].iter().map(|(a, b)| (a.to_string(), b.to_string())).collect();
        applied.apply(&want2, &mut env);
        assert_eq!(env.get("KEPT").as_deref(), Some("newer"));
        assert_eq!(env.get("FRESH"), None, "a variable the window set is taken out again");

        applied.apply(&BTreeMap::new(), &mut env);
        assert_eq!(env.get("KEPT").as_deref(), Some("mine"));
        assert!(applied.is_current(&BTreeMap::new()));
    }

    #[test]
    fn a_variable_the_window_never_set_is_left_alone() {
        let mut env = Fake::default();
        env.set("OTHER", "keep");
        let mut applied = Applied::default();
        applied.apply(&BTreeMap::new(), &mut env);
        assert_eq!(env.get("OTHER").as_deref(), Some("keep"));
        assert_eq!(applied.inherited("OTHER", &env).as_deref(), Some("keep"));
    }

    #[cfg(unix)]
    #[test]
    fn the_file_is_private_and_a_missing_one_is_empty() {
        let d = std::env::temp_dir().join(format!("meow-env-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        let f = d.join("state/env");
        assert!(load(&f).is_empty());
        save(&f, &[var("K", "v", true)]).unwrap();
        assert_eq!(load(&f), [var("K", "v", true)]);
        assert_eq!(std::os::unix::fs::PermissionsExt::mode(&std::fs::metadata(&f).unwrap().permissions()) & 0o777, 0o600);
        assert!(!d.join("state/env.tmp").exists());
        std::fs::remove_dir_all(&d).unwrap();
    }
}
