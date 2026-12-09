use crate::app::{App, NavTab};
use eframe::egui;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

// time for the window manager to give the window its size before the frame is taken
const SETTLE: Duration = Duration::from_millis(3000);

pub struct Shot {
    path: PathBuf,
    steps: Vec<String>,
    frames: u32,
    built: bool,
    settled: u32,
    asked: bool,
    term_started: bool,
    term_sent: bool,
    saved: Arc<AtomicBool>,
    began: Instant,
}

impl Shot {
    pub fn from_env() -> Option<Shot> {
        let path = PathBuf::from(std::env::var_os("MEOW_GUI_SHOT")?);
        let steps = std::env::var("MEOW_GUI_SHOT_STEPS").unwrap_or_default().split(',').filter(|s| !s.is_empty()).map(String::from).collect();
        Some(Shot { path, steps, frames: 0, built: false, settled: 0, asked: false, term_started: false, term_sent: false, saved: Arc::new(AtomicBool::new(false)), began: Instant::now() })
    }

    fn has(&self, step: &str) -> bool {
        self.steps.iter().any(|s| s == step)
    }
}

impl App {
    pub fn drive_shot(&mut self, ctx: &egui::Context) {
        let Some(mut shot) = self.shot.take() else { return };
        ctx.request_repaint();
        shot.frames += 1;
        if shot.saved.load(Ordering::SeqCst) {
            ctx.send_viewport_cmd(egui::ViewportCommand::Close);
            self.shot = Some(shot);
            return;
        }
        let project_ready = self.work.project.is_some()
            && (!self.has_manifest()
                || (!self.work.plan.loading && (self.work.plan.view.is_some() || self.work.plan.error.is_some())));
        let ready = shot.has("welcome") || self.brighton.open || project_ready;
        let build = shot.has("build") && self.has_manifest();
        if !ready || shot.frames < 8 {
            self.shot = Some(shot);
            return;
        }
        if build && !shot.built {
            shot.built = true;
            self.start_build(ctx);
            self.shot = Some(shot);
            return;
        }
        if self.work.build.running || (build && self.work.build.result.is_none()) || self.work.plan.loading {
            self.shot = Some(shot);
            return;
        }
        if shot.has("plan") {
            self.work.nav_tab = NavTab::Plan;
        }
        if shot.has("issues") {
            self.work.nav_tab = NavTab::Issues;
        }
        if shot.has("terminal") {
            if self.work.terminals.is_empty() && !shot.term_started {
                shot.term_started = true;
                self.new_terminal(ctx);
            }
            // a command with colors and a variable of the settings, once the shell has had time to start
            if !shot.term_sent && shot.began.elapsed() > Duration::from_millis(1500) {
                if let Some(t) = self.work.terminals.first_mut() {
                    t.send(b"echo \"variable from the settings: $MEOW_DEMO_VAR\"; printf '\\033[31mred \\033[32mgreen \\033[34mblue\\033[0m\\n'; ls\r");
                    shot.term_sent = true;
                }
            }
            if !shot.term_sent {
                self.shot = Some(shot);
                return;
            }
        }
        if shot.has("markdown") {
            if let Some(md) = self.work.docs.get_mut(self.work.active).and_then(|d| d.md.as_mut()) {
                md.on = true;
                // the page gets the room of the window
                self.work.show_console = false;
                self.work.show_nav = false;
                self.work.show_inspector = false;
            }
        }
        for (step, tab) in [("settings", 1), ("settings-editor", 2), ("settings-fonts", 3), ("settings-keys", 4), ("settings-terminal", 5), ("settings-build", 6), ("settings-env", 7), ("settings-general", 0), ("settings-brighton", 8)] {
            if shot.has(step) {
                self.show_settings = true;
                self.settings_tab = tab;
            }
        }
        shot.settled += 1;
        if shot.settled > 20 && shot.began.elapsed() > SETTLE && !shot.asked {
            shot.asked = true;
            let path = shot.path.clone();
            let saved = shot.saved.clone();
            let callback = egui::ScreenshotCallback::new(move |img| {
                let px: Vec<u8> = img.pixels.iter().flat_map(|c| c.to_array()).collect();
                let frame = meow::image::Image { w: img.size[0], h: img.size[1], px };
                match meow::png::encode_png(&frame).and_then(|b| std::fs::write(&path, b).map_err(|e| e.to_string())) {
                    Ok(()) => eprintln!("meow: wrote {}", path.display()),
                    Err(e) => eprintln!("meow: screenshot: {}", e),
                }
                saved.store(true, Ordering::SeqCst);
            });
            ctx.send_viewport_cmd(egui::ViewportCommand::Screenshot(callback));
        }
        self.shot = Some(shot);
    }
}
