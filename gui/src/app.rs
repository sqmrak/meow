use crate::diag::{self, Issue, Severity};
use crate::editor::Doc;
use crate::envvars::{self, Applied, EnvVar};
use crate::gitstatus;
use crate::keymap::{self, Action, Keymap};
use crate::langicons::LangIcons;
use crate::project::{self, Kind, Project};
use crate::runner::{self, BuildOptions, Event, Msg, PlanView, Request};
use crate::terminal::Terminal;
use crate::settings::{self, Settings};
use crate::theme;
use eframe::egui;
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::Arc;
use std::time::{Duration, Instant};

// the log keeps the newest lines, a long build must not grow it without bound
const LOG_MAX: usize = 20_000;
const FLASH_FOR: Duration = Duration::from_secs(8);

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum NavTab {
    Project,
    Plan,
    Issues,
}

#[derive(Clone, PartialEq, Eq)]
pub enum Selection {
    None,
    Item(Kind, String),
    Source(String),
    Step(usize),
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum StepState {
    Idle,
    Running,
    Built,
    Fresh,
    Failed,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum LogKind {
    Info,
    Command,
    Plain,
    Error,
    Warning,
    Note,
    Success,
}

// the step name of an issue that comes from reading the plan, not from a compiler
const PLAN_STEP: &str = "plan";

pub struct LogLine {
    pub kind: LogKind,
    pub text: String,
    pub location: Option<(PathBuf, u32)>,
}

pub struct Outcome {
    pub ok: bool,
    pub stopped: bool,
    pub text: String,
    pub secs: f64,
}

pub struct Flash {
    pub text: String,
    pub error: bool,
    pub at: Instant,
}

#[derive(Default)]
pub struct Welcome {
    pub error: Option<String>,
    pub recent: Vec<String>,
}

pub struct Scheme {
    pub name: Option<String>,
    pub slice: Option<String>,
}

#[derive(Default)]
pub struct PlanState {
    pub view: Option<PlanView>,
    pub tree: project::Dir,
    pub error: Option<String>,
    pub generation: u64,
    pub loading: bool,
    pub states: Vec<StepState>,
}

#[derive(Default)]
pub struct BuildState {
    pub running: bool,
    pub run: u64,
    pub total: usize,
    pub done: usize,
    pub active: Vec<(usize, String)>,
    pub began: Option<Instant>,
    pub result: Option<Outcome>,
    pub cancel: Arc<AtomicBool>,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum BottomTab {
    Log,
    Terminal(usize),
}

pub enum Confirm {
    CloseDoc(usize),
    CloseProject,
    Quit,
}

// the files the window keeps what the person chose in
pub struct StateFiles {
    pub settings: Option<PathBuf>,
    pub env: Option<PathBuf>,
    pub keys: Option<PathBuf>,
}

impl StateFiles {
    pub fn from_env() -> StateFiles {
        StateFiles { settings: settings::file(), env: envvars::file(), keys: keymap::file() }
    }
}

pub struct ProjectState {
    pub tx: Sender<Msg>,
    rx: Receiver<Msg>,
    pub project: Option<Project>,
    pub scheme: Scheme,
    pub plan: PlanState,
    pub build: BuildState,
    pub issues: Vec<Issue>,
    pub log: Vec<LogLine>,
    pub docs: Vec<Doc>,
    pub active: usize,
    pub nav_tab: NavTab,
    pub selection: Selection,
    pub open_nodes: HashSet<String>,
    // folder listings of the file tree with the time they were read, an open folder is read again after a moment
    pub fs_cache: std::collections::HashMap<std::path::PathBuf, (std::time::Instant, Result<Vec<project::Entry>, String>)>,
    pub nav_filter: String,
    pub show_nav: bool,
    pub show_inspector: bool,
    pub show_console: bool,
    pub console_filter: usize,
    pub flash: Option<Flash>,
    pub terminals: Vec<Terminal>,
    pub bottom_tab: BottomTab,
    // the height of the bottom panel, set by dragging its top edge
    pub console_height: f32,
    // what git says about the files of the project, read in a thread after a save, a build and a clean
    pub git: Option<gitstatus::Status>,
    git_busy: bool,
    git_again: bool,
    // the documents in the order they were looked at, with the place of the one on screen
    history: Vec<u64>,
    history_pos: usize,
    cleaning: bool,
}

impl Default for ProjectState {
    fn default() -> Self {
        let (tx, rx) = channel();
        Self {
            tx,
            rx,
            project: None,
            scheme: Scheme { name: None, slice: None },
            plan: PlanState::default(),
            build: BuildState::default(),
            issues: Vec::new(),
            log: Vec::new(),
            docs: Vec::new(),
            active: 0,
            nav_tab: NavTab::Project,
            selection: Selection::None,
            open_nodes: HashSet::new(),
            fs_cache: std::collections::HashMap::new(),
            nav_filter: String::new(),
            show_nav: true,
            show_inspector: true,
            show_console: true,
            console_filter: 0,
            flash: None,
            terminals: Vec::new(),
            bottom_tab: BottomTab::Log,
            console_height: 260.0,
            git: None,
            git_busy: false,
            git_again: false,
            history: Vec::new(),
            history_pos: 0,
            cleaning: false,
        }
    }
}

pub struct App {
    pub work: ProjectState,
    parked: Vec<ProjectState>,
    pub file_dialog: Option<crate::welcome::FileDialog>,
    pub pending_file_dialog: Option<(crate::welcome::PickFor, crate::file_dialog::Pending)>,
    pub welcome: Welcome,
    pub brighton: crate::brighton::Brighton,
    next_doc: u64,
    pub confirm: Option<Confirm>,
    pub settings: Settings,
    pub env_vars: Vec<EnvVar>,
    pub env_applied: Applied,
    env_file: Option<PathBuf>,
    // the list changed and the process environment has not caught up
    env_dirty: bool,
    plans_dirty: bool,
    next_terminal: u64,
    // the keyboard is in a terminal, so the shortcuts of the window stay out of its way
    pub term_focused: bool,
    pub keymap: Keymap,
    keymap_file: Option<PathBuf>,
    // the action whose new shortcut the settings are waiting for
    pub recording: Option<Action>,
    pub key_message: Option<String>,
    pub show_settings: bool,
    pub graph: crate::graph::Graph,
    pub show_about: bool,
    pub settings_tab: usize,
    pub settings_query: String,
    pub langs: LangIcons,
    pub shot: Option<crate::shot::Shot>,
    pub hex_input: String,
    settings_file: Option<PathBuf>,
    title: String,
}

impl App {
    pub fn new(cc: &eframe::CreationContext<'_>, start: Option<PathBuf>, file: Option<String>) -> App {
        App::build(&cc.egui_ctx, start, file, StateFiles::from_env())
    }

    // the window without its integration: the tests drive it with a context of their own
    pub fn build(ctx: &egui::Context, start: Option<PathBuf>, file: Option<String>, files: StateFiles) -> App {
        let settings_file = files.settings;
        let settings = settings_file.as_deref().map(settings::load).unwrap_or_default();
        theme::install(ctx, &settings);
        let keymap_file = files.keys;
        let keymap = keymap_file.as_deref().map(keymap::load).unwrap_or_default();
        ctx.set_zoom_factor(settings.ui_scale);
        // the variables go into the environment before any worker thread exists
        let env_file = files.env;
        let env_vars = env_file.as_deref().map(envvars::load).unwrap_or_default();
        let mut env_applied = Applied::default();
        env_applied.apply(&envvars::effective(&env_vars), &mut envvars::Process);
        let recent = project::recent_file().map(|f| project::load_recent(&f)).unwrap_or_default();
        // no project on the command line: the setting may ask for the last one
        let start = start.or_else(|| if settings.reopen_last { recent.first().map(PathBuf::from) } else { None });
        let mut app = App {
            work: ProjectState::default(),
            parked: Vec::new(),
            file_dialog: None,
            pending_file_dialog: None,
            welcome: Welcome { recent, ..Welcome::default() },
            brighton: crate::brighton::Brighton::default(),
            next_doc: 1,
            confirm: None,
            hex_input: settings::hex_of(settings.appearance.hue, settings.appearance.saturation, settings.appearance.brightness),
            settings,
            env_vars,
            env_applied,
            env_file,
            env_dirty: false,
            plans_dirty: false,
            next_terminal: 1,
            term_focused: false,
            keymap,
            keymap_file,
            recording: None,
            key_message: None,
            show_settings: false,
            graph: Default::default(),
            show_about: false,
            settings_tab: 0,
            settings_query: String::new(),
            langs: LangIcons::load(ctx),
            shot: crate::shot::Shot::from_env(),
            settings_file,
            title: String::new(),
        };
        if let Some(path) = start {
            app.open_project(ctx, &path);
            if let (Some(spec), Some(project)) = (file, &app.work.project) {
                let (name, line) = match spec.rsplit_once(':') {
                    Some((n, l)) if l.parse::<u32>().is_ok() => (n.to_string(), l.parse::<u32>().ok()),
                    _ => (spec.clone(), None),
                };
                let full = diag::resolve(&project.root, &name);
                app.open_file(&full, line);
            }
        }
        app
    }

    // a change in the settings dialog takes effect and is written down at once
    pub fn apply_settings(&mut self, ctx: &egui::Context, new: Settings) {
        let old = &self.settings;
        if new.appearance != old.appearance {
            theme::apply(ctx, &new.appearance);
        }
        if new.ui_font != old.ui_font || new.locale != old.locale {
            theme::set_ui_font(ctx, &new);
            ctx.request_repaint();
        }
        if new.density != old.density {
            theme::set_density(ctx, new.density);
        }
        if new.ui_scale != old.ui_scale {
            ctx.set_zoom_factor(new.ui_scale);
        }
        if new.brighton.device_scale != old.brighton.device_scale
            || new.brighton_terminal_font_size() != old.brighton_terminal_font_size()
        {
            ctx.request_repaint();
        }
        if let Some(file) = &self.settings_file {
            if let Err(e) = settings::save(file, &new) {
                self.say(format!("could not save the settings: {}", e), true);
            }
        }
        self.settings = new;
    }

    // true when the environment is what the list says. a change waits while a worker thread runs
    pub fn env_ready(&mut self) -> bool {
        if !self.env_dirty {
            return true;
        }
        if runner::workers_running() > 0 {
            return false;
        }
        self.env_applied.apply(&envvars::effective(&self.env_vars), &mut envvars::Process);
        self.env_dirty = false;
        self.plans_dirty = true;
        true
    }

    // an edit of the list is written down at once, the environment follows when nobody is typing
    pub fn set_env(&mut self, vars: Vec<EnvVar>) {
        self.env_vars = vars;
        // a row that sets nothing, such as one without a value, changes no environment
        self.env_dirty = !self.env_applied.is_current(&envvars::effective(&self.env_vars));
        if let Some(file) = &self.env_file {
            if let Err(e) = envvars::save(file, &self.env_vars) {
                self.say(format!("could not save the variables: {}", e), true);
            }
        }
    }

    // a shell in the project folder, with the environment of the settings
    pub fn new_terminal(&mut self, ctx: &egui::Context) {
        if !self.env_ready() {
            self.say("the new variables are being applied, open the terminal again in a moment", true);
            return;
        }
        let cwd = self.work.project.as_ref().map(|p| p.root.clone()).or_else(|| std::env::var_os("HOME").map(PathBuf::from)).unwrap_or_else(|| PathBuf::from("."));
        let id = self.next_terminal;
        self.next_terminal += 1;
        match Terminal::spawn(id, &cwd, ctx, self.settings.term_scrollback as usize) {
            Ok(t) => {
                self.work.terminals.push(t);
                self.work.bottom_tab = BottomTab::Terminal(self.work.terminals.len() - 1);
                self.work.show_console = true;
            }
            Err(e) => self.say(e, true),
        }
    }

    pub fn close_terminal(&mut self, index: usize) {
        if index >= self.work.terminals.len() {
            return;
        }
        self.work.terminals.remove(index);
        self.work.bottom_tab = match self.work.bottom_tab {
            BottomTab::Terminal(i) if i == index => if self.work.terminals.is_empty() { BottomTab::Log } else { BottomTab::Terminal(index.saturating_sub(1).min(self.work.terminals.len() - 1)) },
            BottomTab::Terminal(i) if i > index => BottomTab::Terminal(i - 1),
            other => other,
        };
    }

    // the terminal key: show the panel on a terminal, open one if there is none, or hide the panel again
    fn toggle_terminal(&mut self, ctx: &egui::Context) {
        let on_terminal = matches!(self.work.bottom_tab, BottomTab::Terminal(_));
        if self.work.show_console && on_terminal {
            self.work.show_console = false;
            return;
        }
        if self.work.terminals.is_empty() {
            self.new_terminal(ctx);
        } else {
            self.work.show_console = true;
            self.work.bottom_tab = match self.work.bottom_tab {
                BottomTab::Terminal(i) => BottomTab::Terminal(i),
                BottomTab::Log => BottomTab::Terminal(0),
            };
            if let BottomTab::Terminal(i) = self.work.bottom_tab {
                if let Some(t) = self.work.terminals.get_mut(i) {
                    t.focus();
                }
            }
        }
    }

    pub fn set_keymap(&mut self, map: Keymap) {
        self.keymap = map;
        if let Some(file) = &self.keymap_file {
            if let Err(e) = keymap::save(file, &self.keymap) {
                self.say(format!("could not save the shortcuts: {}", e), true);
            }
        }
    }

    pub fn say(&mut self, text: impl Into<String>, error: bool) {
        self.work.flash = Some(Flash { text: text.into(), error, at: Instant::now() });
    }

    pub fn flash_text(&self) -> Option<&Flash> {
        self.work.flash.as_ref().filter(|f| f.at.elapsed() < FLASH_FOR)
    }

    pub fn open_project(&mut self, ctx: &egui::Context, path: &Path) {
        match self.activate_project(ctx, path) {
            Ok(()) => {
                self.welcome.error = None;
                self.file_dialog = None;
            }
            Err(error) => {
                self.welcome.error = Some(error.clone());
                self.say(error, true);
            }
        }
    }

    fn activate_project(&mut self, ctx: &egui::Context, path: &Path) -> Result<(), String> {
        let path = Project::resolve(path)?;
        if self.work.project.as_ref().is_some_and(|p| p.path == path) {
            return Ok(());
        }
        if let Some(index) = self.parked.iter().position(|w| w.project.as_ref().is_some_and(|p| p.path == path)) {
            std::mem::swap(&mut self.work, &mut self.parked[index]);
        } else {
            let project = Project::open(path)?;
            let manifest = project.manifest().map(Path::to_path_buf);
            let previous = std::mem::take(&mut self.work);
            if previous.project.is_some() {
                self.parked.push(previous);
            }
            self.work.scheme.name = project.default_scheme();
            self.work.open_nodes = ["root", "group:Files", "group:Sources"].iter().map(|s| s.to_string()).chain(project::KINDS.iter().map(|k| format!("group:{}", k.title()))).collect();
            self.work.project = Some(project);
            if let Some(manifest) = manifest {
                self.open_file(&manifest, None);
            }
            self.refresh_plan(ctx);
            self.refresh_git(ctx);
        }
        if let Some(id) = ctx.memory(|m| m.focused()) {
            ctx.memory_mut(|m| m.surrender_focus(id));
        }
        self.term_focused = false;
        self.remember_project();
        Ok(())
    }

    fn remember_project(&mut self) {
        if let (Some(file), Some(project)) = (project::recent_file(), &self.work.project) {
            let path = if project.path.ends_with("meow.toml") { &project.root } else { &project.path };
            if let Err(e) = project::remember(&file, path) {
                self.say(format!("could not save the recent list: {}", e), true);
            }
            self.welcome.recent = project::load_recent(&file);
        }
    }

    pub fn projects(&self) -> impl Iterator<Item = &Project> {
        std::iter::once(&self.work).chain(&self.parked).filter_map(|w| w.project.as_ref())
    }

    fn next_project(&mut self, ctx: &egui::Context) {
        let Some(current) = &self.work.project else { return };
        let mut files: Vec<_> = self.projects().map(|p| &p.path).collect();
        files.sort_unstable();
        let Some(index) = files.iter().position(|f| **f == current.path) else { return };
        let next = files[(index + 1) % files.len()].clone();
        self.open_project(ctx, &next);
    }

    pub fn close_project(&mut self) {
        if self.work.build.running || self.work.cleaning {
            self.say("wait for the build or clean to finish before closing the project", true);
        } else if self.dirty_count() > 0 {
            self.confirm = Some(Confirm::CloseProject);
        } else {
            self.drop_project();
        }
    }

    pub fn drop_project(&mut self) {
        self.work = self.parked.pop().unwrap_or_default();
        if self.work.project.is_none() {
            self.brighton.hide();
        }
        self.term_focused = false;
        self.remember_project();
    }

    // keep the worker channel with its project, even when another project is on screen
    fn for_each_project(&mut self, mut visit: impl FnMut(&mut Self)) {
        visit(self);
        for i in 0..self.parked.len() {
            std::mem::swap(&mut self.work, &mut self.parked[i]);
            visit(self);
            std::mem::swap(&mut self.work, &mut self.parked[i]);
        }
    }

    pub fn total_dirty(&self) -> usize {
        self.dirty_count() + self.parked.iter().map(|w| w.docs.iter().filter(|d| d.dirty).count()).sum::<usize>()
    }

    pub fn save_all_projects(&mut self, ctx: &egui::Context) {
        self.for_each_project(|app| app.save_all(ctx));
        if let Some(path) = self.parked.iter()
            .find(|w| w.docs.iter().any(|d| d.dirty))
            .and_then(|w| w.project.as_ref().map(|p| p.path.clone()))
        {
            self.open_project(ctx, &path);
        }
    }

    pub fn advance_projects(&mut self, ctx: &egui::Context) {
        self.for_each_project(|app| {
            app.pump(ctx);
            app.autosave(ctx);
        });
    }

    pub fn discard_all_changes(&mut self) {
        self.for_each_project(|app| {
            for doc in &mut app.work.docs {
                doc.dirty = false;
            }
        });
    }

    // a changed meow.toml can add or drop targets, the open project is read again
    fn reload_config(&mut self, ctx: &egui::Context) {
        let Some(old) = &self.work.project else { return };
        match Project::open(old.path.clone()) {
            Ok(p) => {
                let keep = self.work.scheme.name.as_deref().is_some_and(|n| p.kind_of(n).is_some());
                if !keep {
                    self.work.scheme = Scheme { name: p.default_scheme(), slice: None };
                }
                self.work.project = Some(p);
            }
            Err(e) => self.say(format!("meow.toml: {}", e), true),
        }
        self.refresh_plan(ctx);
    }

    pub fn has_manifest(&self) -> bool {
        self.work.project.as_ref().and_then(Project::manifest).is_some()
    }

    fn request(&self) -> Option<Request> {
        let project = self.work.project.as_ref()?;
        Some(Request {
            file: project.manifest()?.to_path_buf(),
            names: self.work.scheme.name.iter().cloned().collect(),
            slices: self.work.scheme.slice.iter().cloned().collect(),
        })
    }

    pub fn refresh_plan(&mut self, ctx: &egui::Context) {
        // a plan read before the new variables are in would be wrong, the frame loop asks again
        if !self.env_ready() {
            return;
        }
        let Some(req) = self.request() else { return };
        self.work.plan.generation += 1;
        self.work.plan.loading = true;
        runner::spawn_plan(req, self.work.plan.generation, self.work.tx.clone(), ctx.clone());
    }

    pub fn set_scheme(&mut self, ctx: &egui::Context, name: String, slice: Option<String>) {
        if self.work.build.running {
            self.say("stop the build before changing the scheme", true);
            return;
        }
        self.work.scheme = Scheme { name: Some(name), slice };
        self.refresh_plan(ctx);
    }

    pub fn start_build(&mut self, ctx: &egui::Context) {
        if self.work.build.running || self.work.cleaning || !self.has_manifest() {
            return;
        }
        if self.build_folder_busy() {
            self.say("another project is using this build folder", true);
            return;
        }
        if !self.env_ready() {
            self.say("the new variables are being applied, build again in a moment", true);
            return;
        }
        // a compiler must read what the editor shows
        if self.settings.save_before_build {
            self.save_all(ctx);
        }
        let Some(req) = self.request() else { return };
        self.work.build.run += 1;
        self.work.build.running = true;
        self.work.build.total = 0;
        self.work.build.done = 0;
        self.work.build.active.clear();
        self.work.build.began = Some(Instant::now());
        self.work.build.result = None;
        self.work.build.cancel = Arc::new(AtomicBool::new(false));
        // compiler issues belong to the run that made them, the plan error stays until a plan reads
        self.work.issues.retain(|i| i.step == PLAN_STEP);
        if self.settings.clear_log_on_build {
            self.work.log.clear();
        }
        let name = self.work.scheme.name.clone().unwrap_or_default();
        self.log_line(LogKind::Info, format!("build {}", name));
        let n = self.work.plan.view.as_ref().map_or(0, |v| v.steps.len());
        self.work.plan.states = vec![StepState::Idle; n];
        if self.settings.open_log_on_build {
            self.work.show_console = true;
            self.work.bottom_tab = BottomTab::Log;
        }
        let options = BuildOptions { jobs: self.settings.jobs, cache: self.settings.cache, verbose: self.settings.verbose };
        runner::spawn_build(req, self.work.build.run, self.work.build.cancel.clone(), self.work.tx.clone(), ctx.clone(), options);
    }

    pub fn stop_build(&mut self) {
        if self.work.build.running {
            self.work.build.cancel.store(true, Ordering::SeqCst);
        }
    }

    fn build_folder_busy(&self) -> bool {
        let Some(project) = &self.work.project else { return false };
        self.parked.iter().any(|w| {
            (w.cleaning || w.build.running) && w.project.as_ref().is_some_and(|p| p.root == project.root)
        })
    }

    pub fn clean(&mut self, ctx: &egui::Context) {
        if self.work.cleaning || !self.has_manifest() {
            return;
        }
        if self.work.build.running {
            self.say("stop the build before cleaning", true);
            return;
        }
        if !self.env_ready() {
            self.say("the new variables are being applied, clean again in a moment", true);
            return;
        }
        if self.build_folder_busy() {
            self.say("another project is using this build folder", true);
            return;
        }
        if let Some(req) = self.request() {
            self.work.cleaning = true;
            runner::spawn_clean(req, self.work.tx.clone(), ctx.clone());
        }
    }

    fn log_line(&mut self, kind: LogKind, text: String) {
        self.push_log(LogLine { kind, text, location: None });
    }

    fn push_log(&mut self, line: LogLine) {
        if self.work.log.len() >= LOG_MAX {
            self.work.log.drain(..LOG_MAX / 10);
        }
        self.work.log.push(line);
    }

    // git is read in a thread, one read at a time, a request that comes while one runs asks for another after it
    pub fn refresh_git(&mut self, ctx: &egui::Context) {
        let Some(project) = &self.work.project else { return };
        if self.work.git_busy {
            self.work.git_again = true;
            return;
        }
        self.work.git_busy = true;
        let root = project.root.clone();
        let tx = self.work.tx.clone();
        let ctx = ctx.clone();
        std::thread::spawn(move || {
            // not a repository or no git: the navigator shows no letters, which is the whole answer
            let status = gitstatus::read(&root).ok();
            // a closed window dropped the receiver, nobody is left to tell
            if tx.send(Msg::Git(status)).is_ok() {
                ctx.request_repaint();
            }
        });
    }

    // call once a frame: a document that came on screen by any way joins the history
    pub fn record_history(&mut self) {
        let Some(id) = self.work.docs.get(self.work.active).map(|d| d.id) else { return };
        if self.work.history.get(self.work.history_pos) == Some(&id) {
            return;
        }
        if !self.work.history.is_empty() {
            self.work.history.truncate(self.work.history_pos + 1);
        }
        self.work.history.push(id);
        if self.work.history.len() > 100 {
            self.work.history.remove(0);
        }
        self.work.history_pos = self.work.history.len() - 1;
    }

    fn history_target(&self, forward: bool) -> Option<(usize, usize)> {
        let positions: Vec<usize> = if forward { (self.work.history_pos + 1..self.work.history.len()).collect() } else { (0..self.work.history_pos).rev().collect() };
        positions.into_iter().find_map(|pos| self.work.docs.iter().position(|d| d.id == self.work.history[pos]).map(|doc| (pos, doc)))
    }

    pub fn can_go(&self, forward: bool) -> bool {
        self.history_target(forward).is_some()
    }

    // back and forward through the documents looked at, skipping the ones that were closed
    pub fn go(&mut self, forward: bool) {
        if let Some((pos, doc)) = self.history_target(forward) {
            self.work.history_pos = pos;
            self.work.active = doc;
        }
    }

    pub fn open_file(&mut self, path: &Path, line: Option<u32>) {
        if let Some(i) = self.work.docs.iter().position(|d| d.path == path) {
            self.work.active = i;
            if line.is_some() {
                self.work.docs[i].jump = line;
            }
            return;
        }
        match Doc::open(self.next_doc, path.to_path_buf()) {
            Ok(mut doc) => {
                self.next_doc += 1;
                doc.jump = line;
                self.work.docs.push(doc);
                self.work.active = self.work.docs.len() - 1;
            }
            Err(e) => self.say(e, true),
        }
    }

    pub fn save_doc(&mut self, ctx: &egui::Context, index: usize) {
        let (trim, newline) = (self.settings.trim_on_save, self.settings.final_newline);
        let Some(doc) = self.work.docs.get_mut(index) else { return };
        let is_manifest = self.work.project.as_ref().and_then(Project::manifest) == Some(doc.path.as_path());
        match doc.save(trim, newline) {
            Ok(()) => {
                if is_manifest {
                    self.reload_config(ctx);
                } else {
                    self.refresh_plan(ctx);
                }
                self.refresh_git(ctx);
            }
            Err(e) => {
                doc.last_edit = Some(std::time::Instant::now());
                self.say(format!("save failed: {}", e), true);
            }
        }
    }

    pub fn save_all(&mut self, ctx: &egui::Context) {
        for i in 0..self.work.docs.len() {
            if self.work.docs[i].dirty {
                self.save_doc(ctx, i);
            }
        }
    }

    pub fn close_doc(&mut self, index: usize) {
        if index >= self.work.docs.len() {
            return;
        }
        if self.work.docs[index].dirty {
            self.confirm = Some(Confirm::CloseDoc(index));
            return;
        }
        self.drop_doc(index);
    }

    pub fn drop_doc(&mut self, index: usize) {
        self.work.docs.remove(index);
        if self.work.active >= self.work.docs.len() {
            self.work.active = self.work.docs.len().saturating_sub(1);
        }
    }

    pub fn dirty_count(&self) -> usize {
        self.work.docs.iter().filter(|d| d.dirty).count()
    }

    pub fn pump(&mut self, ctx: &egui::Context) {
        while let Ok(msg) = self.work.rx.try_recv() {
            match msg {
                Msg::Plan { generation, result } => {
                    if generation != self.work.plan.generation {
                        continue;
                    }
                    self.work.plan.loading = false;
                    match result {
                        Ok(view) => {
                            self.work.plan.states = vec![StepState::Idle; view.steps.len()];
                            self.work.plan.tree = project::source_tree(&view.sources);
                            // the first plan of a project opens its folders, later ones keep what the user closed
                            if self.work.plan.view.is_none() {
                                let mut keys = Vec::new();
                                self.work.plan.tree.folder_keys("src", &mut keys);
                                self.work.open_nodes.extend(keys);
                            }
                            self.work.plan.view = Some(view);
                            self.work.plan.error = None;
                            self.work.issues.retain(|i| i.step != PLAN_STEP);
                        }
                        Err(e) => {
                            self.work.plan.view = None;
                            // a plan that cannot be read is an error of the project: it counts, lists under
                            // the manifest and shows in the log filters like a compiler error
                            self.work.issues.retain(|i| i.step != PLAN_STEP);
                            if let Some(project) = &self.work.project {
                                self.work.issues.push(Issue { severity: Severity::Error, file: Some(project.path.clone()), line: 0, column: 0, message: e.clone(), step: PLAN_STEP.to_string() });
                            }
                            if self.work.plan.error.as_deref() != Some(e.as_str()) {
                                let location = self.work.project.as_ref().map(|p| (p.path.clone(), 0));
                                self.push_log(LogLine { kind: LogKind::Error, text: format!("plan: {}", e), location });
                            }
                            self.work.plan.error = Some(e);
                        }
                    }
                }
                Msg::Build { run, event } => {
                    if run == self.work.build.run {
                        self.on_event(ctx, event);
                    }
                }
                Msg::Git(status) => {
                    self.work.git = status;
                    self.work.git_busy = false;
                    if std::mem::take(&mut self.work.git_again) {
                        self.refresh_git(ctx);
                    }
                }
                Msg::Cleaned(result) => {
                    self.work.cleaning = false;
                    match result {
                    Ok(()) => {
                        self.say("build folder cleaned", false);
                        self.refresh_plan(ctx);
                        self.refresh_git(ctx);
                    }
                    Err(e) => self.say(format!("clean failed: {}", e), true),
                    }
                }
            }
        }
    }

    fn on_event(&mut self, ctx: &egui::Context, event: Event) {
        match event {
            Event::Total(n) => self.work.build.total = n,
            Event::Step { id, label } => {
                self.work.build.active.push((id, label.clone()));
                if let Some(s) = self.work.plan.states.get_mut(id) {
                    *s = StepState::Running;
                }
                self.log_line(LogKind::Info, label);
            }
            Event::Finished { id, ran } => {
                self.work.build.active.retain(|(i, _)| *i != id);
                self.work.build.done += 1;
                if let Some(s) = self.work.plan.states.get_mut(id) {
                    *s = if ran { StepState::Built } else { StepState::Fresh };
                }
            }
            Event::Aborted(id) => {
                self.work.build.active.retain(|(i, _)| *i != id);
                if let Some(s) = self.work.plan.states.get_mut(id) {
                    *s = StepState::Failed;
                }
            }
            Event::Line(text) => self.log_line(LogKind::Plain, text),
            Event::Command(c) => self.log_line(LogKind::Command, format!("$ {}", c)),
            Event::Output { label, command, text, failed } => {
                let root = self.work.project.as_ref().map(|p| p.root.clone()).unwrap_or_default();
                if failed {
                    self.log_line(LogKind::Error, format!("{} failed", label));
                    if let Some(c) = command {
                        self.log_line(LogKind::Command, format!("$ {}", c));
                    }
                }
                self.work.issues.extend(diag::parse(&text, &label, &root));
                for line in text.lines() {
                    self.push_log(classify_line(line, &root));
                }
            }
            Event::Summary { built, fresh, cached } => {
                let from_cache = if cached > 0 { format!(", {} from cache", cached) } else { String::new() };
                self.log_line(LogKind::Success, format!("built {}{}, fresh {}", built, from_cache, fresh));
            }
            Event::Done(result) => {
                let secs = self.work.build.began.map_or(0.0, |t| t.elapsed().as_secs_f64());
                self.work.build.running = false;
                self.work.build.active.clear();
                let outcome = match result {
                    Ok(()) => Outcome { ok: true, stopped: false, text: "Build Succeeded".to_string(), secs },
                    Err(e) if e == "build stopped" => Outcome { ok: false, stopped: true, text: "Build Stopped".to_string(), secs },
                    Err(e) => {
                        self.log_line(LogKind::Error, e);
                        Outcome { ok: false, stopped: false, text: "Build Failed".to_string(), secs }
                    }
                };
                self.log_line(if outcome.ok { LogKind::Success } else { LogKind::Error }, format!("{} in {:.1}s", outcome.text, secs));
                self.refresh_git(ctx);
                if !outcome.ok && self.settings.focus_issues_on_failure && self.work.issues.iter().any(|i| i.severity == Severity::Error) {
                    self.work.nav_tab = NavTab::Issues;
                    self.work.show_nav = true;
                }
                self.work.build.result = Some(outcome);
                self.refresh_plan(ctx);
            }
        }
    }

    pub fn issue_counts(&self) -> (usize, usize) {
        let errors = self.work.issues.iter().filter(|i| i.severity == Severity::Error).count();
        let warnings = self.work.issues.iter().filter(|i| i.severity == Severity::Warning).count();
        (errors, warnings)
    }

    pub fn shortcuts(&mut self, ctx: &egui::Context) {
        // the keys being recorded in the settings must not run what they are bound to
        if self.recording.is_some() {
            return;
        }
        for (action, binding) in self.keymap.ordered() {
            if self.show_settings && action != Action::OpenSettings {
                continue;
            }
            if self.work.project.is_none() && !matches!(action, Action::OpenProject | Action::OpenSettings) {
                continue;
            }
            // in a terminal every other key belongs to the program running there, ctrl+c and ctrl+w included
            if (self.term_focused || self.brighton.terminal_focused()) && !action.global() {
                continue;
            }
            if ctx.input_mut(|i| i.consume_shortcut(&binding.shortcut())) {
                self.run_action(action, ctx);
            }
        }
    }

    pub fn run_action(&mut self, action: Action, ctx: &egui::Context) {
        match action {
            Action::DependencyGraph => {
                self.graph = crate::graph::Graph { open: !self.graph.open, ..Default::default() };
            }
            Action::Build => self.start_build(ctx),
            Action::Stop => self.stop_build(),
            Action::Save => self.save_doc(ctx, self.work.active),
            Action::CloseTab => self.close_doc(self.work.active),
            Action::Clean => self.clean(ctx),
            Action::ToggleNavigator => self.work.show_nav = !self.work.show_nav,
            Action::ToggleInspector => self.work.show_inspector = !self.work.show_inspector,
            Action::ToggleLog => self.work.show_console = !self.work.show_console,
            Action::ToggleTerminal => self.toggle_terminal(ctx),
            Action::OpenSettings => self.show_settings = !self.show_settings,
            Action::OpenProject => self.file_dialog = Some(crate::welcome::FileDialog::Project),
            Action::OpenFiles => self.file_dialog = Some(crate::welcome::FileDialog::Files),
            Action::NextProject => self.next_project(ctx),
            Action::TogglePreview => {
                if let Some(md) = self.work.docs.get_mut(self.work.active).and_then(|d| d.md.as_mut()) {
                    md.on = !md.on;
                }
            }
        }
    }

    // a file that was edited and left alone for the autosave delay is written
    pub fn autosave(&mut self, ctx: &egui::Context) {
        let secs = self.settings.autosave_secs;
        if secs == 0 {
            return;
        }
        let delay = Duration::from_secs(secs as u64);
        for i in 0..self.work.docs.len() {
            if !self.work.docs[i].dirty {
                continue;
            }
            let Some(at) = self.work.docs[i].last_edit else { continue };
            if at.elapsed() >= delay {
                self.save_doc(ctx, i);
            } else {
                ctx.request_repaint_after(delay - at.elapsed());
            }
        }
    }

    pub fn window_title(&mut self, ctx: &egui::Context) {
        let title = match &self.work.project {
            Some(p) => format!("{} \u{2014} meow", p.name()),
            None => "meow".to_string(),
        };
        if title != self.title {
            ctx.send_viewport_cmd(egui::ViewportCommand::Title(title.clone()));
            self.title = title;
        }
    }
}

// one line of compiler output as a log row with its position, so a click can open the file
fn classify_line(line: &str, root: &Path) -> LogLine {
    if let Some((severity, loc, _)) = diag::classify(line) {
        let kind = match severity {
            Severity::Error => LogKind::Error,
            Severity::Warning => LogKind::Warning,
            Severity::Note => LogKind::Note,
        };
        let location = diag::split_location(loc).map(|(f, l, _)| (diag::resolve(root, f), l));
        return LogLine { kind, text: line.to_string(), location };
    }
    LogLine { kind: LogKind::Plain, text: line.to_string(), location: None }
}

impl eframe::App for App {
    // a run that takes a screenshot is scripted, a window that opens while someone types must not take their keys
    fn raw_input_hook(&mut self, _ctx: &egui::Context, raw_input: &mut egui::RawInput) {
        if self.shot.is_some() {
            raw_input.events.clear();
        }
    }

    // the gaps between the cards show the window color, the default is a dark gray in the light theme too
    fn clear_color(&self, visuals: &egui::Visuals) -> [f32; 4] {
        crate::theme::Palette::new(visuals.dark_mode, self.settings.appearance.accent()).window.to_normalized_gamma_f32()
    }

    fn ui(&mut self, ui: &mut egui::Ui, _frame: &mut eframe::Frame) {
        let _locale = crate::locale::enter(self.settings.locale);
        let ctx = ui.ctx().clone();
        self.advance_projects(&ctx);
        if !self.brighton.open {
            self.brighton.pump(&ctx, &self.settings);
        }
        let dropped: Vec<PathBuf> = ctx.input(|i| i.raw.dropped_files.iter().map(|f| f.path().to_path_buf()).collect());
        if self.confirm.is_none() {
            let mut errors = Vec::new();
            for path in dropped {
                if crate::brighton::Brighton::is_package(&path) {
                    self.brighton.queue_package(&path);
                    continue;
                }
                self.open_project(&ctx, &path);
                if let Some(error) = self.welcome.error.take() {
                    errors.push(error);
                }
            }
            if !errors.is_empty() {
                let error = errors.join("\n");
                self.welcome.error = Some(error.clone());
                self.say(error, true);
            }
        }
        if ctx.input(|i| i.viewport().close_requested()) {
            if self.brighton.installing() {
                ctx.send_viewport_cmd(egui::ViewportCommand::CancelClose);
                self.brighton.open = true;
            } else if self.total_dirty() > 0 {
                ctx.send_viewport_cmd(egui::ViewportCommand::CancelClose);
                self.confirm = Some(Confirm::Quit);
            }
        }
        if self.work.build.running {
            ctx.request_repaint_after(Duration::from_millis(100));
        }
        // new variables take effect when the field loses focus, and the plan is read again with them
        if self.env_dirty && !ctx.egui_wants_keyboard_input() {
            self.env_ready();
        }
        if !self.env_dirty && std::mem::take(&mut self.plans_dirty) {
            self.for_each_project(|app| app.refresh_plan(&ctx));
        }
        if self.env_dirty {
            ctx.request_repaint_after(Duration::from_millis(250));
        }
        if self.confirm.is_none() && self.file_dialog.is_none() && self.pending_file_dialog.is_none() {
            self.shortcuts(&ctx);
        }
        if self.work.project.is_some() {
            self.project_bar(ui);
        }
        if let Some(project) = &self.work.project {
            let id = project.path.clone();
            ui.push_id(id, |ui| self.layout(ui));
        } else {
            if self.brighton.open {
                self.brighton_panel(ui, ui.available_width());
            }
            self.welcome_screen(ui);
        }
        self.window_title(&ctx);
        self.confirm_dialog(&ctx);
        self.open_file_dialog(&ctx);
        self.settings_dialog(&ctx);
        self.about_dialog(&ctx);
        self.dependency_graph(&ctx);
        self.drive_shot(&ctx);
    }
}
