use crate::locale::{self, tr};
use crate::app::App;
use crate::envvars::{self, EnvVar};
use crate::icons::{self, Icon};
use crate::keymap::{Action, Binding, Keymap, ACTIONS};
use crate::settings::{CursorStyle, Density, Design, Mode, Settings, UiFont, FONT_SIZE, MAX_AUTOSAVE_SECS, MAX_JOBS, SCROLLBACK, UI_SCALE};
use crate::theme::Palette;
use crate::tint_editor;
use crate::widgets::{icon_button, segmented, tab_pill, toggle};
use eframe::egui::{self, vec2, Align2, CornerRadius, Event, FontId, Id, Key, RichText, ScrollArea, Sense, Ui};

#[derive(Clone, Copy, PartialEq, Eq)]
enum Cat {
    Appearance,
    Editor,
    Terminal,
    Build,
    Environment,
    Keyboard,
    General,
    Brighton,
    Fonts,
}

const CATS: &[(Cat, &str, Icon)] = &[
    (Cat::General, "General", Icon::Settings),
    (Cat::Appearance, "Appearance", Icon::Palette),
    (Cat::Editor, "Text Editing", Icon::Code),
    (Cat::Fonts, "Fonts", Icon::Draw),
    (Cat::Keyboard, "Key Bindings", Icon::Keyboard),
    (Cat::Terminal, "Terminal", Icon::Terminal),
    (Cat::Build, "Build", Icon::Build),
    (Cat::Environment, "Environment", Icon::Tree),
    (Cat::Brighton, "Brighton", Icon::Computer),
];

#[derive(Clone, Copy)]
enum Item {
    Design,
    Mode,
    ReduceMotion,
    BackdropBlur,
    Accent,
    UiScale,
    UiFont,
    Density,
    StatusBar,
    Breadcrumbs,
    FontSize,
    LineNumbers,
    CurrentLine,
    InlineIssues,
    WordWrap,
    TabSpaces,
    Autosave,
    TrimOnSave,
    FinalNewline,
    TermFont,
    TermScrollback,
    TermCursor,
    SaveBeforeBuild,
    Jobs,
    Cache,
    Verbose,
    ClearLog,
    OpenLog,
    FocusIssues,
    Env,
    Keys,
    ReopenLast,
    Language,
    BrightonSource,
    BrightonSwift,
    BrightonStorage,
    BrightonDiskSize,
    BrightonDeviceScale,
    BrightonTerminalFont,
}

struct Meta {
    item: Item,
    cat: Cat,
    title: &'static str,
    about: &'static str,
    // more words the search finds it by
    words: &'static str,
}

const fn meta(item: Item, cat: Cat, title: &'static str, about: &'static str, words: &'static str) -> Meta {
    Meta { item, cat, title, about, words }
}

const ITEMS: &[Meta] = &[
    meta(Item::Language, Cat::General, "Language", "Choose the language of the interface.", "locale translation language english russian chinese japanese русский 中文 日本語"),
    meta(Item::Design, Cat::Appearance, "Design", "Material You uses floating panes and spring motion. Xcode uses compact panes, Phosphor icons and quieter transitions.", "style look xcode material you theme"),
    meta(Item::Mode, Cat::Appearance, "Color theme", "Dark, light, or whatever the system uses.", "mode dark light system night"),
    meta(Item::Accent, Cat::Appearance, "Accent color", "The color of the selection, the build button and the active tab.", "tint hue color highlight red"),
    meta(Item::UiScale, Cat::Appearance, "Interface size", "How large the whole window is drawn. The change applies when the slider is released.", "zoom scale dpi"),
    meta(Item::UiFont, Cat::Fonts, "Interface font", "The font of the menus, the navigators and the dialogs. The code panel and the terminal keep a monospace font.", "typeface rubik"),
    meta(Item::Density, Cat::Appearance, "Density", "How much room the rows of the navigators and the controls take.", "compact spacing rows padding"),
    meta(Item::ReduceMotion, Cat::Appearance, "Reduce motion", "Show interface changes immediately.", "animation transitions accessibility"),
    meta(Item::BackdropBlur, Cat::Appearance, "Backdrop blur", "Soften the workspace behind dialogs.", "graphics transparency effects"),
    meta(Item::StatusBar, Cat::Appearance, "Status bar", "Show the bar at the bottom with the counts of issues, the scheme and the cursor position.", "footer bottom"),
    meta(Item::Breadcrumbs, Cat::Appearance, "Path above the editor", "Show the path of the open file above the code.", "breadcrumbs jump bar"),
    meta(Item::FontSize, Cat::Fonts, "Code font size", "Size of the text in the code panel, in points.", "text zoom"),
    meta(Item::LineNumbers, Cat::Editor, "Line numbers", "Show the line numbers in the gutter.", "gutter"),
    meta(Item::CurrentLine, Cat::Editor, "Highlight the current line", "Tint the line the cursor is on.", "cursor caret"),
    meta(Item::InlineIssues, Cat::Editor, "Diagnostics at the end of a line", "Show the message of a warning or an error as a banner on its line. The mark in the gutter stays.", "errors warnings banner compiler inline"),
    meta(Item::WordWrap, Cat::Editor, "Wrap long lines", "Continue a long line on the next row instead of scrolling sideways.", "word wrap soft"),
    meta(Item::TabSpaces, Cat::Editor, "Tab key", "What the tab key writes: a tab character, or a number of spaces.", "indent indentation spaces tabs width"),
    meta(Item::Autosave, Cat::Editor, "Autosave", "Write an edited file this many seconds after the last change. Off keeps files until you save them.", "auto save delay timer"),
    meta(Item::TrimOnSave, Cat::Editor, "Trim trailing whitespace on save", "Remove spaces and tabs at the end of every line when a file is written.", "whitespace cleanup"),
    meta(Item::FinalNewline, Cat::Editor, "End the file with a newline", "Add a newline at the end of a file when it is written, if it has none.", "eof final line"),
    meta(Item::TermFont, Cat::Terminal, "Terminal font size", "Size of the text in the terminal, in points.", "text zoom"),
    meta(Item::TermScrollback, Cat::Terminal, "History", "Lines a terminal keeps above the screen. It applies to terminals opened after the change.", "scrollback buffer lines"),
    meta(Item::TermCursor, Cat::Terminal, "Cursor", "The shape of the cursor in the terminal.", "caret block bar underline"),
    meta(Item::SaveBeforeBuild, Cat::Build, "Save before building", "Write every edited file to disk when a build starts, so the compiler reads what the editor shows.", "autosave files"),
    meta(Item::Jobs, Cat::Build, "Parallel jobs", "How many compile and link steps run at once. Auto uses one per processor.", "threads cpu cores parallel"),
    meta(Item::Cache, Cat::Build, "Object cache", "Take compiled objects from the shared cache of meow. A cached compile prints no warnings.", "ccache speed"),
    meta(Item::Verbose, Cat::Build, "Print every command", "Write each command line into the build log, like meow build -v.", "log output verbose"),
    meta(Item::ClearLog, Cat::Build, "Clear the log before a build", "Start the build log empty each time. Off keeps the lines of earlier builds.", "history output"),
    meta(Item::OpenLog, Cat::Build, "Show the log when a build starts", "Open the build log in the bottom panel as soon as a build runs.", "panel console output"),
    meta(Item::FocusIssues, Cat::Build, "Show the issues when a build fails", "Switch the navigator to the issue list after a build that ended with errors.", "errors navigator"),
    meta(Item::Env, Cat::Environment, "Environment variables", "Set for every build, plan and clean of this window and for terminals opened after the change. THEOS, the MEOW_ paths and the like go here. SHELL chooses the shell of new terminals. A row with no value is not applied.", "env export path theos toolchain sdk token key api agent shell"),
    meta(Item::Keys, Cat::Keyboard, "Keyboard shortcuts", "Click a shortcut and press the new keys. A shortcut needs the command key or a function key. Esc cancels.", "keybindings hotkeys bindings rebind"),
    meta(Item::BrightonDeviceScale, Cat::Brighton, "Device scale", "100% fits the device to the panel. Lower values leave more space around it.", "emulator phone size zoom display screen размер масштаб телефон"),
    meta(Item::BrightonTerminalFont, Cat::Brighton, "Emulator terminal font size", "Text size in the emulator terminal, in points.", "brighton ssh terminal font size текст шрифт терминал"),
    meta(Item::BrightonSource, Cat::Brighton, "Runtime or source folder", "Brighton package folder or Linux source checkout. Changes apply on the next launch.", "emulator root source"),
    meta(Item::BrightonSwift, Cat::Brighton, "Swift executable", "Swift executable used on the next launch.", "emulator toolchain compiler"),
    meta(Item::BrightonDiskSize, Cat::Brighton, "Disk capacity", "Applies before the next start or offline install. Brighton keeps a backup when resizing.", "emulator disk size capacity gib"),
    meta(Item::BrightonStorage, Cat::Brighton, "Storage directory", "Absolute path for the guest disk, firmware and log. Choosing another folder opens a separate disk.", "emulator data disk ipsw"),
    meta(Item::ReopenLast, Cat::General, "Reopen the last project", "When no project is given on the command line, open the one used last.", "startup recent restore"),
];

fn matches(m: &Meta, query: &str) -> bool {
    let hay = format!("{} {} {} {} {}", tr(m.title), tr(m.about), m.title, m.about, m.words).to_lowercase();
    query.to_lowercase().split_whitespace().all(|w| hay.contains(w))
}

// the lists and the state that live next to the settings and are edited with them
struct Extra<'a> {
    env: &'a mut Vec<EnvVar>,
    inherited: &'a dyn Fn(&str) -> Option<String>,
    keys: &'a mut Keymap,
    recording: &'a mut Option<Action>,
    message: &'a Option<String>,
}

fn capitalized(word: &str) -> String {
    let mut c = word.chars();
    c.next().map_or(String::new(), |f| f.to_uppercase().collect::<String>() + c.as_str())
}

// a choice among words kept in the file
fn choose<T: Copy + PartialEq>(ui: &mut Ui, current: &mut T, all: &[T], label: impl Fn(T) -> String) -> bool {
    let before = *current;
    let labels: Vec<String> = all.iter().map(|v| label(*v)).collect();
    let refs: Vec<&str> = labels.iter().map(String::as_str).collect();
    let mut i = all.iter().position(|v| *v == before).unwrap_or(0);
    ui.horizontal(|ui| segmented(ui, &mut i, &refs));
    *current = all[i];
    *current != before
}

// the control of one setting, true when it changed
fn control(ui: &mut Ui, item: Item, s: &mut Settings, hex: &mut String, x: &mut Extra) -> bool {
    match item {
        Item::Language => locale::picker(ui, &mut s.locale),
        Item::Design => choose(ui, &mut s.appearance.design, Design::ALL, |d| match d {
            Design::Material => "Material You".to_string(),
            Design::Xcode => "Xcode".to_string(),
        }),
        Item::Mode => choose(ui, &mut s.appearance.mode, &[Mode::System, Mode::Dark, Mode::Light], |m| tr(match m { Mode::System => "System", Mode::Dark => "Dark", Mode::Light => "Light" }).to_string()),
        Item::ReduceMotion => toggle(ui, &mut s.appearance.reduce_motion).changed(),
        Item::BackdropBlur => toggle(ui, &mut s.appearance.backdrop_blur).changed(),
        Item::Accent => {
            ui.scope(|ui| {
                ui.set_max_width(380.0);
                tint_editor::show(ui, &mut s.appearance, hex)
            })
            .inner
        }
        Item::UiScale => {
            // the value is held while the slider is dragged and applied on release, a window that
            // resizes under the pointer cannot be dragged
            let id = Id::unique("meow-ui-scale");
            let mut v = ui.data(|d| d.get_temp::<f32>(id)).unwrap_or(s.ui_scale);
            let slider = egui::Slider::new(&mut v, UI_SCALE.0..=UI_SCALE.1)
                .step_by(0.05)
                .custom_formatter(|n, _| format!("{:.0}%", n * 100.0))
                .custom_parser(|t| t.trim().trim_end_matches('%').parse::<f64>().ok().map(|p| p / 100.0));
            let r = crate::widgets::settings_slider(ui, slider);
            if r.dragged() {
                ui.data_mut(|d| d.insert_temp(id, v));
                false
            } else {
                ui.data_mut(|d| d.remove::<f32>(id));
                let commit = (r.drag_stopped() || r.changed()) && (v - s.ui_scale).abs() > f32::EPSILON;
                if commit {
                    s.ui_scale = v;
                }
                commit
            }
        }
        Item::UiFont => choose(ui, &mut s.ui_font, UiFont::ALL, |f| match f { UiFont::Rubik => "Rubik", UiFont::System => tr("System font") }.to_string()),
        Item::Density => choose(ui, &mut s.density, Density::ALL, |d| tr(&capitalized(d.word())).to_string()),
        Item::StatusBar => toggle(ui, &mut s.show_status_bar).changed(),
        Item::Breadcrumbs => toggle(ui, &mut s.show_breadcrumbs).changed(),
        Item::FontSize => {
            let before = s.font_size;
            crate::widgets::settings_slider(ui, egui::Slider::new(&mut s.font_size, FONT_SIZE.0..=FONT_SIZE.1).step_by(0.5).suffix(" pt"));
            s.font_size != before
        }
        Item::LineNumbers => toggle(ui, &mut s.line_numbers).changed(),
        Item::CurrentLine => toggle(ui, &mut s.current_line).changed(),
        Item::InlineIssues => toggle(ui, &mut s.inline_issues).changed(),
        Item::WordWrap => toggle(ui, &mut s.word_wrap).changed(),
        Item::TabSpaces => {
            let before = s.tab_spaces;
            let modes: [u8; 4] = [0, 2, 4, 8];
            let labels = [tr("Tab character"), tr("2 spaces"), tr("4 spaces"), tr("8 spaces")];
            // a value from the file that is not on the list has no button lit until one is chosen
            let mut pick = modes.iter().position(|m| *m == before);
            ui.horizontal(|ui| {
                for (i, label) in labels.iter().enumerate() {
                    if tab_pill(ui, label, pick == Some(i)).clicked() {
                        pick = Some(i);
                    }
                }
            });
            if let Some(i) = pick {
                s.tab_spaces = modes[i];
            }
            s.tab_spaces != before
        }
        Item::Autosave => {
            let before = s.autosave_secs;
            ui.add(
                egui::DragValue::new(&mut s.autosave_secs)
                    .range(0..=MAX_AUTOSAVE_SECS)
                    .custom_formatter(|n, _| if n == 0.0 { tr("off").to_string() } else { format!("{} s", n as u32) })
                    .custom_parser(|t| {
                        let t = t.trim();
                        if t.eq_ignore_ascii_case("off") || t == tr("off") {
                            Some(0.0)
                        } else {
                            t.trim_end_matches('s').trim().parse::<f64>().ok()
                        }
                    }),
            );
            s.autosave_secs != before
        }
        Item::TrimOnSave => toggle(ui, &mut s.trim_on_save).changed(),
        Item::FinalNewline => toggle(ui, &mut s.final_newline).changed(),
        Item::TermFont => {
            let before = s.term_font_size;
            crate::widgets::settings_slider(ui, egui::Slider::new(&mut s.term_font_size, FONT_SIZE.0..=FONT_SIZE.1).step_by(0.5).suffix(" pt"));
            s.term_font_size != before
        }
        Item::TermScrollback => {
            let before = s.term_scrollback;
            ui.add(egui::DragValue::new(&mut s.term_scrollback).range(SCROLLBACK.0..=SCROLLBACK.1).speed(100.0).suffix(" lines"));
            s.term_scrollback != before
        }
        Item::TermCursor => choose(ui, &mut s.term_cursor, CursorStyle::ALL, |c| tr(&capitalized(c.word())).to_string()),
        Item::SaveBeforeBuild => toggle(ui, &mut s.save_before_build).changed(),
        Item::Jobs => {
            let before = s.jobs;
            ui.add(
                egui::DragValue::new(&mut s.jobs)
                    .range(0..=MAX_JOBS)
                    .custom_formatter(|n, _| if n == 0.0 { tr("auto").to_string() } else { format!("{}", n as u32) })
                    .custom_parser(|t| {
                        let t = t.trim();
                        if t.eq_ignore_ascii_case("auto") || t == tr("auto") {
                            Some(0.0)
                        } else {
                            t.parse::<f64>().ok()
                        }
                    }),
            );
            s.jobs != before
        }
        Item::Cache => toggle(ui, &mut s.cache).changed(),
        Item::Verbose => toggle(ui, &mut s.verbose).changed(),
        Item::ClearLog => toggle(ui, &mut s.clear_log_on_build).changed(),
        Item::OpenLog => toggle(ui, &mut s.open_log_on_build).changed(),
        Item::FocusIssues => toggle(ui, &mut s.focus_issues_on_failure).changed(),
        Item::Env => env_editor(ui, x.env, x.inherited),
        Item::Keys => keys_editor(ui, x.keys, x.recording, x.message),
        Item::BrightonSource => path_picker(ui, &mut s.brighton.source, "Automatic", "Choose Brighton Checkout", true),
        Item::BrightonSwift => path_picker(ui, &mut s.brighton.swift, "Automatic", "Choose Swift Executable", false),
        Item::BrightonTerminalFont => {
            let mut size = s.brighton_terminal_font_size();
            let slider = egui::Slider::new(&mut size, FONT_SIZE.0..=FONT_SIZE.1).step_by(0.5).suffix(" pt");
            let changed = crate::widgets::settings_slider(ui, slider).changed();
            if changed {
                s.brighton.terminal_font_size = Some(size);
            }
            changed
        }
        Item::BrightonDeviceScale => {
            crate::widgets::settings_slider(ui, egui::Slider::new(&mut s.brighton.device_scale, crate::settings::BRIGHTON_DEVICE_SCALE).suffix("%")).changed()
        }
        Item::BrightonDiskSize => {
            crate::widgets::settings_slider(ui, egui::Slider::new(&mut s.brighton.disk_gib, crate::settings::BRIGHTON_DISK_GIB).suffix(" GiB")).changed()
        }
        Item::BrightonStorage => path_picker(ui, &mut s.brighton.storage, "Default user data directory", "Choose Brighton Storage", true),
        Item::ReopenLast => toggle(ui, &mut s.reopen_last).changed(),
    }
}

fn settings_field<'a>(ui: &Ui, value: &'a mut String) -> egui::TextEdit<'a> {
    let p = Palette::of(ui);
    let field = egui::TextEdit::singleline(value);
    if p.xcode {
        field.frame(egui::Frame::new().fill(p.field)
            .stroke(egui::Stroke::new(1.0, p.faint.gamma_multiply(0.55)))
            .corner_radius(5).inner_margin(egui::Margin::symmetric(8, 5)))
    } else {
        field
    }
}

fn path_picker(ui: &mut Ui, value: &mut String, fallback: &str, title: &str, folder: bool) -> bool {
    let mut changed = false;
    ui.horizontal(|ui| {
        if ui.button(tr("Browse…")).clicked() {
            let path = std::path::Path::new(value);
            let dialog = crate::file_dialog::new(tr(title), Some(path)).set_can_create_directories(folder);
            let picked = if folder { dialog.pick_folder() } else { dialog.pick_file() };
            if let Some(path) = picked {
                let error = match crate::file_dialog::setting_value(path) {
                    Ok(path) => {
                        changed = path != *value;
                        *value = path;
                        None
                    }
                    Err(error) => Some(error),
                };
                ui.data_mut(|data| data.insert_temp(egui::Id::unique(title), error));
            }
        }
        if !value.is_empty() && ui.button(tr("Reset")).clicked() {
            value.clear();
            changed = true;
            ui.data_mut(|data| data.remove::<Option<&'static str>>(egui::Id::unique(title)));
        }
        let display = if value.is_empty() { tr(fallback) } else { value.as_str() };
        ui.add(egui::Label::new(display).truncate()).on_hover_text(display);
    });
    if let Some(error) = ui.data(|data| data.get_temp::<Option<&'static str>>(egui::Id::unique(title))).flatten() {
        ui.colored_label(Palette::of(ui).error, error);
    }
    changed
}

// the shortcuts: a row for each action, the binding is a button that records the next keys
fn keys_editor(ui: &mut Ui, keys: &mut Keymap, recording: &mut Option<Action>, message: &Option<String>) -> bool {
    let p = Palette::of(ui);
    let before = keys.clone();
    for action in ACTIONS {
        ui.horizontal(|ui| {
            ui.spacing_mut().item_spacing.x = 10.0;
            ui.add_sized(vec2(280.0, 24.0), egui::Label::new(RichText::new(tr(action.title())).size(13.0)));
            let on = *recording == Some(action);
            let text = if on { tr("Press the new keys").to_string() } else { keys.label(action) };
            let button = egui::Button::new(RichText::new(text).size(12.5).monospace().color(if on { p.on_accent } else { p.text }))
                .fill(if on { p.accent } else { p.field })
                .min_size(vec2(170.0, 24.0))
                .corner_radius(CornerRadius::same(8));
            if ui.add(button).clicked() {
                *recording = if on { None } else { Some(action) };
            }
            if !keys.is_default(action) {
                if icon_button(ui, Icon::Close, &format!("{} {}", tr("Back to"), action.default_binding().label()), false, true).clicked() {
                    keys.reset(action);
                }
            } else {
                ui.add_space(32.0);
            }
        });
    }
    if let Some(m) = message {
        ui.add_space(4.0);
        ui.label(RichText::new(m).size(12.0).color(p.error));
    }
    ui.add_space(8.0);
    if ui.add_enabled(!keys.is_empty(), egui::Button::new(tr("Restore the default shortcuts"))).clicked() {
        keys.reset_all();
    }
    ui.add_space(10.0);
    ui.label(RichText::new(tr("Fixed")).size(11.0).strong().color(p.faint));
    for (what, keys_text) in [
        (tr("Close a dialog or cancel a recording"), "Esc".to_string()),
        (tr("Copy the selection in the terminal"), if cfg!(target_os = "macos") { "\u{21e7}\u{2318}C".to_string() } else { "Ctrl+Shift+C".to_string() }),
        (tr("Paste into the terminal"), Binding { command: true, shift: false, alt: false, key: Key::V }.label()),
        (tr("Scroll the terminal history"), tr("Mouse wheel").to_string()),
    ] {
        ui.horizontal(|ui| {
            ui.add_sized(vec2(280.0, 20.0), egui::Label::new(RichText::new(what).size(12.5).color(p.dim)));
            ui.label(RichText::new(keys_text).size(12.0).monospace().color(p.dim));
        });
    }
    *keys != before
}

// the list of variables: switch, name, value, delete. true when the list changed
fn env_editor(ui: &mut Ui, vars: &mut Vec<EnvVar>, inherited: &dyn Fn(&str) -> Option<String>) -> bool {
    let p = Palette::of(ui);
    let before = vars.clone();
    let mut remove: Option<usize> = None;
    let names: Vec<String> = vars.iter().map(|v| v.name.clone()).collect();
    for (i, v) in vars.iter_mut().enumerate() {
        let path_error_id = ui.scope_id().with(("env-path-error", i, &v.name));
        ui.horizontal_wrapped(|ui| {
            let name_width = (ui.available_width() * 0.32).clamp(72.0, 190.0);
            ui.spacing_mut().item_spacing.x = 8.0;
            ui.checkbox(&mut v.enabled, "").on_hover_text(tr("Apply this variable"));
            let bad_name = !v.name.is_empty() && !envvars::valid_name(&v.name);
            let name = egui::TextEdit::singleline(&mut v.name).font(egui::TextStyle::Monospace).hint_text("NAME").desired_width(name_width).text_color(if bad_name { p.error } else { p.text });
            ui.add(name);
            ui.label(RichText::new("=").color(p.faint));
            let secret = envvars::is_secret(&v.name);
            let reveal_id = Id::unique(("meow-env-reveal", i));
            let shown = ui.data(|d| d.get_temp::<bool>(reveal_id)).unwrap_or(false);
            let hint = inherited(&v.name).filter(|_| !secret).map(|h| format!("{}: {}", tr("inherited"), h)).unwrap_or_default();
            let controls = if secret { 120.0 } else { 76.0 };
            let room = (ui.available_width() - controls).max(72.0);
            let value = egui::TextEdit::singleline(&mut v.value).font(egui::TextStyle::Monospace).hint_text(hint).password(secret && !shown).desired_width(room);
            if ui.add(value).changed() {
                ui.data_mut(|data| data.remove::<Option<&'static str>>(path_error_id));
            }
            let browse = icon_button(ui, Icon::FolderOpen, tr("Choose a file or folder"), false, true);
            egui::Popup::menu(&browse).show(|ui| {
                let file = ui.button(tr("Choose File…")).clicked();
                let folder = ui.button(tr("Choose Folder…")).clicked();
                if file || folder {
                    ui.close();
                    let title = if file { tr("Choose File") } else { tr("Choose Folder") };
                    let location = (!secret).then(|| std::path::Path::new(&v.value));
                    let dialog = crate::file_dialog::new(title, location);
                    let path = if file { dialog.pick_file() } else { dialog.pick_folder() };
                    if let Some(path) = path {
                        let error = match crate::file_dialog::setting_value(path) {
                            Ok(value) => { v.value = value; None }
                            Err(error) => Some(error),
                        };
                        ui.data_mut(|data| data.insert_temp(path_error_id, error));
                    }
                }
            });
            if secret {
                let eye = if shown { tr("Hide") } else { tr("Show") };
                if ui.small_button(eye).clicked() {
                    ui.data_mut(|d| d.insert_temp(reveal_id, !shown));
                }
            }
            if icon_button(ui, Icon::Close, tr("Remove"), false, true).clicked() {
                remove = Some(i);
            }
        });
        if let Some(error) = ui.data(|data| data.get_temp::<Option<&'static str>>(path_error_id)).flatten() {
            ui.colored_label(p.error, error);
        }
        let later_same = names.iter().skip(i + 1).any(|n| *n == v.name) && !v.name.is_empty();
        if !v.name.is_empty() && !envvars::valid_name(&v.name) {
            ui.label(RichText::new(tr("a name is letters, digits and underscores and does not start with a digit")).size(11.5).color(p.error));
        } else if !envvars::valid_value(&v.value) {
            ui.label(RichText::new(tr("a value is one line")).size(11.5).color(p.error));
        } else if later_same {
            ui.label(RichText::new(tr("a later row with this name wins")).size(11.5).color(p.warning));
        }
    }
    if let Some(i) = remove {
        vars.remove(i);
    }
    ui.add_space(6.0);
    ui.horizontal(|ui| {
        if ui.button(tr("Add variable")).clicked() {
            vars.push(EnvVar { name: String::new(), value: String::new(), enabled: true });
        }
        let present: Vec<String> = vars.iter().map(|v| v.name.clone()).collect();
        egui::ComboBox::from_id_salt("meow-env-known").selected_text(tr("Add a known variable")).width(200.0).show_ui(ui, |ui| {
            for name in envvars::KNOWN.iter().filter(|n| !present.iter().any(|p| p == *n)) {
                if ui.selectable_label(false, *name).clicked() {
                    vars.push(EnvVar { name: name.to_string(), value: String::new(), enabled: true });
                }
            }
        });
    });
    *vars != before
}

impl App {
    // the keys of this frame become the binding being recorded, and no other widget sees them
    fn capture_binding(&mut self, ctx: &egui::Context) {
        let Some(action) = self.recording else { return };
        let events = ctx.input(|i| i.events.clone());
        for e in events {
            let Event::Key { key, pressed: true, modifiers, .. } = e else { continue };
            ctx.input_mut(|i| i.events.retain(|e| !matches!(e, Event::Key { .. } | Event::Text(_))));
            if key == Key::Escape && !(modifiers.command || modifiers.shift || modifiers.alt) {
                self.recording = None;
                self.key_message = None;
                return;
            }
            let mut map = self.keymap.clone();
            match map.set(action, Binding { command: modifiers.command, shift: modifiers.shift, alt: modifiers.alt, key }) {
                Ok(()) => {
                    self.set_keymap(map);
                    self.recording = None;
                    self.key_message = None;
                }
                Err(m) => self.key_message = Some(m),
            }
            return;
        }
    }

    // the settings dialog: categories, a search box, and every change applied and saved as it is made
    pub fn settings_dialog(&mut self, ctx: &egui::Context) {
        if !self.show_settings {
            return;
        }
        let was_recording = self.recording.is_some();
        self.capture_binding(ctx);
        let screen = ctx.content_rect();
        let size = vec2((screen.width() - 80.0).clamp(360.0, 960.0), (screen.height() - 80.0).clamp(240.0, 680.0));
        let mut edited = self.settings.clone();
        let mut env_edit = self.env_vars.clone();
        let mut keys_edit = self.keymap.clone();
        let mut recording = self.recording;
        let message = self.key_message.clone();
        let applied = &self.env_applied;
        let inherited = |name: &str| applied.inherited(name, &envvars::Process);
        let mut hex = std::mem::take(&mut self.hex_input);
        let mut tab = self.settings_tab;
        let mut query = std::mem::take(&mut self.settings_query);
        let mut close = false;
        let mut restore = false;
        let path = crate::settings::file().map(|f| f.display().to_string()).unwrap_or_default();

        let modal = crate::overlay::show(ctx, Id::unique("meow-settings"), 20, |ui| {
            let p = Palette::of(ui);
            ui.set_width(size.x);
            ui.set_height(size.y);
            ui.horizontal(|ui| {
                let title = if p.xcode && query.trim().is_empty() { CATS.get(tab).map_or("Settings", |cat| cat.1) } else { "Settings" };
                ui.label(RichText::new(tr(title)).size(if p.xcode { 16.0 } else { 18.0 }).strong());
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if icon_button(ui, Icon::Close, tr("Close (Esc)"), false, true).clicked() {
                        close = true;
                    }
                    ui.add_space(6.0);
                    ui.add(settings_field(ui, &mut query).hint_text(tr("Search settings")).desired_width((size.x * 0.4).min(220.0)));
                });
            });
            ui.add_space(6.0);
            ui.separator();
            let body_h = size.y - 96.0;
            ui.horizontal_top(|ui| {
                // the row above lays out left to right, the categories stack top to bottom
                ui.allocate_ui_with_layout(vec2(if p.xcode { 148.0 } else { 184.0 }, body_h), egui::Layout::top_down(egui::Align::Min), |ui| {
                    egui::ScrollArea::vertical().id_salt("settings-categories").auto_shrink(false).max_height(body_h).show(ui, |ui| {
                        ui.add_space(6.0);
                        for (i, (cat, name, icon)) in CATS.iter().enumerate() {
                            let found = ITEMS.iter().filter(|m| m.cat == *cat && matches(m, &query)).count();
                            let (rect, resp) = ui.allocate_exact_size(vec2(ui.available_width(), if p.xcode { 27.0 } else { 34.0 }), Sense::click());
                            let on = query.trim().is_empty() && tab == i;
                            if on {
                                ui.painter().rect_filled(rect, CornerRadius::same(if p.xcode { 5 } else { 9 }), if p.xcode { p.accent } else { p.accent_soft });
                            } else if resp.hovered() {
                                ui.painter().rect_filled(rect, CornerRadius::same(9), p.hover);
                            }
                            icons::paint(ui.painter(), *icon, egui::Rect::from_center_size(egui::pos2(rect.left() + 20.0, rect.center().y), vec2(18.0, 18.0)), if on && p.xcode { p.on_accent } else if on { p.accent } else { p.dim });
                            let dimmed = !query.trim().is_empty() && found == 0;
                            ui.painter().text(egui::pos2(rect.left() + 38.0, rect.center().y), Align2::LEFT_CENTER, tr(name), FontId::proportional(13.0), if on && p.xcode { p.on_accent } else if dimmed { p.faint } else { p.text });
                            if !query.trim().is_empty() && found > 0 {
                                ui.painter().text(egui::pos2(rect.right() - 12.0, rect.center().y), Align2::RIGHT_CENTER, found.to_string(), FontId::proportional(11.5), p.accent);
                            }
                            if resp.clicked() {
                                tab = i;
                                query.clear();
                            }
                        }
                    });
                });
                ui.separator();
                ui.vertical(|ui| {
                    if p.xcode {
                        let scroll = &mut ui.spacing_mut().scroll;
                        scroll.floating = true;
                        scroll.floating_width = 5.0;
                        scroll.floating_allocated_width = 7.0;
                        scroll.bar_width = 7.0;
                        scroll.dormant_handle_opacity = 0.30;
                        scroll.active_handle_opacity = 0.45;
                        scroll.interact_handle_opacity = 0.75;
                        scroll.dormant_background_opacity = 0.0;
                        scroll.active_background_opacity = 0.0;
                    }
                    ScrollArea::vertical().id_salt(("meow-settings-body", tab, !query.trim().is_empty())).auto_shrink(false).max_height(body_h).show(ui, |ui| {
                        ui.set_width(ui.available_width());
                        let searching = !query.trim().is_empty();
                        let mut any = false;
                        let mut extra = Extra { env: &mut env_edit, inherited: &inherited, keys: &mut keys_edit, recording: &mut recording, message: &message };
                        for (i, (cat, name, _)) in CATS.iter().enumerate() {
                            if !searching && tab != i {
                                continue;
                            }
                            let shown: Vec<&Meta> = ITEMS.iter().filter(|m| m.cat == *cat && (!searching || matches(m, &query))).collect();
                            if shown.is_empty() {
                                continue;
                            }
                            any = true;
                            ui.add_space(8.0);
                            if searching || !p.xcode {
                                ui.label(RichText::new(tr(name)).size(15.0).strong());
                            }
                            for m in shown {
                                let wide = matches!(m.item, Item::Language | Item::Accent | Item::Env | Item::Keys | Item::TabSpaces | Item::BrightonSource | Item::BrightonSwift | Item::BrightonStorage);
                                if p.xcode && !wide && ui.available_width() >= 410.0 {
                                    ui.add_space(4.0);
                                    ui.horizontal_top(|ui| {
                                        let label_width = ui.available_width() * 0.43;
                                        ui.allocate_ui_with_layout(vec2(label_width, 24.0), egui::Layout::top_down(egui::Align::Min), |ui| {
                                            ui.set_max_width(label_width);
                                            ui.label(RichText::new(tr(m.title)).size(13.0)).on_hover_text(tr(m.about));
                                        });
                                        control(ui, m.item, &mut edited, &mut hex, &mut extra);
                                    });
                                } else {
                                    ui.add_space(if p.xcode { 6.0 } else { 12.0 });
                                    ui.label(RichText::new(tr(m.title)).size(13.5).strong());
                                    ui.label(RichText::new(tr(m.about)).size(12.0).color(p.dim));
                                    ui.add_space(6.0);
                                    control(ui, m.item, &mut edited, &mut hex, &mut extra);
                                }
                                ui.add_space(if p.xcode { 4.0 } else { 8.0 });
                                ui.separator();
                            }
                        }
                        if !any {
                            ui.add_space(40.0);
                            ui.vertical_centered(|ui| ui.label(RichText::new(tr("No settings match the search")).color(p.faint)));
                        }
                        ui.add_space(24.0);
                    });
                });
            });
            ui.add_space(4.0);
            ui.separator();
            ui.horizontal(|ui| {
                if ui.button(tr("Restore defaults")).clicked() {
                    restore = true;
                }
                ui.add(egui::Label::new(RichText::new(format!("{}: {}", tr("Saved in"), path)).size(11.5).color(p.faint)).truncate());
            });
        });
        // Esc that cancelled a recording must not close the dialog as well
        if (modal.should_close() && !was_recording) || close {
            self.show_settings = false;
        }
        if restore {
            edited = Settings::default();
            hex = crate::settings::hex_of(edited.appearance.hue, edited.appearance.saturation, edited.appearance.brightness);
            keys_edit.reset_all();
        }
        self.hex_input = hex;
        if env_edit != self.env_vars {
            self.set_env(env_edit);
        }
        if keys_edit != self.keymap {
            self.set_keymap(keys_edit);
        }
        self.recording = recording;
        if self.recording.is_none() && !was_recording {
            self.key_message = None;
        }
        self.settings_tab = tab;
        self.settings_query = query;
        if edited != self.settings {
            self.apply_settings(ctx, edited);
        }
    }
}
