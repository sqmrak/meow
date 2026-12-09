use crate::locale::tr;
use crate::app::{App, BottomTab, LogKind, LogLine};
use crate::icons::{self, Icon};
use crate::keymap::Action;
use crate::terminal::Terminal;
use crate::theme::Palette;
use crate::widgets::{icon_button, segmented, tab_pill};
use eframe::egui::{self, FontId, Frame, Margin, RichText, ScrollArea, Sense, Ui};
use std::path::PathBuf;


fn shown(filter: usize, line: &LogLine) -> bool {
    match filter {
        1 => line.kind == LogKind::Error,
        2 => matches!(line.kind, LogKind::Warning | LogKind::Error),
        _ => true,
    }
}

enum Act {
    Tab(BottomTab),
    CloseTerminal(usize),
    NewTerminal,
}

impl App {
    // the bottom panel: the build log and the terminals as tabs
    pub fn console(&mut self, ui: &mut Ui) {
        let p = Palette::of(ui);
        let mut act: Option<Act> = None;
        // the top edge is the handle: drag it to make the panel taller or lower
        let top = ui.max_rect();
        let handle = egui::Rect::from_min_size(top.left_top() - egui::vec2(0.0, 4.0), egui::vec2(top.width(), 8.0));
        let grip = ui.interact(handle, egui::Id::unique("meow-console-grip"), Sense::drag());
        if grip.hovered() || grip.dragged() {
            ui.output_mut(|o| o.cursor_icon = egui::CursorIcon::ResizeVertical);
        }
        if grip.dragged() {
            self.work.console_height = (self.work.console_height - grip.drag_delta().y).clamp(100.0, 900.0);
        }
        let compact = ui.available_width() < 410.0;
        Frame::new().inner_margin(Margin::symmetric(8, 3)).show(ui, |ui| {
            ScrollArea::horizontal().id_salt("console-tabs").show(ui, |ui| {
                ui.horizontal(|ui| {
                    ui.spacing_mut().item_spacing.x = 4.0;
                    if tab_pill(ui, tr("Build Log"), self.work.bottom_tab == BottomTab::Log).clicked() {
                        act = Some(Act::Tab(BottomTab::Log));
                    }
                    for (i, t) in self.work.terminals.iter().enumerate() {
                        let on = self.work.bottom_tab == BottomTab::Terminal(i);
                        if tab_pill(ui, &format!("{} {}", tr("Terminal"), t.id), on).clicked() {
                            act = Some(Act::Tab(BottomTab::Terminal(i)));
                        }
                        if ui.add(egui::Button::new(icons::text(Icon::Close, 13.0).color(p.faint)).frame(false)).on_hover_text(tr("Close this terminal")).clicked() {
                            act = Some(Act::CloseTerminal(i));
                        }
                    }
                    if icon_button(ui, Icon::Add, &format!("{} ({})", tr("New terminal"), self.keymap.label(Action::ToggleTerminal)), false, true).clicked() {
                        act = Some(Act::NewTerminal);
                    }
                    if self.work.bottom_tab == BottomTab::Log {
                        let filters = [tr("All Output"), tr("Errors"), tr("Warnings")];
                        ui.add_space(if compact { 2.0 } else { 8.0 });
                        if compact {
                            egui::ComboBox::from_id_salt("log-filter")
                                .selected_text(filters[self.work.console_filter])
                                .width(72.0)
                                .show_ui(ui, |ui| {
                                    for (filter, label) in filters.iter().enumerate() {
                                        ui.selectable_value(&mut self.work.console_filter, filter, *label);
                                    }
                                });
                        } else {
                            segmented(ui, &mut self.work.console_filter, &filters);
                        }
                        if icon_button(ui, Icon::Clean, tr("Clear the log"), false, !self.work.log.is_empty()).clicked() {
                            self.work.log.clear();
                        }
                    }
                });
            });
        });
        ui.separator();
        match self.work.bottom_tab {
            BottomTab::Log => self.log_body(ui, &p),
            BottomTab::Terminal(i) => self.terminal_body(ui, &p, i),
        }
        let ctx = ui.ctx().clone();
        match act {
            Some(Act::Tab(t)) => {
                self.work.bottom_tab = t;
                if let BottomTab::Terminal(i) = t {
                    if let Some(term) = self.work.terminals.get_mut(i) {
                        term.focus();
                    }
                }
            }
            Some(Act::CloseTerminal(i)) => self.close_terminal(i),
            Some(Act::NewTerminal) => self.new_terminal(&ctx),
            None => {}
        }
    }

    fn terminal_body(&mut self, ui: &mut Ui, p: &Palette, index: usize) {
        let (size, cursor) = (self.settings.term_font_size, self.settings.term_cursor);
        let Some(term) = self.work.terminals.get_mut(index) else {
            self.work.bottom_tab = BottomTab::Log;
            return;
        };
        let out = term.show(ui, p, size, cursor);
        self.term_focused = out.focused;
        if out.restart {
            let id = term.id;
            let ctx = ui.ctx().clone();
            let cwd = self.work.project.as_ref().map(|pr| pr.root.clone()).unwrap_or_else(|| PathBuf::from("."));
            match Terminal::spawn(id, &cwd, &ctx, self.settings.term_scrollback as usize) {
                Ok(fresh) => self.work.terminals[index] = fresh,
                Err(e) => self.say(e, true),
            }
        }
    }

    fn log_body(&mut self, ui: &mut Ui, p: &Palette) {
        let p = *p;
        let rows: Vec<usize> = self.work.log.iter().enumerate().filter(|(_, l)| shown(self.work.console_filter, l)).map(|(i, _)| i).collect();
        if rows.is_empty() {
            let text = if self.work.log.is_empty() { tr("Nothing has been built yet") } else { tr("No lines match the filter") };
            let rect = ui.available_rect_before_wrap();
            ui.painter_at(rect).text(rect.center(), egui::Align2::CENTER_CENTER, text, FontId::proportional(12.5), p.faint);
            return;
        }
        let mut jump: Option<(PathBuf, u32)> = None;
        let height = 17.0;
        Frame::new().inner_margin(Margin { left: 12, right: 8, top: 2, bottom: 2 }).show(ui, |ui| {
        ScrollArea::both().auto_shrink(false).stick_to_bottom(true).show_rows(ui, height, rows.len(), |ui, range| {
            ui.spacing_mut().item_spacing.y = 0.0;
            for &i in &rows[range] {
                let line = &self.work.log[i];
                let (color, strong) = match line.kind {
                    LogKind::Info => (p.text, true),
                    LogKind::Command => (p.faint, false),
                    LogKind::Plain => (p.dim, false),
                    LogKind::Error => (p.error, false),
                    LogKind::Warning => (p.warning, false),
                    LogKind::Note => (p.accent, false),
                    LogKind::Success => (p.success, true),
                };
                let mut text = RichText::new(&line.text).monospace().size(11.5).color(color);
                if strong {
                    text = text.strong();
                }
                let clickable = line.location.is_some();
                let label = egui::Label::new(text).wrap_mode(egui::TextWrapMode::Extend).selectable(!clickable).sense(if clickable { Sense::click() } else { Sense::hover() });
                let resp = ui.add(label);
                if clickable {
                    let resp = resp.on_hover_cursor(egui::CursorIcon::PointingHand);
                    if resp.clicked() {
                        jump = line.location.clone();
                    }
                }
            }
        });
        });
        if let Some((path, line)) = jump {
            self.open_file(&path, Some(line));
        }
    }
}
