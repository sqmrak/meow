use std::path::{Component, Path, PathBuf};

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
pub enum Severity {
    Error,
    Warning,
    Note,
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Issue {
    pub severity: Severity,
    pub file: Option<PathBuf>,
    // 1-based, 0 when the compiler gave no position
    pub line: u32,
    pub column: u32,
    pub message: String,
    // the build step that printed it
    pub step: String,
}

impl Issue {
    pub fn hint(&self) -> Option<&'static str> {
        let message = self.message.to_ascii_lowercase();
        let hints: &[(&[&str], &str)] = &[
            (&["undefined symbol", "undefined reference", "unresolved external"],
             "Check that the target links the library or framework defining this symbol."),
            (&["duplicate symbol", "multiple definition"],
             "Check for duplicate source files or a library linked twice."),
            (&["framework not found", "library not found"],
             "Check the SDK and the -F and -L search paths in ldflags."),
            (&["file not found", "no such file or directory"],
             "Check the project path and header search paths in cflags."),
            (&["incompatible architecture", "wrong architecture"],
             "Compare the library slices with the target architectures using lipo -info."),
        ];
        hints.iter().find_map(|(patterns, hint)| {
            patterns.iter().any(|pattern| message.contains(pattern)).then_some(*hint)
        })
    }
}

const KINDS: [(&str, Severity); 4] = [
    (": fatal error: ", Severity::Error),
    (": error: ", Severity::Error),
    (": warning: ", Severity::Warning),
    (": note: ", Severity::Note),
];

// the severity word of a clang or gcc line and the pieces around it
pub fn classify(line: &str) -> Option<(Severity, &str, &str)> {
    let mut best: Option<(usize, &str, Severity)> = None;
    for (pat, sev) in KINDS {
        if let Some(i) = line.find(pat) {
            if best.map_or(true, |(j, _, _)| i < j) {
                best = Some((i, pat, sev));
            }
        }
    }
    let (i, pat, sev) = best?;
    Some((sev, &line[..i], &line[i + pat.len()..]))
}

// "file:12:5" and "file:12" give a position, anything else is a tool name such as clang or ld
pub fn split_location(loc: &str) -> Option<(&str, u32, u32)> {
    let (rest, last) = loc.rsplit_once(':')?;
    let last: u32 = last.parse().ok()?;
    if let Some((file, mid)) = rest.rsplit_once(':') {
        if let Ok(line) = mid.parse::<u32>() {
            return (!file.is_empty()).then_some((file, line, last));
        }
    }
    (!rest.is_empty() && !rest.contains(char::is_whitespace)).then_some((rest, last, 0))
}

// a path made absolute against root without touching the disk, so ./a/../b.c and b.c are one file
pub fn resolve(root: &Path, file: &str) -> PathBuf {
    let p = Path::new(file);
    let joined = if p.is_absolute() { p.to_path_buf() } else { root.join(p) };
    let mut out = PathBuf::new();
    for c in joined.components() {
        match c {
            Component::CurDir => {}
            Component::ParentDir => {
                if !out.pop() {
                    out.push("..");
                }
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

pub fn parse(text: &str, step: &str, root: &Path) -> Vec<Issue> {
    let mut out = Vec::new();
    for line in text.lines() {
        let Some((severity, loc, message)) = classify(line) else { continue };
        let (file, line_no, column) = match split_location(loc) {
            Some((f, l, c)) => (Some(resolve(root, f)), l, c),
            None => (None, 0, 0),
        };
        out.push(Issue { severity, file, line: line_no, column, message: message.trim().to_string(), step: step.to_string() });
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clang_lines_with_a_position() {
        let root = Path::new("/p");
        let got = parse("src/main.m:12:5: warning: unused variable 'x' [-Wunused-variable]\n", "cc arm64 src/main.m", root);
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].severity, Severity::Warning);
        assert_eq!(got[0].file.as_deref(), Some(Path::new("/p/src/main.m")));
        assert_eq!((got[0].line, got[0].column), (12, 5));
        assert_eq!(got[0].message, "unused variable 'x' [-Wunused-variable]");
        assert_eq!(got[0].step, "cc arm64 src/main.m");
    }

    #[test]
    fn absolute_paths_and_errors_and_notes() {
        let text = "/a/b.c:3:1: fatal error: 'x.h' file not found\n/a/b.c:9:2: note: expanded from macro\n/a/b.c:7: error: expected ';'\n";
        let got = parse(text, "s", Path::new("/p"));
        let kinds: Vec<_> = got.iter().map(|i| (i.severity, i.line, i.column)).collect();
        assert_eq!(kinds, [(Severity::Error, 3, 1), (Severity::Note, 9, 2), (Severity::Error, 7, 0)]);
        assert_eq!(got[0].file.as_deref(), Some(Path::new("/a/b.c")));
        assert!(got[0].hint().unwrap().contains("cflags"));
        assert_eq!(got[1].hint(), None);
    }

    #[test]
    fn tool_errors_have_no_position() {
        let got = parse("clang: error: linker command failed with exit code 1\nld: warning: ignoring file\n", "ld", Path::new("/p"));
        assert_eq!(got.len(), 2);
        assert!(got.iter().all(|i| i.file.is_none() && i.line == 0));
        assert_eq!(got[0].severity, Severity::Error);
    }

    #[test]
    fn source_excerpts_and_plain_output_are_not_issues() {
        let text = "In file included from a.c:1:\n   12 |   int x;\n      |       ^\n1 warning generated.\nbuilt ok\n";
        assert!(parse(text, "s", Path::new("/p")).is_empty());
    }

    #[test]
    fn the_earliest_severity_wins() {
        let (sev, loc, msg) = classify("a.c:1:1: error: bad: warning: text").unwrap();
        assert_eq!((sev, loc, msg), (Severity::Error, "a.c:1:1", "bad: warning: text"));
    }

    #[test]
    fn paths_are_joined_to_the_root_without_dots() {
        let root = Path::new("/p");
        assert_eq!(resolve(root, "./src/../src/a.c"), Path::new("/p/src/a.c"));
        assert_eq!(resolve(root, "../x/b.c"), Path::new("/x/b.c"));
        assert_eq!(resolve(root, "/abs/./c.c"), Path::new("/abs/c.c"));
        let got = parse("./src/a.c:1:1: error: x\n", "s", root);
        assert_eq!(got[0].file.as_deref(), Some(Path::new("/p/src/a.c")));
    }

    #[test]
    fn locations() {
        assert_eq!(split_location("a/b.c:12:5"), Some(("a/b.c", 12, 5)));
        assert_eq!(split_location("a/b.c:12"), Some(("a/b.c", 12, 0)));
        assert_eq!(split_location("clang"), None);
        assert_eq!(split_location("two words:3"), None);
        assert_eq!(split_location(":3:4"), None);
    }
}
