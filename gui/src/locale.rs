use crate::theme::Palette;
use eframe::egui::{self, pos2, vec2, Align2, Color32, FontId, Rect, Shape, Stroke, Ui};
use std::cell::Cell;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Locale {
    #[default]
    English,
    Russian,
    Chinese,
    Japanese,
}

impl Locale {
    const ALL: [Self; 4] = [Self::English, Self::Russian, Self::Chinese, Self::Japanese];

    pub fn code(self) -> &'static str {
        match self {
            Self::English => "en",
            Self::Russian => "ru",
            Self::Chinese => "zh-CN",
            Self::Japanese => "ja",
        }
    }

    pub fn parse(code: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|locale| locale.code() == code)
    }

    fn name(self) -> &'static str {
        match self {
            Self::English => "English",
            Self::Russian => "Русский",
            Self::Chinese => "简体中文",
            Self::Japanese => "日本語",
        }
    }

    fn badge(self) -> (&'static str, Color32) {
        match self {
            Self::English => ("EN", Color32::from_rgb(50, 93, 154)),
            Self::Russian => ("Я", Color32::from_rgb(112, 62, 155)),
            Self::Chinese => ("中", Color32::from_rgb(157, 57, 48)),
            Self::Japanese => ("あ", Color32::from_rgb(38, 112, 105)),
        }
    }
}

thread_local! {
    static CURRENT: Cell<Locale> = const { Cell::new(Locale::English) };
}

// scope the locale to a gui frame so other windows and worker threads keep their own state
pub struct FrameLocale(Locale);

pub fn enter(locale: Locale) -> FrameLocale {
    FrameLocale(CURRENT.replace(locale))
}

impl Drop for FrameLocale {
    fn drop(&mut self) {
        CURRENT.set(self.0);
    }
}

pub fn tr(source: &str) -> &str {
    translate(CURRENT.get(), source)
}

macro_rules! messages {
    ($($en:literal, $ru:literal, $zh:literal, $ja:literal;)+) => {
        fn translate(locale: Locale, source: &str) -> &str {
            match source {
                $($en => match locale {
                    Locale::English => $en,
                    Locale::Russian => $ru,
                    Locale::Chinese => $zh,
                    Locale::Japanese => $ja,
                },)+
                _ => source,
            }
        }

        #[cfg(test)]
        pub const SOURCES: &[&str] = &[$($en),+];
    };
}

include!("messages.rs");

fn paint_badge(ui: &mut Ui, locale: Locale) {
    let (mark, fill) = locale.badge();
    let (rect, _) = ui.allocate_exact_size(vec2(27.0, 25.0), egui::Sense::hover());
    let at = |x, y| pos2(rect.left() + x, rect.top() + y);
    let painter = ui.painter();
    painter.add(Shape::convex_polygon(vec![at(2.0, 12.0), at(3.0, 2.0), at(13.0, 10.0)], fill, Stroke::NONE));
    painter.add(Shape::convex_polygon(vec![at(14.0, 10.0), at(24.0, 2.0), at(25.0, 12.0)], fill, Stroke::NONE));
    painter.rect_filled(Rect::from_min_max(at(2.0, 7.0), at(25.0, 24.0)), 6.0, fill);
    painter.text(at(13.5, 15.5), Align2::CENTER_CENTER, mark, FontId::proportional(11.0), Color32::WHITE);
}

pub fn picker(ui: &mut Ui, locale: &mut Locale) -> bool {
    let old = *locale;
    ui.horizontal(|ui| {
        paint_badge(ui, old);
        egui::ComboBox::from_id_salt("interface-language")
            .selected_text(old.name())
            .width(132.0)
            .show_ui(ui, |ui| {
                ui.visuals_mut().selection.bg_fill = Palette::of(ui).accent_soft;
                for choice in Locale::ALL {
                    ui.horizontal(|ui| {
                        paint_badge(ui, choice);
                        if ui.selectable_label(*locale == choice, choice.name()).clicked() {
                            *locale = choice;
                            ui.close();
                        }
                    });
                }
            });
    });
    old != *locale
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::settings::{self, Settings};

    #[test]
    fn language_is_saved_and_unknown_codes_use_english() {
        for locale in Locale::ALL {
            let settings = Settings { locale, ..Settings::default() };
            assert_eq!(settings::parse(&settings::render(&settings)).locale, locale);
        }
        assert_eq!(settings::parse("language=unknown").locale, Locale::English);
    }

    #[test]
    fn changing_the_language_changes_labels_for_the_frame() {
        let _ru = enter(Locale::Russian);
        assert_eq!(tr("Settings"), "Настройки");
        {
            let _ja = enter(Locale::Japanese);
            assert_eq!(tr("Settings"), "設定");
            assert_eq!(tr("project-name.toml"), "project-name.toml");
        }
        assert_eq!(tr("Settings"), "Настройки");
    }

    #[test]
    fn bundled_fonts_cover_every_translated_label_and_picker_icon() {
        let ctx = egui::Context::default();
        for locale in Locale::ALL {
            for ui_font in crate::settings::UiFont::ALL {
                let settings = Settings { locale, ui_font: *ui_font, ..Settings::default() };
                crate::theme::install(&ctx, &settings);
                ctx.run_ui(Default::default(), |ui| {
                    let font = FontId::proportional(13.0);
                    ui.fonts_mut(|fonts| {
                        for text in SOURCES.iter().map(|source| translate(locale, source))
                            .chain(Locale::ALL.iter().flat_map(|locale| [locale.name(), locale.badge().0]))
                        {
                            for ch in text.chars() {
                                assert!(fonts.has_glyph(&font, ch), "{locale:?}: missing {ch} in {text}");
                            }
                        }
                    });
                }).drop_without_applying_deltas();
            }
        }
    }
}
