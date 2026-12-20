use crate::locale::tr;
use crate::app::{App, NavTab, Selection, StepState};
use crate::diag::{self, Severity};
use crate::icons::Icon;
use crate::project::{Dir, Kind, KINDS};
use crate::theme::Palette;
use crate::gitstatus::{Mark, Status};
use crate::widgets::{tree_row, Row};
use eframe::egui::{self, vec2, FontId, Panel, RichText, ScrollArea, Sense, Ui};
use std::collections::HashSet;
use std::path::PathBuf;

enum Act {
    Select(Selection),
    Scheme(String),
    Build(String),
    Open(PathBuf, Option<u32>),
    Reveal(PathBuf),
}

fn kind_icon(kind: Kind) -> Icon {
    match kind {
        Kind::Target => Icon::Target,
        Kind::Fat => Icon::Layers,
        Kind::Step => Icon::Terminal,
        Kind::Deb | Kind::Ipa => Icon::Package,
        Kind::Verify => Icon::Check,
    }
}

struct Tree<'a> {
    p: Palette,
    open: &'a mut HashSet<String>,
    selection: &'a Selection,
    root: &'a std::path::Path,
    langs: &'a crate::langicons::LangIcons,
    git: Option<&'a Status>,
    fs: &'a mut std::collections::HashMap<PathBuf, (std::time::Instant, Result<Vec<crate::project::Entry>, String>)>,
    filter: String,
    act: &'a mut Option<Act>,
}

impl Tree<'_> {
    fn filtering(&self) -> bool {
        !self.filter.is_empty()
    }

    fn keep(&self, text: &str) -> bool {
        !self.filtering() || text.to_lowercase().contains(&self.filter)
    }

    fn folder(&mut self, ui: &mut Ui, key: &str, depth: usize, title: &str, detail: Option<&str>) -> bool {
        let open = self.filtering() || self.open.contains(key);
        let r = tree_row(ui, Row { depth, icon: Some((if open { Icon::FolderOpen } else { Icon::Folder }, self.p.folder)), detail, open: Some(open), ..Row::new(title) });
        if r.clicked() && !self.filtering() && !self.open.remove(key) {
            self.open.insert(key.to_string());
        }
        open
    }

    // the letter git shows for a file, in the color of what it means
    fn badge(&self, path: &std::path::Path) -> Option<(&'static str, egui::Color32)> {
        let mark = self.git?.file(path)?;
        let color = match mark {
            Mark::Modified => self.p.warning,
            Mark::Added | Mark::Untracked => self.p.success,
            Mark::Deleted | Mark::Conflict => self.p.error,
        };
        Some((mark.letter(), color))
    }

    fn file_menu(&mut self, response: &egui::Response, path: &std::path::Path) {
        response.context_menu(|ui| {
            if ui.button(tr("Show in File Manager")).clicked() {
                *self.act = Some(Act::Reveal(path.to_path_buf()));
                ui.close();
            }
        });
    }

    // the files of a folder on disk, read when the folder is open and again after a moment so new files appear.
    // a filter matches names in the folders that are open, it does not walk the whole disk
    fn disk(&mut self, ui: &mut Ui, dir: &std::path::Path, depth: usize) {
        let stale = self.fs.get(dir).map_or(true, |(read, _)| read.elapsed() > std::time::Duration::from_secs(2));
        if stale {
            self.fs.insert(dir.to_path_buf(), (std::time::Instant::now(), crate::project::list_dir(dir)));
        }
        let entries: Vec<(String, PathBuf, bool)> = match &self.fs[dir].1 {
            Ok(list) => list.iter().map(|e| (e.name.clone(), e.path.clone(), e.dir)).collect(),
            Err(e) => {
                tree_row(ui, Row { depth, icon: Some((Icon::Error, self.p.error)), ..Row::new(e) });
                return;
            }
        };
        for (name, path, is_dir) in entries {
            if is_dir {
                let key = format!("fs:{}", path.display());
                let open = self.open.contains(&key);
                if self.filtering() && !open && !self.keep(&name) {
                    continue;
                }
                let r = tree_row(ui, Row { depth, icon: Some((if open { Icon::FolderOpen } else { Icon::Folder }, self.p.folder)), open: Some(open), ..Row::new(&name) });
                self.file_menu(&r, &path);
                if r.clicked() && !self.open.remove(&key) {
                    self.open.insert(key);
                }
                if open {
                    self.disk(ui, &path, depth + 1);
                }
                continue;
            }
            if !self.keep(&name) {
                continue;
            }
            let shown = path.to_string_lossy().into_owned();
            let on = *self.selection == Selection::Source(shown.clone());
            let image = self.langs.of(&path, &self.p);
            let glyph = crate::preview::icon_of(&path).unwrap_or(Icon::Doc);
            let badge = self.badge(&path);
            let r = tree_row(ui, Row { depth, icon: Some((glyph, self.p.faint)), selected: on, image, badge, ..Row::new(&name) });
            if r.clicked() {
                *self.act = Some(Act::Select(Selection::Source(shown)));
            }
            self.file_menu(&r, &path);
            if r.double_clicked() {
                *self.act = Some(Act::Open(path, None));
            }
        }
    }

    fn files(&mut self, ui: &mut Ui, dir: &Dir, depth: usize, key: &str) {
        for (name, sub) in &dir.dirs {
            let k = format!("{}/{}", key, name);
            if self.folder(ui, &k, depth, name, None) {
                self.files(ui, sub, depth + 1, &k);
            }
        }
        for (name, path) in &dir.files {
            if !self.keep(name) {
                continue;
            }
            let on = *self.selection == Selection::Source(path.clone());
            let image = self.langs.of(std::path::Path::new(name), &self.p);
            let badge = self.badge(&diag::resolve(self.root, path));
            let r = tree_row(ui, Row { depth, icon: Some((Icon::Doc, self.p.faint)), selected: on, image, badge, ..Row::new(name) });
            if r.clicked() {
                *self.act = Some(Act::Select(Selection::Source(path.clone())));
            }
            let full_path = diag::resolve(self.root, path);
            self.file_menu(&r, &full_path);
            if r.double_clicked() {
                *self.act = Some(Act::Open(full_path, None));
            }
        }
    }
}

impl App {
    pub fn navigator(&mut self, ui: &mut Ui) {
        let p = Palette::of(ui);
        ui.spacing_mut().item_spacing.y = 0.0;
        if p.xcode {
            self.navigator_picker(ui, &p);
        } else {
            ui.add_space(12.0);
            let title = match self.work.nav_tab {
                NavTab::Project => tr("Project"),
                NavTab::Plan => tr("Plan"),
                NavTab::Issues => tr("Issues"),
            };
            ui.horizontal(|ui| {
                ui.add_space(16.0);
                ui.label(RichText::new(title.to_uppercase()).size(11.0).strong().color(p.faint));
            });
            ui.add_space(6.0);
        }

        Panel::bottom("navigator_filter").exact_size(34.0).frame(egui::Frame::new().fill(p.card).inner_margin(egui::Margin::symmetric(8, 5))).show(ui, |ui| {
            ui.horizontal_centered(|ui| {
                ui.label(crate::icons::text(Icon::Search, 15.0).color(p.dim));
                let width = ui.available_width() - 40.0;
                let filter = ui.add_sized([width.max(0.0), 24.0], egui::TextEdit::singleline(&mut self.work.nav_filter).hint_text(tr("Filter")).clip_text(true));
                if filter.has_focus() && ui.input_mut(|input| input.consume_key(egui::Modifiers::NONE, egui::Key::Escape)) {
                    self.work.nav_filter.clear();
                    filter.surrender_focus();
                }
                if !self.work.nav_filter.is_empty()
                    && ui.add(egui::Button::new(crate::icons::text(Icon::Close, 14.0)).frame(false)).on_hover_text(tr("Clear filter")).clicked()
                {
                    self.work.nav_filter.clear();
                    filter.request_focus();
                }
            });
        });

        let mut act: Option<Act> = None;
        ScrollArea::vertical().auto_shrink(false).show(ui, |ui| {
            ui.add_space(4.0);
            match self.work.nav_tab {
                NavTab::Project => self.project_tree(ui, &p, &mut act),
                NavTab::Plan => self.plan_list(ui, &p, &mut act),
                NavTab::Issues => self.issue_list(ui, &p, &mut act),
            }
        });

        let ctx = ui.ctx().clone();
        match act {
            Some(Act::Select(s)) => self.work.selection = s,
            Some(Act::Scheme(name)) => {
                self.work.selection = Selection::Item(self.work.project.as_ref().and_then(|pr| pr.kind_of(&name)).unwrap_or(Kind::Target), name.clone());
                self.set_scheme(&ctx, name, None);
            }
            Some(Act::Build(name)) => {
                self.set_scheme(&ctx, name, None);
                self.start_build(&ctx);
            }
            Some(Act::Open(path, line)) => self.open_file(&path, line),
            Some(Act::Reveal(path)) => {
                if let Err(error) = crate::file_dialog::reveal(&path) {
                    self.say(error, true);
                }
            }
            None => {}
        }
    }

    // xcode's row of navigator icons: the chosen one is filled and in the accent color, issues carry a count
    fn navigator_picker(&mut self, ui: &mut Ui, p: &Palette) {
        let (errors, warnings) = self.issue_counts();
        let (rect, _) = ui.allocate_exact_size(vec2(ui.available_width(), 34.0), Sense::hover());
        ui.painter().line_segment([rect.left_bottom(), rect.right_bottom()], egui::Stroke::new(1.0, p.border));
        let tabs = [(NavTab::Project, Icon::Folder, tr("Project")), (NavTab::Plan, Icon::List, tr("Plan")), (NavTab::Issues, Icon::Warning, tr("Issues"))];
        let slot = (rect.width() / tabs.len() as f32).min(56.0);
        let left = rect.center().x - slot * tabs.len() as f32 / 2.0;
        let selected = tabs.iter().position(|(tab, _, _)| *tab == self.work.nav_tab).unwrap_or_default();
        let center = rect.center();
        let target = left + slot * (selected as f32 + 0.5);
        let x = crate::motion::animate(ui.ctx(), ui.id().with("nav-selection"), target, crate::motion::Spring::SNAPPY);
        let pill = egui::Rect::from_center_size(egui::pos2(x, center.y), vec2(slot - 8.0, 25.0));
        ui.painter_at(rect).rect_filled(pill, 7, p.accent_soft);
        for (i, (tab, icon, tip)) in tabs.into_iter().enumerate() {
            let cell = egui::Rect::from_min_size(egui::pos2(left + slot * i as f32, rect.top()), vec2(slot, rect.height() - 1.0));
            let resp = ui.interact(cell, ui.id().with(("navigator-tab", i)), Sense::click());
            let on = self.work.nav_tab == tab;
            resp.widget_info(|| egui::WidgetInfo::selected(egui::Role::Button, true, on, tip));
            if resp.hovered() && !on {
                ui.painter().rect_filled(cell.shrink2(vec2(4.0, 4.0)), egui::CornerRadius::same(5), p.hover);
            }
            if resp.has_focus() {
                ui.painter().rect_stroke(cell.shrink2(vec2(4.0, 4.0)), 6, egui::Stroke::new(1.0, p.accent), egui::StrokeKind::Inside);
            }
            crate::icons::paint_with(ui.painter(), icon, egui::Rect::from_center_size(cell.center(), vec2(18.0, 18.0)), if on { p.on_accent_soft } else { p.dim }, on);
            let count = if tab == NavTab::Issues { errors + warnings } else { 0 };
            if count > 0 {
                let text = if count > 99 { "99+".to_string() } else { count.to_string() };
                ui.painter().text(cell.center() + vec2(9.0, 7.0), egui::Align2::LEFT_CENTER, text, FontId::proportional(9.5), if errors > 0 { p.error } else { p.warning });
            }
            if resp.on_hover_text(tip).clicked() {
                self.work.nav_tab = tab;
            }
        }
    }

    fn project_tree(&mut self, ui: &mut Ui, p: &Palette, act: &mut Option<Act>) {
        let Some(project) = &self.work.project else { return };
        let filter = self.work.nav_filter.trim().to_lowercase();
        let mut tree = Tree { p: *p, open: &mut self.work.open_nodes, selection: &self.work.selection, root: &project.root, langs: &self.langs, git: self.work.git.as_ref(), fs: &mut self.work.fs_cache, filter, act };
        let name = project.name();
        let root_open = {
            let open = tree.filtering() || tree.open.contains("root");
            let r = tree_row(ui, Row { open: Some(open), bold: true, image: Some((self.langs.app_small(), egui::Color32::WHITE)), ..Row::new(&name) });
            if r.clicked() && !tree.filtering() && !tree.open.remove("root") {
                tree.open.insert("root".to_string());
            }
            open
        };
        if !root_open {
            return;
        }
        if let Some(manifest) = project.manifest().filter(|_| tree.keep("meow.toml")) {
            let on = *tree.selection == Selection::Source("meow.toml".to_string());
            let badge = tree.badge(manifest);
            let r = tree_row(ui, Row { depth: 1, icon: Some((Icon::Doc, p.faint)), selected: on, badge, ..Row::new("meow.toml") });
            if r.clicked() {
                *tree.act = Some(Act::Select(Selection::Source("meow.toml".to_string())));
            }
            if r.double_clicked() {
                *tree.act = Some(Act::Open(manifest.to_path_buf(), None));
            }
        }
        if tree.folder(ui, "group:Files", 1, tr("Files"), None) {
            tree.disk(ui, &project.root, 2);
        }
        for kind in KINDS {
            let names: Vec<&str> = project.names(kind).into_iter().filter(|n| tree.keep(n)).collect();
            if names.is_empty() {
                continue;
            }
            let count = names.len().to_string();
            if !tree.folder(ui, &format!("group:{}", kind.title()), 1, tr(kind.title()), Some(&count)) {
                continue;
            }
            for name in names {
                let on = *tree.selection == Selection::Item(kind, name.to_string());
                let active = self.work.scheme.name.as_deref() == Some(name);
                let detail = match kind {
                    Kind::Target => Some(project.slices_of(name).join(" ")),
                    _ if project.is_default(name) => Some("default".to_string()),
                    _ => None,
                };
                // deb and ipa products carry the cydia box, the other kinds a glyph
                let image = matches!(kind, Kind::Deb | Kind::Ipa).then(|| (self.langs.cydia(), egui::Color32::WHITE));
                let r = tree_row(ui, Row { depth: 2, icon: Some((kind_icon(kind), if active { p.accent } else { p.dim })), image, detail: detail.as_deref(), selected: on, bold: active, ..Row::new(name) });
                if r.clicked() {
                    *tree.act = Some(Act::Select(Selection::Item(kind, name.to_string())));
                }
                if r.double_clicked() {
                    *tree.act = Some(Act::Scheme(name.to_string()));
                }
                r.context_menu(|ui| {
                    if ui.button(tr("Build")).clicked() {
                        *tree.act = Some(Act::Build(name.to_string()));
                        ui.close();
                    }
                    if ui.button(tr("Make the Active Scheme")).clicked() {
                        *tree.act = Some(Act::Scheme(name.to_string()));
                        ui.close();
                    }
                });
            }
        }
        if !self.work.plan.tree.dirs.is_empty() || !self.work.plan.tree.files.is_empty() {
            if tree.folder(ui, "group:Sources", 1, tr("Sources"), None) {
                tree.files(ui, &self.work.plan.tree, 2, "src");
            }
        }
    }

    fn plan_list(&mut self, ui: &mut Ui, p: &Palette, act: &mut Option<Act>) {
        let Some(view) = &self.work.plan.view else {
            hint(ui, p, if self.work.plan.loading { tr("Reading the plan") } else { tr("No plan for this scheme") });
            return;
        };
        let filter = self.work.nav_filter.trim().to_lowercase();
        for (i, step) in view.steps.iter().enumerate() {
            if !filter.is_empty() && !step.label.to_lowercase().contains(&filter) {
                continue;
            }
            let state = self.work.plan.states.get(i).copied().unwrap_or(StepState::Idle);
            let (icon, color) = match state {
                StepState::Running => (Icon::Dot, p.accent),
                StepState::Built | StepState::Fresh => (Icon::Check, p.success),
                StepState::Failed => (Icon::Error, p.error),
                StepState::Idle if step.fresh => (Icon::Check, p.success.gamma_multiply(0.7)),
                StepState::Idle => (Icon::Dot, p.warning),
            };
            let on = self.work.selection == Selection::Step(i);
            let r = tree_row(ui, Row { icon: Some((icon, color)), selected: on, ..Row::new(&step.label) });
            if r.clicked() {
                *act = Some(Act::Select(Selection::Step(i)));
            }
        }
    }

    fn issue_list(&mut self, ui: &mut Ui, p: &Palette, act: &mut Option<Act>) {
        if self.work.issues.is_empty() {
            hint(ui, p, tr("No Issues"));
            return;
        }
        let root = self.work.project.as_ref().map(|pr| pr.root.clone()).unwrap_or_default();
        let filter = self.work.nav_filter.trim().to_lowercase();
        let mut files: Vec<Option<PathBuf>> = Vec::new();
        for i in &self.work.issues {
            if !files.contains(&i.file) {
                files.push(i.file.clone());
            }
        }
        for file in files {
            let group: Vec<&diag::Issue> = self.work.issues.iter().filter(|i| i.file == file && (filter.is_empty() || i.message.to_lowercase().contains(&filter))).collect();
            if group.is_empty() {
                continue;
            }
            let title = match &file {
                Some(f) => f.strip_prefix(&root).unwrap_or(f).to_string_lossy().into_owned(),
                None => tr("Build").to_string(),
            };
            let count = group.len().to_string();
            tree_row(ui, Row { icon: Some((Icon::Doc, p.dim)), detail: Some(&count), open: Some(true), bold: true, ..Row::new(&title) });
            for issue in group {
                let (icon, color) = match issue.severity {
                    Severity::Error => (Icon::Error, p.error),
                    Severity::Warning => (Icon::Warning, p.warning),
                    Severity::Note => (Icon::Dot, p.accent),
                };
                let line = if issue.line > 0 { format!("{}: ", issue.line) } else { String::new() };
                let text = format!("{}{}", line, issue.message);
                let r = tree_row(ui, Row { depth: 1, icon: Some((icon, color)), ..Row::new(&text) });
                if r.clicked() {
                    if let Some(f) = &issue.file {
                        *act = Some(Act::Open(f.clone(), (issue.line > 0).then_some(issue.line)));
                    }
                }
                r.on_hover_ui(|ui| {
                    ui.label(&issue.message);
                    if let Some(hint) = issue.hint() {
                        ui.label(hint);
                    }
                });
            }
        }
    }
}

fn hint(ui: &mut Ui, p: &Palette, text: &str) {
    let (rect, _) = ui.allocate_exact_size(vec2(ui.available_width(), 60.0), Sense::hover());
    ui.painter_at(rect).text(rect.center(), egui::Align2::CENTER_CENTER, text, FontId::proportional(12.5), p.faint);
}
