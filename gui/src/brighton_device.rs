use eframe::egui::{self, vec2, ColorImage, Context, Pos2, Rect, TextureHandle};
use resvg::tiny_skia::{
    self as skia, Color, GradientStop, LinearGradient, Paint, Path, PathBuilder, Point, Shader,
};

const BODY_WIDTH: f32 = 58.9;
const BODY_HEIGHT: f32 = 111.0;
const SIDE: f32 = 4.0;
const TOP: f32 = 1.4;
const SCALE: f32 = 4.0;
const SCREEN_WIDTH: f32 = 49.4;
const SCREEN_HEIGHT: f32 = 74.1;
const SCREEN_TOP: f32 = 18.4;
const HOME_X: f32 = BODY_WIDTH / 2.0;
const HOME_Y: f32 = (SCREEN_TOP + SCREEN_HEIGHT + BODY_HEIGHT) / 2.0;
const HOME_RADIUS: f32 = 5.3;

pub const SIZE: egui::Vec2 = vec2(
    (BODY_WIDTH + 2.0 * SIDE) * SCALE,
    (BODY_HEIGHT + TOP) * SCALE,
);

pub fn fit(viewport: Rect, percent: u8) -> Option<Rect> {
    let room = viewport.size() - vec2(16.0, 16.0);
    let scale = (room / SIZE).min_elem() * f32::from(percent) / 100.0;
    (scale > 0.0).then(|| Rect::from_center_size(viewport.center(), SIZE * scale))
}

pub struct Geometry {
    origin: Pos2,
    scale: f32,
}

impl Geometry {
    pub fn new(body: Rect) -> Self {
        let scale = SCALE * body.width() / SIZE.x;
        Self {
            origin: body.min + vec2(SIDE, TOP) * scale,
            scale,
        }
    }

    pub fn display(&self) -> Rect {
        Rect::from_min_size(
            self.origin + vec2((BODY_WIDTH - SCREEN_WIDTH) / 2.0, SCREEN_TOP) * self.scale,
            vec2(SCREEN_WIDTH, SCREEN_HEIGHT) * self.scale,
        )
    }

    pub fn button_at(&self, point: Pos2) -> Option<u8> {
        let v = (point - self.origin) / self.scale;
        if vec2(v.x - HOME_X, v.y - HOME_Y).length_sq() <= (HOME_RADIUS * 1.3).powi(2) {
            Some(3)
        } else if (35.0..=49.0).contains(&v.x) && (-TOP..=6.0).contains(&v.y) {
            Some(4)
        } else if (-SIDE..=3.8).contains(&v.x) && (27.5..=36.5).contains(&v.y) {
            Some(5)
        } else if (-SIDE..=3.8).contains(&v.x) && (38.5..=47.5).contains(&v.y) {
            Some(6)
        } else {
            None
        }
    }
}

#[derive(Default)]
pub struct Artwork {
    texture: Option<TextureHandle>,
    appearance: Option<(bool, Option<u8>, bool)>,
}

impl Artwork {
    pub fn texture(
        &mut self,
        ctx: &Context,
        dark: bool,
        held: Option<u8>,
        running: bool,
    ) -> &TextureHandle {
        let appearance = (dark, held, running);
        if self.appearance != Some(appearance) {
            let image = render(dark, held, running);
            if let Some(texture) = &mut self.texture {
                texture.set(image, crate::theme::IMAGE_FILTER);
            } else {
                self.texture = Some(ctx.load_texture(
                    "Brighton",
                    image,
                    crate::theme::IMAGE_FILTER,
                ));
            }
            self.appearance = Some(appearance);
        }
        self.texture.as_ref().expect("device artwork")
    }
}

fn color(rgb: u32) -> Color {
    Color::from_rgba8((rgb >> 16) as u8, (rgb >> 8) as u8, rgb as u8, 255)
}

fn gradient(from: (f32, f32), to: (f32, f32), colors: &[u32]) -> Shader<'static> {
    let stops = colors
        .iter()
        .enumerate()
        .map(|(i, value)| GradientStop::new(i as f32 / (colors.len() - 1) as f32, color(*value)))
        .collect();
    LinearGradient::new(
        Point::from_xy(from.0, from.1),
        Point::from_xy(to.0, to.1),
        stops,
        skia::SpreadMode::Pad,
        skia::Transform::identity(),
    )
    .expect("nonempty gradient")
}

fn solid(rgb: u32) -> Shader<'static> {
    Shader::SolidColor(color(rgb))
}

fn rounded([l, t, r, b]: [f32; 4], radius: f32) -> Path {
    // cubic quarter circles match android canvas round rects
    let k = radius * 0.552_284_8;
    let mut path = PathBuilder::new();
    path.move_to(l + radius, t);
    path.line_to(r - radius, t);
    path.cubic_to(r - radius + k, t, r, t + radius - k, r, t + radius);
    path.line_to(r, b - radius);
    path.cubic_to(r, b - radius + k, r - radius + k, b, r - radius, b);
    path.line_to(l + radius, b);
    path.cubic_to(l + radius - k, b, l, b - radius + k, l, b - radius);
    path.line_to(l, t + radius);
    path.cubic_to(l, t + radius - k, l + radius - k, t, l + radius, t);
    path.close();
    path.finish().expect("rounded device outline")
}

fn render(dark: bool, held: Option<u8>, running: bool) -> ColorImage {
    let pixel_scale = SCALE * 2.0;
    let [width, height] = [(SIZE.x * 2.0).ceil() as u32, (SIZE.y * 2.0).ceil() as u32];
    let mut surface = skia::Pixmap::new(width, height).expect("fixed size artwork");
    let transform = skia::Transform::from_scale(pixel_scale, pixel_scale)
        .post_translate(SIDE * pixel_scale, TOP * pixel_scale);
    let mut fill = |path: Path, shader| {
        surface.fill_path(
            &path,
            &Paint {
                shader,
                ..Paint::default()
            },
            skia::FillRule::Winding,
            transform,
            None,
        )
    };

    let sleep = if held == Some(4) {
        [0x4B5668, 0x9EADCA, 0x364252]
    } else if dark {
        [0x73777C, 0xE6E9ED, 0x565B62]
    } else {
        [0xB9BDC4, 0xFFFFFF, 0x9DA2AA]
    };
    fill(
        rounded([37.0, -TOP, 47.0, 1.0], 0.6),
        gradient((37.0, 0.0), (47.0, 0.0), &sleep),
    );
    for (kind, top) in [(5, 29.0), (6, 40.0)] {
        let down = held == Some(kind);
        let edge = if down { -0.6 } else { -1.3 };
        let bottom = top + 6.0;
        fill(
            rounded([edge - 0.2, top + 0.3, 1.5, bottom + 0.4], 1.0),
            Shader::SolidColor(if dark {
                Color::from_rgba8(0, 0, 0, 128)
            } else {
                Color::from_rgba8(48, 54, 66, 64)
            }),
        );
        let metal = match (dark, down) {
            (true, true) => [0x6E747D, 0x4A4F57, 0x30343A],
            (true, false) => [0xE6E9ED, 0x9BA2AC, 0x4A4F57],
            (false, true) => [0xC9CDD4, 0xA9AEB6, 0x868B94],
            (false, false) => [0xFFFFFF, 0xD3D7DE, 0x9CA2AB],
        };
        fill(
            rounded([edge, top, 1.5, bottom], 1.0),
            gradient((0.0, top), (0.0, bottom), &metal),
        );
        let highlight = skia::Rect::from_ltrb(edge + 1.0, top + 0.09, 1.5, top + 0.31)
            .expect("volume highlight");
        fill(
            PathBuilder::from_rect(highlight),
            Shader::SolidColor(Color::from_rgba8(
                255,
                255,
                255,
                if dark { 128 } else { 204 },
            )),
        );
    }

    let rim = if dark {
        [0xF4F5F7, 0x757C85, 0xE1E4E8, 0x4D535C, 0xD7DADE]
    } else {
        [0xFFFFFF, 0xB8BDC6, 0xF1F2F5, 0x9AA0A9, 0xE9EBEE]
    };
    fill(
        rounded([0.0, 0.0, BODY_WIDTH, BODY_HEIGHT], 8.6),
        gradient((0.0, 0.0), (BODY_WIDTH, BODY_HEIGHT), &rim),
    );
    fill(
        rounded([0.8, 0.8, 58.1, 110.2], 7.8),
        solid(if dark { 0x050608 } else { 0xD3D6DC }),
    );
    let glass = if dark {
        [0x24262A, 0x090A0C, 0x010203]
    } else {
        [0xFFFFFF, 0xF6F6F4, 0xEAEBEE]
    };
    fill(
        rounded([1.4, 1.4, 57.5, 109.6], 7.2),
        gradient((0.0, 0.0), (0.0, BODY_HEIGHT), &glass),
    );
    let circle = |x, y, radius| PathBuilder::from_circle(x, y, radius).expect("device circle");
    fill(
        circle(HOME_X, 9.0, 1.15),
        solid(if dark { 0x3B3F47 } else { 0xB9BDC4 }),
    );
    fill(
        circle(HOME_X, 9.0, 0.8),
        solid(if dark { 0x050810 } else { 0x3A3F4A }),
    );
    fill(circle(29.2, 8.8, 0.25), solid(0x253E60));
    let home_down = held == Some(3);
    fill(
        circle(HOME_X, HOME_Y, HOME_RADIUS),
        solid(if home_down {
            0x828C9C
        } else if dark {
            0x42464D
        } else {
            0xC4C8CF
        }),
    );
    let home = match (dark, home_down) {
        (true, true) => [0x353B45, 0x22252B],
        (true, false) => [0x08090B, 0x22252B],
        (false, true) => [0xDADDE3, 0xF0F1F4],
        (false, false) => [0xFFFFFF, 0xF0F1F4],
    };
    fill(
        circle(HOME_X, HOME_Y, HOME_RADIUS - 0.35),
        gradient(
            (HOME_X, HOME_Y - HOME_RADIUS),
            (HOME_X, HOME_Y + HOME_RADIUS),
            &home,
        ),
    );
    let glyph = match (dark, running) {
        (true, true) => 0x9DA1A8,
        (true, false) => 0x62666D,
        (false, true) => 0x7C828C,
        (false, false) => 0xA9ADB5,
    };
    surface.stroke_path(
        &rounded(
            [HOME_X - 1.8, HOME_Y - 1.8, HOME_X + 1.8, HOME_Y + 1.8],
            0.65,
        ),
        &Paint {
            shader: solid(glyph),
            ..Paint::default()
        },
        &skia::Stroke {
            width: 0.35,
            ..skia::Stroke::default()
        },
        transform,
        None,
    );
    ColorImage::from_rgba_premultiplied([width as usize, height as usize], surface.data())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_brighton_body_keeps_its_dimensions_and_key_positions() {
        let source = Geometry::new(Rect::from_min_size(egui::pos2(0.0, 0.0), SIZE));
        let moved = Geometry::new(Rect::from_min_size(egui::pos2(20.0, 40.0), SIZE * 0.5));
        assert!((source.display().size() * 0.5 - moved.display().size()).length() < 0.01);
        assert_eq!(moved.button_at(moved.origin + vec2(HOME_X, HOME_Y) * moved.scale), Some(3));
        assert_eq!(
            source.button_at(source.origin + vec2(HOME_X, HOME_Y) * SCALE),
            Some(3)
        );
        assert_eq!(
            source.button_at(source.origin + vec2(42.0, 0.0) * SCALE),
            Some(4)
        );
        assert_eq!(
            source.button_at(source.origin + vec2(-1.0, 31.0) * SCALE),
            Some(5)
        );
        assert_eq!(
            source.button_at(source.origin + vec2(-1.0, 42.0) * SCALE),
            Some(6)
        );
        assert_eq!(source.button_at(source.display().center()), None);
        let dark = render(true, None, false);
        let light = render(false, None, false);
        assert_eq!(dark.size, light.size);
        let x = dark.size[0] / 2;
        assert!(dark.pixels[36 * dark.size[0] + x].r() < 60);
        assert!(light.pixels[36 * light.size[0] + x].r() > 200);
    }
}

#[cfg(test)]
mod fit_tests {
    use super::*;

    #[test]
    fn scaling_preserves_proportions_and_fits_both_dimensions() {
        for size in [vec2(330.0, 850.0), vec2(850.0, 330.0), vec2(1000.0, 1000.0)] {
            let viewport = Rect::from_min_size(egui::pos2(12.0, 18.0), size);
            let full = fit(viewport, 100).unwrap();
            let small = fit(viewport, 60).unwrap();
            assert!(viewport.contains_rect(full) && full.contains_rect(small));
            assert!((full.width() / full.height() - SIZE.x / SIZE.y).abs() < 0.001);
            assert!((small.height() / full.height() - 0.6).abs() < 0.001);
            assert!((full.width() - (size.x - 16.0)).abs() < 0.001 || (full.height() - (size.y - 16.0)).abs() < 0.001);
        }
        let large = Rect::from_min_size(Pos2::ZERO, vec2(1000.0, 1000.0));
        assert!(fit(large, 100).unwrap().height() > SIZE.y);
        assert!(fit(Rect::from_min_size(Pos2::ZERO, vec2(10.0, 10.0)), 100).is_none());
    }
}
