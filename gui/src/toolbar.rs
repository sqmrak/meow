use crate::locale::tr;
use crate::app::{App, BottomTab};
use crate::icons::{self, Icon};
use crate::keymap::Action;
use crate::motion::{self, Spring};
use crate::project::KINDS;
use crate::theme::Palette;
use crate::widgets::{self, icon_button, run_button};
use eframe::egui::{self, pos2, vec2, Align, Color32, CornerRadius, FontId, Layout, Rect, RichText, Stroke, Ui, UiBuilder};

enum Act {
    Run,
    Stop,
    Clean,
    Scheme(String, Option<String>),
}

impl App {
    pub fn toolbar(&mut self, ui: &mut Ui) {
        let bar = ui.max_rect();
        let p = Palette::of(ui);
        let brighton = crate::brighton::Brighton::available();
        let button_count = 3 + if p.xcode { 2 } else { 0 } + usize::from(brighton);
        let right_width = button_count as f32 * 36.0 + 6.0;
        let left_width = (bar.width() - right_width - 8.0).clamp(124.0, 306.0);
        let left = Rect::from_min_max(bar.min, pos2(bar.left() + left_width, bar.max.y));
        let right = Rect::from_min_max(pos2(bar.right() - right_width, bar.min.y), bar.max);
        let gap = Rect::from_min_max(pos2(left.right() + 10.0, bar.top()), pos2(right.left() - 10.0, bar.bottom()));
        let center_width = gap.width().clamp(0.0, 560.0);
        let slack = (gap.width() - center_width).max(0.0) / 2.0;
        let center_x = gap.center().x + (bar.center().x - gap.center().x).clamp(-slack, slack);
        let center = Rect::from_center_size(pos2(center_x, bar.center().y), vec2(center_width, 32.0));
        let mut act: Option<Act> = None;
        let has_manifest = self.has_manifest();

        ui.scope_builder(UiBuilder::new().max_rect(left).layout(Layout::left_to_right(Align::Center)), |ui| {
            ui.spacing_mut().item_spacing.x = 2.0;
            if icon_button(ui, Icon::SidebarLeft, &format!("{} ({})", tr("Show or hide the navigator"), self.keymap.label(Action::ToggleNavigator)), self.work.show_nav, true).clicked() {
                self.work.show_nav = !self.work.show_nav;
            }
            ui.add_space(6.0);
            let busy = self.work.build.running;
            if run_button(ui, &format!("{} ({})", tr("Build the scheme"), self.keymap.label(Action::Build)), has_manifest && !busy && self.work.plan.error.is_none()).clicked() {
                act = Some(Act::Run);
            }
            if icon_button(ui, Icon::Stop, &format!("{} ({})", tr("Stop the build"), self.keymap.label(Action::Stop)), busy, busy).clicked() {
                act = Some(Act::Stop);
            }
            ui.add_space(8.0);
            if has_manifest {
                if let Some(a) = self.scheme_menu(ui, left.right() - ui.next_widget_position().x) {
                    act = Some(a);
                }
            }
        });

        if has_manifest && center_width >= 160.0 {
            self.activity(ui, center, self.navigator_fits(bar.width() + 24.0));
        } else if self.work.build.running {
            let track = Rect::from_min_size(bar.left_bottom() - vec2(0.0, 2.0), vec2(bar.width(), 2.0));
            self.build_progress(ui, track, &p);
        }

        ui.scope_builder(UiBuilder::new().max_rect(right).layout(Layout::right_to_left(Align::Center)), |ui| {
            ui.spacing_mut().item_spacing.x = 2.0;
            if icon_button(ui, Icon::SidebarRight, &format!("{} ({})", tr("Show or hide the inspector"), self.keymap.label(Action::ToggleInspector)), self.work.show_inspector, true).clicked() {
                self.work.show_inspector = !self.work.show_inspector;
            }
            if icon_button(ui, Icon::PanelBottom, &format!("{} ({})", tr("Show or hide the bottom panel"), self.keymap.label(Action::ToggleLog)), self.work.show_console, true).clicked() {
                self.work.show_console = !self.work.show_console;
            }
            if crate::theme::xcode() {
                if icon_button(ui, Icon::Settings, &format!("{} ({})", tr("Settings"), self.keymap.label(Action::OpenSettings)), self.show_settings, true).clicked() {
                    self.show_settings = !self.show_settings;
                }
                if icon_button(ui, Icon::Info, tr("About meow"), self.show_about, true).clicked() {
                    self.show_about = !self.show_about;
                }
            }
            ui.add_space(6.0);
            if brighton && icon_button(ui, Icon::Computer, "Brighton", self.brighton.open, true).clicked() {
                if self.brighton.open {
                    self.brighton.hide();
                } else {
                    self.brighton.open = true;
                }
            }
            if icon_button(ui, Icon::Clean, &format!("{} ({})", tr("Clean the build folder"), self.keymap.label(Action::Clean)), false, has_manifest && !self.work.build.running).clicked() {
                act = Some(Act::Clean);
            }
        });

        let ctx = ui.ctx().clone();
        match act {
            Some(Act::Run) => self.start_build(&ctx),
            Some(Act::Stop) => self.stop_build(),
            Some(Act::Clean) => self.clean(&ctx),
            Some(Act::Scheme(name, slice)) => self.set_scheme(&ctx, name, slice),
            None => {}
        }
    }

    // the scheme picker: what to build and, for a target, which slice
    fn scheme_menu(&self, ui: &mut Ui, width: f32) -> Option<Act> {
        let p = Palette::of(ui);
        let mut act = None;
        if width < 24.0 {
            return None;
        }
        let project = self.work.project.as_ref()?;
        let label = match (&self.work.scheme.name, &self.work.scheme.slice) {
            (Some(n), Some(s)) => format!("{}  \u{203a}  {}", n, s),
            (Some(n), None) => n.clone(),
            _ => tr("No Scheme").to_string(),
        };
        ui.scope(|ui| {
            let v = ui.visuals_mut();
            v.widgets.inactive.weak_bg_fill = p.field;
            v.widgets.inactive.bg_fill = p.field;
            let radius = CornerRadius::same(if p.xcode { 8 } else { 14 });
            v.widgets.inactive.corner_radius = radius;
            v.widgets.hovered.corner_radius = radius;
            v.widgets.open.corner_radius = radius;
            ui.spacing_mut().button_padding = vec2(if width < 80.0 { 4.0 } else { 10.0 }, 4.0);
            let button = if width < 72.0 {
                egui::Button::new(icons::text(Icon::Target, 18.0))
            } else {
                egui::Button::new(RichText::new(&label).size(13.0)).truncate()
            };
            let trigger = ui.add_sized([width.min(180.0), 28.0], button).on_hover_text(format!("{} · {label}", tr("Build scheme")));
            egui::Popup::menu(&trigger).show(|ui| {
                ui.set_min_width(220.0);
                for kind in KINDS {
                    let names = project.names(kind);
                    if names.is_empty() {
                        continue;
                    }
                    widgets::caption(ui, kind.title());
                    for name in names {
                        let on = self.work.scheme.name.as_deref() == Some(name) && self.work.scheme.slice.is_none();
                        if ui.selectable_label(on, name).clicked() {
                            act = Some(Act::Scheme(name.to_string(), None));
                            ui.close();
                        }
                    }
                    ui.add_space(4.0);
                }
                if let Some(name) = &self.work.scheme.name {
                    let slices = project.slices_of(name);
                    if slices.len() > 1 {
                        ui.separator();
                        widgets::caption(ui, &format!("Only one slice of {}", name));
                        for s in slices {
                            let on = self.work.scheme.slice.as_deref() == Some(s.as_str());
                            if ui.selectable_label(on, &s).clicked() {
                                act = Some(Act::Scheme(name.clone(), Some(s)));
                                ui.close();
                            }
                        }
                    }
                }
            });
        });
        act
    }

    // the status pill in the middle: scheme, what the build does now or did last
    fn activity(&mut self, ui: &mut Ui, rect: Rect, navigator_fits: bool) {
        let p = Palette::of(ui);
        let response = ui.interact(rect, ui.id().with("build-activity"), egui::Sense::click());
        let show_issues = navigator_fits && self.work.plan.error.is_some();
        if response.clicked() {
            if show_issues {
                self.work.show_nav = true;
                self.work.nav_tab = crate::app::NavTab::Issues;
            } else {
                self.work.show_console = true;
                self.work.bottom_tab = BottomTab::Log;
            }
        }
        let painter = ui.painter_at(rect);
        let hover = motion::animate_bool(ui.ctx(), response.id, response.hovered(), Spring::SMOOTH);
        let radius = CornerRadius::same(if p.xcode { 9 } else { 16 });
        painter.rect_filled(rect, radius, widgets::mix(p.field, p.raised_high, hover * 0.65));
        painter.rect_stroke(rect, radius, Stroke::new(1.0, p.border), egui::StrokeKind::Inside);

        let scheme = self.work.scheme.name.clone().unwrap_or_else(|| tr("No Scheme").to_string());
        let (text, color, detail) = self.status_line(&p);
        let mut x = rect.left() + 12.0;
        icons::paint(&painter, Icon::Target, Rect::from_center_size(pos2(x + 8.0, rect.center().y), vec2(17.0, 17.0)), p.accent);
        x += 24.0;
        let font = FontId::proportional(13.0);
        let detail = detail.map(|text| painter.layout_no_wrap(text, FontId::proportional(12.0), p.dim));
        let detail = detail.filter(|galley| galley.size().x <= rect.width() * 0.3);
        let right = rect.right() - 12.0;
        let status_end = detail.as_ref().map_or(right, |galley| right - galley.size().x - 10.0);
        let name = painter.layout_job(widgets::single_line(scheme, font.clone(), p.text, (status_end - x) * 0.42));
        let name_width = name.size().x;
        painter.galley(pos2(x, rect.center().y - name.size().y / 2.0), name, p.text);
        x += name_width + 10.0;
        painter.line_segment([pos2(x, rect.top() + 8.0), pos2(x, rect.bottom() - 8.0)], egui::Stroke::new(1.0, p.faint));
        x += 10.0;
        let status = painter.layout_job(widgets::single_line(text.clone(), font, color, status_end - x));
        painter.galley(pos2(x, rect.center().y - status.size().y / 2.0), status, color);
        let action = if show_issues { tr("Open Issues") } else { tr("Open Build Log") };
        response.widget_info(|| egui::WidgetInfo::labeled(egui::Role::Button, true, action));
        response.on_hover_cursor(egui::CursorIcon::PointingHand).on_hover_text(format!("{text}\n{action}"));
        if let Some(galley) = detail {
            painter.galley(pos2(right - galley.size().x, rect.center().y - galley.size().y / 2.0), galley, p.dim);
        }
        let track = Rect::from_min_size(pos2(rect.left() + 12.0, rect.bottom() - 4.0), vec2(rect.width() - 24.0, 2.0));
        self.build_progress(ui, track, &p);
    }

    fn build_progress(&self, ui: &Ui, track: Rect, p: &Palette) {
        let id = ui.id().with("build-progress");
        if !self.work.build.running || self.work.build.total == 0 {
            motion::forget(ui.ctx(), id);
            return;
        }
        let target = self.work.build.done as f32 / self.work.build.total as f32;
        let fraction = motion::animate_from(ui.ctx(), id, 0.0, target, Spring::SMOOTH).clamp(0.0, 1.0);
        ui.painter().rect_filled(track, 1, widgets::fade(p.faint, 0.4));
        ui.painter().rect_filled(Rect::from_min_size(track.min, vec2(track.width() * fraction, 2.0)), 1, p.accent);
    }

    // text, color and a right-aligned detail for what the pill says now
    fn status_line(&self, p: &Palette) -> (String, Color32, Option<String>) {
        if let Some(f) = self.flash_text() {
            return (f.text.clone(), if f.error { p.error } else { p.success }, None);
        }
        if self.work.build.running {
            let label = self.work.build.active.first().map_or(tr("Preparing").to_string(), |(_, l)| l.clone());
            let secs = self.work.build.began.map_or(0.0, |t| t.elapsed().as_secs_f64());
            return (format!("{} — {label}", tr("Building")), p.text, Some(format!("{}/{}  {:.0}s", self.work.build.done, self.work.build.total, secs)));
        }
        if let Some(o) = &self.work.build.result {
            let (errors, warnings) = self.issue_counts();
            let color = if o.ok { p.success } else if o.stopped { p.warning } else { p.error };
            let mut counts = Vec::new();
            if errors > 0 {
                counts.push(format!("{} {}", errors, if errors == 1 { "error" } else { "errors" }));
            }
            if warnings > 0 {
                counts.push(format!("{} {}", warnings, if warnings == 1 { "warning" } else { "warnings" }));
            }
            let text = if counts.is_empty() { o.text.clone() } else { format!("{} \u{2014} {}", o.text, counts.join(", ")) };
            return (text, color, Some(format!("{:.1}s", o.secs)));
        }
        // the message itself lives in the issue list, the pill only points there
        if self.work.plan.error.is_some() {
            return (tr("The plan did not load, see Issues").to_string(), p.error, None);
        }
        if self.work.plan.loading && self.work.plan.view.is_none() {
            return (tr("Reading the plan").to_string(), p.dim, None);
        }
        match &self.work.plan.view {
            Some(v) => {
                let stale = v.steps.iter().filter(|s| !s.fresh).count();
                if stale == 0 {
                    (tr("Ready — everything is up to date").to_string(), p.dim, None)
                } else {
                    (format!("{}: {}/{}", tr("Ready — steps to rebuild"), stale, v.steps.len()), p.dim, None)
                }
            }
            None => (tr("Ready").to_string(), p.dim, None),
        }
    }
}
