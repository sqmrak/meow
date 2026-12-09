use crate::preview;
use crate::theme::Palette;
use eframe::egui::{self, Stroke, pos2, vec2, Align, Color32, CornerRadius, FontId, Frame, Margin, Rect, RichText, ColorImage, ScrollArea, Sense, TextureHandle, Ui, UiBuilder};
use pulldown_cmark::{BlockQuoteKind, Event, HeadingLevel, Options, Parser, Tag, TagEnd};
use std::collections::hash_map::DefaultHasher;
use std::collections::HashMap;
use std::hash::{Hash, Hasher};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::mpsc::{self, Receiver, TryRecvError};

// the column of text stays this wide on a wide window, like the readme page of a forge
const MAX_COLUMN: f32 = 880.0;
const BODY: f32 = 14.5;

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Style {
    pub bold: bool,
    pub italic: bool,
    pub strike: bool,
    pub code: bool,
    pub link: Option<String>,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Inline {
    Text(String, Style),
    Image { src: String, alt: String, width: Option<f32>, link: Option<String> },
    Break,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Item {
    pub checked: Option<bool>,
    pub blocks: Vec<Block>,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Block {
    Heading { level: u8, items: Vec<Inline>, center: bool },
    Para { items: Vec<Inline>, center: bool },
    Code(String),
    Quote { alert: Option<&'static str>, blocks: Vec<Block> },
    List { start: Option<u64>, items: Vec<Item> },
    Rule,
    Table { head: Vec<Vec<Inline>>, rows: Vec<Vec<Vec<Inline>>> },
}

enum Level {
    Root(Vec<Block>),
    Quote(Option<&'static str>, Vec<Block>),
    List(Option<u64>, Vec<Item>),
    Item(Option<bool>, Vec<Block>),
}

struct Builder {
    stack: Vec<Level>,
    items: Vec<Inline>,
    style: Style,
    links: Vec<Option<String>>,
    heading: Option<u8>,
    center: bool,
    code: Option<String>,
    image: Option<(String, String)>,
    head: Vec<Vec<Inline>>,
    rows: Vec<Vec<Vec<Inline>>>,
    row: Vec<Vec<Inline>>,
    table: bool,
    in_comment: bool,
}

pub fn parse(text: &str) -> Vec<Block> {
    let opts = Options::ENABLE_TABLES | Options::ENABLE_STRIKETHROUGH | Options::ENABLE_TASKLISTS | Options::ENABLE_GFM | Options::ENABLE_YAML_STYLE_METADATA_BLOCKS;
    let mut b = Builder {
        stack: vec![Level::Root(Vec::new())],
        items: Vec::new(),
        style: Style::default(),
        links: Vec::new(),
        heading: None,
        center: false,
        code: None,
        image: None,
        head: Vec::new(),
        rows: Vec::new(),
        row: Vec::new(),
        table: false,
        in_comment: false,
    };
    let mut meta = false;
    for ev in Parser::new_ext(text, opts) {
        match ev {
            Event::Start(Tag::MetadataBlock(_)) => meta = true,
            Event::End(TagEnd::MetadataBlock(_)) => meta = false,
            _ if meta => {}
            Event::Start(tag) => b.start(tag),
            Event::End(tag) => b.end(tag),
            Event::Text(t) => b.text(&t),
            Event::Code(t) => {
                let was = b.style.code;
                b.style.code = true;
                b.push_text(&t);
                b.style.code = was;
            }
            Event::Html(h) | Event::InlineHtml(h) => b.html(&h),
            Event::SoftBreak => b.push_text(" "),
            Event::HardBreak => b.items.push(Inline::Break),
            Event::Rule => {
                b.flush();
                b.push_block(Block::Rule);
            }
            Event::TaskListMarker(done) => {
                if let Some(Level::Item(c, _)) = b.stack.last_mut() {
                    *c = Some(done);
                }
            }
            _ => {}
        }
    }
    b.flush();
    match b.stack.pop() {
        Some(Level::Root(blocks)) => blocks,
        _ => Vec::new(),
    }
}

fn alert_name(k: BlockQuoteKind) -> &'static str {
    match k {
        BlockQuoteKind::Note => "Note",
        BlockQuoteKind::Tip => "Tip",
        BlockQuoteKind::Important => "Important",
        BlockQuoteKind::Warning => "Warning",
        BlockQuoteKind::Caution => "Caution",
    }
}

impl Builder {
    fn push_block(&mut self, block: Block) {
        match self.stack.last_mut() {
            Some(Level::Root(v)) | Some(Level::Quote(_, v)) | Some(Level::Item(_, v)) => v.push(block),
            // a list holds items only, a stray block goes into a fresh item
            Some(Level::List(_, items)) => items.push(Item { checked: None, blocks: vec![block] }),
            None => {}
        }
    }

    fn push_text(&mut self, t: &str) {
        if t.is_empty() {
            return;
        }
        if let Some((_, alt)) = self.image.as_mut() {
            alt.push_str(t);
            return;
        }
        if let Some(Inline::Text(prev, style)) = self.items.last_mut() {
            if *style == self.style {
                prev.push_str(t);
                return;
            }
        }
        self.items.push(Inline::Text(t.to_string(), self.style.clone()));
    }

    fn text(&mut self, t: &str) {
        match self.code.as_mut() {
            Some(c) => c.push_str(t),
            None => self.push_text(t),
        }
    }

    // the inline run so far becomes a paragraph or a heading, whitespace at its ends goes
    fn flush(&mut self) {
        let mut items = std::mem::take(&mut self.items);
        if let Some(Inline::Text(t, _)) = items.first_mut() {
            *t = t.trim_start().to_string();
        }
        if let Some(Inline::Text(t, _)) = items.last_mut() {
            *t = t.trim_end().to_string();
        }
        items.retain(|i| !matches!(i, Inline::Text(t, _) if t.is_empty()));
        while matches!(items.last(), Some(Inline::Break)) {
            items.pop();
        }
        if items.is_empty() {
            return;
        }
        let block = match self.heading {
            Some(level) => Block::Heading { level, items, center: self.center },
            None => Block::Para { items, center: self.center },
        };
        self.push_block(block);
    }

    fn start(&mut self, tag: Tag) {
        match tag {
            Tag::Paragraph => self.flush(),
            Tag::Heading { level, .. } => {
                self.flush();
                self.heading = Some(match level {
                    HeadingLevel::H1 => 1,
                    HeadingLevel::H2 => 2,
                    HeadingLevel::H3 => 3,
                    HeadingLevel::H4 => 4,
                    HeadingLevel::H5 => 5,
                    HeadingLevel::H6 => 6,
                });
            }
            Tag::BlockQuote(kind) => {
                self.flush();
                self.stack.push(Level::Quote(kind.map(alert_name), Vec::new()));
            }
            Tag::CodeBlock(_) => {
                self.flush();
                self.code = Some(String::new());
            }
            Tag::List(start) => {
                self.flush();
                self.stack.push(Level::List(start, Vec::new()));
            }
            Tag::Item => {
                self.flush();
                self.stack.push(Level::Item(None, Vec::new()));
            }
            Tag::Table(_) => {
                self.flush();
                self.table = true;
                self.head.clear();
                self.rows.clear();
            }
            Tag::TableHead | Tag::TableRow => self.row.clear(),
            Tag::TableCell => self.items.clear(),
            Tag::Emphasis => self.style.italic = true,
            Tag::Strong => self.style.bold = true,
            Tag::Strikethrough => self.style.strike = true,
            Tag::Link { dest_url, .. } => {
                self.links.push(self.style.link.take());
                self.style.link = Some(dest_url.to_string());
            }
            Tag::Image { dest_url, .. } => self.image = Some((dest_url.to_string(), String::new())),
            _ => {}
        }
    }

    fn end(&mut self, tag: TagEnd) {
        match tag {
            TagEnd::Paragraph => self.flush(),
            TagEnd::Heading(_) => {
                self.flush();
                self.heading = None;
            }
            TagEnd::BlockQuote(_) => {
                self.flush();
                if let Some(Level::Quote(alert, blocks)) = self.stack.pop() {
                    self.push_block(Block::Quote { alert, blocks });
                }
            }
            TagEnd::CodeBlock => {
                if let Some(text) = self.code.take() {
                    self.push_block(Block::Code(text.trim_end_matches('\n').to_string()));
                }
            }
            TagEnd::List(_) => {
                self.flush();
                if let Some(Level::List(start, items)) = self.stack.pop() {
                    self.push_block(Block::List { start, items });
                }
            }
            TagEnd::Item => {
                self.flush();
                if let Some(Level::Item(checked, blocks)) = self.stack.pop() {
                    if let Some(Level::List(_, items)) = self.stack.last_mut() {
                        items.push(Item { checked, blocks });
                    }
                }
            }
            TagEnd::TableCell => {
                let cell = std::mem::take(&mut self.items);
                self.row.push(cell);
            }
            TagEnd::TableHead => self.head = std::mem::take(&mut self.row),
            TagEnd::TableRow => {
                let row = std::mem::take(&mut self.row);
                self.rows.push(row);
            }
            TagEnd::Table => {
                self.table = false;
                let head = std::mem::take(&mut self.head);
                let rows = std::mem::take(&mut self.rows);
                self.push_block(Block::Table { head, rows });
            }
            TagEnd::Emphasis => self.style.italic = false,
            TagEnd::Strong => self.style.bold = false,
            TagEnd::Strikethrough => self.style.strike = false,
            TagEnd::Link => self.style.link = self.links.pop().flatten(),
            TagEnd::Image => {
                if let Some((src, alt)) = self.image.take() {
                    self.items.push(Inline::Image { src, alt, width: None, link: self.style.link.clone() });
                }
            }
            _ => {}
        }
    }

    // raw html in a readme is mostly a centered banner, badges and a bold line: the tags that carry that are
    // honored, the rest is dropped and its text stays
    fn html(&mut self, raw: &str) {
        let mut rest = raw;
        while !rest.is_empty() {
            if self.in_comment {
                match rest.find("-->") {
                    Some(end) => {
                        self.in_comment = false;
                        rest = &rest[end + 3..];
                        continue;
                    }
                    None => return,
                }
            }
            let Some(open) = rest.find('<') else {
                self.html_text(rest);
                return;
            };
            self.html_text(&rest[..open]);
            rest = &rest[open..];
            if rest.starts_with("<!--") {
                self.in_comment = true;
                rest = &rest[4..];
                continue;
            }
            let Some(close) = rest.find('>') else {
                self.html_text(rest);
                return;
            };
            self.tag(&rest[1..close]);
            rest = &rest[close + 1..];
        }
    }

    fn html_text(&mut self, t: &str) {
        if t.is_empty() {
            return;
        }
        let mut s = String::new();
        let mut space = false;
        for c in t.chars() {
            if c.is_whitespace() {
                space = true;
                continue;
            }
            if space && (!s.is_empty() || !self.items.is_empty()) {
                s.push(' ');
            }
            space = false;
            s.push(c);
        }
        if space && !s.is_empty() {
            s.push(' ');
        }
        let s = s.replace("&nbsp;", "\u{a0}").replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", "\"").replace("&#39;", "'").replace("&amp;", "&");
        self.push_text(&s);
    }

    fn tag(&mut self, inner: &str) {
        let inner = inner.trim().trim_end_matches('/').trim_end();
        let (closing, inner) = match inner.strip_prefix('/') {
            Some(r) => (true, r),
            None => (false, inner),
        };
        let name_end = inner.find(|c: char| c.is_whitespace()).unwrap_or(inner.len());
        let name = inner[..name_end].to_ascii_lowercase();
        let attrs = &inner[name_end..];
        match name.as_str() {
            "p" | "div" => {
                self.flush();
                self.center = !closing && attr(attrs, "align").is_some_and(|a| a.eq_ignore_ascii_case("center"));
            }
            "h1" | "h2" | "h3" | "h4" | "h5" | "h6" => {
                self.flush();
                if closing {
                    self.heading = None;
                } else {
                    self.heading = name[1..].parse().ok();
                    self.center = attr(attrs, "align").is_some_and(|a| a.eq_ignore_ascii_case("center"));
                }
            }
            "br" => self.items.push(Inline::Break),
            "b" | "strong" => self.style.bold = !closing,
            "i" | "em" => self.style.italic = !closing,
            "s" | "del" | "strike" => self.style.strike = !closing,
            "code" | "kbd" | "tt" => self.style.code = !closing,
            "a" => {
                if closing {
                    self.style.link = self.links.pop().flatten();
                } else {
                    self.links.push(self.style.link.take());
                    self.style.link = attr(attrs, "href");
                }
            }
            "img" => {
                if let Some(src) = attr(attrs, "src") {
                    let alt = attr(attrs, "alt").unwrap_or_default();
                    let width = attr(attrs, "width").and_then(|w| w.trim_end_matches("px").parse::<f32>().ok()).filter(|w| *w > 0.0);
                    self.items.push(Inline::Image { src, alt, width, link: self.style.link.clone() });
                }
            }
            _ => {}
        }
    }
}

// the value of name="..." or name='...' or name=value in the attribute text of a tag
fn attr(attrs: &str, name: &str) -> Option<String> {
    let lower = attrs.to_ascii_lowercase();
    let mut from = 0;
    while let Some(at) = lower[from..].find(name) {
        let start = from + at;
        from = start + name.len();
        let before_ok = start == 0 || lower.as_bytes()[start - 1].is_ascii_whitespace();
        let after = attrs[from..].trim_start();
        if !before_ok || !after.starts_with('=') {
            continue;
        }
        let value = after[1..].trim_start();
        let (quote, body) = match value.chars().next() {
            Some(q @ ('"' | '\'')) => (Some(q), &value[1..]),
            _ => (None, value),
        };
        let end = match quote {
            Some(q) => body.find(q)?,
            None => body.find(|c: char| c.is_whitespace()).unwrap_or(body.len()),
        };
        return Some(body[..end].to_string());
    }
    None
}

type Decoded = Result<(u32, u32, ColorImage), String>;

enum Img {
    Loaded(TextureHandle, [f32; 2]),
    Failed(String),
    // a remote picture on its way, the thread that fetches it wakes the window when it is done
    Pending(Receiver<Decoded>),
}

// pictures fetched for one page, a hostile page cannot start an endless number of downloads
const MAX_REMOTE: usize = 24;
const MAX_REMOTE_BYTES: usize = 16 * 1024 * 1024;

// the rendered form of one markdown document, kept with the document so it is parsed once per text
#[derive(Default)]
pub struct View {
    pub on: bool,
    key: Option<u64>,
    blocks: Vec<Block>,
    images: HashMap<String, Img>,
}

impl View {
    fn sync(&mut self, text: &str) {
        let mut h = DefaultHasher::new();
        text.hash(&mut h);
        let key = h.finish();
        if self.key != Some(key) {
            self.blocks = parse(text);
            self.key = Some(key);
        }
    }
}

pub fn is_markdown(path: &Path) -> bool {
    path.extension().and_then(|e| e.to_str()).is_some_and(|e| matches!(e.to_ascii_lowercase().as_str(), "md" | "markdown" | "mdown"))
}

// the path of a picture named by a readme, taken from the folder of the readme. an absolute path or another
// scheme is not a project file
fn local_path(base: &Path, src: &str) -> Result<PathBuf, String> {
    if src.contains("://") || src.starts_with("data:") {
        return Err("not a project file".to_string());
    }
    let clean = src.split(['?', '#']).next().unwrap_or(src);
    let decoded = percent_decode(clean);
    let rel = Path::new(&decoded);
    if rel.is_absolute() {
        return Err("an absolute path is not a project file".to_string());
    }
    Ok(base.join(rel))
}

fn is_remote(src: &str) -> bool {
    src.starts_with("https://") || src.starts_with("http://")
}

fn percent_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() {
            if let Some(v) = std::str::from_utf8(&b[i + 1..i + 3]).ok().and_then(|h| u8::from_str_radix(h, 16).ok()) {
                out.push(v);
                i += 3;
                continue;
            }
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn load_local(ctx: &egui::Context, base: &Path, src: &str) -> Img {
    let path = match local_path(base, src) {
        Ok(p) => p,
        Err(e) => return Img::Failed(e),
    };
    match std::fs::metadata(&path) {
        Ok(m) if m.len() > preview::MAX_IMAGE_BYTES => return Img::Failed("the picture is too big".to_string()),
        Ok(_) => {}
        Err(e) => return Img::Failed(e.to_string()),
    }
    match preview::decode(&path) {
        Ok((w, h, _, pixels)) => texture(ctx, &path.display().to_string(), w, h, pixels),
        Err(e) => Img::Failed(e),
    }
}

fn texture(ctx: &egui::Context, name: &str, w: u32, h: u32, pixels: ColorImage) -> Img {
    Img::Loaded(ctx.load_texture(format!("md-{}", name), pixels, crate::theme::IMAGE_FILTER), [w as f32, h as f32])
}

// the bytes of a remote picture. curl does the tls with the trust roots of the system, a redirect may only go
// to https, the time and the size are bounded. what comes back is checked by the decoder, a captive portal page
// is not a picture
fn fetch(url: &str) -> Result<Vec<u8>, String> {
    if url.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err("bad address".to_string());
    }
    let out = Command::new("curl")
        .args(["--silent", "--show-error", "--fail", "--location", "--max-redirs", "5", "--proto", "=https,http", "--proto-redir", "=https"])
        .args(["--max-time", "20", "--max-filesize", &MAX_REMOTE_BYTES.to_string(), "--user-agent", "meow", "--url", url])
        .output()
        .map_err(|e| format!("cannot run curl: {}", e))?;
    if !out.status.success() {
        let why = String::from_utf8_lossy(&out.stderr);
        return Err(why.trim().lines().last().unwrap_or("download failed").to_string());
    }
    if out.stdout.len() > MAX_REMOTE_BYTES {
        return Err("the picture is too big".to_string());
    }
    Ok(out.stdout)
}

fn start_remote(ctx: &egui::Context, src: &str) -> Img {
    let (tx, rx) = mpsc::channel();
    let ctx = ctx.clone();
    let url = src.to_string();
    std::thread::spawn(move || {
        let done = fetch(&url).and_then(|bytes| preview::decode_bytes(&bytes)).map(|(w, h, _, px)| (w, h, px));
        // the window may be gone, nobody reads the answer then
        let _ = tx.send(done);
        ctx.request_repaint();
    });
    Img::Pending(rx)
}

struct Cx<'a> {
    p: Palette,
    base: &'a Path,
    images: &'a mut HashMap<String, Img>,
    link: Option<String>,
    n: usize,
}

// draws the document into the area of the editor, returns the link that was clicked
pub fn show(ui: &mut Ui, text: &str, base: &Path, view: &mut View) -> Option<String> {
    view.sync(text);
    let p = Palette::of(ui);
    let area = ui.max_rect();
    ui.painter().rect_filled(area, 0, p.card);
    let mut cx = Cx { p, base, images: &mut view.images, link: None, n: 0 };
    let blocks = &view.blocks;
    ScrollArea::vertical().id_salt("markdown").auto_shrink([false, false]).show(ui, |ui| {
        let width = (ui.available_width() - 56.0).clamp(120.0, MAX_COLUMN);
        let left = ui.max_rect().center().x - width / 2.0;
        let col = Rect::from_min_size(pos2(left, ui.cursor().top() + 24.0), vec2(width, 0.0));
        ui.scope_builder(UiBuilder::new().max_rect(col), |ui| {
            ui.spacing_mut().item_spacing = vec2(0.0, 10.0);
            ui.set_width(width);
            cx.blocks(ui, blocks);
            ui.add_space(40.0);
        });
    });
    cx.link
}

impl Cx<'_> {
    fn blocks(&mut self, ui: &mut Ui, blocks: &[Block]) {
        for b in blocks {
            self.n += 1;
            self.block(ui, b);
        }
    }

    fn block(&mut self, ui: &mut Ui, block: &Block) {
        let p = self.p.clone();
        match block {
            Block::Heading { level, items, center } => {
                let size = [30.0, 24.0, 19.0, 16.5, 15.0, 14.0][(*level as usize).clamp(1, 6) - 1];
                if *level <= 2 {
                    ui.add_space(6.0);
                }
                let strong: Vec<Inline> = items.iter().map(|i| bold(i)).collect();
                self.inlines(ui, &strong, size, *center);
                if *level <= 2 {
                    let (r, _) = ui.allocate_exact_size(vec2(ui.available_width(), 1.0), Sense::hover());
                    ui.painter().rect_filled(r, 0, p.border);
                }
            }
            Block::Para { items, center } => self.inlines(ui, items, BODY, *center),
            Block::Code(text) => {
                let id = ("md-code", self.n);
                Frame::new().fill(p.field).corner_radius(CornerRadius::same(6)).inner_margin(Margin::same(10)).show(ui, |ui| {
                    ui.set_width(ui.available_width());
                    ScrollArea::horizontal().id_salt(id).auto_shrink([false, true]).show(ui, |ui| {
                        ui.add(egui::Label::new(RichText::new(text).monospace().size(13.0).color(p.text)).wrap_mode(egui::TextWrapMode::Extend));
                    });
                });
            }
            Block::Quote { alert, blocks } => {
                let color = match *alert {
                    Some("Tip") => p.success,
                    Some("Warning") => p.warning,
                    Some("Caution") => p.error,
                    Some("Important") => p.tertiary,
                    _ => p.accent,
                };
                let bar = if alert.is_some() { color } else { p.border };
                let r = Frame::new().inner_margin(Margin { left: 14, right: 0, top: 2, bottom: 2 }).show(ui, |ui| {
                    ui.set_width(ui.available_width());
                    if let Some(name) = alert {
                        ui.label(RichText::new(*name).strong().size(BODY).color(color));
                    }
                    self.blocks(ui, blocks);
                });
                let rect = r.response.rect;
                ui.painter().rect_filled(Rect::from_min_max(rect.left_top(), pos2(rect.left() + 3.0, rect.bottom())), 1, bar);
            }
            Block::List { start, items } => {
                ui.scope(|ui| {
                ui.spacing_mut().item_spacing.y = 4.0;
                for (i, item) in items.iter().enumerate() {
                    let marker = match (item.checked, start) {
                        (Some(true), _) => "[x]".to_string(),
                        (Some(false), _) => "[ ]".to_string(),
                        (None, Some(s)) => format!("{}.", s + i as u64),
                        (None, None) => "\u{2022}".to_string(),
                    };
                    ui.horizontal_top(|ui| {
                        ui.spacing_mut().item_spacing = vec2(0.0, 6.0);
                        ui.add_space(8.0);
                        ui.allocate_ui_with_layout(vec2(24.0, 18.0), egui::Layout::right_to_left(Align::TOP), |ui| {
                            ui.label(RichText::new(marker).size(BODY).color(p.dim));
                        });
                        ui.add_space(8.0);
                        ui.vertical(|ui| {
                            ui.spacing_mut().item_spacing.y = 6.0;
                            self.blocks(ui, &item.blocks);
                        });
                    });
                }
                });
            }
            Block::Rule => {
                ui.add_space(4.0);
                let (r, _) = ui.allocate_exact_size(vec2(ui.available_width(), 1.0), Sense::hover());
                ui.painter().rect_filled(r, 0, p.border);
            }
            Block::Table { head, rows } => {
                let cols = rows.iter().map(|r| r.len()).chain([head.len()]).max().unwrap_or(0);
                if cols == 0 {
                    return;
                }
                egui::Grid::new(("md-table", self.n)).striped(true).num_columns(cols).spacing([18.0, 7.0]).show(ui, |ui| {
                    let heads: Vec<Vec<Inline>> = head.iter().map(|c| c.iter().map(bold).collect()).collect();
                    for row in std::iter::once(&heads).chain(rows.iter()) {
                        for c in 0..cols {
                            match row.get(c) {
                                Some(cell) => self.inlines(ui, cell, BODY, false),
                                None => {
                                    ui.label("");
                                }
                            }
                        }
                        ui.end_row();
                    }
                });
            }
        }
    }

    // a paragraph: the lines between hard breaks, each one centered when it fits and wrapped from the left otherwise
    fn inlines(&mut self, ui: &mut Ui, items: &[Inline], size: f32, center: bool) {
        for line in items.split(|i| matches!(i, Inline::Break)) {
            if line.is_empty() {
                ui.add_space(size);
                continue;
            }
            let lead = if center { self.centered_lead(ui, line, size) } else { None };
            match lead {
                Some(space) => {
                    ui.horizontal(|ui| {
                        ui.spacing_mut().item_spacing = vec2(0.0, 2.0);
                        ui.add_space(space);
                        for item in line {
                            self.inline(ui, item, size);
                        }
                    });
                }
                None if center && line.iter().all(|i| matches!(i, Inline::Text(..))) => self.centered_text(ui, line, size),
                None => {
                    ui.horizontal_wrapped(|ui| {
                        ui.spacing_mut().item_spacing = vec2(0.0, 2.0);
                        for item in line {
                            self.inline(ui, item, size);
                        }
                    });
                }
            }
        }
    }

    // text too long for one line, wrapped with every row centered. one galley holds all the runs, so a click is
    // mapped back to the run under the pointer to follow its link
    fn centered_text(&mut self, ui: &mut Ui, line: &[Inline], size: f32) {
        let mut job = egui::text::LayoutJob::default();
        job.wrap.max_width = ui.available_width();
        job.halign = Align::Center;
        // the first char of every run, to find the run behind a cursor
        let mut starts = Vec::new();
        let mut chars = 0;
        for item in line {
            let Inline::Text(t, style) = item else { continue };
            let color = if style.link.is_some() { self.p.accent } else if style.bold { self.p.text } else { body_color(&self.p) };
            let mut fmt = egui::text::TextFormat::simple(text_font(style, size), color);
            fmt.italics = style.italic;
            if style.strike {
                fmt.strikethrough = Stroke::new(1.0, color);
            }
            if style.link.is_some() {
                fmt.underline = Stroke::new(1.0, color);
            }
            if style.code {
                fmt.background = self.p.field;
            }
            starts.push((chars, style.link.clone()));
            chars += t.chars().count();
            job.append(t, 0.0, fmt);
        }
        let galley = ui.painter().layout_job(job);
        let (rect, resp) = ui.allocate_exact_size(vec2(galley.size().x.max(ui.available_width()), galley.size().y), Sense::click());
        ui.painter().galley(pos2(rect.center().x, rect.top()), galley.clone(), self.p.text);
        let under = resp.hover_pos().and_then(|pos| {
            let at = galley.cursor_from_pos(pos - pos2(rect.center().x, rect.top())).index;
            starts.iter().rev().find(|(s, _)| *s <= usize::from(at)).and_then(|(_, l)| l.clone())
        });
        if let Some(url) = under {
            ui.output_mut(|o| o.cursor_icon = egui::CursorIcon::PointingHand);
            if resp.clicked() {
                self.link = Some(url);
            }
        }
    }

    // the space to the left of a line that centers it, none when the line is wider than the column
    fn centered_lead(&mut self, ui: &Ui, line: &[Inline], size: f32) -> Option<f32> {
        let avail = ui.available_width();
        let mut total = 0.0;
        for item in line {
            total += match item {
                Inline::Text(t, style) => ui.painter().layout_no_wrap(t.clone(), text_font(style, size), self.p.text).size().x,
                Inline::Image { src, alt, width, .. } => match self.picture(ui.ctx(), src, *width, avail) {
                    Some((_, dims)) => dims.x,
                    None => ui.painter().layout_no_wrap(placeholder(src, alt), FontId::proportional(size - 1.0), self.p.faint).size().x,
                },
                Inline::Break => 0.0,
            };
        }
        (total <= avail).then(|| (avail - total) / 2.0)
    }

    fn picture(&mut self, ctx: &egui::Context, src: &str, width: Option<f32>, avail: f32) -> Option<(egui::TextureId, egui::Vec2)> {
        let img = match self.images.get(src) {
            Some(i) => i,
            None => {
                let loaded = if is_remote(src) {
                    if self.images.keys().filter(|k| is_remote(k)).count() >= MAX_REMOTE {
                        Img::Failed("too many remote pictures on the page".to_string())
                    } else {
                        start_remote(ctx, src)
                    }
                } else {
                    load_local(ctx, self.base, src)
                };
                self.images.entry(src.to_string()).or_insert(loaded)
            }
        };
        if let Img::Pending(rx) = img {
            let arrived = match rx.try_recv() {
                Ok(done) => Some(done),
                Err(TryRecvError::Empty) => None,
                Err(TryRecvError::Disconnected) => Some(Err("the download stopped".to_string())),
            };
            if let Some(done) = arrived {
                let next = match done {
                    Ok((w, h, px)) => texture(ctx, src, w, h, px),
                    Err(e) => Img::Failed(e),
                };
                self.images.insert(src.to_string(), next);
            }
        }
        let img = self.images.get(src)?;
        match img {
            Img::Loaded(tex, [w, h]) => {
                let target = width.unwrap_or(*w).min(avail).max(1.0);
                Some((tex.id(), vec2(target, target * h / w)))
            }
            Img::Failed(_) | Img::Pending(_) => None,
        }
    }

    fn inline(&mut self, ui: &mut Ui, item: &Inline, size: f32) {
        let p = self.p.clone();
        match item {
            Inline::Text(t, style) => {
                // bold has no font of its own here, it is the full text color against a softer body
                let mut rt = RichText::new(t.as_str()).font(text_font(style, size)).color(if style.bold { p.text } else { body_color(&p) });
                if style.italic {
                    rt = rt.italics();
                }
                if style.strike {
                    rt = rt.strikethrough();
                }
                if style.code {
                    rt = rt.background_color(p.field);
                }
                if style.link.is_some() {
                    rt = rt.color(p.accent).underline();
                }
                match &style.link {
                    Some(url) => {
                        let resp = ui.add(egui::Label::new(rt).sense(Sense::click())).on_hover_cursor(egui::CursorIcon::PointingHand).on_hover_text(url);
                        if resp.clicked() {
                            self.link = Some(url.clone());
                        }
                    }
                    None => {
                        ui.label(rt);
                    }
                }
            }
            Inline::Image { src, alt, width, link } => match self.picture(ui.ctx(), src, *width, ui.available_width().max(60.0)) {
                Some((id, dims)) => {
                    let sense = if link.is_some() { Sense::click() } else { Sense::hover() };
                    let (rect, resp) = ui.allocate_exact_size(dims, sense);
                    ui.painter().image(id, rect, Rect::from_min_max(pos2(0.0, 0.0), pos2(1.0, 1.0)), Color32::WHITE);
                    if let Some(url) = link {
                        if resp.on_hover_cursor(egui::CursorIcon::PointingHand).clicked() {
                            self.link = Some(url.clone());
                        }
                    }
                }
                None => {
                    let why = match self.images.get(src) {
                        Some(Img::Failed(e)) => e.clone(),
                        Some(Img::Pending(_)) => "loading".to_string(),
                        _ => String::new(),
                    };
                    ui.label(RichText::new(placeholder(src, alt)).size(size - 1.0).color(p.faint).italics()).on_hover_text(why);
                }
            },
            Inline::Break => {}
        }
    }
}

// what stands where a picture could not be loaded
fn placeholder(src: &str, alt: &str) -> String {
    format!("[{}]", if alt.is_empty() { src } else { alt })
}

fn body_color(p: &Palette) -> Color32 {
    crate::widgets::mix(p.text, p.card, 0.22)
}

fn text_font(style: &Style, size: f32) -> FontId {
    if style.code {
        FontId::monospace(size - 1.0)
    } else {
        FontId::proportional(size)
    }
}

fn bold(i: &Inline) -> Inline {
    match i {
        Inline::Text(t, s) => Inline::Text(t.clone(), Style { bold: true, ..s.clone() }),
        other => other.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn text(t: &str) -> Inline {
        Inline::Text(t.to_string(), Style::default())
    }

    #[test]
    fn a_heading_and_a_paragraph_with_emphasis() {
        let b = parse("# meow\n\nsome **bold** and `code`\n");
        assert_eq!(b.len(), 2);
        assert_eq!(b[0], Block::Heading { level: 1, items: vec![text("meow")], center: false });
        match &b[1] {
            Block::Para { items, .. } => {
                assert_eq!(items.len(), 4);
                assert!(matches!(&items[1], Inline::Text(t, s) if t == "bold" && s.bold));
                assert!(matches!(&items[3], Inline::Text(t, s) if t == "code" && s.code));
            }
            other => panic!("{:?}", other),
        }
    }

    #[test]
    fn the_centered_html_banner_of_a_readme() {
        let b = parse("<p align=\"center\">\n  <img src=\"docs/banner.png\" alt=\"meow\">\n</p>\n\n<p align=\"center\"><b>one line</b></p>\n\ntext\n");
        assert_eq!(b.len(), 3, "{:?}", b);
        match &b[0] {
            Block::Para { items, center } => {
                assert!(*center);
                assert_eq!(items, &vec![Inline::Image { src: "docs/banner.png".into(), alt: "meow".into(), width: None, link: None }]);
            }
            other => panic!("{:?}", other),
        }
        match &b[1] {
            Block::Para { items, center } => {
                assert!(*center);
                assert!(matches!(&items[0], Inline::Text(t, s) if t == "one line" && s.bold));
            }
            other => panic!("{:?}", other),
        }
        assert!(matches!(&b[2], Block::Para { center: false, .. }));
    }

    #[test]
    fn markdown_images_and_linked_badges() {
        let b = parse("[![build](img/b.svg)](https://x.org/ci) ![a b](p%20q.png)\n");
        match &b[0] {
            Block::Para { items, .. } => {
                assert_eq!(items[0], Inline::Image { src: "img/b.svg".into(), alt: "build".into(), width: None, link: Some("https://x.org/ci".into()) });
                assert_eq!(items[2], Inline::Image { src: "p%20q.png".into(), alt: "a b".into(), width: None, link: None });
            }
            other => panic!("{:?}", other),
        }
    }

    #[test]
    fn lists_tasks_code_quotes_rules_and_tables() {
        let src = "- one\n- two\n  - nested\n\n1. a\n2. b\n\n- [x] done\n- [ ] open\n\n```sh\nmeow build\n```\n\n> [!NOTE]\n> careful\n\n---\n\n| a | b |\n|---|---|\n| 1 | 2 |\n";
        let b = parse(src);
        assert!(matches!(&b[0], Block::List { start: None, items } if items.len() == 2 && items[1].blocks.len() == 2));
        assert!(matches!(&b[1], Block::List { start: Some(1), items } if items.len() == 2));
        assert!(matches!(&b[2], Block::List { items, .. } if items[0].checked == Some(true) && items[1].checked == Some(false)));
        assert_eq!(b[3], Block::Code("meow build".into()));
        assert!(matches!(&b[4], Block::Quote { alert: Some("Note"), blocks } if blocks.len() == 1));
        assert_eq!(b[5], Block::Rule);
        match &b[6] {
            Block::Table { head, rows } => {
                assert_eq!((head.len(), rows.len(), rows[0].len()), (2, 1, 2));
            }
            other => panic!("{:?}", other),
        }
    }

    #[test]
    fn html_comments_front_matter_and_unknown_tags_do_not_leak() {
        let b = parse("---\ntitle: x\n---\n\n<!-- hidden\nstill hidden -->\n\n<details><summary>more</summary>\n\nbody\n\n</details>\n");
        let all = format!("{:?}", b);
        assert!(!all.contains("hidden") && !all.contains("title"), "{}", all);
        assert!(all.contains("more") && all.contains("body"), "{}", all);
    }

    #[test]
    fn attribute_forms() {
        assert_eq!(attr(" src=\"a b.png\" alt='x'", "src").as_deref(), Some("a b.png"));
        assert_eq!(attr(" src=\"a\" alt='x'", "alt").as_deref(), Some("x"));
        assert_eq!(attr(" width=40", "width").as_deref(), Some("40"));
        assert_eq!(attr(" data-src=\"a\"", "src"), None);
        assert_eq!(attr(" alt=\"unterminated", "alt"), None);
    }

    #[test]
    fn picture_paths_stay_local() {
        let base = Path::new("/p");
        assert_eq!(local_path(base, "docs/a%20b.png?raw=1").unwrap(), PathBuf::from("/p/docs/a b.png"));
        assert!(local_path(base, "https://x.org/a.png").is_err());
        assert!(local_path(base, "/etc/passwd").is_err());
        assert!(local_path(base, "data:image/png;base64,AA").is_err());
        assert_eq!(percent_decode("a%2"), "a%2");
        assert_eq!(percent_decode("%"), "%");
    }
}
