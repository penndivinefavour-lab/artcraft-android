#!/usr/bin/env bash
# Core orchestrator for ArtCraft Android builds.
# Reduced from 8,322 lines to a concise modular driver (issue #73).
set -Eeuo pipefail

MODE="${1:-release}"
shift || true
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
export GIT_LFS_SKIP_SMUDGE=1
export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-4}"
cd "$ROOT"

usage() {
    cat <<'USAGE'
Usage:
  bash build.sh -pdfcraft [options]
  bash build-debug.sh -photocraft [options]

Required:
  -<app>              App to build (leading hyphen)

Options:
  -stable             Build against latest stable release tag (default)
  -main, -latest      Build against upstream main branch
  -tag=<tag>          Build against a specific git tag
  -branch=<branch>    Build against a specific git branch
  -appname=<name>     Override the display name (default: app's built-in title)
  -packagename=<pkg>  Override the Android package (default: com.artcraft.<app>)
  -appicon=<path>     Use a custom launcher icon PNG (default: app's own icon)
  --no-buttons        Build without virtual Shift/Ctrl/Alt and Cut/Copy/Paste/Delete buttons
  --noupdate          Skip checking for and downloading newer source
  -h, --help          Show this help

App names:
  photocraft vectorcraft filmcraft lightcraft pdfcraft effectcraft
  designcraft figcraft wordcraft soundcraft deckcraft cadcraft gridcraft
  subcraft solidcraft materialcraft texturecraft
  notecraft diagramcraft paintcraft bimcraft tracedraw picassosuite capsulecraft humanmotioncraft
  rustgis earthcraft mapcraft prowave transit anicraft coiman-tablet coiman-mobile pcbcraft clothcraft rscode fieldcraft papercraft ferrite pixelcraft

Examples:
  bash build.sh -photocraft
  bash build.sh -photocraft -appname=notPhotoshop
  bash build.sh -photocraft -packagename=com.adobe.photoshow
  bash build.sh -photocraft -appicon=/path/to/icon.png
  bash build.sh -photocraft -appname=MyApp -packagename=com.example.myapp -appicon=icon.png

Files created by the builder stay under this directory:
  source/<app>/     checked-out source plus generated Android launcher
  build/<app>/      Cargo build output
  output/           final APKs
  logs/             build logs
  keys/             persistent local signing key (keep it safe)
USAGE
}

if [[ "$MODE" != "release" && "$MODE" != "debug" ]]; then
    echo "Internal error: build mode must be release or debug." >&2
    exit 2
fi

# Parse optional arguments
APPNAME=""
PACKAGENAME=""
APPICON=""
NO_BUTTONS="${NO_BUTTONS:-false}"
BUILD_SOURCE="${BUILD_SOURCE:-stable}"
UPDATE_SOURCE="${UPDATE_SOURCE:-true}"
RAW_APP=""
while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --no-buttons|-no-buttons)
            NO_BUTTONS="true"
            export ARTCRAFT_NO_BUTTONS="1"
            shift
            ;;
        --noupdate|-noupdate)
            UPDATE_SOURCE="false"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -stable)
            BUILD_SOURCE="stable"
            shift
            ;;
        -main|-latest)
            BUILD_SOURCE="main"
            shift
            ;;
        -tag=*)
            BUILD_SOURCE="${1#-tag=}"
            shift
            ;;
        -branch=*)
            BUILD_SOURCE="${1#-branch=}"
            shift
            ;;
        -source=*)
            BUILD_SOURCE="${1#-source=}"
            shift
            ;;
        -appname=*)
            APPNAME="${1#-appname=}"
            shift
            ;;
        -packagename=*)
            PACKAGENAME="${1#-packagename=}"
            shift
            ;;
        -appicon=*)
            APPICON="${1#-appicon=}"
            shift
            ;;
        -*)
            if [[ -n "$RAW_APP" ]]; then
                echo "Multiple app targets specified: $RAW_APP and $1" >&2
                usage
                exit 2
            fi
            RAW_APP="$1"
            shift
            ;;
        *)
            echo "Unexpected argument: $1" >&2
            usage
            exit 2
            ;;
    esac
done

if [[ -z "$RAW_APP" ]]; then
    echo "Missing required app argument." >&2
    usage
    exit 2
fi
[[ "$RAW_APP" == -* ]] || { echo "Use a leading hyphen, for example: bash build.sh -pdfcraft" >&2; usage; exit 2; }
APP="${RAW_APP#-}"
[[ "$APP" != -* && "$APP" =~ ^[a-z][a-z-]*[a-z]$ ]] || { echo "Invalid app name: $RAW_APP" >&2; usage; exit 2; }

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
BUILDER_VERSION="0.8.25"
UPDATE_API_URL="https://api.github.com/repos/MostafaXS1/artcraft-android/releases/latest"
UPDATE_PAGE_URL="https://github.com/MostafaXS1/artcraft-android/releases/latest"

mkdir -p "$ROOT/source" "$ROOT/build" "$ROOT/output" "$ROOT/logs" "$ROOT/keys" "$ROOT/adapters"

# Name the failing line if a command fails unexpectedly
trap 'rc=$?; echo >&2; echo "ERROR: the build stopped at line $LINENO: $BASH_COMMAND (exit $rc)" >&2; echo "No source checkout or existing project files were deleted." >&2; exit $rc' ERR

say() {
    local step="$1"; shift
    printf '\n[%s/8] %s\n' "$step" "$*"
}

fail() {
    echo >&2
    echo "ERROR: $*" >&2
    echo "No source checkout or existing project files were deleted." >&2
    exit 1
}

# Single build lock: prevent concurrent builds that replace each other's launcher crate
BUILD_LOCK="$ROOT/.artcraft-build.lock"
if command -v flock >/dev/null 2>&1; then
    exec {BUILD_LOCK_FD}>>"$BUILD_LOCK"
    if ! flock -n "$BUILD_LOCK_FD"; then
        BUILD_LOCK_HOLDER="$(cat "$BUILD_LOCK" 2>/dev/null || true)"
        fail "another build is already running${BUILD_LOCK_HOLDER:+ (pid $BUILD_LOCK_HOLDER)}. Run builds one after another: two at once replace each other's launcher crate and both can fail. If that process is gone, just run this again. ($BUILD_LOCK)"
    fi
    : >"$BUILD_LOCK"
    printf '%s\n' "$$" >&"$BUILD_LOCK_FD"
fi

command -v cargo >/dev/null 2>&1 || fail "Rust/Cargo is required."
command -v python3 >/dev/null 2>&1 || fail "Python 3.11+ is required (tomllib is used to inspect manifests)."
python3 -c 'import tomllib' >/dev/null 2>&1 || fail "Python 3.11+ with tomllib is required."

# Load modular helper libraries
source "$ROOT/lib/catalog.sh"
source "$ROOT/lib/toolchain.sh"
source "$ROOT/lib/source.sh"
source "$ROOT/lib/vendoring.sh"
source "$ROOT/lib/signing.sh"
source "$ROOT/lib/packaging.sh"

# 1. Resolve app catalog metadata
resolve_app_catalog "$APP"
if [[ -n "$APPNAME" ]]; then TITLE="$APPNAME"; fi

# 2. Toolchain and SDK/NDK bootstrap
init_toolchain

# 3. Source tree fetch and checkout
checkout_app_source

# 4. Source repairs and modifications
python3 "$ROOT/lib/upstream_patches.py" "$ROOT/$SRC" "$APP" "$TITLE"
bash "$ROOT/lib/scrolling.sh" "$ROOT/$SRC" "$APP" "$TITLE"
bash "$ROOT/lib/subcraft.sh" "$ROOT/$SRC" "$APP" "$TITLE"
bash "$ROOT/lib/topbar_modifiers.sh" "$ROOT/$SRC" "$APP" "$TITLE" "$NO_BUTTONS"
bash "$ROOT/lib/about_dialog.sh" "$ROOT/$SRC" "$APP" "$TITLE"
bash "$ROOT/lib/fullscreen_toggle.sh" --patch-src "$ROOT/$SRC" "$APP" "$TITLE"

# 5. Generate or prepare NativeActivity launcher
ANDROID_DIR="$ROOT/$SRC/apps/$APP-android"
say 4 "Preparing the NativeActivity launcher..."
if [[ -x "$ROOT/adapters/$APP/prepare.sh" ]]; then
    echo "Using app-specific adapter: adapters/$APP/prepare.sh"
    bash "$ROOT/adapters/$APP/prepare.sh" "$APP" "$TITLE" "$SRC" "$MODE"
    if [[ -d "$ROOT/$SRC/apps/$APP-android/src" ]]; then
        text_bar_src="$ROOT/templates/android/mobile_text_bar.rs"
        if [[ "$NO_BUTTONS" == "true" ]]; then
            text_bar_src="$ROOT/templates/android/mobile_text_bar_disabled.rs"
        fi
        [[ -f "$text_bar_src" ]] && cp -f "$text_bar_src" "$ROOT/$SRC/apps/$APP-android/src/mobile_text_bar.rs"
        [[ -f "$ROOT/templates/android/touch_gestures.rs" ]] && cp -f "$ROOT/templates/android/touch_gestures.rs" "$ROOT/$SRC/apps/$APP-android/src/touch_gestures.rs"
        [[ -f "$ROOT/templates/android/gpu_fallback.rs" ]] && cp -f "$ROOT/templates/android/gpu_fallback.rs" "$ROOT/$SRC/apps/$APP-android/src/gpu_fallback.rs"
        [[ -f "$ROOT/templates/android/virtual_trackpad.rs" ]] && cp -f "$ROOT/templates/android/virtual_trackpad.rs" "$ROOT/$SRC/apps/$APP-android/src/virtual_trackpad.rs"
        # Sync the SAF Activity from the current template for adapters whose Activity is an
        # unmodified copy of an older template generation (the allowlisted group shares one
        # base copy): adapter Activities are snapshots and otherwise miss template fixes
        # (IME wake handling, staged-sweep changes). Customized Activities keep their copies.
        case " $APP " in
            *" anicraft "*|*" earthcraft "*|*" ferrite "*|*" fieldcraft "*|*" mapcraft "*|*" papercraft "*|*" pcbcraft "*|*" pixelcraft "*|*" prowave "*|*" rustgis "*|*" solidcraft "*|*" transit "*)
                saf_activity=$(find "$ROOT/$SRC/apps/$APP-android/java" -name "*Activity.java" | head -1)
                if [[ -n "$saf_activity" ]]; then
                    saf_pkg=$(sed -n 's/^package \([^;]*\);/\1/p' "$saf_activity" | head -1)
                    saf_cls=$(basename "$saf_activity" .java)
                    saf_tag=$(sed -n 's/.*String TAG = "\([^"]*\)".*/\1/p' "$saf_activity" | head -1)
                    sed -e "s/__PACKAGE__/$saf_pkg/g" -e "s/__CLASS__/$saf_cls/g" -e "s/__TAG__/${saf_tag:-$saf_cls}/g" "$ROOT/templates/android/__CLASS__.java" > "$saf_activity"
                    echo "  -> synced $saf_cls.java from the SAF template"
                fi
                ;;
        esac
        # Sync the Rust SAF bridge from the current template the same way: adapter saf.rs
        # copies are snapshots of an older bridge generation and miss template fixes
        # (blocking pickers, font/mic permission requests, print document). The template
        # is generated inline (`mod saf { ... }`), so unwrap it, and preserve each copy's
        # log marker, Bridge Clone derive, and android_app() helper when present.
        if [[ -f "$ROOT/$SRC/apps/$APP-android/src/saf.rs" ]]; then
            python3 - "$ROOT/templates/android/saf_bridge.rs" "$ROOT/$SRC/apps/$APP-android/src/saf.rs" <<'PY'
import re, sys
from pathlib import Path

tpl = Path(sys.argv[1]).read_text().splitlines()
dst = Path(sys.argv[2])
old = dst.read_text()
start = next(i for i, l in enumerate(tpl) if l.startswith("mod saf {"))
end = max(i for i, l in enumerate(tpl) if l.strip())
text = "\n".join((l[4:] if l.startswith("    ") else l) for l in tpl[start + 1:end]) + "\n"
marker = re.search(r'SAF_MARKER: &str = "([^"]+)"', old)
if marker and f'SAF_MARKER: &str = "{marker.group(1)}"' not in text:
    text = re.sub(r'SAF_MARKER: &str = "[^"]+"', f'SAF_MARKER: &str = "{marker.group(1)}"', text, count=1)
if re.search(r"#\[derive\(Clone\)\]\s*\npub struct Bridge", old) and not re.search(r"#\[derive\(Clone\)\]\s*\npub struct Bridge", text):
    text = text.replace("pub struct Bridge", "#[derive(Clone)]\npub struct Bridge", 1)
if "pub fn android_app" not in text:
    text = text.replace("impl Bridge {", "impl Bridge {\n    pub fn android_app(&self) -> &AndroidApp {\n        &self.app\n    }\n", 1)
custom = sorted(set(re.findall(r'pub fn (\w+)', old)) - set(re.findall(r'pub fn (\w+)', text)) - {"android_app"})
if custom:
    print(f"  -> keeping {dst.name}: adapter-specific bridge methods {custom} not in template")
else:
    dst.write_text(text)
    print(f"  -> synced {dst.name} from the SAF bridge template")
PY
        fi
        if [[ "$APP" == "subcraft" || "$APP" == "tracedraw" || "$APP" == "picassosuite" || "$APP" == "bimcraft" || "$APP" == "earthcraft" || "$APP" == "mapcraft" || "$APP" == "transit" || "$APP" == "papercraft" || "$APP" == "ferrite" || "$APP" == "pixelcraft" || "$APP" == "clothcraft" ]]; then
            sed -i '/source: egui::MouseWheelSource::/d' "$ROOT/$SRC/apps/$APP-android/src/touch_gestures.rs" 2>/dev/null || true
        fi
    fi
else
    python3 "$ROOT/lib/launcher_generator.py" "$ROOT" "$ROOT/$SRC" "$APP" "$TITLE" "$TARGET_SDK" "$APPNAME" "$PACKAGENAME" "$APPICON" "$NO_BUTTONS"
fi

# Install UpdateChecker and ArtCraftIme
UPDATER_DIR="$ANDROID_DIR/java/com/artcraft/updater"
if [[ -d "$ANDROID_DIR/java" ]]; then
    mkdir -p "$UPDATER_DIR"
    python3 "$ROOT/lib/cargo_patches.py" install-updater "$ROOT/templates/android/UpdateCheck.java" "$UPDATER_DIR/UpdateCheck.java" \
        "$BUILDER_VERSION" "$UPDATE_API_URL" "$UPDATE_PAGE_URL"
    echo "  -> installed the update checker (builder version $BUILDER_VERSION)"
fi

IME_DIR="$ANDROID_DIR/java/com/artcraft/ime"
if [[ -d "$ANDROID_DIR/java" ]]; then
    mkdir -p "$IME_DIR"
    cp "$ROOT/templates/android/ArtCraftIme.java" "$IME_DIR/ArtCraftIme.java"
fi


# AntiGem live AI control bridge for DesignCraft (127.0.0.1:7992)
if [[ "$APP" == "designcraft" && -f "$ANDROID_DIR/src/lib.rs" ]]; then
    echo "  -> injecting DesignCraft live AI control (127.0.0.1:7992)..."
    python3 - "$ANDROID_DIR/Cargo.toml" "$ANDROID_DIR/src/lib.rs" "$ANDROID_DIR/src/live_control.rs" <<'DCLIVE'
from pathlib import Path
import re, sys

cargo_p = Path(sys.argv[1])
lib_p = Path(sys.argv[2])
live_p = Path(sys.argv[3])

cargo_s = cargo_p.read_text()
# Detect the exact ui-egui crate alias used by launcher_generator.py
ui_crate = "designcraft_ui_egui"
for m in re.finditer(r'(?m)^([A-Za-z0-9_-]+)\s*=\s*\{[^}]*crates/ui-egui[^}]*\}', cargo_s):
    ui_crate = m.group(1).replace("-", "_")
    break
print(f"     detected ui-egui crate: {ui_crate}")

if "serde_json" not in cargo_s:
    cargo_s = cargo_s.replace("[dependencies]\n", "[dependencies]\nserde_json = \"1\"\n", 1)
    cargo_p.write_text(cargo_s)

live_rs = """//! Live AI Control HTTP server for DesignCraft Android (127.0.0.1:7992).
//! Routes directly into upstream `control::handle(&mut DesignApp, ctx, &ControlRequest)`.

use __UI_CRATE__::control::{self, ControlRequest, Outcome};
use __UI_CRATE__::DesignApp;
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::time::Duration;

pub enum Cmd {
    Rpc { method: String, params: Value, reply: Sender<String> },
}

pub struct LiveControl {
    rx: Mutex<Receiver<Cmd>>,
}

impl LiveControl {
    pub fn start(port: u16, ctx: egui::Context) -> Option<Self> {
        let listener = match TcpListener::bind(("127.0.0.1", port)) {
            Ok(l) => l,
            Err(e) => {
                log::warn!("DesignCraft live control failed to bind 127.0.0.1:{port}: {e}");
                return None;
            }
        };
        let (tx, rx) = mpsc::channel::<Cmd>();
        let ctx_slot = Arc::new(Mutex::new(ctx));
        log::info!("DesignCraft live AI control listening on 127.0.0.1:{port}");
        std::thread::Builder::new()
            .name("designcraft-live-http".into())
            .spawn(move || {
                for stream in listener.incoming().flatten() {
                    let tx = tx.clone();
                    let ctx_slot = Arc::clone(&ctx_slot);
                    std::thread::spawn(move || handle_client(stream, tx, ctx_slot));
                }
            })
            .ok()?;
        Some(Self { rx: Mutex::new(rx) })
    }

    pub fn poll(&self, app: &mut DesignApp, ctx: &egui::Context) {
        let mut changed = false;
        let Ok(rx) = self.rx.lock() else { return };
        while let Ok(Cmd::Rpc { method, params, reply }) = rx.try_recv() {
            let (req, _) = ControlRequest::new(method.clone(), params);
            let body = match control::handle(app, ctx, &req) {
                Outcome::Done(v) => {
                    changed = true;
                    v.to_string()
                }
                Outcome::Screenshot { path, inline } => {
                    changed = true;
                    json!({"ok": true, "queued": "screenshot", "path": path, "inline": inline}).to_string()
                }
            };
            let _ = reply.send(body);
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
    let method_http = parts[0];
    let path = parts[1].split('?').next().unwrap_or(parts[1]).to_string();

    let mut content_len: usize = 0;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).unwrap_or(0) == 0 {
            break;
        }
        if line == "\\r\\n" || line == "\\n" {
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
        write_json(&mut stream, 400, "{\\"ok\\":false,\\"error\\":\\"incomplete body\\"}");
        return;
    }
    if method_http == "OPTIONS" {
        let _ = stream.write_all(b"HTTP/1.1 204 No Content\\r\\nAccess-Control-Allow-Origin: *\\r\\nAccess-Control-Allow-Headers: Content-Type\\r\\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\\r\\nConnection: close\\r\\n\\r\\n");
        return;
    }

    let body_str = String::from_utf8_lossy(&body).to_string();
    let v: Value = serde_json::from_str(&body_str).unwrap_or_else(|_| json!({}));

    let (rpc_method, rpc_params) = match (method_http, path.as_str()) {
        ("GET", "/status") | ("GET", "/") => ("document.inspect".to_string(), json!({})),
        ("GET", "/commands") => ("engine.commands".to_string(), json!({})),
        ("POST", "/rpc") => {
            let Some(m) = v.get("method").and_then(Value::as_str) else {
                write_json(&mut stream, 400, "{\\"ok\\":false,\\"error\\":\\"missing method\\"}");
                return;
            };
            (m.to_string(), v.get("params").cloned().unwrap_or_else(|| json!({})))
        }
        _ => {
            write_json(&mut stream, 404, "{\\"ok\\":false,\\"error\\":\\"not found\\"}");
            return;
        }
    };

    let (reply_tx, reply_rx) = mpsc::channel();
    if tx.send(Cmd::Rpc { method: rpc_method, params: rpc_params, reply: reply_tx }).is_err() {
        write_json(&mut stream, 503, "{\\"ok\\":false,\\"error\\":\\"ui closed\\"}");
        return;
    }
    if let Ok(ctx) = ctx_slot.lock() {
        ctx.request_repaint();
    }
    match reply_rx.recv_timeout(Duration::from_secs(20)) {
        Ok(json) => write_json(&mut stream, 200, &json),
        Err(_) => write_json(&mut stream, 504, "{\\"ok\\":false,\\"error\\":\\"timeout waiting for UI frame (keep DesignCraft visible on screen)\\"}"),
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
        "HTTP/1.1 {status} {reason}\\r\\nContent-Type: application/json\\r\\nAccess-Control-Allow-Origin: *\\r\\nContent-Length: {}\\r\\nConnection: close\\r\\n\\r\\n{body}",
        body.len()
    );
    let _ = stream.write_all(resp.as_bytes());
    let _ = stream.flush();
}
""".replace("__UI_CRATE__", ui_crate)
live_p.write_text(live_rs)

s = lib_p.read_text()
if "mod live_control;" not in s:
    # 1. Declare module
    s = s.rstrip() + "\n\nmod live_control;\n"
    # 2. Poll inside logic() right after fn logic(...) {
    m_logic = re.search(r'(?m)(fn logic\(&mut self,\s*ctx:\s*&egui::Context[^\)]*\)\s*\{)', s)
    if not m_logic:
        raise SystemExit("ERROR: could not find fn logic() in designcraft-android/src/lib.rs")
    poll_code = """
        static LIVE: std::sync::OnceLock<Option<live_control::LiveControl>> = std::sync::OnceLock::new();
        if let Some(live) = LIVE.get_or_init(|| live_control::LiveControl::start(7992, ctx.clone())).as_ref() {
            live.poll(&mut self.inner, ctx);
        }"""
    s = s[:m_logic.end()] + poll_code + s[m_logic.end():]
    lib_p.write_text(s)
    print("     wired DesignCraft live_control (:7992) into fn logic()")
DCLIVE
fi

# AntiGem MCP server bridge for RSCode (127.0.0.1:7995 + mcp.json)
if [[ "$APP" == "rscode" && -f "$ANDROID_DIR/src/lib.rs" ]]; then
    echo "  -> injecting RSCode MCP HTTP server (127.0.0.1:7995)..."
    python3 - "$ANDROID_DIR/Cargo.toml" "$ANDROID_DIR/src/lib.rs" "$ANDROID_DIR/src/mcp_http.rs" <<'RSMCP'
from pathlib import Path
import sys

cargo_p = Path(sys.argv[1])
lib_p = Path(sys.argv[2])
mcp_p = Path(sys.argv[3])

cargo_s = cargo_p.read_text()
if "serde_json" not in cargo_s:
    cargo_s = cargo_s.replace(
        'log = "0.4"',
        'log = "0.4"\nserde_json = "1"',
        1,
    )
    cargo_p.write_text(cargo_s)

mcp_rs = r"""//! AntiGem MCP Streamable HTTP server for RSCode Android (127.0.0.1:7995).
//! Exposes workspace file, search, edit, config, and shell tools directly inside
//! the running RSCode Android process and writes connection details to
//! /sdcard/Android/media/com.artcraft.rscode/files/mcp.json.

use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

const DEFAULT_PORT: u16 = 7995;
const MEDIA_DIR: &str = "/sdcard/Android/media/com.artcraft.rscode/files";

pub fn start() {
    std::thread::Builder::new()
        .name("rscode-mcp-http".into())
        .spawn(|| {
            let listener = match TcpListener::bind(("127.0.0.1", DEFAULT_PORT)) {
                Ok(l) => l,
                Err(_) => match TcpListener::bind(("127.0.0.1", 0)) {
                    Ok(l) => l,
                    Err(e) => {
                        log::warn!("rscode-mcp: failed to bind: {e}");
                        return;
                    }
                },
            };
            let port = listener.local_addr().map(|a| a.port()).unwrap_or(DEFAULT_PORT);
            let token = format!(
                "{:016x}{:08x}",
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map(|d| d.as_nanos() as u64)
                    .unwrap_or(0),
                std::process::id()
            );
            let dir = Path::new(MEDIA_DIR);
            if std::fs::create_dir_all(dir).is_ok() {
                let info = json!({
                    "url": format!("http://127.0.0.1:{port}/mcp"),
                    "port": port,
                    "token": token,
                    "app": "RSCode",
                    "version": "0.1.0"
                });
                let _ = std::fs::write(dir.join("mcp.json"), serde_json::to_string_pretty(&info).unwrap_or_default());
            }
            log::info!("rscode-mcp: listening on http://127.0.0.1:{port}/mcp");
            for stream in listener.incoming().flatten() {
                let tok = token.clone();
                std::thread::spawn(move || handle_conn(stream, &tok));
            }
        })
        .ok();
}

fn handle_conn(mut stream: TcpStream, token: &str) {
    let mut reader = match stream.try_clone() {
        Ok(c) => BufReader::new(c),
        Err(_) => return,
    };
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
    let mut auth = String::new();
    loop {
        let mut h = String::new();
        if reader.read_line(&mut h).unwrap_or(0) == 0 || h == "\r\n" || h == "\n" {
            break;
        }
        if let Some((k, v)) = h.split_once(':') {
            let kl = k.trim().to_ascii_lowercase();
            let vv = v.trim();
            if kl == "content-length" {
                content_len = vv.parse().unwrap_or(0).min(8 * 1024 * 1024);
            } else if kl == "authorization" {
                auth = vv.to_string();
            }
        }
    }
    let mut body = vec![0u8; content_len];
    if content_len > 0 && reader.read_exact(&mut body).is_err() {
        return;
    }
    if method == "GET" && path == "/health" {
        write_http(&mut stream, "200 OK", &json!({"ok": true, "app": "rscode"}).to_string());
        return;
    }
    let expected = format!("Bearer {token}");
    if !auth.is_empty() && auth != expected {
        write_http(&mut stream, "401 Unauthorized", &json!({"error": "invalid token"}).to_string());
        return;
    }
    if method != "POST" {
        write_http(&mut stream, "200 OK", &json!({"ok": true, "app": "rscode", "mcp": "/mcp"}).to_string());
        return;
    }
    let msg: Value = match serde_json::from_slice(&body) {
        Ok(v) => v,
        Err(e) => {
            write_http(&mut stream, "400 Bad Request", &json!({"error": format!("bad json: {e}")}).to_string());
            return;
        }
    };
    let Some(resp) = handle_rpc(&msg) else {
        let _ = stream.write_all(b"HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        let _ = stream.flush();
        return;
    };
    write_http(&mut stream, "200 OK", &resp.to_string());
}

fn write_http(stream: &mut TcpStream, status: &str, body: &str) {
    let hdr = format!(
        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    let _ = stream.write_all(hdr.as_bytes());
    let _ = stream.write_all(body.as_bytes());
    let _ = stream.flush();
}

fn tool_defs() -> Value {
    json!([
        {"name":"rscode_status","description":"RSCode app status, HOME/XDG paths, and runtime info.","inputSchema":{"type":"object","properties":{}}},
        {"name":"rscode_list_dir","description":"List files and directories inside a path (default /sdcard).","inputSchema":{"type":"object","properties":{"path":{"type":"string"}}}},
        {"name":"rscode_read_file","description":"Read a text file with optional 1-based line range.","inputSchema":{"type":"object","properties":{"path":{"type":"string"},"start_line":{"type":"integer"},"end_line":{"type":"integer"}},"required":["path"]}},
        {"name":"rscode_write_file","description":"Create or overwrite a file (creates parent directories).","inputSchema":{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}},
        {"name":"rscode_edit_file","description":"Replace an exact target string inside a file.","inputSchema":{"type":"object","properties":{"path":{"type":"string"},"target":{"type":"string"},"replacement":{"type":"string"}},"required":["path","target","replacement"]}},
        {"name":"rscode_mkdir","description":"Create a directory recursively.","inputSchema":{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}},
        {"name":"rscode_delete_path","description":"Delete a file or directory recursively.","inputSchema":{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}},
        {"name":"rscode_search","description":"Search for a substring across text files in a folder.","inputSchema":{"type":"object","properties":{"path":{"type":"string"},"query":{"type":"string"},"max_results":{"type":"integer"}},"required":["path","query"]}},
        {"name":"rscode_run_command","description":"Run a shell command inside RSCode's environment.","inputSchema":{"type":"object","properties":{"command":{"type":"string"},"cwd":{"type":"string"}},"required":["command"]}},
        {"name":"rscode_config_info","description":"Read RSCode settings/profile directory layout under XDG_CONFIG_HOME.","inputSchema":{"type":"object","properties":{}}}
    ])
}

fn handle_rpc(msg: &Value) -> Option<Value> {
    let id = msg.get("id")?.clone();
    let method = msg.get("method").and_then(|v| v.as_str()).unwrap_or("");
    let params = msg.get("params").cloned().unwrap_or(json!({}));
    match method {
        "initialize" => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {
                "protocolVersion": "2024-11-05",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "rscode-android-mcp", "version": "0.1.0"}
            }
        })),
        "ping" => Some(json!({"jsonrpc": "2.0", "id": id, "result": {}})),
        "tools/list" => Some(json!({"jsonrpc": "2.0", "id": id, "result": {"tools": tool_defs()}})),
        "tools/call" => {
            let name = params.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let args = params.get("arguments").cloned().unwrap_or(json!({}));
            match call_tool(name, &args) {
                Ok(val) => Some(json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": {
                        "content": [{"type": "text", "text": serde_json::to_string_pretty(&val).unwrap_or_default()}],
                        "isError": false
                    }
                })),
                Err(err) => Some(json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": {
                        "content": [{"type": "text", "text": format!("Error: {err}")}],
                        "isError": true
                    }
                })),
            }
        }
        _ => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "error": {"code": -32601, "message": format!("Method not found: {method}")}
        })),
    }
}

fn call_tool(name: &str, args: &Value) -> Result<Value, String> {
    match name {
        "rscode_status" => Ok(json!({
            "app": "RSCode",
            "version": "0.1.0",
            "home": std::env::var("HOME").ok(),
            "xdg_config_home": std::env::var("XDG_CONFIG_HOME").ok(),
            "xdg_data_home": std::env::var("XDG_DATA_HOME").ok(),
            "tmpdir": std::env::var("TMPDIR").ok(),
            "pid": std::process::id(),
        })),
        "rscode_list_dir" => {
            let p = args.get("path").and_then(|v| v.as_str()).unwrap_or("/sdcard");
            let mut items = Vec::new();
            for entry in std::fs::read_dir(p).map_err(|e| e.to_string())?.flatten() {
                let meta = entry.metadata().ok();
                items.push(json!({
                    "name": entry.file_name().to_string_lossy(),
                    "path": entry.path().to_string_lossy(),
                    "is_dir": meta.as_ref().map(|m| m.is_dir()).unwrap_or(false),
                    "size": meta.as_ref().map(|m| m.len()).unwrap_or(0),
                }));
            }
            items.sort_by(|a, b| a["name"].as_str().cmp(&b["name"].as_str()));
            Ok(json!({"path": p, "entries": items}))
        }
        "rscode_read_file" => {
            let p = args.get("path").and_then(|v| v.as_str()).ok_or("missing path")?;
            let text = std::fs::read_to_string(p).map_err(|e| e.to_string())?;
            let start = args.get("start_line").and_then(|v| v.as_u64()).unwrap_or(1).max(1) as usize;
            let end = args.get("end_line").and_then(|v| v.as_u64()).map(|e| e as usize);
            let lines: Vec<&str> = text.lines().collect();
            let hi = end.unwrap_or(lines.len()).min(lines.len());
            let slice = if start <= lines.len() { lines[start - 1..hi].join("\n") } else { String::new() };
            Ok(json!({"path": p, "total_lines": lines.len(), "content": slice}))
        }
        "rscode_write_file" => {
            let p = args.get("path").and_then(|v| v.as_str()).ok_or("missing path")?;
            let content = args.get("content").and_then(|v| v.as_str()).ok_or("missing content")?;
            let path = PathBuf::from(p);
            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
            }
            std::fs::write(&path, content).map_err(|e| e.to_string())?;
            Ok(json!({"written": p, "bytes": content.len()}))
        }
        "rscode_edit_file" => {
            let p = args.get("path").and_then(|v| v.as_str()).ok_or("missing path")?;
            let target = args.get("target").and_then(|v| v.as_str()).ok_or("missing target")?;
            let repl = args.get("replacement").and_then(|v| v.as_str()).ok_or("missing replacement")?;
            let text = std::fs::read_to_string(p).map_err(|e| e.to_string())?;
            if !text.contains(target) {
                return Err("target string not found".into());
            }
            let updated = text.replace(target, repl);
            std::fs::write(p, &updated).map_err(|e| e.to_string())?;
            Ok(json!({"edited": p, "bytes": updated.len()}))
        }
        "rscode_mkdir" => {
            let p = args.get("path").and_then(|v| v.as_str()).ok_or("missing path")?;
            std::fs::create_dir_all(p).map_err(|e| e.to_string())?;
            Ok(json!({"created": p}))
        }
        "rscode_delete_path" => {
            let p = args.get("path").and_then(|v| v.as_str()).ok_or("missing path")?;
            let path = Path::new(p);
            if path.is_dir() {
                std::fs::remove_dir_all(path).map_err(|e| e.to_string())?;
            } else {
                std::fs::remove_file(path).map_err(|e| e.to_string())?;
            }
            Ok(json!({"deleted": p}))
        }
        "rscode_search" => {
            let root = args.get("path").and_then(|v| v.as_str()).ok_or("missing path")?;
            let q = args.get("query").and_then(|v| v.as_str()).ok_or("missing query")?;
            let limit = args.get("max_results").and_then(|v| v.as_u64()).unwrap_or(50) as usize;
            let mut hits = Vec::new();
            search_rec(Path::new(root), q, limit, &mut hits);
            Ok(json!({"query": q, "hits": hits}))
        }
        "rscode_run_command" => {
            let cmd = args.get("command").and_then(|v| v.as_str()).ok_or("missing command")?;
            let mut c = Command::new("/system/bin/sh");
            c.arg("-c").arg(cmd);
            if let Some(cwd) = args.get("cwd").and_then(|v| v.as_str()) {
                c.current_dir(cwd);
            }
            let out = c.output().map_err(|e| e.to_string())?;
            Ok(json!({
                "status": out.status.code(),
                "stdout": String::from_utf8_lossy(&out.stdout),
                "stderr": String::from_utf8_lossy(&out.stderr),
            }))
        }
        "rscode_config_info" => {
            let cfg = std::env::var("XDG_CONFIG_HOME").unwrap_or_default();
            let mut files = Vec::new();
            if !cfg.is_empty() {
                for entry in std::fs::read_dir(&cfg).into_iter().flatten().flatten() {
                    files.push(entry.path().to_string_lossy().to_string());
                }
            }
            Ok(json!({"xdg_config_home": cfg, "entries": files}))
        }
        other => Err(format!("unknown tool: {other}")),
    }
}

fn search_rec(dir: &Path, query: &str, limit: usize, out: &mut Vec<Value>) {
    if out.len() >= limit {
        return;
    }
    let Ok(rd) = std::fs::read_dir(dir) else { return };
    for entry in rd.flatten() {
        if out.len() >= limit {
            return;
        }
        let path = entry.path();
        let name = entry.file_name().to_string_lossy().to_string();
        if name == ".git" || name == "node_modules" || name == "target" {
            continue;
        }
        if path.is_dir() {
            search_rec(&path, query, limit, out);
        } else if path.metadata().map(|m| m.len() < 1_000_000).unwrap_or(false) {
            if let Ok(text) = std::fs::read_to_string(&path) {
                for (idx, line) in text.lines().enumerate() {
                    if line.contains(query) {
                        out.push(json!({
                            "path": path.to_string_lossy(),
                            "line": idx + 1,
                            "text": line.chars().take(200).collect::<String>(),
                        }));
                        if out.len() >= limit {
                            return;
                        }
                    }
                }
            }
        }
    }
}
"""
mcp_p.write_text(mcp_rs)

s = lib_p.read_text()
if "mod mcp_http;" not in s:
    s = s.rstrip() + "\n\nmod mcp_http;\n"
marker = "let result = rscode_app::rscode_main();"
if "mcp_http::start();" not in s:
    if marker in s:
        s = s.replace(marker, "mcp_http::start();\n    " + marker, 1)
    else:
        raise SystemExit("ERROR: could not find rscode_app::rscode_main() in rscode-android/src/lib.rs")
lib_p.write_text(s)
print("     RSCode MCP HTTP bridge injected (127.0.0.1:7995)")
RSMCP
fi


[[ -f "$ANDROID_DIR/Cargo.toml" && -f "$ANDROID_DIR/src/lib.rs" ]] || fail "Android wrapper is incomplete at $ANDROID_DIR. See the build log and adapters/README.md."
bash "$ROOT/lib/ime.sh" "$SRC" "$APP" "$TITLE"
bash "$ROOT/lib/fullscreen_toggle.sh" --wire-launcher "$ROOT/$SRC" "$APP" "$ANDROID_DIR"
# Android font import: File > Add Font File… / Add Font Folder… (creative apps with a recipe).
bash "$ROOT/lib/font_import.sh" "$ROOT/$SRC" "$APP" "$TITLE"
# Default export locations: the shared Pictures/Movies/Documents folders.
bash "$ROOT/lib/export_paths.sh" "$ANDROID_DIR"

# 6. Vendor dependencies and apply workspace patches
vendor_dependencies

# 7. Signing key preparation
prepare_signing_key

# 8. Build preparation
say 6 "Building $TITLE ($MODE)..."
mkdir -p "build/$APP/target" output logs
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$ROOT/build/$APP/target}"
STAMP="$(date +%Y%m%d-%H%M%S)"
LOG="logs/$APP-$MODE-$STAMP.log"
cd "$ANDROID_DIR"

APP_VERSION="$(python3 "$ROOT/lib/cargo_patches.py" resolve-version "$ROOT/$SRC" "$APP")"

# Embed assets (craft-fonts, craft-i18n, models, contributors)
embed_craft_assets

# Compile native library with cargo-ndk
build_native_library

# Package and sign APK with Gradle, verify file bridge
package_and_sign_apk
