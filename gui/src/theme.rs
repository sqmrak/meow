use crate::icons;
use crate::material;
use crate::settings::{Appearance, Density, Design, Mode, Settings, UiFont};
use eframe::egui::{self, Color32, CornerRadius, FontData, FontDefinitions, FontFamily, FontId, Id, Stroke, TextStyle, Theme, ThemePreference};
use std::cell::{Cell, RefCell};
use std::sync::Arc;

#[derive(Clone, Copy)]
pub struct Syntax {
    pub plain: Color32,
    pub keyword: Color32,
    pub string: Color32,
    pub number: Color32,
    pub comment: Color32,
    pub ty: Color32,
    pub func: Color32,
    pub preproc: Color32,
    pub attr: Color32,
    pub key: Color32,
}

// the design in use, read by the icons, the motion and the layout, which have no palette at hand
// (the ui runs on one thread, and a test that draws the xcode design must not change another test's)
thread_local! {
    static XCODE: Cell<bool> = const { Cell::new(false) };
}

pub fn xcode() -> bool {
    XCODE.with(|x| x.get())
}

#[derive(Clone, Copy)]
pub struct Palette {
    pub dark: bool,
    pub xcode: bool,
    // the navigator and the inspector, one step off the editor in the xcode design
    pub sidebar: Color32,
    // folders in the navigator
    pub folder: Color32,
    // behind the cards and in the toolbar
    pub window: Color32,
    // the surface of every panel
    pub card: Color32,
    pub field: Color32,
    pub border: Color32,
    pub text: Color32,
    pub dim: Color32,
    pub faint: Color32,
    pub accent: Color32,
    pub on_accent: Color32,
    // a selected row, the secondary container of the scheme
    pub accent_soft: Color32,
    pub on_accent_soft: Color32,
    pub primary_container: Color32,
    pub on_primary_container: Color32,
    pub tertiary: Color32,
    pub tertiary_container: Color32,
    pub on_tertiary_container: Color32,
    pub error_container: Color32,
    pub on_error_container: Color32,
    // surfaces of dialogs and menus, above the cards
    pub raised: Color32,
    pub raised_high: Color32,
    pub hover: Color32,
    pub error: Color32,
    pub warning: Color32,
    pub success: Color32,
    pub current_line: Color32,
    pub syntax: Syntax,
}

const fn rgb(r: u8, g: u8, b: u8) -> Color32 {
    Color32::from_rgb(r, g, b)
}

fn alpha(c: Color32, a: u8) -> Color32 {
    Color32::from_rgba_unmultiplied(c.r(), c.g(), c.b(), a)
}

fn c(v: material::Rgb) -> Color32 {
    rgb(v[0], v[1], v[2])
}

thread_local! {
    // the scheme of one accent takes some hundreds of cam16 solves, the window asks for it on every widget
    static MEMO: RefCell<Option<(Color32, bool, [Palette; 2])>> = const { RefCell::new(None) };
}

impl Palette {
    pub fn new(dark: bool, accent: Color32) -> Palette {
        let xcode = xcode();
        let pair = MEMO.with(|m| {
            let mut m = m.borrow_mut();
            match &*m {
                Some((seed, x, pair)) if *seed == accent && *x == xcode => *pair,
                _ => {
                    let pair = [Palette::build(false, accent, xcode), Palette::build(true, accent, xcode)];
                    *m = Some((accent, xcode, pair));
                    pair
                }
            }
        });
        pair[dark as usize]
    }

    fn build(dark: bool, accent: Color32, xcode: bool) -> Palette {
        if xcode {
            return Palette::xcode_look(dark, accent);
        }
        let m = material::scheme([accent.r(), accent.g(), accent.b()], dark);
        let (error, warning, success, syntax) = if dark {
            (
                c(m.error),
                rgb(0xe5, 0xb5, 0x3d),
                rgb(0x3f, 0xb9, 0x50),
                Syntax {
                    plain: rgb(0xd4, 0xd4, 0xd4),
                    keyword: rgb(0x56, 0x9c, 0xd6),
                    string: rgb(0xce, 0x91, 0x78),
                    number: rgb(0xb5, 0xce, 0xa8),
                    comment: rgb(0x6a, 0x99, 0x55),
                    ty: rgb(0x4e, 0xc9, 0xb0),
                    func: rgb(0xdc, 0xdc, 0xaa),
                    preproc: rgb(0xc5, 0x86, 0xc0),
                    attr: rgb(0x9c, 0xdc, 0xfe),
                    key: rgb(0x9c, 0xdc, 0xfe),
                },
            )
        } else {
            (
                c(m.error),
                rgb(0xb7, 0x79, 0x1f),
                rgb(0x1a, 0x7f, 0x37),
                Syntax {
                    plain: rgb(0x1f, 0x23, 0x28),
                    keyword: rgb(0x00, 0x00, 0xff),
                    string: rgb(0xa3, 0x15, 0x15),
                    number: rgb(0x09, 0x86, 0x58),
                    comment: rgb(0x00, 0x80, 0x00),
                    ty: rgb(0x26, 0x7f, 0x99),
                    func: rgb(0x79, 0x5e, 0x26),
                    preproc: rgb(0xaf, 0x00, 0xdb),
                    attr: rgb(0x00, 0x10, 0x80),
                    key: rgb(0x00, 0x10, 0x80),
                },
            )
        };
        let ink = c(m.on_surface);
        Palette {
            dark,
            xcode: false,
            sidebar: c(m.surface_container_low),
            folder: c(m.primary),
            window: c(m.surface),
            card: c(m.surface_container_low),
            field: c(m.surface_container_highest),
            border: c(m.outline_variant),
            text: ink,
            dim: c(m.on_surface_variant),
            faint: c(m.outline),
            accent: c(m.primary),
            on_accent: c(m.on_primary),
            accent_soft: c(m.secondary_container),
            on_accent_soft: c(m.on_secondary_container),
            primary_container: c(m.primary_container),
            on_primary_container: c(m.on_primary_container),
            tertiary: c(m.tertiary),
            tertiary_container: c(m.tertiary_container),
            on_tertiary_container: c(m.on_tertiary_container),
            error_container: c(m.error_container),
            on_error_container: c(m.on_error_container),
            raised: c(m.surface_container),
            raised_high: c(m.surface_container_high),
            // the state layer of material: the content color at 8 percent
            hover: alpha(ink, 0x14),
            error,
            warning,
            success,
            current_line: alpha(ink, if dark { 0x0b } else { 0x08 }),
            syntax,
        }
    }

    // the colors of xcode: flat grays, the accent as the selection, the default syntax theme
    fn xcode_look(dark: bool, accent: Color32) -> Palette {
        let m = material::scheme([accent.r(), accent.g(), accent.b()], dark);
        let g = |v: u32| rgb((v >> 16) as u8, (v >> 8) as u8, v as u8);
        let (window, sidebar, card, raised, raised_high, field, border, text, dim, faint) = if dark {
            (g(0x333337), g(0x28282c), g(0x1f1f24), g(0x2f2f33), g(0x3a3a3e), g(0x3a3a3f), g(0x141416), g(0xe4e4e6), g(0xa0a0a6), g(0x6c6c72))
        } else {
            (g(0xececed), g(0xf3f3f5), g(0xffffff), g(0xfafafa), g(0xffffff), g(0xe6e6e8), g(0xd2d2d5), g(0x1d1d1f), g(0x6e6e73), g(0xa6a6ab))
        };
        let soft = widgets_mix(sidebar, accent, if dark { 0.5 } else { 0.28 });
        let linear = egui::Rgba::from(accent);
        let luminance = 0.2126 * linear.r() + 0.7152 * linear.g() + 0.0722 * linear.b();
        let syntax = if dark {
            Syntax { plain: g(0xdfdfe0), keyword: g(0xfc5fa3), string: g(0xfc6a5d), number: g(0xd0bf69), comment: g(0x6c7986), ty: g(0x5dd8ff), func: g(0x67b7a4), preproc: g(0xfd8f3f), attr: g(0xcc9768), key: g(0x5dd8ff) }
        } else {
            Syntax { plain: g(0x1d1d1f), keyword: g(0xad3da4), string: g(0xd12f1b), number: g(0x272ad8), comment: g(0x5d6c79), ty: g(0x3e8087), func: g(0x4b21b0), preproc: g(0x78492a), attr: g(0x815f03), key: g(0x3e8087) }
        };
        Palette {
            dark,
            xcode: true,
            sidebar,
            folder: if dark { g(0xa49ad4) } else { g(0x7f73b8) },
            window,
            card,
            field,
            border,
            text,
            dim,
            faint,
            accent,
            on_accent: if luminance > 0.179 { Color32::BLACK } else { Color32::WHITE },
            accent_soft: soft,
            on_accent_soft: text,
            primary_container: soft,
            on_primary_container: text,
            tertiary: c(m.tertiary),
            tertiary_container: c(m.tertiary_container),
            on_tertiary_container: c(m.on_tertiary_container),
            error_container: c(m.error_container),
            on_error_container: c(m.on_error_container),
            raised,
            raised_high,
            hover: alpha(text, 0x14),
            error: if dark { g(0xff5f57) } else { g(0xd70015) },
            warning: if dark { g(0xffb340) } else { g(0xc96a00) },
            success: if dark { g(0x32d74b) } else { g(0x24a148) },
            current_line: alpha(text, if dark { 0x0d } else { 0x09 }),
            syntax,
        }
    }

    pub fn of(ui: &egui::Ui) -> Palette {
        let accent = ui.ctx().data(|d| d.get_temp::<Color32>(accent_id())).unwrap_or_else(|| Appearance::default().accent());
        Palette::new(ui.visuals().dark_mode, accent)
    }

    // for code that has a context and no ui yet
    pub fn of_ctx(ctx: &egui::Context) -> Palette {
        let accent = ctx.data(|d| d.get_temp::<Color32>(accent_id())).unwrap_or_else(|| Appearance::default().accent());
        Palette::new(ctx.theme() == Theme::Dark, accent)
    }
}

fn widgets_mix(a: Color32, b: Color32, t: f32) -> Color32 {
    crate::widgets::mix(a, b, t)
}

fn accent_id() -> Id {
    Id::unique("meow-accent")
}

fn visuals(p: &Palette) -> egui::Visuals {
    let mut v = if p.dark { egui::Visuals::dark() } else { egui::Visuals::light() };
    v.panel_fill = p.window;
    v.window_fill = p.raised;
    v.extreme_bg_color = p.field;
    v.faint_bg_color = p.hover;
    v.code_bg_color = p.field;
    v.hyperlink_color = p.accent;
    // material 3 shapes: dialogs extra large, menus and fields medium
    v.window_corner_radius = CornerRadius::same(if p.xcode { 10 } else { 28 });
    v.menu_corner_radius = CornerRadius::same(if p.xcode { 7 } else { 14 });
    v.window_stroke = Stroke::NONE;
    v.popup_shadow = egui::epaint::Shadow { offset: [0, 6], blur: 18, spread: 0, color: Color32::from_black_alpha(if p.dark { 110 } else { 46 }) };
    v.selection.bg_fill = alpha(p.accent, 0x55);
    v.selection.stroke = Stroke::new(1.0, p.accent);
    v.text_cursor.stroke = Stroke::new(1.5, p.accent);
    v.widgets.noninteractive.fg_stroke = Stroke::new(1.0, p.text);
    v.widgets.noninteractive.bg_stroke = Stroke::new(1.0, p.border);
    for w in [&mut v.widgets.inactive, &mut v.widgets.hovered, &mut v.widgets.active, &mut v.widgets.open] {
        w.corner_radius = CornerRadius::same(if p.xcode { 5 } else { 12 });
        w.fg_stroke = Stroke::new(1.0, p.text);
        w.expansion = 0.0;
    }
    v.widgets.inactive.weak_bg_fill = p.field;
    v.widgets.inactive.bg_fill = p.field;
    v.widgets.inactive.bg_stroke = Stroke::NONE;
    v.widgets.hovered.weak_bg_fill = p.raised_high;
    v.widgets.hovered.bg_fill = p.raised_high;
    v.widgets.hovered.bg_stroke = Stroke::NONE;
    v.widgets.active.weak_bg_fill = p.accent_soft;
    v.widgets.active.bg_fill = p.accent_soft;
    v.widgets.active.bg_stroke = Stroke::new(1.0, p.accent);
    v.widgets.open.weak_bg_fill = p.raised_high;
    v
}

fn read_first(paths: &[&str]) -> Option<Vec<u8>> {
    paths.iter().find_map(|p| std::fs::read(p).ok())
}

// rubik is bundled and leads the interface font, the egui fonts stay behind it for the glyphs rubik lacks.
// the code panel keeps a monospace font: a system one when there is one, the bundled egui one otherwise.
// the icons are a font of their own
const RUBIK: &[u8] = include_bytes!("../assets/Rubik-Regular.ttf");

fn fonts(settings: &Settings) -> FontDefinitions {
    let mut defs = FontDefinitions::default();
    if settings.ui_font == UiFont::Rubik {
        defs.font_data.insert("rubik".to_string(), Arc::new(FontData::from_static(RUBIK)));
        if let Some(list) = defs.families.get_mut(&FontFamily::Proportional) {
            list.insert(0, "rubik".to_string());
        }
    }
    let cjk = match settings.locale {
        crate::locale::Locale::Japanese => include_bytes!("../assets/MeowSans-JP.otf").as_slice(),
        _ => include_bytes!("../assets/MeowSans-SC.otf").as_slice(),
    };
    defs.font_data.insert("meow-cjk".into(), Arc::new(FontData::from_static(cjk)));
    for family in [FontFamily::Proportional, FontFamily::Monospace] {
        defs.families.entry(family).or_default().push("meow-cjk".into());
    }
    let mono = read_first(&[
        "/usr/share/fonts/TTF/JetBrainsMonoNerdFontMono-Regular.ttf",
        "/usr/share/fonts/TTF/JetBrainsMono-Regular.ttf",
        "/usr/share/fonts/noto/NotoSansMono-Regular.ttf",
        "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
        "C:\\Windows\\Fonts\\consola.ttf",
    ]);
    if let Some(bytes) = mono {
        defs.font_data.insert("meow-mono".to_string(), Arc::new(FontData::from_owned(bytes)));
        if let Some(list) = defs.families.get_mut(&FontFamily::Monospace) {
            list.insert(0, "meow-mono".to_string());
        }
    }
    defs.font_data.insert(icons::PHOSPHOR.to_string(), Arc::new(FontData::from_static(icons::PHOSPHOR_FONT)));
    defs.families.insert(FontFamily::Name(icons::PHOSPHOR.into()), vec![icons::PHOSPHOR.to_string()]);
    defs.font_data.insert(icons::PHOSPHOR_FILL.to_string(), Arc::new(FontData::from_static(icons::PHOSPHOR_FILL_FONT)));
    defs.families.insert(FontFamily::Name(icons::PHOSPHOR_FILL.into()), vec![icons::PHOSPHOR_FILL.to_string()]);
    defs.font_data.insert(icons::FAMILY.to_string(), Arc::new(FontData::from_static(icons::FONT)));
    defs.families.insert(FontFamily::Name(icons::FAMILY.into()), vec![icons::FAMILY.to_string()]);
    defs
}

pub const IMAGE_FILTER: egui::TextureOptions = egui::TextureOptions {
    mipmap_mode: Some(egui::TextureFilter::Linear),
    ..egui::TextureOptions::LINEAR
};

pub fn install(ctx: &egui::Context, settings: &Settings) {
    ctx.set_fonts(fonts(settings));
    for theme in [Theme::Dark, Theme::Light] {
        ctx.style_mut_of(theme, |s| {
            s.spacing.item_spacing = egui::vec2(6.0, 4.0);
            s.spacing.button_padding = egui::vec2(10.0, 4.0);
            s.spacing.interact_size.y = 24.0;
            s.text_styles = [
                (TextStyle::Small, FontId::new(12.0, FontFamily::Proportional)),
                (TextStyle::Body, FontId::new(14.0, FontFamily::Proportional)),
                (TextStyle::Button, FontId::new(14.0, FontFamily::Proportional)),
                (TextStyle::Heading, FontId::new(17.0, FontFamily::Proportional)),
                (TextStyle::Monospace, FontId::new(12.5, FontFamily::Monospace)),
            ]
            .into();
        });
    }
    apply(ctx, &settings.appearance);
    set_density(ctx, settings.density);
}

// the mode and the accent take effect at once, the visuals of both themes are rebuilt
pub fn apply(ctx: &egui::Context, a: &Appearance) {
    XCODE.with(|x| x.set(a.design == Design::Xcode));
    ctx.data_mut(|d| d.insert_temp(Id::unique("meow-backdrop-blur"), a.backdrop_blur));
    ctx.set_theme(match a.mode {
        Mode::System => ThemePreference::System,
        Mode::Dark => ThemePreference::Dark,
        Mode::Light => ThemePreference::Light,
    });
    let accent = a.accent();
    ctx.data_mut(|d| d.insert_temp(accent_id(), accent));
    for (theme, dark) in [(Theme::Dark, true), (Theme::Light, false)] {
        let p = Palette::new(dark, accent);
        ctx.style_mut_of(theme, |style| {
            style.visuals = visuals(&p);
            style.animation_time = if a.reduce_motion { 0.0 } else { 0.14 };
            if p.xcode {
                // the default handle uses the same fill as the track
                style.spacing.scroll = egui::style::ScrollStyle {
                    bar_width: 9.0,
                    bar_inner_margin: 2.0,
                    bar_outer_margin: 2.0,
                    handle_min_length: 24.0,
                    foreground_color: true,
                    ..egui::style::ScrollStyle::solid()
                };
            } else {
                style.spacing.scroll = egui::style::ScrollStyle {
                    bar_width: 8.0,
                    ..egui::style::ScrollStyle::floating()
                };
            }
        });
    }
    ctx.request_repaint();
}

pub fn backdrop_blur(ctx: &egui::Context) -> bool {
    ctx.data(|d| d.get_temp::<bool>(Id::unique("meow-backdrop-blur"))).unwrap_or(true)
}

fn row_id() -> Id {
    Id::unique("meow-row-height")
}

// the height of a row of a navigator, from the density
pub fn row_height(ui: &egui::Ui) -> f32 {
    ui.ctx().data(|d| d.get_temp::<f32>(row_id())).unwrap_or_else(|| Density::Regular.row_height())
}

pub fn set_density(ctx: &egui::Context, density: Density) {
    ctx.data_mut(|d| d.insert_temp(row_id(), density.row_height()));
    for theme in [Theme::Dark, Theme::Light] {
        ctx.style_mut_of(theme, |s| s.spacing.item_spacing.y = density.gap());
    }
    ctx.request_repaint();
}

// the font of the interface is rebuilt only when it changed, the fonts are loaded again
pub fn set_ui_font(ctx: &egui::Context, settings: &Settings) {
    ctx.set_fonts(fonts(settings));
}
