use std::ops::Range;
use std::path::Path;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Lang {
    Toml,
    C,
    Swift,
    Rust,
    Go,
    Shell,
    Plain,
}

impl Lang {
    pub fn name(self) -> &'static str {
        match self {
            Lang::Toml => "TOML",
            Lang::C => "Objective-C",
            Lang::Swift => "Swift",
            Lang::Rust => "Rust",
            Lang::Go => "Go",
            Lang::Shell => "Shell",
            Lang::Plain => "Plain Text",
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Tok {
    Keyword,
    Str,
    Number,
    Comment,
    Type,
    Func,
    Preproc,
    Attr,
    Key,
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Span {
    pub range: Range<usize>,
    pub tok: Tok,
}

pub fn lang_of(path: &Path) -> Lang {
    let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
    match ext.as_str() {
        "toml" => Lang::Toml,
        "c" | "h" | "m" | "mm" | "cc" | "cpp" | "hpp" | "x" | "xm" | "xmm" => Lang::C,
        "swift" => Lang::Swift,
        "rs" => Lang::Rust,
        "go" => Lang::Go,
        "sh" | "bash" | "zsh" => Lang::Shell,
        _ => Lang::Plain,
    }
}

// what the status bar calls a file, the c family is told apart by the extension
pub fn name_of(path: &Path) -> &'static str {
    let lang = lang_of(path);
    if lang != Lang::C {
        return lang.name();
    }
    match path.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase().as_str() {
        "m" | "mm" | "x" | "xm" | "xmm" => "Objective-C",
        "cc" | "cpp" | "hpp" => "C++",
        "h" => "C Header",
        _ => "C",
    }
}

const C_KEYWORDS: &[&str] = &[
    "auto", "break", "case", "char", "const", "continue", "default", "do", "double", "else", "enum", "extern", "float", "for", "goto", "if",
    "inline", "int", "long", "register", "restrict", "return", "short", "signed", "sizeof", "static", "struct", "switch", "typedef", "union",
    "unsigned", "void", "volatile", "while", "bool", "true", "false", "NULL", "nil", "Nil", "YES", "NO", "self", "super", "id", "SEL", "Class",
    "BOOL", "IMP", "class", "namespace", "template", "typename", "public", "private", "protected", "new", "delete", "this", "nullptr", "using",
    "virtual", "override", "try", "catch", "throw", "in", "out", "inout", "bycopy", "byref", "oneway", "atomic", "nonatomic", "strong", "weak",
    "assign", "copy", "retain", "readonly", "readwrite", "getter", "setter", "nullable", "nonnull", "__block", "__weak", "__strong",
];

const SWIFT_KEYWORDS: &[&str] = &[
    "associatedtype", "class", "deinit", "enum", "extension", "fileprivate", "func", "import", "init", "inout", "internal", "let", "open",
    "operator", "private", "protocol", "public", "rethrows", "static", "struct", "subscript", "typealias", "var", "break", "case", "catch",
    "continue", "default", "defer", "do", "else", "fallthrough", "for", "guard", "if", "in", "repeat", "return", "throw", "switch", "where",
    "while", "Any", "as", "await", "false", "is", "nil", "super", "self", "Self", "throws", "true", "try", "async", "actor", "some", "lazy",
    "weak", "unowned", "override", "final", "mutating", "nonmutating", "convenience", "required",
];

const RUST_KEYWORDS: &[&str] = &[
    "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "false", "fn", "for", "if", "impl", "in",
    "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return", "self", "Self", "static", "struct", "super", "trait", "true", "type",
    "unsafe", "use", "where", "while",
];

const GO_KEYWORDS: &[&str] = &[
    "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "for", "func", "go", "goto", "if", "import",
    "interface", "map", "package", "range", "return", "select", "struct", "switch", "type", "var", "true", "false", "nil", "iota",
];

const SHELL_KEYWORDS: &[&str] = &[
    "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac", "function", "in", "return", "exit", "local",
    "export", "set", "unset", "true", "false",
];

const TOML_KEYWORDS: &[&str] = &["true", "false"];

fn keywords(lang: Lang) -> &'static [&'static str] {
    match lang {
        Lang::C => C_KEYWORDS,
        Lang::Swift => SWIFT_KEYWORDS,
        Lang::Rust => RUST_KEYWORDS,
        Lang::Go => GO_KEYWORDS,
        Lang::Shell => SHELL_KEYWORDS,
        Lang::Toml => TOML_KEYWORDS,
        Lang::Plain => &[],
    }
}

fn is_ident_start(b: u8) -> bool {
    b.is_ascii_alphabetic() || b == b'_'
}

fn is_ident(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

// a bare or quoted key, not an array element such as "-DX=1" whose = sits inside its string
fn is_toml_key(key: &str) -> bool {
    let bare = |c: char| c.is_ascii_alphanumeric() || c == '_' || c == '-' || c == '.' || c == ' ';
    if key.chars().all(bare) {
        return true;
    }
    let mut chars = key.chars();
    match chars.next() {
        Some(q @ ('"' | '\'')) => key.len() > 1 && key.ends_with(q) && !key[1..key.len() - 1].contains(q),
        _ => false,
    }
}

fn line_comment(lang: Lang) -> Option<&'static [u8]> {
    match lang {
        Lang::Toml | Lang::Shell => Some(b"#"),
        Lang::C | Lang::Swift | Lang::Rust | Lang::Go => Some(b"//"),
        Lang::Plain => None,
    }
}

fn has_block_comment(lang: Lang) -> bool {
    matches!(lang, Lang::C | Lang::Swift | Lang::Rust | Lang::Go)
}

// the end of a quoted run that stops at an unescaped quote, or at the end of the line
// when the quote is missing, so one bad string cannot color the rest of the file
fn quoted_end(b: &[u8], start: usize, quote: u8, escapes: bool) -> usize {
    let mut i = start + 1;
    while i < b.len() {
        match b[i] {
            b'\\' if escapes => i += 2,
            b'\n' => return i,
            c if c == quote => return i + 1,
            _ => i += 1,
        }
    }
    b.len()
}

// the end of a run that may cross lines, up to and including the closing marker
fn until(b: &[u8], from: usize, marker: &[u8]) -> usize {
    let mut i = from;
    while i < b.len() {
        if b[i..].starts_with(marker) {
            return i + marker.len();
        }
        i += 1;
    }
    b.len()
}

fn next_char(text: &str, i: usize) -> usize {
    let mut j = i + 1;
    while j < text.len() && !text.is_char_boundary(j) {
        j += 1;
    }
    j
}

pub fn tokenize(lang: Lang, text: &str) -> Vec<Span> {
    let b = text.as_bytes();
    let words = keywords(lang);
    let mut out: Vec<Span> = Vec::new();
    let mut push = |range: Range<usize>, tok: Tok| out.push(Span { range, tok });
    let mut i = 0;
    let mut line_start = true;
    while i < b.len() {
        let c = b[i];
        if c == b'\n' {
            line_start = true;
            i += 1;
            continue;
        }
        if c == b' ' || c == b'\t' || c == b'\r' {
            i += 1;
            continue;
        }
        let at_line_start = line_start;
        line_start = false;

        if let Some(marker) = line_comment(lang) {
            if b[i..].starts_with(marker) && !(lang == Lang::C && c == b'#') {
                let end = b[i..].iter().position(|&x| x == b'\n').map_or(b.len(), |p| i + p);
                push(i..end, Tok::Comment);
                i = end;
                continue;
            }
        }
        if has_block_comment(lang) && b[i..].starts_with(b"/*") {
            let end = until(b, i + 2, b"*/");
            push(i..end, Tok::Comment);
            i = end;
            continue;
        }

        if lang == Lang::C && c == b'#' && at_line_start {
            let mut end = i + 1;
            while end < b.len() && (b[end] == b' ' || b[end] == b'\t') {
                end += 1;
            }
            while end < b.len() && is_ident(b[end]) {
                end += 1;
            }
            push(i..end, Tok::Preproc);
            let mut j = end;
            while j < b.len() && (b[j] == b' ' || b[j] == b'\t') {
                j += 1;
            }
            if text[i..end].contains("include") || text[i..end].contains("import") {
                if j < b.len() && b[j] == b'<' {
                    let stop = b[j..].iter().position(|&x| x == b'>' || x == b'\n').map_or(b.len(), |p| j + p + 1);
                    push(j..stop.min(b.len()), Tok::Str);
                    end = stop.min(b.len());
                }
            }
            i = end;
            continue;
        }

        if lang == Lang::Toml && at_line_start {
            if c == b'[' {
                let end = b[i..].iter().position(|&x| x == b'\n' || x == b'#').map_or(b.len(), |p| i + p);
                push(i..text[..end].trim_end().len().max(i + 1), Tok::Type);
                i = end;
                continue;
            }
            let eol = b[i..].iter().position(|&x| x == b'\n').map_or(b.len(), |p| i + p);
            if let Some(eq) = text[i..eol].find('=') {
                let key = text[i..i + eq].trim_end();
                if !key.is_empty() && is_toml_key(key) {
                    push(i..i + key.len(), Tok::Key);
                    i += key.len();
                    continue;
                }
            }
        }

        if lang == Lang::Toml && (b[i..].starts_with(b"\"\"\"") || b[i..].starts_with(b"'''")) {
            let end = until(b, i + 3, &b[i..i + 3]);
            push(i..end, Tok::Str);
            i = end;
            continue;
        }
        if lang == Lang::Swift && b[i..].starts_with(b"\"\"\"") {
            let end = until(b, i + 3, b"\"\"\"");
            push(i..end, Tok::Str);
            i = end;
            continue;
        }
        if lang == Lang::Go && c == b'`' {
            let end = until(b, i + 1, b"`");
            push(i..end, Tok::Str);
            i = end;
            continue;
        }

        if c == b'"' || (c == b'@' && b.get(i + 1) == Some(&b'"') && lang == Lang::C) {
            let q = if c == b'@' { i + 1 } else { i };
            let end = quoted_end(b, q, b'"', lang != Lang::Plain);
            push(i..end, Tok::Str);
            i = end;
            continue;
        }
        if c == b'\'' && lang != Lang::Plain {
            // a rust lifetime has no closing quote, a char literal closes within four bytes
            if lang == Lang::Rust && b.get(i + 1).copied().is_some_and(is_ident_start) && b.get(i + 2) != Some(&b'\'') {
                let mut end = i + 1;
                while end < b.len() && is_ident(b[end]) {
                    end += 1;
                }
                push(i..end, Tok::Attr);
                i = end;
                continue;
            }
            let end = quoted_end(b, i, b'\'', lang != Lang::Toml && lang != Lang::Shell);
            push(i..end, Tok::Str);
            i = end;
            continue;
        }

        if lang == Lang::C && c == b'%' && b.get(i + 1).copied().is_some_and(is_ident_start) {
            let mut end = i + 1;
            while end < b.len() && is_ident(b[end]) {
                end += 1;
            }
            push(i..end, Tok::Preproc);
            i = end;
            continue;
        }
        if (c == b'@' && matches!(lang, Lang::C | Lang::Swift)) || (c == b'$' && lang == Lang::Shell) {
            let mut end = i + 1;
            while end < b.len() && is_ident(b[end]) {
                end += 1;
            }
            if end > i + 1 {
                push(i..end, if c == b'$' { Tok::Attr } else { Tok::Keyword });
                i = end;
                continue;
            }
        }
        if c == b'#' && lang == Lang::Rust && b.get(i + 1) == Some(&b'[') {
            let end = b[i..].iter().position(|&x| x == b']' || x == b'\n').map_or(b.len(), |p| i + p + 1);
            push(i..end.min(b.len()), Tok::Attr);
            i = end.min(b.len());
            continue;
        }

        if c.is_ascii_digit() {
            let mut end = i + 1;
            while end < b.len() {
                let d = b[end];
                if d.is_ascii_alphanumeric() || d == b'_' {
                    end += 1;
                } else if d == b'.' && b.get(end + 1).is_some_and(|n| n.is_ascii_digit()) {
                    end += 1;
                } else {
                    break;
                }
            }
            push(i..end, Tok::Number);
            i = end;
            continue;
        }

        if is_ident_start(c) {
            let mut end = i + 1;
            while end < b.len() && is_ident(b[end]) {
                end += 1;
            }
            let word = &text[i..end];
            if words.contains(&word) {
                push(i..end, Tok::Keyword);
            } else if lang != Lang::Plain && lang != Lang::Toml && lang != Lang::Shell {
                let upper = word.as_bytes()[0].is_ascii_uppercase();
                let has_lower = word.bytes().any(|x| x.is_ascii_lowercase());
                if (upper && has_lower) || word.ends_with("_t") {
                    push(i..end, Tok::Type);
                } else if b.get(end) == Some(&b'(') {
                    push(i..end, Tok::Func);
                }
            }
            i = end;
            continue;
        }

        i = if c < 0x80 { i + 1 } else { next_char(text, i) };
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn toks(lang: Lang, text: &str) -> Vec<(String, Tok)> {
        tokenize(lang, text).into_iter().map(|s| (text[s.range].to_string(), s.tok)).collect()
    }

    fn has(list: &[(String, Tok)], text: &str, tok: Tok) -> bool {
        list.iter().any(|(t, k)| t == text && *k == tok)
    }

    #[test]
    fn c_family_tokens() {
        let src = "#import <UIKit/UIKit.h>\n// note\nint main(void) {\n  NSString *s = @\"hi\"; return 0x1F;\n}\n";
        let t = toks(Lang::C, src);
        assert!(has(&t, "#import", Tok::Preproc), "{:?}", t);
        assert!(has(&t, "<UIKit/UIKit.h>", Tok::Str));
        assert!(has(&t, "// note", Tok::Comment));
        assert!(has(&t, "int", Tok::Keyword));
        assert!(has(&t, "main", Tok::Func));
        assert!(has(&t, "NSString", Tok::Type));
        assert!(has(&t, "@\"hi\"", Tok::Str));
        assert!(has(&t, "0x1F", Tok::Number));
        assert!(has(&t, "return", Tok::Keyword));
    }

    #[test]
    fn objc_and_logos_directives() {
        let t = toks(Lang::C, "@interface Foo : NSObject\n%hook SpringBoard\n%end\n");
        assert!(has(&t, "@interface", Tok::Keyword), "{:?}", t);
        assert!(has(&t, "%hook", Tok::Preproc));
        assert!(has(&t, "%end", Tok::Preproc));
    }

    #[test]
    fn block_comment_crosses_lines_and_unterminated_runs_to_the_end() {
        let t = toks(Lang::C, "a /* one\ntwo */ b /* open\nstill open");
        assert!(has(&t, "/* one\ntwo */", Tok::Comment), "{:?}", t);
        assert!(has(&t, "/* open\nstill open", Tok::Comment));
    }

    #[test]
    fn an_unterminated_string_stops_at_the_line_end() {
        let t = toks(Lang::C, "char *p = \"oops;\nint x;\n");
        assert!(has(&t, "\"oops;", Tok::Str), "{:?}", t);
        assert!(has(&t, "int", Tok::Keyword), "the next line is colored again");
    }

    #[test]
    fn escaped_quote_does_not_end_the_string() {
        let t = toks(Lang::C, r#"x = "a\"b"; y"#);
        assert!(has(&t, r#""a\"b""#, Tok::Str), "{:?}", t);
    }

    #[test]
    fn toml_tables_keys_and_values() {
        let src = "[target.app]  # slices\nslices = [\"armv7\", \"arm64\"]\nstrip = true\nn = 12\n";
        let t = toks(Lang::Toml, src);
        assert!(has(&t, "[target.app]", Tok::Type), "{:?}", t);
        assert!(has(&t, "# slices", Tok::Comment));
        assert!(has(&t, "slices", Tok::Key));
        assert!(has(&t, "\"armv7\"", Tok::Str));
        assert!(has(&t, "strip", Tok::Key));
        assert!(has(&t, "true", Tok::Keyword));
        assert!(has(&t, "12", Tok::Number));
    }

    #[test]
    fn an_array_element_with_an_equals_sign_is_not_a_key() {
        let t = toks(Lang::Toml, "cflags = [\n  \"-DFOO=1\",\n  \"quoted key\" = 2,\n]\n");
        assert!(has(&t, "cflags", Tok::Key), "{:?}", t);
        assert!(has(&t, "\"-DFOO=1\"", Tok::Str), "{:?}", t);
        assert!(!has(&t, "\"-DFOO", Tok::Key));
    }

    #[test]
    fn toml_multiline_string() {
        let t = toks(Lang::Toml, "a = \"\"\"x\ny = 1\n\"\"\"\nb = 2\n");
        assert!(has(&t, "\"\"\"x\ny = 1\n\"\"\"", Tok::Str), "{:?}", t);
        assert!(has(&t, "b", Tok::Key));
    }

    #[test]
    fn rust_lifetime_is_not_a_char_literal() {
        let t = toks(Lang::Rust, "fn f<'a>(x: &'a str) -> char { 'z' }");
        assert!(has(&t, "'a", Tok::Attr), "{:?}", t);
        assert!(has(&t, "'z'", Tok::Str));
        assert!(has(&t, "fn", Tok::Keyword));
    }

    #[test]
    fn utf8_text_never_splits_a_character() {
        let src = "// кошка\nstring s = \"мяу\"; // ещё\nпеременная = 1\n";
        for lang in [Lang::C, Lang::Swift, Lang::Toml, Lang::Plain, Lang::Shell] {
            for s in tokenize(lang, src) {
                assert!(src.is_char_boundary(s.range.start) && src.is_char_boundary(s.range.end), "{:?} {:?}", lang, s);
            }
        }
    }

    #[test]
    fn spans_are_ordered_and_inside_the_text() {
        let src = "#include <a.h>\n/* c */ int x = \"s\"; // t\n[table]\nk = 'v'\n`raw`\n";
        for lang in [Lang::C, Lang::Toml, Lang::Go, Lang::Swift, Lang::Rust, Lang::Shell, Lang::Plain] {
            let mut end = 0;
            for s in tokenize(lang, src) {
                assert!(s.range.start >= end && s.range.end > s.range.start && s.range.end <= src.len(), "{:?} {:?}", lang, s);
                end = s.range.end;
            }
        }
        assert!(tokenize(Lang::C, "").is_empty());
    }

    #[test]
    fn plain_text_has_comments_only_when_the_language_has_them() {
        assert!(tokenize(Lang::Plain, "# not a comment\nint").is_empty());
    }

    #[test]
    fn the_c_family_is_named_by_extension() {
        assert_eq!(name_of(Path::new("a.c")), "C");
        assert_eq!(name_of(Path::new("a.h")), "C Header");
        assert_eq!(name_of(Path::new("a.M")), "Objective-C");
        assert_eq!(name_of(Path::new("a.xm")), "Objective-C");
        assert_eq!(name_of(Path::new("a.cpp")), "C++");
        assert_eq!(name_of(Path::new("a.swift")), "Swift");
        assert_eq!(name_of(Path::new("notes")), "Plain Text");
    }

    #[test]
    fn language_follows_the_extension() {
        assert_eq!(lang_of(Path::new("a/b.M")), Lang::C);
        assert_eq!(lang_of(Path::new("meow.toml")), Lang::Toml);
        assert_eq!(lang_of(Path::new("Makefile")), Lang::Plain);
    }
}
