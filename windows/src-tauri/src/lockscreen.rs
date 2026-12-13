#![cfg_attr(not(windows), allow(dead_code))]

use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

use base64::Engine;
use image::{imageops::FilterType, DynamicImage, Rgba, RgbaImage};

use crate::models::{fnv1a_64, TrackPalette};

static LAST_KEY: OnceLock<Mutex<String>> = OnceLock::new();
// Renders run on their own threads; only the newest one may write and apply the wallpaper,
// so a slow render of the low-res SMTC thumbnail can't land after the catalog artwork.
static GENERATION: AtomicU64 = AtomicU64::new(0);
static APPLY: Mutex<()> = Mutex::new(());

fn lock_dir() -> Option<PathBuf> {
    let dir = dirs::data_local_dir()?.join("Velvet");
    let _ = std::fs::create_dir_all(&dir);
    Some(dir)
}

/// Renders the Windows 11 Lock Screen wallpaper (mirrored, edge-blurred cover like macOS Velvet)
/// and applies it via `Windows.System.UserProfile.LockScreen`.
/// When `enabled == false` or `artwork_data_url` is None, sets a clean dark idle wallpaper so
/// stale songs never remain stuck on Win+L.
pub fn sync_lock_wallpaper(
    enabled: bool,
    artwork_data_url: Option<String>,
    palette: TrackPalette,
    screen_w: i32,
    screen_h: i32,
) {
    let w = screen_w.clamp(1280, 2560) as u32;
    let h = screen_h.clamp(720, 1440) as u32;

    let key = match (enabled, artwork_data_url.as_deref()) {
        (true, Some(url)) => format!("art:{:016x}:{}x{}", fnv1a_64(url), w, h),
        _ => format!("idle:{}x{}", w, h),
    };

    let guard = LAST_KEY.get_or_init(|| Mutex::new(String::new()));
    {
        let mut last = guard.lock().unwrap();
        if *last == key {
            return;
        }
        *last = key.clone();
    }

    let generation = GENERATION.fetch_add(1, Ordering::SeqCst) + 1;
    std::thread::Builder::new()
        .name("velvet-lockwall".into())
        .spawn(move || {
            let Some(dir) = lock_dir() else { return };
            let img = match (enabled, artwork_data_url.as_deref().and_then(decode_data_url)) {
                (true, Some(art)) => render_track_wallpaper(&art, &palette, w, h),
                _ => render_idle_wallpaper(w, h),
            };
            let _apply = APPLY.lock().unwrap();
            if GENERATION.load(Ordering::SeqCst) != generation {
                return;
            }
            let path = dir.join("lock-wallpaper.png");
            if img.save(&path).is_ok() {
                apply_windows_lockscreen(&path);
            }
        })
        .ok();
}

fn decode_data_url(url: &str) -> Option<DynamicImage> {
    let (_, b64) = url.split_once(",")?;
    let bytes = base64::engine::general_purpose::STANDARD.decode(b64).ok()?;
    image::load_from_memory(&bytes).ok()
}

/// Renders a clean minimal dark charcoal gradient when nothing is playing.
fn render_idle_wallpaper(w: u32, h: u32) -> RgbaImage {
    let mut out = RgbaImage::new(w, h);
    let wf = w as f32;
    let hf = h as f32;
    for (x, y, px) in out.enumerate_pixels_mut() {
        let dx = (x as f32 / wf - 0.5) * 1.4;
        let dy = (y as f32 / hf - 0.15) * 1.3;
        let d = (dx * dx + dy * dy).sqrt().clamp(0.0, 1.0);
        let t = 1.0 - d;
        let r = (11.0 + t * 14.0) as u8;
        let g = (12.0 + t * 15.0) as u8;
        let b = (16.0 + t * 20.0) as u8;
        *px = Rgba([r, g, b, 255]);
    }
    out
}

/// Same composition as the macOS lock screen: the cover fit to 104% of the screen height in the
/// middle, mirrored copies filling the sides, and a blur that ramps in over 18% of the width
/// toward each mirror seam so the center stays sharp.
fn render_track_wallpaper(art: &DynamicImage, _palette: &TrackPalette, w: u32, h: u32) -> RgbaImage {
    let side = ((h as f32) * 1.04).round() as u32;
    let center = art.resize_to_fill(side, side, FilterType::Lanczos3).to_rgba8();
    let wing = (w as i64 - side as i64) / 2;
    let y_off = (side as i64 - h as i64) / 2;

    // mirrored strip
    let mut strip = RgbaImage::new(w, h);
    let s = side as i64;
    for x in 0..w {
        let mut sx = x as i64 - wing;
        if sx < 0 {
            sx = -sx - 1;
        } else if sx >= s {
            sx = 2 * s - sx - 1;
        }
        let sx = sx.clamp(0, s - 1) as u32;
        for y in 0..h {
            let sy = (y as i64 + y_off).clamp(0, s - 1) as u32;
            strip.put_pixel(x, y, *center.get_pixel(sx, sy));
        }
    }

    // two blur levels from a 1/4 size copy, so the ramp can step sharp -> soft -> full
    let radius = h as f32 * 0.016;
    let half = blurred(&strip, radius * 0.5);
    let full = blurred(&strip, radius);

    let edge = wing.max(0) as f32 / w as f32;
    let inner = edge + 0.18;
    let mut out = RgbaImage::new(w, h);
    for x in 0..w {
        let f = (x as f32 / w as f32).min((w - 1 - x) as f32 / w as f32);
        let t = ((inner - f) / (inner - edge).max(0.001)).clamp(0.0, 1.0);
        let m = (t * t * t * (t * (t * 6.0 - 15.0) + 10.0)).powf(1.7);
        for y in 0..h {
            let a = strip.get_pixel(x, y).0;
            let b = half.get_pixel(x, y).0;
            let c = full.get_pixel(x, y).0;
            // gentle scrims keep the Windows clock and prompt legible over bright covers
            let ny = y as f32 / h as f32;
            let top = if ny < 0.18 { 0.10 * (1.0 - ny / 0.18) } else { 0.0 };
            let bottom = if ny > 0.82 { 0.18 * ((ny - 0.82) / 0.18) } else { 0.0 };
            let keep = (1.0 - 0.06) * (1.0 - top) * (1.0 - bottom);
            let mut px = [0u8; 4];
            for i in 0..3 {
                let v = if m < 0.5 {
                    lerp(a[i] as f32, b[i] as f32, m * 2.0)
                } else {
                    lerp(b[i] as f32, c[i] as f32, (m - 0.5) * 2.0)
                };
                px[i] = (v * keep).round().clamp(0.0, 255.0) as u8;
            }
            px[3] = 255;
            out.put_pixel(x, y, Rgba(px));
        }
    }
    out
}

/// Approximate gaussian blur: downsample 4x, three box passes, upsample.
fn blurred(src: &RgbaImage, radius: f32) -> RgbaImage {
    let (w, h) = src.dimensions();
    let (bw, bh) = ((w / 4).max(1), (h / 4).max(1));
    let small = image::imageops::resize(src, bw, bh, FilterType::Triangle);
    let mut buf: Vec<[f32; 3]> = small
        .pixels()
        .map(|p| [p.0[0] as f32, p.0[1] as f32, p.0[2] as f32])
        .collect();
    let mut tmp = vec![[0f32; 3]; buf.len()];
    let r = ((radius / 4.0) * 0.8).round().max(1.0) as usize;
    for _ in 0..3 {
        box_blur_h(&buf, &mut tmp, bw as usize, bh as usize, r);
        box_blur_v(&tmp, &mut buf, bw as usize, bh as usize, r);
    }
    let mut small_out = RgbaImage::new(bw, bh);
    for (i, p) in small_out.pixels_mut().enumerate() {
        let c = buf[i];
        *p = Rgba([c[0].round() as u8, c[1].round() as u8, c[2].round() as u8, 255]);
    }
    image::imageops::resize(&small_out, w, h, FilterType::Triangle)
}

#[inline]
fn lerp(a: f32, b: f32, t: f32) -> f32 {
    a + (b - a) * t
}

fn box_blur_h(src: &[[f32; 3]], dst: &mut [[f32; 3]], w: usize, h: usize, r: usize) {
    let inv = 1.0 / (2 * r + 1) as f32;
    for y in 0..h {
        let row = y * w;
        let mut acc = [0f32; 3];
        for i in -(r as isize)..=(r as isize) {
            let x = i.clamp(0, (w - 1) as isize) as usize;
            let c = src[row + x];
            acc[0] += c[0];
            acc[1] += c[1];
            acc[2] += c[2];
        }
        for x in 0..w {
            dst[row + x] = [acc[0] * inv, acc[1] * inv, acc[2] * inv];
            let sub_x = x.saturating_sub(r);
            let add_x = (x + r + 1).min(w - 1);
            let cs = src[row + sub_x];
            let ca = src[row + add_x];
            acc[0] += ca[0] - cs[0];
            acc[1] += ca[1] - cs[1];
            acc[2] += ca[2] - cs[2];
        }
    }
}

fn box_blur_v(src: &[[f32; 3]], dst: &mut [[f32; 3]], w: usize, h: usize, r: usize) {
    let inv = 1.0 / (2 * r + 1) as f32;
    for x in 0..w {
        let mut acc = [0f32; 3];
        for i in -(r as isize)..=(r as isize) {
            let y = i.clamp(0, (h - 1) as isize) as usize;
            let c = src[y * w + x];
            acc[0] += c[0];
            acc[1] += c[1];
            acc[2] += c[2];
        }
        for y in 0..h {
            dst[y * w + x] = [acc[0] * inv, acc[1] * inv, acc[2] * inv];
            let sub_y = y.saturating_sub(r);
            let add_y = (y + r + 1).min(h - 1);
            let cs = src[sub_y * w + x];
            let ca = src[add_y * w + x];
            acc[0] += ca[0] - cs[0];
            acc[1] += ca[1] - cs[1];
            acc[2] += ca[2] - cs[2];
        }
    }
}

#[cfg(windows)]
fn apply_windows_lockscreen(path: &std::path::Path) {
    use windows::core::HSTRING;
    use windows::Storage::StorageFile;
    use windows::System::UserProfile::LockScreen;
    use windows::Win32::System::Com::{CoInitializeEx, COINIT_MULTITHREADED};

    unsafe {
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
    }
    let path_str = path.to_string_lossy().to_string();
    let hpath = HSTRING::from(path_str);
    let Ok(file) = StorageFile::GetFileFromPathAsync(&hpath).and_then(|op| op.get()) else {
        return;
    };
    let _ = LockScreen::SetImageFileAsync(&file).and_then(|op| op.get());
}

#[cfg(not(windows))]
fn apply_windows_lockscreen(_path: &std::path::Path) {}
