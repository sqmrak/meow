use eframe::egui::{Key, KeyboardShortcut, Modifiers};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

// what the keyboard can do in the window, each with a binding the person may change
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug, Hash)]
pub enum Action {
    Build,
    Stop,
    Save,
    CloseTab,
    Clean,
    ToggleNavigator,
    ToggleInspector,
    ToggleLog,
    ToggleTerminal,
    DependencyGraph,
    OpenSettings,
    OpenProject,
    OpenFiles,
    NextProject,
    TogglePreview,
}

pub const ACTIONS: [Action; 15] = [
    Action::Build,
    Action::Stop,
    Action::Save,
    Action::CloseTab,
    Action::Clean,
    Action::ToggleNavigator,
    Action::ToggleInspector,
    Action::ToggleLog,
    Action::ToggleTerminal,
    Action::DependencyGraph,
    Action::OpenSettings,
    Action::OpenProject,
    Action::OpenFiles,
    Action::NextProject,
    Action::TogglePreview,
];

// the command key is ctrl on linux and windows and cmd on macos, `Mod` in the file
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Binding {
    pub command: bool,
    pub shift: bool,
    pub alt: bool,
    pub key: Key,
}

const fn bind(command: bool, shift: bool, alt: bool, key: Key) -> Binding {
    Binding { command, shift, alt, key }
}

impl Action {
    pub fn id(self) -> &'static str {
        match self {
            Action::Build => "build",
            Action::Stop => "stop",
            Action::Save => "save",
            Action::CloseTab => "close_tab",
            Action::Clean => "clean",
            Action::ToggleNavigator => "toggle_navigator",
            Action::ToggleInspector => "toggle_inspector",
            Action::ToggleLog => "toggle_log",
            Action::ToggleTerminal => "toggle_terminal",
            Action::DependencyGraph => "dependency_graph",
            Action::OpenSettings => "open_settings",
            Action::OpenProject => "open_project",
            Action::OpenFiles => "open_files",
            Action::NextProject => "next_project",
            Action::TogglePreview => "toggle_preview",
        }
    }

    pub fn title(self) -> &'static str {
        match self {
            Action::Build => "Build the scheme",
            Action::Stop => "Stop the build",
            Action::Save => "Save the file",
            Action::CloseTab => "Close the tab",
            Action::Clean => "Clean the build folder",
            Action::ToggleNavigator => "Show or hide the navigator",
            Action::ToggleInspector => "Show or hide the inspector",
            Action::ToggleLog => "Show or hide the bottom panel",
            Action::ToggleTerminal => "Show or hide the terminal",
            Action::DependencyGraph => "Show the dependency graph",
            Action::OpenSettings => "Open the settings",
            Action::OpenProject => "Open a project",
            Action::OpenFiles => "Open files",
            Action::NextProject => "Switch to the next project",
            Action::TogglePreview => "Show a markdown file as a page or as text",
        }
    }

    pub fn default_binding(self) -> Binding {
        match self {
            Action::Build => bind(true, false, false, Key::B),
            Action::Stop => bind(true, false, false, Key::Period),
            Action::Save => bind(true, false, false, Key::S),
            Action::CloseTab => bind(true, false, false, Key::W),
            Action::Clean => bind(true, true, false, Key::K),
            Action::ToggleNavigator => bind(true, false, false, Key::Num0),
            Action::ToggleInspector => bind(true, false, true, Key::Num0),
            Action::ToggleLog => bind(true, true, false, Key::Y),
            Action::ToggleTerminal => bind(true, false, false, Key::Backtick),
            Action::DependencyGraph => bind(true, true, false, Key::G),
            Action::OpenSettings => bind(true, false, false, Key::Comma),
            Action::OpenProject => bind(true, false, false, Key::O),
            Action::OpenFiles => bind(true, true, false, Key::O),
            Action::NextProject => bind(true, true, false, Key::PageDown),
            Action::TogglePreview => bind(true, true, false, Key::M),
        }
    }

    // these work while a terminal has the keyboard, the rest belong to the program running there
    pub fn global(self) -> bool {
        matches!(self, Action::ToggleTerminal | Action::OpenSettings)
    }

    fn from_id(id: &str) -> Option<Action> {
        ACTIONS.into_iter().find(|a| a.id() == id)
    }
}

fn is_function_key(key: Key) -> bool {
    matches!(key, Key::F1 | Key::F2 | Key::F3 | Key::F4 | Key::F5 | Key::F6 | Key::F7 | Key::F8 | Key::F9 | Key::F10 | Key::F11 | Key::F12)
}

impl Binding {
    // a key with no command or function key would take over typing
    pub fn valid(&self) -> bool {
        self.command || is_function_key(self.key)
    }

    pub fn modifiers(&self) -> Modifiers {
        let mut m = Modifiers::NONE;
        if self.command {
            m |= Modifiers::COMMAND;
        }
        if self.shift {
            m |= Modifiers::SHIFT;
        }
        if self.alt {
            m |= Modifiers::ALT;
        }
        m
    }

    pub fn shortcut(&self) -> KeyboardShortcut {
        KeyboardShortcut::new(self.modifiers(), self.key)
    }

    // the line of the keys file: Mod+Shift+K
    pub fn text(&self) -> String {
        let mut out = String::new();
        if self.command {
            out.push_str("Mod+");
        }
        if self.shift {
            out.push_str("Shift+");
        }
        if self.alt {
            out.push_str("Alt+");
        }
        out.push_str(self.key.name());
        out
    }

    pub fn parse(text: &str) -> Option<Binding> {
        let mut rest = text.trim();
        let (mut command, mut shift, mut alt) = (false, false, false);
        loop {
            if let Some(r) = rest.strip_prefix("Mod+") {
                command = true;
                rest = r;
            } else if let Some(r) = rest.strip_prefix("Shift+") {
                shift = true;
                rest = r;
            } else if let Some(r) = rest.strip_prefix("Alt+") {
                alt = true;
                rest = r;
            } else {
                break;
            }
        }
        let b = Binding { command, shift, alt, key: Key::from_name(rest)? };
        b.valid().then_some(b)
    }

    // how the person sees it
    pub fn label(&self) -> String {
        let key = match self.key {
            Key::Backtick => "`".to_string(),
            Key::Period => ".".to_string(),
            Key::Comma => ",".to_string(),
            k => k.name().to_string(),
        };
        if cfg!(target_os = "macos") {
            format!("{}{}{}{}", if self.alt { "\u{2325}" } else { "" }, if self.shift { "\u{21e7}" } else { "" }, if self.command { "\u{2318}" } else { "" }, key)
        } else {
            let mut parts = Vec::new();
            if self.command {
                parts.push("Ctrl".to_string());
            }
            if self.shift {
                parts.push("Shift".to_string());
            }
            if self.alt {
                parts.push("Alt".to_string());
            }
            parts.push(key);
            parts.join("+")
        }
    }
}

// the bindings the person changed, everything else is the default
#[derive(Default, Clone, PartialEq, Debug)]
pub struct Keymap {
    overrides: BTreeMap<Action, Binding>,
}

impl Keymap {
    pub fn binding(&self, a: Action) -> Binding {
        self.overrides.get(&a).copied().unwrap_or_else(|| a.default_binding())
    }

    pub fn label(&self, a: Action) -> String {
        self.binding(a).label()
    }

    pub fn is_default(&self, a: Action) -> bool {
        !self.overrides.contains_key(&a)
    }

    pub fn is_empty(&self) -> bool {
        self.overrides.is_empty()
    }

    // another action that already has this binding
    pub fn owner(&self, b: Binding, except: Action) -> Option<Action> {
        ACTIONS.into_iter().find(|a| *a != except && self.binding(*a) == b)
    }

    // a binding that is taken or would take over typing is refused with the reason
    pub fn set(&mut self, a: Action, b: Binding) -> Result<(), String> {
        if !b.valid() {
            return Err("a shortcut needs the command key or a function key".to_string());
        }
        if let Some(other) = self.owner(b, a) {
            return Err(format!("{} is already used by \u{201c}{}\u{201d}", b.label(), other.title()));
        }
        if b == a.default_binding() {
            self.overrides.remove(&a);
        } else {
            self.overrides.insert(a, b);
        }
        Ok(())
    }

    pub fn reset(&mut self, a: Action) {
        self.overrides.remove(&a);
    }

    pub fn reset_all(&mut self) {
        self.overrides.clear();
    }

    // the bindings to try, those with more modifiers first, so ctrl+shift+k is not taken for ctrl+k
    pub fn ordered(&self) -> Vec<(Action, Binding)> {
        let mut list: Vec<(Action, Binding)> = ACTIONS.into_iter().map(|a| (a, self.binding(a))).collect();
        list.sort_by_key(|(_, b)| std::cmp::Reverse(b.command as u8 + b.shift as u8 + b.alt as u8));
        list
    }
}

pub fn parse(text: &str) -> Keymap {
    let mut map = Keymap::default();
    for line in text.lines() {
        let Some((id, value)) = line.split_once('=') else { continue };
        let (Some(action), Some(binding)) = (Action::from_id(id.trim()), Binding::parse(value)) else { continue };
        // a file that gives one key to two actions keeps the first
        let _ = map.set(action, binding);
    }
    map
}

pub fn render(map: &Keymap) -> String {
    ACTIONS.into_iter().filter(|a| !map.is_default(*a)).map(|a| format!("{}={}\n", a.id(), map.binding(a).text())).collect()
}

// next to the settings, MEOW_GUI_KEYS moves it
pub fn file() -> Option<PathBuf> {
    if let Some(p) = std::env::var_os("MEOW_GUI_KEYS") {
        return Some(PathBuf::from(p));
    }
    crate::project::state_dir().map(|d| d.join("keys"))
}

pub fn load(file: &Path) -> Keymap {
    // a missing file is the first run, an unreadable one means the defaults
    std::fs::read_to_string(file).map(|t| parse(&t)).unwrap_or_default()
}

pub fn save(file: &Path, map: &Keymap) -> Result<(), String> {
    if let Some(dir) = file.parent() {
        std::fs::create_dir_all(dir).map_err(|e| format!("{}: {}", dir.display(), e))?;
    }
    let tmp = file.with_extension("tmp");
    std::fs::write(&tmp, render(map)).map_err(|e| format!("{}: {}", tmp.display(), e))?;
    std::fs::rename(&tmp, file).map_err(|e| format!("{}: {}", file.display(), e))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn b(command: bool, shift: bool, alt: bool, key: Key) -> Binding {
        Binding { command, shift, alt, key }
    }

    #[test]
    fn the_defaults_are_valid_and_nobody_shares_one() {
        for (i, a) in ACTIONS.iter().enumerate() {
            assert!(a.default_binding().valid(), "{:?}", a);
            for other in ACTIONS.iter().skip(i + 1) {
                assert_ne!(a.default_binding(), other.default_binding(), "{:?} and {:?}", a, other);
            }
        }
        assert!(ACTIONS.iter().all(|a| Action::from_id(a.id()) == Some(*a)));
    }

    #[test]
    fn a_binding_goes_through_text_and_back() {
        for a in ACTIONS {
            let d = a.default_binding();
            assert_eq!(Binding::parse(&d.text()), Some(d), "{}", d.text());
        }
        assert_eq!(b(true, true, false, Key::K).text(), "Mod+Shift+K");
        assert_eq!(Binding::parse("Mod+Alt+0"), Some(b(true, false, true, Key::Num0)));
        assert_eq!(Binding::parse("F5"), Some(b(false, false, false, Key::F5)));
        assert_eq!(Binding::parse(" Mod+Shift+F12 "), Some(b(true, true, false, Key::F12)));
    }

    #[test]
    fn text_that_is_not_a_shortcut_is_refused() {
        for bad in ["", "Mod+", "Mod+Nonsense", "B", "Shift+B", "Alt+B", "Mod+Shift+", "ctrl+b"] {
            assert_eq!(Binding::parse(bad), None, "{:?}", bad);
        }
    }

    #[test]
    fn a_shortcut_without_command_or_function_key_is_not_valid() {
        assert!(!b(false, false, false, Key::A).valid());
        assert!(!b(false, true, true, Key::A).valid());
        assert!(b(true, false, false, Key::A).valid());
        assert!(b(false, false, false, Key::F1).valid());
    }

    #[test]
    fn set_refuses_a_taken_binding_and_says_who_has_it() {
        let mut m = Keymap::default();
        let e = m.set(Action::Stop, Action::Build.default_binding()).unwrap_err();
        assert!(e.contains("Build the scheme"), "{}", e);
        assert!(m.is_default(Action::Stop));
        assert!(m.set(Action::Stop, b(true, false, false, Key::J)).is_ok());
        assert_eq!(m.binding(Action::Stop), b(true, false, false, Key::J));
        // the old binding of Stop is free now
        assert!(m.set(Action::Save, Action::Stop.default_binding()).is_ok());
        assert!(m.set(Action::Save, b(false, false, false, Key::A)).is_err());
    }

    #[test]
    fn giving_back_the_default_drops_the_override_and_reset_works() {
        let mut m = Keymap::default();
        m.set(Action::Build, b(true, false, false, Key::J)).unwrap();
        assert!(!m.is_default(Action::Build) && !m.is_empty());
        m.set(Action::Build, Action::Build.default_binding()).unwrap();
        assert!(m.is_default(Action::Build) && m.is_empty());
        m.set(Action::Save, b(true, false, false, Key::J)).unwrap();
        m.reset(Action::Save);
        assert!(m.is_empty());
        m.set(Action::Save, b(true, false, false, Key::J)).unwrap();
        m.reset_all();
        assert!(m.is_empty());
    }

    #[test]
    fn the_file_keeps_only_the_changes_and_survives_junk() {
        let mut m = Keymap::default();
        m.set(Action::Build, b(true, true, false, Key::J)).unwrap();
        let text = render(&m);
        assert_eq!(text, "build=Mod+Shift+J\n");
        assert_eq!(parse(&text), m);
        let junk = parse("build=Mod+Shift+J\nstop=Mod+Shift+J\nsave=nope\nunknown=Mod+Q\nclean\nclose_tab=Mod+Q\n");
        assert_eq!(junk.binding(Action::Build), b(true, true, false, Key::J));
        assert!(junk.is_default(Action::Stop), "the second action asking for a taken key is refused");
        assert!(junk.is_default(Action::Save));
        assert_eq!(junk.binding(Action::CloseTab), b(true, false, false, Key::Q));
    }

    #[test]
    fn bindings_with_more_modifiers_are_tried_first() {
        let order = Keymap::default().ordered();
        let weights: Vec<u8> = order.iter().map(|(_, b)| b.command as u8 + b.shift as u8 + b.alt as u8).collect();
        assert!(weights.windows(2).all(|w| w[0] >= w[1]), "{:?}", weights);
        let at = |a: Action| order.iter().position(|(x, _)| *x == a).unwrap();
        assert!(at(Action::Clean) < at(Action::Build));
        assert!(at(Action::ToggleInspector) < at(Action::ToggleNavigator));
    }

    #[test]
    fn labels_read_like_a_keyboard() {
        if cfg!(not(target_os = "macos")) {
            assert_eq!(Action::Clean.default_binding().label(), "Ctrl+Shift+K");
            assert_eq!(Action::ToggleTerminal.default_binding().label(), "Ctrl+`");
            assert_eq!(Action::Stop.default_binding().label(), "Ctrl+.");
            assert_eq!(Action::ToggleInspector.default_binding().label(), "Ctrl+Alt+0");
        }
    }

    #[test]
    fn the_file_round_trips_on_disk() {
        let d = std::env::temp_dir().join(format!("meow-keys-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        let f = d.join("state/keys");
        assert!(load(&f).is_empty());
        let mut m = Keymap::default();
        m.set(Action::Save, b(true, false, true, Key::S)).unwrap();
        save(&f, &m).unwrap();
        assert_eq!(load(&f), m);
        std::fs::remove_dir_all(&d).unwrap();
    }
}
