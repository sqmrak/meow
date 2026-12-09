use crate::locale::tr;
// the about window: a small dialog over the project, the hero of the senko and shiro about screens
// (icon, name, tagline, two tiles) and the rows below it, each section rising in with a spring
use crate::app::App;
use crate::icons::{self, Icon};
use crate::motion::{self, Spring};
use crate::theme::Palette;
use crate::widgets;
use eframe::egui::{self, vec2, Align, CornerRadius, Id, Layout, Rect, RichText, Sense, Ui};

const REPO: &str = "https://github.com/sqmrak/meow";
const TAGLINE: &str = "parallel incremental build tool for legacy ios projects";

fn system() -> String {
    format!("{} \u{b7} {}", std::env::consts::OS, std::env::consts::ARCH)
}

// the rows of a section: icon, title, value, and a link when a click opens something
struct Line {
    icon: Icon,
    title: &'static str,
    value: String,
    link: Option<&'static str>,
}

fn line(icon: Icon, title: &'static str, value: impl Into<String>) -> Line {
    Line { icon, title, value: value.into(), link: None }
}

fn sections() -> Vec<(&'static str, Vec<Line>)> {
    vec![
        (
            tr("Build"),
            vec![
                line(Icon::Tag, "meow", meow::VERSION),
                line(Icon::Computer, tr("Host"), system()),
                line(Icon::Memory, tr("Slices"), "armv6 \u{b7} armv7 \u{b7} arm64 \u{b7} arm64e"),
                line(Icon::Package, tr("Packages"), tr("deb and ipa, written by meow")),
            ],
        ),
        (
            tr("Links"),
            vec![Line { icon: Icon::Code, title: "GitHub", value: "github.com/sqmrak/meow".into(), link: Some(REPO) }],
        ),
        (
            tr("Credits"),
            vec![
                line(Icon::Person, tr("Developer"), "sqmrak"),
                line(Icon::Palette, tr("Icons"), "Google Material Icons, Apache 2.0"),
                line(Icon::Article, tr("Font"), "Rubik, SIL Open Font License 1.1"),
            ],
        ),
    ]
}

fn tile(ui: &mut Ui, width: f32, caption: &str, value: &str) {
    let p = Palette::of(ui);
    let (rect, _) = ui.allocate_exact_size(vec2(width, 62.0), Sense::hover());
    ui.painter().rect_filled(rect, CornerRadius::same(18), p.field);
    ui.painter().text(rect.center() - vec2(0.0, 12.0), egui::Align2::CENTER_CENTER, caption, egui::FontId::proportional(11.5), p.dim);
    ui.painter().text(rect.center() + vec2(0.0, 10.0), egui::Align2::CENTER_CENTER, value, egui::FontId::proportional(15.0), p.text);
}

impl App {
    pub fn about_dialog(&mut self, ctx: &egui::Context) {
        if !self.show_about {
            return;
        }
        let id = Id::new("meow-about");
        let mut open_link = None;
        let modal = crate::overlay::show(ctx, id, 24, |ui| {
            let p = Palette::of(ui);
            ui.set_width(380.0);
            ui.vertical_centered(|ui| {
                let (icon, _) = ui.allocate_exact_size(vec2(88.0, 88.0), Sense::hover());
                ui.painter().image(self.langs.app_large(), icon, Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0)), egui::Color32::WHITE);
                ui.add_space(10.0);
                ui.label(RichText::new("meow").size(30.0).strong());
                ui.label(RichText::new(TAGLINE).size(12.5).color(p.dim));
                ui.add_space(12.0);
                ui.horizontal(|ui| {
                    let w = (ui.available_width() - 10.0) / 2.0;
                    ui.spacing_mut().item_spacing.x = 10.0;
                    tile(ui, w, tr("Version"), meow::VERSION);
                    tile(ui, w, tr("Host"), &system());
                });
            });
            ui.add_space(8.0);
            egui::ScrollArea::vertical().max_height(300.0).auto_shrink([false, true]).show(ui, |ui| {
                let mut n = 0;
                for (title, lines) in sections() {
                    // sections come in one after another, each rising from below with a wobble
                    let rise = motion::animate_from(ctx, id.with(("rise", n)), -(n as f32) * 0.35, 1.0, Spring::BOUNCY);
                    n += 1;
                    let t = rise.clamp(0.0, 1.0);
                    ui.add_space(8.0 + (1.0 - rise).max(0.0) * 14.0);
                    ui.scope(|ui| {
                        ui.set_opacity(t);
                        ui.label(RichText::new(title).size(12.5).strong().color(p.dim));
                        ui.add_space(4.0);
                        for (i, l) in lines.iter().enumerate() {
                            let (rect, resp) = ui.allocate_exact_size(vec2(ui.available_width(), 46.0), if l.link.is_some() { Sense::click() } else { Sense::hover() });
                            let radius = |first: bool, last: bool| CornerRadius { nw: if first { 18 } else { 5 }, ne: if first { 18 } else { 5 }, sw: if last { 18 } else { 5 }, se: if last { 18 } else { 5 } };
                            let fill = widgets::mix(p.field, p.raised, if resp.hovered() && l.link.is_some() { 0.0 } else { 0.0 });
                            ui.painter().rect_filled(rect, radius(i == 0, i + 1 == lines.len()), if resp.hovered() && l.link.is_some() { p.accent_soft } else { fill });
                            icons::paint(ui.painter(), l.icon, Rect::from_center_size(rect.left_center() + vec2(26.0, 0.0), vec2(22.0, 22.0)), p.accent);
                            ui.painter().text(rect.left_center() + vec2(50.0, -8.0), egui::Align2::LEFT_CENTER, l.title, egui::FontId::proportional(13.5), p.text);
                            ui.painter().text(rect.left_center() + vec2(50.0, 9.0), egui::Align2::LEFT_CENTER, &l.value, egui::FontId::proportional(11.5), p.dim);
                            if l.link.is_some() {
                                icons::paint(ui.painter(), Icon::OpenInNew, Rect::from_center_size(rect.right_center() - vec2(24.0, 0.0), vec2(18.0, 18.0)), p.faint);
                            }
                            if resp.clicked() {
                                open_link = l.link;
                            }
                            ui.add_space(2.0);
                        }
                    });
                }
            });
            ui.add_space(8.0);
            ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                if ui.add(egui::Button::new(RichText::new(tr("Close")).color(p.on_accent)).fill(p.accent).corner_radius(CornerRadius::same(16)).min_size(vec2(84.0, 32.0))).clicked() {
                    ui.close();
                }
            });
        });
        if let Some(url) = open_link {
            ctx.open_url(egui::OpenUrl::new_tab(url));
        }
        if modal.should_close() {
            self.show_about = false;
        }
    }
}
