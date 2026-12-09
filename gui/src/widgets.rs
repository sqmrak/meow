use crate::icons::{self, Icon};
use crate::motion::{self, Spring};
use crate::theme::Palette;
use eframe::egui::{self, vec2, Align2, Color32, CornerRadius, FontId, Rect, Response, RichText, Sense, Stroke, Ui};

pub fn mix(a: Color32, b: Color32, t: f32) -> Color32 {
    let t = t.clamp(0.0, 1.0);
    let f = |x: u8, y: u8| (x as f32 + (y as f32 - x as f32) * t).round() as u8;
    Color32::from_rgba_unmultiplied(f(a.r(), b.r()), f(a.g(), b.g()), f(a.b(), b.b()), f(a.a(), b.a()))
}

pub fn fade(c: Color32, t: f32) -> Color32 {
    Color32::from_rgba_unmultiplied(c.r(), c.g(), c.b(), (c.a() as f32 * t.clamp(0.0, 1.0)).round() as u8)
}

// the state layer of material 3: the hover color fades in and out instead of switching
fn hover_layer(ui: &Ui, resp: &Response, on: bool) -> f32 {
    motion::animate_bool(ui.ctx(), resp.id.with("hover"), on && (resp.hovered() || resp.is_pointer_button_down_on()), Spring::SMOOTH)
}

// a pressed control shrinks and wobbles back when it is let go
fn press(ui: &Ui, resp: &Response, enabled: bool) -> f32 {
    motion::animate_bool(ui.ctx(), resp.id.with("press"), enabled && resp.is_pointer_button_down_on(), Spring::BOUNCY)
}

pub fn icon_button(ui: &mut Ui, icon: Icon, tip: &str, active: bool, enabled: bool) -> Response {
    let p = Palette::of(ui);
    let sense = if enabled { Sense::click() } else { Sense::hover() };
    let (rect, resp) = ui.allocate_exact_size(vec2(34.0, 32.0), sense);
    let layer = hover_layer(ui, &resp, enabled);
    let on = motion::animate_bool(ui.ctx(), resp.id.with("on"), enabled && active, Spring::SNAPPY);
    let squash = press(ui, &resp, enabled);
    let radius = CornerRadius::same(if p.xcode { 6 } else { 16 });
    if layer > 0.001 {
        ui.painter().rect_filled(rect, radius, fade(p.hover, layer));
    }
    if resp.has_focus() {
        ui.painter().rect_stroke(rect, radius, Stroke::new(1.0, p.accent), egui::StrokeKind::Inside);
    }
    if on > 0.001 {
        // the container grows out of the center, past its size and back
        let grown = Rect::from_center_size(rect.center(), vec2(rect.width() * on.clamp(0.0, 1.15), rect.height() * on.clamp(0.0, 1.15)));
        ui.painter().rect_filled(grown, radius, fade(p.accent_soft, on));
    }
    let color = if !enabled { fade(p.faint, 0.6) } else { mix(p.dim, p.on_accent_soft, on) };
    let compression = if p.xcode { 0.09 } else { 0.22 };
    let size = 20.0 * (1.0 - compression * squash);
    icons::paint_with(ui.painter(), icon, Rect::from_center_size(rect.center(), vec2(size, size)), color, active && enabled);
    resp.widget_info(|| egui::WidgetInfo::labeled(egui::Role::Button, enabled, tip));
    resp.on_hover_text(tip)
}

// the build button: the primary color, a pill
pub fn run_button(ui: &mut Ui, tip: &str, enabled: bool) -> Response {
    let p = Palette::of(ui);
    let sense = if enabled { Sense::click() } else { Sense::hover() };
    // the same size as an icon button, the stop button next to it must not look smaller
    let (rect, resp) = ui.allocate_exact_size(vec2(34.0, 32.0), sense);
    let layer = hover_layer(ui, &resp, enabled);
    let squash = press(ui, &resp, enabled);
    let body = Rect::from_center_size(rect.center(), vec2(rect.width() * (1.0 - 0.08 * squash), rect.height() * (1.0 - 0.1 * squash)));
    let fill = if enabled { mix(p.accent, p.on_accent, layer * 0.12) } else { fade(p.on_accent_soft, 0.12) };
    ui.painter().rect_filled(body, CornerRadius::same(if p.xcode { 7 } else { 16 }), fill);
    icons::paint_with(ui.painter(), Icon::Play, Rect::from_center_size(body.center(), vec2(22.0, 22.0)), if enabled { p.on_accent } else { fade(p.faint, 0.8) }, true);
    resp.widget_info(|| egui::WidgetInfo::labeled(egui::Role::Button, enabled, tip));
    resp.on_hover_text(tip)
}

pub struct Row<'a> {
    pub depth: usize,
    pub icon: Option<(Icon, Color32)>,
    pub text: &'a str,
    pub detail: Option<&'a str>,
    pub selected: bool,
    // Some(open) draws a disclosure arrow
    pub open: Option<bool>,
    pub bold: bool,
    // a bitmap logo instead of the glyph, with the tint to draw it in
    pub image: Option<(egui::TextureId, Color32)>,
    // the letter at the right edge and its color, for a file git sees as changed
    pub badge: Option<(&'a str, Color32)>,
}

impl<'a> Row<'a> {
    pub fn new(text: &'a str) -> Row<'a> {
        Row { depth: 0, icon: None, text, detail: None, selected: false, open: None, bold: false, image: None, badge: None }
    }
}

// one line of a navigator: arrow, icon, title and a dim detail. the selection is a rounded capsule of the
// secondary container that pops in with a small wobble
pub fn tree_row(ui: &mut Ui, row: Row) -> Response {
    let p = Palette::of(ui);
    let (rect, response) = ui.allocate_exact_size(vec2(ui.available_width(), crate::theme::row_height(ui)), Sense::click());
    let painter = ui.painter_at(rect);
    let pill = rect.shrink2(vec2(6.0, 1.0));
    let selected = motion::animate_bool(ui.ctx(), response.id.with("selected"), row.selected, Spring::SNAPPY);
    let hover = motion::animate_bool(ui.ctx(), response.id.with("hover"), response.hovered() && !row.selected, Spring::SMOOTH);
    if hover > 0.001 {
        painter.rect_filled(pill, CornerRadius::same(if p.xcode { 5 } else { 9 }), fade(p.hover, hover));
    }
    if selected > 0.001 {
        let inset = (1.0 - selected).clamp(-0.6, 1.0) * 7.0;
        // xcode paints the selection in the accent itself, material in the secondary container
        let (fill, radius) = if p.xcode { (p.accent, 5) } else { (p.accent_soft, 9) };
        painter.rect_filled(pill.shrink2(vec2(inset, inset * 0.45)), CornerRadius::same(radius), fade(fill, selected));
    }
    let ink = if row.selected && p.xcode { p.on_accent } else if row.selected { p.on_accent_soft } else { p.text };
    let mut x = rect.left() + 14.0 + row.depth as f32 * 16.0;
    if let Some(open) = row.open {
        let icon = if open { Icon::ChevronDown } else { Icon::ChevronRight };
        icons::paint(&painter, icon, Rect::from_center_size(egui::pos2(x + 6.0, rect.center().y), vec2(17.0, 17.0)), if row.selected && p.xcode { p.on_accent } else if row.selected { p.on_accent_soft } else { p.faint });
    }
    x += 19.0;
    // one square for every icon so the titles start on one line, bitmaps are a little smaller than glyphs
    let at = Rect::from_center_size(egui::pos2(x + 9.0, rect.center().y), vec2(18.0, 18.0));
    let logo = Rect::from_center_size(at.center(), vec2(16.0, 16.0));
    if let Some((texture, tint)) = row.image {
        painter.image(texture, logo, Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0)), tint);
        x += 27.0;
    } else if let Some((icon, color)) = row.icon {
        icons::paint(&painter, icon, at, if row.selected && p.xcode { p.on_accent } else { color });
        x += 27.0;
    }
    let right = rect.right() - if row.badge.is_some() { 34.0 } else { 10.0 };
    let galley = painter.layout_job(single_line(row.text.to_string(), FontId::proportional(13.5), ink, right - x));
    let title_width = galley.size().x;
    let top = egui::pos2(x, rect.center().y - galley.size().y / 2.0);
    painter.galley(top, galley.clone(), ink);
    if row.bold {
        // a second pass half a pixel over, the proportional font has no bold face here
        painter.galley(top + vec2(0.5, 0.0), galley, ink);
    }
    if let Some(detail) = row.detail {
        let detail_x = x + title_width + 8.0;
        if detail_x < right {
            let ink = if row.selected && p.xcode { p.on_accent } else if row.selected { p.on_accent_soft } else { p.faint };
            let detail = painter.layout_job(single_line(detail.to_string(), FontId::proportional(11.5), ink, right - detail_x));
            painter.galley(egui::pos2(detail_x, rect.center().y - detail.size().y / 2.0), detail, ink);
        }
    }
    if let Some((letter, color)) = row.badge {
        painter.text(egui::pos2(rect.right() - 18.0, rect.center().y), Align2::CENTER_CENTER, letter, FontId::proportional(12.5), color);
    }
    response
}

pub fn caption(ui: &mut Ui, text: &str) {
    let p = Palette::of(ui);
    ui.label(RichText::new(text.to_uppercase()).size(10.5).strong().color(p.faint));
}

// a titled block of the inspector, collapsible
pub fn section<R>(ui: &mut Ui, title: &str, body: impl FnOnce(&mut Ui) -> R) {
    let p = Palette::of(ui);
    egui::CollapsingHeader::new(RichText::new(title).size(12.0).strong().color(p.text))
        .default_open(true)
        .show(ui, |ui| {
            ui.add_space(2.0);
            body(ui);
            ui.add_space(4.0);
        });
    ui.add_space(2.0);
}

pub fn kv(ui: &mut Ui, key: &str, value: &str) {
    let p = Palette::of(ui);
    ui.horizontal_top(|ui| {
        ui.add_sized(vec2(78.0, 16.0), egui::Label::new(RichText::new(key).size(12.0).color(p.dim)));
        ui.add(egui::Label::new(RichText::new(value).size(12.0)).wrap());
    });
}

pub fn mono_block(ui: &mut Ui, text: &str) {
    let p = Palette::of(ui);
    egui::Frame::new().fill(p.field).corner_radius(CornerRadius::same(12)).inner_margin(egui::Margin::same(10)).show(ui, |ui| {
        ui.set_width(ui.available_width());
        ui.add(egui::Label::new(RichText::new(text).monospace().size(11.5)).wrap().selectable(true));
    });
}

pub fn badge(ui: &mut Ui, text: &str, color: Color32) {
    let galley = ui.painter().layout_no_wrap(text.to_string(), FontId::proportional(11.0), color);
    let size = galley.size() + vec2(14.0, 4.0);
    let (rect, _) = ui.allocate_exact_size(size, Sense::hover());
    ui.painter().rect_filled(rect, CornerRadius::same(10), Color32::from_rgba_unmultiplied(color.r(), color.g(), color.b(), 38));
    ui.painter().rect_stroke(rect, CornerRadius::same(10), Stroke::new(1.0, color.gamma_multiply(0.5)), egui::StrokeKind::Inside);
    ui.painter().galley(rect.center() - galley.size() / 2.0, galley, color);
}

// one pill of a row of choices: the chosen one is filled with the secondary container
fn choice(ui: &mut Ui, text: &str, on: bool) -> Response {
    let p = Palette::of(ui);
    let galley = ui.painter().layout_no_wrap(text.to_string(), FontId::proportional(12.5), p.text);
    let (rect, resp) = ui.allocate_exact_size(vec2(galley.size().x + 28.0, 30.0), Sense::click());
    let t = motion::animate_bool(ui.ctx(), resp.id.with("on"), on, Spring::SNAPPY);
    let layer = hover_layer(ui, &resp, !on);
    let squash = press(ui, &resp, true);
    let body = Rect::from_center_size(rect.center(), vec2(rect.width() * (1.0 - 0.05 * squash), rect.height() * (1.0 - 0.08 * squash)));
    let radius = CornerRadius::same(if p.xcode { 6 } else { 15 });
    if layer > 0.001 {
        ui.painter().rect_filled(body, radius, fade(p.hover, layer));
    }
    if t > 0.001 {
        ui.painter().rect_filled(body, radius, fade(p.accent_soft, t));
    }
    let color = mix(p.dim, p.on_accent_soft, t);
    ui.painter().galley(body.center() - galley.size() / 2.0, painter_galley(ui, text, color), color);
    resp
}

fn painter_galley(ui: &Ui, text: &str, color: Color32) -> std::sync::Arc<egui::Galley> {
    ui.painter().layout_no_wrap(text.to_string(), FontId::proportional(12.5), color)
}

// one tab of a strip, the open one is tinted with the secondary container
pub fn tab_pill(ui: &mut Ui, text: &str, on: bool) -> Response {
    choice(ui, text, on)
}

// a row of labels where one is chosen
pub fn segmented(ui: &mut Ui, current: &mut usize, labels: &[&str]) {
    ui.spacing_mut().item_spacing.x = 2.0;
    for (i, label) in labels.iter().enumerate() {
        if choice(ui, label, *current == i).clicked() {
            *current = i;
        }
    }
}

// the switch of material 3: the thumb grows, slides with a wobble and shows a check when it is on
pub fn toggle(ui: &mut Ui, on: &mut bool) -> Response {
    let p = Palette::of(ui);
    let (rect, mut resp) = ui.allocate_exact_size(vec2(50.0, 30.0), Sense::click());
    if resp.clicked() {
        *on = !*on;
        resp.mark_changed();
    }
    let ctx = ui.ctx();
    let t = motion::animate_bool(ctx, resp.id.with("slide"), *on, Spring::BOUNCY);
    let state = t.clamp(0.0, 1.0);
    let held = motion::animate_bool(ctx, resp.id.with("held"), resp.is_pointer_button_down_on(), Spring::SNAPPY);
    let track = rect.shrink2(vec2(0.0, 1.0));
    let radius = CornerRadius::same(14);
    ui.painter().rect_filled(track, radius, mix(p.field, p.accent, state));
    ui.painter().rect_stroke(track, radius, Stroke::new(2.0 * (1.0 - state), p.faint), egui::StrokeKind::Inside);
    // 14 px off, 20 px on, 25 px while held
    let d = 14.0 + 6.0 * state + 5.0 * held;
    let travel = rect.width() - 30.0;
    let x = rect.left() + 15.0 + t.clamp(-0.1, 1.12) * travel;
    let center = egui::pos2(x, rect.center().y);
    if resp.hovered() || held > 0.01 {
        ui.painter().circle_filled(center, d / 2.0 + 6.0, fade(mix(p.text, p.accent, state), 0.10 + 0.08 * held));
    }
    ui.painter().circle_filled(center, d / 2.0, mix(p.faint, p.on_accent, state));
    if state > 0.2 && !p.xcode {
        icons::paint(ui.painter(), Icon::Check, Rect::from_center_size(center, vec2(d - 5.0, d - 5.0)), fade(p.accent, state));
    }
    resp
}

pub fn single_line(text: String, font: FontId, color: Color32, width: f32) -> egui::text::LayoutJob {
    let width = width.max(0.0);
    let mut job = egui::text::LayoutJob::simple(text, font, color, width);
    job.wrap.max_rows = 1;
    job.wrap.break_anywhere = true;
    job.wrap.overflow_character = Some('…');
    job
}

pub fn settings_slider(ui: &mut Ui, slider: egui::Slider<'_>) -> Response {
    ui.scope(|ui| {
        slider_style(ui, false);
        ui.add(slider.trailing_fill(true).handle_shape(egui::style::HandleShape::Circle))
    }).inner
}

pub fn slider_style(ui: &mut Ui, gradient: bool) {
    let p = Palette::of(ui);
    // the gradient is painted below the native handle, so its plain rail has zero height
    ui.spacing_mut().slider_rail_height = if gradient { 0.0 } else if p.xcode { 5.0 } else { 8.0 };
    let v = ui.visuals_mut();
    let ink = if gradient { p.dim } else { p.accent };
    v.selection.bg_fill = p.accent;
    v.widgets.inactive.corner_radius = CornerRadius::same(if p.xcode { 3 } else { 4 });
    v.widgets.inactive.bg_fill = p.field;
    v.widgets.inactive.fg_stroke = Stroke::new(1.5, ink);
    v.widgets.hovered.bg_fill = p.raised_high;
    v.widgets.hovered.fg_stroke = Stroke::new(2.0, ink);
    v.widgets.hovered.expansion = 1.0;
    v.widgets.active.bg_fill = p.raised_high;
    v.widgets.active.fg_stroke = Stroke::new(2.0, p.accent);
    v.widgets.active.expansion = 1.5;
}
