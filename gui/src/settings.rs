use crate::locale::Locale;
use eframe::egui::Color32;
use std::path::{Path, PathBuf};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mode {
    System,
    Dark,
    Light,
}

impl Mode {
    fn word(self) -> &'static str {
        match self {
            Mode::System => "system",
            Mode::Dark => "dark",
            Mode::Light => "light",
        }
    }

    fn parse(s: &str) -> Option<Mode> {
        match s {
            "system" => Some(Mode::System),
            "dark" => Some(Mode::Dark),
            "light" => Some(Mode::Light),
            _ => None,
        }
    }
}

// the accent is kept as hue, saturation and brightness, like the app color of exteria: hue in degrees,
// the other two from 0 to 1, and the value of the color is brightness times SHOWN_VALUE
#[derive(Clone, Copy, PartialEq, Debug)]
pub struct Appearance {
    pub mode: Mode,
    pub hue: f32,
    pub saturation: f32,
    pub brightness: f32,
    pub design: Design,
    pub reduce_motion: bool,
    pub backdrop_blur: bool,
}

// the value of the light accent of the palette, every color of the editor is shown at it
pub const SHOWN_VALUE: f32 = 0.745;

// the ready colors, hue and saturation at full brightness, the last one is grey
pub const PRESETS: [(f32, f32); 10] = [
    (286.0, 0.60),
    (337.0, 0.80),
    (2.0, 0.75),
    (24.0, 0.82),
    (42.0, 0.85),
    (135.0, 0.58),
    (174.0, 0.70),
    (212.0, 0.76),
    (252.0, 0.62),
    (0.0, 0.0),
];

// the app starts red
pub const DEFAULT_PRESET: usize = 2;

impl Default for Appearance {
    fn default() -> Self {
        let (hue, saturation) = PRESETS[DEFAULT_PRESET];
        Appearance { mode: Mode::System, hue, saturation, brightness: 1.0, design: Design::Material, reduce_motion: false, backdrop_blur: true }
    }
}

impl Appearance {
    pub fn accent(&self) -> Color32 {
        color(self.hue, self.saturation, self.brightness)
    }
}

pub fn hsv_to_rgb(hue: f32, saturation: f32, value: f32) -> [f32; 3] {
    let chroma = value * saturation;
    let sector = (hue % 360.0) / 60.0;
    let x = chroma * (1.0 - ((sector % 2.0) - 1.0).abs());
    let (r, g, b) = match sector {
        s if s < 1.0 => (chroma, x, 0.0),
        s if s < 2.0 => (x, chroma, 0.0),
        s if s < 3.0 => (0.0, chroma, x),
        s if s < 4.0 => (0.0, x, chroma),
        s if s < 5.0 => (x, 0.0, chroma),
        _ => (chroma, 0.0, x),
    };
    let m = value - chroma;
    [r + m, g + m, b + m]
}

fn byte(v: f32) -> u8 {
    (v.clamp(0.0, 1.0) * 255.0).round() as u8
}

pub fn color(hue: f32, saturation: f32, brightness: f32) -> Color32 {
    let [r, g, b] = hsv_to_rgb(hue, saturation, SHOWN_VALUE * brightness.clamp(0.0, 1.0));
    Color32::from_rgb(byte(r), byte(g), byte(b))
}

// a preset as it is drawn in the picker: full brightness
pub fn preset_color(i: usize) -> Color32 {
    let (h, s) = PRESETS[i];
    color(h, s, 1.0)
}

// RRGGBB in capitals, the digits of the card of the picker
pub fn hex_of(hue: f32, saturation: f32, brightness: f32) -> String {
    let c = color(hue, saturation, brightness);
    format!("{:02X}{:02X}{:02X}", c.r(), c.g(), c.b())
}

// six hex digits to hue, saturation and brightness, a color brighter than the palette allows is
// brought down to the brightest one, anything but six digits is refused so a half typed value changes nothing
pub fn from_hex(text: &str) -> Option<(f32, f32, f32)> {
    let t = text.trim().trim_start_matches('#');
    if t.len() != 6 || !t.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let v = u32::from_str_radix(t, 16).ok()?;
    let (r, g, b) = (((v >> 16) & 255) as f32 / 255.0, ((v >> 8) & 255) as f32 / 255.0, (v & 255) as f32 / 255.0);
    let max = r.max(g).max(b);
    let min = r.min(g).min(b);
    let delta = max - min;
    let hue = if delta == 0.0 {
        0.0
    } else if max == r {
        60.0 * (((g - b) / delta).rem_euclid(6.0))
    } else if max == g {
        60.0 * ((b - r) / delta + 2.0)
    } else {
        60.0 * ((r - g) / delta + 4.0)
    };
    let saturation = if max == 0.0 { 0.0 } else { delta / max };
    Some((hue, saturation, (max / SHOWN_VALUE).clamp(0.0, 1.0)))
}

fn number(value: &str, lo: f32, hi: f32) -> Option<f32> {
    let v: f32 = value.trim().parse().ok()?;
    (v.is_finite()).then_some(v.clamp(lo, hi))
}

fn flag(value: &str) -> Option<bool> {
    match value.trim() {
        "true" => Some(true),
        "false" => Some(false),
        _ => None,
    }
}

// a choice that is kept in the file as one word
macro_rules! word_enum {
    ($name:ident { $($variant:ident => $word:literal),+ $(,)? }) => {
        #[derive(Clone, Copy, PartialEq, Eq, Debug)]
        pub enum $name {
            $($variant),+
        }

        impl $name {
            pub const ALL: &'static [$name] = &[$($name::$variant),+];

            pub fn word(self) -> &'static str {
                match self {
                    $($name::$variant => $word),+
                }
            }

            pub fn parse(s: &str) -> Option<$name> {
                match s {
                    $($word => Some($name::$variant),)+
                    _ => None,
                }
            }
        }
    };
}

// the look of the window: material 3 with rounded floating panes and springs, or the flat panes of xcode
word_enum!(Design { Material => "material", Xcode => "xcode" });
// the font of the interface, the code panel and the terminal keep a monospace one
word_enum!(UiFont { Rubik => "rubik", System => "system" });
// how much room the rows of the navigators and the spacing of the controls take
word_enum!(Density { Compact => "compact", Regular => "regular", Comfortable => "comfortable" });
word_enum!(CursorStyle { Block => "block", Bar => "bar", Underline => "underline" });

impl Density {
    pub fn row_height(self) -> f32 {
        match self {
            Density::Compact => 24.0,
            Density::Regular => 28.0,
            Density::Comfortable => 32.0,
        }
    }

    pub fn gap(self) -> f32 {
        match self {
            Density::Compact => 3.0,
            Density::Regular => 4.0,
            Density::Comfortable => 6.0,
        }
    }
}

pub const BRIGHTON_DISK_GIB: std::ops::RangeInclusive<u8> = 1..=16;
pub const BRIGHTON_DEVICE_SCALE: std::ops::RangeInclusive<u8> = 50..=100;

#[derive(Clone, PartialEq, Debug)]
pub struct BrightonSettings {
    pub source: String,
    pub swift: String,
    pub storage: String,
    pub disk_gib: u8,
    pub device_scale: u8,
    pub terminal_font_size: Option<f32>,
}

impl Default for BrightonSettings {
    fn default() -> Self {
        Self {
            source: String::new(),
            swift: String::new(),
            storage: String::new(),
            disk_gib: *BRIGHTON_DISK_GIB.end(),
            device_scale: *BRIGHTON_DEVICE_SCALE.end(),
            terminal_font_size: None,
        }
    }
}

// what the settings dialog edits, every field is read where it acts and none is stored twice
#[derive(Clone, PartialEq, Debug)]
pub struct Settings {
    pub locale: Locale,
    pub brighton: BrightonSettings,
    pub appearance: Appearance,
    // the whole window is drawn this much larger or smaller
    pub ui_scale: f32,
    // the editor text in points, the gutter follows it
    pub font_size: f32,
    pub line_numbers: bool,
    pub current_line: bool,
    // the colored banner at the end of a line that carries a diagnostic, the mark in the gutter stays
    pub inline_issues: bool,
    pub save_before_build: bool,
    // build jobs, 0 is one per cpu
    pub jobs: u32,
    // the shared object cache of meow
    pub cache: bool,
    // print every command line into the build log, like `meow build -v`
    pub verbose: bool,
    // with no project on the command line, open the last one
    pub reopen_last: bool,
    pub ui_font: UiFont,
    pub density: Density,
    pub show_status_bar: bool,
    pub show_breadcrumbs: bool,
    // long lines continue on the next row instead of running off to the right
    pub word_wrap: bool,
    // the tab key inserts this many spaces, 0 inserts a tab character
    pub tab_spaces: u8,
    // seconds after the last edit when an edited file is written, 0 never
    pub autosave_secs: u16,
    pub trim_on_save: bool,
    pub final_newline: bool,
    pub term_font_size: f32,
    // lines of history a new terminal keeps
    pub term_scrollback: u32,
    pub term_cursor: CursorStyle,
    pub clear_log_on_build: bool,
    pub open_log_on_build: bool,
    // after a failed build with errors, show the issue list
    pub focus_issues_on_failure: bool,
}

pub const UI_SCALE: (f32, f32) = (0.75, 1.75);
pub const FONT_SIZE: (f32, f32) = (9.0, 28.0);
pub const MAX_JOBS: u32 = 256;
pub const MAX_TAB_SPACES: u8 = 8;
pub const MAX_AUTOSAVE_SECS: u16 = 600;
pub const SCROLLBACK: (u32, u32) = (100, 100_000);

impl Default for Settings {
    fn default() -> Self {
        Settings {
            locale: Locale::English,
            appearance: Appearance::default(),
            brighton: BrightonSettings::default(),
            ui_scale: 1.0,
            font_size: 12.5,
            line_numbers: true,
            current_line: true,
            inline_issues: true,
            save_before_build: true,
            jobs: 0,
            cache: true,
            verbose: true,
            reopen_last: false,
            ui_font: UiFont::Rubik,
            density: Density::Regular,
            show_status_bar: true,
            show_breadcrumbs: true,
            word_wrap: false,
            tab_spaces: 0,
            autosave_secs: 0,
            trim_on_save: false,
            final_newline: false,
            term_font_size: 12.5,
            term_scrollback: 5000,
            term_cursor: CursorStyle::Block,
            clear_log_on_build: true,
            open_log_on_build: true,
            focus_issues_on_failure: true,
        }
    }
}

impl Settings {
    pub fn brighton_terminal_font_size(&self) -> f32 {
        self.brighton.terminal_font_size.unwrap_or(self.term_font_size)
    }
}

pub fn parse(text: &str) -> Settings {
    let mut s = Settings::default();
    let a = &mut s.appearance;
    for line in text.lines() {
        let Some((key, value)) = line.split_once('=') else { continue };
        match key.trim() {
            "brighton_source" => s.brighton.source = value.to_string(),
            "brighton_swift" => s.brighton.swift = value.to_string(),
            "brighton_storage" => s.brighton.storage = value.to_string(),
            "brighton_terminal_font_size" => {
                s.brighton.terminal_font_size = number(value, FONT_SIZE.0, FONT_SIZE.1);
            }
            "brighton_device_scale" => {
                if let Ok(scale) = value.trim().parse::<u8>() {
                    s.brighton.device_scale = scale.clamp(*BRIGHTON_DEVICE_SCALE.start(), *BRIGHTON_DEVICE_SCALE.end());
                }
            }
            "brighton_disk_gib" => {
                if let Ok(gib) = value.parse::<u8>() {
                    if BRIGHTON_DISK_GIB.contains(&gib) {
                        s.brighton.disk_gib = gib;
                    }
                }
            }
            "language" => s.locale = Locale::parse(value.trim()).unwrap_or(s.locale),
            "mode" => a.mode = Mode::parse(value.trim()).unwrap_or(a.mode),
            "design" => a.design = Design::parse(value.trim()).unwrap_or(a.design),
            "reduce_motion" => a.reduce_motion = flag(value).unwrap_or(a.reduce_motion),
            "backdrop_blur" => a.backdrop_blur = flag(value).unwrap_or(a.backdrop_blur),
            "hue" => a.hue = number(value, 0.0, 360.0).unwrap_or(a.hue),
            "saturation" => a.saturation = number(value, 0.0, 1.0).unwrap_or(a.saturation),
            "brightness" => a.brightness = number(value, 0.0, 1.0).unwrap_or(a.brightness),
            "ui_scale" => s.ui_scale = number(value, UI_SCALE.0, UI_SCALE.1).unwrap_or(s.ui_scale),
            "font_size" => s.font_size = number(value, FONT_SIZE.0, FONT_SIZE.1).unwrap_or(s.font_size),
            "line_numbers" => s.line_numbers = flag(value).unwrap_or(s.line_numbers),
            "current_line" => s.current_line = flag(value).unwrap_or(s.current_line),
            "inline_issues" => s.inline_issues = flag(value).unwrap_or(s.inline_issues),
            "save_before_build" => s.save_before_build = flag(value).unwrap_or(s.save_before_build),
            "jobs" => s.jobs = value.trim().parse::<u32>().map_or(s.jobs, |j| j.min(MAX_JOBS)),
            "cache" => s.cache = flag(value).unwrap_or(s.cache),
            "verbose" => s.verbose = flag(value).unwrap_or(s.verbose),
            "reopen_last" => s.reopen_last = flag(value).unwrap_or(s.reopen_last),
            "ui_font" => s.ui_font = UiFont::parse(value.trim()).unwrap_or(s.ui_font),
            "density" => s.density = Density::parse(value.trim()).unwrap_or(s.density),
            "show_status_bar" => s.show_status_bar = flag(value).unwrap_or(s.show_status_bar),
            "show_breadcrumbs" => s.show_breadcrumbs = flag(value).unwrap_or(s.show_breadcrumbs),
            "word_wrap" => s.word_wrap = flag(value).unwrap_or(s.word_wrap),
            "tab_spaces" => s.tab_spaces = value.trim().parse::<u32>().map_or(s.tab_spaces, |n| n.min(MAX_TAB_SPACES as u32) as u8),
            "autosave_secs" => s.autosave_secs = value.trim().parse::<u32>().map_or(s.autosave_secs, |n| n.min(MAX_AUTOSAVE_SECS as u32) as u16),
            "trim_on_save" => s.trim_on_save = flag(value).unwrap_or(s.trim_on_save),
            "final_newline" => s.final_newline = flag(value).unwrap_or(s.final_newline),
            "term_font_size" => s.term_font_size = number(value, FONT_SIZE.0, FONT_SIZE.1).unwrap_or(s.term_font_size),
            "term_scrollback" => s.term_scrollback = value.trim().parse::<u32>().map_or(s.term_scrollback, |n| n.clamp(SCROLLBACK.0, SCROLLBACK.1)),
            "term_cursor" => s.term_cursor = CursorStyle::parse(value.trim()).unwrap_or(s.term_cursor),
            "clear_log_on_build" => s.clear_log_on_build = flag(value).unwrap_or(s.clear_log_on_build),
            "open_log_on_build" => s.open_log_on_build = flag(value).unwrap_or(s.open_log_on_build),
            "focus_issues_on_failure" => s.focus_issues_on_failure = flag(value).unwrap_or(s.focus_issues_on_failure),
            _ => {}
        }
    }
    s
}

pub fn render(s: &Settings) -> String {
    let a = &s.appearance;
    format!(
        "language={}\nmode={}\ndesign={}\nreduce_motion={}\nbackdrop_blur={}\nhue={:.2}\nsaturation={:.3}\nbrightness={:.3}\nui_scale={:.2}\nfont_size={:.1}\nline_numbers={}\ncurrent_line={}\ninline_issues={}\nsave_before_build={}\njobs={}\ncache={}\nverbose={}\nreopen_last={}\nui_font={}\ndensity={}\nshow_status_bar={}\nshow_breadcrumbs={}\nword_wrap={}\ntab_spaces={}\nautosave_secs={}\ntrim_on_save={}\nfinal_newline={}\nterm_font_size={:.1}\nterm_scrollback={}\nterm_cursor={}\nclear_log_on_build={}\nopen_log_on_build={}\nfocus_issues_on_failure={}\nbrighton_source={}\nbrighton_swift={}\nbrighton_storage={}\nbrighton_disk_gib={}\nbrighton_device_scale={}\nbrighton_terminal_font_size={}\n",
        s.locale.code(),
        a.mode.word(),
        a.design.word(),
        a.reduce_motion,
        a.backdrop_blur,
        a.hue,
        a.saturation,
        a.brightness,
        s.ui_scale,
        s.font_size,
        s.line_numbers,
        s.current_line,
        s.inline_issues,
        s.save_before_build,
        s.jobs,
        s.cache,
        s.verbose,
        s.reopen_last,
        s.ui_font.word(),
        s.density.word(),
        s.show_status_bar,
        s.show_breadcrumbs,
        s.word_wrap,
        s.tab_spaces,
        s.autosave_secs,
        s.trim_on_save,
        s.final_newline,
        s.term_font_size,
        s.term_scrollback,
        s.term_cursor.word(),
        s.clear_log_on_build,
        s.open_log_on_build,
        s.focus_issues_on_failure,
        s.brighton.source,
        s.brighton.swift,
        s.brighton.storage,
        s.brighton.disk_gib,
        s.brighton.device_scale,
        s.brighton.terminal_font_size.map(|size| format!("{size:.1}")).unwrap_or_default(),
    )
}

// next to the recent list, MEOW_GUI_SETTINGS moves it
pub fn file() -> Option<PathBuf> {
    if let Some(p) = std::env::var_os("MEOW_GUI_SETTINGS") {
        return Some(PathBuf::from(p));
    }
    crate::project::state_dir().map(|d| d.join("settings"))
}

pub fn load(file: &Path) -> Settings {
    // a missing file is the first run, an unreadable one falls back to the defaults
    std::fs::read_to_string(file).map(|t| parse(&t)).unwrap_or_default()
}

pub fn save(file: &Path, s: &Settings) -> Result<(), String> {
    if let Some(dir) = file.parent() {
        std::fs::create_dir_all(dir).map_err(|e| format!("{}: {}", dir.display(), e))?;
    }
    let tmp = file.with_extension("tmp");
    std::fs::write(&tmp, render(s)).map_err(|e| format!("{}: {}", tmp.display(), e))?;
    std::fs::rename(&tmp, file).map_err(|e| format!("{}: {}", file.display(), e))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_default_accent_is_red() {
        let a = Appearance::default();
        let c = a.accent();
        assert_eq!(hex_of(a.hue, a.saturation, a.brightness), "BE342F");
        assert!(c.r() > 150 && c.g() < 70 && c.b() < 70, "{:?}", c);
    }

    #[test]
    fn hsv_corners() {
        assert_eq!(hsv_to_rgb(0.0, 1.0, 1.0), [1.0, 0.0, 0.0]);
        assert_eq!(hsv_to_rgb(120.0, 1.0, 1.0), [0.0, 1.0, 0.0]);
        assert_eq!(hsv_to_rgb(240.0, 1.0, 1.0), [0.0, 0.0, 1.0]);
        assert_eq!(hsv_to_rgb(77.0, 0.0, 0.5), [0.5, 0.5, 0.5]);
        // a hue past 360 wraps instead of leaving the table
        assert_eq!(hsv_to_rgb(360.0, 1.0, 1.0), hsv_to_rgb(0.0, 1.0, 1.0));
    }

    #[test]
    fn brightness_scales_the_value_and_black_stays_black() {
        assert_eq!(color(212.0, 0.76, 0.0), Color32::from_rgb(0, 0, 0));
        let full = color(212.0, 0.76, 1.0);
        let half = color(212.0, 0.76, 0.5);
        assert!(half.b() < full.b());
        // out of range input is held in range
        assert_eq!(color(212.0, 0.76, 7.0), full);
    }

    #[test]
    fn hex_round_trip_through_hue_saturation_brightness() {
        for i in 0..PRESETS.len() {
            let (h, s) = PRESETS[i];
            let hex = hex_of(h, s, 1.0);
            let (h2, s2, b2) = from_hex(&hex).unwrap();
            assert_eq!(hex_of(h2, s2, b2), hex, "preset {}", i);
        }
    }

    #[test]
    fn hex_input_is_checked_and_too_bright_colors_are_brought_down() {
        let (h, s, b) = from_hex("#BE342F").unwrap();
        assert!((h - 2.0).abs() < 1.0 && (s - 0.75).abs() < 0.01 && (b - 1.0).abs() < 0.01, "{} {} {}", h, s, b);
        let (_, s, b) = from_hex("ffffff").unwrap();
        assert_eq!((s, b), (0.0, 1.0));
        assert_eq!(from_hex("000000"), Some((0.0, 0.0, 0.0)));
        for bad in ["", "#fff", "#12345", "#1234567", "#gg0000", "12 456", "#+1+2+3"] {
            assert_eq!(from_hex(bad), None, "{:?}", bad);
        }
    }

    #[test]
    fn every_preset_is_distinct_and_in_range() {
        for (i, a) in PRESETS.iter().enumerate() {
            assert!((0.0..360.0).contains(&a.0) && (0.0..=1.0).contains(&a.1));
            assert!(PRESETS.iter().skip(i + 1).all(|b| b != a));
        }
    }

    #[test]
    fn defaults_keep_the_behaviour_the_app_had_before_there_were_settings() {
        let s = Settings::default();
        assert!(s.save_before_build && s.cache && s.verbose && s.line_numbers && s.current_line && s.inline_issues);
        assert_eq!((s.jobs, s.ui_scale, s.font_size, s.reopen_last), (0, 1.0, 12.5, false));
        assert_eq!(parse(""), s);
    }

    #[test]
    fn settings_text_round_trip() {
        let s = Settings {
            appearance: Appearance { mode: Mode::Light, hue: 337.0, saturation: 0.8, brightness: 0.6, design: Design::Xcode, reduce_motion: true, backdrop_blur: false },
            ui_scale: 1.25,
            font_size: 14.0,
            line_numbers: false,
            current_line: false,
            inline_issues: false,
            save_before_build: false,
            jobs: 6,
            cache: false,
            verbose: false,
            reopen_last: true,
            ..Settings::default()
        };
        let b = parse(&render(&s));
        assert_eq!(b.appearance, s.appearance);
        assert!((b.appearance.hue - 337.0).abs() < 0.01 && (b.appearance.saturation - 0.8).abs() < 0.001);
        assert_eq!((b.ui_scale, b.font_size, b.jobs), (1.25, 14.0, 6));
        assert!(!b.line_numbers && !b.current_line && !b.inline_issues && !b.save_before_build && !b.cache && !b.verbose && b.reopen_last);
    }

    #[test]
    fn unknown_damaged_and_out_of_range_lines_are_held_back() {
        let junk = "mode=sepia\nhue=abc\nfont=big\nnonsense\nsaturation=NaN\nbrightness=inf\nline_numbers=maybe\njobs=-3\nui_scale=wide\n";
        assert_eq!(parse(junk), Settings::default());
        let s = parse("hue=9999\nsaturation=-4\nbrightness=3\nui_scale=50\nfont_size=1\njobs=99999\n");
        let a = s.appearance;
        assert_eq!((a.hue, a.saturation, a.brightness), (360.0, 0.0, 1.0));
        assert_eq!((s.ui_scale, s.font_size, s.jobs), (UI_SCALE.1, FONT_SIZE.0, MAX_JOBS));
    }

    #[test]
    fn a_file_from_before_the_other_settings_existed_still_loads() {
        let s = parse("mode=dark\nhue=135\nsaturation=0.58\nbrightness=1\n");
        assert_eq!(s.appearance.mode, Mode::Dark);
        assert_eq!(Settings { appearance: Appearance::default(), ..s }, Settings { appearance: Appearance::default(), ..Settings::default() });
    }

    #[test]
    fn every_new_setting_survives_the_file() {
        let s = Settings {
            ui_font: UiFont::System,
            density: Density::Comfortable,
            show_status_bar: false,
            show_breadcrumbs: false,
            word_wrap: true,
            tab_spaces: 4,
            autosave_secs: 30,
            trim_on_save: true,
            final_newline: true,
            term_font_size: 14.0,
            term_scrollback: 20000,
            term_cursor: CursorStyle::Bar,
            clear_log_on_build: false,
            open_log_on_build: false,
            focus_issues_on_failure: false,
            ..Settings::default()
        };
        assert_eq!(parse(&render(&s)), s);
    }

    #[test]
    fn the_new_settings_are_bounded_and_unknown_words_are_ignored() {
        let s = parse("tab_spaces=200\nautosave_secs=99999\nterm_scrollback=5\nterm_font_size=1\nui_font=comic\ndensity=tiny\nterm_cursor=beam\nword_wrap=yes\n");
        assert_eq!((s.tab_spaces, s.autosave_secs, s.term_scrollback), (MAX_TAB_SPACES, MAX_AUTOSAVE_SECS, SCROLLBACK.0));
        assert_eq!(s.term_font_size, FONT_SIZE.0);
        assert_eq!((s.ui_font, s.density, s.term_cursor, s.word_wrap), (UiFont::Rubik, Density::Regular, CursorStyle::Block, false));
        let s = parse("tab_spaces=-1\nautosave_secs=x\nterm_scrollback=1e9\n");
        assert_eq!((s.tab_spaces, s.autosave_secs, s.term_scrollback), (0, 0, 5000));
    }

    #[test]
    fn the_words_of_a_choice_round_trip_and_the_density_grows() {
        for d in Density::ALL {
            assert_eq!(Density::parse(d.word()), Some(*d));
        }
        for c in CursorStyle::ALL {
            assert_eq!(CursorStyle::parse(c.word()), Some(*c));
        }
        for f in UiFont::ALL {
            assert_eq!(UiFont::parse(f.word()), Some(*f));
        }
        assert!(Density::Compact.row_height() < Density::Regular.row_height() && Density::Regular.row_height() < Density::Comfortable.row_height());
        assert!(Density::Compact.gap() < Density::Comfortable.gap());
    }

    #[test]
    fn save_then_load_and_a_missing_file() {
        let d = std::env::temp_dir().join(format!("meow-settings-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        let f = d.join("state/settings");
        assert_eq!(load(&f), Settings::default());
        let s = Settings { jobs: 3, reopen_last: true, appearance: Appearance { mode: Mode::Dark, ..Appearance::default() }, ..Settings::default() };
        save(&f, &s).unwrap();
        let back = load(&f);
        assert_eq!((back.jobs, back.reopen_last, back.appearance.mode), (3, true, Mode::Dark));
        assert!(!d.join("state/settings.tmp").exists());
        std::fs::remove_dir_all(&d).unwrap();
    }
}

#[cfg(test)]
mod brighton_terminal_tests {
    use super::*;

    #[test]
    fn emulator_font_inherits_existing_terminal_size_until_overridden() {
        let old = parse("term_font_size=15.5\n");
        assert_eq!(old.brighton_terminal_font_size(), 15.5);
        assert_eq!(parse(&render(&old)).brighton_terminal_font_size(), 15.5);
        let explicit = parse("term_font_size=15.5\nbrighton_terminal_font_size=20.5\n");
        let explicit = parse(&render(&explicit));
        assert_eq!(explicit.term_font_size, 15.5);
        assert_eq!(explicit.brighton_terminal_font_size(), 20.5);
        assert_eq!(parse("brighton_terminal_font_size=99\n").brighton_terminal_font_size(), FONT_SIZE.1);
    }
}
