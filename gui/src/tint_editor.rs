use crate::icons::{self, Icon};
use crate::settings::{self, Appearance, PRESETS};
use crate::theme::Palette;
use eframe::egui::{self, epaint, pos2, vec2, Align2, Color32, CornerRadius, FontId, Id, Rect, RichText, Sense, Shape, Stroke, TextEdit, Ui};

// sizes of the accent editor of exteria, in points
const CARD_HEIGHT: f32 = 112.0;
const CARD_RADIUS: u8 = 30;
const CHIP_SIDE: f32 = 44.0;
const CHIP_GAP: f32 = 12.0;
const LOBES: f32 = 10.0;
const COOKIE_RADIUS: f32 = 34.0;
const GRADIENT_STEPS: usize = 48;

fn with_alpha(c: Color32, a: u8) -> Color32 {
    Color32::from_rgba_unmultiplied(c.r(), c.g(), c.b(), a)
}

// dark ink on a light card, white on a dark one
fn ink_on(c: Color32) -> Color32 {
    let l = 0.299 * c.r() as f32 + 0.587 * c.g() as f32 + 0.114 * c.b() as f32;
    if l / 255.0 > 0.62 {
        Color32::from_rgb(26, 26, 26)
    } else {
        Color32::WHITE
    }
}

// ten lobes on a circle, drawn as a fan from the middle because the shape is not convex
fn cookie(center: egui::Pos2, turn: f32, color: Color32) -> Shape {
    let steps = 120;
    let mut mesh = epaint::Mesh::default();
    let middle = mesh.vertices.len() as u32;
    mesh.colored_vertex(center, color);
    for i in 0..=steps {
        let angle = i as f32 / steps as f32 * std::f32::consts::TAU;
        let r = COOKIE_RADIUS * (1.0 + 0.09 * (angle * LOBES).cos());
        let a = angle + turn;
        mesh.colored_vertex(center + vec2(r * a.cos(), r * a.sin()), color);
        if i > 0 {
            let at = middle + 1 + i as u32;
            mesh.add_triangle(middle, at - 1, at);
        }
    }
    Shape::mesh(mesh)
}

fn track(ui: &mut Ui, p: &Palette, label: &str, fraction: &mut f32, at: impl Fn(f32) -> Color32) -> bool {
    ui.horizontal(|ui| {
        let caption = ui.add_sized(vec2(76.0, 24.0), egui::Label::new(RichText::new(label).size(12.5).color(p.dim)));
        let width = ui.available_width();
        if width < 24.0 {
            return false;
        }
        let painter = ui.painter().clone();
        let background = painter.add(Shape::Noop);
        let response = ui.scope(|ui| {
            crate::widgets::slider_style(ui, true);
            ui.spacing_mut().slider_width = width;
            ui.add(egui::Slider::new(fraction, 0.0..=1.0)
                .show_value(false)
                .trailing_fill(false)
                .handle_shape(egui::style::HandleShape::Circle))
                .labelled_by(caption.id)
        }).inner;
        if response.is_pointer_button_down_on() {
            response.request_focus();
        }
        if ui.is_rect_visible(response.rect) {
            let band = Rect::from_center_size(response.rect.center(), vec2(response.rect.width(), if p.xcode { 7.0 } else { 10.0 }));
            painter.set(background, gradient_strip(band, &at, p.border));
        }
        let value = if label == "Hue" { format!("{:.0}°", *fraction * 360.0) } else { format!("{:.0}%", *fraction * 100.0) };
        response.on_hover_text(format!("{label} · {value}")).changed()
    }).inner
}

fn is_chosen(a: &Appearance, i: usize) -> bool {
    let (hue, sat) = PRESETS[i];
    let mut dh = (hue - a.hue).abs();
    if dh > 180.0 {
        dh = 360.0 - dh;
    }
    a.brightness > 0.97 && (sat - a.saturation).abs() < 0.03 && (sat == 0.0 || dh < 3.0)
}

// the accent editor: a card in the chosen color with its hex, three tracks and a row of ready colors.
// hex is the text of the field, it follows the color while the field is not being typed in
pub fn show(ui: &mut Ui, a: &mut Appearance, hex: &mut String) -> bool {
    let p = Palette::of(ui);
    if p.xcode {
        return show_flat(ui, &p, a, hex);
    }
    let mut changed = false;
    let width = ui.available_width();
    let color = a.accent();
    let ink = ink_on(color);

    let (card, _) = ui.allocate_exact_size(vec2(width, CARD_HEIGHT), Sense::hover());
    ui.painter().rect_filled(card, CornerRadius::same(CARD_RADIUS), color);
    let turn = a.hue / 360.0 * std::f32::consts::TAU / LOBES;
    ui.painter().add(cookie(pos2(card.right() - 64.0, card.center().y), turn, with_alpha(ink, 41)));

    let big = FontId::proportional(32.0);
    let hash = ui.painter().layout_no_wrap("#".to_string(), big.clone(), with_alpha(ink, 153));
    let hash_w = hash.size().x;
    ui.painter().galley(pos2(card.left() + 24.0, card.top() + 18.0 + (44.0 - hash.size().y) / 2.0), hash, ink);
    let digits = ui.painter().layout_no_wrap("888888".to_string(), big.clone(), ink).size().x;
    let field_id = Id::unique("meow-accent-hex");
    let field_rect = Rect::from_min_size(pos2(card.left() + 24.0 + hash_w + 1.0, card.top() + 18.0), vec2(digits.ceil() + 6.0, 44.0));
    let focused = ui.memory(|m| m.has_focus(field_id));
    if !focused {
        *hex = settings::hex_of(a.hue, a.saturation, a.brightness);
    }
    let mut field_ui = ui.new_child(egui::UiBuilder::new().max_rect(field_rect));
    field_ui.visuals_mut().text_cursor.stroke.color = ink;
    field_ui.visuals_mut().selection.bg_fill = with_alpha(ink, 70);
    field_ui.visuals_mut().override_text_color = Some(ink);
    let edit = TextEdit::singleline(hex).id(field_id).font(big).frame(egui::Frame::NONE).desired_width(field_rect.width()).char_limit(6).align(egui::Align2::LEFT_CENTER);
    if field_ui.put(field_rect, edit).changed() {
        hex.retain(|c| c.is_ascii_hexdigit());
        *hex = hex.to_uppercase();
        if let Some((h, s, b)) = settings::from_hex(hex) {
            (a.hue, a.saturation, a.brightness) = (h, s, b);
            changed = true;
        }
    }
    ui.painter().text(pos2(card.left() + 24.0, card.top() + 64.0 + 11.0), Align2::LEFT_CENTER, "accent color", FontId::proportional(15.0), with_alpha(ink, 153));

    ui.add_space(14.0);
    if sliders(ui, &p, a) {
        changed = true;
    }
    ui.add_space(16.0);
    let per_row = (((width + CHIP_GAP) / (CHIP_SIDE + CHIP_GAP)) as usize).max(1);
    for row in (0..PRESETS.len()).collect::<Vec<_>>().chunks(per_row) {
        ui.horizontal(|ui| {
            ui.spacing_mut().item_spacing.x = CHIP_GAP;
            for &i in row {
                let (rect, resp) = ui.allocate_exact_size(vec2(CHIP_SIDE, CHIP_SIDE), Sense::click());
                let on = is_chosen(a, i);
                // the chosen color is a rounded square, the others stay discs
                let radius = ui.ctx().animate_value_with_time(Id::unique(("meow-accent-chip", i)), if on { 14.0 } else { CHIP_SIDE / 2.0 }, if ui.style().animation_time == 0.0 { 0.0 } else { 0.28 });
                ui.painter().rect_filled(rect, CornerRadius::same(radius.round() as u8), settings::preset_color(i));
                if resp.hovered() && !on {
                    ui.painter().rect_stroke(rect, CornerRadius::same(radius.round() as u8), Stroke::new(2.0, p.faint), egui::StrokeKind::Outside);
                }
                if on {
                    icons::paint(ui.painter(), Icon::Check, Rect::from_center_size(rect.center(), vec2(24.0, 24.0)), Color32::WHITE);
                }
                if resp.clicked() {
                    let (h, s) = PRESETS[i];
                    (a.hue, a.saturation, a.brightness) = (h, s, 1.0);
                    changed = true;
                }
            }
        });
        ui.add_space(CHIP_GAP);
    }
    changed
}

// the gradient of a track as a strip of quads, both ends are rounded with the caps drawn in the end colors
fn gradient_strip(band: Rect, at: &impl Fn(f32) -> Color32, border: Color32) -> Shape {
    let radius = band.height() / 2.0;
    let left = Shape::circle_filled(pos2(band.left() + radius, band.center().y), radius, at(radius / band.width()));
    let right = Shape::circle_filled(pos2(band.right() - radius, band.center().y), radius, at(1.0 - radius / band.width()));
    let mut mesh = epaint::Mesh::default();
    let (x0, x1) = (band.left() + radius, band.right() - radius);
    for i in 0..=GRADIENT_STEPS {
        let x = x0 + (x1 - x0) * i as f32 / GRADIENT_STEPS as f32;
        let t = (x - band.left()) / band.width();
        mesh.colored_vertex(pos2(x, band.top()), at(t));
        mesh.colored_vertex(pos2(x, band.bottom()), at(t));
        if i > 0 {
            let k = (i * 2) as u32;
            mesh.add_triangle(k - 2, k - 1, k);
            mesh.add_triangle(k - 1, k + 1, k);
        }
    }
    let outline = Shape::rect_stroke(band, radius.ceil() as u8, Stroke::new(1.0, border), egui::StrokeKind::Inside);
    Shape::Vec(vec![left, right, Shape::mesh(mesh), outline])
}

fn sliders(ui: &mut Ui, p: &Palette, a: &mut Appearance) -> bool {
    let mut hue = a.hue / 360.0;
    let hue_changed = track(ui, p, "Hue", &mut hue, |t| settings::color(t * 360.0, 0.78, 1.0));
    if hue_changed {
        a.hue = hue * 360.0;
    }
    let saturation_changed = track(ui, p, "Saturation", &mut a.saturation, |t| settings::color(a.hue, t, a.brightness));
    let brightness_changed = track(ui, p, "Brightness", &mut a.brightness, |t| settings::color(a.hue, a.saturation, t));
    hue_changed || saturation_changed || brightness_changed
}

// the xcode design puts the hex beside the color well
fn show_flat(ui: &mut Ui, p: &Palette, a: &mut Appearance, hex: &mut String) -> bool {
    let mut changed = false;
    let color = a.accent();
    ui.horizontal(|ui| {
        let (well, _) = ui.allocate_exact_size(vec2(56.0, 30.0), Sense::hover());
        ui.painter().rect_filled(well, CornerRadius::same(6), color);
        ui.painter().rect_stroke(well, CornerRadius::same(6), Stroke::new(1.0, p.border), egui::StrokeKind::Inside);
        ui.label(RichText::new("#").monospace().size(13.0).color(p.dim));
        let field_id = Id::unique("meow-accent-hex");
        if !ui.memory(|m| m.has_focus(field_id)) {
            *hex = settings::hex_of(a.hue, a.saturation, a.brightness);
        }
        let edit = TextEdit::singleline(hex).id(field_id).font(egui::TextStyle::Monospace).char_limit(6).desired_width(72.0);
        if ui.add(edit).changed() {
            hex.retain(|c| c.is_ascii_hexdigit());
            *hex = hex.to_uppercase();
            if let Some((h, s, b)) = settings::from_hex(hex) {
                (a.hue, a.saturation, a.brightness) = (h, s, b);
                changed = true;
            }
        }
    });
    ui.add_space(8.0);
    if sliders(ui, p, a) {
        changed = true;
    }
    ui.add_space(8.0);
    ui.horizontal(|ui| {
        ui.spacing_mut().item_spacing.x = 8.0;
        for i in 0..PRESETS.len() {
            let (rect, resp) = ui.allocate_exact_size(vec2(22.0, 22.0), Sense::click());
            ui.painter().circle_filled(rect.center(), 9.5, settings::preset_color(i));
            if is_chosen(a, i) {
                ui.painter().circle_stroke(rect.center(), 11.0, Stroke::new(2.0, p.text));
            } else if resp.hovered() {
                ui.painter().circle_stroke(rect.center(), 11.0, Stroke::new(1.0, p.faint));
            }
            if resp.clicked() {
                let (h, s) = PRESETS[i];
                (a.hue, a.saturation, a.brightness) = (h, s, 1.0);
                changed = true;
            }
        }
    });
    changed
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gradient_slider_accepts_keyboard_input_after_a_click() {
        let ctx = egui::Context::default();
        crate::theme::install(&ctx, &crate::settings::Settings::default());
        let mut fraction = 0.5;
        let mut draw = |events| {
            let frame = ctx.run_ui(egui::RawInput {
                screen_rect: Some(Rect::from_min_size(egui::Pos2::ZERO, vec2(400.0, 100.0))),
                events,
                ..egui::RawInput::default()
            }, |ui| {
                let p = Palette::of(ui);
                track(ui, &p, "Hue", &mut fraction, |t| settings::color(t * 360.0, 0.78, 1.0));
            });
            let center = frame.shapes.iter().find_map(|entry| match &entry.shape {
                Shape::Circle(circle) if circle.radius > 5.0 => Some(circle.center),
                _ => None,
            });
            frame.drop_without_applying_deltas();
            (center, fraction)
        };
        let position = draw(vec![]).0.unwrap();
        for pressed in [true, false] {
            draw(vec![egui::Event::PointerMoved(position), egui::Event::PointerButton {
                pos: position,
                button: egui::PointerButton::Primary,
                pressed,
                modifiers: egui::Modifiers::NONE,
            }]);
        }
        let before = draw(vec![]).1;
        let after = draw(vec![egui::Event::Key {
            key: egui::Key::ArrowRight,
            physical_key: None,
            pressed: true,
            repeat: false,
            modifiers: egui::Modifiers::NONE,
        }]).1;
        assert!(after > before);
    }
}
