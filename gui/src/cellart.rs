// block elements and box drawing are drawn as rectangles that fill the cell to its edges. a font glyph is
// never exactly as tall as the cell, so drawn from a font these characters leave stripes between rows
// and between neighbours
use eframe::egui::{pos2, Rect};

// a part of a cell in fractions of its size, with the share of the foreground it gets (shades)
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Part {
    pub x0: f32,
    pub y0: f32,
    pub x1: f32,
    pub y1: f32,
    pub alpha: f32,
}

const fn part(x0: f32, y0: f32, x1: f32, y1: f32) -> Part {
    Part { x0, y0, x1, y1, alpha: 1.0 }
}

pub fn handles(ch: char) -> bool {
    blocks(ch).is_some() || directions(ch).is_some()
}

// u+2580 to u+259f
fn blocks(ch: char) -> Option<Vec<Part>> {
    let c = ch as u32;
    let eighth = |n: f32| n / 8.0;
    Some(match c {
        0x2580 => vec![part(0.0, 0.0, 1.0, 0.5)],
        0x2581..=0x2587 => vec![part(0.0, 1.0 - eighth((c - 0x2580) as f32), 1.0, 1.0)],
        0x2588 => vec![part(0.0, 0.0, 1.0, 1.0)],
        0x2589..=0x258f => vec![part(0.0, 0.0, eighth((0x2590 - c) as f32), 1.0)],
        0x2590 => vec![part(0.5, 0.0, 1.0, 1.0)],
        0x2591 => vec![Part { alpha: 0.25, ..part(0.0, 0.0, 1.0, 1.0) }],
        0x2592 => vec![Part { alpha: 0.5, ..part(0.0, 0.0, 1.0, 1.0) }],
        0x2593 => vec![Part { alpha: 0.75, ..part(0.0, 0.0, 1.0, 1.0) }],
        0x2594 => vec![part(0.0, 0.0, 1.0, eighth(1.0))],
        0x2595 => vec![part(1.0 - eighth(1.0), 0.0, 1.0, 1.0)],
        0x2596..=0x259f => {
            // upper left, upper right, lower left, lower right
            let mask = match c {
                0x2596 => [false, false, true, false],
                0x2597 => [false, false, false, true],
                0x2598 => [true, false, false, false],
                0x2599 => [true, false, true, true],
                0x259a => [true, false, false, true],
                0x259b => [true, true, true, false],
                0x259c => [true, true, false, true],
                0x259d => [false, true, false, false],
                0x259e => [false, true, true, false],
                _ => [false, true, true, true],
            };
            let cells = [part(0.0, 0.0, 0.5, 0.5), part(0.5, 0.0, 1.0, 0.5), part(0.0, 0.5, 0.5, 1.0), part(0.5, 0.5, 1.0, 1.0)];
            cells.iter().zip(mask).filter(|(_, on)| *on).map(|(p, _)| *p).collect()
        }
        _ => return None,
    })
}

// up, right, down, left: 0 none, 1 light, 2 heavy, 3 double
fn directions(ch: char) -> Option<[u8; 4]> {
    Some(match ch {
        '\u{2500}' => [0, 1, 0, 1],
        '\u{2502}' => [1, 0, 1, 0],
        '\u{250c}' | '\u{256d}' => [0, 1, 1, 0],
        '\u{2510}' | '\u{256e}' => [0, 0, 1, 1],
        '\u{2514}' | '\u{2570}' => [1, 1, 0, 0],
        '\u{2518}' | '\u{256f}' => [1, 0, 0, 1],
        '\u{251c}' => [1, 1, 1, 0],
        '\u{2524}' => [1, 0, 1, 1],
        '\u{252c}' => [0, 1, 1, 1],
        '\u{2534}' => [1, 1, 0, 1],
        '\u{253c}' => [1, 1, 1, 1],
        '\u{2501}' => [0, 2, 0, 2],
        '\u{2503}' => [2, 0, 2, 0],
        '\u{250f}' => [0, 2, 2, 0],
        '\u{2513}' => [0, 0, 2, 2],
        '\u{2517}' => [2, 2, 0, 0],
        '\u{251b}' => [2, 0, 0, 2],
        '\u{2523}' => [2, 2, 2, 0],
        '\u{252b}' => [2, 0, 2, 2],
        '\u{2533}' => [0, 2, 2, 2],
        '\u{253b}' => [2, 2, 0, 2],
        '\u{254b}' => [2, 2, 2, 2],
        '\u{2550}' => [0, 3, 0, 3],
        '\u{2551}' => [3, 0, 3, 0],
        '\u{2554}' => [0, 3, 3, 0],
        '\u{2557}' => [0, 0, 3, 3],
        '\u{255a}' => [3, 3, 0, 0],
        '\u{255d}' => [3, 0, 0, 3],
        '\u{2560}' => [3, 3, 3, 0],
        '\u{2563}' => [3, 0, 3, 3],
        '\u{2566}' => [0, 3, 3, 3],
        '\u{2569}' => [3, 3, 0, 3],
        '\u{256c}' => [3, 3, 3, 3],
        _ => return None,
    })
}

// the strokes of a box drawing character in a cell of cw by chh, a light line is `t` thick, in the units of the cell.
// the strokes reach the cell edge so neighbours join, and meet at the middle
pub fn parts(ch: char, cw: f32, chh: f32, t: f32) -> Option<Vec<Part>> {
    if let Some(b) = blocks(ch) {
        return Some(b);
    }
    let dirs = directions(ch)?;
    let (tx, ty) = (t / cw, t / chh);
    let mut out = Vec::new();
    // the strip of one direction at an offset from the center line, `w` thick, as fractions
    let mut add = |dir: usize, weight: f32, offset: f32| {
        let (hx, hy) = (tx * weight / 2.0, ty * weight / 2.0);
        let (ox, oy) = (tx * offset, ty * offset);
        out.push(match dir {
            // the strokes stop half a thickness past the center so a corner has no notch
            0 => part(0.5 - hx + ox, 0.0, 0.5 + hx + ox, 0.5 + ty),
            1 => part(0.5 - tx, 0.5 - hy + oy, 1.0, 0.5 + hy + oy),
            2 => part(0.5 - hx + ox, 0.5 - ty, 0.5 + hx + ox, 1.0),
            _ => part(0.0, 0.5 - hy + oy, 0.5 + tx, 0.5 + hy + oy),
        });
    };
    for (dir, kind) in dirs.iter().enumerate() {
        match kind {
            0 => {}
            1 => add(dir, 1.0, 0.0),
            2 => add(dir, 2.0, 0.0),
            _ => {
                add(dir, 1.0, -1.0);
                add(dir, 1.0, 1.0);
            }
        }
    }
    Some(out)
}

pub fn rect_of(cell: Rect, p: &Part) -> Rect {
    Rect::from_min_max(pos2(cell.left() + p.x0 * cell.width(), cell.top() + p.y0 * cell.height()), pos2(cell.left() + p.x1 * cell.width(), cell.top() + p.y1 * cell.height()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn area(parts: &[Part]) -> f32 {
        parts.iter().map(|p| (p.x1 - p.x0) * (p.y1 - p.y0)).sum()
    }

    #[test]
    fn full_block_and_halves_fill_the_cell_to_the_edge() {
        assert_eq!(blocks('\u{2588}').unwrap(), vec![part(0.0, 0.0, 1.0, 1.0)]);
        let up = blocks('\u{2580}').unwrap();
        let down = blocks('\u{2584}').unwrap();
        assert_eq!(up[0].y1, down[0].y0, "the halves meet with no gap");
        assert_eq!(down[0].y1, 1.0);
        let left = blocks('\u{258c}').unwrap();
        let right = blocks('\u{2590}').unwrap();
        assert_eq!(left[0].x1, right[0].x0);
    }

    #[test]
    fn eighths_grow_one_step_at_a_time() {
        for (i, c) in ('\u{2581}'..='\u{2587}').enumerate() {
            assert!((area(&blocks(c).unwrap()) - (i + 1) as f32 / 8.0).abs() < 1e-6, "{:x}", c as u32);
        }
        for (i, c) in ('\u{2589}'..='\u{258f}').enumerate() {
            assert!((area(&blocks(c).unwrap()) - (7 - i) as f32 / 8.0).abs() < 1e-6, "{:x}", c as u32);
        }
    }

    #[test]
    fn quadrants_and_shades() {
        assert!((area(&blocks('\u{2596}').unwrap()) - 0.25).abs() < 1e-6);
        assert!((area(&blocks('\u{2599}').unwrap()) - 0.75).abs() < 1e-6);
        assert!((area(&blocks('\u{259a}').unwrap()) - 0.5).abs() < 1e-6);
        assert_eq!(blocks('\u{2592}').unwrap()[0].alpha, 0.5);
        assert!(blocks('\u{25a0}').is_none(), "a black square is not a block element");
    }

    #[test]
    fn every_block_element_is_known() {
        for c in 0x2580..=0x259f {
            assert!(blocks(char::from_u32(c).unwrap()).is_some(), "{:x}", c);
        }
    }

    #[test]
    fn a_horizontal_line_reaches_both_edges_so_neighbours_join() {
        let p = parts('\u{2500}', 8.0, 16.0, 1.0).unwrap();
        assert!(p.iter().any(|x| x.x0 == 0.0) && p.iter().any(|x| x.x1 == 1.0));
        let v = parts('\u{2502}', 8.0, 16.0, 1.0).unwrap();
        assert!(v.iter().any(|x| x.y0 == 0.0) && v.iter().any(|x| x.y1 == 1.0));
    }

    #[test]
    fn a_corner_has_two_strokes_that_meet_in_the_middle() {
        let p = parts('\u{250c}', 8.0, 16.0, 1.0).unwrap();
        assert_eq!(p.len(), 2);
        // right goes to the right edge, down to the bottom edge
        assert!(p.iter().any(|x| x.x1 == 1.0 && x.y0 < 0.5 && x.y1 > 0.5));
        assert!(p.iter().any(|x| x.y1 == 1.0 && x.x0 < 0.5 && x.x1 > 0.5));
    }

    #[test]
    fn heavy_is_thicker_than_light_and_double_is_two_lines() {
        let light = parts('\u{2500}', 8.0, 16.0, 1.0).unwrap();
        let heavy = parts('\u{2501}', 8.0, 16.0, 1.0).unwrap();
        let double = parts('\u{2550}', 8.0, 16.0, 1.0).unwrap();
        assert!(area(&heavy) > area(&light) * 1.9);
        assert_eq!(double.len(), 4, "two strokes for each of two directions");
    }

    #[test]
    fn other_characters_are_left_to_the_font() {
        assert!(!handles('a'));
        assert!(!handles('\u{2574}'));
        assert!(handles('\u{2588}') && handles('\u{253c}') && handles('\u{256d}'));
    }
}
