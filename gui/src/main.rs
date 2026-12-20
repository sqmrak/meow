mod about;
mod app;
mod blur;
mod brighton;
mod brighton_device;
mod cellart;
mod console;
mod diag;
mod editor;
mod gitstatus;
mod graph;
mod envvars;
mod file_dialog;
mod highlight;
mod icons;
mod keymap;
mod markdown;
mod langicons;
mod material;
mod motion;
mod inspector;
mod navigator;
mod overlay;
mod player;
mod preview;
mod project;
mod runner;
mod settings_view;
mod shot;
mod svg;
mod settings;
mod locale;
mod terminal;
mod theme;
mod tint_editor;
mod toolbar;
#[cfg(test)]
mod ui_tests;
mod welcome;
mod widgets;
mod workspace;

use std::path::PathBuf;

const USAGE: &str = "usage: meow [PROJECT [FILE[:LINE]]]
       meow [--brighton] [--project PROJECT]… [PROJECT [FILE[:LINE]]]

PROJECT is a folder or a manifest. Folders without a manifest open in the editor.
FILE opens in the primary project; --project can be repeated to open additional projects";

fn main() -> eframe::Result {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    if let Some(answered) = brighton::answer_password_prompt(&args) {
        std::process::exit(if answered { 0 } else { 1 });
    }
    if matches!(args.as_slice(), [flag] if flag == "-V" || flag == "--version") {
        println!("meow v{}", meow::VERSION);
        return Ok(());
    }
    if args.iter().any(|a| a == "-h" || a == "--help") {
        println!("{}", USAGE);
        return Ok(());
    }
    let mut additional = Vec::new();
    let mut positional = Vec::new();
    let mut open_brighton = false;
    let mut args = args.drain(..);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--brighton" => open_brighton = true,
            "--project" => {
                let Some(path) = args.next() else {
                    eprintln!("meow: --project needs a path");
                    std::process::exit(2);
                };
                additional.push(PathBuf::from(path));
            }
            "--" => {
                positional.extend(args);
                break;
            }
            _ => positional.push(arg),
        }
    }
    let args = positional;
    if args.len() > 2 {
        eprintln!("meow: too many arguments\n{}", USAGE);
        std::process::exit(2);
    }
    let start = args.first().map(PathBuf::from);
    let file = args.get(1).cloned();
    // the window and the task switcher show the app icon, the launcher entry names the same one
    let icon = meow::png::decode_png(langicons::APP_LARGE).unwrap_or_else(|e| panic!("bundled app icon: {}", e));
    let scripted = std::env::var_os("MEOW_GUI_SHOT").is_some();
    let shot_steps = std::env::var("MEOW_GUI_SHOT_STEPS").unwrap_or_default();
    let compact = scripted && shot_steps.split(',').any(|step| step == "compact");
    let options = eframe::NativeOptions {
        viewport: eframe::egui::ViewportBuilder::default()
            .with_title("meow")
            // a scripted run must not take the focus from the window the person is typing in
            .with_active(!scripted)
            .with_app_id("meow")
            .with_icon(eframe::egui::IconData { rgba: icon.px, width: icon.w as u32, height: icon.h as u32 })
            .with_inner_size(if compact { [760.0, 480.0] } else { [1280.0, 800.0] })
            .with_min_inner_size([760.0, 480.0]),
        ..Default::default()
    };
    if open_brighton && !brighton::Brighton::available() {
        eprintln!("meow: Brighton requires x86-64 or arm64 on Linux, macOS, or Windows");
        std::process::exit(2);
    }
    eframe::run_native("meow", options, Box::new(move |cc| {
        let primary = start.or_else(|| (!additional.is_empty()).then(|| additional.remove(0)));
        let mut app = app::App::new(cc, primary, file);
        let primary = if additional.is_empty() {
            None
        } else {
            app.work.project.as_ref().map(|p| p.path.clone())
        };
        if let Some(error) = &app.welcome.error {
            eprintln!("meow: {}", error);
        }
        for path in additional {
            app.open_project(&cc.egui_ctx, &path);
            if let Some(error) = &app.welcome.error {
                eprintln!("meow: {}", error);
            }
        }
        if let Some(path) = primary {
            app.open_project(&cc.egui_ctx, &path);
        }
        app.brighton.open = open_brighton;
        Ok(Box::new(app))
    }))
}
