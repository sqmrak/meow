use crate::locale::tr;
use crate::{brighton_device, settings::{BrightonSettings, Settings}, terminal::Terminal, theme::Palette};
use eframe::egui::{self, pos2, Color32, Frame, Margin, RichText, Sense, Ui};
use portable_pty::CommandBuilder;
use std::collections::VecDeque;
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::net::{Ipv4Addr, SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{ChildStdin, Command, Stdio};
use std::sync::{mpsc, Arc, Mutex, Weak};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

#[derive(Clone, Copy, PartialEq, Eq)]
enum SshLogin {
    Automatic,
    Manual,
}

const ASKPASS: &str = "MEOW_BRIGHTON_ASKPASS";
const PASSWORD_PROMPT: &str = "root@meow-brighton-ios6's password:";

fn askpass_executable() -> std::io::Result<PathBuf> {
    #[cfg(target_os = "linux")]
    {
        // a rebuild can unlink the running gui's binary before ssh asks for the password
        let path = PathBuf::from(format!("/proc/{}/exe", std::process::id()));
        if path.is_file() {
            return Ok(path);
        }
    }
    std::env::current_exe()
}

pub fn answer_password_prompt(args: &[String]) -> Option<bool> {
    (std::env::var_os(ASKPASS).as_deref() == Some(std::ffi::OsStr::new("1"))).then(|| {
        if args.len() == 1 && args[0].trim() == PASSWORD_PROMPT {
            println!("alpine");
            true
        } else {
            false
        }
    })
}

#[cfg(target_os = "linux")]
#[path = "brighton_mcp.rs"]
mod mcp;

#[path = "brighton_install.rs"]
mod install;
use install::{Kind as PackageKind, Package};

const WIDTH: usize = 640;
const HEIGHT: usize = 960;
const FRAME_BYTES: usize = WIDTH * HEIGHT * 4;
const IPSW: &str = "iPod4,1_6.1.6_10B500_Restore.ipsw";
const IPSW_URL: &str = "https://secure-appldnld.apple.com/iOS6.1/031-3211.20140221.Placef/iPod4,1_6.1.6_10B500_Restore.ipsw";

enum Task {
    Boot,
    Install(Package),
    Runtime,
}

enum Event {
    Status(&'static str),
    Started(ChildStdin, u16, PathBuf),
    SshReady,
    SshTimedOut,
    Finished(Result<(), String>),
}

enum PackageEvent {
    Phase(&'static str),
    Done(Result<(), String>),
}

#[derive(Default)]
pub struct Brighton {
    pub open: bool,
    device_only: bool,
    status: Option<&'static str>,
    error: Option<String>,
    events: Option<mpsc::Receiver<Event>>,
    worker: Option<JoinHandle<()>>,
    frame: Arc<Mutex<Option<Arc<Vec<u8>>>>>,
    shown_frame: Option<Weak<Vec<u8>>>,
    texture: Option<egui::TextureHandle>,
    input: Option<ChildStdin>,
    ssh: Option<(u16, PathBuf)>,
    terminal: Option<Terminal>,
    waiting_for_ssh: bool,
    terminal_focused: bool,
    touch: Option<[u16; 2]>,
    button: Option<u8>,
    artwork: brighton_device::Artwork,
    packages: VecDeque<Package>,
    package_name: Option<String>,
    package_phase: Option<&'static str>,
    package_result: Option<Result<String, String>>,
    package_events: Option<mpsc::Receiver<PackageEvent>>,
    package_worker: Option<JoinHandle<()>>,
    offline_package: bool,
    runtime_only: bool,
    ssh_ready: bool,
}

impl Brighton {
    pub fn available() -> bool {
        cfg!(any(
            all(
                any(target_os = "linux", target_os = "macos", target_os = "windows"),
                any(target_arch = "aarch64", target_arch = "x86_64"),
            ),
        ))
    }

    fn start(&mut self, ctx: &egui::Context, config: &BrightonSettings, task: Task) {
        let data = match data_dir(config) {
            Ok(data) => data,
            Err(error) => {
                self.error = Some(error);
                return;
            }
        };
        self.offline_package = matches!(task, Task::Install(_));
        self.runtime_only = matches!(task, Task::Runtime);
        self.ssh_ready = false;
        self.status = Some(match task {
            Task::Install(_) => "Preparing the disk…",
            Task::Boot => "Starting Brighton…",
            Task::Runtime => "Installing Brighton…",
        });
        self.error = None;
        self.texture = None;
        self.shown_frame = None;
        let (send, receive) = mpsc::channel();
        self.events = Some(receive);
        let frame = self.frame.clone();
        let ctx = ctx.clone();
        let config = config.clone();
        self.worker = Some(thread::spawn(move || {
            let result = run(&data, &config, &send, &frame, &ctx, &task);
            let _ = send.send(Event::Finished(result));
            ctx.request_repaint();
        }));
    }

    pub fn pump(&mut self, ctx: &egui::Context, settings: &Settings) {
        while let Some(event) = self
            .events
            .as_ref()
            .and_then(|events| events.try_recv().ok())
        {
            match event {
                Event::Status(status) => self.status = Some(status),
                Event::Started(input, port, known_hosts) => {
                    self.input = Some(input);
                    self.ssh = Some((port, known_hosts));
                    self.status = Some("Booting iOS…");
                    self.waiting_for_ssh = true;
                }
                Event::SshReady => {
                    self.waiting_for_ssh = false;
                    self.ssh_ready = self.input.is_some();
                    if self.input.is_some() {
                        self.connect(ctx, settings, SshLogin::Automatic);
                    }
                }
                Event::SshTimedOut => {
                    self.waiting_for_ssh = false;
                    self.fail_queue("iOS did not answer over SSH.");
                }
                Event::Finished(result) => {
                    self.status = None;
                    self.events = None;
                    self.input = None;
                    self.ssh = None;
                    self.terminal = None;
                    self.waiting_for_ssh = false;
                    self.touch = None;
                    self.button = None;
                    self.texture = None;
                    self.shown_frame = None;
                    if let Ok(mut frame) = self.frame.lock() {
                        *frame = None;
                    }
                    self.ssh_ready = false;
                    if std::mem::take(&mut self.runtime_only) {
                        if let Err(error) = result {
                            self.fail_queue(&error);
                            self.error = Some(error);
                        } else {
                            self.package_result = Some(Ok(format!("Brighton · {}", tr("Ready"))));
                        }
                    } else if std::mem::take(&mut self.offline_package) {
                        self.finish_package(result);
                    } else {
                        self.error = result.err();
                        self.fail_queue("Brighton stopped before the queued packages could install.");
                    }
                    if let Some(worker) = self.worker.take() {
                        if worker.join().is_err() {
                            self.error = Some("Brighton worker exited unexpectedly".into());
                        }
                    }
                }
            }
        }
        while let Some(event) = self.package_events.as_ref().and_then(|events| events.try_recv().ok()) {
            match event {
                PackageEvent::Phase(phase) => self.package_phase = Some(phase),
                PackageEvent::Done(result) => {
                    self.package_events = None;
                    if let Some(worker) = self.package_worker.take() {
                        let _ = worker.join();
                    }
                    self.finish_package(result);
                }
            }
        }
        self.advance_packages(ctx, &settings.brighton);
        let newest = self.frame.lock().ok().and_then(|frame| frame.clone());
        if let Some(bytes) = newest.filter(|bytes| {
            !self.shown_frame.as_ref().is_some_and(|shown| std::ptr::eq(Arc::as_ptr(bytes), shown.as_ptr()))
        }) {
            let image = egui::ColorImage::from_rgba_premultiplied([WIDTH, HEIGHT], &bytes);
            self.shown_frame = Some(Arc::downgrade(&bytes));
            if let Some(texture) = &mut self.texture {
                texture.set(image, crate::theme::IMAGE_FILTER);
            } else {
                self.texture =
                    Some(ctx.load_texture("brighton-ios", image, crate::theme::IMAGE_FILTER));
            }
        }
    }

    fn command(&mut self, kind: u8, [x, y]: [u16; 2]) {
        let [xl, xh] = x.to_le_bytes();
        let [yl, yh] = y.to_le_bytes();
        if let Some(input) = &mut self.input {
            if let Err(error) = input.write_all(&[kind, xl, xh, yl, yh]) {
                self.error = Some(format!("Brighton input: {error}"));
                self.input = None;
            }
        }
    }

    fn connect(&mut self, ctx: &egui::Context, settings: &Settings, login: SshLogin) {
        let Some((port, known_hosts)) = &self.ssh else {
            return;
        };
        let mut ssh = CommandBuilder::new("ssh");
        ssh.env_remove(ASKPASS);
        ssh.env_remove("SSH_ASKPASS");
        ssh.env("SSH_ASKPASS_REQUIRE", "never");
        if login == SshLogin::Automatic {
            match askpass_executable() {
                Ok(executable) => {
                    ssh.env(ASKPASS, "1");
                    ssh.env("SSH_ASKPASS", executable);
                    ssh.env("SSH_ASKPASS_REQUIRE", "force");
                    ssh.env("LC_ALL", "C");
                    ssh.args(["-o", "NumberOfPasswordPrompts=1"]);
                }
                Err(error) => {
                    self.error = Some(format!("Brighton SSH: {error}"));
                    return;
                }
            }
        }

        ssh.arg("-tt");
        ssh.args(install::ssh_args(*port, known_hosts));
        match Terminal::spawn_command(u64::MAX, ssh, ctx, settings.term_scrollback as usize) {
            Ok(mut terminal) => {
                if login == SshLogin::Automatic {
                    terminal.open_without_focus();
                }
                self.terminal = Some(terminal);
                self.error = None;
            }
            Err(error) => self.error = Some(error),
        }
    }

    pub fn installing(&self) -> bool {
        self.package_name.is_some() || !self.packages.is_empty()
    }

    pub fn is_package(path: &Path) -> bool {
        Package::kind(path).is_some()
    }

    pub fn queue_package(&mut self, path: &Path) {
        self.open = true;
        let result = if !Self::available() {
            Err("Brighton requires x86-64 or arm64 on Linux, macOS, or Windows.".into())
        } else if self.packages.len() >= 32 {
            Err("The Brighton installation queue is full.".into())
        } else {
            Package::open(path)
        };
        match result {
            Ok(package) => {
                self.packages.push_back(package);
                self.package_result = None;
            }
            Err(error) => self.package_result = Some(Err(error)),
        }
    }

    fn fail_queue(&mut self, reason: &str) {
        if let Some(package) = self.packages.front() {
            self.package_result = Some(Err(format!("{}: {reason}", package.name())));
            self.packages.clear();
        }
    }

    fn finish_package(&mut self, result: Result<(), String>) {
        let name = self.package_name.take().unwrap_or_default();
        self.package_phase = None;
        self.package_result = Some(match result {
            Ok(()) => Ok(format!("Installed {name}")),
            Err(error) => Err(format!("{name}: {error}")),
        });
    }

    fn advance_packages(&mut self, ctx: &egui::Context, config: &BrightonSettings) {
        if self.package_name.is_some() {
            return;
        }
        let Some(next) = self.packages.front() else { return };
        if self.worker.is_none() {
            if let Err(error) = data_dir(config) {
                self.fail_queue(&error);
                return;
            }
            if next.kind == PackageKind::Ipa {
                let package = self.packages.pop_front().expect("queued package");
                self.package_name = Some(package.name());
                self.start(ctx, config, Task::Install(package));
            } else {
                self.start(ctx, config, Task::Boot);
            }
            return;
        }
        if !self.ssh_ready {
            if self.ssh.is_some() && !self.waiting_for_ssh {
                self.fail_queue("iOS did not answer over SSH. Restart Brighton and try again.");
            }
            return;
        }
        let Some((port, hosts)) = self.ssh.clone() else { return };
        let executable = match askpass_executable() {
            Ok(executable) => executable,
            Err(error) => {
                self.fail_queue(&error.to_string());
                return;
            }
        };
        let package = self.packages.pop_front().expect("queued package");
        self.package_name = Some(package.name());
        self.package_phase = Some("Waiting for Cydia…");
        let (send, receive) = mpsc::channel();
        self.package_events = Some(receive);
        let ctx = ctx.clone();
        self.package_worker = Some(thread::spawn(move || {
            let result = install::install_live(&package, port, &hosts, &executable, |phase| {
                let _ = send.send(PackageEvent::Phase(phase));
                ctx.request_repaint();
            });
            let _ = send.send(PackageEvent::Done(result));
            ctx.request_repaint();
        }));
    }

    pub fn hide(&mut self) {
        self.release_controls();
        self.device_only = false;
        self.open = false;
    }

    fn release_controls(&mut self) {
        if let Some(last) = self.touch.take() {
            self.command(2, last);
        }
        if let Some(button) = self.button.take() {
            self.command(button, [0, 0]);
        }
    }

    pub fn terminal_focused(&self) -> bool {
        self.open && self.terminal_focused
    }

    pub fn show(&mut self, ui: &mut Ui, settings: &Settings) {
        self.terminal_focused = false;
        let ctx = ui.ctx().clone();
        self.pump(&ctx, settings);
        let p = Palette::of(ui);
        if self.device_only {
            let exit = ui.input(|input| {
                input.key_pressed(egui::Key::Escape)
                    || (input.pointer.secondary_clicked() && input.pointer.interact_pos().is_some_and(|point| ui.max_rect().contains(point)))
            });
            if !exit && self.input.is_some() && self.error.is_none() {
                self.show_device(ui, &p, 100);
                return;
            }
            self.release_controls();
            self.device_only = false;
        }
        egui::Panel::top("brighton-toolbar")
            .exact_size(67.0)
            .frame(
                Frame::new()
                    .fill(p.window)
                    .inner_margin(Margin::symmetric(12, 0)),
            )
            .show(ui, |ui| {
                ui.add_space(5.0);
                ui.horizontal(|ui| {
                    ui.label(RichText::new("Brighton").strong());
                    ui.label(RichText::new("iOS 6.1.6").color(p.dim));
                    if ui.button(tr("Install…")).clicked() {
                        let dialog = crate::file_dialog::new(tr("Install in Brighton"), None)
                            .add_filter(tr("iOS packages"), &["ipa", "deb", "IPA", "DEB"]);
                        if let Some(paths) = dialog.pick_files() {
                            for path in paths {
                                self.queue_package(&path);
                            }
                        }
                    }
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        if ui.button("×").on_hover_text(tr("Hide Brighton")).clicked() {
                            self.hide();
                        }
                    });
                });
                ui.add_space(2.0);
                ui.horizontal(|ui| {
                    if self.worker.is_none() {
                        let data = data_dir(&settings.brighton).ok();
                        let external = configured_path(&settings.brighton.source, "MEOW_BRIGHTON_ROOT").is_some()
                            || std::env::current_exe().is_ok_and(|exe| exe.with_file_name("brighton").join("bin").is_dir());
                        let runtime = if external { None } else { data.as_deref().and_then(managed_runtime) };
                        let missing = !external && runtime.is_none();
                        let label = if missing {
                            "Install Brighton"
                        } else if data.is_some_and(|path| path.join("10B500/disk.hfs").is_file()) {
                            "Start iOS"
                        } else {
                            "Install iOS 6"
                        };
                        if ui.add(egui::Button::new(RichText::new(tr(label)).color(p.on_accent))
                            .fill(p.accent)).clicked()
                        {
                            self.start(&ctx, &settings.brighton, if missing { Task::Runtime } else { Task::Boot });
                        } else if let Some(root) = runtime {
                            if ui.button(tr("Update Brighton")).on_hover_text(root.display().to_string()).clicked() {
                                self.start(&ctx, &settings.brighton, Task::Runtime);
                            }
                        }
                    } else if self.input.is_some() {
                        if self.texture.is_some() && ui.button(tr("Device only"))
                            .on_hover_text(tr("Press Esc or right-click to return")).clicked()
                        {
                            self.release_controls();
                            self.device_only = true;
                        }
                        if ui.add_enabled(self.package_name.is_none() && self.packages.is_empty(), egui::Button::new(tr("Stop"))).clicked() {
                            self.release_controls();
                            self.input = None;
                            self.ssh = None;
                            self.ssh_ready = false;
                            self.terminal = None;
                            self.waiting_for_ssh = false;
                            self.status = Some("Saving the iOS disk…");
                        }
                    }
                    if let Some(status) = self
                        .status
                        .filter(|_| self.texture.is_none() || self.input.is_none())
                    {
                        ui.spinner();
                        ui.label(tr(status));
                    }
                });
            });
        if self.package_name.is_some() || !self.packages.is_empty() || self.package_result.is_some() {
            egui::Panel::top("brighton-install-progress")
                .frame(Frame::new().fill(p.card).inner_margin(Margin::symmetric(10, 4)))
                .show(ui, |ui| {
                    let name = self.package_name.clone().or_else(|| self.packages.front().map(Package::name));
                    if let Some(name) = name {
                        let phase = self.package_phase.or(self.status).unwrap_or("Waiting for iOS…");
                        ui.horizontal(|ui| {
                            ui.spinner();
                            ui.label(tr(phase));
                        });
                        ui.add(egui::Label::new(&name).truncate()).on_hover_text(name);
                        let queued = self.packages.len().saturating_sub(usize::from(self.package_name.is_none()));
                        if queued > 0 {
                            ui.label(RichText::new(format!("{queued} queued")).color(p.dim));
                        }
                    }
                    if let Some(result) = &self.package_result {
                        let (message, color) = match result {
                            Ok(name) => (name, p.text),
                            Err(error) => (error, p.error),
                        };
                        let dismiss = ui.horizontal(|ui| {
                            let dismiss = ui.small_button("×").on_hover_text(tr("Dismiss")).clicked();
                            ui.add(egui::Label::new(RichText::new(message).color(color)).truncate()).on_hover_text(message);
                            dismiss
                        }).inner;
                        if dismiss {
                            self.package_result = None;
                        }
                    }
                });
        }
        let terminal_limit = (ui.available_height() * 0.32).clamp(64.0, 360.0);
        egui::Panel::bottom("brighton-terminal")
            .default_size(124.0_f32.min(terminal_limit))
            .size_range(64.0..=terminal_limit)
            .resizable(true)
            .frame(Frame::new().fill(p.card))
            .show(ui, |ui| {
                ui.horizontal_wrapped(|ui| {
                    ui.add_space(10.0);
                    ui.label(RichText::new(tr("Emulator Terminal")).strong());
                    let reconnect = self
                        .terminal
                        .as_mut()
                        .is_some_and(|terminal| terminal.exited().is_some());
                    if (self.terminal.is_none() || reconnect)
                        && self.ssh.is_some()
                        && !self.waiting_for_ssh
                    {
                        let label = if reconnect { "Reconnect" } else { "Connect" };
                        if ui.button(tr(label)).clicked() {
                            self.connect(&ctx, settings, SshLogin::Automatic);
                        }
                        if ui.button(tr("Connect manually")).clicked() {
                            self.connect(&ctx, settings, SshLogin::Manual);
                        }
                    }
                });
                ui.separator();
                if let Some(terminal) = &mut self.terminal {
                    let output =
                        terminal.show(ui, &p, settings.brighton_terminal_font_size(), settings.term_cursor);
                    self.terminal_focused = output.focused;
                    if output.restart {
                        self.connect(&ctx, settings, SshLogin::Automatic);
                    }
                } else {
                    ui.add_space(6.0);
                    ui.horizontal(|ui| {
                        ui.add_space(10.0);
                        ui.label(
                            RichText::new(tr(if self.waiting_for_ssh {
                                "Waiting for iOS SSH…"
                            } else if self.ssh.is_some() {
                                "Connect to open the guest shell."
                            } else {
                                "Start iOS to open its shell."
                            }))
                            .color(p.dim),
                        );
                    });
                }
            });
        self.show_device(ui, &p, settings.brighton.device_scale);
    }

    fn show_device(&mut self, ui: &mut Ui, p: &Palette, scale: u8) {
        egui::CentralPanel::default()
            .frame(Frame::new().fill(p.window))
            .show(ui, |ui| {
                if let Some(error) = &self.error {
                    ui.colored_label(p.error, error);
                }
                let (viewport, _) = ui.allocate_exact_size(ui.available_size().max(egui::Vec2::ZERO), Sense::hover());
                if let Some(body) = brighton_device::fit(viewport, scale) {
                    self.device(ui, body, p);
                } else {
                    self.release_controls();
                }
            });
    }

    fn device(&mut self, ui: &mut Ui, body: egui::Rect, p: &Palette) {
        let geometry = brighton_device::Geometry::new(body);
        let display = geometry.display();
        let uv = egui::Rect::from_min_max(pos2(0.0, 0.0), pos2(1.0, 1.0));
        let (pointer, pressed, down, focused) = ui.input(|input| {
            (
                input.pointer.interact_pos(),
                input.pointer.primary_pressed(),
                input.pointer.primary_down(),
                input.focused,
            )
        });

        if focused && self.input.is_some() {
            if let Some(point) = pointer {
                if pressed && ui.clip_rect().contains(point) {
                    if let Some(button) = geometry.button_at(point) {
                        self.button = Some(button);
                        self.command(button, [1, 0]);
                    } else if display.contains(point) {
                        let pixel = guest_pixel(display, point);
                        self.touch = Some(pixel);
                        self.command(0, pixel);
                    }
                } else if down {
                    let pixel = guest_pixel(display, point);
                    if self.touch.is_some_and(|last| last != pixel) {
                        self.touch = Some(pixel);
                        self.command(1, pixel);
                    }
                }
            }
        }
        if !down || !focused {
            self.release_controls();
        }

        let artwork = self
            .artwork
            .texture(ui.ctx(), p.dark, self.button, self.input.is_some());
        ui.painter().image(artwork.id(), body, uv, Color32::WHITE);
        if let Some(texture) = &self.texture {
            ui.painter()
                .image(texture.id(), display, uv, Color32::WHITE);
        } else {
            ui.painter().rect_filled(display, 0.0, Color32::BLACK);
        }
    }
}

fn frame_buffer(previous: Option<Arc<Vec<u8>>>) -> Vec<u8> {
    // a screenshot or texture upload can still own the previous pixels
    previous.and_then(|pixels| Arc::try_unwrap(pixels).ok())
        .unwrap_or_else(|| vec![0; FRAME_BYTES])
}

fn guest_pixel(display: egui::Rect, point: egui::Pos2) -> [u16; 2] {
    [
        ((point.x - display.left()) / display.width() * WIDTH as f32).clamp(0.0, WIDTH as f32 - 1.0)
            as u16,
        ((point.y - display.top()) / display.height() * HEIGHT as f32)
            .clamp(0.0, HEIGHT as f32 - 1.0) as u16,
    ]
}

impl Drop for Brighton {
    fn drop(&mut self) {
        self.input = None;
        self.events = None;
        self.package_events = None;
        if let Some(worker) = self.package_worker.take() {
            if worker.join().is_err() {
                eprintln!("meow: Brighton package worker exited unexpectedly");
            }
        }
        if let Some(worker) = self.worker.take() {
            if worker.join().is_err() {
                eprintln!("meow: Brighton worker exited unexpectedly");
            }
        }
    }
}

fn data_dir(config: &BrightonSettings) -> Result<PathBuf, String> {
    let path = if config.storage.is_empty() {
        #[cfg(windows)]
        let base = std::env::var_os("LOCALAPPDATA").map(PathBuf::from);
        #[cfg(not(windows))]
        let base = std::env::var_os("XDG_DATA_HOME")
            .map(PathBuf::from)
            .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local/share")));
        base.ok_or("Brighton: no user data directory")?.join("meow").join("brighton")
    } else {
        PathBuf::from(&config.storage)
    };
    if !path.is_absolute() {
        return Err("Brighton: the storage directory must be absolute".into());
    }
    Ok(path)
}

fn configured_path(value: &str, variable: &str) -> Option<PathBuf> {
    if value.is_empty() {
        std::env::var_os(variable).map(PathBuf::from)
    } else {
        Some(PathBuf::from(value))
    }
}

#[cfg(not(windows))]
fn swift_make_value(path: &Path) -> Result<String, String> {
    let word = path.to_str().ok_or("Brighton: Swift path is not UTF-8")?;
    if word.contains(['\n', '\r', '\0']) {
        return Err("Brighton: Swift executable must be on one line".into());
    }
    // make expands dollars before the shell reads the quoted executable
    Ok(format!("'{}'", word.replace('$', "$$").replace('\'', "'\\''")))
}

fn runtime_location(executable: &Path, configured: Option<PathBuf>) -> (PathBuf, bool) {
    let bundled = executable.with_file_name("brighton");
    let has_bundle = bundled.join("bin").is_dir();
    if let Some(root) = configured {
        let has_runtime = root.join("bin").is_dir();
        let has_source = cfg!(target_os = "linux") && root.join("Makefile").is_file();
        if has_runtime || has_source || !has_bundle {
            return (root, has_runtime || !has_source);
        }
    }
    (bundled, true)
}

fn release_arch() -> &'static str {
    if cfg!(target_arch = "aarch64") { "arm64" } else { "x64" }
}

fn managed_runtime(data: &Path) -> Option<PathBuf> {
    let dir = data.join("runtime");
    let mut name = String::new();
    File::open(dir.join("current")).ok()?.take(128).read_to_string(&mut name).ok()?;
    let suffix = format!("-stable-{}-{}", std::env::consts::OS, release_arch());
    let version = name.strip_prefix('v')?.strip_suffix(&suffix)?;
    if version.split('.').count() != 3 || !version.split('.').all(|n| !n.is_empty() && n.bytes().all(|c| c.is_ascii_digit())) {
        return None;
    }
    let root = dir.join(name);
    root.join("bin").is_dir().then_some(root)
}

fn python(executable: &Path, root: &Path) -> PathBuf {
    if cfg!(windows) {
        for path in [root.join("python/python.exe"), executable.with_file_name("python").join("python.exe")] {
            if path.is_file() {
                return path;
            }
        }
        "python.exe".into()
    } else {
        "python3".into()
    }
}

fn install_runtime(data: &Path, executable: &Path, log: &File) -> Result<PathBuf, String> {
    let mut command = Command::new(python(executable, &executable.with_file_name("brighton")));
    #[cfg(windows)]
    windows_background(&mut command);
    let status = command.args(["-I", "-B", "-c", include_str!("../packaging/brighton_runtime.py")])
        .arg(data.join("runtime"))
        .args([std::env::consts::OS, release_arch()])
        .stdout(log.try_clone().map_err(|e| e.to_string())?)
        .stderr(log.try_clone().map_err(|e| e.to_string())?)
        .status().map_err(|e| format!("Brighton needs Python 3.11 or newer: {e}"))?;
    if !status.success() {
        return Err(format!("Brighton installation failed ({status})"));
    }
    managed_runtime(data).ok_or_else(|| "Missing Brighton runtime after installation".into())
}

fn require_runtime_file(path: &Path) -> Result<(), String> {
    if path.is_file() {
        Ok(())
    } else {
        Err(format!("Brighton runtime file is missing: {}", path.display()))
    }
}

#[cfg(windows)]
fn windows_background(command: &mut Command) {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    command.creation_flags(CREATE_NO_WINDOW);
}

fn run(
    data: &Path,
    config: &BrightonSettings,
    send: &mpsc::Sender<Event>,
    frame: &Mutex<Option<Arc<Vec<u8>>>>,
    ctx: &egui::Context,
    task: &Task,
) -> Result<(), String> {
    let offline = match task {
        Task::Install(package) => Some(package),
        _ => None,
    };
    fs::create_dir_all(data).map_err(|error| error.to_string())?;
    let lock = File::options()
        .create(true)
        .write(true)
        .truncate(false)
        .open(data.join("lock"))
        .map_err(|error| error.to_string())?;
    lock.try_lock()
        .map_err(|error| format!("Brighton storage is already in use: {error}"))?;
    let log_path = data.join(if offline.is_some() { "brighton-install.log" } else { "brighton.log" });
    let log = File::create(&log_path).map_err(|error| error.to_string())?;
    let status = |status| {
        let _ = send.send(Event::Status(status));
        ctx.request_repaint();
    };
    let result = (|| {
        let executable = std::env::current_exe().map_err(|error| format!("Brighton: {error}"))?;
        let configured = configured_path(&config.source, "MEOW_BRIGHTON_ROOT");
        let (mut root, packaged) = runtime_location(&executable, configured.clone());
        if matches!(task, Task::Runtime) {
            status("Installing Brighton…");
            install_runtime(data, &executable, &log)?;
            return Ok(());
        }
        if configured.is_none() && !root.join("bin").is_dir() {
            root = if let Some(installed) = managed_runtime(data) {
                installed
            } else {
                status("Installing Brighton…");
                install_runtime(data, &executable, &log)?
            };
        }
        let root = std::path::absolute(&root).map_err(|error| format!("Brighton runtime at {}: {error}", root.display()))?;
        let bin = root.join("bin");
        if packaged && !bin.is_dir() {
            return Err(format!("Brighton runtime is missing at {}. Check the runtime folder in Settings or leave it empty to install from GitHub.", bin.display()));
        }
        #[cfg(target_os = "linux")]
        let (bin, swift, libraries) = if packaged {
            (bin, PathBuf::new(), std::ffi::OsString::new())
        } else {
            let target = format!("{}-unknown-linux-gnu", std::env::consts::ARCH);
            let bin = root.join(".build").join(target).join("release");
            let swift = configured_path(&config.swift, "BRIGHTON_SWIFT").unwrap_or_else(|| PathBuf::from("swift"));
            let swift = if swift.components().count() > 1 {
                std::path::absolute(&swift).map_err(|error| format!("Brighton Swift at {}: {error}", swift.display()))?
            } else {
                swift
            };
            let mut paths = std::env::var_os("LD_LIBRARY_PATH")
                .map(|value| std::env::split_paths(&value).collect::<Vec<_>>())
                .unwrap_or_default();
            let executable = if swift.components().count() > 1 {
                swift.canonicalize().ok()
            } else {
                std::env::var_os("PATH").and_then(|path| {
                    std::env::split_paths(&path).find_map(|dir| dir.join(&swift).canonicalize().ok())
                })
            };
            if let Some(prefix) = executable
                .as_deref()
                .and_then(Path::parent)
                .and_then(Path::parent)
            {
                paths.push(prefix.join("lib/swift/linux"));
            }
            let libraries = std::env::join_paths(paths).map_err(|error| error.to_string())?;
            (bin, swift, libraries)
        };
        let bin_file = |name| bin.join(format!("{name}{}", std::env::consts::EXE_SUFFIX));
        let desktop = bin_file("brighton-desktop");
        let preparer = bin_file("BrightonIOSPrep");
        let exec_with_retry = |command: &mut Command, name: &str, download_retries: u8| -> Result<(), String> {
            let offset = log.metadata().map_err(|error| error.to_string())?.len();
            let stdout = log.try_clone().map_err(|error| error.to_string())?;
            let stderr = log.try_clone().map_err(|error| error.to_string())?;
            #[cfg(target_os = "linux")]
            if !packaged { command.env("LD_LIBRARY_PATH", &libraries); }
            #[cfg(windows)]
            windows_background(command);
            command
                .current_dir(&root)
                .stdout(stdout)
                .stderr(stderr);
            let mut result = command.status().map_err(|error| format!("{name}: {error}"))?;
            for _ in 0..download_retries {
                if !matches!(result.code(), Some(18 | 28 | 52 | 55 | 56)) {
                    break;
                }
                result = command.status().map_err(|error| format!("{name}: {error}"))?;
            }
            if !result.success() {
                let details = (|| -> std::io::Result<String> {
                    let mut reader = File::open(&log_path)?;
                    let end = reader.metadata()?.len();
                    reader.seek(SeekFrom::Start(offset.max(end.saturating_sub(8192))))?;
                    let mut bytes = Vec::new();
                    reader.take(8192).read_to_end(&mut bytes)?;
                    Ok(String::from_utf8_lossy(&bytes).trim().to_owned())
                })();
                return Err(format!("{name}: {result}\n{}\n{}", details.unwrap_or_else(|error| error.to_string()), log_path.display()));
            }
            Ok(())
        };
        let exec = |command: &mut Command, name: &str| exec_with_retry(command, name, 0);

        let disk = data.join("10B500");
        #[cfg(target_os = "linux")]
        if !packaged && ((offline.is_none() && !desktop.is_file()) || (!disk.is_dir() && !preparer.is_file())) {
            status("Building Brighton…");
            exec(
                Command::new("make")
                    .arg("desktop")
                    .env("BRIGHTON_SWIFT", swift_make_value(&swift)?),
                "Brighton build",
            )?;
        }
        if packaged || !cfg!(target_os = "linux") {
            if offline.is_none() { require_runtime_file(&desktop)?; }
            if !disk.is_dir() {
                require_runtime_file(&preparer)?;
                require_runtime_file(&root.join("scripts/prepare_ios.py"))?;
            }
        }
        let disk_tool = bin_file("BrightonDiskTool");
        let ensure_disk_tool = || {
            #[cfg(target_os = "linux")]
            if !packaged && !disk_tool.is_file() {
                status("Building the Brighton disk tool…");
                exec(Command::new(&swift).args([
                    "build", "--build-system", "native", "--configuration", "release",
                    "--product", "BrightonDiskTool",
                ]), "Brighton disk tool build")?;
            }
            require_runtime_file(&disk_tool)
        };
        let resize_disk = |image: &Path| {
            let bytes = image.metadata().map_err(|error| format!("{}: {error}", image.display()))?.len();
            if bytes != (u64::from(config.disk_gib) << 30) {
                ensure_disk_tool()?;
                status("Resizing the iOS disk…");
                exec(Command::new(&disk_tool).arg("resize").arg(image)
                    .arg(config.disk_gib.to_string()), "Brighton disk resize")?;
            }
            Ok::<_, String>(())
        };
        if !disk.exists() {
            let stamp = SystemTime::now().duration_since(UNIX_EPOCH).map_err(|error| error.to_string())?;
            let stage = data.join(format!(".brighton-install-{}-{}", std::process::id(), stamp.as_nanos()));
            fs::create_dir(&stage).map_err(|error| format!("{}: {error}", stage.display()))?;
            let prepared = (|| {
                let archive = root.join(".reference-firmware").join(IPSW);
                let downloaded = data.join(IPSW);
                let archive = if archive.is_file() {
                    archive
                } else {
                    if !downloaded.is_file() {
                        status("Downloading iOS 6.1.6…");
                        let partial = stage.join(IPSW);
                        exec_with_retry(
                            Command::new("curl")
                                .args([
                                    "--fail",
                                    "--location",
                                    "--proto",
                                    "=https",
                                    "--proto-redir",
                                    "=https",
                                    "--connect-timeout",
                                    "30",
                                    "--max-time",
                                    "1800",
                                    "--max-filesize",
                                    "888894104",
                                    "--output",
                                ])
                                .arg(&partial)
                                .arg(IPSW_URL),
                            "iOS download",
                            2,
                        )?;
                        fs::rename(partial, &downloaded).map_err(|error| error.to_string())?;
                    }
                    downloaded
                };
                status("Installing iOS 6…");
                let guest = stage.join("guest");
                let mut prepare = Command::new(python(&executable, &root));
                // embedded python ignores the script directory when resolving stage_cydia
                #[cfg(windows)]
                prepare.args(["-B", "-c", "import runpy,sys;sys.argv.pop(0);sys.path.insert(0,'scripts');runpy.run_path(sys.argv[0],run_name='__main__')"]);
                #[cfg(not(windows))]
                prepare.arg("-B");
                if (packaged || cfg!(windows)) && std::env::var_os("BRIGHTON_CYDIA_CACHE").is_none() {
                    prepare.env("BRIGHTON_CYDIA_CACHE", data.join("cydia-packages"));
                }
                exec(
                    prepare
                        .arg(root.join("scripts/prepare_ios.py"))
                        .arg(archive)
                        .arg(&guest)
                        .arg("--executable")
                        .arg(preparer),
                    "iOS preparation",
                )?;
                resize_disk(&guest.join("disk.hfs"))?;
                // a new disk has no user data to restore
                let backup = guest.join("disk.previous.hfs");
                if backup.exists() {
                    fs::remove_file(backup).map_err(|error| error.to_string())?;
                }
                fs::rename(guest, &disk).map_err(|error| error.to_string())
            })();
            if let Err(error) = fs::remove_dir_all(&stage) {
                eprintln!("Brighton: clean {}: {error}", stage.display());
            }
            prepared?;
        }
        resize_disk(&disk.join("disk.hfs"))?;
        if let Some(package) = offline {
            ensure_disk_tool()?;
            status("Installing IPA on the disk…");
            return exec(Command::new(&disk_tool).arg("install").arg(disk.join("disk.hfs"))
                .arg(&package.path), "Brighton offline IPA installation");
        }
        if send.send(Event::Status("Starting iOS…")).is_err() {
            return Ok(());
        }
        ctx.request_repaint();
        #[cfg(target_os = "linux")]
        let monitor = mcp::Monitor::bind(data)
            .map_err(|error| eprintln!("Brighton mcp socket: {error}"))
            .ok();
        let mut command = Command::new(desktop);
        #[cfg(windows)]
        windows_background(&mut command);
        #[cfg(target_os = "linux")]
        {
            command.env("EGL_PLATFORM", "surfaceless");
            if !packaged { command.env("LD_LIBRARY_PATH", &libraries); }
        }
        command
            .arg(disk.join("kernel.macho"))
            .arg(disk.join("tree.bin"))
            .arg(disk.join("disk.hfs"));
        let helper = root.join("ios-tools/prebuilt/brighton_netd_desktop.bin");
        if helper.is_file() {
            command.arg(helper);
        }
        let mut child = command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(log.try_clone().map_err(|error| error.to_string())?)
            .spawn()
            .map_err(|error| error.to_string())?;
        let input = child.stdin.take().expect("piped input");
        let mut output = BufReader::new(child.stdout.take().expect("piped output"));
        let transfer = (|| {
            let mut endpoint = [0; 2];
            output.read_exact(&mut endpoint)?;
            let port = u16::from_le_bytes(endpoint);
            if send
                .send(Event::Started(
                    input,
                    port,
                    data.join("known_hosts"),
                ))
                .is_err()
            {
                return Ok(());
            }
            ctx.request_repaint();
            thread::scope(|scope| {
                #[cfg(target_os = "linux")]
                let (cancel_monitor, monitor_stopped) = mpsc::channel();
                #[cfg(target_os = "linux")]
                if let Some(monitor) = &monitor {
                    scope.spawn(move || monitor.serve(port, frame, monitor_stopped));
                }
                let (cancel, stopped) = mpsc::channel();
                scope.spawn(move || {
                    let deadline = Instant::now() + Duration::from_secs(600);
                    let address = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
                    let interval = Duration::from_millis(500);
                    while Instant::now() < deadline {
                        if ssh_answering(&address, interval) {
                            let _ = send.send(Event::SshReady);
                            ctx.request_repaint();
                            return;
                        }
                        if !matches!(
                            stopped.recv_timeout(interval),
                            Err(mpsc::RecvTimeoutError::Timeout)
                        ) {
                            return;
                        }
                    }
                    let _ = send.send(Event::SshTimedOut);
                    ctx.request_repaint();
                });
                let result = (|| {
                    let mut bytes = vec![0; FRAME_BYTES];
                    loop {
                        if output.read(&mut bytes[..1])? == 0 {
                            break;
                        }
                        output.read_exact(&mut bytes[1..])?;
                        for rgba in bytes.chunks_exact_mut(4) {
                            rgba[3] = 255;
                        }
                        let previous = frame.lock()
                            .map_err(|_| std::io::Error::other("Brighton frame lock poisoned"))?
                            .replace(Arc::new(bytes));
                        bytes = frame_buffer(previous);
                        ctx.request_repaint();
                    }
                    Ok::<_, std::io::Error>(())
                })();
                let _ = cancel.send(());
                #[cfg(target_os = "linux")]
                let _ = cancel_monitor.send(());
                result
            })
        })();
        #[cfg(target_os = "linux")]
        drop(monitor);
        drop(output);
        let exit = child.wait().map_err(|error| error.to_string())?;
        if !exit.success() {
            return Err(format!("Brighton exited with {exit}"));
        }
        transfer.map_err(|error| format!("Brighton frame stream: {error}"))
    })();
    result.map_err(|error| {
        let last = File::open(&log_path).ok().and_then(|file| {
            BufReader::new(file)
                .lines()
                .map_while(Result::ok)
                .filter(|line| !line.trim().is_empty())
                .last()
        });
        match last {
            Some(last) => format!("{error}\n{last}\n{}", log_path.display()),
            None => format!("{error}\n{}", log_path.display()),
        }
    })
}

fn ssh_answering(address: &SocketAddr, timeout: Duration) -> bool {
    let Ok(mut stream) = TcpStream::connect_timeout(address, timeout) else {
        return false;
    };
    let mut banner = [0; 8];
    stream.set_read_timeout(Some(timeout)).is_ok()
        && stream.read_exact(&mut banner).is_ok()
        && &banner == b"SSH-2.0-"
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;

    #[test]
    fn reuses_frames_only_after_readers_finish() {
        let pixels = Arc::new(vec![7; FRAME_BYTES]);
        let shown = Arc::downgrade(&pixels);
        let mut next = frame_buffer(Some(pixels.clone()));
        next[0] = 9;
        assert_eq!(pixels[0], 7);
        let address = pixels.as_ptr();
        let reused = frame_buffer(Some(pixels));
        assert_eq!(reused.as_ptr(), address);
        assert!(shown.upgrade().is_none());
    }

    #[test]
    fn finds_brighton_beside_the_executable_with_clean_or_stale_settings() {
        let sandbox = std::env::temp_dir().join(format!("meow-brighton-runtime-{}", std::process::id()));
        let executable = sandbox.join("extracted bundle/meow");
        let bundled = executable.with_file_name("brighton");
        assert_eq!(runtime_location(&executable, None), (bundled.clone(), true));
        std::fs::create_dir(&sandbox).unwrap();
        std::fs::create_dir_all(bundled.join("bin")).unwrap();
        let stale_source = sandbox.join("old checkout");
        assert_eq!(runtime_location(&executable, Some(stale_source)), (bundled, true));
        let source = sandbox.join("source checkout");
        std::fs::create_dir(&source).unwrap();
        std::fs::File::create(source.join("Makefile")).unwrap();
        assert_eq!(runtime_location(&executable, Some(source.clone())), (source, false));
        std::fs::remove_dir_all(sandbox).unwrap();
    }

    #[test]
    fn managed_runtime_requires_a_local_release_for_this_host() {
        let data = std::env::temp_dir().join(format!("meow-brighton-cache-{}", std::process::id()));
        let dir = data.join("runtime");
        let name = format!("v2.2.0-stable-{}-{}", std::env::consts::OS, release_arch());
        fs::create_dir_all(dir.join(&name).join("bin")).unwrap();
        for invalid in ["../other", "v../2.2.0", "v2.2.0-stable-other-x64"] {
            fs::write(dir.join("current"), invalid).unwrap();
            assert!(managed_runtime(&data).is_none());
        }
        fs::write(dir.join("current"), &name).unwrap();
        assert_eq!(managed_runtime(&data), Some(dir.join(name)));
        fs::remove_dir_all(data).unwrap();
    }

    #[test]
    fn settings_select_the_checkout_and_storage() {
        let config = BrightonSettings {
            source: "/some/Brighton=checkout".into(),
            storage: "/some/Brighton storage".into(),
            ..BrightonSettings::default()
        };
        assert_eq!(configured_path(&config.source, "MEOW_BRIGHTON_ROOT").unwrap(), Path::new(&config.source));
        assert_eq!(data_dir(&config).unwrap(), Path::new(&config.storage));
        assert!(data_dir(&BrightonSettings { storage: "relative".into(), ..config }).is_err());
    }

    #[test]
    fn make_passes_the_swift_path_as_one_literal_shell_word() {
        let path = Path::new("/some/Swift tools/a'b#$(false)/swift");
        let value = swift_make_value(path).unwrap();
        let mut make = Command::new("make")
            .args(["--no-print-directory", "-f", "-"])
            .env("BRIGHTON_SWIFT", value)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn().unwrap();
        make.stdin.take().unwrap().write_all(b"all:\n\t@printf '%s' $(BRIGHTON_SWIFT)\n").unwrap();
        let result = make.wait_with_output().unwrap();
        assert!(result.status.success());
        assert_eq!(result.stdout, path.to_str().unwrap().as_bytes());
    }

    #[test]
    #[ignore = "downloads the current Brighton release from GitHub"]
    fn installs_brighton_without_starting_ios() {
        let data = std::env::temp_dir().join(format!("meow brighton download {}", std::process::id()));
        fs::create_dir(&data).unwrap();
        let config = BrightonSettings { storage: data.display().to_string(), ..Default::default() };
        let mut guest = Brighton::default();
        let ctx = egui::Context::default();
        for _ in 0..2 {
            guest.start(&ctx, &config, Task::Runtime);
            let events = guest.events.take().unwrap();
            loop {
                match events.recv_timeout(Duration::from_secs(930)).unwrap() {
                    Event::Status(_) => continue,
                    Event::Finished(result) => {
                        result.unwrap();
                        break;
                    }
                    _ => panic!("runtime installation started the guest"),
                }
            }
            guest.worker.take().unwrap().join().unwrap();
            let root = managed_runtime(&data).unwrap();
            assert!(root.join("bin").join(format!("brighton-desktop{}", std::env::consts::EXE_SUFFIX)).is_file());
            assert!(!data.join("10B500").exists());
            assert!(!data.join(IPSW).exists());
        }
        fs::remove_dir_all(data).unwrap();
    }

    #[test]
    #[ignore = "boots real firmware and needs a disposable directory in MEOW_BRIGHTON_TEST_DATA"]
    fn installs_ios_and_reaches_the_guest_terminal() {
        let data = PathBuf::from(
            std::env::var_os("MEOW_BRIGHTON_TEST_DATA").expect("test data directory"),
        );
        assert!(data.is_absolute() && data.is_dir());
        if data.join("10B500").exists() {
            assert_eq!(std::env::var("MEOW_BRIGHTON_TEST_EXISTING_DISK").as_deref(), Ok("1"),
                "existing disks must be disposable copies");
        }

        let config = BrightonSettings {
            storage: data.to_str().unwrap().to_string(),
            source: std::env::var("MEOW_BRIGHTON_ROOT").unwrap_or_default(),
            swift: std::env::var("BRIGHTON_SWIFT").unwrap_or_default(),
            ..BrightonSettings::default()
        };
        let ctx = egui::Context::default();
        let mut guest = Brighton::default();
        let offline = std::env::var_os("MEOW_BRIGHTON_TEST_IPA").map(|path| Package::open(Path::new(&path)).unwrap());
        if let Some(package) = &offline {
            assert!(package.kind == PackageKind::Ipa);
            guest.queue_package(&package.path);
            guest.advance_packages(&ctx, &config);
            assert!(guest.offline_package);
            let offline_events = guest.events.take().unwrap();
            loop {
                match offline_events.recv_timeout(Duration::from_secs(900)).expect("offline status") {
                    Event::Status(status) => eprintln!("{status}"),
                    Event::Finished(result) => {
                        result.expect("offline IPA installs successfully");
                        break;
                    }
                    _ => panic!("offline installation started iOS"),
                }
            }
            guest.worker.take().unwrap().join().unwrap();
            assert!(guest.frame.lock().unwrap().is_none());
            guest.finish_package(Ok(()));
        }

        let stopped_deb = std::env::var_os("MEOW_BRIGHTON_TEST_STOPPED_DEB").map(|path| {
            guest.queue_package(Path::new(&path));
            guest.advance_packages(&ctx, &config);
            assert!(!guest.offline_package);
            let package = guest.packages.pop_front().unwrap();
            assert!(package.kind == PackageKind::Deb);
            package
        });
        if stopped_deb.is_none() {
            guest.start(&ctx, &config, Task::Boot);
        }
        let receive = guest.events.take().unwrap();
        let worker = guest.worker.take().unwrap();
        let frame = guest.frame.clone();
        let (mut input, port, hosts) = loop {
            match receive
                .recv_timeout(Duration::from_secs(900))
                .expect("Brighton status")
            {
                Event::Status(status) => eprintln!("{status}"),
                Event::Started(input, port, hosts) => break (input, port, hosts),
                Event::SshReady | Event::SshTimedOut => {
                    unreachable!("SSH status before session start")
                }
                Event::Finished(result) => panic!("Brighton stopped during boot: {result:?}"),
            }
        };
        let got_ssh = loop {
            match receive
                .recv_timeout(Duration::from_secs(610))
                .expect("SSH status")
            {
                Event::SshReady => break true,
                Event::SshTimedOut => break false,
                Event::Finished(result) => {
                    panic!("Brighton stopped before SSH was ready: {result:?}")
                }
                Event::Status(_) | Event::Started(..) => unreachable!("duplicate start"),
            }
        };
        use std::os::unix::net::UnixStream;
        let monitor_path = data.join("mcp/control.sock");
        let probe = |request| {
            let mut socket = UnixStream::connect(&monitor_path).unwrap();
            socket.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
            socket.write_all(&[request]).unwrap();
            let mut reply = Vec::new();
            socket.read_to_end(&mut reply).unwrap();
            reply
        };
        assert_eq!(probe(b's'), port.to_le_bytes());
        let screenshot = probe(b'f');
        assert_eq!(screenshot.len(), FRAME_BYTES);
        assert!(screenshot.chunks_exact(4).all(|pixel| pixel[3] == 255));

        let visible = frame
            .lock()
            .unwrap()
            .as_ref()
            .is_some_and(|pixels| pixels.chunks_exact(4).any(|pixel| pixel[0..3] != [0, 0, 0]));
        let live_result = (|| {
            let mut packages: Vec<Package> = stopped_deb.into_iter().collect();
            for variable in ["MEOW_BRIGHTON_TEST_LIVE_IPA", "MEOW_BRIGHTON_TEST_DEB"] {
                if let Some(path) = std::env::var_os(variable) {
                    packages.push(Package::open(Path::new(&path))?);
                }
            }
            if packages.is_empty() {
                return Ok(());
            }
            let executable = std::env::var_os("MEOW_BRIGHTON_TEST_GUI")
                .ok_or("MEOW_BRIGHTON_TEST_GUI must point to the GUI executable")?;
            for package in packages {
                let phases = Mutex::new(Vec::new());
                install::install_live(&package, port, &hosts, Path::new(&executable), |phase| {
                    phases.lock().unwrap().push(phase);
                    eprintln!("{phase}");
                })?;
                assert_eq!(*phases.lock().unwrap(), ["Uploading package…", "Installing package…"]);
            }
            Ok::<_, String>(())
        })();
        let home = input.write_all(&[3, 1, 0, 0, 0, 3, 0, 0, 0, 0]);
        drop(input);
        worker.join().unwrap();
        assert!(matches!(receive.try_recv(), Ok(Event::Finished(Ok(())))));
        home.expect("Home button");
        live_result.expect("live packages install successfully");
        assert!(visible, "no visible frame");
        assert!(got_ssh, "guest did not answer SSH on port {port}");
        assert!(data.join("10B500/disk.hfs").is_file());
        assert!(!monitor_path.exists());
    }
}
