use crate::app::App;
use crate::file_dialog::{self, Pending};
use crate::icons::{self, Icon};
use crate::locale::tr;
use crate::theme::Palette;
use eframe::egui::{self, pos2, vec2, Color32, CornerRadius, FontId, Frame, Margin, Rect, Response, RichText, Sense, Stroke, StrokeKind, TextureId, Ui};
use std::path::{Path, PathBuf};
use std::task::Poll;

pub enum FileDialog {
    Project,
    Manifest,
    Files,
}

pub enum PickFor {
    Project,
    Files(PathBuf),
}

impl App {
    pub fn project_bar(&mut self, ui: &mut Ui) {
        let p = Palette::of(ui);
        let ctx = ui.ctx().clone();
        let mut switch = None;
        let mut close = false;
        let mut reveal = None;
        let mut choose_manifest = false;
        egui::Panel::top("projects")
            .exact_size(30.0)
            .frame(Frame::new().fill(p.window).inner_margin(egui::Margin::symmetric(12, 0)))
            .show(ui, |ui| {
                ui.horizontal_centered(|ui| {
                    let Some(current) = &self.work.project else { return };
                    egui::ComboBox::from_id_salt("project-picker")
                        .selected_text(current.name())
                        .width(150.0)
                        .truncate()
                        .show_ui(ui, |ui| {
                            let mut projects: Vec<_> = self.projects().collect();
                            projects.sort_by(|a, b| a.path.cmp(&b.path));
                            for project in projects {
                                let selected = project.path == current.path;
                                if ui.selectable_label(selected, project.name())
                                    .on_hover_text(project.path.display().to_string()).clicked() {
                                    switch = Some(project.path.clone());
                                    ui.close();
                                }
                            }
                            ui.menu_button(tr("Recent Projects"), |ui| {
                                for recent in &self.welcome.recent {
                                    if ui.add(egui::Button::new(recent).truncate()).on_hover_text(recent).clicked() {
                                        switch = Some(PathBuf::from(recent));
                                        ui.close();
                                    }
                                }
                            });
                            ui.separator();
                            if ui.button(tr("Open Project Manifest…")).clicked() {
                                choose_manifest = true;
                                ui.close();
                            }
                            if ui.button(tr("Show Project Folder")).clicked() {
                                reveal = Some(current.root.clone());
                                ui.close();
                            }
                            if ui.button(tr("Close Project")).clicked() {
                                close = true;
                                ui.close();
                            }
                        }).response.on_hover_text(format!("{} ({})", tr("Switch Project"), self.keymap.label(crate::keymap::Action::NextProject)));
                    if ui.button(tr("Open Project…")).on_hover_text(self.keymap.label(crate::keymap::Action::OpenProject)).clicked() {
                        self.file_dialog = Some(FileDialog::Project);
                    }
                    if ui.button(tr("Open Files…")).on_hover_text(self.keymap.label(crate::keymap::Action::OpenFiles)).clicked() {
                        self.file_dialog = Some(FileDialog::Files);
                    }
                    if let Some(error) = &self.welcome.error {
                        ui.add(egui::Label::new(RichText::new(error).color(p.error)).truncate())
                            .on_hover_text(error);
                    }
                });
            });
        if choose_manifest {
            self.file_dialog = Some(FileDialog::Manifest);
        }
        if let Some(path) = switch {
            self.open_project(&ctx, &path);
        }
        if let Some(path) = reveal {
            if let Err(error) = crate::file_dialog::reveal(&path) {
                self.say(error, true);
            }
        }
        if close {
            self.close_project();
        }
    }

    pub fn open_file_dialog(&mut self, ctx: &egui::Context) {
        let request = self.file_dialog.take();
        if self.pending_file_dialog.is_none() {
            if let Some(request) = request {
                let root = self.work.project.as_ref().map(|project| project.root.as_path());
                let (target, picker) = match request {
                    FileDialog::Project => (
                        PickFor::Project,
                        file_dialog::native_picker(tr("Open Project Folder"), root.and_then(Path::parent)),
                    ),
                    FileDialog::Manifest => (
                        PickFor::Project,
                        file_dialog::native_picker(tr("Open Project Manifest"), root)
                            .add_filter(tr("TOML project files"), &["toml"]),
                    ),
                    FileDialog::Files => {
                        let Some(project) = &self.work.project else { return };
                        let location = self.work.docs.get(self.work.active).map(|doc| doc.path.as_path()).or(root);
                        (PickFor::Files(project.path.clone()), file_dialog::native_picker(tr("Open Files"), location))
                    }
                };
                let pending = Pending::new(ctx, async move {
                    let files = match request {
                        FileDialog::Project => picker.pick_folder().await.into_iter().collect(),
                        FileDialog::Manifest => picker.pick_file().await.into_iter().collect(),
                        FileDialog::Files => picker.pick_files().await.unwrap_or_default(),
                    };
                    files.iter().map(|file| file.path().to_path_buf()).collect()
                });
                self.pending_file_dialog = Some((target, pending));
            }
        }
        self.poll_file_dialog(ctx);
    }

    pub fn poll_file_dialog(&mut self, ctx: &egui::Context) {
        let Some((_, pending)) = &mut self.pending_file_dialog else { return };
        let Poll::Ready(paths) = pending.poll() else { return };
        let (target, _) = self.pending_file_dialog.take().expect("polled file dialog");
        if paths.is_empty() || self.confirm.is_some() {
            return;
        }
        match target {
            PickFor::Project => self.open_project(ctx, &paths[0]),
            PickFor::Files(project) => {
                if self.work.project.as_ref().is_some_and(|active| active.path == project) {
                    for path in paths {
                        self.open_file(&path, None);
                    }
                }
            }
        }
    }

    pub fn welcome_screen(&mut self, ui: &mut Ui) {
        let p = Palette::of(ui);
        let ctx = ui.ctx().clone();
        let mut open = None;
        egui::CentralPanel::default().frame(Frame::new().fill(p.window)).show(ui, |ui| {
            let width = (ui.available_width() - 48.0).clamp(0.0, 1150.0);
            let wide = width >= 600.0;
            let height = ui.available_height();
            let list_height = (height - 64.0).clamp(180.0, 560.0);
            let measure_id = ui.scope_id().with(("welcome-height", wide));
            let measured = ui.data(|data| data.get_temp::<f32>(measure_id)).unwrap_or(height);
            let top = ((height - measured) / 2.0).max(16.0);
            egui::ScrollArea::vertical().id_salt("welcome-screen").auto_shrink(false).show(ui, |ui| {
                ui.add_space(top);
                ui.vertical_centered(|ui| {
                    let cards = ui.allocate_ui_with_layout(vec2(width, 0.0), egui::Layout::top_down(egui::Align::Min), |ui| {
                        if wide {
                            ui.horizontal_top(|ui| {
                                let gap = 16.0;
                                ui.spacing_mut().item_spacing.x = gap;
                                let side = (width * 0.32).clamp(240.0, 345.0);
                                let column = egui::Layout::top_down(egui::Align::Min);
                                ui.allocate_ui_with_layout(vec2(side, 0.0), column, |ui| {
                                    self.welcome_actions(ui, side, &p);
                                });
                                let list = width - side - gap;
                                open = ui.allocate_ui_with_layout(vec2(list, 0.0), column, |ui| {
                                    self.welcome_recent(ui, list, list_height, &p)
                                }).inner;
                            });
                        } else {
                            self.welcome_actions(ui, width, &p);
                            ui.add_space(8.0);
                            open = self.welcome_recent(ui, width, 344.0, &p);
                        }
                    });
                    let measured_now = cards.response.rect.height();
                    if (measured_now - measured).abs() > 0.5 {
                        ui.data_mut(|data| data.insert_temp(measure_id, measured_now));
                        ctx.request_repaint();
                    }
                });
                ui.add_space(16.0);
            });
        });
        if let Some(path) = open {
            self.open_project(&ctx, &path);
        }
    }

    fn welcome_actions(&mut self, ui: &mut Ui, width: f32, p: &Palette) {
        let margin = 22;
        welcome_card(p, margin).show(ui, |ui| {
            ui.set_width((width - 2.0 * f32::from(margin) - 2.0).max(0.0));
            ui.horizontal(|ui| {
                let (rect, _) = ui.allocate_exact_size(vec2(64.0, 64.0), Sense::hover());
                let uv = Rect::from_min_max(pos2(0.0, 0.0), pos2(1.0, 1.0));
                ui.painter().image(self.langs.app_large(), rect, uv, Color32::WHITE);
                ui.add_space(5.0);
                ui.label(RichText::new("meow").size(36.0).strong().color(p.text));
            });
            ui.add_space(22.0);
            let open = ui.add_sized([ui.available_width(), 43.0],
                egui::Button::new(RichText::new(tr("Open Project…")).color(p.on_accent))
                    .fill(p.accent).corner_radius(if p.xcode { 6 } else { 10 }));
            if open.on_hover_text(self.keymap.label(crate::keymap::Action::OpenProject)).clicked() {
                self.file_dialog = Some(FileDialog::Project);
            }
            ui.add_space(4.0);
            if welcome_action(ui, WelcomeIcon::Glyph(Icon::Doc), tr("Open Project Manifest…"), p).clicked() {
                self.file_dialog = Some(FileDialog::Manifest);
            }
            if crate::brighton::Brighton::available() && welcome_action(ui, WelcomeIcon::Image(self.langs.brighton()), "Brighton", p).clicked() {
                self.brighton.open = true;
            }
            if welcome_action(ui, WelcomeIcon::Glyph(Icon::Settings), tr("Settings…"), p).clicked() {
                self.show_settings = true;
            }
            ui.add_space(9.0);
            ui.label(RichText::new(tr("You can also drop a folder or a meow.toml onto this window.")).size(11.5).color(p.dim));
            if let Some(error) = &self.welcome.error {
                ui.add_space(6.0);
                ui.label(RichText::new(error).size(12.0).color(p.error));
            }
        });
    }

    fn welcome_recent(&self, ui: &mut Ui, width: f32, height: f32, p: &Palette) -> Option<PathBuf> {
        let margin = 16;
        welcome_card(p, margin).show(ui, |ui| {
            ui.set_width((width - 2.0 * f32::from(margin) - 2.0).max(0.0));
            ui.horizontal(|ui| {
                ui.add_space(8.0);
                ui.label(RichText::new(tr("Recent Projects")).size(17.0).strong().color(p.text));
            });
            ui.add_space(6.0);
            if self.welcome.recent.is_empty() {
                ui.horizontal(|ui| {
                    ui.add_space(8.0);
                    ui.label(RichText::new(tr("No recent projects")).size(13.0).color(p.dim));
                });
                ui.add_space(12.0);
                return None;
            }
            let viewport_height = (height - 64.0).max(116.0);
            egui::ScrollArea::vertical().id_salt("welcome-recent")
                .max_height(viewport_height).min_scrolled_height(viewport_height)
                .auto_shrink([false, true]).show(ui, |ui| {
                    let mut open = None;
                    for recent in &self.welcome.recent {
                        if ui.push_id(recent, |ui| recent_row(ui, recent, p)).inner.clicked() {
                            open = Some(PathBuf::from(recent));
                        }
                    }
                    open
                }).inner
        }).inner
    }
}

fn welcome_card(p: &Palette, margin: i8) -> Frame {
    Frame::new().fill(p.card).stroke(Stroke::new(1.0, p.border))
        .corner_radius(if p.xcode { 9 } else { 18 }).inner_margin(Margin::same(margin))
}

enum WelcomeIcon {
    Glyph(Icon),
    Image(TextureId),
}

fn welcome_action(ui: &mut Ui, icon: WelcomeIcon, label: &str, p: &Palette) -> Response {
    let (rect, response) = ui.allocate_exact_size(vec2(ui.available_width(), 32.0), Sense::click());
    response.widget_info(|| egui::WidgetInfo::labeled(egui::Role::Button, true, label));
    let ink = row_background(ui, rect, &response, p);
    let at = Rect::from_center_size(pos2(rect.left() + 17.0, rect.center().y), vec2(16.0, 16.0));
    match icon {
        WelcomeIcon::Glyph(icon) => icons::paint(ui.painter(), icon, at, ink),
        WelcomeIcon::Image(texture) => {
            let at = Rect::from_center_size(at.center(), vec2(20.0, 20.0));
            let uv = Rect::from_min_max(pos2(0.0, 0.0), pos2(1.0, 1.0));
            ui.painter().image(texture, at, uv, Color32::WHITE);
        }
    }
    row_text(ui, label, pos2(rect.left() + 32.0, rect.center().y), 13.0, ink, rect.right() - 6.0);
    response.on_hover_text(label)
}

fn recent_row(ui: &mut Ui, recent: &str, p: &Palette) -> Response {
    let path = Path::new(recent);
    // older recent lists may store the default manifest instead of its folder
    let name_path = if path.file_name() == Some("meow.toml".as_ref()) {
        path.parent().unwrap_or(path)
    } else {
        path
    };
    let name = name_path.file_name().map_or_else(|| name_path.display().to_string(), |name| name.to_string_lossy().into_owned());
    let (rect, response) = ui.allocate_exact_size(vec2(ui.available_width(), 57.0), Sense::click());
    response.widget_info(|| egui::WidgetInfo::labeled(egui::Role::Button, true, format!("{name}, {recent}")));
    let active = response.hovered() || response.has_focus() || response.is_pointer_button_down_on();
    let ink = row_background(ui, rect, &response, p);
    let painter = ui.painter();
    let tile = Rect::from_center_size(pos2(rect.left() + 26.0, rect.center().y), vec2(31.0, 31.0));
    painter.rect_filled(tile, if p.xcode { 6.0 } else { 9.0 }, if active { p.accent } else { p.field });
    let glyph = Rect::from_center_size(tile.center(), vec2(17.0, 17.0));
    icons::paint(painter, Icon::Folder, glyph, if active { p.on_accent } else { p.accent });
    let text_left = rect.left() + 51.0;
    let text_right = rect.right() - 31.0;
    row_text(ui, &name, pos2(text_left, rect.center().y - 8.0), 14.0, ink, text_right);
    row_text(ui, recent, pos2(text_left, rect.center().y + 9.0), 11.0, if active { ink } else { p.dim }, text_right);
    let arrow = Rect::from_center_size(pos2(rect.right() - 15.0, rect.center().y), vec2(16.0, 16.0));
    icons::paint(painter, Icon::ChevronRight, arrow, if active { ink } else { p.faint });
    response.on_hover_text(recent)
}

fn row_background(ui: &Ui, rect: Rect, response: &Response, p: &Palette) -> Color32 {
    let radius = CornerRadius::same(if p.xcode { 5 } else { 10 });
    let fill = if response.is_pointer_button_down_on() {
        Some(p.primary_container)
    } else if response.hovered() || response.has_focus() {
        Some(p.accent_soft)
    } else {
        None
    };
    if let Some(fill) = fill {
        ui.painter().rect_filled(rect, radius, fill);
    }
    if response.has_focus() {
        ui.painter().rect_stroke(rect, radius, Stroke::new(1.0, p.accent), StrokeKind::Inside);
    }
    if response.is_pointer_button_down_on() { p.on_primary_container }
    else if fill.is_some() { p.on_accent_soft }
    else { p.text }
}

fn row_text(ui: &Ui, text: &str, anchor: egui::Pos2, size: f32, color: Color32, right: f32) {
    let painter = ui.painter();
    let galley = painter.layout_job(crate::widgets::single_line(
        text.to_owned(), FontId::proportional(size), color, (right - anchor.x).max(0.0),
    ));
    painter.galley(anchor - vec2(0.0, galley.size().y * 0.5), galley, color);
}

#[cfg(test)]
mod tests {
    use super::*;
    use egui::{Event, Key, Modifiers, PointerButton, RawInput, Shape};

    #[test]
    fn recent_row_highlights_and_opens_from_its_far_edge_or_keyboard() {
        let ctx = egui::Context::default();
        let settings = crate::settings::Settings::default();
        crate::theme::install(&ctx, &settings);
        let draw = |events, focus| {
            let input = RawInput { screen_rect: Some(Rect::from_min_size(pos2(0.0, 0.0), vec2(430.0, 200.0))), events, ..RawInput::default() };
            let mut row = None;
            let mut accent = Color32::TRANSPARENT;
            let output = ctx.run_ui(input, |ui| {
                let p = Palette::of(ui);
                accent = p.accent_soft;
                let response = recent_row(ui, "/projects/Test Project/meow.toml", &p);
                if focus {
                    response.request_focus();
                }
                row = Some(response);
            });
            let row = row.unwrap();
            let highlighted = output.shapes.iter().any(|entry| {
                matches!(&entry.shape, Shape::Rect(shape) if shape.rect == row.rect && shape.fill == accent)
            });
            output.drop_without_applying_deltas();
            (row, highlighted)
        };
        let row = draw(vec![], false).0;
        let pos = pos2(row.rect.right() - 3.0, row.rect.center().y);
        let (row, highlighted) = draw(vec![Event::PointerMoved(pos)], false);
        assert!(row.hovered() && highlighted);
        let pointer = |pressed| Event::PointerButton { pos, button: PointerButton::Primary, pressed, modifiers: Modifiers::NONE };
        draw(vec![pointer(true)], false);
        assert!(draw(vec![pointer(false)], false).0.clicked());

        draw(vec![Event::PointerGone], true);
        let (row, highlighted) = draw(vec![], false);
        assert!(row.has_focus() && highlighted);
        let enter = Event::Key { key: Key::Enter, physical_key: None, pressed: true, repeat: false, modifiers: Modifiers::NONE };
        assert!(draw(vec![enter], false).0.clicked());
    }
}
