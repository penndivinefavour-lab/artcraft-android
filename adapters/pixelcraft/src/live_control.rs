//! Live AI Control HTTP server for PixelCraft Android (127.0.0.1:7990).
//!
//! Drives the visible `PixelCraft` editor session directly so every pixel,
//! rect, line, ellipse, layer, and frame updates live on screen in split screen.

use pixelcraft_desktop::PixelCraft;
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::time::Duration;

pub enum Cmd {
    Status { reply: Sender<String> },
    Action { path: String, body: String, reply: Sender<String> },
}

pub struct LiveControl {
    rx: Receiver<Cmd>,
}

impl LiveControl {
    pub fn start(port: u16, ctx: egui::Context) -> Option<Self> {
        let listener = match TcpListener::bind(("127.0.0.1", port)) {
            Ok(l) => l,
            Err(e) => {
                log::warn!("PixelCraft live control failed to bind 127.0.0.1:{port}: {e}");
                return None;
            }
        };
        let (tx, rx) = mpsc::channel::<Cmd>();
        let ctx_slot = Arc::new(Mutex::new(ctx));
        log::info!("PixelCraft live AI control listening on 127.0.0.1:{port}");
        std::thread::Builder::new()
            .name("pixelcraft-live-http".into())
            .spawn(move || {
                for stream in listener.incoming().flatten() {
                    let tx = tx.clone();
                    let ctx_slot = Arc::clone(&ctx_slot);
                    std::thread::spawn(move || handle_client(stream, tx, ctx_slot));
                }
            })
            .ok()?;
        Some(Self { rx })
    }

    pub fn poll(&self, app: &mut PixelCraft, ctx: &egui::Context) {
        let mut changed = false;
        while let Ok(cmd) = self.rx.try_recv() {
            match cmd {
                Cmd::Status { reply } => {
                    let _ = reply.send(app.live_status_json());
                }
                Cmd::Action { path, body, reply } => {
                    let v: Value = serde_json::from_str(&body).unwrap_or(Value::Null);
                    let res = dispatch(app, &path, &v);
                    if path != "/status" && path != "/get_canvas" {
                        changed = true;
                    }
                    let _ = reply.send(res);
                }
            }
        }
        if changed {
            ctx.request_repaint();
        }
    }
}

fn parse_color(v: Option<&Value>, default: [u8; 4]) -> [u8; 4] {
    let Some(s) = v.and_then(|x| x.as_str()) else { return default };
    let h = s.trim_start_matches('#');
    if h.len() == 6 {
        let r = u8::from_str_radix(&h[0..2], 16).unwrap_or(default[0]);
        let g = u8::from_str_radix(&h[2..4], 16).unwrap_or(default[1]);
        let b = u8::from_str_radix(&h[4..6], 16).unwrap_or(default[2]);
        [r, g, b, 255]
    } else if h.len() == 8 {
        let r = u8::from_str_radix(&h[0..2], 16).unwrap_or(default[0]);
        let g = u8::from_str_radix(&h[2..4], 16).unwrap_or(default[1]);
        let b = u8::from_str_radix(&h[4..6], 16).unwrap_or(default[2]);
        let a = u8::from_str_radix(&h[6..8], 16).unwrap_or(default[3]);
        [r, g, b, a]
    } else {
        default
    }
}

fn opt_usize(v: &Value, key: &str) -> Option<usize> {
    v.get(key).and_then(|x| x.as_u64()).map(|x| x as usize)
}

fn dispatch(app: &mut PixelCraft, path: &str, v: &Value) -> String {
    match path {
        "/new" => {
            let w = v.get("width").and_then(|x| x.as_u64()).unwrap_or(32).clamp(1, 512) as usize;
            let h = v.get("height").and_then(|x| x.as_u64()).unwrap_or(32).clamp(1, 512) as usize;
            let bg = v.get("background").and_then(|x| if x.is_null() { None } else { Some(parse_color(Some(x), [0, 0, 0, 0])) });
            app.live_new_canvas(w, h, bg)
        }
        "/pixels" => {
            let layer = opt_usize(v, "layer");
            let frame = opt_usize(v, "frame");
            let remember = v.get("remember").and_then(|x| x.as_bool()).unwrap_or(true);
            let mut pts: Vec<(i32, i32, [u8; 4])> = Vec::new();
            let fallback = parse_color(v.get("color"), [255, 255, 255, 255]);
            if let Some(arr) = v.get("pixels").and_then(|x| x.as_array()) {
                for item in arr {
                    let x = item.get("x").and_then(|n| n.as_i64()).unwrap_or(0) as i32;
                    let y = item.get("y").and_then(|n| n.as_i64()).unwrap_or(0) as i32;
                    let c = if item.get("color").is_some() {
                        parse_color(item.get("color"), fallback)
                    } else {
                        fallback
                    };
                    pts.push((x, y, c));
                }
            }
            app.live_set_pixels(&pts, layer, frame, remember)
        }
        "/rect" => {
            let x1 = v.get("x1").and_then(|x| x.as_i64()).unwrap_or(0) as i32;
            let y1 = v.get("y1").and_then(|x| x.as_i64()).unwrap_or(0) as i32;
            let x2 = v.get("x2").and_then(|x| x.as_i64()).unwrap_or(x1 as i64) as i32;
            let y2 = v.get("y2").and_then(|x| x.as_i64()).unwrap_or(y1 as i64) as i32;
            let c = parse_color(v.get("color"), [255, 255, 255, 255]);
            let filled = v.get("filled").and_then(|x| x.as_bool()).unwrap_or(true);
            app.live_fill_rect(x1, y1, x2, y2, c, filled, opt_usize(v, "layer"), opt_usize(v, "frame"))
        }
        "/line" => {
            let x1 = v.get("x1").and_then(|x| x.as_i64()).unwrap_or(0) as i32;
            let y1 = v.get("y1").and_then(|x| x.as_i64()).unwrap_or(0) as i32;
            let x2 = v.get("x2").and_then(|x| x.as_i64()).unwrap_or(x1 as i64) as i32;
            let y2 = v.get("y2").and_then(|x| x.as_i64()).unwrap_or(y1 as i64) as i32;
            let c = parse_color(v.get("color"), [255, 255, 255, 255]);
            let size = v.get("size").and_then(|x| x.as_i64()).unwrap_or(1).clamp(1, 32) as i32;
            app.live_draw_line(x1, y1, x2, y2, c, size, opt_usize(v, "layer"), opt_usize(v, "frame"))
        }
        "/ellipse" => {
            let x1 = v.get("x1").and_then(|x| x.as_i64()).unwrap_or(0) as i32;
            let y1 = v.get("y1").and_then(|x| x.as_i64()).unwrap_or(0) as i32;
            let x2 = v.get("x2").and_then(|x| x.as_i64()).unwrap_or(x1 as i64) as i32;
            let y2 = v.get("y2").and_then(|x| x.as_i64()).unwrap_or(y1 as i64) as i32;
            let c = parse_color(v.get("color"), [255, 255, 255, 255]);
            let filled = v.get("filled").and_then(|x| x.as_bool()).unwrap_or(true);
            app.live_draw_ellipse(x1, y1, x2, y2, c, filled, opt_usize(v, "layer"), opt_usize(v, "frame"))
        }
        "/fill" => {
            let x = v.get("x").and_then(|x| x.as_i64()).unwrap_or(0) as i32;
            let y = v.get("y").and_then(|x| x.as_i64()).unwrap_or(0) as i32;
            let c = parse_color(v.get("color"), [255, 255, 255, 255]);
            app.live_flood_fill(x, y, c, opt_usize(v, "layer"), opt_usize(v, "frame"))
        }
        "/add_layer" => app.live_add_layer(),
        "/add_frame" => {
            let dup = v.get("duplicate").and_then(|x| x.as_bool()).unwrap_or(false);
            app.live_add_frame(dup)
        }
        "/set_layer" => app.live_set_layer(opt_usize(v, "layer").unwrap_or(0)),
        "/set_frame" => app.live_set_frame(opt_usize(v, "frame").unwrap_or(0)),
        "/open" => {
            if let Some(p) = v.get("path").and_then(|x| x.as_str()) {
                app.open_recent(PathBuf::from(p));
                json!({"ok": true, "path": p}).to_string()
            } else {
                json!({"ok": false, "error": "missing path"}).to_string()
            }
        }
        "/get_canvas" => app.live_get_canvas_json(opt_usize(v, "frame")),
        "/undo" => app.live_undo(),
        "/redo" => app.live_redo(),
        _ => json!({"ok": false, "error": format!("unknown endpoint: {path}")}).to_string(),
    }
}

fn handle_client(mut stream: TcpStream, tx: Sender<Cmd>, ctx_slot: Arc<Mutex<egui::Context>>) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(15)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(15)));
    let Ok(clone) = stream.try_clone() else { return };
    let mut reader = BufReader::new(clone);

    let mut req_line = String::new();
    if reader.read_line(&mut req_line).unwrap_or(0) == 0 {
        return;
    }
    let parts: Vec<&str> = req_line.split_whitespace().collect();
    if parts.len() < 2 {
        return;
    }
    let method = parts[0];
    let path = parts[1].split('?').next().unwrap_or(parts[1]).to_string();

    let mut content_len: usize = 0;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).unwrap_or(0) == 0 {
            break;
        }
        if line == "\r\n" || line == "\n" {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("content-length") {
                content_len = v.trim().parse().unwrap_or(0);
            }
        }
    }

    let mut body = vec![0u8; content_len.min(16 * 1024 * 1024)];
    if !body.is_empty() && reader.read_exact(&mut body).is_err() {
        write_json(&mut stream, 400, "{\"ok\":false,\"error\":\"incomplete body\"}");
        return;
    }
    let body_str = String::from_utf8_lossy(&body).to_string();

    if method == "OPTIONS" {
        let _ = stream.write_all(b"HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Headers: Content-Type\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nConnection: close\r\n\r\n");
        return;
    }

    let (reply_tx, reply_rx) = mpsc::channel();
    let cmd = if method == "GET" && (path == "/status" || path == "/") {
        Cmd::Status { reply: reply_tx }
    } else if method == "POST" || method == "GET" {
        Cmd::Action { path, body: body_str, reply: reply_tx }
    } else {
        write_json(&mut stream, 405, "{\"ok\":false,\"error\":\"method not allowed\"}");
        return;
    };

    if tx.send(cmd).is_err() {
        write_json(&mut stream, 503, "{\"ok\":false,\"error\":\"ui closed\"}");
        return;
    }
    if let Ok(ctx) = ctx_slot.lock() {
        ctx.request_repaint();
    }
    match reply_rx.recv_timeout(Duration::from_secs(20)) {
        Ok(json) => write_json(&mut stream, 200, &json),
        Err(_) => write_json(&mut stream, 504, "{\"ok\":false,\"error\":\"timeout waiting for UI frame (keep PixelCraft visible on screen)\"}"),
    }
}

fn write_json(stream: &mut TcpStream, status: u16, body: &str) {
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        405 => "Method Not Allowed",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        _ => "Error",
    };
    let resp = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    let _ = stream.write_all(resp.as_bytes());
    let _ = stream.flush();
}
