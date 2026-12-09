use eframe::egui;
use meow::cache::Cache;
use meow::config;
use meow::plan;
use meow::sched::{self, Observer, Options};
use meow::state::Store;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::Sender;
use std::sync::Arc;

// worker threads alive now. the process environment is changed only while this is zero, because
// the meow library and the commands it starts read it from the threads
static WORKERS: AtomicUsize = AtomicUsize::new(0);

pub fn workers_running() -> usize {
    WORKERS.load(Ordering::SeqCst)
}

// counted from the moment a worker is asked for until its thread ends
struct Busy;

impl Busy {
    fn new() -> Busy {
        WORKERS.fetch_add(1, Ordering::SeqCst);
        Busy
    }
}

impl Drop for Busy {
    fn drop(&mut self) {
        WORKERS.fetch_sub(1, Ordering::SeqCst);
    }
}

pub struct StepView {
    pub label: String,
    pub commands: Vec<String>,
    pub outputs: Vec<String>,
    pub deps: Vec<usize>,
    pub fresh: bool,
    pub why: String,
}

pub struct PlanView {
    pub steps: Vec<StepView>,
    // every file a compile step reads, one entry across slices
    pub sources: Vec<String>,
}

pub enum Event {
    Total(usize),
    Step { id: usize, label: String },
    Finished { id: usize, ran: bool },
    Aborted(usize),
    Line(String),
    Command(String),
    Output { label: String, command: Option<String>, text: String, failed: bool },
    Summary { built: usize, fresh: usize, cached: usize },
    Done(Result<(), String>),
}

pub enum Msg {
    // generation lets the app drop the answer of a plan that was asked for before a newer one
    Plan { generation: u64, result: Result<PlanView, String> },
    Build { run: u64, event: Event },
    Cleaned(Result<(), String>),
    // None when the project is not in a git repository
    Git(Option<crate::gitstatus::Status>),
}

// what a build is run with, from the settings
#[derive(Clone, Copy)]
pub struct BuildOptions {
    // 0 is one job per cpu
    pub jobs: u32,
    pub cache: bool,
    pub verbose: bool,
}

pub struct Request {
    pub file: PathBuf,
    pub names: Vec<String>,
    pub slices: Vec<String>,
}

fn panic_text(p: Box<dyn std::any::Any + Send>) -> String {
    let what = p.downcast_ref::<&str>().map(|s| s.to_string()).or_else(|| p.downcast_ref::<String>().cloned());
    format!("internal error: {}", what.unwrap_or_else(|| "the worker thread panicked".to_string()))
}

// a worker that panics must still answer, or the window would wait for it forever
fn guarded<T>(f: impl FnOnce() -> Result<T, String>) -> Result<T, String> {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).unwrap_or_else(|p| Err(panic_text(p)))
}

fn load(req: &Request) -> Result<(config::Config, PathBuf, plan::Plan), String> {
    let cfg = config::load(&req.file).map_err(|e| e.0)?;
    let root = req.file.parent().map(Path::to_path_buf).ok_or_else(|| format!("{} has no directory", req.file.display()))?;
    let names = if req.names.is_empty() { cfg.default.clone() } else { req.names.clone() };
    if names.is_empty() {
        return Err("no scheme is chosen and meow.toml has no default".to_string());
    }
    let plan = plan::build(&cfg, &root, &names, &req.slices).map_err(|e| e.0)?;
    Ok((cfg, root, plan))
}

fn view_of(req: &Request) -> Result<PlanView, String> {
    let (_, root, plan) = load(req)?;
    let store = Store::new(root.join("build/.meow"));
    let fresh = sched::fresh_map(&plan, &store);
    let mut sources: Vec<String> = Vec::new();
    let mut steps = Vec::new();
    for (i, n) in plan.nodes.iter().enumerate() {
        if let Some(file) = n.argv.iter().position(|a| a == "-c").and_then(|at| n.argv.get(at + 1)) {
            if !sources.contains(file) {
                sources.push(file.clone());
            }
        }
        let mut commands = vec![plan::render(&n.argv)];
        commands.extend(n.post.iter().map(|p| plan::render(p)));
        let why = if fresh[i] { String::new() } else { sched::why(&plan, i, &fresh, &store) };
        steps.push(StepView { label: n.label.clone(), commands, outputs: n.outputs.clone(), deps: n.deps.clone(), fresh: fresh[i], why });
    }
    sources.sort();
    Ok(PlanView { steps, sources })
}

pub fn spawn_plan(req: Request, generation: u64, tx: Sender<Msg>, ctx: egui::Context) {
    let busy = Busy::new();
    std::thread::spawn(move || {
        let _busy = busy;
        let result = guarded(|| view_of(&req));
        // the project may close while its plan is being read
        let _ = tx.send(Msg::Plan { generation, result });
        ctx.request_repaint();
    });
}

pub fn spawn_clean(req: Request, tx: Sender<Msg>, ctx: egui::Context) {
    let busy = Busy::new();
    std::thread::spawn(move || {
        let _busy = busy;
        let result = guarded(|| {
            let (_, root, plan) = load(&req)?;
            sched::clean(&plan, &Store::new(root.join("build/.meow"))).map_err(|e| e.0)
        });
        let _ = tx.send(Msg::Cleaned(result));
        ctx.request_repaint();
    });
}

struct Channel {
    tx: Sender<Msg>,
    ctx: egui::Context,
    run: u64,
    cancel: Arc<AtomicBool>,
}

impl Channel {
    fn send(&self, event: Event) {
        // the project may close while its plan is being read
        let _ = self.tx.send(Msg::Build { run: self.run, event });
        self.ctx.request_repaint();
    }
}

impl Observer for Channel {
    fn start(&self, id: usize, label: &str) {
        self.send(Event::Step { id, label: label.to_string() });
    }
    fn finish(&self, id: usize, ran: bool) {
        self.send(Event::Finished { id, ran });
    }
    fn abort_step(&self, id: usize) {
        self.send(Event::Aborted(id));
    }
    fn line(&self, text: &str) {
        self.send(Event::Line(text.to_string()));
    }
    fn block(&self, label: &str, text: &str) {
        self.send(Event::Output { label: label.to_string(), command: None, text: text.to_string(), failed: false });
    }
    fn fail_block(&self, label: &str, command: &str, text: &str) {
        self.send(Event::Output { label: label.to_string(), command: Some(command.to_string()), text: text.to_string(), failed: true });
    }
    fn command(&self, command: &str) {
        self.send(Event::Command(command.to_string()));
    }
    fn summary(&self, built: usize, fresh: usize, cached: usize) {
        self.send(Event::Summary { built, fresh, cached });
    }
    fn cancelled(&self) -> bool {
        self.cancel.load(Ordering::SeqCst)
    }
}

pub fn spawn_build(req: Request, run: u64, cancel: Arc<AtomicBool>, tx: Sender<Msg>, ctx: egui::Context, build: BuildOptions) {
    let busy = Busy::new();
    std::thread::spawn(move || {
        let _busy = busy;
        let channel = Channel { tx, ctx, run, cancel };
        let result = guarded(|| {
            let (_, root, plan) = load(&req)?;
            channel.send(Event::Total(plan.nodes.len()));
            let jobs = match build.jobs {
                0 => std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1),
                n => n as usize,
            };
            let opts = Options { jobs, verbose: build.verbose, cache: if build.cache { Cache::open() } else { None } };
            sched::run_with(&plan, &Store::new(root.join("build/.meow")), &opts, &channel).map(|_| ()).map_err(|e| e.0)
        });
        channel.send(Event::Done(result));
    });
}
