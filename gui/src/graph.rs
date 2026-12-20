use crate::app::{App, StepState};
use crate::icons::{self, Icon};
use crate::theme::Palette;
use eframe::egui::{self, pos2, vec2, Align2, Color32, CornerRadius, FontId, Id, Rect, RichText, Sense, Stroke, Vec2};

#[derive(Default)]
pub struct Graph {
    pub open: bool,
    pub selected: Option<usize>,
    pub zoom: f32,
    pub pan: Vec2,
    // the first frame after opening centres the map, the fit button asks for it again
    pub fitted: bool,
}

pub const NODE_W: f32 = 176.0;
pub const NODE_H: f32 = 40.0;
const COL_GAP: f32 = 66.0;
const ROW_GAP: f32 = 16.0;

// the longest chain of dependencies below every step. a hand written plan may point forward or
// even loop, so the relaxation is bounded instead of trusting the order of the list
pub fn layers(deps: &[Vec<usize>]) -> Vec<usize> {
    let n = deps.len();
    let mut depth = vec![0usize; n];
    for _ in 0..n {
        let mut moved = false;
        for i in 0..n {
            for &d in deps.get(i).map(Vec::as_slice).unwrap_or(&[]) {
                if d >= n || d == i {
                    continue;
                }
                let candidate = depth[d] + 1;
                if candidate > depth[i] && candidate < n {
                    depth[i] = candidate;
                    moved = true;
                }
            }
        }
        if !moved {
            break;
        }
    }
    depth
}

// place every node in a column by its depth and then in a row. returns the rectangles in step order
pub fn layout(deps: &[Vec<usize>]) -> (Vec<Rect>, Vec2) {
    let depth = layers(deps);
    let columns = depth.iter().copied().max().map_or(0, |d| d + 1);
    let mut rows = vec![0usize; columns.max(1)];
    for d in &depth {
        rows[*d] += 1;
    }
    let tallest = rows.iter().copied().max().unwrap_or(0);
    let width = columns as f32 * NODE_W + columns.saturating_sub(1) as f32 * COL_GAP;
    let height = tallest as f32 * NODE_H + tallest.saturating_sub(1) as f32 * ROW_GAP;
    let mut next = vec![0usize; columns.max(1)];
    let mut rects = Vec::with_capacity(deps.len());
    for d in depth {
        let row = next[d];
        next[d] += 1;
        let column_height = rows[d] as f32 * NODE_H + rows[d].saturating_sub(1) as f32 * ROW_GAP;
        let y = (height - column_height) / 2.0 + row as f32 * (NODE_H + ROW_GAP);
        let x = d as f32 * (NODE_W + COL_GAP);
        rects.push(Rect::from_min_size(pos2(x, y), vec2(NODE_W, NODE_H)));
    }
    (rects, vec2(width, height))
}

fn state_color(p: &Palette, state: StepState, fresh: bool) -> Color32 {
    match state {
        StepState::Built => p.accent,
        StepState::Running => p.warning,
        StepState::Fresh => p.faint,
        StepState::Failed => p.error,
        StepState::Idle if fresh => p.faint,
        StepState::Idle => p.dim,
    }
}

fn arrow(painter: &egui::Painter, from: Rect, to: Rect, color: Color32) {
    let start = pos2(from.right(), from.center().y);
    let end = pos2(to.left(), to.center().y);
    let middle = (start.x + end.x) / 2.0;
    let points = vec![start, pos2(middle, start.y), pos2(middle, end.y), end];
    painter.add(egui::Shape::line(points, Stroke::new(1.4, color)));
    // the head at the right end, still pointing at the step that waits
    let head = vec![pos2(end.x - 6.0, end.y - 4.0), end, pos2(end.x - 6.0, end.y + 4.0)];
    painter.add(egui::Shape::line(head, Stroke::new(1.4, color)));
}

impl App {
    pub fn dependency_graph(&mut self, ctx: &egui::Context) {
        if !self.graph.open {
            return;
        }
        let view = self.work.plan.view.as_ref();
        let deps: Vec<Vec<usize>> = view.map(|v| v.steps.iter().map(|s| s.deps.clone()).collect()).unwrap_or_default();
        let (rects, content) = layout(&deps);
        let mut close = false;
        let mut selected = self.graph.selected.filter(|i| *i < rects.len());
        let id = Id::unique("meow-graph");
        let width = (ctx.content_rect().width() - 100.0).clamp(420.0, 980.0);
        let height = (ctx.content_rect().height() - 120.0).clamp(340.0, 680.0);

        let modal = crate::overlay::show(ctx, id, 18, |ui| {
            let p = Palette::of(ui);
            ui.set_width(width);
            ui.set_height(height);
            ui.horizontal(|ui| {
                icons::paint(ui.painter(), Icon::Hub, Rect::from_center_size(ui.cursor().left_center() + vec2(13.0, 0.0), vec2(22.0, 22.0)), p.accent);
                ui.add_space(28.0);
                ui.vertical(|ui| {
                    ui.label(RichText::new("Dependency graph").size(19.0).strong());
                    ui.label(RichText::new("prerequisites on the left, dependent steps on the right").size(11.5).color(p.dim));
                });
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if ui.add(egui::Button::new(RichText::new("Close").size(12.0)).corner_radius(CornerRadius::same(9))).clicked() {
                        close = true;
                    }
                    if ui.add(egui::Button::new(RichText::new("Fit").size(12.0)).corner_radius(CornerRadius::same(9))).clicked() {
                        self.graph.zoom = 1.0;
                        self.graph.pan = Vec2::ZERO;
                        self.graph.fitted = false;
                    }
                    ui.label(RichText::new(format!("{:.0}%", self.graph.zoom * 100.0)).size(11.0).color(p.faint));
                });
            });
            ui.add_space(8.0);

            if rects.is_empty() {
                ui.add_space(52.0);
                ui.vertical_centered(|ui| {
                    ui.label(icons::text(Icon::Hub, 32.0).color(p.faint));
                    ui.add_space(6.0);
                    ui.label(RichText::new("The plan has no steps to draw").size(13.0).color(p.dim));
                    ui.label(RichText::new("a project with a target, a step or a package gives the graph its nodes").size(11.0).color(p.faint));
                });
                return;
            }

            let canvas_h = (height - 132.0).max(140.0);
            let (canvas, resp) = ui.allocate_exact_size(vec2(ui.available_width(), canvas_h), Sense::click_and_drag());
            ui.painter().rect_filled(canvas, CornerRadius::same(14), p.field);
            let clip = ui.painter().with_clip_rect(canvas.shrink(2.0));
            clip.rect_stroke(canvas, CornerRadius::same(14), Stroke::new(1.0, p.border), egui::StrokeKind::Inside);

            // wheel over the map zooms, a drag moves it. the pan is kept around the pointer
            let hovered = resp.hovered();
            let scroll = if hovered { ui.input(|i| i.smooth_scroll_delta.y) } else { 0.0 };
            if scroll.abs() > 0.5 {
                let old = self.graph.zoom.max(0.01);
                let next = (old * (1.0 + scroll * 0.0015)).clamp(0.35, 2.4);
                if let Some(pointer) = resp.hover_pos() {
                    let center = canvas.center();
                    let anchor = pointer - center - self.graph.pan;
                    self.graph.pan -= anchor * (next / old - 1.0);
                }
                self.graph.zoom = next;
            }
            if resp.dragged() {
                self.graph.pan += resp.drag_delta();
                self.graph.fitted = true;
            }

            if !self.graph.fitted {
                let scale = ((canvas.width() - 48.0) / content.x.max(1.0)).min((canvas.height() - 48.0) / content.y.max(1.0)).clamp(0.35, 1.0);
                self.graph.zoom = scale;
                self.graph.pan = Vec2::ZERO;
                self.graph.fitted = true;
            }

            let origin = canvas.center() + self.graph.pan - content * self.graph.zoom / 2.0;
            let place = |r: Rect| Rect::from_min_size(origin + r.min.to_vec2() * self.graph.zoom, r.size() * self.graph.zoom);
            let placed: Vec<Rect> = rects.iter().map(|r| place(*r)).collect();

            // the arrows first, so a node covers the ends of the lines
            for (i, deps) in deps.iter().enumerate() {
                for &d in deps {
                    if d < placed.len() && d != i {
                        let color = state_color(&p, self.work.plan.states.get(i).copied().unwrap_or(StepState::Idle), false);
                        arrow(&clip, placed[d], placed[i], color.gamma_multiply(0.55));
                    }
                }
            }

            let pointer = resp.hover_pos();
            for (i, node) in placed.iter().enumerate() {
                let state = self.work.plan.states.get(i).copied().unwrap_or(StepState::Idle);
                let fresh = view.and_then(|v| v.steps.get(i)).is_some_and(|s| s.fresh);
                let color = state_color(&p, state, fresh);
                let chosen = selected == Some(i);
                let hot = pointer.is_some_and(|pt| node.contains(pt));
                let fill = if chosen { p.accent_soft } else if hot { p.raised_high } else { p.card };
                clip.rect_filled(*node, CornerRadius::same(10), fill);
                clip.rect_stroke(*node, CornerRadius::same(10), Stroke::new(if chosen { 1.6 } else { 1.0 }, color.gamma_multiply(if chosen { 1.0 } else { 0.7 })), egui::StrokeKind::Inside);
                if self.graph.zoom > 0.55 {
                    icons::paint(&clip, if state == StepState::Failed { Icon::Error } else if state == StepState::Fresh || state == StepState::Built { Icon::Check } else { Icon::Dot }, Rect::from_center_size(pos2(node.left() + 14.0, node.center().y), vec2(13.0, 13.0)), color);
                    let label = view.and_then(|v| v.steps.get(i)).map(|s| s.label.clone()).unwrap_or_default();
                    let galley = clip.layout_job(crate::widgets::single_line(label, FontId::proportional(11.5), p.text, node.width() - 30.0));
                    clip.galley(pos2(node.left() + 24.0, node.center().y - galley.size().y / 2.0), galley, p.text);
                }
                if hot {
                    resp.widget_info(|| egui::WidgetInfo::labeled(egui::Role::Button, true, "step"));
                }
            }

            if resp.clicked() {
                if let Some(pt) = pointer {
                    if let Some(i) = placed.iter().position(|r| r.contains(pt)) {
                        selected = Some(i);
                    }
                }
            }

            // a small key, so the colors of the map need no legend elsewhere
            let key = [("built", p.accent), ("reused", p.faint), ("failed", p.error)];
            let mut x = canvas.left() + 12.0;
            for (text, color) in key {
                clip.circle_filled(pos2(x + 4.0, canvas.bottom() - 12.0), 3.5, color);
                clip.text(pos2(x + 12.0, canvas.bottom() - 12.0), Align2::LEFT_CENTER, text, FontId::proportional(10.0), p.faint);
                x += 58.0;
            }
            if let Some(pt) = pointer {
                if let Some(i) = placed.iter().position(|r| r.contains(pt)) {
                    if let Some(step) = view.and_then(|v| v.steps.get(i)) {
                        resp.clone().on_hover_text(format!("{}\n{}", step.label, if step.why.is_empty() { "part of the plan" } else { step.why.as_str() }));
                    }
                }
            }

            if let Some(step) = selected.and_then(|i| view.and_then(|v| v.steps.get(i))) {
                ui.add_space(8.0);
                ui.horizontal(|ui| {
                    ui.label(RichText::new(&step.label).size(13.0).strong());
                    if !step.deps.is_empty() {
                        let names: Vec<String> = step.deps.iter().filter_map(|d| view.and_then(|v| v.steps.get(*d)).map(|s| s.label.clone())).collect();
                        ui.label(RichText::new(format!("needs {}", names.join(", "))).size(11.0).color(p.dim));
                    }
                });
                if !step.why.is_empty() {
                    ui.label(RichText::new(&step.why).size(11.0).color(p.faint));
                }
            } else {
                ui.label(RichText::new("click a step to read it, drag to move, the wheel zooms").size(11.0).color(p.faint));
            }
        });
        self.graph.selected = selected;
        if modal.should_close() || close {
            self.graph.open = false;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_columns_follow_the_longest_chain() {
        let deps = vec![vec![], vec![0], vec![0], vec![1], vec![2, 3]];
        assert_eq!(layers(&deps), vec![0, 1, 1, 2, 3]);
    }

    #[test]
    fn every_node_gets_room_inside_the_content() {
        let deps = vec![vec![], vec![0], vec![0], vec![1, 2]];
        let (rects, size) = layout(&deps);
        assert_eq!(rects.len(), 4);
        assert!(size.x > 0.0 && size.y > 0.0);
        for r in &rects {
            assert!(r.left() >= 0.0 && r.top() >= 0.0);
            assert!(r.right() <= size.x + 0.01 && r.bottom() <= size.y + 0.01);
        }
    }

    #[test]
    fn a_cycle_still_has_a_layer_for_every_node() {
        let deps = vec![vec![1], vec![0]];
        let depth = layers(&deps);
        assert_eq!(depth.len(), 2);
        assert!(depth.iter().all(|d| *d < 2));
    }
}
