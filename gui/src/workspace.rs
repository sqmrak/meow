use crate::locale::tr;
use crate::app::{App, Confirm, NavTab};
use crate::editor;
use crate::motion::{self, Spring};
use crate::widgets;
use crate::icons::{self, Icon};
use crate::keymap::Action;
use crate::theme::Palette;
use eframe::egui::{self, pos2, vec2, Align2, CornerRadius, FontId, Frame, Margin, Panel, Rect, RichText, Sense, Stroke, UiBuilder};

// below these widths a panel is hidden instead of squeezing the editor to nothing
const NAV_MIN_WINDOW: f32 = 640.0;
const INSPECTOR_MIN_WINDOW: f32 = 1060.0;

fn card(p: &Palette, margin: Margin) -> Frame {
    Frame::new().fill(p.card).stroke(Stroke::new(1.0, p.border)).corner_radius(CornerRadius::same(12)).outer_margin(margin)
}

// egui does not clip what a card holds to its rounded corners: the editor text, the filter bar and the tab strip
// run square into them. the four wedges between the arc and the corner are painted over in the window color and
// the border is drawn again on top
fn round_off(ui: &egui::Ui, p: &Palette, bounds: Rect) {
    const R: f32 = 12.0;
    const STEPS: usize = 10;
    let frame = bounds.expand(1.0);
    let painter = ui.ctx().layer_painter(ui.layer_id());
    let mut mesh = egui::epaint::Mesh::default();
    let corners = [
        (frame.left_top(), pos2(frame.left() + R, frame.top() + R), 180.0_f32),
        (frame.right_top(), pos2(frame.right() - R, frame.top() + R), 270.0),
        (frame.right_bottom(), pos2(frame.right() - R, frame.bottom() - R), 0.0),
        (frame.left_bottom(), pos2(frame.left() + R, frame.bottom() - R), 90.0),
    ];
    for (corner, center, start) in corners {
        let base = mesh.vertices.len() as u32;
        mesh.colored_vertex(corner, p.window);
        for i in 0..=STEPS {
            let a = (start + 90.0 * i as f32 / STEPS as f32).to_radians();
            mesh.colored_vertex(center + vec2(a.cos(), a.sin()) * R, p.window);
        }
        for i in 0..STEPS as u32 {
            mesh.add_triangle(base, base + 1 + i, base + 2 + i);
        }
    }
    painter.add(egui::Shape::mesh(mesh));
    painter.rect_stroke(frame, CornerRadius::same(R as u8), Stroke::new(1.0, p.border), egui::StrokeKind::Inside);
}

fn contrast(c: egui::Color32) -> egui::Color32 {
    let l = 0.2126 * c.r() as f32 + 0.7152 * c.g() as f32 + 0.0722 * c.b() as f32;
    if l > 165.0 {
        egui::Color32::BLACK
    } else {
        egui::Color32::WHITE
    }
}

const TAB_BAR: f32 = 42.0;
const JUMP_BAR: f32 = 30.0;
// the xcode design has a lower strip
const TAB_BAR_FLAT: f32 = 32.0;
const LEAD_W: f32 = 108.0;

// what a part of the path is drawn with
enum Look {
    Root,
    Glyph(Icon, egui::Color32),
    Logo(egui::TextureId, egui::Color32),
}

enum TabAct {
    Select(usize),
    Close(usize),
}

impl App {
    pub fn layout(&mut self, ui: &mut egui::Ui) {
        let p = Palette::of(ui);
        // the terminal sets it again if it still has the keyboard this frame
        self.term_focused = false;
        let width = ui.available_width();
        let nav = self.work.show_nav && self.navigator_fits(width);
        let inspector = !self.brighton.open && self.work.show_inspector && width >= INSPECTOR_MIN_WINDOW;
        if p.xcode {
            self.layout_flat(ui, &p, width, nav, inspector);
            return;
        }
        Panel::top("toolbar").exact_size(48.0).frame(Frame::new().fill(p.window).inner_margin(Margin::symmetric(12, 0))).show_separator_line(false).show(ui, |ui| self.toolbar(ui));
        if self.settings.show_status_bar {
            Panel::bottom("statusbar").exact_size(26.0).frame(Frame::new().fill(p.window).inner_margin(Margin::symmetric(12, 0))).show(ui, |ui| self.status_bar(ui));
        }
        Panel::left("rail").exact_size(46.0).resizable(false).frame(Frame::new().fill(p.window)).show_separator_line(false).show(ui, |ui| self.rail(ui));
        if nav {
            Panel::left("navigator")
                .default_size(260.0)
                .size_range(200.0..=(width * 0.4).max(200.0))
                .frame(card(&p, Margin { left: 0, right: 4, top: 0, bottom: 4 }))
                .show_separator_line(false)
                .show(ui, |ui| {
                    let bounds = ui.max_rect().intersect(ui.clip_rect());
                    self.navigator(ui);
                    round_off(ui, &p, bounds);
                });
        }
        if self.brighton.open {
            self.brighton_panel(ui, width);
        } else if inspector {
            Panel::right("inspector")
                .default_size(290.0)
                .size_range(230.0..=(width * 0.34).max(230.0))
                .frame(card(&p, Margin { left: 4, right: 8, top: 0, bottom: 4 }))
                .show_separator_line(false)
                .show(ui, |ui| {
                    let bounds = ui.max_rect().intersect(ui.clip_rect());
                    self.inspector(ui);
                    round_off(ui, &p, bounds);
                });
        }
        if self.work.show_console {
            // the height is kept here: a panel that is not sized by its content stays at the default
            Panel::bottom("console")
                .resizable(false)
                .exact_size(self.work.console_height.clamp(100.0, (ui.available_height() * 0.75).max(100.0)))
                .frame(card(&p, Margin { left: 4, right: if inspector { 4 } else { 8 }, top: 0, bottom: 4 }))
                .show_separator_line(false)
                .show(ui, |ui| {
                    let bounds = ui.max_rect().intersect(ui.clip_rect());
                    self.console(ui);
                    round_off(ui, &p, bounds);
                });
        }
        let right = if inspector || self.work.show_console { 4 } else { 8 };
        egui::CentralPanel::default().frame(card(&p, Margin { left: 4, right, top: 0, bottom: 4 })).show(ui, |ui| {
            let bounds = ui.max_rect().intersect(ui.clip_rect());
            self.editor_area(ui);
            round_off(ui, &p, bounds);
        });
    }

    pub(crate) fn navigator_fits(&self, width: f32) -> bool {
        width >= if self.brighton.open { 1000.0 } else { NAV_MIN_WINDOW }
    }

    pub fn brighton_panel(&mut self, ui: &mut egui::Ui, width: f32) {
        let p = Palette::of(ui);
        let limit = (width * 0.43).max(280.0);
        let (frame, separator) = if p.xcode {
            (Frame::new().fill(p.card), true)
        } else {
            (card(&p, Margin { left: 4, right: 8, top: 0, bottom: 4 }), false)
        };
        Panel::right("brighton")
            .default_size(376.0_f32.min(limit))
            .size_range(280.0..=limit)
            .frame(frame)
            .show_separator_line(separator)
            .show(ui, |ui| {
                let bounds = ui.max_rect().intersect(ui.clip_rect());
                self.brighton.show(ui, &self.settings);
                if !p.xcode {
                    round_off(ui, &p, bounds);
                }
            });
    }

    // the xcode design: panes side by side with a hairline between them, no floating cards, no rail.
    // the navigators are picked by the icons at the top of the navigator
    fn layout_flat(&mut self, ui: &mut egui::Ui, p: &Palette, width: f32, nav: bool, inspector: bool) {
        let flat = |fill: egui::Color32| Frame::new().fill(fill);
        Panel::top("toolbar").exact_size(46.0).frame(flat(p.window).inner_margin(Margin::symmetric(12, 0))).show_separator_line(true).show(ui, |ui| self.toolbar(ui));
        if self.settings.show_status_bar {
            Panel::bottom("statusbar").exact_size(24.0).frame(flat(p.window).inner_margin(Margin::symmetric(12, 0))).show_separator_line(true).show(ui, |ui| self.status_bar(ui));
        }
        if nav {
            Panel::left("navigator").default_size(260.0).size_range(200.0..=(width * 0.4).max(200.0)).frame(flat(p.sidebar)).show_separator_line(true).show(ui, |ui| self.navigator(ui));
        }
        if self.brighton.open {
            self.brighton_panel(ui, width);
        } else if inspector {
            Panel::right("inspector").default_size(290.0).size_range(230.0..=(width * 0.34).max(230.0)).frame(flat(p.sidebar)).show_separator_line(true).show(ui, |ui| self.inspector(ui));
        }
        if self.work.show_console {
            Panel::bottom("console")
                .resizable(false)
                .exact_size(self.work.console_height.clamp(100.0, (ui.available_height() * 0.75).max(100.0)))
                .frame(flat(p.card))
                .show_separator_line(true)
                .show(ui, |ui| self.console(ui));
        }
        egui::CentralPanel::default().frame(flat(p.card)).show(ui, |ui| self.editor_area(ui));
    }

    // one place of the rail: the indicator of the open one grows out of its center with a wobble
    fn rail_button(&self, ui: &mut egui::Ui, icon: Icon, tip: &str, on: bool) -> (egui::Response, Rect) {
        let p = Palette::of(ui);
        let (rect, resp) = ui.allocate_exact_size(vec2(46.0, 46.0), Sense::click());
        let t = motion::animate_bool(ui.ctx(), resp.id.with("indicator"), on, Spring::BOUNCY);
        let hover = motion::animate_bool(ui.ctx(), resp.id.with("hover"), resp.hovered() && !on, Spring::SMOOTH);
        let press = motion::animate_bool(ui.ctx(), resp.id.with("press"), resp.is_pointer_button_down_on(), Spring::BOUNCY);
        let pill = Rect::from_center_size(rect.center(), vec2(40.0, 30.0));
        if hover > 0.001 {
            ui.painter().rect_filled(pill, CornerRadius::same(15), widgets::fade(p.hover, hover));
        }
        if t > 0.001 {
            let grown = Rect::from_center_size(pill.center(), vec2(pill.width() * t.clamp(0.0, 1.12), pill.height()));
            ui.painter().rect_filled(grown, CornerRadius::same(15), widgets::fade(p.accent_soft, t));
        }
        let size = 24.0 * (1.0 - 0.2 * press);
        icons::paint(ui.painter(), icon, Rect::from_center_size(rect.center(), vec2(size, size)), widgets::mix(p.dim, p.on_accent_soft, t));
        (resp.on_hover_text(tip), rect)
    }

    // the icon rail at the left edge, a click on the open tab closes the navigator
    fn rail(&mut self, ui: &mut egui::Ui) {
        let p = Palette::of(ui);
        ui.with_layout(egui::Layout::bottom_up(egui::Align::Min), |ui| {
            ui.add_space(8.0);
            let tip = format!("{} ({})", tr("Settings"), self.keymap.label(Action::OpenSettings));
            if self.rail_button(ui, Icon::Settings, &tip, self.show_settings).0.clicked() {
                self.show_settings = !self.show_settings;
            }
            if self.rail_button(ui, Icon::Info, tr("About meow"), self.show_about).0.clicked() {
                self.show_about = !self.show_about;
            }
        });
        let (errors, warnings) = self.issue_counts();
        ui.add_space(6.0);
        for (tab, icon, tip) in [(NavTab::Project, Icon::Tree, tr("Project")), (NavTab::Plan, Icon::List, tr("Plan")), (NavTab::Issues, Icon::Warning, tr("Issues"))] {
            let on = self.work.nav_tab == tab && self.work.show_nav;
            let (resp, rect) = self.rail_button(ui, icon, tip, on);
            let count = if tab == NavTab::Issues { errors + warnings } else { 0 };
            if count > 0 {
                let color = if errors > 0 { p.error } else { p.warning };
                let text = if count > 99 { "99+".to_string() } else { count.to_string() };
                let g = ui.painter().layout_no_wrap(text, FontId::proportional(10.0), contrast(color));
                let size = g.size() + vec2(8.0, 2.0);
                let badge = Rect::from_min_size(pos2(rect.center().x + 4.0, rect.center().y - 14.0), vec2(size.x.max(16.0), 15.0));
                ui.painter().rect_filled(badge, CornerRadius::same(8), color);
                ui.painter().galley(badge.center() - g.size() / 2.0, g, contrast(color));
            }
            if resp.clicked() {
                if self.work.nav_tab == tab {
                    self.work.show_nav = !self.work.show_nav;
                } else {
                    self.work.nav_tab = tab;
                    self.work.show_nav = true;
                }
            }
        }
    }

    // the bar at the bottom: counts, the scheme and where the cursor is, in the quiet colors of the window
    fn status_bar(&self, ui: &mut egui::Ui) {
        let p = Palette::of(ui);
        let (errors, warnings) = self.issue_counts();
        let fg = p.dim;
        let size = 11.5;
        ui.horizontal_centered(|ui| {
            ui.spacing_mut().item_spacing.x = 6.0;
            ui.label(icons::text(Icon::Error, 14.0).color(if errors > 0 { p.error } else { p.faint }));
            ui.label(RichText::new(errors.to_string()).size(size).color(fg));
            ui.add_space(6.0);
            ui.label(icons::text(Icon::Warning, 14.0).color(if warnings > 0 { p.warning } else { p.faint }));
            ui.label(RichText::new(warnings.to_string()).size(size).color(fg));
            if let Some(name) = &self.work.scheme.name {
                ui.add_space(10.0);
                ui.label(icons::text(Icon::Target, 14.0).color(p.accent));
                let slice = self.work.scheme.slice.as_ref().map(|s| format!(" ({})", s)).unwrap_or_default();
                ui.label(RichText::new(format!("{}{}", name, slice)).size(size).color(fg));
            }
            if self.work.build.running {
                ui.add_space(10.0);
                ui.label(RichText::new(format!("building {} of {}", self.work.build.done, self.work.build.total)).size(size).color(p.accent));
            } else if let Some(v) = &self.work.plan.view {
                let stale = v.steps.iter().filter(|s| !s.fresh).count();
                if stale > 0 {
                    ui.add_space(10.0);
                    ui.label(RichText::new(format!("{} stale", stale)).size(size).color(p.warning));
                }
            }
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                if let Some(doc) = self.work.docs.get(self.work.active) {
                    // the viewer has no cursor and no language
                    if doc.preview.is_none() {
                        ui.label(RichText::new(crate::highlight::name_of(&doc.path)).size(size).color(fg));
                        ui.add_space(10.0);
                        ui.label(RichText::new(format!("Ln {}, Col {}", doc.cursor.0, doc.cursor.1)).size(size).color(fg));
                    }
                    if doc.dirty {
                        ui.add_space(10.0);
                        ui.label(RichText::new(format!("edited, {} saves", self.keymap.label(Action::Save))).size(size).color(p.accent));
                    }
                }
            });
        });
    }

    fn editor_area(&mut self, ui: &mut egui::Ui) {
        let area = ui.available_rect_before_wrap();
        if self.work.docs.is_empty() {
            self.placeholder(ui, area);
            return;
        }
        self.record_history();
        let tabs = Rect::from_min_size(area.min, vec2(area.width(), if crate::theme::xcode() { TAB_BAR_FLAT } else { TAB_BAR }));
        // the path above the code takes no room when it is switched off
        let crumbs = Rect::from_min_size(tabs.left_bottom(), vec2(area.width(), if self.settings.show_breadcrumbs { JUMP_BAR } else { 0.0 }));
        let body = Rect::from_min_max(crumbs.left_bottom(), area.max);
        ui.allocate_rect(area, Sense::hover());

        let act = self.tab_bar(ui, tabs);
        match act {
            Some(TabAct::Select(i)) => self.work.active = i,
            Some(TabAct::Close(i)) => self.close_doc(i),
            None => {}
        }
        if self.work.docs.is_empty() {
            return;
        }
        self.work.active = self.work.active.min(self.work.docs.len() - 1);
        if self.settings.show_breadcrumbs {
            self.jump_bar(ui, crumbs);
        }

        let doc = &self.work.docs[self.work.active];
        let issues: Vec<&crate::diag::Issue> = self.work.issues.iter().filter(|i| i.file.as_deref() == Some(doc.path.as_path())).collect();
        let mut child = ui.new_child(UiBuilder::new().max_rect(body));
        // the text scrolls under the tab strip and must not run out of the card below it
        child.shrink_clip_rect(body);
        let doc = &mut self.work.docs[self.work.active];
        if doc.preview.is_some() {
            if let Some(e) = crate::preview::show(&mut child, doc) {
                self.say(e, true);
            }
            return;
        }
        let page = doc.md.as_ref().is_some_and(|m| m.on);
        let mut clicked = None;
        if page {
            let base = doc.path.parent().map(|p| p.to_path_buf()).unwrap_or_default();
            if let Some(md) = doc.md.as_mut() {
                clicked = crate::markdown::show(&mut child, &doc.text, &base, md);
            }
        } else {
            let out = editor::show(&mut child, doc, &issues, &self.settings);
            if out.changed {
                doc.dirty = true;
                doc.last_edit = Some(std::time::Instant::now());
            }
        }
        if let Some(md) = doc.md.as_mut() {
            // the switch floats over the corner of the text, the same place in both views
            let at = Rect::from_min_size(pos2(body.right() - 46.0, body.top() + 6.0), vec2(34.0, 32.0));
            let tip = format!("{} ({})", if page { tr("Edit the text") } else { tr("Show the page") }, self.keymap.label(Action::TogglePreview));
            let flip = child.put(at, |ui: &mut egui::Ui| widgets::icon_button(ui, if page { Icon::Code } else { Icon::Article }, &tip, page, true)).clicked();
            if flip {
                md.on = !md.on;
            }
        }
        if let Some(link) = clicked {
            self.follow_link(&link);
        }
    }

    // a link in a rendered readme: a web address goes to the system opener, a path opens in the editor
    fn follow_link(&mut self, link: &str) {
        let web = ["http://", "https://", "mailto:"].iter().any(|s| link.starts_with(s));
        if web {
            if let Err(e) = crate::preview::opener(std::path::Path::new(link)).spawn() {
                self.say(format!("could not open {}: {}", link, e), true);
            }
            return;
        }
        let Some(base) = self.work.docs.get(self.work.active).and_then(|d| d.path.parent().map(|p| p.to_path_buf())) else { return };
        let rel = link.split(['#', '?']).next().unwrap_or(link);
        if rel.is_empty() {
            return;
        }
        let path = base.join(rel);
        if path.is_file() {
            self.open_file(&path, None);
        } else {
            self.say(format!("{} is not a file of the project", rel), true);
        }
    }

    // the path of the open file, every part with the icon it has in the navigator
    fn jump_bar(&self, ui: &mut egui::Ui, bar: Rect) {
        let p = Palette::of(ui);
        let painter = ui.painter_at(bar);
        painter.rect_filled(bar, 0, if p.xcode { p.sidebar } else { p.raised });
        painter.line_segment([bar.left_bottom(), bar.right_bottom()], Stroke::new(1.0, p.border));
        let Some(project) = &self.work.project else { return };
        let doc = &self.work.docs[self.work.active];
        let rel = doc.path.strip_prefix(&project.root).unwrap_or(&doc.path);
        let names: Vec<String> = rel.components().map(|c| c.as_os_str().to_string_lossy().into_owned()).collect();
        let project_name = project.name();
        let mut x = bar.left() + 14.0;
        let cy = bar.center().y;
        let last = names.len();
        let mut crumb = |x: &mut f32, text: &str, look: Look, strong: bool| {
            let at = Rect::from_center_size(pos2(*x + 9.0, cy), vec2(18.0, 18.0));
            match look {
                Look::Root => {
                    painter.image(self.langs.app_small(), at, Rect::from_min_max(pos2(0.0, 0.0), pos2(1.0, 1.0)), egui::Color32::WHITE);
                }
                Look::Glyph(icon, color) => icons::paint(&painter, icon, at, color),
                Look::Logo(texture, tint) => {
                    painter.image(texture, at, Rect::from_min_max(pos2(0.0, 0.0), pos2(1.0, 1.0)), tint);
                }
            }
            *x += 26.0;
            let color = if strong { p.text } else { p.dim };
            let g = painter.layout_no_wrap(text.to_string(), FontId::proportional(12.5), color);
            let w = g.size().x;
            painter.galley(pos2(*x, cy - g.size().y / 2.0), g, color);
            *x += w + 6.0;
        };
        crumb(&mut x, &project_name, Look::Root, last == 0);
        for (i, name) in names.iter().enumerate() {
            icons::paint(&painter, Icon::ChevronRight, Rect::from_center_size(pos2(x + 6.0, cy), vec2(16.0, 16.0)), p.faint);
            x += 18.0;
            let look = if i + 1 == names.len() {
                match self.langs.of(std::path::Path::new(name), &p) {
                    Some((texture, tint)) => Look::Logo(texture, tint),
                    None => Look::Glyph(crate::preview::icon_of(std::path::Path::new(name)).unwrap_or(Icon::Doc), p.faint),
                }
            } else {
                Look::Glyph(Icon::Folder, p.folder)
            };
            crumb(&mut x, name, look, i + 1 == names.len());
            if x > bar.right() {
                break;
            }
        }
    }

    // the strip above the code: the open documents, back and forward, and a list of everything open
    fn tab_bar(&mut self, ui: &mut egui::Ui, strip: Rect) -> Option<TabAct> {
        let p = Palette::of(ui);
        let top_corners = CornerRadius { nw: if p.xcode { 0 } else { 12 }, ne: if p.xcode { 0 } else { 12 }, sw: 0, se: 0 };
        let mut act = None;
        let mut reveal = None;
        let chrome = ui.painter_at(strip);
        chrome.rect_filled(strip, 0, if p.xcode { p.sidebar } else { p.card });
        chrome.line_segment([strip.left_bottom(), strip.right_bottom()], Stroke::new(1.0, p.border));

        let lead = Rect::from_min_size(pos2(strip.left() + 6.0, strip.top()), vec2(LEAD_W, strip.height()));
        let mut chosen = None;
        ui.scope_builder(UiBuilder::new().max_rect(lead).layout(egui::Layout::left_to_right(egui::Align::Center)), |ui| {
            ui.spacing_mut().item_spacing.x = 0.0;
            let list = widgets::icon_button(ui, Icon::List, tr("Open documents"), false, true);
            egui::Popup::menu(&list).show(|ui| {
                ui.set_min_width(220.0);
                egui::ScrollArea::vertical().max_height(280.0).show(ui, |ui| {
                    for (i, doc) in self.work.docs.iter().enumerate() {
                        let name = self.work.project.as_ref().and_then(|p| doc.path.strip_prefix(&p.root).ok()).unwrap_or(&doc.path).display().to_string();
                        if ui.selectable_label(i == self.work.active, name).clicked() {
                            chosen = Some(i);
                            ui.close();
                        }
                    }
                });
            });
            if widgets::icon_button(ui, Icon::Back, tr("Go back"), false, self.can_go(false)).clicked() {
                self.go(false);
            }
            if widgets::icon_button(ui, Icon::Forward, tr("Go forward"), false, self.can_go(true)).clicked() {
                self.go(true);
            }
        });
        if let Some(i) = chosen {
            act = Some(TabAct::Select(i));
        }

        let painter = ui.painter_at(strip);
        painter.line_segment([pos2(strip.left() + LEAD_W + 8.0, strip.top() + 10.0), pos2(strip.left() + LEAD_W + 8.0, strip.bottom() - 10.0)], Stroke::new(1.0, p.border));
        let content_left = strip.left() + LEAD_W + 14.0;
        let content_right = strip.right() - 6.0;
        let available = (content_right - content_left).max(0.0);
        if available < 65.0 {
            return act;
        }
        let tab_area = Rect::from_min_max(pos2(content_left, strip.top()), pos2(content_right, strip.bottom()));
        let painter = ui.painter_at(tab_area);
        let tab_width = |i: usize| {
            let g = painter.layout_no_wrap(self.work.docs[i].title(), FontId::proportional(12.5), p.text);
            (g.size().x + 74.0).clamp(112.0, 224.0).min(available)
        };

        let active = chosen.unwrap_or(self.work.active);
        let mut first = active;
        let mut occupied = tab_width(active);
        while first > 0 {
            let previous = tab_width(first - 1) + 2.0;
            if occupied + previous > available {
                break;
            }
            first -= 1;
            occupied += previous;
        }

        let mut slots = Vec::new();
        let mut x = content_left;
        for i in first..self.work.docs.len() {
            let width = tab_width(i);
            let tab = Rect::from_min_size(pos2(x, strip.top() + if p.xcode { 1.0 } else { 4.0 }), vec2(width, strip.height() - if p.xcode { 2.0 } else { 4.0 }));
            if tab.right() > content_right + 0.01 {
                break;
            }
            slots.push((i, tab));
            x += width + 2.0;
        }
        // one container follows the open tab: it slides and stretches with a spring
        if let Some((_, open)) = slots.iter().find(|(i, _)| *i == active) {
            let ctx = ui.ctx();
            let id = ui.id().with("tab-indicator");
            let left = motion::animate(ctx, id.with("x"), open.left(), Spring::SNAPPY);
            let right = motion::animate(ctx, id.with("r"), open.right(), Spring::SNAPPY);
            let body = Rect::from_min_max(pos2(left, open.top()), pos2(right.max(left + 24.0), open.bottom()));
            let fill = if p.xcode { widgets::mix(p.window, p.text, if p.dark { 0.14 } else { 0.08 }) } else { p.primary_container };
            painter.rect_filled(body, top_corners, fill);
            if p.xcode {
                painter.rect_filled(Rect::from_min_max(body.left_bottom() + vec2(4.0, -2.0), body.right_bottom() - vec2(4.0, 0.0)), 1, p.accent);
            }
        }
        for (i, tab) in slots {
            let doc = &self.work.docs[i];
            let active = i == active;
            let ink = if active && !p.xcode { p.on_primary_container } else if active { p.text } else { p.dim };
            let id = ui.id().with(("tab", doc.id));
            let resp = ui.interact(tab, id, Sense::click()).on_hover_text(doc.title());
            resp.widget_info(|| egui::WidgetInfo::selected(egui::Role::Button, true, active, doc.title()));
            resp.context_menu(|ui| {
                if ui.button(tr("Show in File Manager")).clicked() {
                    reveal = Some(doc.path.clone());
                    ui.close();
                }
            });
            if !active && resp.hovered() {
                painter.rect_filled(tab, top_corners, p.hover);
            }
            let mut text_x = tab.left() + 14.0;
            if let Some((texture, tint)) = self.langs.of(&doc.path, &p) {
                let at = Rect::from_center_size(pos2(text_x + 9.0, tab.center().y), vec2(17.0, 17.0));
                painter.image(texture, at, Rect::from_min_max(pos2(0.0, 0.0), pos2(1.0, 1.0)), if active { tint } else { tint.gamma_multiply(0.7) });
                text_x += 25.0;
            } else {
                icons::paint(&painter, crate::preview::icon_of(&doc.path).unwrap_or(Icon::Doc), Rect::from_center_size(pos2(text_x + 9.0, tab.center().y), vec2(18.0, 18.0)), if active { ink } else { p.faint });
                text_x += 25.0;
            }
            let g = painter.layout_job(widgets::single_line(doc.title(), FontId::proportional(12.5), ink, tab.right() - text_x - 29.0));
            painter.galley(pos2(text_x, tab.center().y - g.size().y / 2.0), g, ink);
            let close = Rect::from_center_size(pos2(tab.right() - 16.0, tab.center().y), vec2(20.0, 20.0));
            let close_resp = ui.interact(close, id.with("close"), Sense::click()).on_hover_text(tr("Close tab"));
            close_resp.widget_info(|| egui::WidgetInfo::labeled(egui::Role::Button, true, tr("Close tab")));
            if doc.dirty && !resp.hovered() && !close_resp.hovered() && !close_resp.has_focus() {
                icons::paint(&painter, Icon::Dot, close.shrink(2.0), p.accent);
            } else if resp.hovered() || close_resp.hovered() || close_resp.has_focus() || active {
                if close_resp.hovered() {
                    painter.rect_filled(close, CornerRadius::same(10), p.hover);
                }
                icons::paint(&painter, Icon::Close, close.shrink(3.0), ink);
            }
            if close_resp.clicked() || resp.middle_clicked() {
                act = Some(TabAct::Close(i));
            } else if resp.clicked() {
                act = Some(TabAct::Select(i));
            }
        }
        if let Some(path) = reveal {
            if let Err(error) = crate::file_dialog::reveal(&path) {
                self.say(error, true);
            }
        }
        act
    }

    fn placeholder(&self, ui: &mut egui::Ui, area: Rect) {
        let p = Palette::of(ui);
        ui.allocate_rect(area, Sense::hover());
        let painter = ui.painter_at(area);
        let c = area.center();
        painter.text(pos2(c.x, c.y - 70.0), Align2::CENTER_CENTER, tr("No Editor"), FontId::proportional(24.0), p.faint);
        let rows = [
            (tr("Build"), self.keymap.label(Action::Build)),
            (tr("Stop"), self.keymap.label(Action::Stop)),
            (tr("Save"), self.keymap.label(Action::Save)),
            (tr("Clean build folder"), self.keymap.label(Action::Clean)),
            (tr("Show or hide the terminal"), self.keymap.label(Action::ToggleTerminal)),
        ];
        for (i, (what, keys)) in rows.into_iter().enumerate() {
            let y = c.y - 20.0 + i as f32 * 22.0;
            painter.text(pos2(c.x - 14.0, y), Align2::RIGHT_CENTER, what, FontId::proportional(13.0), p.dim);
            painter.text(pos2(c.x + 14.0, y), Align2::LEFT_CENTER, keys, FontId::proportional(13.0), p.faint);
        }
    }

    pub fn confirm_dialog(&mut self, ctx: &egui::Context) {
        enum Answer {
            Save,
            Discard,
            Cancel,
        }
        let Some(confirm) = &self.confirm else { return };
        let (title, detail) = match confirm {
            Confirm::CloseDoc(i) => {
                let name = self.work.docs.get(*i).map_or_else(String::new, |d| d.title());
                (tr("Do you want to save the changes made to {0}?").replace("{0}", &format!("“{name}”")), tr("Your changes will be lost if you do not save them.").to_string())
            }
            Confirm::CloseProject => (
                tr("Save changes before closing the project?").to_string(),
                tr("Your changes will be lost if you close without saving.").to_string(),
            ),
            Confirm::Quit => {
                let n = self.total_dirty();
                (format!("{}: {n}", tr("Documents with unsaved changes")), tr("Your changes will be lost if you quit without saving.").to_string())
            }
        };
        let mut answer = None;
        crate::overlay::show(ctx, egui::Id::unique("confirm"), 24, |ui| {
            ui.set_width(360.0);
            ui.add_space(4.0);
            ui.label(RichText::new(title).strong().size(14.0));
            ui.add_space(4.0);
            ui.label(RichText::new(detail).size(12.5));
            ui.add_space(12.0);
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                if ui.add(egui::Button::new(RichText::new(tr("Save")).strong().color(Palette::of(ui).on_accent)).fill(Palette::of(ui).accent).corner_radius(CornerRadius::same(10))).clicked() {
                    answer = Some(Answer::Save);
                }
                if ui.button(tr("Cancel")).clicked() {
                    answer = Some(Answer::Cancel);
                }
                if ui.button(tr("Don’t Save")).clicked() {
                    answer = Some(Answer::Discard);
                }
            });
        });
        let Some(answer) = answer else { return };
        let confirm = self.confirm.take().expect("a dialog was showing");
        match (confirm, answer) {
            (_, Answer::Cancel) => {}
            (Confirm::CloseDoc(i), Answer::Save) => {
                self.save_doc(ctx, i);
                if self.work.docs.get(i).is_some_and(|d| !d.dirty) {
                    self.drop_doc(i);
                }
            }
            (Confirm::CloseDoc(i), Answer::Discard) => self.drop_doc(i),
            (Confirm::CloseProject, Answer::Save) => {
                self.save_all(ctx);
                if self.dirty_count() == 0 {
                    self.drop_project();
                }
            }
            (Confirm::CloseProject, Answer::Discard) => self.drop_project(),
            (Confirm::Quit, Answer::Save) => {
                self.save_all_projects(ctx);
                if self.total_dirty() == 0 {
                    ctx.send_viewport_cmd(egui::ViewportCommand::Close);
                }
            }
            (Confirm::Quit, Answer::Discard) => {
                self.discard_all_changes();
                ctx.send_viewport_cmd(egui::ViewportCommand::Close);
            }
        }
    }
}
