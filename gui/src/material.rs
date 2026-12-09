// material you color, the way material-color-utilities makes it: a seed color gives a hue, the hue gives
// tonal palettes in the hct space (cam16 hue and chroma with the l* tone of cie lab), the roles are tones of them.
// the scheme is the core palette of material 3, the one the material theme builder shows
use std::f64::consts::PI;

pub type Rgb = [u8; 3];

// d65, the white of srgb, in the 0..100 scale of xyz
const WHITE: [f64; 3] = [95.047, 100.0, 108.883];

const SRGB_TO_XYZ: [[f64; 3]; 3] = [[0.41233895, 0.35762064, 0.18051042], [0.2126, 0.7152, 0.0722], [0.01932141, 0.11916382, 0.95034478]];
const XYZ_TO_SRGB: [[f64; 3]; 3] = [
    [3.2413774792388685, -1.5376652402851851, -0.49885366846268053],
    [-0.9691452513005321, 1.8758853451067872, 0.04156585616912061],
    [0.05562093689691305, -0.20395524564742123, 1.0571799111220335],
];
const CAM16_RGB: [[f64; 3]; 3] = [[0.401288, 0.650173, -0.051461], [-0.250268, 1.204414, 0.045854], [-0.002079, 0.048952, 0.953127]];
const CAM16_RGB_INV: [[f64; 3]; 3] = [
    [1.8620678550872327, -1.0112546305316845, 0.14918677544445175],
    [0.38752654323613717, 0.6214474419314753, -0.008973985167612518],
    [-0.015841498849333856, -0.03412293802851557, 1.0499644368778496],
];

fn mul(m: &[[f64; 3]; 3], v: [f64; 3]) -> [f64; 3] {
    [
        m[0][0] * v[0] + m[0][1] * v[1] + m[0][2] * v[2],
        m[1][0] * v[0] + m[1][1] * v[1] + m[1][2] * v[2],
        m[2][0] * v[0] + m[2][1] * v[1] + m[2][2] * v[2],
    ]
}

fn linearize(c: u8) -> f64 {
    let n = c as f64 / 255.0;
    if n <= 0.040449936 {
        n / 12.92 * 100.0
    } else {
        ((n + 0.055) / 1.055).powf(2.4) * 100.0
    }
}

// linear 0..100 to an 8 bit channel
fn delinearize(v: f64) -> u8 {
    let n = (v / 100.0).clamp(0.0, 1.0);
    let d = if n <= 0.0031308 { n * 12.92 } else { 1.055 * n.powf(1.0 / 2.4) - 0.055 };
    (d * 255.0).round().clamp(0.0, 255.0) as u8
}

fn y_from_lstar(l: f64) -> f64 {
    let e = 216.0 / 24389.0;
    let kappa = 24389.0 / 27.0;
    let ft = (l + 16.0) / 116.0;
    let cube = ft * ft * ft;
    (if cube > e { cube } else { (116.0 * ft - 16.0) / kappa }) * 100.0
}

// the conditions of the standard cam16 observer: d65 white, 50 l* background, average surround
struct Viewing {
    n: f64,
    aw: f64,
    nbb: f64,
    ncb: f64,
    c: f64,
    nc: f64,
    rgb_d: [f64; 3],
    fl: f64,
    z: f64,
}

fn viewing() -> Viewing {
    let adapting = 200.0 / PI * y_from_lstar(50.0) / 100.0;
    let n = y_from_lstar(50.0) / WHITE[1];
    let f = 1.0;
    let c = 0.69;
    let nc = f;
    let rgb_w = mul(&CAM16_RGB, WHITE);
    let d = (f * (1.0 - (1.0 / 3.6) * ((-adapting - 42.0) / 92.0).exp())).clamp(0.0, 1.0);
    let rgb_d = [d * (100.0 / rgb_w[0]) + 1.0 - d, d * (100.0 / rgb_w[1]) + 1.0 - d, d * (100.0 / rgb_w[2]) + 1.0 - d];
    let k = 1.0 / (5.0 * adapting + 1.0);
    let k4 = k * k * k * k;
    let k4f = 1.0 - k4;
    let fl = k4 * adapting + 0.1 * k4f * k4f * (5.0 * adapting).cbrt();
    let z = 1.48 + n.sqrt();
    let nbb = 0.725 / n.powf(0.2);
    let adapt = |v: f64, i: usize| {
        let af = (fl * rgb_d[i] * v / 100.0).powf(0.42);
        400.0 * af / (af + 27.13)
    };
    let aw = (40.0 * adapt(rgb_w[0], 0) + 20.0 * adapt(rgb_w[1], 1) + adapt(rgb_w[2], 2)) / 20.0 * nbb;
    Viewing { n, aw, nbb, ncb: nbb, c, nc, rgb_d, fl, z }
}

fn e_hue(h_rad: f64) -> f64 {
    0.25 * ((h_rad + 2.0).cos() + 3.8)
}

// cam16 lightness, chroma and hue (degrees) of an srgb color
fn cam16(rgb: Rgb) -> (f64, f64, f64) {
    let v = viewing();
    let xyz = mul(&SRGB_TO_XYZ, [linearize(rgb[0]), linearize(rgb[1]), linearize(rgb[2])]);
    let rgb_c = mul(&CAM16_RGB, xyz);
    let mut a = [0.0; 3];
    for i in 0..3 {
        let d = v.rgb_d[i] * rgb_c[i];
        let af = (v.fl * d.abs() / 100.0).powf(0.42);
        a[i] = d.signum() * 400.0 * af / (af + 27.13);
    }
    let x = a[0] - 12.0 * a[1] / 11.0 + a[2] / 11.0;
    let y = (a[0] + a[1] - 2.0 * a[2]) / 9.0;
    let u = (20.0 * a[0] + 20.0 * a[1] + 21.0 * a[2]) / 20.0;
    let p2 = (40.0 * a[0] + 20.0 * a[1] + a[2]) / 20.0;
    let h = y.atan2(x).to_degrees().rem_euclid(360.0);
    let j = 100.0 * (p2 * v.nbb / v.aw).powf(v.c * v.z);
    let t = (50000.0 / 13.0) * v.nc * v.ncb * e_hue(h.to_radians()) * x.hypot(y) / (u + 0.305);
    let alpha = t.powf(0.9) * (1.64 - 0.29f64.powf(v.n)).powf(0.73);
    (j, alpha * (j / 100.0).sqrt(), h)
}

pub fn hue_of(rgb: Rgb) -> f64 {
    cam16(rgb).2
}

// linear srgb (0..100, not clamped) of the cam16 color with lightness j, chroma c and hue h
fn linrgb_of(v: &Viewing, j: f64, c: f64, h: f64) -> [f64; 3] {
    let alpha = if c == 0.0 || j == 0.0 { 0.0 } else { c / (j / 100.0).sqrt() };
    let t = (alpha / (1.64 - 0.29f64.powf(v.n)).powf(0.73)).powf(1.0 / 0.9);
    let h_rad = h.to_radians();
    let ac = v.aw * (j / 100.0).powf(1.0 / (v.c * v.z));
    let p1 = e_hue(h_rad) * (50000.0 / 13.0) * v.nc * v.ncb;
    let p2 = ac / v.nbb;
    let (sin, cos) = h_rad.sin_cos();
    let gamma = 23.0 * (p2 + 0.305) * t / (23.0 * p1 + 11.0 * t * cos + 108.0 * t * sin);
    let a = gamma * cos;
    let b = gamma * sin;
    let adapted = [(460.0 * p2 + 451.0 * a + 288.0 * b) / 1403.0, (460.0 * p2 - 891.0 * a - 261.0 * b) / 1403.0, (460.0 * p2 - 220.0 * a - 6300.0 * b) / 1403.0];
    let mut rgb = [0.0; 3];
    for i in 0..3 {
        let base = (27.13 * adapted[i].abs() / (400.0 - adapted[i].abs())).max(0.0);
        rgb[i] = adapted[i].signum() * (100.0 / v.fl) * base.powf(1.0 / 0.42) / v.rgb_d[i];
    }
    let xyz = mul(&CAM16_RGB_INV, rgb);
    mul(&XYZ_TO_SRGB, xyz)
}

fn y_of(lin: [f64; 3]) -> f64 {
    SRGB_TO_XYZ[1][0] * lin[0] + SRGB_TO_XYZ[1][1] * lin[1] + SRGB_TO_XYZ[1][2] * lin[2]
}

fn in_gamut(lin: [f64; 3]) -> bool {
    lin.iter().all(|c| (-0.05..=100.05).contains(c))
}

// the lightness j that gives the luminance of the tone at this chroma and hue
fn lightness_for(v: &Viewing, c: f64, h: f64, y: f64) -> f64 {
    let (mut lo, mut hi) = (0.0, 100.0);
    for _ in 0..40 {
        let mid = (lo + hi) / 2.0;
        if y_of(linrgb_of(v, mid, c, h)) < y {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    (lo + hi) / 2.0
}

// the color of this hue and tone with the chroma asked for, or the largest one srgb can show
pub fn hct(hue: f64, chroma: f64, tone: f64) -> Rgb {
    let tone = tone.clamp(0.0, 100.0);
    let y = y_from_lstar(tone);
    if tone < 0.0001 {
        return [0, 0, 0];
    }
    if tone > 99.9999 {
        return [255, 255, 255];
    }
    if chroma < 0.5 {
        // a gray is exact in lab, cam16 leaves a tint at zero chroma
        let g = delinearize(y);
        return [g, g, g];
    }
    let v = viewing();
    let hue = hue.rem_euclid(360.0);
    let mut c = chroma.max(0.0);
    let j = lightness_for(&v, c, hue, y);
    let mut lin = linrgb_of(&v, j, c, hue);
    if !in_gamut(lin) {
        let (mut lo, mut hi) = (0.0, c);
        for _ in 0..32 {
            let mid = (lo + hi) / 2.0;
            let jm = lightness_for(&v, mid, hue, y);
            if in_gamut(linrgb_of(&v, jm, mid, hue)) {
                lo = mid;
            } else {
                hi = mid;
            }
        }
        c = lo;
        lin = linrgb_of(&v, lightness_for(&v, c, hue, y), c, hue);
    }
    [delinearize(lin[0]), delinearize(lin[1]), delinearize(lin[2])]
}

// one hue and chroma, any tone
#[derive(Clone, Copy)]
pub struct Tonal {
    hue: f64,
    chroma: f64,
}

impl Tonal {
    pub fn tone(&self, tone: f64) -> Rgb {
        hct(self.hue, self.chroma, tone)
    }
}

// the roles the interface draws with
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Scheme {
    pub primary: Rgb,
    pub on_primary: Rgb,
    pub primary_container: Rgb,
    pub on_primary_container: Rgb,
    pub secondary: Rgb,
    pub secondary_container: Rgb,
    pub on_secondary_container: Rgb,
    pub tertiary: Rgb,
    pub tertiary_container: Rgb,
    pub on_tertiary_container: Rgb,
    pub error: Rgb,
    pub on_error: Rgb,
    pub error_container: Rgb,
    pub on_error_container: Rgb,
    pub surface: Rgb,
    pub surface_container_lowest: Rgb,
    pub surface_container_low: Rgb,
    pub surface_container: Rgb,
    pub surface_container_high: Rgb,
    pub surface_container_highest: Rgb,
    pub on_surface: Rgb,
    pub on_surface_variant: Rgb,
    pub outline: Rgb,
    pub outline_variant: Rgb,
}

// the core palette of material 3: primary chroma 48 or the seed's if it is more, secondary 16,
// tertiary 24 and 60 degrees on, neutrals 6 and 8
pub fn scheme(seed: Rgb, dark: bool) -> Scheme {
    let (_, seed_chroma, hue) = cam16(seed);
    // a vivid seed gets the standard chroma of 48 or more, a muted one keeps its muteness (three times its own
    // chroma, which meets 48 at 16) so the saturation of the accent changes the scheme and a grey gives grey
    let primary_chroma = if seed_chroma >= 16.0 { seed_chroma.max(48.0) } else { seed_chroma * 3.0 };
    let neutral_chroma = (primary_chroma / 8.0).min(6.0);
    let primary = Tonal { hue, chroma: primary_chroma };
    let secondary = Tonal { hue, chroma: 16.0 };
    let tertiary = Tonal { hue: (hue + 60.0).rem_euclid(360.0), chroma: 24.0 };
    let neutral = Tonal { hue, chroma: neutral_chroma };
    let variant = Tonal { hue, chroma: neutral_chroma * 4.0 / 3.0 };
    let error = Tonal { hue: 25.0, chroma: 84.0 };
    // light tone, dark tone
    let t = |light: f64, deep: f64| if dark { deep } else { light };
    Scheme {
        primary: primary.tone(t(40.0, 80.0)),
        on_primary: primary.tone(t(100.0, 20.0)),
        primary_container: primary.tone(t(90.0, 30.0)),
        on_primary_container: primary.tone(t(10.0, 90.0)),
        secondary: secondary.tone(t(40.0, 80.0)),
        secondary_container: secondary.tone(t(90.0, 30.0)),
        on_secondary_container: secondary.tone(t(10.0, 90.0)),
        tertiary: tertiary.tone(t(40.0, 80.0)),
        tertiary_container: tertiary.tone(t(90.0, 30.0)),
        on_tertiary_container: tertiary.tone(t(10.0, 90.0)),
        error: error.tone(t(40.0, 80.0)),
        on_error: error.tone(t(100.0, 20.0)),
        error_container: error.tone(t(90.0, 30.0)),
        on_error_container: error.tone(t(10.0, 90.0)),
        surface: neutral.tone(t(98.0, 6.0)),
        surface_container_lowest: neutral.tone(t(100.0, 4.0)),
        surface_container_low: neutral.tone(t(96.0, 10.0)),
        surface_container: neutral.tone(t(94.0, 12.0)),
        surface_container_high: neutral.tone(t(92.0, 17.0)),
        surface_container_highest: neutral.tone(t(90.0, 22.0)),
        on_surface: neutral.tone(t(10.0, 90.0)),
        on_surface_variant: variant.tone(t(30.0, 80.0)),
        outline: variant.tone(t(50.0, 60.0)),
        outline_variant: variant.tone(t(80.0, 30.0)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn near(got: Rgb, want: u32, what: &str) {
        let w = [(want >> 16) as u8, (want >> 8) as u8, want as u8];
        for i in 0..3 {
            assert!((got[i] as i32 - w[i] as i32).abs() <= 3, "{}: got {:02x}{:02x}{:02x}, want {:06x}", what, got[0], got[1], got[2], want);
        }
    }

    // the baseline scheme of material 3, seed 6750a4, values from the published tokens
    #[test]
    fn the_baseline_light_scheme() {
        let s = scheme([0x67, 0x50, 0xa4], false);
        near(s.primary, 0x6750a4, "primary");
        near(s.on_primary, 0xffffff, "on primary");
        near(s.primary_container, 0xeaddff, "primary container");
        near(s.on_primary_container, 0x21005d, "on primary container");
        near(s.secondary, 0x625b71, "secondary");
        near(s.secondary_container, 0xe8def8, "secondary container");
        near(s.tertiary, 0x7d5260, "tertiary");
        near(s.surface, 0xfef7ff, "surface");
        near(s.surface_container, 0xf3edf7, "surface container");
        near(s.surface_container_highest, 0xe6e0e9, "surface container highest");
        near(s.on_surface, 0x1d1b20, "on surface");
        near(s.outline, 0x79747e, "outline");
        near(s.error, 0xba1a1a, "error");
    }

    #[test]
    fn the_baseline_dark_scheme() {
        let s = scheme([0x67, 0x50, 0xa4], true);
        near(s.primary, 0xd0bcff, "primary");
        near(s.on_primary, 0x381e72, "on primary");
        near(s.primary_container, 0x4f378b, "primary container");
        near(s.secondary_container, 0x4a4458, "secondary container");
        near(s.surface, 0x141218, "surface");
        near(s.surface_container, 0x211f26, "surface container");
        near(s.surface_container_high, 0x2b2930, "surface container high");
        near(s.on_surface, 0xe6e0e9, "on surface");
        near(s.error, 0xffb4ab, "error");
    }

    #[test]
    fn cam16_round_trips_through_the_solver() {
        for rgb in [[0x67, 0x50, 0xa4], [0xe5, 0x39, 0x35], [0x4c, 0xaf, 0x50], [0x21, 0x96, 0xf3], [0x90, 0x90, 0x40]] {
            let (j, c, h) = cam16(rgb);
            let lin = linrgb_of(&viewing(), j, c, h);
            for i in 0..3 {
                assert!((delinearize(lin[i]) as i32 - rgb[i] as i32).abs() <= 1, "{:?} came back as {:?} (j {} c {} h {})", rgb, lin, j, c, h);
            }
        }
    }

    #[test]
    fn the_hue_of_the_baseline_seed() {
        let h = hue_of([0x67, 0x50, 0xa4]);
        assert!((h - 292.0).abs() < 8.0, "hue {}", h);
    }

    #[test]
    fn tone_is_the_lightness_of_the_color() {
        for hue in [0.0, 60.0, 120.0, 200.0, 280.0, 330.0] {
            let mut last = -1.0;
            for tone in [5.0, 20.0, 40.0, 60.0, 80.0, 95.0] {
                let c = hct(hue, 48.0, tone);
                let y = 0.2126 * linearize(c[0]) + 0.7152 * linearize(c[1]) + 0.0722 * linearize(c[2]);
                assert!(y > last, "hue {} tone {} is not lighter than the one before", hue, tone);
                last = y;
                let l = 116.0 * (y / 100.0).cbrt() - 16.0;
                assert!((l - tone).abs() < 2.0, "hue {} tone {} came out as l* {}", hue, tone, l);
            }
        }
    }

    #[test]
    fn a_grey_accent_gives_a_grey_scheme_and_saturation_matters() {
        let grey = scheme([0x80, 0x80, 0x80], false);
        for c in [grey.primary, grey.surface, grey.surface_container, grey.on_surface] {
            assert!(c.iter().max().unwrap() - c.iter().min().unwrap() <= 12, "{:?}", c);
        }
        let pale = scheme([0xe0, 0xa0, 0xa0], false).primary;
        let vivid = scheme([0xe5, 0x20, 0x20], false).primary;
        let spread = |c: Rgb| *c.iter().max().unwrap() as i32 - *c.iter().min().unwrap() as i32;
        assert!(spread(vivid) > spread(pale) + 10, "{:?} {:?}", vivid, pale);
    }

    #[test]
    fn extremes_and_grays() {
        assert_eq!(hct(100.0, 50.0, 0.0), [0, 0, 0]);
        assert_eq!(hct(100.0, 50.0, 100.0), [255, 255, 255]);
        let g = hct(10.0, 0.0, 50.0);
        assert!(g[0] == g[1] && g[1] == g[2], "{:?}", g);
        assert!((g[0] as i32 - 119).abs() <= 2, "{:?}", g);
    }

    #[test]
    fn every_seed_hue_gives_a_scheme_with_readable_pairs() {
        let l = |c: Rgb| 0.2126 * linearize(c[0]) + 0.7152 * linearize(c[1]) + 0.0722 * linearize(c[2]);
        let ratio = |a: Rgb, b: Rgb| {
            let (x, y) = (l(a) + 5.0, l(b) + 5.0);
            x.max(y) / x.min(y)
        };
        for seed in [[0xe5, 0x39, 0x35], [0x4c, 0xaf, 0x50], [0x21, 0x96, 0xf3], [0xff, 0xc1, 0x07], [0x80, 0x80, 0x80], [0, 0, 0], [255, 255, 255]] {
            for dark in [false, true] {
                let s = scheme(seed, dark);
                assert!(ratio(s.on_surface, s.surface) > 7.0, "{:?} {}", seed, dark);
                assert!(ratio(s.on_primary, s.primary) > 4.5, "{:?} {}", seed, dark);
                assert!(ratio(s.on_secondary_container, s.secondary_container) > 7.0, "{:?} {}", seed, dark);
                assert!(ratio(s.on_error_container, s.error_container) > 4.5, "{:?} {}", seed, dark);
            }
        }
    }
}
