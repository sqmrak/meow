// frames of the whole window run without a screen: the layout, the dialog, the editor and the terminal are
// drawn at several sizes and fed key events, so a crash or a wrong mapping shows up here and not on a desktop
use crate::app::{App, BottomTab, NavTab, StateFiles};
use crate::diag::{Issue, Severity};
use crate::editor::{self, Doc};
use crate::keymap::Action;
use crate::settings::{CursorStyle, Density, Settings, UiFont};
use eframe::egui::{self, vec2, Event, Id, Key, Modifiers, Pos2, RawInput, Rect};
use std::path::{Path, PathBuf};
use std::sync::Once;
use std::time::{Duration, Instant};

static ISOLATE: Once = Once::new();

// the recent list is one file for the whole run, opening a project writes it
fn isolate() {
    ISOLATE.call_once(|| {
        let d = std::env::temp_dir().join(format!("meow-ui-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        std::env::set_var("MEOW_GUI_RECENT", d.join("recent"));
    });
}

struct World {
    dir: PathBuf,
    ctx: egui::Context,
    app: App,
}

impl Drop for World {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn world(tag: &str) -> World {
    isolate();
    let dir = std::env::temp_dir().join(format!("meow-ui-{}-{}", std::process::id(), tag));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(dir.join("src")).unwrap();
    std::fs::write(dir.join("meow.toml"), "default = [\"t\"]\n[slice.host]\ncc = \"cc\"\n[target.t]\nslices = [\"host\"]\noutput = \"build/t\"\n[[target.t.src]]\nfiles = [\"src/*.c\"]\n").unwrap();
    std::fs::write(dir.join("src/main.c"), "int main(void) {\n    return 0;\n}\n").unwrap();
    let ctx = egui::Context::default();
    let files = StateFiles { settings: Some(dir.join("settings")), env: Some(dir.join("env")), keys: Some(dir.join("keys")) };
    let app = App::build(&ctx, Some(dir.clone()), None, files);
    World { dir, ctx, app }
}

#[test]
fn a_folder_without_a_manifest_opens_and_keeps_its_editor_state() {
    let mut w = world("folder");
    let manifest = w.dir.join("meow.toml");
    let folder = w.dir.join("plain");
    std::fs::create_dir(&folder).unwrap();
    let doc = folder.join("notes.txt");
    std::fs::write(&doc, "initial text").unwrap();
    let other_manifest = w.dir.join("configured.toml");
    std::fs::rename(manifest, &other_manifest).unwrap();

    let files = StateFiles { settings: None, env: None, keys: None };
    w.app = App::build(&w.ctx, Some(folder.clone()), Some("notes.txt".into()), files);
    frame(&mut w, (960.0, 680.0), Vec::new());
    assert_eq!(w.app.work.project.as_ref().unwrap().root, folder.canonicalize().unwrap());
    assert!(w.app.welcome.error.is_none());
    assert!(w.app.work.plan.error.is_none());
    assert!(!w.app.work.plan.loading);
    assert!(!w.app.has_manifest());
    assert_eq!(w.app.work.docs[0].text, "initial text");
    w.app.work.docs[0].text = "unsaved text".into();
    w.app.work.docs[0].dirty = true;
    w.app.start_build(&w.ctx);
    w.app.clean(&w.ctx);
    assert!(!w.app.work.build.running);
    assert!(w.app.work.docs[0].dirty);

    w.app.open_project(&w.ctx, &other_manifest);
    assert!(w.app.has_manifest());
    assert_eq!(w.app.work.scheme.name.as_deref(), Some("t"));
    w.app.open_project(&w.ctx, &folder);
    assert_eq!(w.app.projects().count(), 2);
    assert_eq!(w.app.work.docs[0].text, "unsaved text");
    assert!(w.app.work.docs[0].dirty);
}

#[test]
fn the_inspector_finds_versioned_package_artifacts() {
    use crate::project::{Kind, Project};

    let w = world("versioned-packages");
    std::fs::write(w.dir.join("control"), "Version: 3.4.0-stable\n").unwrap();
    let manifest = w.dir.join("meow.toml");
    let mut config = std::fs::read_to_string(&manifest).unwrap();
    config.push_str(r#"
[vars]
OUT = "${root}/build"

[deb.release]
output = "${OUT}/${deb}-v${field:control:Version}.deb"
control = "control"

[ipa.app]
output = "build/${ipa}-v${field:control:Version}.ipa"
prefix = "Payload/Demo.app"
"#);
    std::fs::write(&manifest, config).unwrap();
    let project = Project::open(manifest).unwrap();
    std::fs::create_dir(w.dir.join("build")).unwrap();
    for (kind, name, filename) in [
        (Kind::Deb, "release", "release-v3.4.0-stable.deb"),
        (Kind::Ipa, "app", "app-v3.4.0-stable.ipa"),
    ] {
        let expected = w.dir.join("build").join(filename);
        std::fs::write(&expected, b"example package").unwrap();
        let resolved = project.package_output(kind, name).unwrap();
        assert_eq!(resolved, expected);
        assert!(resolved.is_file());
    }
}

fn input(size: (f32, f32), events: Vec<Event>) -> RawInput {
    RawInput { screen_rect: Some(Rect::from_min_size(Pos2::ZERO, vec2(size.0, size.1))), events, ..RawInput::default() }
}

// one frame the way the app runs it
fn frame(w: &mut World, size: (f32, f32), events: Vec<Event>) {
    let app = &mut w.app;
    let out = w.ctx.run_ui(input(size, events), |ui| {
        let ctx = ui.ctx().clone();
        app.advance_projects(&ctx);
        app.shortcuts(&ctx);
        app.project_bar(ui);
        let manifest = app.work.project.as_ref().unwrap().path.clone();
        ui.push_id(manifest, |ui| app.layout(ui));
        app.settings_dialog(&ctx);
        app.about_dialog(&ctx);
    });
    out.drop_without_applying_deltas();
}

fn key(key: Key, modifiers: Modifiers) -> Event {
    Event::Key { key, physical_key: None, pressed: true, repeat: false, modifiers }
}

#[test]
fn the_open_shortcuts_request_the_system_file_and_folder_choosers() {
    use crate::welcome::FileDialog;

    let mut w = world("open-choosers");
    w.app.run_action(Action::OpenProject, &w.ctx);
    assert!(matches!(w.app.file_dialog.take(), Some(FileDialog::Project)));
    w.app.run_action(Action::OpenFiles, &w.ctx);
    assert!(matches!(w.app.file_dialog.take(), Some(FileDialog::Files)));
}

const SIZES: [(f32, f32); 5] = [(420.0, 320.0), (700.0, 500.0), (1000.0, 700.0), (1400.0, 900.0), (2400.0, 1300.0)];

#[test]
fn the_window_renders_at_every_size_with_panels_on_and_off() {
    let mut w = world("render");
    let main = w.dir.join("src/main.c");
    w.app.open_file(&main, Some(2));
    for size in SIZES {
        frame(&mut w, size, vec![]);
    }
    for (nav, inspector, console, status, crumbs) in [(false, false, false, false, false), (true, false, true, true, false), (false, true, false, false, true), (true, true, true, true, true)] {
        w.app.work.show_nav = nav;
        w.app.work.show_inspector = inspector;
        w.app.work.show_console = console;
        let mut s = w.app.settings.clone();
        s.show_status_bar = status;
        s.show_breadcrumbs = crumbs;
        w.app.apply_settings(&w.ctx.clone(), s);
        for size in SIZES {
            frame(&mut w, size, vec![]);
        }
    }
}

#[test]
fn both_designs_draw_every_surface_and_the_choice_is_kept() {
    use crate::settings::Design;
    let mut w = world("designs");
    let main = w.dir.join("src/main.c");
    w.app.open_file(&main, Some(2));
    w.app.work.show_nav = true;
    w.app.work.show_inspector = true;
    w.app.work.show_console = true;
    for design in [Design::Xcode, Design::Material, Design::Xcode] {
        let mut s = w.app.settings.clone();
        s.appearance.design = design;
        w.app.apply_settings(&w.ctx.clone(), s);
        assert_eq!(crate::theme::xcode(), design == Design::Xcode);
        for tab in [NavTab::Project, NavTab::Plan, NavTab::Issues] {
            w.app.work.nav_tab = tab;
            for size in SIZES {
                frame(&mut w, size, vec![]);
            }
        }
        w.app.show_settings = true;
        w.app.show_about = true;
        for size in SIZES {
            frame(&mut w, size, vec![]);
        }
        w.app.show_settings = false;
        w.app.show_about = false;
        frame(&mut w, (1000.0, 700.0), vec![]);
    }
    assert!(std::fs::read_to_string(w.dir.join("settings")).unwrap().contains("design=xcode"));
    crate::theme::apply(&w.ctx, &crate::settings::Appearance::default());
}

#[test]
fn every_category_of_the_settings_renders_at_every_size_and_the_search_filters() {
    let mut w = world("dialog");
    w.app.show_settings = true;
    for tab in 0..9 {
        w.app.settings_tab = tab;
        for size in SIZES {
            frame(&mut w, size, vec![]);
        }
    }
    for q in ["tab", "env", "zzz nothing", "font size", "  ", "shortcut", "ctrl"] {
        w.app.settings_query = q.to_string();
        frame(&mut w, (1000.0, 700.0), vec![]);
    }
}

#[test]
fn a_recorded_shortcut_is_kept_a_taken_one_is_refused_and_escape_only_cancels() {
    let mut w = world("record");
    w.app.show_settings = true;
    w.app.recording = Some(Action::Build);
    frame(&mut w, (1000.0, 700.0), vec![key(Key::J, Modifiers::COMMAND)]);
    assert_eq!(w.app.keymap.binding(Action::Build).key, Key::J);
    assert!(w.app.recording.is_none() && w.app.key_message.is_none());
    assert!(std::fs::read_to_string(w.dir.join("keys")).unwrap().contains("build=Mod+J"), "the change is written down");

    // Stop asks for the key Build has now
    w.app.recording = Some(Action::Stop);
    frame(&mut w, (1000.0, 700.0), vec![key(Key::J, Modifiers::COMMAND)]);
    assert!(w.app.keymap.is_default(Action::Stop));
    assert!(w.app.key_message.as_deref().is_some_and(|m| m.contains("already used")), "{:?}", w.app.key_message);
    assert_eq!(w.app.recording, Some(Action::Stop), "the person may try another key");

    // a key with no command is refused, escape leaves the recording and the dialog stays open
    frame(&mut w, (1000.0, 700.0), vec![key(Key::A, Modifiers::NONE)]);
    assert!(w.app.keymap.is_default(Action::Stop));
    frame(&mut w, (1000.0, 700.0), vec![key(Key::Escape, Modifiers::NONE)]);
    assert!(w.app.recording.is_none());
    assert!(w.app.show_settings, "the escape that cancelled a recording must not close the dialog");
    frame(&mut w, (1000.0, 700.0), vec![key(Key::Escape, Modifiers::NONE)]);
    assert!(!w.app.show_settings, "a second escape closes it");
}

#[test]
fn a_changed_shortcut_runs_its_action_and_a_terminal_keeps_all_but_the_global_ones() {
    let mut w = world("shortcut");
    let mut map = w.app.keymap.clone();
    map.set(Action::ToggleNavigator, crate::keymap::Binding { command: true, shift: false, alt: false, key: Key::J }).unwrap();
    w.app.set_keymap(map);
    assert!(w.app.work.show_nav);
    frame(&mut w, (1000.0, 700.0), vec![key(Key::J, Modifiers::COMMAND)]);
    assert!(!w.app.work.show_nav, "the new shortcut works");
    frame(&mut w, (1000.0, 700.0), vec![key(Key::Num0, Modifiers::COMMAND)]);
    assert!(!w.app.work.show_nav, "the old one no longer does");

    w.app.term_focused = true;
    frame(&mut w, (1000.0, 700.0), vec![key(Key::J, Modifiers::COMMAND)]);
    // frame() clears the focus flag while laying out, so the flag has to be set again for the next keys
    assert!(!w.app.work.show_nav);
    w.app.term_focused = true;
    w.app.shortcuts(&w.ctx.clone());
    assert!(!w.app.show_settings);
}

#[test]
fn tab_writes_spaces_at_the_cursor_when_asked() {
    let w = world("tab");
    let file = w.dir.join("src/main.c");
    std::fs::write(&file, "ab").unwrap();
    // a fresh widget has its cursor at the end of the text, the second case puts it after the first character
    for (spaces, cursor, expect) in [(4u8, None, "ab    "), (2, None, "ab  "), (4, Some(1usize), "a    b"), (2, Some(0), "  ab"), (8, Some(2), "ab        ")] {
        let mut doc = Doc::open(7, file.clone()).unwrap();
        let view = Settings { tab_spaces: spaces, ..Settings::default() };
        let id = Id::unique(("editor", doc.id));
        for (n, events) in [vec![], vec![], vec![key(Key::Tab, Modifiers::NONE)], vec![]].into_iter().enumerate() {
            if n == 2 {
                if let Some(at) = cursor {
                    let mut state = egui::TextEdit::load_state(&w.ctx, id).unwrap_or_default();
                    state.cursor.set_char_range(Some(egui::text::CCursorRange::one(egui::text::CCursor::new(at))));
                    state.store(&w.ctx, id);
                }
            }
            let out = w.ctx.run_ui(input((900.0, 600.0), events), |ui| {
                ui.memory_mut(|m| m.request_focus(id));
                editor::show(ui, &mut doc, &[], &view);
            });
            out.drop_without_applying_deltas();
        }
        assert_eq!(doc.text, expect, "spaces={} cursor={:?}", spaces, cursor);
        assert!(doc.dirty && doc.last_edit.is_some(), "the autosave has to know about it");
    }
}

#[test]
fn wrapped_lines_keep_the_cursor_and_the_diagnostics_on_lines_of_the_file() {
    let w = world("wrap");
    let file = w.dir.join("src/main.c");
    std::fs::write(&file, format!("{}\nsecond line\nthird\n", "x".repeat(900))).unwrap();
    let issues = [Issue { severity: Severity::Warning, file: Some(file.clone()), line: 2, column: 1, message: "second".to_string(), step: "s".to_string() }, Issue { severity: Severity::Error, file: Some(file.clone()), line: 99, column: 1, message: "past the end".to_string(), step: "s".to_string() }];
    let refs: Vec<&Issue> = issues.iter().collect();
    for wrap in [true, false] {
        let mut doc = Doc::open(8, file.clone()).unwrap();
        let view = Settings { word_wrap: wrap, ..Settings::default() };
        doc.jump = Some(2);
        for _ in 0..4 {
            let out = w.ctx.run_ui(input((700.0, 500.0), vec![]), |ui| {
                editor::show(ui, &mut doc, &refs, &view);
            });
            out.drop_without_applying_deltas();
        }
        assert_eq!(doc.cursor, (2, 1), "wrap={}: the cursor is on line 2 of the file, not on its row", wrap);
        doc.jump = Some(3);
        for _ in 0..3 {
            let out = w.ctx.run_ui(input((700.0, 500.0), vec![]), |ui| {
                editor::show(ui, &mut doc, &refs, &view);
            });
            out.drop_without_applying_deltas();
        }
        assert_eq!(doc.cursor, (3, 1), "wrap={}", wrap);
    }
}

#[test]
fn the_editor_survives_odd_text_and_options() {
    let w = world("odd");
    let file = w.dir.join("src/main.c");
    for text in ["", "\n", "\n\n\n", "a", "кот и пёс\n\tтаб\n", "x".repeat(5000).as_str()] {
        std::fs::write(&file, text).unwrap();
        for wrap in [true, false] {
            for numbers in [true, false] {
                let mut doc = Doc::open(9, file.clone()).unwrap();
                let view = Settings { word_wrap: wrap, line_numbers: numbers, font_size: 9.0, ..Settings::default() };
                doc.jump = Some(500);
                for _ in 0..2 {
                    let out = w.ctx.run_ui(input((300.0, 200.0), vec![]), |ui| {
                        editor::show(ui, &mut doc, &[], &view);
                    });
                    out.drop_without_applying_deltas();
                }
            }
        }
    }
}

#[test]
fn autosave_writes_an_edited_file_after_the_delay_and_not_before() {
    let mut w = world("autosave");
    let file = w.dir.join("src/main.c");
    w.app.open_file(&file, None);
    let at = w.app.work.docs.iter().position(|d| d.path == file).unwrap();
    w.app.work.docs[at].text.push_str("// edited\n");
    w.app.work.docs[at].dirty = true;
    w.app.work.docs[at].last_edit = Some(Instant::now());

    let ctx = w.ctx.clone();
    w.app.autosave(&ctx);
    assert!(w.app.work.docs[at].dirty, "autosave is off");
    let mut s = w.app.settings.clone();
    s.autosave_secs = 30;
    w.app.apply_settings(&ctx, s);
    w.app.autosave(&ctx);
    assert!(w.app.work.docs[at].dirty, "too early");
    assert!(!std::fs::read_to_string(&file).unwrap().contains("edited"));

    let Some(old) = Instant::now().checked_sub(Duration::from_secs(60)) else { return };
    w.app.work.docs[at].last_edit = Some(old);
    w.app.autosave(&ctx);
    assert!(!w.app.work.docs[at].dirty);
    assert!(std::fs::read_to_string(&file).unwrap().contains("// edited"));
}

#[test]
fn saving_tidies_the_text_only_when_the_settings_say_so() {
    let mut w = world("tidy");
    let file = w.dir.join("src/main.c");
    w.app.open_file(&file, None);
    let ctx = w.ctx.clone();
    let at = w.app.work.docs.iter().position(|d| d.path == file).unwrap();
    w.app.work.docs[at].text = "int a;   \nint b;\t".to_string();
    w.app.save_doc(&ctx, at);
    assert_eq!(std::fs::read_to_string(&file).unwrap(), "int a;   \nint b;\t");
    let mut s = w.app.settings.clone();
    s.trim_on_save = true;
    s.final_newline = true;
    w.app.apply_settings(&ctx, s);
    w.app.work.docs[at].text = "int a;   \nint b;\t".to_string();
    w.app.save_doc(&ctx, at);
    assert_eq!(std::fs::read_to_string(&file).unwrap(), "int a;\nint b;\n");
    assert_eq!(w.app.work.docs[at].text, "int a;\nint b;\n", "the editor shows what was written");
}

#[test]
fn interface_font_density_scale_and_cursor_changes_render() {
    let mut w = world("look");
    let ctx = w.ctx.clone();
    w.app.new_terminal(&ctx);
    assert_eq!(w.app.work.terminals.len(), 1);
    assert_eq!(w.app.work.bottom_tab, BottomTab::Terminal(0));
    for (font, density, cursor, scale) in [(UiFont::System, Density::Compact, CursorStyle::Bar, 0.75), (UiFont::Rubik, Density::Comfortable, CursorStyle::Underline, 1.75), (UiFont::Rubik, Density::Regular, CursorStyle::Block, 1.0)] {
        let mut s = w.app.settings.clone();
        s.ui_font = font;
        s.density = density;
        s.term_cursor = cursor;
        s.ui_scale = scale;
        w.app.apply_settings(&ctx, s);
        for size in [(700.0, 500.0), (1400.0, 900.0)] {
            frame(&mut w, size, vec![]);
        }
    }
    w.app.work.terminals[0].send(b"echo meow\r");
    std::thread::sleep(Duration::from_millis(300));
    frame(&mut w, (1000.0, 700.0), vec![]);
    w.app.close_terminal(0);
    assert!(w.app.work.terminals.is_empty());
    assert_eq!(w.app.work.bottom_tab, BottomTab::Log);
    frame(&mut w, (1000.0, 700.0), vec![]);
}

#[test]
fn what_was_changed_in_the_dialog_survives_a_restart() {
    let mut w = world("restart");
    let ctx = w.ctx.clone();
    let mut s = w.app.settings.clone();
    s.tab_spaces = 4;
    s.word_wrap = true;
    s.term_scrollback = 777;
    s.brighton = crate::settings::BrightonSettings {
        source: "/tmp/Brighton checkout".into(),
        swift: "/tmp/swift=tool".into(),
        storage: "/tmp/brighton storage".into(),
        disk_gib: 8,
        device_scale: 75,
        terminal_font_size: Some(19.0),
    };
    let brighton = s.brighton.clone();
    w.app.apply_settings(&ctx, s);
    let files = StateFiles { settings: Some(w.dir.join("settings")), env: Some(w.dir.join("env")), keys: Some(w.dir.join("keys")) };
    let again = App::build(&egui::Context::default(), None, None, files);
    assert_eq!((again.settings.tab_spaces, again.settings.word_wrap, again.settings.term_scrollback), (4, true, 777));
    assert_eq!(again.settings.brighton, brighton);
    assert!(Path::new(&w.dir.join("settings")).is_file());
}

#[test]
fn brighton_stays_beside_the_editor_in_both_themes() {
    let mut w = world("brighton");
    w.app.open_file(&w.dir.join("src/main.c"), Some(1));
    w.app.brighton.open = true;
    for mode in [crate::settings::Mode::Dark, crate::settings::Mode::Light] {
        let mut settings = w.app.settings.clone();
        settings.appearance.mode = mode;
        w.app.apply_settings(&w.ctx, settings);
        for size in [(760.0, 480.0), (900.0, 560.0), (1440.0, 900.0)] {
            let frame = w.ctx.run_ui(input(size, vec![]), |ui| w.app.layout(ui));
            assert!(frame.shapes.iter().any(|entry| {
                let egui::Shape::Mesh(mesh) = &entry.shape else { return false };
                let rect = mesh.calc_bounds();
                rect.center().x > size.0 * 0.65
                    && rect.height() > 150.0
                    && (rect.intersect(entry.clip_rect).size() - rect.size()).length() < 2.0
                    && (rect.aspect_ratio() - crate::brighton_device::SIZE.x / crate::brighton_device::SIZE.y).abs() < 0.01
            }));
            assert_eq!(w.app.work.docs[w.app.work.active].path, w.dir.join("src/main.c"));
            frame.drop_without_applying_deltas();
        }
    }
}


#[test]
fn projects_keep_dirty_buffers_and_receive_their_own_build_events() {
    let mut first = world("project-first");
    let second = world("project-second");
    let file = first.dir.join("src/main.c");
    first.app.open_file(&file, Some(2));
    let index = first.app.work.active;
    first.app.work.docs[index].text.push_str("// preserved\n");
    first.app.work.docs[index].dirty = true;
    first.app.work.scheme.slice = Some("host".into());
    first.app.new_terminal(&first.ctx);
    let terminal = first.app.work.terminals[0].id;

    first.app.settings.save_before_build = false;
    first.app.settings.cache = false;
    first.app.start_build(&first.ctx);
    first.app.open_project(&first.ctx, &second.dir);
    assert_eq!(first.app.projects().count(), 2);
    assert_eq!(first.app.total_dirty(), 1);
    assert!(first.app.work.terminals.is_empty());
    assert!(first.app.work.scheme.slice.is_none());

    let deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < deadline {
        frame(&mut first, (1000.0, 700.0), vec![]);
        if first.dir.join("build/t").is_file() {
            break;
        }
    }
    assert!(first.dir.join("build/t").is_file());
    first.app.advance_projects(&first.ctx);
    assert!(!first.app.work.build.running);
    assert!(first.app.work.log.is_empty());

    frame(&mut first, (1000.0, 700.0), vec![key(Key::PageDown, Modifiers::COMMAND | Modifiers::SHIFT)]);
    assert_eq!(first.app.work.project.as_ref().unwrap().root, first.dir);
    first.app.open_project(&first.ctx, &first.dir.join("meow.toml"));
    let deadline = Instant::now() + Duration::from_secs(10);
    while first.app.work.build.result.is_none() && Instant::now() < deadline {
        first.app.advance_projects(&first.ctx);
        std::thread::yield_now();
    }
    assert!(
        first.app.work.build.result.as_ref().is_some_and(|result| result.ok),
        "build log: {:?}",
        first.app.work.log.iter().map(|line| line.text.as_str()).collect::<Vec<_>>(),
    );
    assert_eq!(first.app.projects().count(), 2);
    assert_eq!(first.app.work.docs[index].path, file);
    assert!(first.app.work.docs[index].text.contains("// preserved"));
    assert_eq!(first.app.work.scheme.slice.as_deref(), Some("host"));
    assert_eq!(first.app.work.terminals[0].id, terminal);
    assert_eq!(first.app.work.bottom_tab, BottomTab::Log);
    assert!(!first.app.work.log.is_empty());

    assert!(first.app.work.docs[index].dirty);
    first.app.close_project();
    assert!(matches!(first.app.confirm, Some(crate::app::Confirm::CloseProject)));
    first.app.confirm = None;
    first.app.open_project(&first.ctx, &second.dir);
    assert_eq!(first.app.total_dirty(), 1);
    first.app.save_all_projects(&first.ctx);
    assert_eq!(first.app.total_dirty(), 0);
    first.app.close_project();
    assert_eq!(first.app.projects().count(), 1);
    assert_eq!(first.app.work.project.as_ref().unwrap().root, first.dir);
}

#[test]
fn xcode_scrollbars_draw_without_hover_in_both_color_modes() {
    use crate::settings::{Design, Mode};
    use crate::theme::{self, Palette};
    for mode in [Mode::Light, Mode::Dark] {
        let ctx = egui::Context::default();
        let mut settings = Settings::default();
        settings.appearance.design = Design::Xcode;
        settings.appearance.mode = mode;
        theme::install(&ctx, &settings);
        let mut visible = false;
        for _ in 0..2 {
            let frame = ctx.run_ui(input((420.0, 320.0), vec![]), |ui| {
                egui::ScrollArea::both().show(ui, |ui| {
                    ui.allocate_space(vec2(840.0, 640.0));
                });
            });
            let expected = Palette::new(mode == Mode::Dark, settings.appearance.accent()).text;
            if frame.shapes.iter().filter(|entry| {
                matches!(&entry.shape, egui::Shape::Rect(rect) if rect.fill == expected
                    && (2.0..=9.0).contains(&rect.rect.width().min(rect.rect.height())))
            }).count() >= 2 {
                visible = true;
                frame.drop_without_applying_deltas();
                break;
            }
            frame.drop_without_applying_deltas();
        }
        assert!(visible, "both axes should have visible thumbs in {mode:?}");
    }
}

#[test]
fn the_active_document_stays_visible_when_tabs_overflow() {
    let mut w = world("tab-overflow");
    w.app.work.show_nav = false;
    w.app.work.show_inspector = false;
    for i in 0..10 {
        let path = w.dir.join(format!("document-{i}.c"));
        std::fs::write(&path, "int value;\n").unwrap();
        w.app.open_file(&path, None);
    }
    for design in crate::settings::Design::ALL {
        let mut settings = w.app.settings.clone();
        settings.appearance.design = *design;
        w.app.apply_settings(&w.ctx, settings);
        for active in [9, 0, 6] {
            w.app.work.active = active;
            let name = w.app.work.docs[active].title();
            let frame = w.ctx.run_ui(input((420.0, 320.0), vec![]), |ui| w.app.layout(ui));
            let visible = frame.shapes.iter().any(|entry| {
                matches!(&entry.shape, egui::Shape::Text(text) if text.galley.text() == name && text.pos.y < 90.0)
            });
            frame.drop_without_applying_deltas();
            assert!(visible, "{design:?}: tab for {name} disappeared");
        }
    }
}

#[test]
fn backdrop_blur_can_be_disabled_in_both_designs() {
    let ctx = egui::Context::default();
    for design in crate::settings::Design::ALL {
        for blur in [true, false] {
            let mut s = Settings::default();
            s.appearance.design = *design;
            s.appearance.reduce_motion = true;
            s.appearance.backdrop_blur = blur;
            crate::theme::install(&ctx, &s);
            let mut has_callback = false;
            for _ in 0..2 {
                let frame = ctx.run_ui(input((760.0, 480.0), vec![]), |_| {
                    crate::overlay::show(&ctx, Id::unique("blur-setting-test"), 12, |ui| {
                        ui.label("Preferences");
                    });
                });
                has_callback |= frame.shapes.iter().any(|shape| matches!(shape.shape, egui::Shape::Callback(_)));
                frame.drop_without_applying_deltas();
            }
            assert_eq!(has_callback, blur);
        }
    }
}

#[test]
fn build_activity_opens_the_log_or_the_issue_navigator() {
    let mut w = world("build-activity");
    for design in crate::settings::Design::ALL {
        let mut settings = w.app.settings.clone();
        settings.appearance.design = *design;
        w.app.apply_settings(&w.ctx, settings);
        for plan_failed in [false, true] {
            w.app.work.plan.error = plan_failed.then(|| "a plan error".to_string());
            w.app.work.show_console = false;
            w.app.work.show_nav = false;
            w.app.work.nav_tab = NavTab::Project;
            let position = Pos2::new(650.0, 24.0);
            let mut draw = |events| {
                w.ctx.run_ui(input((1300.0, 760.0), events), |ui| w.app.layout(ui)).drop_without_applying_deltas();
            };
            draw(vec![Event::PointerMoved(position)]);
            for pressed in [true, false] {
                draw(vec![Event::PointerButton {
                    pos: position,
                    button: egui::PointerButton::Primary,
                    pressed,
                    modifiers: Modifiers::NONE,
                }]);
            }
            if plan_failed {
                assert!(w.app.work.show_nav && w.app.work.nav_tab == NavTab::Issues);
            } else {
                assert!(w.app.work.show_console && w.app.work.bottom_tab == BottomTab::Log);
            }
        }
    }
}

#[test]
fn closing_the_last_project_keeps_brighton_off_the_welcome_screen() {
    let mut first = world("brighton-welcome-first");
    let second = world("brighton-welcome-second");
    let ctx = first.ctx.clone();
    first.app.open_project(&ctx, &second.dir);
    first.app.brighton.open = true;

    first.app.close_project();
    assert!(first.app.work.project.is_some());
    assert!(first.app.brighton.open);

    first.app.close_project();
    assert!(first.app.work.project.is_none());
    assert!(!first.app.brighton.open);
}

#[test]
fn the_welcome_cards_stack_their_content_and_fit_wide_and_narrow_windows() {
    let mut w = world("welcome-layout");
    w.app.welcome.recent = vec!["/projects/first-project".into(), "/projects/second-project".into()];
    for (width, wide) in [(900.0, true), (520.0, false)] {
        let frame = w.ctx.run_ui(input((width, 560.0), vec![]), |ui| w.app.welcome_screen(ui));
        let position = |label: &str| {
            frame.shapes.iter().find_map(|entry| match &entry.shape {
                egui::Shape::Text(text) if text.galley.text() == label
                    && entry.clip_rect.contains(text.pos + text.galley.size() * 0.5) => Some(text.pos),
                _ => None,
            }).unwrap_or_else(|| panic!("{label} is missing at width {width}"))
        };
        let brand = position("meow");
        let primary = position("Open Project…");
        let settings = position("Settings…");
        let recent = position("Recent Projects");
        let first = position("first-project");
        let second = position("second-project");
        assert!(brand.y < primary.y && primary.y < settings.y);
        assert!(recent.y < first.y && first.y < second.y);
        assert!(recent.x < width && first.x < width && second.x < width);
        if wide {
            assert!(recent.x > settings.x && recent.y < settings.y);
        } else {
            assert!(recent.y > settings.y);
        }
        frame.drop_without_applying_deltas();
    }
}

#[test]
fn the_welcome_cards_are_vertically_centered_with_a_short_recent_list() {
    let mut w = world("welcome-centering");
    w.app.welcome.recent = vec!["/projects/first-project".into(), "/projects/second-project".into()];
    let size = (1120.0, 760.0);
    for pass in 0..3 {
        let mut fill = egui::Color32::TRANSPARENT;
        let output = w.ctx.run_ui(input(size, vec![]), |ui| {
            fill = crate::theme::Palette::of(ui).card;
            w.app.welcome_screen(ui);
        });
        if pass == 2 {
            let cards = output.shapes.iter().filter_map(|entry| match &entry.shape {
                egui::Shape::Rect(shape) if shape.fill == fill && shape.rect.width() > 200.0 => Some(shape.rect),
                _ => None,
            }).reduce(Rect::union).expect("welcome cards");
            assert!((cards.center().y - size.1 / 2.0).abs() < 12.0, "{cards:?}");
        }
        output.drop_without_applying_deltas();
    }
}

#[test]
fn the_project_picker_can_wait_across_frames_and_apply_its_result_once() {
    use crate::file_dialog::Pending;
    use crate::welcome::PickFor;

    let mut w = world("async-picker");
    let other = world("async-picker-result");
    let original = w.app.work.project.as_ref().unwrap().path.clone();
    let result = other.dir.clone();
    let ready = std::rc::Rc::new(std::cell::Cell::new(false));
    let completed = ready.clone();
    let pending = Pending::new(&w.ctx, std::future::poll_fn(move |_| {
        if completed.get() {
            std::task::Poll::Ready(vec![result.clone()])
        } else {
            std::task::Poll::Pending
        }
    }));
    w.app.pending_file_dialog = Some((PickFor::Project, pending));

    for _ in 0..2 {
        w.app.poll_file_dialog(&w.ctx);
        frame(&mut w, (900.0, 560.0), vec![]);
        assert!(w.app.pending_file_dialog.is_some());
        assert_eq!(w.app.work.project.as_ref().unwrap().path, original);
    }
    ready.set(true);
    w.app.poll_file_dialog(&w.ctx);
    assert!(w.app.pending_file_dialog.is_none());
    assert_eq!(w.app.work.project.as_ref().unwrap().root, other.dir);
    w.app.poll_file_dialog(&w.ctx);
    assert_eq!(w.app.projects().count(), 2);

    let stale = Pending::new(&w.ctx, std::future::ready(vec![w.dir.join("src/main.c")]));
    w.app.pending_file_dialog = Some((PickFor::Files(original), stale));
    let tabs = w.app.work.docs.len();
    w.app.poll_file_dialog(&w.ctx);
    assert_eq!(w.app.work.docs.len(), tabs);
    assert!(w.app.pending_file_dialog.is_none());
}
