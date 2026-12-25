//! Live AI Control HTTP server for Picasso Suite Android (127.0.0.1:7991).
//!
//! Exposes full live control over the visible `StudioApp` window:
//! - `GET  /status`    : full project state (name, resolution, fps, page, playhead, tracks, clips, media)
//! - `POST /page`      : switch live across all 8 pages (Media, Photo, Cut, Edit, Spectra, Color, Decibel, Deliver)
//! - `POST /transport` : play / stop / toggle / seek (`{"action":"play|stop|toggle|seek","frame":0}`)
//! - `POST /open`      : open/import video, image, audio, or `.drp` project (`{"path":"...","place":true}`)
//! - `POST /command`   : dispatch ANY of Picasso Suite's 85+ `picasso_core::Command` JSON commands live
//! - `POST /batch`     : dispatch an array of commands as ONE atomic undo step
//! - `POST /undo`      : undo last edit
//! - `POST /redo`      : redo last undone edit

use picasso_core::Command;
use picasso_ui::StudioApp;
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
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
                log::warn!("PicassoSuite live control failed to bind 127.0.0.1:{port}: {e}");
                return None;
            }
        };
        let (tx, rx) = mpsc::channel::<Cmd>();
        let ctx_slot = Arc::new(Mutex::new(ctx));
        log::info!("PicassoSuite live AI control listening on 127.0.0.1:{port}");
        std::thread::Builder::new()
            .name("picassosuite-live-http".into())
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

    pub fn poll(&self, app: &mut StudioApp, ctx: &egui::Context) {
        let mut changed = false;
        while let Ok(cmd) = self.rx.try_recv() {
            match cmd {
                Cmd::Status { reply } => {
                    let _ = reply.send(app.live_status_json());
                }
                Cmd::Action { path, body, reply } => {
                    let res = dispatch(app, &path, &body);
                    if path != "/status" {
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

fn dispatch(app: &mut StudioApp, path: &str, body: &str) -> String {
    let v: Value = serde_json::from_str(body).unwrap_or(Value::Null);
    match path {
        "/page" => {
            let Some(name) = v.get("page").or_else(|| v.get("name")).and_then(|x| x.as_str()) else {
                return json!({"ok": false, "error": "missing page name"}).to_string();
            };
            app.show_page(name);
            app.live_status_json()
        }
        "/transport" => {
            let action = v.get("action").and_then(|x| x.as_str()).unwrap_or("status");
            let frame = v.get("frame").and_then(|x| x.as_u64());
            app.live_transport(action, frame)
        }
        "/open" => {
            let Some(p) = v.get("path").and_then(|x| x.as_str()) else {
                return json!({"ok": false, "error": "missing path"}).to_string();
            };
            let place = v.get("place").and_then(|x| x.as_bool()).unwrap_or(true);
            app.open_path(p, place);
            json!({"ok": true, "path": p, "place": place}).to_string()
        }
        "/command" => match serde_json::from_value::<Command>(v) {
            Ok(cmd) => app.live_dispatch_command(cmd),
            Err(e) => json!({"ok": false, "error": format!("invalid command JSON: {e}")}).to_string(),
        },
        "/batch" => {
            let arr = v.get("commands").cloned().unwrap_or(v);
            match serde_json::from_value::<Vec<Command>>(arr) {
                Ok(cmds) => app.live_dispatch_batch(cmds),
                Err(e) => json!({"ok": false, "error": format!("invalid commands JSON: {e}")}).to_string(),
            }
        }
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
        Err(_) => write_json(&mut stream, 504, "{\"ok\":false,\"error\":\"timeout waiting for UI frame (keep Picasso Suite visible on screen)\"}"),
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
