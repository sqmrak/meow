use crate::theme::Palette;
use eframe::egui::{self, Color32, ColorImage, TextureHandle, TextureId};
use std::path::Path;

const OBJC: &[u8] = include_bytes!("../assets/lang-objc.png");
const C: &[u8] = include_bytes!("../assets/lang-c.png");
const SWIFT: &[u8] = include_bytes!("../assets/lang-swift.png");
const GO: &[u8] = include_bytes!("../assets/lang-go.png");
const RUST: &[u8] = include_bytes!("../assets/lang-rust.png");
const BRIGHTON: &[u8] = include_bytes!("../assets/brighton.png");
const CYDIA: &[u8] = include_bytes!("../assets/cydia.png");
// the app icon with rounded corners: a small one for rows and tabs, scaled down once with lanczos, and a large one for the about window
const APP_SMALL: &[u8] = include_bytes!("../assets/icon-64.png");
pub const APP_LARGE: &[u8] = include_bytes!("../assets/icon-256.png");

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Kind {
    ObjC,
    C,
    Swift,
    Go,
    Rust,
}

// .h is a c header here, the logo of c++ and of the other families is not shown
pub fn kind_of(path: &Path) -> Option<Kind> {
    let ext = path.extension()?.to_str()?.to_ascii_lowercase();
    match ext.as_str() {
        "c" | "h" => Some(Kind::C),
        "m" | "mm" | "x" | "xm" | "xmm" => Some(Kind::ObjC),
        "swift" => Some(Kind::Swift),
        "go" => Some(Kind::Go),
        "rs" => Some(Kind::Rust),
        _ => None,
    }
}

pub struct LangIcons {
    objc: TextureHandle,
    c: TextureHandle,
    swift: TextureHandle,
    go: TextureHandle,
    rust: TextureHandle,
    cydia: TextureHandle,
    brighton: TextureHandle,
    app_small: TextureHandle,
    app_large: TextureHandle,
}

fn texture(ctx: &egui::Context, name: &str, bytes: &[u8]) -> TextureHandle {
    // embedded assets must decode for every installation
    let img = meow::png::decode_png(bytes).unwrap_or_else(|e| panic!("bundled icon {}: {}", name, e));
    ctx.load_texture(name, ColorImage::from_rgba_unmultiplied([img.w, img.h], &img.px), crate::theme::IMAGE_FILTER)
}

impl LangIcons {
    pub fn load(ctx: &egui::Context) -> LangIcons {
        LangIcons { objc: texture(ctx, "lang-objc", OBJC), c: texture(ctx, "lang-c", C), swift: texture(ctx, "lang-swift", SWIFT), go: texture(ctx, "lang-go", GO), rust: texture(ctx, "lang-rust", RUST), cydia: texture(ctx, "cydia", CYDIA), brighton: texture(ctx, "brighton", BRIGHTON), app_small: texture(ctx, "app-64", APP_SMALL), app_large: texture(ctx, "app-256", APP_LARGE) }
    }

    pub fn app_small(&self) -> TextureId {
        self.app_small.id()
    }

    pub fn cydia(&self) -> TextureId {
        self.cydia.id()
    }

    pub fn brighton(&self) -> TextureId {
        self.brighton.id()
    }

    pub fn app_large(&self) -> TextureId {
        self.app_large.id()
    }

    // the texture and the tint to draw it with: the objective-c and rust logos are black masks drawn in the
    // color of the text, the others keep their own colors
    pub fn of(&self, path: &Path, p: &Palette) -> Option<(TextureId, Color32)> {
        Some(match kind_of(path)? {
            Kind::ObjC => (self.objc.id(), p.text),
            Kind::Rust => (self.rust.id(), p.text),
            Kind::C => (self.c.id(), Color32::WHITE),
            Kind::Swift => (self.swift.id(), Color32::WHITE),
            Kind::Go => (self.go.id(), Color32::WHITE),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extensions_pick_the_logo() {
        let k = |p: &str| kind_of(Path::new(p));
        assert_eq!(k("a/main.m"), Some(Kind::ObjC));
        assert_eq!(k("Tweak.XM"), Some(Kind::ObjC));
        assert_eq!(k("util.c"), Some(Kind::C));
        assert_eq!(k("util.h"), Some(Kind::C));
        assert_eq!(k("App.swift"), Some(Kind::Swift));
        assert_eq!(k("core.go"), Some(Kind::Go));
        assert_eq!(k("lib.rs"), Some(Kind::Rust));
        assert_eq!(k("lib.cpp"), None);
        assert_eq!(k("meow.toml"), None);
        assert_eq!(k("Makefile"), None);
    }

    #[test]
    fn the_app_icon_is_bundled_at_both_sizes() {
        for (bytes, edge) in [(APP_SMALL, 64), (APP_LARGE, 256)] {
            let img = meow::png::decode_png(bytes).unwrap();
            assert_eq!((img.w, img.h), (edge, edge));
            assert_eq!(img.px[3], 0, "the corner is clear");
            let mid = (edge / 2 * edge + edge / 2) * 4;
            assert_eq!(img.px[mid + 3], 255, "the middle is solid");
        }
    }

    #[test]
    fn the_bundled_logos_decode_and_are_square_with_a_clear_background() {
        for (name, bytes) in [("objc", OBJC), ("c", C), ("swift", SWIFT), ("go", GO), ("rust", RUST), ("cydia", CYDIA), ("brighton", BRIGHTON)] {
            let img = meow::png::decode_png(bytes).unwrap_or_else(|e| panic!("{}: {}", name, e));
            assert_eq!(img.w, img.h, "{}", name);
            assert_eq!(img.px.len(), img.w * img.h * 4);
            assert_eq!(img.px[3], 0, "{}: the corner is clear", name);
            assert!(img.px.chunks(4).any(|p| p[3] > 200), "{}: the logo is there", name);
        }
    }
}
