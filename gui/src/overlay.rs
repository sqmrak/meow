use crate::blur;
use crate::motion::{self, Spring};
use crate::theme::Palette;
use eframe::egui::{self, emath::TSTransform, Color32, CornerRadius, Frame, Id, Margin, ModalResponse, Order, Sense, Ui};

// the dialog starts this much smaller than it ends
const POP_FROM: f32 = 0.88;

// show a dialog until the person closes it. the result says whether to close, from the scrim, escape or ui.close()
pub fn show<T>(ctx: &egui::Context, id: Id, margin: i8, content: impl FnOnce(&mut Ui) -> T) -> ModalResponse<T> {
    let screen = ctx.content_rect();
    let p = Palette::of_ctx(ctx);
    let pass = ctx.cumulative_pass_nr();
    let seen = id.with("seen");
    let fresh = ctx.data_mut(|d| {
        let last = d.get_temp::<u64>(seen);
        d.insert_temp(seen, pass);
        last.is_none_or(|l| pass > l + 2)
    });
    let pop_id = id.with("pop");
    if fresh {
        motion::forget(ctx, pop_id);
    }
    let pop = motion::animate_from(ctx, pop_id, 0.0, 1.0, Spring::BOUNCY);

    // the blur and the dimming sit in a layer of their own so the pop of the dialog does not scale them
    let opacity = pop.clamp(0.0, 1.0);
    let scrim = crate::widgets::fade(Color32::from_black_alpha(if p.dark { 112 } else { 58 }), opacity);
    egui::Area::new(id.with("blur")).order(Order::Foreground).fixed_pos(screen.min).interactable(false).show(ctx, |ui| {
        let painter = ui.painter().clone().with_clip_rect(screen);
        if crate::theme::backdrop_blur(ctx) && opacity > 0.0 {
            let radius = if p.xcode { 1.65 } else { 2.2 };
            painter.add(blur::callback(screen, radius, opacity));
        }
        painter.rect_filled(screen, 0.0, scrim);
        ui.allocate_rect(screen, Sense::hover());
    });

    let modal = egui::Modal::new(id).backdrop_color(Color32::TRANSPARENT).frame(
        Frame::new().fill(p.raised_high).corner_radius(CornerRadius::same(if p.xcode { 16 } else { 28 })).stroke(egui::Stroke::new(1.0, p.border)).inner_margin(Margin::same(margin)).shadow(egui::epaint::Shadow { offset: [0, 10], blur: 32, spread: 0, color: Color32::from_black_alpha(if p.dark { 150 } else { 60 }) }),
    );
    let from = if p.xcode { 0.96 } else { POP_FROM };
    let scale = from + (1.0 - from) * pop;
    let center = screen.center();
    ctx.set_transform_layer(modal.area.layer(), TSTransform::new(center.to_vec2() * (1.0 - scale), scale));
    modal.show(ctx, |ui| {
        ui.set_opacity(opacity);
        content(ui)
    })
}
