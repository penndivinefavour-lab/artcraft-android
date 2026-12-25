#!/usr/bin/env bash
set -Eeuo pipefail
APP="${1:-pixelcraft}"
TITLE="${2:-PixelCraft}"
SRC="${3:-source/pixelcraft}"
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
SRC_ABS="$ROOT/$SRC"
ADAPTER="$ROOT/adapters/pixelcraft"
DEST="$SRC_ABS/apps/$APP-android"

# Add workspace to root manifest if missing and update rfd to 0.17
python3 - "$SRC_ABS/Cargo.toml" <<'PY'
from pathlib import Path
import re, sys
p = Path(sys.argv[1])
s = p.read_text()
s = re.sub(r'(?m)^(\s*rfd\s*=\s*)"[^"]+"', r'\1"0.17"', s)
s = s.replace(
    '[target.\'cfg(any(target_os = "linux", target_os = "macos"))\'.dependencies]',
    '[target.\'cfg(any(target_os = "linux", target_os = "macos", target_os = "android"))\'.dependencies]',
)
if "[workspace]" not in s:
    s = '[workspace]\nmembers = [".", "apps/pixelcraft-android"]\n\n' + s
else:
    m = re.search(r'(?ms)^members\s*=\s*\[(.*?)\]', s)
    if m:
        inner = m.group(1)
        if '"apps/pixelcraft-android"' not in inner:
            new_inner = inner.rstrip()
            if not new_inner.endswith(','):
                new_inner += ','
            new_inner += ' "apps/pixelcraft-android"'
            s = s[:m.start(1)] + new_inner + s[m.end(1):]
p.write_text(s)
PY

# Adapt PixelCraft so its main application can be loaded by the Android cdylib.
# Upstream moved the app into crates/pixelcraft-desktop (the root crate is now an
# egui-less facade): make its PixelCraft struct and constructor public there.
python3 - "$SRC_ABS" <<'PY'
from pathlib import Path
import sys

src = Path(sys.argv[1])
desktop_p = src / "crates" / "pixelcraft-desktop" / "src" / "lib.rs"

for prod_p in (
    src / "crates" / "pixelcraft-desktop" / "src" / "productivity_ui.rs",
    src / "src" / "productivity_ui.rs",
):
    if prod_p.is_file():
        prod_s = prod_p.read_text()
        if "pub(super) fn open_recent(" in prod_s:
            prod_s = prod_s.replace("pub(super) fn open_recent(", "pub fn open_recent(")
            prod_p.write_text(prod_s)

if desktop_p.is_file():
    desk_s = desktop_p.read_text()
    desk_s = desk_s.replace("struct PixelCraft {", "pub struct PixelCraft {", 1)
    desk_s = desk_s.replace("    fn new(cc: &eframe::CreationContext", "    pub fn new(cc: &eframe::CreationContext", 1)
    desktop_p.write_text(desk_s)
    print("Made pixelcraft-desktop's PixelCraft and its constructor public for Android")
PY


# Inject live AI control helpers into crates/pixelcraft-desktop/src/lib.rs
python3 - "$SRC_ABS/crates/pixelcraft-desktop/src/lib.rs" <<'PCLIVE'
from pathlib import Path
import sys
p = Path(sys.argv[1])
s = p.read_text()
if "pub fn live_status_json" not in s:
    helper = """
impl PixelCraft {
    pub fn live_status_json(&self) -> String {
        let doc = &self.session.doc;
        let frames = doc.durations.len().max(1);
        let layer_names: Vec<String> = doc
            .layers
            .iter()
            .map(|l| format!("\\"{}\\"", l.name.replace('"', "'")))
            .collect();
        format!(
            "{{\\"ok\\":true,\\"width\\":{},\\"height\\":{},\\"layers\\":{},\\"layer_names\\":[{}],\\"active_layer\\":{},\\"frames\\":{},\\"active_frame\\":{},\\"undo_depth\\":{},\\"redo_depth\\":{},\\"palette_len\\":{}}}",
            doc.width,
            doc.height,
            doc.layers.len(),
            layer_names.join(","),
            self.session.layer,
            frames,
            self.session.frame,
            self.session.undo.len(),
            self.session.redo.len(),
            doc.palette.len(),
        )
    }

    pub fn live_new_canvas(&mut self, w: usize, h: usize, bg: Option<[u8; 4]>) -> String {
        let mut doc = Document::new(w, h);
        if let Some(color) = bg {
            for y in 0..h {
                for x in 0..w {
                    doc.set_pixel(0, 0, y * w + x, color);
                }
            }
        }
        self.session = pixelcraft_core::editor::EditorSession::new(doc);
        self.path = None;
        self.live_status_json()
    }

    pub fn live_set_pixels(&mut self, pixels: &[(i32, i32, [u8; 4])], layer: Option<usize>, frame: Option<usize>, remember: bool) -> String {
        if remember {
            self.session.remember_action("AI Pixels");
        }
        let doc = &mut self.session.doc;
        let l = layer.unwrap_or(self.session.layer).min(doc.layers.len().saturating_sub(1));
        let f = frame.unwrap_or(self.session.frame).min(doc.durations.len().saturating_sub(1));
        let (w, h) = (doc.width as i32, doc.height as i32);
        let mut count = 0usize;
        for &(x, y, c) in pixels {
            if x >= 0 && y >= 0 && x < w && y < h {
                doc.set_pixel(l, f, (y * w + x) as usize, c);
                count += 1;
            }
        }
        format!("{{\\"ok\\":true,\\"drawn\\":{},\\"layer\\":{},\\"frame\\":{}}}", count, l, f)
    }

    pub fn live_fill_rect(&mut self, x1: i32, y1: i32, x2: i32, y2: i32, color: [u8; 4], filled: bool, layer: Option<usize>, frame: Option<usize>) -> String {
        self.session.remember_action("AI Rect");
        let doc = &mut self.session.doc;
        let l = layer.unwrap_or(self.session.layer).min(doc.layers.len().saturating_sub(1));
        let f = frame.unwrap_or(self.session.frame).min(doc.durations.len().saturating_sub(1));
        let (w, h) = (doc.width as i32, doc.height as i32);
        let (lx, rx) = (x1.min(x2).max(0), x1.max(x2).min(w - 1));
        let (ty, by) = (y1.min(y2).max(0), y1.max(y2).min(h - 1));
        for y in ty..=by {
            for x in lx..=rx {
                if filled || y == ty || y == by || x == lx || x == rx {
                    doc.set_pixel(l, f, (y * w + x) as usize, color);
                }
            }
        }
        format!("{{\\"ok\\":true,\\"layer\\":{},\\"frame\\":{}}}", l, f)
    }

    pub fn live_draw_line(&mut self, x1: i32, y1: i32, x2: i32, y2: i32, color: [u8; 4], size: i32, layer: Option<usize>, frame: Option<usize>) -> String {
        self.session.remember_action("AI Line");
        let doc = &mut self.session.doc;
        let l = layer.unwrap_or(self.session.layer).min(doc.layers.len().saturating_sub(1));
        let f = frame.unwrap_or(self.session.frame).min(doc.durations.len().saturating_sub(1));
        let (w, h) = (doc.width as i32, doc.height as i32);
        let mut x = x1;
        let mut y = y1;
        let dx = (x2 - x1).abs();
        let dy = -(y2 - y1).abs();
        let sx = if x1 < x2 { 1 } else { -1 };
        let sy = if y1 < y2 { 1 } else { -1 };
        let mut err = dx + dy;
        let r = (size - 1) / 2;
        loop {
            for oy in -r..=r {
                for ox in -r..=r {
                    let (px, py) = (x + ox, y + oy);
                    if px >= 0 && py >= 0 && px < w && py < h {
                        doc.set_pixel(l, f, (py * w + px) as usize, color);
                    }
                }
            }
            if x == x2 && y == y2 { break; }
            let e2 = 2 * err;
            if e2 >= dy { err += dy; x += sx; }
            if e2 <= dx { err += dx; y += sy; }
        }
        format!("{{\\"ok\\":true,\\"layer\\":{},\\"frame\\":{}}}", l, f)
    }

    pub fn live_draw_ellipse(&mut self, x1: i32, y1: i32, x2: i32, y2: i32, color: [u8; 4], filled: bool, layer: Option<usize>, frame: Option<usize>) -> String {
        self.session.remember_action("AI Ellipse");
        let doc = &mut self.session.doc;
        let l = layer.unwrap_or(self.session.layer).min(doc.layers.len().saturating_sub(1));
        let f = frame.unwrap_or(self.session.frame).min(doc.durations.len().saturating_sub(1));
        let (w, h) = (doc.width as i32, doc.height as i32);
        let (lx, rx) = (x1.min(x2), x1.max(x2));
        let (ty, by) = (y1.min(y2), y1.max(y2));
        let cx = (lx + rx) as f64 * 0.5;
        let cy = (ty + by) as f64 * 0.5;
        let a = ((rx - lx) as f64 * 0.5).max(0.5);
        let b = ((by - ty) as f64 * 0.5).max(0.5);
        for y in ty.max(0)..=by.min(h - 1) {
            for x in lx.max(0)..=rx.min(w - 1) {
                let nx = (x as f64 - cx) / a;
                let ny = (y as f64 - cy) / b;
                let d = nx * nx + ny * ny;
                let hit = if filled { d <= 1.0 } else { (d - 1.0).abs() <= 0.22 };
                if hit {
                    doc.set_pixel(l, f, (y * w + x) as usize, color);
                }
            }
        }
        format!("{{\\"ok\\":true,\\"layer\\":{},\\"frame\\":{}}}", l, f)
    }

    pub fn live_flood_fill(&mut self, x: i32, y: i32, color: [u8; 4], layer: Option<usize>, frame: Option<usize>) -> String {
        self.session.remember_action("AI Fill");
        let doc = &mut self.session.doc;
        let l = layer.unwrap_or(self.session.layer).min(doc.layers.len().saturating_sub(1));
        let f = frame.unwrap_or(self.session.frame).min(doc.durations.len().saturating_sub(1));
        doc.fill(l, f, x, y, color);
        format!("{{\\"ok\\":true,\\"layer\\":{},\\"frame\\":{}}}", l, f)
    }

    pub fn live_add_layer(&mut self) -> String {
        self.session.remember_action("AI Add Layer");
        self.session.doc.add_layer();
        self.session.layer = self.session.doc.layers.len().saturating_sub(1);
        self.live_status_json()
    }

    pub fn live_add_frame(&mut self, duplicate: bool) -> String {
        self.session.remember_action("AI Add Frame");
        let idx = self.session.doc.durations.len();
        self.session.doc.add_frame(idx, duplicate);
        self.session.frame = self.session.doc.durations.len().saturating_sub(1);
        self.live_status_json()
    }

    pub fn live_set_layer(&mut self, index: usize) -> String {
        self.session.layer = index.min(self.session.doc.layers.len().saturating_sub(1));
        self.live_status_json()
    }

    pub fn live_set_frame(&mut self, index: usize) -> String {
        self.session.frame = index.min(self.session.doc.durations.len().saturating_sub(1));
        self.live_status_json()
    }

    pub fn live_undo(&mut self) -> String {
        if let Some(entry) = self.session.undo.pop() {
            let cur = self.session.history_entry(self.session.doc.clone(), "Undo");
            self.session.redo.push(cur);
            self.session.restore_history(entry);
        }
        self.live_status_json()
    }

    pub fn live_redo(&mut self) -> String {
        if let Some(entry) = self.session.redo.pop() {
            let cur = self.session.history_entry(self.session.doc.clone(), "Redo");
            self.session.undo.push(cur);
            self.session.restore_history(entry);
        }
        self.live_status_json()
    }

    pub fn live_get_canvas_json(&self, frame: Option<usize>) -> String {
        let doc = &self.session.doc;
        let f = frame.unwrap_or(self.session.frame).min(doc.durations.len().saturating_sub(1));
        let (w, h) = (doc.width, doc.height);
        let mut out = vec![0u8; w * h * 4];
        for layer in &doc.layers {
            if !layer.visible {
                continue;
            }
            if let Some(cel) = layer.cels.get(f) {
                for (i, px) in cel.iter().enumerate() {
                    if i * 4 + 3 >= out.len() { break; }
                    if px[3] == 0 { continue; }
                    let dst = [out[i*4], out[i*4+1], out[i*4+2], out[i*4+3]];
                    let blended = pixelcraft_core::model::over(dst, *px, layer.opacity);
                    out[i*4] = blended[0];
                    out[i*4+1] = blended[1];
                    out[i*4+2] = blended[2];
                    out[i*4+3] = blended[3];
                }
            }
        }
        let mut hex = String::with_capacity(out.len() * 2);
        for b in &out {
            use std::fmt::Write;
            let _ = write!(hex, "{b:02x}");
        }
        format!("{{\\"ok\\":true,\\"width\\":{},\\"height\\":{},\\"frame\\":{},\\"rgba_hex\\":\\"{}\\"}}", w, h, f, hex)
    }
}
"""
    s = s + "\n" + helper
    p.write_text(s)
    print("Injected live_* methods into PixelCraft")
PCLIVE

mkdir -p "$DEST"
cp -a "$ADAPTER/." "$DEST/"
rm -f "$DEST/prepare.sh" "$DEST/README.md"
cp -f "$ROOT/templates/android/system_fonts.rs" "$DEST/src/system_fonts.rs"
cp -f "$ROOT/templates/android/mobile_text_bar.rs" "$DEST/src/mobile_text_bar.rs"
cp -f "$ROOT/templates/android/touch_gestures.rs" "$DEST/src/touch_gestures.rs"
sed -i '/source: egui::MouseWheelSource::/d' "$DEST/src/touch_gestures.rs" 2>/dev/null || true
[[ -f "$ADAPTER/src/mcp_http.rs" ]] || cp -f "$ROOT/templates/android/mcp_http.rs" "$DEST/src/mcp_http.rs"

python3 "$ROOT/lib/app_icons.py" --src "$SRC_ABS" --app "$APP" --dest "$DEST/res" || true
printf 'Generated by artcraft-android-builder; custom adapter sourced from adapters/pixelcraft.\n' > "$DEST/.artcraft-android-builder-generated"

python3 - "$DEST/Cargo.toml" "$ROOT" "$APP" <<'PY'
from pathlib import Path
import sys, tomllib
path, root, app = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
sys.path.insert(0, str(root / "lib"))
import file_associations
file_associations.patch_cargo_toml(path, app)
tomllib.loads(path.read_text())
PY
echo "Installed PixelCraft adapter in $DEST"
