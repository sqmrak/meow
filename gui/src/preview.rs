use crate::editor::Doc;
use crate::icons::{self, Icon};
use crate::player::{self, Player};
use crate::theme::Palette;
use eframe::egui::{self, vec2, Align2, Color32, ColorImage, FontId, Rect, Sense, TextureHandle, Ui};
use std::path::Path;
use std::process::Command;

// the decoder holds the whole picture, a bigger file is shown as a binary file
pub const MAX_IMAGE_BYTES: u64 = 96 * 1024 * 1024;
// a texture over this edge is cut down before it goes to the gpu, old gpus refuse 8192 and more
const MAX_EDGE: u32 = 4096;

pub enum Preview {
    Image(Picture),
    // video and audio, played through the ffmpeg of the system. without a working ffmpeg the card is shown
    Clip { video: bool, size: u64, player: Result<Player, String> },
    Binary { size: u64, why: String },
}

pub struct Picture {
    pub width: u32,
    pub height: u32,
    pub format: &'static str,
    pixels: Option<ColorImage>,
    texture: Option<TextureHandle>,
    size: u64,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Media {
    Image,
    Video,
    Audio,
}

pub fn media_of(path: &Path) -> Option<Media> {
    let ext = path.extension()?.to_str()?.to_ascii_lowercase();
    Some(match ext.as_str() {
        "png" | "jpg" | "jpeg" | "gif" | "webp" | "bmp" | "tif" | "tiff" => Media::Image,
        "mp4" | "m4v" | "mov" | "mkv" | "webm" | "avi" | "3gp" | "mpg" | "mpeg" | "flv" | "ogv" => Media::Video,
        "mp3" | "m4a" | "aac" | "wav" | "flac" | "ogg" | "opus" | "caf" | "aif" | "aiff" => Media::Audio,
        _ => return None,
    })
}

pub fn icon_of(path: &Path) -> Option<Icon> {
    Some(match media_of(path)? {
        Media::Image => Icon::Image,
        Media::Video | Media::Audio => Icon::Play,
    })
}

// None for a file the editor handles, the viewer's state for a picture or a clip. a picture that does not
// decode is an error, not a silent blank tab
pub fn for_media(id: u64, path: &Path, size: u64) -> Result<Option<Preview>, String> {
    let Some(kind) = media_of(path) else { return Ok(None) };
    match kind {
        Media::Video | Media::Audio => Ok(Some(Preview::Clip { video: kind == Media::Video, size, player: Player::open(id, path) })),
        Media::Image => {
            if size > MAX_IMAGE_BYTES {
                return Ok(Some(Preview::Binary { size, why: format!("a picture bigger than {} MiB", MAX_IMAGE_BYTES / 1048576) }));
            }
            let (width, height, format, pixels) = decode(path)?;
            Ok(Some(Preview::Image(Picture { width, height, format, pixels: Some(pixels), texture: None, size })))
        }
    }
}

// the pixels of a picture file, cut down to MAX_EDGE, with the size and format the file had
pub fn decode(path: &Path) -> Result<(u32, u32, &'static str, ColorImage), String> {
    let bytes = std::fs::read(path).map_err(|e| format!("{}: {}", path.display(), e))?;
    decode_bytes(&bytes).map_err(|e| format!("{}: {}", path.display(), e))
}

// a vector picture is drawn at twice its size, the size returned is the one the picture asks for
pub fn decode_bytes(bytes: &[u8]) -> Result<(u32, u32, &'static str, ColorImage), String> {
    if is_svg(bytes) {
        let (w, h, pixels) = crate::svg::render(bytes, MAX_EDGE)?;
        return Ok((w, h, "SVG", pixels));
    }
    let format = image::guess_format(bytes).map_err(|e| e.to_string())?;
    let mut img = image::load_from_memory_with_format(bytes, format).map_err(|e| e.to_string())?;
    let (width, height) = (img.width(), img.height());
    if width.max(height) > MAX_EDGE {
        img = img.thumbnail(MAX_EDGE, MAX_EDGE);
    }
    let rgba = img.to_rgba8();
    let pixels = ColorImage::from_rgba_unmultiplied([rgba.width() as usize, rgba.height() as usize], rgba.as_raw());
    Ok((width, height, format_name(format), pixels))
}

// an svg has no magic number: the text starts with an xml prolog or the root element
fn is_svg(bytes: &[u8]) -> bool {
    let head = &bytes[..bytes.len().min(1024)];
    let text = String::from_utf8_lossy(head);
    let t = text.trim_start_matches('\u{feff}').trim_start();
    t.starts_with("<svg") || ((t.starts_with("<?xml") || t.starts_with("<!--") || t.starts_with("<!DOCTYPE")) && text.contains("<svg"))
}

fn format_name(f: image::ImageFormat) -> &'static str {
    use image::ImageFormat::*;
    match f {
        Png => "PNG",
        Jpeg => "JPEG",
        Gif => "GIF",
        WebP => "WebP",
        Bmp => "BMP",
        Tiff => "TIFF",
        _ => "image",
    }
}

fn human(size: u64) -> String {
    if size >= 1 << 20 {
        format!("{:.1} MiB", size as f64 / 1048576.0)
    } else if size >= 1 << 10 {
        format!("{:.1} KiB", size as f64 / 1024.0)
    } else {
        format!("{} bytes", size)
    }
}

// the program the system opens a file with, an argument vector, never a shell line
pub fn opener(path: &Path) -> Command {
    if cfg!(target_os = "macos") {
        let mut c = Command::new("open");
        c.arg(path);
        c
    } else if cfg!(windows) {
        let mut c = Command::new("explorer");
        c.arg(path);
        c
    } else {
        let mut c = Command::new("xdg-open");
        c.arg(path);
        c
    }
}

// draws the viewer in the area of the editor, returns a message when the system opener could not start
pub fn show(ui: &mut Ui, doc: &mut Doc) -> Option<String> {
    let p = Palette::of(ui);
    let area = ui.max_rect();
    ui.painter().rect_filled(area, 0, p.card);
    let path = doc.path.clone();
    let Some(preview) = doc.preview.as_mut() else { return None };
    let mut failure = None;
    match preview {
        Preview::Image(pic) => {
            let ctx = ui.ctx().clone();
            if pic.texture.is_none() {
                if let Some(px) = pic.pixels.take() {
                    pic.texture = Some(ctx.load_texture(format!("preview-{}", doc.id), px, crate::theme::IMAGE_FILTER));
                }
            }
            let strip = 28.0;
            let body = Rect::from_min_max(area.min, egui::pos2(area.right(), area.bottom() - strip));
            if let Some(tex) = &pic.texture {
                let room = body.shrink(16.0);
                let (w, h) = (pic.width as f32, pic.height as f32);
                // small pictures stay at their size, big ones shrink to the window
                let scale = (room.width() / w).min(room.height() / h).min(1.0).max(0.0);
                let rect = Rect::from_center_size(body.center(), vec2(w * scale, h * scale));
                checker(ui, rect, &p);
                ui.painter().image(tex.id(), rect, Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0)), Color32::WHITE);
            }
            let line = format!("{}   {} \u{d7} {}   {}", pic.format, pic.width, pic.height, human(pic.size));
            ui.painter().text(egui::pos2(area.center().x, area.bottom() - strip / 2.0), Align2::CENTER_CENTER, line, FontId::proportional(12.0), p.dim);
        }
        Preview::Clip { video, size, player } => {
            let what = if *video { "Video" } else { "Audio" };
            match player {
                Ok(pl) => failure = clip(ui, area, &p, &path, pl, *size),
                Err(e) => failure = card(ui, area, &p, &path, &format!("{}, {}", what, human(*size)), e),
            }
        }
        Preview::Binary { size, why } => {
            failure = card(ui, area, &p, &path, &format!("Binary file, {}", human(*size)), why);
        }
    }
    failure
}

const CONTROLS: f32 = 44.0;

// the player: the frame on top, below it the play button, the clock and the seek bar
fn clip(ui: &mut Ui, area: Rect, p: &Palette, path: &Path, pl: &mut Player, size: u64) -> Option<String> {
    let ctx = ui.ctx().clone();
    pl.tick(&ctx);
    let bar = Rect::from_min_max(egui::pos2(area.left(), area.bottom() - CONTROLS), area.max);
    let body = Rect::from_min_max(area.min, egui::pos2(area.right(), bar.top()));
    let mut failure = None;
    let toggled = {
        let resp = ui.interact(body, egui::Id::new(("clip-body", path)), Sense::click());
        resp.clicked() || (resp.hovered() && ui.input(|i| i.key_pressed(egui::Key::Space)))
    };
    if let Some(tex) = &pl.texture {
        let (w, h) = pl.frame_dims();
        let room = body.shrink(12.0);
        let scale = (room.width() / w as f32).min(room.height() / h as f32).max(0.0);
        let rect = Rect::from_center_size(body.center(), vec2(w as f32 * scale, h as f32 * scale));
        ui.painter().rect_filled(rect, 0, Color32::BLACK);
        ui.painter().image(tex.id(), rect, Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0)), Color32::WHITE);
    } else if !pl.info.video {
        let name = path.file_name().map_or_else(String::new, |n| n.to_string_lossy().into_owned());
        icons::paint(ui.painter(), Icon::Play, Rect::from_center_size(egui::pos2(body.center().x, body.center().y - 22.0), vec2(48.0, 48.0)), p.faint);
        ui.painter().text(egui::pos2(body.center().x, body.center().y + 16.0), Align2::CENTER_CENTER, format!("{}   {}", name, human(size)), FontId::proportional(13.0), p.dim);
    }
    if let Some(e) = pl.error.clone().or_else(|| pl.silent.clone()) {
        let color = if pl.error.is_some() { p.error } else { p.warning };
        ui.painter().text(egui::pos2(body.center().x, body.bottom() - 14.0), Align2::CENTER_CENTER, e, FontId::proportional(12.0), color);
    }

    // controls
    ui.painter().line_segment([bar.left_top(), bar.right_top()], egui::Stroke::new(1.0, p.border));
    let button = Rect::from_center_size(egui::pos2(bar.left() + 28.0, bar.center().y), vec2(30.0, 30.0));
    let press = ui.interact(button, egui::Id::new(("clip-play", path)), Sense::click());
    if press.hovered() {
        ui.painter().rect_filled(button, 6, p.hover);
    }
    if pl.playing {
        for dx in [-4.5, 4.5] {
            ui.painter().rect_filled(Rect::from_center_size(egui::pos2(button.center().x + dx, button.center().y), vec2(4.0, 13.0)), 1, p.text);
        }
    } else {
        icons::paint_with(ui.painter(), Icon::Play, Rect::from_center_size(button.center(), vec2(20.0, 20.0)), p.text, true);
    }
    if press.clicked() || toggled {
        pl.toggle();
    }

    let duration = pl.info.duration;
    let label_w = 96.0;
    let track = Rect::from_min_max(egui::pos2(button.right() + 10.0, bar.center().y - 10.0), egui::pos2(bar.right() - label_w - 16.0, bar.center().y + 10.0));
    let seek = ui.interact(track, egui::Id::new(("clip-seek", path)), Sense::click_and_drag());
    let mut shown = pl.pos();
    if duration > 0.0 {
        if let Some(pos) = seek.interact_pointer_pos().filter(|_| seek.dragged() || seek.clicked() || seek.drag_stopped()) {
            let frac = ((pos.x - track.left()) / track.width()).clamp(0.0, 1.0) as f64;
            shown = frac * duration;
            if seek.drag_stopped() || seek.clicked() {
                pl.seek(shown);
            }
        }
    }
    let line = Rect::from_center_size(track.center(), vec2(track.width(), 4.0));
    ui.painter().rect_filled(line, 2, p.field);
    let frac = if duration > 0.0 { (shown / duration).clamp(0.0, 1.0) as f32 } else { 0.0 };
    ui.painter().rect_filled(Rect::from_min_size(line.min, vec2(line.width() * frac, 4.0)), 2, p.accent);
    ui.painter().circle_filled(egui::pos2(line.left() + line.width() * frac, line.center().y), if seek.hovered() || seek.dragged() { 7.0 } else { 5.0 }, p.accent);
    let time = if duration > 0.0 { format!("{} / {}", player::clock(shown), player::clock(duration)) } else { player::clock(shown) };
    ui.painter().text(egui::pos2(bar.right() - 12.0, bar.center().y), Align2::RIGHT_CENTER, time, FontId::proportional(12.0), p.dim);

    if pl.error.is_some() {
        // ffmpeg failed: the system opener is still there
        let open = Rect::from_center_size(egui::pos2(body.center().x, body.center().y), vec2(220.0, 32.0));
        let resp = ui.interact(open, egui::Id::new(("clip-system", path)), Sense::click());
        ui.painter().rect_filled(open, 7, p.accent);
        ui.painter().text(open.center(), Align2::CENTER_CENTER, "Open with the system viewer", FontId::proportional(12.5), p.on_accent);
        if resp.clicked() {
            if let Err(e) = opener(path).spawn() {
                failure = Some(format!("could not open {}: {}", path.display(), e));
            }
        }
    }
    failure
}

// a chessboard behind a picture, so transparent parts are visible
fn checker(ui: &Ui, rect: Rect, p: &Palette) {
    let step = 10.0;
    let (a, b) = if p.dark { (Color32::from_gray(0x2a), Color32::from_gray(0x36)) } else { (Color32::from_gray(0xf2), Color32::from_gray(0xe2)) };
    let painter = ui.painter_at(rect);
    painter.rect_filled(rect, 0, a);
    let mut y = 0.0;
    let mut row = 0;
    while rect.top() + y < rect.bottom() {
        let mut x = if row % 2 == 0 { step } else { 0.0 };
        while rect.left() + x < rect.right() {
            painter.rect_filled(Rect::from_min_size(egui::pos2(rect.left() + x, rect.top() + y), vec2(step, step)), 0, b);
            x += 2.0 * step;
        }
        y += step;
        row += 1;
    }
}

fn card(ui: &mut Ui, area: Rect, p: &Palette, path: &Path, title: &str, note: &str) -> Option<String> {
    let mut failure = None;
    let center = area.center();
    let icon = icon_of(path).unwrap_or(Icon::Doc);
    icons::paint(ui.painter(), icon, Rect::from_center_size(egui::pos2(center.x, center.y - 62.0), vec2(48.0, 48.0)), p.faint);
    let name = path.file_name().map_or_else(String::new, |n| n.to_string_lossy().into_owned());
    ui.painter().text(egui::pos2(center.x, center.y - 18.0), Align2::CENTER_CENTER, name, FontId::proportional(15.0), p.text);
    ui.painter().text(egui::pos2(center.x, center.y + 6.0), Align2::CENTER_CENTER, title, FontId::proportional(12.5), p.dim);
    ui.painter().text(egui::pos2(center.x, center.y + 26.0), Align2::CENTER_CENTER, note, FontId::proportional(12.0), p.faint);
    let button = Rect::from_center_size(egui::pos2(center.x, center.y + 62.0), vec2(220.0, 32.0));
    let resp = ui.interact(button, egui::Id::new(("preview-open", path)), Sense::click());
    let fill = if resp.hovered() { crate::widgets::mix(p.accent, p.on_accent, 0.12) } else { p.accent };
    ui.painter().rect_filled(button, 7, fill);
    ui.painter().text(button.center(), Align2::CENTER_CENTER, crate::locale::tr("Open with the system viewer"), FontId::proportional(12.5), p.on_accent);
    if resp.clicked() {
        if let Err(e) = opener(path).spawn() {
            failure = Some(format!("could not open {}: {}", path.display(), e));
        }
    }
    failure
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extensions_pick_the_viewer() {
        let m = |p: &str| media_of(Path::new(p));
        assert_eq!(m("a/Icon@2x.PNG"), Some(Media::Image));
        assert_eq!(m("shot.jpeg"), Some(Media::Image));
        assert_eq!(m("clip.mov"), Some(Media::Video));
        assert_eq!(m("song.flac"), Some(Media::Audio));
        assert_eq!(m("main.m"), None);
        assert_eq!(m("Makefile"), None);
    }

    #[test]
    fn a_picture_is_decoded_and_a_broken_one_is_an_error() {
        let d = std::env::temp_dir().join(format!("meow-preview-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        let ok = d.join("a.png");
        std::fs::write(&ok, include_bytes!("../assets/lang-go.png")).unwrap();
        match for_media(1, &ok, 100).unwrap() {
            Some(Preview::Image(p)) => assert_eq!((p.width, p.height, p.format), (128, 128, "PNG")),
            _ => panic!("a png is a picture"),
        }
        let bad = d.join("b.png");
        std::fs::write(&bad, b"not a picture").unwrap();
        assert!(for_media(1, &bad, 13).is_err());
        // a clip that cannot be probed keeps its card with the reason
        assert!(matches!(for_media(1, &d.join("c.mp4"), 5).unwrap(), Some(Preview::Clip { video: true, size: 5, player: Err(_) })));
        assert!(for_media(1, &d.join("c.rs"), 5).unwrap().is_none());
        std::fs::remove_dir_all(&d).unwrap();
    }
}

#[cfg(test)]
mod svg_tests {
    use super::*;

    #[test]
    fn an_svg_is_told_from_text_and_pictures_by_its_head() {
        assert!(is_svg(b"<svg xmlns='x'/>"));
        assert!(is_svg(b"  \n<?xml version='1.0'?>\n<svg/>"));
        assert!(!is_svg(b"<html><body>captive portal</body></html>"));
        assert!(!is_svg(b"\x89PNG\r\n"));
        assert!(decode_bytes(b"<html>portal</html>").is_err());
    }
}
