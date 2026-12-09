use eframe::egui::{ColorImage, TextureHandle, TextureOptions};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{sync_channel, Receiver, TryRecvError};
use std::time::Instant;

// frames are decoded by the ffmpeg of the system and read from a pipe, the window has no decoder of its own.
// the longest edge of a decoded frame and the frame rate cap bound what the pipe and the texture upload cost
const MAX_EDGE: u32 = 1280;
const MAX_FPS: f64 = 30.0;
// frames queued between the reader thread and the window, a slow window blocks the decoder instead of growing memory
const QUEUE: usize = 3;
// the most of ffmpeg's complaint kept for the message
const STDERR_MAX: u64 = 2048;

#[derive(Clone, Debug, PartialEq)]
pub struct Info {
    pub width: u32,
    pub height: u32,
    pub fps: f64,
    pub duration: f64,
    pub video: bool,
    pub audio: bool,
}

// the output of `ffprobe -show_entries stream=codec_type,width,height,avg_frame_rate:format=duration`
pub fn parse_probe(text: &str) -> Result<Info, String> {
    let mut info = Info { width: 0, height: 0, fps: 0.0, duration: 0.0, video: false, audio: false };
    let mut codec = "";
    let mut in_stream = false;
    for line in text.lines() {
        match line.trim() {
            "[STREAM]" => {
                in_stream = true;
                codec = "";
            }
            "[/STREAM]" => {
                in_stream = false;
                codec = "";
            }
            l => {
                let Some((key, value)) = l.split_once('=') else { continue };
                match (key, in_stream) {
                    ("codec_type", true) => {
                        codec = if value == "video" { "video" } else if value == "audio" { "audio" } else { "" };
                        // the first video stream is the one played, a cover picture after it is ignored
                        if codec == "video" && !info.video {
                            info.video = true;
                        } else if codec == "video" {
                            codec = "";
                        }
                        if codec == "audio" {
                            info.audio = true;
                        }
                    }
                    ("width", true) if codec == "video" => info.width = value.parse().unwrap_or(0),
                    ("height", true) if codec == "video" => info.height = value.parse().unwrap_or(0),
                    ("avg_frame_rate", true) if codec == "video" => info.fps = parse_rate(value),
                    ("duration", false) => info.duration = value.parse().unwrap_or(0.0),
                    _ => {}
                }
            }
        }
    }
    if info.video && (info.width == 0 || info.height == 0) {
        return Err("the video stream has no size".to_string());
    }
    if !info.video && !info.audio {
        return Err("no video or audio stream in the file".to_string());
    }
    if !info.duration.is_finite() || info.duration < 0.0 {
        info.duration = 0.0;
    }
    Ok(info)
}

fn parse_rate(s: &str) -> f64 {
    let (a, b) = s.split_once('/').unwrap_or((s, "1"));
    match (a.parse::<f64>(), b.parse::<f64>()) {
        (Ok(a), Ok(b)) if b > 0.0 && a.is_finite() => a / b,
        _ => 0.0,
    }
}

// the size frames are decoded at: the source size cut down to MAX_EDGE, both sides even and at least 2
pub fn frame_size(width: u32, height: u32) -> (u32, u32) {
    let scale = (MAX_EDGE as f64 / width.max(height).max(1) as f64).min(1.0);
    let even = |v: u32| (((v as f64 * scale).round() as u32) & !1).max(2);
    (even(width), even(height))
}

pub fn clock(secs: f64) -> String {
    let t = secs.max(0.0) as u64;
    if t >= 3600 {
        format!("{}:{:02}:{:02}", t / 3600, t / 60 % 60, t % 60)
    } else {
        format!("{}:{:02}", t / 60, t % 60)
    }
}

pub fn probe(path: &Path) -> Result<Info, String> {
    let out = Command::new("ffprobe")
        .args(["-v", "error", "-show_entries", "stream=codec_type,width,height,avg_frame_rate:format=duration", "-of", "default"])
        .arg(path)
        .stdin(Stdio::null())
        .output()
        .map_err(|e| format!("ffprobe: {} (the player needs ffmpeg on the PATH)", e))?;
    if !out.status.success() {
        return Err(format!("ffprobe: {}", String::from_utf8_lossy(&out.stderr).trim()));
    }
    parse_probe(&String::from_utf8_lossy(&out.stdout))
}

enum Msg {
    Frame(Vec<u8>),
    // the pipe closed, with what ffmpeg said on stderr
    End(String),
}

pub struct Player {
    path: PathBuf,
    pub info: Info,
    out: (u32, u32),
    fps: f64,
    pub playing: bool,
    // position at the moment the clock started, and that moment
    base: f64,
    started: Instant,
    rx: Option<Receiver<Msg>>,
    decoder: Option<Child>,
    audio: Option<Child>,
    // time of the frame number `idx` of the running decoder is frame_origin + idx / fps
    frame_origin: f64,
    idx: u64,
    pending: Option<(f64, Vec<u8>)>,
    pub texture: Option<TextureHandle>,
    pub error: Option<String>,
    // ffplay is missing or failed, the clip plays without sound
    pub silent: Option<String>,
    id: u64,
}

impl Player {
    pub fn open(id: u64, path: &Path) -> Result<Player, String> {
        let info = probe(path)?;
        let out = if info.video { frame_size(info.width, info.height) } else { (0, 0) };
        let fps = if info.fps > 0.0 { info.fps.min(MAX_FPS) } else { 24.0 };
        let mut p = Player { path: path.to_path_buf(), info, out, fps, playing: false, base: 0.0, started: Instant::now(), rx: None, decoder: None, audio: None, frame_origin: 0.0, idx: 0, pending: None, texture: None, error: None, silent: None, id };
        // the first frame is the poster until play is pressed
        if p.info.video {
            p.start_decoder(0.0, Some(1));
        }
        Ok(p)
    }

    pub fn pos(&self) -> f64 {
        let t = if self.playing { self.base + self.started.elapsed().as_secs_f64() } else { self.base };
        if self.info.duration > 0.0 { t.min(self.info.duration) } else { t }
    }

    pub fn at_end(&self) -> bool {
        self.info.duration > 0.0 && self.pos() >= self.info.duration - 0.05
    }

    pub fn frame_dims(&self) -> (u32, u32) {
        self.out
    }

    pub fn play(&mut self) {
        if self.playing {
            return;
        }
        if self.at_end() {
            self.base = 0.0;
        }
        self.error = None;
        self.kill();
        self.started = Instant::now();
        self.playing = true;
        if self.info.video {
            self.start_decoder(self.base, None);
        }
        if self.info.audio {
            self.start_audio(self.base);
        }
    }

    pub fn pause(&mut self) {
        if !self.playing {
            return;
        }
        self.base = self.pos();
        self.playing = false;
        self.kill();
    }

    pub fn toggle(&mut self) {
        if self.playing {
            self.pause();
        } else {
            self.play();
        }
    }

    pub fn seek(&mut self, to: f64) {
        let to = if self.info.duration > 0.0 { to.clamp(0.0, self.info.duration) } else { to.max(0.0) };
        let was = self.playing;
        self.kill();
        self.base = to;
        self.started = Instant::now();
        self.playing = was;
        self.error = None;
        if self.info.video {
            self.start_decoder(to, if was { None } else { Some(1) });
        }
        if was && self.info.audio {
            self.start_audio(to);
        }
    }

    fn kill(&mut self) {
        // dropping the receiver ends the reader thread at its next send, killing ffmpeg ends a blocked read
        self.rx = None;
        self.pending = None;
        for child in [self.decoder.take(), self.audio.take()].into_iter().flatten() {
            let mut child = child;
            let _ = child.kill();
            let _ = child.wait();
        }
    }

    fn start_decoder(&mut self, from: f64, limit: Option<u32>) {
        let (w, h) = self.out;
        let mut cmd = Command::new("ffmpeg");
        cmd.args(["-v", "error", "-nostdin", "-ss", &format!("{:.3}", from), "-i"]).arg(&self.path);
        cmd.args(["-an", "-vf", &format!("scale={}:{}:flags=bilinear,fps={}", w, h, self.fps)]);
        if let Some(n) = limit {
            cmd.args(["-frames:v", &n.to_string()]);
        }
        cmd.args(["-f", "rawvideo", "-pix_fmt", "rgba", "-"]).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(e) => {
                self.error = Some(format!("ffmpeg: {} (the player needs ffmpeg on the PATH)", e));
                return;
            }
        };
        let (Some(mut stdout), Some(mut stderr)) = (child.stdout.take(), child.stderr.take()) else {
            let _ = child.kill();
            let _ = child.wait();
            self.error = Some("ffmpeg: no pipes".to_string());
            return;
        };
        let (tx, rx) = sync_channel(QUEUE);
        let len = w as usize * h as usize * 4;
        std::thread::spawn(move || {
            loop {
                let mut frame = vec![0u8; len];
                if stdout.read_exact(&mut frame).is_err() {
                    break;
                }
                if tx.send(Msg::Frame(frame)).is_err() {
                    return;
                }
            }
            let mut said = String::new();
            let _ = stderr.take(STDERR_MAX).read_to_string(&mut said);
            let _ = tx.send(Msg::End(said.trim().to_string()));
        });
        self.rx = Some(rx);
        self.decoder = Some(child);
        self.frame_origin = from;
        self.idx = 0;
        self.pending = None;
    }

    // sound comes from ffplay with no window, started at the same position as the picture. it drifts by the
    // time ffplay takes to start, a few tenths of a second
    fn start_audio(&mut self, from: f64) {
        let mut cmd = Command::new("ffplay");
        cmd.args(["-nodisp", "-autoexit", "-loglevel", "quiet", "-vn", "-ss", &format!("{:.3}", from), "-i"]).arg(&self.path);
        cmd.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        match cmd.spawn() {
            Ok(c) => {
                self.audio = Some(c);
                self.silent = None;
            }
            Err(e) => self.silent = Some(format!("no sound: ffplay: {}", e)),
        }
    }

    // takes the frames that are due and uploads the newest one, stops the clock at the end of the clip
    pub fn tick(&mut self, ctx: &eframe::egui::Context) {
        let now = self.pos();
        let mut latest: Option<Vec<u8>> = None;
        if let Some(rx) = &self.rx {
            loop {
                if self.pending.is_none() {
                    match rx.try_recv() {
                        Ok(Msg::Frame(data)) => {
                            let t = self.frame_origin + self.idx as f64 / self.fps;
                            self.idx += 1;
                            self.pending = Some((t, data));
                        }
                        Ok(Msg::End(said)) => {
                            if self.idx == 0 && !said.is_empty() {
                                self.error = Some(format!("ffmpeg: {}", said));
                            }
                            break;
                        }
                        Err(TryRecvError::Empty | TryRecvError::Disconnected) => break,
                    }
                }
                match &self.pending {
                    Some((t, _)) if *t <= now => latest = self.pending.take().map(|(_, d)| d),
                    _ => break,
                }
            }
        }
        if let Some(data) = latest {
            let (w, h) = self.out;
            let img = ColorImage::from_rgba_unmultiplied([w as usize, h as usize], &data);
            match &mut self.texture {
                Some(t) => t.set(img, TextureOptions::LINEAR),
                None => self.texture = Some(ctx.load_texture(format!("clip-{}", self.id), img, TextureOptions::LINEAR)),
            }
        }
        if self.playing {
            if self.at_end() {
                self.pause();
                self.base = self.info.duration;
            }
            ctx.request_repaint();
        }
    }
}

impl Drop for Player {
    fn drop(&mut self) {
        self.kill();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PROBE: &str = "[STREAM]\ncodec_type=video\nwidth=1920\nheight=1080\navg_frame_rate=30000/1001\n[/STREAM]\n[STREAM]\ncodec_type=audio\n[/STREAM]\n[STREAM]\ncodec_type=video\nwidth=300\nheight=300\navg_frame_rate=0/0\n[/STREAM]\n[FORMAT]\nduration=12.500000\n[/FORMAT]\n";

    #[test]
    fn the_probe_output_is_read() {
        let i = parse_probe(PROBE).unwrap();
        assert_eq!((i.width, i.height, i.video, i.audio), (1920, 1080, true, true));
        assert!((i.fps - 29.97).abs() < 0.01);
        assert_eq!(i.duration, 12.5);
        let audio = parse_probe("[STREAM]\ncodec_type=audio\n[/STREAM]\n[FORMAT]\nduration=3.0\n[/FORMAT]\n").unwrap();
        assert!(!audio.video && audio.audio);
        assert!(parse_probe("").is_err());
        assert!(parse_probe("[STREAM]\ncodec_type=video\nwidth=0\nheight=0\n[/STREAM]\n").is_err());
        assert!(parse_probe("[STREAM]\ncodec_type=data\n[/STREAM]\n").is_err());
        assert_eq!(parse_rate("0/0"), 0.0);
        assert_eq!(parse_rate("25"), 25.0);
    }

    #[test]
    fn frames_are_cut_down_and_even() {
        assert_eq!(frame_size(1920, 1080), (1280, 720));
        assert_eq!(frame_size(640, 480), (640, 480));
        assert_eq!(frame_size(641, 479), (640, 478));
        assert_eq!(frame_size(1080, 1920), (720, 1280));
        assert_eq!(frame_size(1, 1), (2, 2));
        assert_eq!(frame_size(8000, 10), (1280, 2));
    }

    #[test]
    fn the_clock_reads_like_a_player() {
        assert_eq!(clock(0.0), "0:00");
        assert_eq!(clock(75.9), "1:15");
        assert_eq!(clock(3725.0), "1:02:05");
        assert_eq!(clock(-4.0), "0:00");
    }

    fn ffmpeg_here() -> bool {
        Command::new("ffmpeg").arg("-version").stdout(Stdio::null()).stderr(Stdio::null()).status().map(|s| s.success()).unwrap_or(false)
    }

    // a one second clip made by the local ffmpeg, no files from outside
    #[test]
    fn a_real_clip_is_probed_decoded_and_seeked() {
        if !ffmpeg_here() {
            eprintln!("ffmpeg is not installed, the decode test is skipped");
            return;
        }
        let d = std::env::temp_dir().join(format!("meow-player-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        let clip = d.join("t.mp4");
        let made = Command::new("ffmpeg")
            .args(["-v", "error", "-f", "lavfi", "-i", "testsrc=size=64x48:rate=10:duration=1", "-pix_fmt", "yuv420p", "-y"])
            .arg(&clip)
            .status()
            .unwrap();
        assert!(made.success());
        let info = probe(&clip).unwrap();
        assert_eq!((info.width, info.height, info.video, info.audio), (64, 48, true, false));
        assert!((info.duration - 1.0).abs() < 0.2, "{}", info.duration);
        let ctx = eframe::egui::Context::default();
        let mut p = Player::open(1, &clip).unwrap();
        // the poster arrives without play
        let mut waited = 0;
        while p.texture.is_none() && waited < 100 {
            std::thread::sleep(std::time::Duration::from_millis(50));
            p.tick(&ctx);
            waited += 1;
        }
        assert!(p.texture.is_some(), "no poster frame: {:?}", p.error);
        assert_eq!(p.frame_dims(), (64, 48));
        // a seek while paused keeps the clock where it was put and decodes a new frame
        p.seek(0.5);
        assert!((p.pos() - 0.5).abs() < 1e-6 && !p.playing);
        // playing from the start pulls frames at the clock of the clip and stops at its end
        p.seek(0.0);
        p.play();
        assert!(p.playing);
        let began = Instant::now();
        while p.playing && began.elapsed().as_secs() < 5 {
            std::thread::sleep(std::time::Duration::from_millis(20));
            p.tick(&ctx);
        }
        assert!(!p.playing, "the clock did not stop at the end");
        assert!(p.idx >= 8, "only {} frames came in a second of 10 fps", p.idx);
        assert!(p.at_end());
        p.seek(0.5);
        p.play();
        p.pause();
        assert!(!p.playing && p.pos() >= 0.5);
        p.seek(10.0);
        assert!(p.at_end());
        drop(p);
        std::fs::remove_dir_all(&d).unwrap();
    }
}
