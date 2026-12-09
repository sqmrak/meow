// the blur behind a dialog. egui has none, so the dialog's backdrop layer carries an opengl callback: it copies
// what the window has drawn so far into a texture, runs a dual kawase blur over it (three halvings, two
// doublings) and draws the result back over the whole window. the dialog and its scrim go on top of that.
// a driver without opengl 3.1 or es 3.0, or any gl error, turns the blur off for the run with one line on stderr
// and the dialog keeps the plain scrim
use eframe::egui::{self, Rect};
use eframe::egui_glow::{self, glow};
use glow::HasContext as _;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

pub const VERTEX: &str = include_str!("shaders/blur.vert");
pub const FRAGMENT: &str = include_str!("shaders/blur.frag");

// halvings, the deepest level is 1/8 of the window
const LEVELS: usize = 3;
static OFF: AtomicBool = AtomicBool::new(false);
static GPU: Mutex<Option<Gpu>> = Mutex::new(None);

// the size of a level, never zero
pub fn level_size(w: i32, h: i32, level: usize) -> (i32, i32) {
    ((w >> level).max(1), (h >> level).max(1))
}

struct Level {
    texture: glow::Texture,
    framebuffer: glow::Framebuffer,
    size: (i32, i32),
}

struct Gpu {
    program: glow::Program,
    vao: glow::VertexArray,
    u_tex: Option<glow::UniformLocation>,
    u_original: Option<glow::UniformLocation>,
    u_opacity: Option<glow::UniformLocation>,
    u_texel: Option<glow::UniformLocation>,
    u_offset: Option<glow::UniformLocation>,
    u_mode: Option<glow::UniformLocation>,
    // level 0 is the copy of the window, it is only sampled
    levels: Vec<Level>,
}

fn header(version: egui_glow::ShaderVersion) -> Option<&'static str> {
    match version {
        egui_glow::ShaderVersion::Gl140 => Some("#version 140\n"),
        egui_glow::ShaderVersion::Es300 => Some("#version 300 es\nprecision highp float;\nprecision highp int;\n"),
        egui_glow::ShaderVersion::Gl120 | egui_glow::ShaderVersion::Es100 => None,
    }
}

fn compile(gl: &glow::Context, kind: u32, source: &str) -> Result<glow::Shader, String> {
    unsafe {
        let shader = gl.create_shader(kind)?;
        gl.shader_source(shader, source);
        gl.compile_shader(shader);
        if gl.get_shader_compile_status(shader) {
            Ok(shader)
        } else {
            let log = gl.get_shader_info_log(shader);
            gl.delete_shader(shader);
            Err(log)
        }
    }
}

fn link(gl: &glow::Context, head: &str) -> Result<glow::Program, String> {
    let vs = compile(gl, glow::VERTEX_SHADER, &format!("{}{}", head, VERTEX))?;
    let fs = match compile(gl, glow::FRAGMENT_SHADER, &format!("{}{}", head, FRAGMENT)) {
        Ok(fs) => fs,
        Err(e) => {
            unsafe { gl.delete_shader(vs) };
            return Err(e);
        }
    };
    unsafe {
        let program = gl.create_program()?;
        gl.attach_shader(program, vs);
        gl.attach_shader(program, fs);
        gl.link_program(program);
        let ok = gl.get_program_link_status(program);
        gl.detach_shader(program, vs);
        gl.detach_shader(program, fs);
        gl.delete_shader(vs);
        gl.delete_shader(fs);
        if ok {
            Ok(program)
        } else {
            let log = gl.get_program_info_log(program);
            gl.delete_program(program);
            Err(log)
        }
    }
}

impl Gpu {
    fn new(gl: &glow::Context) -> Result<Gpu, String> {
        let head = header(egui_glow::ShaderVersion::get(gl)).ok_or("the blur needs opengl 3.1 or es 3.0")?;
        let program = link(gl, head)?;
        unsafe {
            let vao = gl.create_vertex_array()?;
            Ok(Gpu {
                u_tex: gl.get_uniform_location(program, "u_tex"),
                u_original: gl.get_uniform_location(program, "u_original"),
                u_opacity: gl.get_uniform_location(program, "u_opacity"),
                u_texel: gl.get_uniform_location(program, "u_texel"),
                u_offset: gl.get_uniform_location(program, "u_offset"),
                u_mode: gl.get_uniform_location(program, "u_mode"),
                program,
                vao,
                levels: Vec::new(),
            })
        }
    }

    // textures and framebuffers for a window of this size, made again only when the size changes.
    // rgb8: a window without an alpha channel can be copied into it and it can be drawn into
    fn fit(&mut self, gl: &glow::Context, w: i32, h: i32) -> Result<(), String> {
        if self.levels.len() == LEVELS + 1 && self.levels[0].size == (w, h) {
            return Ok(());
        }
        unsafe {
            for l in self.levels.drain(..) {
                gl.delete_framebuffer(l.framebuffer);
                gl.delete_texture(l.texture);
            }
            for i in 0..=LEVELS {
                let size = level_size(w, h, i);
                let texture = gl.create_texture()?;
                gl.bind_texture(glow::TEXTURE_2D, Some(texture));
                gl.tex_image_2d(glow::TEXTURE_2D, 0, glow::RGB8 as i32, size.0, size.1, 0, glow::RGB, glow::UNSIGNED_BYTE, glow::PixelUnpackData::Slice(None));
                gl.tex_parameter_i32(glow::TEXTURE_2D, glow::TEXTURE_MIN_FILTER, glow::LINEAR as i32);
                gl.tex_parameter_i32(glow::TEXTURE_2D, glow::TEXTURE_MAG_FILTER, glow::LINEAR as i32);
                gl.tex_parameter_i32(glow::TEXTURE_2D, glow::TEXTURE_WRAP_S, glow::CLAMP_TO_EDGE as i32);
                gl.tex_parameter_i32(glow::TEXTURE_2D, glow::TEXTURE_WRAP_T, glow::CLAMP_TO_EDGE as i32);
                let framebuffer = gl.create_framebuffer()?;
                gl.bind_framebuffer(glow::FRAMEBUFFER, Some(framebuffer));
                gl.framebuffer_texture_2d(glow::FRAMEBUFFER, glow::COLOR_ATTACHMENT0, glow::TEXTURE_2D, Some(texture), 0);
                if i > 0 {
                    let status = gl.check_framebuffer_status(glow::FRAMEBUFFER);
                    if status != glow::FRAMEBUFFER_COMPLETE {
                        gl.bind_framebuffer(glow::FRAMEBUFFER, None);
                        return Err(format!("framebuffer of level {} is incomplete (0x{:x})", i, status));
                    }
                }
                self.levels.push(Level { texture, framebuffer, size });
            }
            gl.bind_framebuffer(glow::FRAMEBUFFER, None);
        }
        Ok(())
    }

    // one pass: sample level `from`, draw into `to`, or into the window when `to` is None
    fn pass(&self, gl: &glow::Context, from: usize, to: Option<usize>, mode: i32, window: (i32, i32, i32, i32)) {
        let src = &self.levels[from];
        unsafe {
            match to {
                Some(i) => {
                    gl.bind_framebuffer(glow::FRAMEBUFFER, Some(self.levels[i].framebuffer));
                    gl.viewport(0, 0, self.levels[i].size.0, self.levels[i].size.1);
                }
                None => {
                    gl.bind_framebuffer(glow::FRAMEBUFFER, None);
                    gl.viewport(window.0, window.1, window.2, window.3);
                }
            }
            gl.bind_texture(glow::TEXTURE_2D, Some(src.texture));
            gl.uniform_2_f32(self.u_texel.as_ref(), 1.0 / src.size.0 as f32, 1.0 / src.size.1 as f32);
            gl.uniform_1_i32(self.u_mode.as_ref(), mode);
            gl.draw_arrays(glow::TRIANGLES, 0, 3);
        }
    }

    // window is the region in framebuffer pixels: left, from the bottom, width, height
    fn run(&mut self, gl: &glow::Context, window: (i32, i32, i32, i32), radius: f32, opacity: f32) -> Result<(), String> {
        let (x, y, w, h) = window;
        if w < 2 || h < 2 {
            return Ok(());
        }
        self.fit(gl, w, h)?;
        unsafe {
            gl.disable(glow::SCISSOR_TEST);
            gl.disable(glow::BLEND);
            gl.use_program(Some(self.program));
            gl.bind_vertex_array(Some(self.vao));
            gl.active_texture(glow::TEXTURE0);
            gl.uniform_1_i32(self.u_tex.as_ref(), 0);
            gl.uniform_1_f32(self.u_offset.as_ref(), radius);
            gl.uniform_1_i32(self.u_original.as_ref(), 1);
            gl.uniform_1_f32(self.u_opacity.as_ref(), opacity);
            gl.bind_framebuffer(glow::FRAMEBUFFER, None);
            gl.bind_texture(glow::TEXTURE_2D, Some(self.levels[0].texture));
            gl.copy_tex_sub_image_2d(glow::TEXTURE_2D, 0, 0, 0, x, y, w, h);
        }
        for i in 0..LEVELS {
            self.pass(gl, i, Some(i + 1), 0, window);
        }
        for i in (2..=LEVELS).rev() {
            self.pass(gl, i, Some(i - 1), 1, window);
        }
        unsafe {
            gl.active_texture(glow::TEXTURE1);
            gl.bind_texture(glow::TEXTURE_2D, Some(self.levels[0].texture));
            gl.active_texture(glow::TEXTURE0);
        }
        self.pass(gl, 1, None, 2, window);
        unsafe {
            gl.active_texture(glow::TEXTURE1);
            gl.bind_texture(glow::TEXTURE_2D, None);
            gl.active_texture(glow::TEXTURE0);
            gl.bind_vertex_array(None);
            gl.bind_texture(glow::TEXTURE_2D, None);
            let err = gl.get_error();
            if err != glow::NO_ERROR {
                return Err(format!("gl error 0x{:x}", err));
            }
        }
        Ok(())
    }
}

fn draw(info: egui::PaintCallbackInfo, painter: &egui_glow::Painter, radius: f32, opacity: f32) {
    if OFF.load(Ordering::Relaxed) {
        return;
    }
    let gl: &glow::Context = painter.gl();
    let v = info.viewport_in_pixels();
    let mut guard = match GPU.lock() {
        Ok(g) => g,
        Err(poisoned) => poisoned.into_inner(),
    };
    let result = match guard.as_mut() {
        Some(gpu) => gpu.run(gl, (v.left_px, v.from_bottom_px, v.width_px, v.height_px), radius, opacity),
        None => Gpu::new(gl).and_then(|mut gpu| {
            let r = gpu.run(gl, (v.left_px, v.from_bottom_px, v.width_px, v.height_px), radius, opacity);
            *guard = Some(gpu);
            r
        }),
    };
    if let Err(e) = result {
        OFF.store(true, Ordering::Relaxed);
        eprintln!("meow: backdrop blur is off: {}", e);
    }
}

// the callback shape for a region of the window, add it to the backdrop layer before the scrim
pub fn callback(rect: Rect, radius: f32, opacity: f32) -> egui::Shape {
    egui::Shape::Callback(egui::PaintCallback {
        rect,
        callback: Arc::new(egui_glow::CallbackFn::new(move |info, painter| draw(info, painter, radius, opacity))),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn levels_halve_and_stay_positive() {
        assert_eq!(level_size(1280, 800, 0), (1280, 800));
        assert_eq!(level_size(1280, 800, 3), (160, 100));
        assert_eq!(level_size(5, 3, 3), (1, 1));
        assert_eq!(level_size(1, 1, 3), (1, 1));
    }

    #[test]
    fn the_shaders_are_whole() {
        assert!(VERTEX.contains("gl_VertexID") && VERTEX.contains("void main"));
        assert!(FRAGMENT.contains("u_tex") && FRAGMENT.contains("o_color"));
        assert!(!VERTEX.contains("#version") && !FRAGMENT.contains("#version"), "the header depends on the driver");
    }

    #[test]
    fn old_shader_languages_are_refused() {
        assert!(header(egui_glow::ShaderVersion::Gl120).is_none());
        assert!(header(egui_glow::ShaderVersion::Es100).is_none());
        assert!(header(egui_glow::ShaderVersion::Gl140).unwrap().starts_with("#version 140"));
        assert!(header(egui_glow::ShaderVersion::Es300).unwrap().starts_with("#version 300 es"));
    }
}
