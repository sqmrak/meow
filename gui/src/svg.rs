use eframe::egui::ColorImage;
use resvg::{tiny_skia, usvg};
use std::sync::{Arc, OnceLock};

// scanning the system fonts takes a while, once is enough for every badge of a page
fn fonts() -> Arc<usvg::fontdb::Database> {
    static DB: OnceLock<Arc<usvg::fontdb::Database>> = OnceLock::new();
    DB.get_or_init(|| {
        let mut db = usvg::fontdb::Database::new();
        db.load_system_fonts();
        Arc::new(db)
    })
    .clone()
}

// the size the picture asks for and its pixels at twice that size, so that it stays sharp on a scaled screen.
// the pixel edge stays under max_edge, old gpus refuse bigger textures
pub fn render(bytes: &[u8], max_edge: u32) -> Result<(u32, u32, ColorImage), String> {
    let opt = usvg::Options { fontdb: fonts(), ..usvg::Options::default() };
    let tree = usvg::Tree::from_data(bytes, &opt).map_err(|e| e.to_string())?;
    let size = tree.size();
    let (w, h) = (size.width(), size.height());
    if !(w >= 1.0 && h >= 1.0) {
        return Err("the svg has no size".to_string());
    }
    let scale = 2.0_f32.min(max_edge as f32 / w.max(h));
    let (pw, ph) = ((w * scale).ceil().max(1.0) as u32, (h * scale).ceil().max(1.0) as u32);
    let mut pixmap = tiny_skia::Pixmap::new(pw, ph).ok_or_else(|| "the svg is too big".to_string())?;
    resvg::render(&tree, tiny_skia::Transform::from_scale(scale, scale), &mut pixmap.as_mut());
    let pixels = ColorImage::from_rgba_premultiplied([pw as usize, ph as usize], pixmap.data());
    Ok((w.ceil() as u32, h.ceil() as u32, pixels))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_shape_is_drawn_at_double_size_and_garbage_is_an_error() {
        let svg = br##"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="10"><rect width="20" height="10" fill="#f00"/></svg>"##;
        let (w, h, px) = render(svg, 4096).unwrap();
        assert_eq!((w, h, px.size), (20, 10, [40, 20]));
        assert_eq!(px.pixels[0].to_array(), [255, 0, 0, 255]);
        assert!(render(b"<svg", 4096).is_err());
        assert!(render(br#"<svg xmlns="http://www.w3.org/2000/svg" width="0" height="0"/>"#, 4096).is_err());
    }
}
