use crate::settings::CursorStyle;
use crate::theme::Palette;
use eframe::egui::{self, pos2, vec2, Color32, CornerRadius, Event, EventFilter, FontId, Key, Modifiers, Rect, Sense, Stroke, Ui};
use crate::cellart;
use portable_pty::{native_pty_system, Child, CommandBuilder, MasterPty, PtySize};
use std::io::{Read, Write};
use std::num::NonZeroU16;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

const MIN_COLS: u16 = 10;
const MAX_COLS: u16 = 500;
const MIN_ROWS: u16 = 2;
const MAX_ROWS: u16 = 300;
const PAD_X: f32 = 10.0;
const PAD_Y: f32 = 6.0;

pub struct Terminal {
    pub id: u64,
    parser: Arc<Mutex<vt100::Parser>>,
    // shared with the reader thread, which answers the queries of the shell
    writer: Arc<Mutex<Box<dyn Write + Send>>>,
    master: Box<dyn MasterPty + Send>,
    child: Box<dyn Child + Send + Sync>,
    // the reader thread saw the end of the output
    ended: Arc<AtomicBool>,
    size: (u16, u16),
    // anchor and head of the selection, (row, column) on the visible screen
    selection: Option<((u16, u16), (u16, u16))>,
    scroll_carry: f32,
    pub error: Option<String>,
    exit: Option<String>,
    // take the keyboard at the next frame, a new terminal is typed into at once
    want_focus: bool,
}

pub struct Output {
    pub focused: bool,
    pub restart: bool,
}

fn shell() -> String {
    if cfg!(windows) {
        return std::env::var("COMSPEC").unwrap_or_else(|_| "cmd.exe".to_string());
    }
    std::env::var("SHELL").ok().filter(|s| !s.is_empty()).unwrap_or_else(|| "/bin/sh".to_string())
}

fn nz(v: u16) -> NonZeroU16 {
    NonZeroU16::new(v.max(1)).expect("a value of at least one")
}

// replies to the queries a shell sends at startup: fish 4 asks for the device attributes and the cursor
// position and shows no prompt until the device attributes answer comes, vt100 answers nothing
fn answer_queries(out: &[u8], cursor: (u16, u16)) -> Vec<u8> {
    let mut reply = Vec::new();
    let mut i = 0;
    while let Some(at) = out[i..].windows(2).position(|w| w == b"\x1b[").map(|k| k + i) {
        let rest = &out[at + 2..];
        let end = rest.iter().position(|b| (0x40..=0x7e).contains(b)).unwrap_or(rest.len());
        if end < rest.len() {
            match (&rest[..end], rest[end]) {
                (b"" | b"0", b'c') => reply.extend_from_slice(b"\x1b[?62;c"),
                (b">" | b">0", b'c') => reply.extend_from_slice(b"\x1b[>0;0;0c"),
                (b"5", b'n') => reply.extend_from_slice(b"\x1b[0n"),
                (b"6", b'n') => reply.extend_from_slice(format!("\x1b[{};{}R", cursor.0 as u32 + 1, cursor.1 as u32 + 1).as_bytes()),
                _ => {}
            }
        }
        i = at + 2;
    }
    reply
}

impl Terminal {
    // the shell starts in cwd with the environment of this process, which carries the variables of the settings
    pub fn spawn(id: u64, cwd: &Path, ctx: &egui::Context, scrollback: usize) -> Result<Terminal, String> {
        let mut cmd = CommandBuilder::new(shell());
        cmd.cwd(cwd);
        Self::spawn_command(id, cmd, ctx, scrollback)
    }

    pub fn spawn_command(id: u64, mut cmd: CommandBuilder, ctx: &egui::Context, scrollback: usize) -> Result<Terminal, String> {
        let pair = native_pty_system().openpty(PtySize { rows: 24, cols: 80, pixel_width: 0, pixel_height: 0 }).map_err(|e| format!("terminal: {}", e))?;
        cmd.env("TERM", "xterm-256color");
        cmd.env("COLORTERM", "truecolor");
        // the window may have been started from a coding agent: its session markers would make a copy of the
        // agent run in this terminal think it is a child session and turn its transcripts off
        for (name, _) in std::env::vars_os() {
            let name = name.to_string_lossy();
            if name.starts_with("CLAUDE") || name == "AI_AGENT" {
                cmd.env_remove(name.as_ref());
            }
        }
        let child = pair.slave.spawn_command(cmd).map_err(|e| format!("terminal: {}", e))?;
        // the slave end stays open only in the child, or the reader would never see the end
        drop(pair.slave);
        let mut reader = pair.master.try_clone_reader().map_err(|e| format!("terminal: {}", e))?;
        let writer = Arc::new(Mutex::new(pair.master.take_writer().map_err(|e| format!("terminal: {}", e))?));
        let parser = Arc::new(Mutex::new(vt100::Parser::new(nz(24), nz(80), scrollback)));
        let ended = Arc::new(AtomicBool::new(false));
        let (p, e, c, w) = (parser.clone(), ended.clone(), ctx.clone(), writer.clone());
        std::thread::spawn(move || {
            let mut buf = [0u8; 8192];
            loop {
                match reader.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        let mut reply = Vec::new();
                        if let Ok(mut parser) = p.lock() {
                            parser.process(&buf[..n]);
                            reply = answer_queries(&buf[..n], parser.screen().cursor_position());
                        }
                        if !reply.is_empty() {
                            if let Ok(mut w) = w.lock() {
                                // a failed write shows as the end of the output on the next read
                                let _ = w.write_all(&reply).and_then(|_| w.flush());
                            }
                        }
                        c.request_repaint();
                    }
                }
            }
            e.store(true, Ordering::SeqCst);
            c.request_repaint();
        });
        Ok(Terminal { id, parser, writer, master: pair.master, child, ended, size: (24, 80), selection: None, scroll_carry: 0.0, error: None, exit: None, want_focus: true })
    }

    pub fn open_without_focus(&mut self) {
        self.want_focus = false;
    }

    pub fn focus(&mut self) {
        self.want_focus = true;
    }

    pub fn send(&mut self, bytes: &[u8]) {
        let sent = match self.writer.lock() {
            Ok(mut w) => w.write_all(bytes).and_then(|_| w.flush()),
            Err(_) => Err(std::io::Error::other("the writer is poisoned")),
        };
        if let Err(e) = sent {
            self.error = Some(format!("write to the terminal: {}", e));
        }
    }

    fn resize(&mut self, rows: u16, cols: u16) {
        let (rows, cols) = (rows.clamp(MIN_ROWS, MAX_ROWS), cols.clamp(MIN_COLS, MAX_COLS));
        if (rows, cols) == self.size {
            return;
        }
        self.size = (rows, cols);
        if let Ok(mut p) = self.parser.lock() {
            p.set_size(nz(rows), nz(cols));
        }
        if let Err(e) = self.master.resize(PtySize { rows, cols, pixel_width: 0, pixel_height: 0 }) {
            self.error = Some(format!("resize the terminal: {}", e));
        }
    }

    // the exit status once the shell is gone
    pub fn exited(&mut self) -> Option<&str> {
        if self.exit.is_none() && self.ended.load(Ordering::SeqCst) {
            self.exit = Some(match self.child.try_wait() {
                Ok(Some(status)) => format!("the shell exited ({})", status),
                Ok(None) => "the shell closed its output".to_string(),
                Err(e) => format!("the shell exited, its status is unknown: {}", e),
            });
        }
        self.exit.as_deref()
    }

    fn selected_text(&self) -> Option<String> {
        let (a, b) = self.selection?;
        let (start, end) = if a <= b { (a, b) } else { (b, a) };
        let p = self.parser.lock().ok()?;
        let text = p.screen().contents_between(start.0, start.1, end.0, end.1 + 1);
        (!text.is_empty()).then_some(text)
    }

    pub fn show(&mut self, ui: &mut Ui, p: &Palette, font_size: f32, cursor: CursorStyle) -> Output {
        let font = FontId::monospace(font_size);
        let probe = ui.painter().layout_no_wrap("MMMMMMMMMM".to_string(), font.clone(), p.text);
        let (cell_w, cell_h) = ((probe.size().x / 10.0).max(1.0), probe.size().y.ceil().max(1.0));
        let area = ui.available_rect_before_wrap();
        // the panel around is as high as what its content takes, so the terminal takes all of it
        ui.allocate_rect(area, Sense::hover());
        let id = egui::Id::unique(("meow-terminal", self.id));
        let track_width = if p.xcode { ui.spacing().scroll.allocated_width() } else { 0.0 };
        let content = Rect::from_min_max(area.min, pos2((area.right() - track_width).max(area.left()), area.bottom()));
        let resp = ui.interact(content, id, Sense::click_and_drag());
        if resp.clicked() || resp.drag_started() || self.want_focus {
            self.want_focus = false;
            ui.memory_mut(|m| m.request_focus(id));
        }
        let focused = ui.memory(|m| m.has_focus(id));
        // tab, the arrows and escape belong to the program in the terminal, not to the focus ring
        ui.memory_mut(|m| m.set_focus_lock_filter(id, EventFilter { tab: true, horizontal_arrows: true, vertical_arrows: true, escape: true }));
        let cols = ((content.width() - 2.0 * PAD_X) / cell_w).floor().max(1.0) as u16;
        let rows = ((area.height() - PAD_Y) / cell_h).floor().max(1.0) as u16;
        self.resize(rows, cols);
        let (rows, cols) = self.size;
        let origin = pos2(area.left() + PAD_X, area.top() + PAD_Y);
        let cell_at = |pos: egui::Pos2| -> (u16, u16) {
            let c = ((pos.x - origin.x) / cell_w).floor().clamp(0.0, cols as f32 - 1.0) as u16;
            let r = ((pos.y - origin.y) / cell_h).floor().clamp(0.0, rows as f32 - 1.0) as u16;
            (r, c)
        };

        // the mouse: drag selects, the wheel walks the scrollback
        if let Some(pos) = resp.interact_pointer_pos() {
            if resp.drag_started() {
                self.selection = Some((cell_at(pos), cell_at(pos)));
            } else if resp.dragged() {
                if let Some((a, _)) = self.selection {
                    self.selection = Some((a, cell_at(pos)));
                }
            } else if resp.clicked() {
                self.selection = None;
            }
        }
        if resp.hovered() {
            let dy = ui.input(|i| i.smooth_scroll_delta.y);
            self.scroll_carry += dy / cell_h;
            let lines = self.scroll_carry.trunc();
            if lines != 0.0 {
                self.scroll_carry -= lines;
                if let Ok(mut parser) = self.parser.lock() {
                    let screen = parser.screen_mut();
                    // the alternate screen has no history, a program there scrolls itself
                    if !screen.alternate_screen() {
                        let now = screen.scrollback() as i64;
                        screen.set_scrollback((now + lines as i64).max(0) as usize);
                    }
                }
            }
        }

        if focused {
            self.take_input(ui);
        }

        let painter = ui.painter_at(area);
        if let Ok(mut parser) = self.parser.lock() {
            let screen = parser.screen_mut();
            if p.xcode && !screen.alternate_screen() && screen.scrollback_len() > 0 {
                let track = Rect::from_min_max(pos2(content.right() + 2.0, area.top() + 2.0), area.right_bottom() - vec2(2.0, 2.0));
                if track.is_positive() {
                    let total = screen.scrollback_len();
                    let handle = (track.height() * rows as f32 / (rows as usize + total) as f32)
                        .clamp(ui.spacing().scroll.handle_min_length.min(track.height()), track.height());
                    let travel = track.height() - handle;
                    let response = ui.interact(track, id.with("scrollback"), Sense::click_and_drag());
                    if travel > 0.0 {
                        if let Some(point) = response.interact_pointer_pos().filter(|_| response.is_pointer_button_down_on() || response.clicked()) {
                            let fraction = ((point.y - track.top() - handle / 2.0) / travel).clamp(0.0, 1.0);
                            screen.set_scrollback(((1.0 - fraction) * total as f32).round() as usize);
                            self.selection = None;
                        }
                    }
                    let top = track.top() + travel * (1.0 - screen.scrollback() as f32 / total as f32);
                    let thumb = Rect::from_min_size(pos2(track.left(), top), vec2(track.width(), handle));
                    painter.rect_filled(track, CornerRadius::same(5), p.field);
                    painter.rect_filled(thumb, CornerRadius::same(5), if response.hovered() || response.dragged() { p.text } else { p.dim });
                }
            }
            let selection = self.selection.map(|(a, b)| if a <= b { (a, b) } else { (b, a) });
            draw_screen(&ui.painter_at(content), screen, p, &font, origin, cell_w, cell_h, selection, focused, cursor);
        }
        if resp.hovered() {
            ui.output_mut(|o| o.cursor_icon = egui::CursorIcon::Text);
        }

        let mut restart = false;
        if let Some(msg) = self.exited().map(String::from) {
            let bar = Rect::from_min_size(pos2(area.left(), area.bottom() - 30.0), vec2(area.width(), 30.0));
            painter.rect_filled(bar, CornerRadius::ZERO, p.field);
            painter.text(pos2(bar.left() + 12.0, bar.center().y), egui::Align2::LEFT_CENTER, msg, FontId::proportional(12.5), p.dim);
            let button = Rect::from_center_size(pos2(bar.right() - 56.0, bar.center().y), vec2(90.0, 22.0));
            let r = ui.interact(button, id.with("restart"), Sense::click());
            painter.rect_filled(button, CornerRadius::same(8), if r.hovered() { p.accent.gamma_multiply(0.9) } else { p.accent });
            painter.text(button.center(), egui::Align2::CENTER_CENTER, "Restart", FontId::proportional(12.5), p.on_accent);
            restart = r.clicked();
        }
        if let Some(e) = &self.error {
            painter.text(pos2(area.right() - 12.0, area.top() + 8.0), egui::Align2::RIGHT_TOP, e, FontId::proportional(11.5), p.error);
        }
        Output { focused, restart }
    }

    // the keys of this frame go to the program in the terminal
    fn take_input(&mut self, ui: &mut Ui) {
        let events = ui.input(|i| i.events.clone());
        let (app_cursor, bracketed) = match self.parser.lock() {
            Ok(p) => (p.screen().application_cursor(), p.screen().bracketed_paste()),
            Err(_) => (false, false),
        };
        let alt_held = ui.input(|i| i.modifiers.alt);
        for event in events {
            match event {
                // a letter with alt arrives as text too, the key event below sends it with its escape
                Event::Text(t) if !alt_held => {
                    self.to_bottom();
                    self.send(t.as_bytes());
                }
                Event::Paste(t) => {
                    self.to_bottom();
                    if bracketed {
                        self.send(b"\x1b[200~");
                        self.send(t.as_bytes());
                        self.send(b"\x1b[201~");
                    } else {
                        self.send(t.as_bytes());
                    }
                }
                Event::Key { key, pressed: true, modifiers, .. } => {
                    if modifiers.ctrl && modifiers.shift && key == Key::C {
                        if let Some(text) = self.selected_text() {
                            ui.ctx().copy_text(text);
                        }
                    } else if let Some(bytes) = key_bytes(key, modifiers, app_cursor) {
                        self.to_bottom();
                        self.send(&bytes);
                    }
                }
                _ => {}
            }
        }
    }

    // typing returns the view from the history to the live screen
    fn to_bottom(&mut self) {
        if let Ok(mut p) = self.parser.lock() {
            p.screen_mut().set_scrollback(0);
        }
    }
}

impl Drop for Terminal {
    fn drop(&mut self) {
        // a shell that is already gone has nothing to kill, any other failure is worth a line
        if matches!(self.child.try_wait(), Ok(None)) {
            if let Err(e) = self.child.kill() {
                eprintln!("meow: could not stop the shell: {}", e);
            }
        }
    }
}

// the bytes a key sends, None for keys that arrive as text. the modifier parameter is the xterm one:
// 1 plus shift, alt (2) and ctrl (4)
pub fn key_bytes(key: Key, m: Modifiers, app_cursor: bool) -> Option<Vec<u8>> {
    let md = 1 + m.shift as u8 + 2 * m.alt as u8 + 4 * m.ctrl as u8;
    let csi = |c: char| -> Vec<u8> {
        if md > 1 {
            format!("\x1b[1;{}{}", md, c).into_bytes()
        } else if app_cursor {
            format!("\x1bO{}", c).into_bytes()
        } else {
            format!("\x1b[{}", c).into_bytes()
        }
    };
    let tilde = |n: u8| -> Vec<u8> {
        if md > 1 {
            format!("\x1b[{};{}~", n, md).into_bytes()
        } else {
            format!("\x1b[{}~", n).into_bytes()
        }
    };
    let ss3 = |c: char| -> Vec<u8> {
        if md > 1 {
            format!("\x1b[1;{}{}", md, c).into_bytes()
        } else {
            format!("\x1bO{}", c).into_bytes()
        }
    };
    Some(match key {
        Key::Enter => if m.alt { b"\x1b\r".to_vec() } else { b"\r".to_vec() },
        Key::Backspace => {
            if m.ctrl {
                vec![0x08]
            } else if m.alt {
                b"\x1b\x7f".to_vec()
            } else {
                vec![0x7f]
            }
        }
        Key::Tab => if m.shift { b"\x1b[Z".to_vec() } else { b"\t".to_vec() },
        Key::Escape => vec![0x1b],
        Key::ArrowUp => csi('A'),
        Key::ArrowDown => csi('B'),
        Key::ArrowRight => csi('C'),
        Key::ArrowLeft => csi('D'),
        Key::Home => csi('H'),
        Key::End => csi('F'),
        Key::PageUp => tilde(5),
        Key::PageDown => tilde(6),
        Key::Insert => tilde(2),
        Key::Delete => tilde(3),
        Key::F1 => ss3('P'),
        Key::F2 => ss3('Q'),
        Key::F3 => ss3('R'),
        Key::F4 => ss3('S'),
        Key::F5 => tilde(15),
        Key::F6 => tilde(17),
        Key::F7 => tilde(18),
        Key::F8 => tilde(19),
        Key::F9 => tilde(20),
        Key::F10 => tilde(21),
        Key::F11 => tilde(23),
        Key::F12 => tilde(24),
        Key::Space if m.ctrl => vec![0],
        Key::OpenBracket if m.ctrl => vec![0x1b],
        Key::Backslash if m.ctrl => vec![0x1c],
        Key::CloseBracket if m.ctrl => vec![0x1d],
        Key::Slash | Key::Minus if m.ctrl => vec![0x1f],
        other => {
            let name = other.name();
            let c = if name.len() == 1 { name.chars().next()? } else { return None };
            if m.ctrl && c.is_ascii_uppercase() {
                let byte = c as u8 - b'A' + 1;
                return Some(if m.alt { vec![0x1b, byte] } else { vec![byte] });
            }
            if m.alt && !m.ctrl && c.is_ascii_alphanumeric() {
                let c = if c.is_ascii_uppercase() && !m.shift { c.to_ascii_lowercase() } else { c };
                return Some(vec![0x1b, c as u8]);
            }
            return None;
        }
    })
}

// the 16 colors of the terminal, tuned for each theme
fn ansi(i: u8, dark: bool) -> Color32 {
    const DARK: [[u8; 3]; 16] = [
        [0x1e, 0x1e, 0x1e], [0xcd, 0x31, 0x31], [0x0d, 0xbc, 0x79], [0xe5, 0xe5, 0x10], [0x24, 0x72, 0xc8], [0xbc, 0x3f, 0xbc], [0x11, 0xa8, 0xcd], [0xe5, 0xe5, 0xe5],
        [0x66, 0x66, 0x66], [0xf1, 0x4c, 0x4c], [0x23, 0xd1, 0x8b], [0xf5, 0xf4, 0x3d], [0x3b, 0x8e, 0xea], [0xd6, 0x70, 0xd6], [0x29, 0xb8, 0xdb], [0xff, 0xff, 0xff],
    ];
    const LIGHT: [[u8; 3]; 16] = [
        [0x00, 0x00, 0x00], [0xcd, 0x31, 0x31], [0x00, 0xbc, 0x00], [0x94, 0x98, 0x00], [0x04, 0x51, 0xa5], [0xbc, 0x05, 0xbc], [0x05, 0x98, 0xbc], [0x55, 0x55, 0x55],
        [0x66, 0x66, 0x66], [0xcd, 0x31, 0x31], [0x14, 0xce, 0x14], [0xb5, 0xba, 0x00], [0x04, 0x51, 0xa5], [0xbc, 0x05, 0xbc], [0x05, 0x98, 0xbc], [0xa5, 0xa5, 0xa5],
    ];
    let c = if dark { DARK[i as usize & 15] } else { LIGHT[i as usize & 15] };
    Color32::from_rgb(c[0], c[1], c[2])
}

// an indexed color: 0 to 15 the theme colors, 16 to 231 the 6x6x6 cube, 232 to 255 the greys
pub fn indexed(i: u8, dark: bool) -> Color32 {
    match i {
        0..=15 => ansi(i, dark),
        16..=231 => {
            let n = i - 16;
            let level = |v: u8| if v == 0 { 0 } else { 55 + v * 40 };
            Color32::from_rgb(level(n / 36), level((n / 6) % 6), level(n % 6))
        }
        _ => {
            let v = 8 + (i - 232) * 10;
            Color32::from_rgb(v, v, v)
        }
    }
}

fn resolve(c: vt100::Color, default: Color32, dark: bool) -> Color32 {
    match c {
        vt100::Color::Default => default,
        vt100::Color::Idx(i) => indexed(i, dark),
        vt100::Color::Rgb(r, g, b) => Color32::from_rgb(r, g, b),
    }
}

#[derive(PartialEq)]
struct Look {
    fg: Color32,
    bg: Option<Color32>,
    underline: bool,
}

// both edges on whole pixels, so the rectangles of two neighbours share an edge and nothing shows between them
fn snapped(painter: &egui::Painter, r: Rect) -> Rect {
    let ppp = painter.ctx().pixels_per_point();
    let s = |v: f32| (v * ppp).round() / ppp;
    Rect::from_min_max(pos2(s(r.left()), s(r.top())), pos2(s(r.right()), s(r.bottom())))
}

#[allow(clippy::too_many_arguments)]
fn draw_screen(painter: &egui::Painter, screen: &vt100::Screen, p: &Palette, font: &FontId, origin: egui::Pos2, cw: f32, ch: f32, selection: Option<((u16, u16), (u16, u16))>, focused: bool, cursor: CursorStyle) {
    let (rows, cols) = screen.size();
    let (rows, cols) = (rows.get(), cols.get());
    for r in 0..rows {
        let y = origin.y + r as f32 * ch;
        let mut c = 0;
        while c < cols {
            let Some(cell) = screen.cell(r, c) else {
                c += 1;
                continue;
            };
            if cell.is_wide_continuation() {
                c += 1;
                continue;
            }
            let look = |cell: &vt100::Cell| {
                let (mut fg, mut bg) = (resolve(cell.fgcolor(), p.text, p.dark), match cell.bgcolor() {
                    vt100::Color::Default => None,
                    other => Some(resolve(other, p.card, p.dark)),
                });
                if cell.inverse() {
                    let was = fg;
                    fg = bg.unwrap_or(p.card);
                    bg = Some(was);
                }
                if cell.dim() {
                    fg = fg.gamma_multiply(0.6);
                }
                Look { fg, bg, underline: cell.underline() }
            };
            let first = look(cell);
            let mut text = String::new();
            // block and box characters in this run, drawn as rectangles
            let mut art: Vec<(u16, char)> = Vec::new();
            let mut end = c;
            while end < cols {
                let Some(next) = screen.cell(r, end) else { break };
                if next.is_wide_continuation() {
                    end += 1;
                    continue;
                }
                if look(next) != first {
                    break;
                }
                match next.contents().chars().next().filter(|ch| next.has_contents() && cellart::handles(*ch)) {
                    Some(ch) => {
                        art.push((end, ch));
                        text.push(' ');
                    }
                    None => text.push_str(if next.has_contents() { next.contents() } else { " " }),
                }
                end += if next.is_wide() { 2 } else { 1 };
            }
            let x = origin.x + c as f32 * cw;
            let width = (end - c) as f32 * cw;
            if let Some(bg) = first.bg {
                painter.rect_filled(snapped(painter, Rect::from_min_size(pos2(x, y), vec2(width, ch))), CornerRadius::ZERO, bg);
            }
            for (col, glyph) in &art {
                let cell = Rect::from_min_size(pos2(origin.x + *col as f32 * cw, y), vec2(cw, ch));
                // a light line is a pixel wide, never a fraction of one
                let thin = 1.0 / painter.ctx().pixels_per_point();
                for part in cellart::parts(*glyph, cw, ch, thin).unwrap_or_default() {
                    painter.rect_filled(snapped(painter, cellart::rect_of(cell, &part)), CornerRadius::ZERO, first.fg.gamma_multiply(part.alpha));
                }
            }
            if !text.trim().is_empty() {
                let galley = painter.layout_no_wrap(text, font.clone(), first.fg);
                painter.galley(pos2(x, y), galley, first.fg);
            }
            if first.underline {
                painter.line_segment([pos2(x, y + ch - 1.5), pos2(x + width, y + ch - 1.5)], Stroke::new(1.0, first.fg));
            }
            c = end.max(c + 1);
        }
        if let Some((a, b)) = selection {
            if r >= a.0 && r <= b.0 {
                let from = if r == a.0 { a.1 } else { 0 };
                let to = if r == b.0 { b.1 + 1 } else { cols };
                painter.rect_filled(Rect::from_min_size(pos2(origin.x + from as f32 * cw, y), vec2((to.saturating_sub(from)) as f32 * cw, ch)), CornerRadius::ZERO, p.accent_soft);
            }
        }
    }
    if !screen.hide_cursor() && screen.scrollback() == 0 {
        let (r, c) = screen.cursor_position();
        let rect = Rect::from_min_size(pos2(origin.x + c as f32 * cw, origin.y + r as f32 * ch), vec2(cw, ch));
        if focused {
            match cursor {
                CursorStyle::Block => {
                    painter.rect_filled(rect, CornerRadius::ZERO, p.accent.gamma_multiply(0.85));
                    if let Some(cell) = screen.cell(r, c).filter(|c| c.has_contents()) {
                        painter.text(rect.left_top(), egui::Align2::LEFT_TOP, cell.contents(), font.clone(), p.on_accent);
                    }
                }
                CursorStyle::Bar => {
                    painter.rect_filled(Rect::from_min_size(rect.min, vec2(2.0, ch)), CornerRadius::ZERO, p.accent);
                }
                CursorStyle::Underline => {
                    painter.rect_filled(Rect::from_min_size(pos2(rect.left(), rect.bottom() - 2.0), vec2(cw, 2.0)), CornerRadius::ZERO, p.accent);
                }
            }
        } else {
            painter.rect_stroke(rect, CornerRadius::ZERO, Stroke::new(1.0, p.accent), egui::StrokeKind::Inside);
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn startup_queries_get_answers() {
        use super::answer_queries as a;
        assert_eq!(a(b"\x1b[c", (0, 0)), b"\x1b[?62;c");
        assert_eq!(a(b"x\x1b[0c", (0, 0)), b"\x1b[?62;c");
        assert_eq!(a(b"\x1b[>c", (0, 0)), b"\x1b[>0;0;0c");
        assert_eq!(a(b"\x1b[6n", (4, 9)), b"\x1b[5;10R");
        assert_eq!(a(b"\x1b[5n\x1b[c", (0, 0)), b"\x1b[0n\x1b[?62;c");
        // colors and cursor moves are not queries, a cut sequence is left alone
        assert!(a(b"\x1b[31mred\x1b[2J\x1b[6", (0, 0)).is_empty());
        assert!(a(b"", (0, 0)).is_empty());
    }

    use super::*;

    fn keys(key: Key, m: Modifiers, app: bool) -> Option<String> {
        key_bytes(key, m, app).map(|b| b.iter().map(|&c| if c == 0x1b { "^[".to_string() } else if c < 0x20 { format!("^{}", (c + 64) as char) } else { (c as char).to_string() }).collect())
    }

    const NONE: Modifiers = Modifiers::NONE;

    #[test]
    fn plain_and_editing_keys() {
        assert_eq!(keys(Key::Enter, NONE, false).as_deref(), Some("^M"));
        assert_eq!(keys(Key::Tab, NONE, false).as_deref(), Some("^I"));
        assert_eq!(keys(Key::Escape, NONE, false).as_deref(), Some("^["));
        assert_eq!(key_bytes(Key::Backspace, NONE, false), Some(vec![0x7f]));
        assert_eq!(keys(Key::Delete, NONE, false).as_deref(), Some("^[[3~"));
        assert_eq!(keys(Key::PageUp, NONE, false).as_deref(), Some("^[[5~"));
        assert_eq!(keys(Key::Tab, Modifiers::SHIFT, false).as_deref(), Some("^[[Z"));
    }

    #[test]
    fn arrows_follow_the_cursor_key_mode_and_the_modifiers() {
        assert_eq!(keys(Key::ArrowUp, NONE, false).as_deref(), Some("^[[A"));
        assert_eq!(keys(Key::ArrowUp, NONE, true).as_deref(), Some("^[OA"));
        assert_eq!(keys(Key::ArrowLeft, Modifiers::CTRL, true).as_deref(), Some("^[[1;5D"));
        assert_eq!(keys(Key::ArrowRight, Modifiers::SHIFT | Modifiers::ALT, false).as_deref(), Some("^[[1;4C"));
        assert_eq!(keys(Key::Home, NONE, false).as_deref(), Some("^[[H"));
        assert_eq!(keys(Key::End, NONE, true).as_deref(), Some("^[OF"));
    }

    #[test]
    fn function_keys() {
        assert_eq!(keys(Key::F1, NONE, false).as_deref(), Some("^[OP"));
        assert_eq!(keys(Key::F5, NONE, false).as_deref(), Some("^[[15~"));
        assert_eq!(keys(Key::F12, Modifiers::CTRL, false).as_deref(), Some("^[[24;5~"));
    }

    #[test]
    fn control_and_alt_letters() {
        assert_eq!(key_bytes(Key::C, Modifiers::CTRL, false), Some(vec![3]));
        assert_eq!(key_bytes(Key::A, Modifiers::CTRL, false), Some(vec![1]));
        assert_eq!(key_bytes(Key::Z, Modifiers::CTRL, false), Some(vec![26]));
        assert_eq!(key_bytes(Key::B, Modifiers::ALT, false), Some(vec![0x1b, b'b']));
        assert_eq!(key_bytes(Key::B, Modifiers::ALT | Modifiers::SHIFT, false), Some(vec![0x1b, b'B']));
        assert_eq!(key_bytes(Key::D, Modifiers::CTRL | Modifiers::ALT, false), Some(vec![0x1b, 4]));
        assert_eq!(key_bytes(Key::Space, Modifiers::CTRL, false), Some(vec![0]));
        assert_eq!(key_bytes(Key::OpenBracket, Modifiers::CTRL, false), Some(vec![0x1b]));
        assert_eq!(key_bytes(Key::Num5, Modifiers::ALT, false), Some(vec![0x1b, b'5']));
    }

    #[test]
    fn printable_keys_arrive_as_text_not_as_keys() {
        assert_eq!(key_bytes(Key::A, NONE, false), None);
        assert_eq!(key_bytes(Key::A, Modifiers::SHIFT, false), None);
        assert_eq!(key_bytes(Key::Num1, NONE, false), None);
        assert_eq!(key_bytes(Key::Space, NONE, false), None);
    }

    #[test]
    fn indexed_colors() {
        assert_eq!(indexed(1, true), Color32::from_rgb(0xcd, 0x31, 0x31));
        assert_eq!(indexed(16, true), Color32::from_rgb(0, 0, 0));
        assert_eq!(indexed(231, true), Color32::from_rgb(255, 255, 255));
        assert_eq!(indexed(196, false), Color32::from_rgb(255, 0, 0));
        assert_eq!(indexed(232, true), Color32::from_rgb(8, 8, 8));
        assert_eq!(indexed(255, true), Color32::from_rgb(238, 238, 238));
        // the 16 colors differ between the themes, the cube and the greys do not
        assert_ne!(indexed(0, true), indexed(0, false));
        assert_eq!(indexed(100, true), indexed(100, false));
    }

    #[test]
    fn colors_resolve_against_the_default() {
        let d = Color32::from_rgb(1, 2, 3);
        assert_eq!(resolve(vt100::Color::Default, d, true), d);
        assert_eq!(resolve(vt100::Color::Rgb(9, 8, 7), d, true), Color32::from_rgb(9, 8, 7));
        assert_eq!(resolve(vt100::Color::Idx(2), d, true), indexed(2, true));
    }

    #[test]
    fn the_parser_handles_what_a_shell_prints() {
        let mut p = vt100::Parser::new(nz(5), nz(20), 100);
        p.process(b"\x1b[31mred\x1b[0m ok\r\nsecond");
        let s = p.screen();
        assert_eq!(s.cell(0, 0).map(|c| c.fgcolor()), Some(vt100::Color::Idx(1)));
        assert_eq!(s.cell(0, 4).map(|c| c.fgcolor()), Some(vt100::Color::Default));
        assert_eq!(s.contents_between(0, 0, 0, 6), "red ok");
        assert_eq!(s.cursor_position(), (1, 6));
    }

    fn test_shell(id: u64, ctx: &egui::Context) -> Terminal {
        let mut cmd = CommandBuilder::new("sh");
        cmd.cwd(std::env::temp_dir());
        Terminal::spawn_command(id, cmd, ctx, 100).expect("a shell starts")
    }

    #[test]
    fn the_shell_does_not_inherit_the_markers_of_an_agent_session() {
        let name = format!("CLAUDE_TEST_MARKER_{}", std::process::id());
        std::env::set_var(&name, "1");
        let ctx = egui::Context::default();
        let mut t = test_shell(2, &ctx);
        t.send(format!("printf 'marker-%s-end\\n' \"${{{}-gone}}\"\r", name).as_bytes());
        let mut screen = String::new();
        for _ in 0..100 {
            std::thread::sleep(std::time::Duration::from_millis(50));
            screen = t.parser.lock().unwrap().screen().contents();
            if screen.contains("marker-gone-end") || screen.contains("marker-1-end") {
                break;
            }
        }
        std::env::remove_var(&name);
        assert!(screen.contains("marker-gone-end"), "the marker reached the shell: {:?}", screen);
        t.send(b"exit\r");
    }

    #[test]
    fn a_real_shell_runs_and_its_output_reaches_the_screen() {
        // no window: the pty, the reader thread and the parser alone
        let ctx = egui::Context::default();
        let mut t = test_shell(1, &ctx);
        t.send(b"printf 'meow-pty-%s\\n' 42\r");
        let mut seen = false;
        for _ in 0..100 {
            std::thread::sleep(std::time::Duration::from_millis(50));
            if t.parser.lock().unwrap().screen().contents().contains("meow-pty-42") {
                seen = true;
                break;
            }
        }
        assert!(seen, "the shell never printed the answer: {:?}", t.parser.lock().unwrap().screen().contents());
        t.send(b"exit\r");
        for _ in 0..100 {
            if t.exited().is_some() {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        assert!(t.exited().is_some(), "the end of the shell is noticed");
    }
}
