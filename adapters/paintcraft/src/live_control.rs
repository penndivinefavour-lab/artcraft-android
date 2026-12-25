//! Live AI Control HTTP server for PaintCraft Android (127.0.0.1:7989).
//!
//! Unlike the headless `paintcraft_cli` MCP server on :27880, commands sent here
//! execute directly on the visible `PaintCraftAndroidApp` window so you can watch
//! strokes, shapes, layers, and opened projects update live on screen.

use paintcraft::App;
use paintcraft_commands::Batch;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::time::Duration;

pub enum Cmd {
    Status { reply: Sender<String> },
    Open { path: PathBuf, reply: Sender<String> },
    Batch { json: String, reply: Sender<String> },
}

pub struct LiveControl {
    rx: Receiver<Cmd>,
}

impl LiveControl {
    pub fn start(port: u16, ctx: egui::Context) -> Option<Self> {
        let listener = match TcpListener::bind(("127.0.0.1", port)) {
            Ok(l) => l,
            Err(e) => {
                log::warn!("PaintCraft live control failed to bind 127.0.0.1:{port}: {e}");
                return None;
            }
        };
        let (tx, rx) = mpsc::channel::<Cmd>();
        let ctx_slot = Arc::new(Mutex::new(ctx));
        log::info!("PaintCraft live AI control listening on 127.0.0.1:{port}");
        std::thread::Builder::new()
            .name("paintcraft-live-http".into())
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

    pub fn poll(&self, app: &mut App, ctx: &egui::Context) {
        let mut changed = false;
        while let Ok(cmd) = self.rx.try_recv() {
            match cmd {
                Cmd::Status { reply } => {
                    let _ = reply.send(app.live_state_json());
                }
                Cmd::Open { path, reply } => {
                    let res = match app.live_open_path(&path) {
                        Ok(()) => {
                            changed = true;
                            format!(
                                "{{\"ok\":true,\"path\":{}}}",
                                serde_json::to_string(&path.to_string_lossy()).unwrap_or_else(|_| "\"\"".into())
                            )
                        }
                        Err(e) => format!(
                            "{{\"ok\":false,\"error\":{}}}",
                            serde_json::to_string(&e).unwrap_or_else(|_| "\"error\"".into())
                        ),
                    };
                    let _ = reply.send(res);
                }
                Cmd::Batch { json, reply } => {
                    let res = match serde_json::from_str::<Batch>(&json) {
                        Ok(batch) => {
                            changed = true;
                            app.live_commit_batch(batch)
                        }
                        Err(e) => format!(
                            "{{\"ok\":false,\"error\":{}}}",
                            serde_json::to_string(&e.to_string()).unwrap_or_else(|_| "\"parse error\"".into())
                        ),
                    };
                    let _ = reply.send(res);
                }
            }
        }
        if changed {
            ctx.request_repaint();
        }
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
    let path = parts[1];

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

    let (reply_tx, reply_rx) = mpsc::channel();
    let cmd = match (method, path) {
        ("GET", "/status") | ("GET", "/") => Cmd::Status { reply: reply_tx },
        ("POST", "/open") => {
            let p = serde_json::from_str::<serde_json::Value>(&body_str)
                .ok()
                .and_then(|v| v.get("path").and_then(|s| s.as_str()).map(PathBuf::from));
            let Some(path) = p else {
                write_json(&mut stream, 400, "{\"ok\":false,\"error\":\"missing path\"}");
                return;
            };
            Cmd::Open { path, reply: reply_tx }
        }
        ("POST", "/batch") => Cmd::Batch { json: body_str, reply: reply_tx },
        ("OPTIONS", _) => {
            let _ = stream.write_all(b"HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Headers: Content-Type\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nConnection: close\r\n\r\n");
            return;
        }
        _ => {
            write_json(&mut stream, 404, "{\"ok\":false,\"error\":\"not found\"}");
            return;
        }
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
        Err(_) => write_json(&mut stream, 504, "{\"ok\":false,\"error\":\"timeout waiting for UI frame (keep PaintCraft visible on screen)\"}"),
    }
}

fn write_json(stream: &mut TcpStream, status: u16, body: &str) {
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        404 => "Not Found",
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
