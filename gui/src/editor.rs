use crate::diag::{Issue, Severity};
use crate::highlight::{self, Lang, Span, Tok};
use crate::icons::{self, Icon};
use crate::settings::Settings;
use crate::theme::Palette;
use eframe::egui::text::{CCursor, CCursorRange, LayoutJob, TextFormat};
use eframe::egui::{self, pos2, vec2, Align, Color32, CornerRadius, FontId, Frame, Key, Margin, Modifiers, Rect, ScrollArea, Sense, Shape, TextEdit, UiBuilder};
use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};
use std::path::PathBuf;
use std::sync::Arc;

// editing lays out the entire file on each change
pub const MAX_BYTES: u64 = 4 * 1024 * 1024;

pub struct Doc {
    pub id: u64,
    pub path: PathBuf,
    pub text: String,
    pub dirty: bool,
    pub lang: Lang,
    // line to scroll to and place the cursor on at the next frame, 1-based
    pub jump: Option<u32>,
    pub cursor: (usize, usize),
    pub last_edit: Option<std::time::Instant>,
    spans: Option<(u64, Vec<Span>)>,
    // a picture, a clip or a binary file: shown by the viewer, never edited or saved
    pub preview: Option<crate::preview::Preview>,
    pub md: Option<crate::markdown::View>,
}

impl Doc {
    pub fn open(id: u64, path: PathBuf) -> Result<Doc, String> {
        let meta = std::fs::metadata(&path).map_err(|e| format!("{}: {}", path.display(), e))?;
        let lang = highlight::lang_of(&path);
        let view = |preview| Doc { id, path: path.clone(), text: String::new(), dirty: false, lang, jump: None, cursor: (1, 1), last_edit: None, spans: None, preview: Some(preview), md: None };
        if let Some(preview) = crate::preview::for_media(id, &path, meta.len())? {
            return Ok(view(preview));
        }
        if meta.len() > MAX_BYTES {
            return Ok(view(crate::preview::Preview::Binary { size: meta.len(), why: format!("bigger than the {} MiB the editor opens", MAX_BYTES / 1048576) }));
        }
        let bytes = std::fs::read(&path).map_err(|e| format!("{}: {}", path.display(), e))?;
        match String::from_utf8(bytes) {
            Ok(text) => Ok(Doc { id, md: crate::markdown::is_markdown(&path).then(crate::markdown::View::default), path, text, dirty: false, lang, jump: None, cursor: (1, 1), last_edit: None, spans: None, preview: None }),
            Err(_) => Ok(view(crate::preview::Preview::Binary { size: meta.len(), why: "not utf-8 text".to_string() })),
        }
    }

    // rename only after the write succeeds and the original permissions are copied
    pub fn save(&mut self, trim: bool, final_newline: bool) -> Result<(), String> {
        if self.preview.is_some() {
            return Err(format!("{} is shown by the viewer and cannot be saved", self.path.display()));
        }
        let text = normalize(&self.text, trim, final_newline);
        let tmp = self.path.with_extension("meow-tmp");
        let write = || -> std::io::Result<()> {
            std::fs::write(&tmp, text.as_bytes())?;
            if let Ok(old) = std::fs::metadata(&self.path) {
                std::fs::set_permissions(&tmp, old.permissions())?;
            }
            std::fs::rename(&tmp, &self.path)
        };
        if let Err(e) = write() {
            let _ = std::fs::remove_file(&tmp);
            return Err(format!("{}: {}", self.path.display(), e));
        }
        self.text = text;
        self.dirty = false;
        self.last_edit = None;
        Ok(())
    }

    pub fn title(&self) -> String {
        self.path.file_name().map_or_else(|| "untitled".to_string(), |n| n.to_string_lossy().into_owned())
    }

    fn spans(&mut self) -> &[Span] {
        let mut h = DefaultHasher::new();
        self.text.hash(&mut h);
        let key = h.finish();
        if self.spans.as_ref().map_or(true, |(k, _)| *k != key) {
            self.spans = Some((key, highlight::tokenize(self.lang, &self.text)));
        }
        &self.spans.as_ref().expect("spans were just set").1
    }
}

pub fn normalize(text: &str, trim: bool, final_newline: bool) -> String {
    let mut out = if trim {
        text.split_inclusive('\n')
            .map(|line| {
                let (body, end) = if let Some(b) = line.strip_suffix("\r\n") {
                    (b, "\r\n")
                } else if let Some(b) = line.strip_suffix('\n') {
                    (b, "\n")
                } else {
                    (line, "")
                };
                format!("{}{}", body.trim_end_matches([' ', '\t']), end)
            })
            .collect::<String>()
    } else {
        text.to_string()
    };
    if final_newline && !out.is_empty() && !out.ends_with('\n') {
        out.push('\n');
    }
    out
}

fn byte_of(text: &str, char_index: usize) -> usize {
    text.char_indices().nth(char_index).map_or(text.len(), |(b, _)| b)
}

pub fn replace_chars(text: &mut String, from: usize, to: usize, with: &str) -> usize {
    let start = from.min(to);
    let end = from.max(to);
    text.replace_range(byte_of(text, start)..byte_of(text, end), with);
    start + with.chars().count()
}

// the rows of a laid out text where a new line of the file begins. a row that ends with a newline is
// followed by one, rows that were only wrapped continue the line above
pub fn line_starts(ends_with_newline: &[bool]) -> Vec<usize> {
    let mut starts = Vec::new();
    if !ends_with_newline.is_empty() {
        starts.push(0);
    }
    for (i, ends) in ends_with_newline.iter().enumerate() {
        if *ends && i + 1 < ends_with_newline.len() {
            starts.push(i + 1);
        }
    }
    starts
}

fn tok_color(p: &Palette, tok: Option<Tok>) -> Color32 {
    let s = &p.syntax;
    match tok {
        None => s.plain,
        Some(Tok::Keyword) => s.keyword,
        Some(Tok::Str) => s.string,
        Some(Tok::Number) => s.number,
        Some(Tok::Comment) => s.comment,
        Some(Tok::Type) => s.ty,
        Some(Tok::Func) => s.func,
        Some(Tok::Preproc) => s.preproc,
        Some(Tok::Attr) => s.attr,
        Some(Tok::Key) => s.key,
    }
}

fn job(text: &str, spans: &[Span], p: &Palette, font: &FontId, wrap: f32) -> LayoutJob {
    let mut job = LayoutJob::default();
    // infinite while the text is not wrapped, then a row of the galley is one line of the file
    job.wrap.max_width = wrap;
    let mut push = |s: &str, tok: Option<Tok>| {
        if !s.is_empty() {
            job.append(s, 0.0, TextFormat { font_id: font.clone(), color: tok_color(p, tok), ..Default::default() });
        }
    };
    let mut at = 0;
    for s in spans {
        push(&text[at..s.range.start], None);
        push(&text[s.range.clone()], Some(s.tok));
        at = s.range.end;
    }
    push(&text[at..], None);
    job
}

fn severity_color(p: &Palette, s: Severity) -> Color32 {
    match s {
        Severity::Error => p.error,
        Severity::Warning => p.warning,
        Severity::Note => p.accent,
    }
}

fn char_index_of_line(text: &str, line: u32) -> usize {
    let mut index = 0;
    for (n, l) in text.split('\n').enumerate() {
        if n + 1 == line as usize {
            return index;
        }
        index += l.chars().count() + 1;
    }
    text.chars().count()
}

pub struct Output {
    pub changed: bool,
}

pub fn show(ui: &mut egui::Ui, doc: &mut Doc, issues: &[&Issue], view: &Settings) -> Output {
    let p = Palette::of(ui);
    let font = FontId::monospace(view.font_size);
    let lines = doc.text.split('\n').count().max(1);
    let digits = lines.to_string().len().max(3);
    // the marks of diagnostics live in the gutter, so it keeps a minimum width without numbers
    let gutter_w = if view.line_numbers { 26.0 + digits as f32 * view.font_size * 0.61 } else { 26.0 };
    let avail = ui.available_rect_before_wrap();
    ui.allocate_rect(avail, Sense::hover());
    let gutter = Rect::from_min_size(avail.min, vec2(gutter_w, avail.height()));
    let body = Rect::from_min_max(pos2(avail.min.x + gutter_w, avail.min.y), avail.max);
    ui.painter().rect_filled(avail, 0, p.card);
    ui.painter().rect_filled(gutter, 0, p.card);

    let id = egui::Id::unique(("editor", doc.id));
    let jump = doc.jump.take();
    if let Some(line) = jump {
        let mut state = TextEdit::load_state(ui.ctx(), id).unwrap_or_default();
        let at = CCursor::new(char_index_of_line(&doc.text, line));
        state.cursor.set_char_range(Some(CCursorRange::one(at)));
        state.store(ui.ctx(), id);
        ui.memory_mut(|m| m.request_focus(id));
    }

    // the tab key writes spaces when asked to, the widget would write a tab character. shift+tab is taken so
    // that it does not write one either
    if view.tab_spaces > 0 && ui.memory(|m| m.has_focus(id)) {
        ui.input_mut(|i| i.consume_key(Modifiers::SHIFT, Key::Tab));
        if ui.input_mut(|i| i.consume_key(Modifiers::NONE, Key::Tab)) {
            let mut state = TextEdit::load_state(ui.ctx(), id).unwrap_or_default();
            let (from, to) = state.cursor.char_range().map_or((0, 0), |r| (usize::from(r.primary.index), usize::from(r.secondary.index)));
            let at = replace_chars(&mut doc.text, from, to, &" ".repeat(view.tab_spaces as usize));
            state.cursor.set_char_range(Some(CCursorRange::one(CCursor::new(at))));
            state.store(ui.ctx(), id);
            doc.dirty = true;
            doc.last_edit = Some(std::time::Instant::now());
        }
    }

    let spans = doc.spans().to_vec();
    let mut child = ui.new_child(UiBuilder::new().max_rect(body));
    let area = if view.word_wrap { ScrollArea::vertical() } else { ScrollArea::both() };
    let scroll = area.id_salt(("scroll", doc.id)).auto_shrink(false).show(&mut child, |ui| {
        let backdrop = ui.painter().add(Shape::Noop);
        let wrapping = view.word_wrap;
        let mut layouter = |ui: &egui::Ui, text: &dyn egui::TextBuffer, wrap: f32| -> Arc<egui::Galley> {
            let j = job(text.as_str(), &spans, &p, &font, if wrapping { wrap } else { f32::INFINITY });
            ui.fonts_mut(|f| f.layout_job(j))
        };
        let out = TextEdit::multiline(&mut doc.text)
            .id(id)
            .font(font.clone())
            .frame(Frame::NONE)
            .margin(Margin { left: 10, right: 40, top: 4, bottom: 60 })
            .desired_width(f32::INFINITY)
            .lock_focus(true)
            .layouter(&mut layouter)
            .show(ui);
        (backdrop, out)
    });
    let (backdrop, out) = scroll.inner;
    let galley = out.galley.clone();
    let rows = &galley.rows;
    let row_y = |i: usize| out.galley_pos.y + rows[i].pos.y;
    let row_h = |i: usize| rows[i].height();

    // a wrapped line takes several rows, the numbers and the diagnostics count lines of the file
    let ends: Vec<bool> = rows.iter().map(|r| r.ends_with_newline).collect();
    let starts = line_starts(&ends);
    let line_of_row = |row: usize| starts.partition_point(|&s| s <= row).max(1);

    let cursor_row = out.cursor_range.map(|r| {
        let c = galley.layout_from_cursor(r.primary);
        (c.row, usize::from(c.column))
    });
    if let Some((row, col)) = cursor_row {
        let line = line_of_row(row);
        let first = starts.get(line - 1).copied().unwrap_or(0);
        let before: usize = (first..row.min(rows.len())).map(|j| usize::from(rows[j].char_count_including_newline())).sum();
        doc.cursor = (line, before + col + 1);
    }

    let mut backs: Vec<Shape> = Vec::new();
    if let Some((row, _)) = cursor_row.filter(|(r, _)| view.current_line && *r < rows.len()) {
        let r = Rect::from_min_size(pos2(body.left(), row_y(row)), vec2(body.width(), row_h(row)));
        backs.push(Shape::rect_filled(r, 0, p.current_line));
    }
    for issue in issues.iter().filter(|i| i.line > 0 && i.severity != Severity::Note) {
        if let Some(&row) = starts.get(issue.line as usize - 1) {
            let r = Rect::from_min_size(pos2(body.left(), row_y(row)), vec2(body.width(), row_h(row)));
            backs.push(Shape::rect_filled(r, 0, severity_color(&p, issue.severity).gamma_multiply(0.13)));
        }
    }
    child.painter().set(backdrop, Shape::Vec(backs));

    let gp = ui.painter_at(gutter);
    let current = cursor_row.map(|(r, _)| line_of_row(r));
    for (n, &i) in starts.iter().enumerate().filter(|_| view.line_numbers) {
        let y = row_y(i);
        if y + row_h(i) < gutter.top() || y > gutter.bottom() {
            continue;
        }
        let color = if current == Some(n + 1) { p.text } else { p.faint };
        gp.text(pos2(gutter.right() - 12.0, y + row_h(i) / 2.0), egui::Align2::RIGHT_CENTER, (n + 1).to_string(), FontId::monospace((view.font_size - 1.5).max(8.0)), color);
    }
    let bp = ui.painter_at(scroll.inner_rect);
    let mut placed: Vec<usize> = Vec::new();
    for issue in issues.iter().filter(|i| i.line > 0 && i.severity != Severity::Note) {
        let Some(&row) = starts.get(issue.line as usize - 1) else { continue };
        let y = row_y(row);
        let color = severity_color(&p, issue.severity);
        let icon = if issue.severity == Severity::Error { Icon::Error } else { Icon::Warning };
        let mark = Rect::from_center_size(pos2(gutter.left() + 12.0, y + row_h(row) / 2.0), vec2(13.0, 13.0));
        icons::paint(&gp, icon, mark, color);
        let tip = ui.interact(mark.expand(3.0).intersect(gutter), egui::Id::unique(("mark", doc.id, issue.line, issue.column)), Sense::hover());
        tip.on_hover_text(&issue.message);
        if view.inline_issues && !placed.contains(&row) {
            placed.push(row);
            let text: String = issue.message.chars().take(90).collect();
            let g = bp.layout_no_wrap(text, FontId::proportional(11.5), Color32::WHITE);
            let size = g.size() + vec2(14.0, 4.0);
            let r = Rect::from_min_size(pos2(scroll.inner_rect.right() - size.x - 14.0, y + (row_h(row) - size.y) / 2.0), size);
            bp.rect_filled(r, CornerRadius::same(5), color.gamma_multiply(0.92));
            bp.galley(r.center() - g.size() / 2.0, g, Color32::WHITE);
        }
    }

    if let Some(line) = jump {
        let row = starts.get((line as usize).saturating_sub(1)).copied().unwrap_or(rows.len().saturating_sub(1));
        let target = Rect::from_min_size(pos2(body.left(), row_y(row)), vec2(40.0, row_h(row)));
        child.scroll_to_rect(target, Some(Align::Center));
    }
    Output { changed: out.response.changed() }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("meow-doc-{}-{}", tag, std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn normalize_trims_and_ends_the_file_only_when_asked() {
        let text = "a  \n\tb\t \r\nc   ";
        assert_eq!(normalize(text, false, false), text);
        assert_eq!(normalize(text, true, false), "a\n\tb\r\nc");
        assert_eq!(normalize(text, false, true), "a  \n\tb\t \r\nc   \n");
        assert_eq!(normalize(text, true, true), "a\n\tb\r\nc\n");
        // an empty file stays empty, and an end that is already there is not doubled
        assert_eq!(normalize("", true, true), "");
        assert_eq!(normalize("x\n", true, true), "x\n");
        // spaces inside a line and indentation are left alone
        assert_eq!(normalize("  a  b  \n", true, false), "  a  b\n");
    }

    #[test]
    fn replace_chars_counts_characters_not_bytes() {
        let mut t = "кот и пёс".to_string();
        let at = replace_chars(&mut t, 4, 4, "--");
        assert_eq!((t.as_str(), at), ("кот --и пёс", 6));
        // a selection is replaced, whichever end it was dragged from
        let mut t = "abcdef".to_string();
        assert_eq!(replace_chars(&mut t, 4, 1, "  "), 3);
        assert_eq!(t, "a  ef");
        // the end of the text and past it
        let mut t = "ab".to_string();
        assert_eq!(replace_chars(&mut t, 2, 2, "!"), 3);
        assert_eq!(replace_chars(&mut t, 99, 99, "?"), 100);
        assert_eq!(t, "ab!?");
    }

    #[test]
    fn line_starts_skip_the_rows_a_wrap_made() {
        // rows: 0 ends a line, 1 and 2 are one wrapped line, 3 is the empty row after a trailing newline
        assert_eq!(line_starts(&[true, false, true, false]), [0, 1, 3]);
        assert_eq!(line_starts(&[false]), [0]);
        assert_eq!(line_starts(&[]), Vec::<usize>::new());
        // without wrapping every row starts a line
        assert_eq!(line_starts(&[true, true, true, false]), [0, 1, 2, 3]);
    }

    #[test]
    fn line_start_as_a_character_index() {
        assert_eq!(char_index_of_line("ab\ncd\nef", 1), 0);
        assert_eq!(char_index_of_line("ab\ncd\nef", 2), 3);
        assert_eq!(char_index_of_line("ab\ncd\nef", 3), 6);
        // multibyte characters count once
        assert_eq!(char_index_of_line("кот\nx", 2), 4);
        // past the end lands on the end
        assert_eq!(char_index_of_line("ab\ncd", 9), 5);
    }

    #[test]
    fn open_and_save_round_trip_keeps_the_mode() {
        let d = tmp("save");
        let f = d.join("run.sh");
        std::fs::write(&f, "echo 1\n").unwrap();
        #[cfg(unix)]
        std::fs::set_permissions(&f, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        let mut doc = Doc::open(1, f.clone()).unwrap();
        assert_eq!(doc.lang, Lang::Shell);
        doc.text.push_str("echo 2\n");
        doc.dirty = true;
        doc.save(false, false).unwrap();
        assert!(!doc.dirty);
        assert_eq!(std::fs::read_to_string(&f).unwrap(), "echo 1\necho 2\n");
        #[cfg(unix)]
        assert_eq!(std::os::unix::fs::PermissionsExt::mode(&std::fs::metadata(&f).unwrap().permissions()) & 0o777, 0o755);
        assert!(!d.join("run.meow-tmp").exists(), "no temp file is left behind");
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn binary_and_huge_files_go_to_the_viewer_and_a_missing_one_is_refused() {
        let d = tmp("refuse");
        std::fs::write(d.join("bin"), [0xffu8, 0xfe, 0x00, 0x80]).unwrap();
        match Doc::open(1, d.join("bin")).unwrap().preview {
            Some(crate::preview::Preview::Binary { why, .. }) => assert!(why.contains("utf-8"), "{}", why),
            _ => panic!("a binary file goes to the viewer"),
        }
        assert!(Doc::open(1, d.join("none")).err().unwrap().contains("none"));
        let big = std::fs::File::create(d.join("big")).unwrap();
        big.set_len(MAX_BYTES + 1).unwrap();
        match Doc::open(1, d.join("big")).unwrap().preview {
            Some(crate::preview::Preview::Binary { why, .. }) => assert!(why.contains("MiB"), "{}", why),
            _ => panic!("a huge file goes to the viewer"),
        }
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn a_failed_save_keeps_the_document_dirty() {
        let d = tmp("failsave");
        let mut doc = Doc::open(1, {
            std::fs::write(d.join("a.txt"), "x").unwrap();
            d.join("a.txt")
        })
        .unwrap();
        doc.dirty = true;
        std::fs::remove_dir_all(&d).unwrap();
        assert!(doc.save(false, false).is_err());
        assert!(doc.dirty);
    }
}
