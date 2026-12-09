// spring motion in the style of material 3 expressive: a value is pulled to its target by a damped spring, so a
// change leaves with speed, overshoots a little and wobbles back. the state of every animated value lives in
// the egui memory under the id of the widget
use eframe::egui::{Context, Id};
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Spring {
    pub stiffness: f32,
    // 1 is the fastest settling without overshoot, below 1 the value swings past the target
    pub damping_ratio: f32,
}

impl Spring {
    // the wobble: a clear overshoot, for things that appear and for toggles
    pub const BOUNCY: Spring = Spring { stiffness: 520.0, damping_ratio: 0.5 };
    // a small overshoot, for selections that slide and indicators that grow
    pub const SNAPPY: Spring = Spring { stiffness: 800.0, damping_ratio: 0.72 };
    // no overshoot, for fades and colors
    pub const SMOOTH: Spring = Spring { stiffness: 380.0, damping_ratio: 1.0 };
}

// below this distance and speed the value is at its target
const REST_DISTANCE: f32 = 0.0004;
const REST_SPEED: f32 = 0.004;
// the integrator takes steps of at most this long, a slow frame stays stable
const MAX_STEP: f32 = 1.0 / 240.0;
// a frame that took longer than this, a window that was hidden for instance, advances the spring by this much
const MAX_FRAME: f32 = 1.0 / 20.0;

#[derive(Clone, Copy)]
struct State {
    value: f32,
    speed: f32,
}

// one frame of the spring, semi-implicit euler in small steps, returns the new value and speed
pub fn step(value: f32, speed: f32, target: f32, spring: Spring, dt: f32) -> (f32, f32) {
    let damping = 2.0 * spring.damping_ratio * spring.stiffness.sqrt();
    let mut left = dt.clamp(0.0, MAX_FRAME);
    let (mut x, mut v) = (value, speed);
    while left > 0.0 {
        let h = left.min(MAX_STEP);
        v += (-spring.stiffness * (x - target) - damping * v) * h;
        x += v * h;
        left -= h;
    }
    if (x - target).abs() < REST_DISTANCE && v.abs() < REST_SPEED {
        (target, 0.0)
    } else {
        (x, v)
    }
}

// the value of id now, moving to target; it starts at target the first time the id is seen
pub fn animate(ctx: &Context, id: Id, target: f32, spring: Spring) -> f32 {
    animate_from(ctx, id, target, target, spring)
}

// like animate, with a start value for the first time the id is seen
pub fn animate_from(ctx: &Context, id: Id, from: f32, target: f32, spring: Spring) -> f32 {
    if ctx.global_style().animation_time == 0.0 {
        ctx.data_mut(|d| d.insert_temp(id, State { value: target, speed: 0.0 }));
        return target;
    }
    let spring = if crate::theme::xcode() { Spring { stiffness: 720.0, damping_ratio: 1.0 } } else { spring };
    let dt = ctx.input(|i| i.stable_dt);
    let old = ctx.data(|d| d.get_temp::<State>(id)).unwrap_or(State { value: from, speed: 0.0 });
    let (value, speed) = if old.value == target && old.speed == 0.0 { (target, 0.0) } else { step(old.value, old.speed, target, spring, dt) };
    if value != target || speed != 0.0 {
        ctx.request_repaint();
    }
    ctx.data_mut(|d| d.insert_temp(id, State { value, speed }));
    value
}

// the next animate_from of this id starts from its own start value again
pub fn forget(ctx: &Context, id: Id) {
    ctx.data_mut(|d| d.remove::<State>(id));
}

// the same, for a switch: 1 when on, 0 when off
pub fn animate_bool(ctx: &Context, id: Id, on: bool, spring: Spring) -> f32 {
    animate(ctx, id, if on { 1.0 } else { 0.0 }, spring)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn run(spring: Spring, seconds: f32) -> Vec<f32> {
        let (mut x, mut v) = (0.0, 0.0);
        let mut out = Vec::new();
        for _ in 0..(seconds * 120.0) as usize {
            (x, v) = step(x, v, 1.0, spring, 1.0 / 120.0);
            out.push(x);
        }
        out
    }

    #[test]
    fn every_preset_settles_on_the_target() {
        for spring in [Spring::BOUNCY, Spring::SNAPPY, Spring::SMOOTH] {
            let path = run(spring, 3.0);
            assert_eq!(*path.last().unwrap(), 1.0, "{:?}", spring);
        }
    }

    #[test]
    fn the_wobble_overshoots_and_the_smooth_one_does_not() {
        assert!(run(Spring::BOUNCY, 2.0).iter().cloned().fold(0.0, f32::max) > 1.1);
        let snappy = run(Spring::SNAPPY, 2.0).iter().cloned().fold(0.0, f32::max);
        assert!(snappy > 1.0 && snappy < 1.1, "{}", snappy);
        assert!(run(Spring::SMOOTH, 2.0).iter().all(|x| *x <= 1.0001));
    }

    #[test]
    fn the_result_does_not_depend_on_the_frame_rate() {
        let at = |frames: usize| {
            let (mut x, mut v) = (0.0, 0.0);
            for _ in 0..frames {
                (x, v) = step(x, v, 1.0, Spring::BOUNCY, 0.3 / frames as f32);
            }
            x
        };
        assert!((at(18) - at(72)).abs() < 0.02, "{} {}", at(18), at(72));
    }

    #[test]
    fn a_stalled_frame_is_bounded() {
        let (x, v) = step(0.0, 0.0, 1.0, Spring::BOUNCY, 30.0);
        assert!(x.is_finite() && v.is_finite() && x < 2.0);
    }

    #[test]
    fn the_first_frame_is_at_the_target_and_a_change_moves_the_value() {
        let ctx = Context::default();
        let id = Id::new("t");
        let mut seen = Vec::new();
        for (i, target) in [1.0, 1.0, 0.0, 0.0, 0.0].into_iter().enumerate() {
            let raw = eframe::egui::RawInput { time: Some(i as f64 * 0.016), predicted_dt: 0.016, ..Default::default() };
            let mut out = ctx.run_ui(raw, |ui| seen.push(animate(ui.ctx(), id, target, Spring::SMOOTH)));
            out.textures_delta.clear();
        }
        assert_eq!(seen[0], 1.0);
        assert_eq!(seen[1], 1.0);
        assert!(seen[2] < 1.0 && seen[2] > 0.0, "{:?}", seen);
        assert!(seen[3] < seen[2], "{:?}", seen);
    }
}
