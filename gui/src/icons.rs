use eframe::egui::{pos2, vec2, Align2, Color32, FontFamily, FontId, Painter, Rect, RichText, Stroke, StrokeKind};

// google material icons (outlined), apache 2.0, see assets/LICENSE-material-icons
pub const FAMILY: &str = "material-icons";
pub const FONT: &[u8] = include_bytes!("../assets/MaterialIconsOutlined-Regular.otf");

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Icon {
    Play,
    Stop,
    Folder,
    FolderOpen,
    Doc,
    Target,
    Layers,
    Terminal,
    Package,
    Check,
    ChevronRight,
    ChevronDown,
    SidebarLeft,
    SidebarRight,
    PanelBottom,
    Warning,
    Error,
    List,
    Clean,
    Close,
    Dot,
    Palette,
    Tree,
    Settings,
    Code,
    Build,
    Add,
    Keyboard,
    Image,
    Data,
    Article,
    Info,
    Back,
    Forward,
    Link,
    Tag,
    Memory,
    Computer,
    Person,
    Favorite,
    Shield,
    Bolt,
    Hub,
    Public,
    Search,
    Draw,
    OpenInNew,
    Handyman,
}

impl Icon {
    // codepoints from MaterialIconsOutlined-Regular.codepoints
    pub fn glyph(self) -> char {
        let code = match self {
            Icon::Play => 0xe037,
            Icon::Stop => 0xe047,
            Icon::Folder => 0xe2c7,
            Icon::FolderOpen => 0xe2c8,
            Icon::Doc => 0xe873,
            Icon::Target => 0xe39e,
            Icon::Layers => 0xe53b,
            Icon::Terminal => 0xeb8e,
            Icon::Package => 0xe1a1,
            Icon::Check => 0xe5ca,
            Icon::ChevronRight => 0xe5cc,
            Icon::ChevronDown => 0xe5cf,
            Icon::SidebarLeft => 0xe949,
            Icon::SidebarRight => 0xf114,
            Icon::PanelBottom => 0xe06c,
            Icon::Warning => 0xe002,
            Icon::Error => 0xe000,
            Icon::List => 0xe241,
            Icon::Clean => 0xf0ff,
            Icon::Close => 0xe5cd,
            Icon::Dot => 0xef4a,
            Icon::Palette => 0xe40a,
            Icon::Tree => 0xe97a,
            Icon::Settings => 0xe8b8,
            Icon::Code => 0xe86f,
            Icon::Build => 0xe869,
            Icon::Add => 0xe145,
            Icon::Keyboard => 0xe312,
            Icon::Image => 0xe3f4,
            Icon::Data => 0xead3,
            Icon::Article => 0xef42,
            Icon::Info => 0xe88e,
            Icon::Back => 0xe5c4,
            Icon::Forward => 0xe5c8,
            Icon::Link => 0xe157,
            Icon::Tag => 0xe9ef,
            Icon::Memory => 0xe322,
            Icon::Computer => 0xe30a,
            Icon::Person => 0xe7fd,
            Icon::Favorite => 0xe87e,
            Icon::Shield => 0xe9e0,
            Icon::Bolt => 0xea0b,
            Icon::Hub => 0xe9f4,
            Icon::Public => 0xe80b,
            Icon::Search => 0xe8b6,
            Icon::Draw => 0xe746,
            Icon::OpenInNew => 0xe89e,
            Icon::Handyman => 0xf10b,
        };
        char::from_u32(code).expect("material codepoints are valid scalar values")
    }
}

// the same icons from phosphor, the glyphs the xcode design uses. codepoints from the style.css of phosphor
pub const PHOSPHOR: &str = "phosphor";
pub const PHOSPHOR_FILL: &str = "phosphor-fill";
pub const PHOSPHOR_FONT: &[u8] = include_bytes!("../assets/Phosphor-Regular.ttf");
pub const PHOSPHOR_FILL_FONT: &[u8] = include_bytes!("../assets/Phosphor-Fill.ttf");

impl Icon {
    pub fn phosphor(self) -> char {
        let code = match self {
            Icon::Play => 0xe3d0,
            Icon::Stop => 0xe46c,
            Icon::Folder => 0xe24a,
            Icon::FolderOpen => 0xe256,
            Icon::Doc => 0xe230,
            Icon::Target => 0xe47c,
            Icon::Layers => 0xe466,
            Icon::Terminal => 0xe47e,
            Icon::Package => 0xe390,
            Icon::Check => 0xe182,
            Icon::ChevronRight => 0xe13a,
            Icon::ChevronDown => 0xe136,
            Icon::SidebarLeft => 0xec24,
            Icon::SidebarRight => 0xe462,
            Icon::PanelBottom => 0xeb16,
            Icon::Warning => 0xe4e0,
            Icon::Error => 0xe4f8,
            Icon::List => 0xe2f2,
            Icon::Clean => 0xec54,
            Icon::Close => 0xe4f6,
            Icon::Dot => 0xe18a,
            Icon::Palette => 0xe6c8,
            Icon::Tree => 0xe67c,
            Icon::Settings => 0xe270,
            Icon::Code => 0xe1bc,
            Icon::Build => 0xe80e,
            Icon::Add => 0xe3d4,
            Icon::Keyboard => 0xe2d8,
            Icon::Image => 0xe2ca,
            Icon::Data => 0xe860,
            Icon::Article => 0xe0a8,
            Icon::Info => 0xe2ce,
            Icon::Back => 0xe138,
            Icon::Forward => 0xe13a,
            Icon::Link => 0xe2e2,
            Icon::Tag => 0xe478,
            Icon::Memory => 0xe610,
            Icon::Computer => 0xe560,
            Icon::Person => 0xe4c2,
            Icon::Favorite => 0xe2a8,
            Icon::Shield => 0xe40a,
            Icon::Bolt => 0xe2de,
            Icon::Hub => 0xeb58,
            Icon::Public => 0xe288,
            Icon::Search => 0xe30c,
            Icon::Draw => 0xe3ac,
            Icon::OpenInNew => 0xe5de,
            Icon::Handyman => 0xe5d4,
        };
        char::from_u32(code).expect("phosphor codepoints are valid scalar values")
    }
}

fn family(filled: bool) -> FontFamily {
    FontFamily::Name(match (crate::theme::xcode(), filled) {
        (true, true) => PHOSPHOR_FILL,
        (true, false) => PHOSPHOR,
        (false, _) => FAMILY,
    }.into())
}

fn glyph_of(icon: Icon) -> char {
    if crate::theme::xcode() {
        icon.phosphor()
    } else {
        icon.glyph()
    }
}

// size is the font size of the glyph, the icon is centered in rect
pub fn paint(painter: &Painter, icon: Icon, rect: Rect, color: Color32) {
    paint_with(painter, icon, rect, color, false);
}

// the filled face of the xcode design marks what is on, the material design has one face
pub fn paint_with(painter: &Painter, icon: Icon, rect: Rect, color: Color32, filled: bool) {
    if matches!(icon, Icon::SidebarLeft | Icon::SidebarRight | Icon::PanelBottom) {
        paint_panel(painter, icon, rect, color, filled);
        return;
    }
    if icon == Icon::Dot {
        painter.circle_filled(rect.center(), rect.width().min(rect.height()) * 0.19, color);
        return;
    }
    let size = rect.width().min(rect.height());
    painter.text(rect.center(), Align2::CENTER_CENTER, glyph_of(icon), FontId::new(size, family(filled)), color);
}

fn paint_panel(painter: &Painter, icon: Icon, rect: Rect, color: Color32, active: bool) {
    let size = rect.width().min(rect.height());
    let bounds = Rect::from_center_size(rect.center(), vec2(size * 0.88, size * 0.68));
    let xcode = crate::theme::xcode();
    let radius = if xcode { 2 } else { 3 };
    let stroke = Stroke::new(if xcode { 1.25 } else { 1.55 }, color);
    let inner = bounds.shrink(2.0);
    let pane = match icon {
        Icon::SidebarLeft => Rect::from_min_max(inner.min, pos2(bounds.left() + bounds.width() * 0.34, inner.bottom())),
        Icon::SidebarRight => Rect::from_min_max(pos2(bounds.right() - bounds.width() * 0.34, inner.top()), inner.max),
        _ => Rect::from_min_max(pos2(inner.left(), bounds.bottom() - bounds.height() * 0.38), inner.max),
    };
    painter.rect_stroke(bounds, radius, stroke, StrokeKind::Inside);
    painter.rect_filled(pane, 1, crate::widgets::fade(color, if active { 0.85 } else { 0.28 }));
}

// the icon as text, for labels that mix an icon with words
pub fn text(icon: Icon, size: f32) -> RichText {
    RichText::new(glyph_of(icon).to_string()).family(family(false)).size(size)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_icon_has_a_glyph_in_both_sets() {
        let all = [Icon::Play, Icon::Stop, Icon::Folder, Icon::Doc, Icon::Settings, Icon::Info, Icon::Back, Icon::Handyman, Icon::Dot, Icon::OpenInNew];
        for i in all {
            assert!(i.glyph() as u32 >= 0xe000 && i.phosphor() as u32 >= 0xe000);
        }
    }
}
