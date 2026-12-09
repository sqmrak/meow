use eframe::egui;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll, Wake, Waker};

fn starting_directory(location: Option<&Path>) -> Option<&Path> {
    let path = location?;
    if path.is_dir() { Some(path) } else { path.parent().filter(|dir| dir.is_dir()) }
}

pub fn new(title: &str, location: Option<&Path>) -> rfd::FileDialog {
    let dialog = rfd::FileDialog::new().set_title(title);
    match starting_directory(location) {
        Some(dir) => dialog.set_directory(dir),
        None => dialog,
    }
}

pub fn native_picker(title: &str, location: Option<&Path>) -> rfd::AsyncFileDialog {
    let dialog = rfd::AsyncFileDialog::new().set_title(title);
    match starting_directory(location) {
        Some(dir) => dialog.set_directory(dir),
        None => dialog,
    }
}

struct Repaint(egui::Context);

impl Wake for Repaint {
    fn wake(self: Arc<Self>) {
        self.wake_by_ref();
    }

    fn wake_by_ref(self: &Arc<Self>) {
        self.0.request_repaint();
    }
}

pub struct Pending {
    future: Pin<Box<dyn Future<Output = Vec<PathBuf>>>>,
    waker: Waker,
}

impl Pending {
    pub fn new(ctx: &egui::Context, future: impl Future<Output = Vec<PathBuf>> + 'static) -> Self {
        Self { future: Box::pin(future), waker: Waker::from(Arc::new(Repaint(ctx.clone()))) }
    }

    pub fn poll(&mut self) -> Poll<Vec<PathBuf>> {
        self.future.as_mut().poll(&mut Context::from_waker(&self.waker))
    }
}

pub fn setting_value(path: PathBuf) -> Result<String, &'static str> {
    path.to_str()
        .filter(|value| crate::envvars::valid_value(value))
        .map(str::to_owned)
        .ok_or("Choose a UTF-8 path without line breaks.")
}

pub fn reveal(path: &Path) -> Result<(), String> {
    let directory = if path.is_dir() { Some(path) } else { path.parent() }
        .ok_or_else(|| format!("No containing folder for {}", path.display()))?;
    let directory = directory.canonicalize().map_err(|error| format!("{}: {error}", directory.display()))?;
    #[cfg(target_os = "macos")]
    let mut command = if path.is_file() {
        let path = path.canonicalize().map_err(|error| error.to_string())?;
        let mut reveal = std::process::Command::new("open");
        reveal.arg("-R").arg(path);
        reveal
    } else {
        crate::preview::opener(&directory)
    };
    #[cfg(not(target_os = "macos"))]
    let mut command = crate::preview::opener(&directory);
    let mut child = command.spawn()
        .map_err(|error| format!("Could not open {}: {error}", directory.display()))?;
    std::thread::spawn(move || {
        match child.wait() {
            Ok(status) if status.success() => {}
            Ok(status) => eprintln!("meow: file manager for {} exited with {status}", directory.display()),
            Err(error) => eprintln!("meow: file manager for {}: {error}", directory.display()),
        }
    });
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn settings_preserve_spaces_and_equals_signs_in_selected_paths() {
        assert_eq!(setting_value(PathBuf::from("SDK Folder/a=b")), Ok("SDK Folder/a=b".into()));
        assert!(setting_value(PathBuf::from("SDK
Folder")).is_err());
    }
}
