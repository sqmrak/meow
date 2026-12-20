use crate::locale::tr;
use crate::app::{App, Selection, StepState};
use crate::diag::Severity;
use crate::highlight;
use crate::project::{Kind, Project};
use crate::theme::Palette;
use crate::widgets::{badge, kv, mono_block, section};
use eframe::egui::{self, RichText, ScrollArea, Ui};
use meow::ios;

fn list(items: &[String]) -> String {
    if items.is_empty() {
        "none".to_string()
    } else {
        items.join(" ")
    }
}

fn slice_lines(project: &Project, ui: &mut Ui, slices: &[String]) {
    let p = Palette::of(ui);
    for s in slices {
        ui.horizontal_wrapped(|ui| {
            ui.label(RichText::new(s).strong().size(12.0));
            match ios::arch(s) {
                Some(a) => {
                    let last = a.last.map_or("current".to_string(), ios::text);
                    ui.label(RichText::new(format!("ios {} to {}", ios::text(a.first), last)).size(11.5).color(p.dim));
                }
                None => {
                    let cc = project.cfg.slice.get(s).map_or("", |sl| sl.cc.as_str());
                    ui.label(RichText::new(cc).size(11.5).color(p.dim));
                }
            }
        });
    }
}

impl App {
    pub fn inspector(&mut self, ui: &mut Ui) {
        let p = Palette::of(ui);
        egui::Frame::new().inner_margin(egui::Margin::symmetric(12, 8)).show(ui, |ui| {
            ui.label(RichText::new(tr("Inspector")).size(11.0).strong().color(p.faint));
        });
        ui.separator();
        ScrollArea::vertical().auto_shrink(false).show(ui, |ui| {
            ui.set_width(ui.available_width());
            egui::Frame::new().inner_margin(egui::Margin::symmetric(12, 4)).show(ui, |ui| {
                ui.set_width(ui.available_width());
                match self.work.selection.clone() {
                    Selection::None => self.scheme_info(ui),
                    Selection::Item(kind, name) => self.item_info(ui, kind, &name),
                    Selection::Source(path) => self.source_info(ui, &path),
                    Selection::Step(i) => self.step_info(ui, i),
                }
            });
        });
    }

    fn scheme_info(&self, ui: &mut Ui) {
        let p = Palette::of(ui);
        let Some(project) = &self.work.project else { return };
        let Some(manifest) = project.manifest() else {
            section(ui, tr("Project"), |ui| {
                kv(ui, tr("Name"), &project.name());
                kv(ui, tr("Path"), &project.root.display().to_string());
            });
            return;
        };
        section(ui, tr("Scheme"), |ui| {
            kv(ui, tr("Project"), &project.name());
            kv(ui, tr("Config"), &manifest.display().to_string());
            kv(ui, tr("Builds"), self.work.scheme.name.as_deref().unwrap_or(tr("nothing")));
            if let Some(s) = &self.work.scheme.slice {
                kv(ui, tr("Slice"), s);
            }
        });
        if self.work.scheme.name.is_none() {
            ui.label(RichText::new("meow.toml defines no target, step or package to build.").size(12.0).color(p.dim));
        }
        if let Some(v) = &self.work.plan.view {
            let stale = v.steps.iter().filter(|s| !s.fresh).count();
            section(ui, tr("Plan"), |ui| {
                kv(ui, tr("Steps"), &v.steps.len().to_string());
                kv(ui, tr("Stale"), &stale.to_string());
                kv(ui, tr("Sources"), &v.sources.len().to_string());
            });
        }
        ui.label(RichText::new(tr("Select a target, step or file in the navigator to see its details.")).size(12.0).color(p.faint));
    }

    fn package_output(&mut self, ui: &mut Ui, output: Result<std::path::PathBuf, String>) {
        let output = match output {
            Ok(output) => output,
            Err(error) => {
                ui.colored_label(Palette::of(ui).error, error);
                return;
            }
        };
        kv(ui, tr("Output"), &output.display().to_string());
        if ui.add_enabled(output.is_file(), egui::Button::new(tr("Show in File Manager"))).clicked() {
            if let Err(error) = crate::file_dialog::reveal(&output) {
                self.say(error, true);
            }
        }
        if crate::brighton::Brighton::available()
            && ui.add_enabled(!self.work.build.running && output.is_file(), egui::Button::new(tr("Install in Brighton")))
                .on_disabled_hover_text(tr("Build the package first.")).clicked()
        {
            self.brighton.queue_package(&output);
        }
    }

    fn item_info(&mut self, ui: &mut Ui, kind: Kind, name: &str) {
        let Some(project) = &self.work.project else { return };
        let cfg = &project.cfg;
        section(ui, tr("Identity"), |ui| {
            kv(ui, tr("Name"), name);
            kv(ui, tr("Type"), tr(kind.singular()));
            if project.is_default(name) {
                kv(ui, tr("Default"), tr("built when no name is given"));
            }
            if self.work.scheme.name.as_deref() == Some(name) {
                kv(ui, tr("Scheme"), tr("active"));
            }
        });
        match kind {
            Kind::Target => {
                let Some(t) = cfg.target.get(name) else { return };
                section(ui, tr("Slices"), |ui| slice_lines(project, ui, &t.slices));
                section(ui, tr("Build Settings"), |ui| {
                    kv(ui, tr("Link"), &format!("{:?}", t.link).to_lowercase());
                    if let Some(o) = &t.output {
                        kv(ui, tr("Output"), o);
                    }
                    kv(ui, tr("C flags"), &list(&t.cflags));
                    kv(ui, tr("Linker flags"), &list(&t.ldflags));
                    kv(ui, tr("Strip"), if t.strip { tr("yes") } else { tr("no") });
                    kv(ui, tr("Sign"), if t.sign || t.entitlements.is_some() { tr("yes") } else { tr("no") });
                });
                if !t.needs.is_empty() || !t.objects_from.is_empty() {
                    section(ui, tr("Dependencies"), |ui| {
                        if !t.needs.is_empty() {
                            kv(ui, tr("Needs"), &list(&t.needs));
                        }
                        if !t.objects_from.is_empty() {
                            kv(ui, tr("Objects"), &list(&t.objects_from));
                        }
                    });
                }
            }
            Kind::Fat => {
                let Some(f) = cfg.fat.get(name) else { return };
                section(ui, tr("Fat Output"), |ui| {
                    kv(ui, tr("From"), &f.from);
                    kv(ui, tr("Output"), &f.output);
                    kv(ui, tr("Strip"), if f.strip { tr("yes") } else { tr("no") });
                    kv(ui, tr("Sign"), if f.sign || f.entitlements.is_some() { tr("yes") } else { tr("no") });
                });
            }
            Kind::Step => {
                let Some(s) = cfg.step.get(name) else { return };
                section(ui, tr("Step"), |ui| {
                    kv(ui, tr("Outputs"), &list(&s.outputs));
                    kv(ui, tr("Needs"), &list(&s.needs));
                    if let Some(c) = &s.cwd {
                        kv(ui, tr("Directory"), c);
                    }
                });
                section(ui, tr("Commands"), |ui| {
                    for c in &s.run {
                        mono_block(ui, &meow::plan::render(c));
                    }
                });
            }
            Kind::Deb | Kind::Ipa => {
                let output = project.package_output(kind, name);
                let details = cfg.ipa.get(name).filter(|_| kind == Kind::Ipa)
                    .map(|ipa| (ipa.prefix.clone(), list(&ipa.needs)));
                section(ui, tr("Package"), |ui| {
                    if let Some((prefix, needs)) = details {
                        kv(ui, tr("Prefix"), &prefix);
                        kv(ui, tr("Needs"), &needs);
                    }
                    self.package_output(ui, output);
                });
            }
            Kind::Verify => {
                if let Some(v) = cfg.verify.get(name) {
                    section(ui, tr("Checks"), |ui| {
                        kv(ui, tr("File"), &v.file);
                        kv(ui, tr("Slices"), &list(&v.slices));
                        if let Some(m) = &v.min_ios {
                            kv(ui, "Min iOS", m);
                        }
                        kv(ui, tr("Signed"), if v.signed { tr("required") } else { tr("not checked") });
                    });
                }
            }
        }
    }

    fn source_info(&self, ui: &mut Ui, path: &str) {
        let p = Palette::of(ui);
        let Some(project) = &self.work.project else { return };
        let full = crate::diag::resolve(&project.root, path);
        let issues: Vec<_> = self.work.issues.iter().filter(|i| i.file.as_deref() == Some(full.as_path())).collect();
        section(ui, tr("Identity and Type"), |ui| {
            kv(ui, tr("Name"), &full.file_name().map_or(String::new(), |n| n.to_string_lossy().into_owned()));
            kv(ui, tr("Type"), highlight::name_of(&full));
            kv(ui, tr("Path"), path);
            match std::fs::metadata(&full) {
                Ok(m) => kv(ui, tr("Size"), &format!("{} bytes", m.len())),
                Err(e) => {
                    ui.label(RichText::new(e.to_string()).size(12.0).color(p.error));
                }
            }
        });
        if !issues.is_empty() {
            section(ui, tr("Issues"), |ui| {
                for i in issues {
                    ui.horizontal_wrapped(|ui| {
                        let (text, color) = match i.severity {
                            Severity::Error => ("error", p.error),
                            Severity::Warning => ("warning", p.warning),
                            Severity::Note => ("note", p.accent),
                        };
                        badge(ui, text, color);
                        ui.label(RichText::new(format!("line {}: {}", i.line, i.message)).size(12.0));
                        if let Some(hint) = i.hint() {
                            ui.label(RichText::new(hint).size(11.0).color(p.dim));
                        }
                    });
                }
            });
        }
    }

    fn step_info(&self, ui: &mut Ui, index: usize) {
        let p = Palette::of(ui);
        let Some(step) = self.work.plan.view.as_ref().and_then(|v| v.steps.get(index)) else { return };
        let state = self.work.plan.states.get(index).copied().unwrap_or(StepState::Idle);
        section(ui, tr("Step"), |ui| {
            kv(ui, tr("Label"), &step.label);
            let (text, color) = match state {
                StepState::Running => ("running", p.accent),
                StepState::Built => ("built just now", p.success),
                StepState::Fresh => ("up to date", p.success),
                StepState::Failed => ("failed", p.error),
                StepState::Idle if step.fresh => ("up to date", p.success),
                StepState::Idle => ("stale", p.warning),
            };
            ui.horizontal(|ui| {
                ui.add_space(2.0);
                badge(ui, text, color);
            });
            if !step.why.is_empty() && state == StepState::Idle {
                ui.add_space(4.0);
                ui.label(RichText::new(&step.why).size(12.0).color(p.dim));
            }
        });
        if !step.deps.is_empty() {
            let labels: Vec<String> = step.deps.iter().filter_map(|&d| self.work.plan.view.as_ref().and_then(|v| v.steps.get(d)).map(|s| s.label.clone())).collect();
            section(ui, tr("Waits For"), |ui| {
                for l in labels {
                    ui.label(RichText::new(l).size(12.0));
                }
            });
        }
        section(ui, tr("Outputs"), |ui| {
            for o in &step.outputs {
                ui.label(RichText::new(o).monospace().size(11.5));
            }
        });
        section(ui, tr("Commands"), |ui| {
            for c in &step.commands {
                mono_block(ui, c);
                ui.add_space(4.0);
            }
        });
    }
}
