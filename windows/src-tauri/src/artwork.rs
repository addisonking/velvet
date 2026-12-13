use std::io::Cursor;
use std::path::PathBuf;
use std::sync::OnceLock;
use std::time::Duration;

use base64::Engine;
use image::imageops::FilterType;
use image::{DynamicImage, ImageFormat};

use crate::models::{fnv1a_64, TrackPalette};

const CACHE_LIMIT: usize = 128;

pub struct CatalogHit {
    pub artwork_bytes: Vec<u8>,
    pub is_explicit: bool,
    #[allow(dead_code)]
    pub album: Option<String>,
}

// ---------- palette ----------

fn rgb_to_hsl(r: f32, g: f32, b: f32) -> (f32, f32, f32) {
    let max = r.max(g).max(b);
    let min = r.min(g).min(b);
    let l = (max + min) / 2.0;
    let d = max - min;
    if d < 1e-6 {
        return (0.0, 0.0, l);
    }
    let s = d / (1.0 - (2.0 * l - 1.0).abs()).max(1e-6);
    let h = if max == r {
        60.0 * (((g - b) / d).rem_euclid(6.0))
    } else if max == g {
        60.0 * ((b - r) / d + 2.0)
    } else {
        60.0 * ((r - g) / d + 4.0)
    };
    (h, s.min(1.0), l)
}

fn hsl_to_hex(h: f32, s: f32, l: f32) -> String {
    let c = (1.0 - (2.0 * l - 1.0).abs()) * s;
    let hp = h.rem_euclid(360.0) / 60.0;
    let x = c * (1.0 - (hp.rem_euclid(2.0) - 1.0).abs());
    let (r, g, b) = match hp as u32 {
        0 => (c, x, 0.0),
        1 => (x, c, 0.0),
        2 => (0.0, c, x),
        3 => (0.0, x, c),
        4 => (x, 0.0, c),
        _ => (c, 0.0, x),
    };
    let m = l - c / 2.0;
    let to = |v: f32| ((v + m).clamp(0.0, 1.0) * 255.0).round() as u8;
    format!("#{:02x}{:02x}{:02x}", to(r), to(g), to(b))
}

fn lerp(a: f32, b: f32, t: f32) -> f32 {
    a + (b - a) * t.clamp(0.0, 1.0)
}

pub fn extract_palette(img_bytes: &[u8]) -> TrackPalette {
    let Ok(img) = image::load_from_memory(img_bytes) else {
        return TrackPalette::default();
    };
    let small = img.resize_exact(48, 48, FilterType::Triangle).to_rgb8();

    const BINS: usize = 36;
    let mut hist = [0f32; BINS];
    let mut pixels: Vec<(f32, f32, f32, f32)> = Vec::with_capacity(48 * 48);
    let mut total = 0f32;

    for p in small.pixels() {
        let (r, g, b) = (p[0] as f32 / 255.0, p[1] as f32 / 255.0, p[2] as f32 / 255.0);
        let (h, s, l) = rgb_to_hsl(r, g, b);
        if !(0.08..=0.92).contains(&l) {
            continue;
        }
        let chroma = r.max(g).max(b) - r.min(g).min(b);
        let lum_pref = 1.0 - ((l - 0.5).abs() * 1.4).min(0.9);
        let w = chroma.powf(1.5) * s * lum_pref;
        if w <= 0.0 {
            continue;
        }
        hist[(h / 10.0) as usize % BINS] += w;
        pixels.push((h, s, l, w));
        total += w;
    }

    // Too little color: monochrome or near-monochrome art.
    if pixels.is_empty() || total / (48.0 * 48.0) < 0.004 {
        return TrackPalette::default();
    }

    // Pick the strongest hue band, smoothed with its neighbours.
    let mut best = 0;
    let mut best_w = 0.0;
    for i in 0..BINS {
        let w = hist[(i + BINS - 1) % BINS] * 0.5 + hist[i] + hist[(i + 1) % BINS] * 0.5;
        if w > best_w {
            best_w = w;
            best = i;
        }
    }

    // Weighted circular mean of hue + mean s/l inside the band.
    let center = best as f32 * 10.0 + 5.0;
    let (mut sx, mut sy, mut ss, mut sl, mut sw) = (0f32, 0f32, 0f32, 0f32, 0f32);
    for &(h, s, l, w) in &pixels {
        let mut dh = (h - center).abs();
        if dh > 180.0 {
            dh = 360.0 - dh;
        }
        if dh > 20.0 {
            continue;
        }
        let rad = h.to_radians();
        sx += rad.cos() * w;
        sy += rad.sin() * w;
        ss += s * w;
        sl += l * w;
        sw += w;
    }
    if sw <= 0.0 {
        return TrackPalette::default();
    }
    let hue = sy.atan2(sx).to_degrees().rem_euclid(360.0);
    let sat = ss / sw;
    let lig = sl / sw;
    if sat < 0.12 {
        return TrackPalette::default();
    }

    // Keep everything saturated enough that it never reads as grey/beige.
    let t = ((lig - 0.08) / 0.84).clamp(0.0, 1.0);
    let accent = hsl_to_hex(hue, sat.clamp(0.42, 0.85), lig.clamp(0.4, 0.62));
    let deep = hsl_to_hex(hue, (sat * 0.9).clamp(0.32, 0.7), lerp(0.07, 0.11, t));
    let tint = hsl_to_hex(hue, (sat * 1.15 + 0.05).clamp(0.34, 0.75), lerp(0.16, 0.24, t));
    let light = hsl_to_hex(hue, (sat * 0.75).clamp(0.28, 0.65), lerp(0.62, 0.76, t));

    TrackPalette { tint, deep, light, accent }
}

// ---------- data urls ----------

pub fn bytes_to_data_url(bytes: &[u8]) -> Option<String> {
    if bytes.is_empty() {
        return None;
    }
    let b64 = |data: &[u8]| base64::engine::general_purpose::STANDARD.encode(data);
    if bytes.starts_with(&[0x89, b'P', b'N', b'G']) {
        return Some(format!("data:image/png;base64,{}", b64(bytes)));
    }
    if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
        return Some(format!("data:image/jpeg;base64,{}", b64(bytes)));
    }
    if bytes.len() > 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        return Some(format!("data:image/webp;base64,{}", b64(bytes)));
    }
    let img = image::load_from_memory(bytes).ok()?;
    let mut out = Vec::new();
    DynamicImage::ImageRgb8(img.to_rgb8())
        .write_to(&mut Cursor::new(&mut out), ImageFormat::Jpeg)
        .ok()?;
    Some(format!("data:image/jpeg;base64,{}", b64(&out)))
}

// ---------- title / artist cleanup ----------

const NOISE: &[&str] = &[
    "official music video",
    "official video",
    "official audio",
    "official lyric video",
    "official lyrics video",
    "official visualizer",
    "official visualiser",
    "lyric video",
    "lyrics video",
    "lyrics",
    "lyric",
    "audio",
    "visualizer",
    "visualiser",
    "music video",
    "video",
    "hd",
    "hq",
    "4k",
    "explicit",
    "clean",
];

/// Strips video-site junk like "(Official Music Video)" / "[Official Audio]". Safe for display.
pub fn display_title(title: &str) -> String {
    let mut out = String::new();
    let mut rest = title;
    while let Some(i) = rest.find(['(', '[']) {
        let close = if rest.as_bytes()[i] == b'(' { ')' } else { ']' };
        let Some(j) = rest[i..].find(close) else { break };
        let inner = rest[i + 1..i + j].trim().to_lowercase();
        out.push_str(&rest[..i]);
        if !NOISE.contains(&inner.as_str()) {
            out.push_str(&rest[i..=i + j]);
        }
        rest = &rest[i + j + 1..];
    }
    out.push_str(rest);
    let out = out.split_whitespace().collect::<Vec<_>>().join(" ");
    if out.is_empty() {
        title.trim().to_string()
    } else {
        out
    }
}

/// Aggressive cleanup for catalog / lyrics lookups: also drops "(feat. ...)", "- Remastered", etc.
pub fn clean_title(title: &str) -> String {
    let mut out = String::new();
    let mut rest = display_title(title);
    while let Some(i) = rest.find(['(', '[']) {
        let close = if rest.as_bytes()[i] == b'(' { ')' } else { ']' };
        let Some(j) = rest[i..].find(close) else { break };
        let inner = rest[i + 1..i + j].trim().to_lowercase();
        let first = inner.split_whitespace().next().unwrap_or("");
        let noisy = ["feat", "feat.", "ft", "ft.", "with", "prod", "prod.", "live", "mono", "stereo", "remastered", "remaster", "official", "deluxe", "bonus"]
            .contains(&first)
            || ["remaster", "version", "edition", " edit", "live at", "live from"].iter().any(|k| inner.contains(k));
        out.push_str(&rest[..i]);
        if !noisy {
            out.push_str(&rest[i..=i + j]);
        }
        rest = rest[i + j + 1..].to_string();
    }
    out.push_str(&rest);

    let lower = out.to_lowercase();
    for sep in [" - ", " – ", " — "] {
        if let Some(i) = lower.find(sep) {
            let tail = &lower[i + sep.len()..];
            if ["remaster", "live", "mono", "stereo", "radio edit", "single version", "album version", "from ", "bonus"]
                .iter()
                .any(|k| tail.contains(k))
            {
                out.truncate(i);
                break;
            }
        }
    }
    let lower = out.to_lowercase();
    for k in [" feat. ", " feat ", " ft. ", " ft "] {
        if let Some(i) = lower.find(k) {
            out.truncate(i);
            break;
        }
    }
    let out = out.split_whitespace().collect::<Vec<_>>().join(" ");
    if out.is_empty() {
        title.trim().to_string()
    } else {
        out
    }
}

pub fn primary_artist(artist: &str) -> String {
    let lower = artist.to_lowercase();
    let mut cut = artist.len();
    for sep in [", ", " & ", " feat. ", " feat ", " ft. ", " x ", " with ", "; ", " / "] {
        if let Some(i) = lower.find(sep) {
            cut = cut.min(i);
        }
    }
    let a = artist[..cut].trim();
    a.strip_suffix(" - Topic").unwrap_or(a).trim().to_string()
}

fn norm(s: &str) -> String {
    s.to_lowercase()
        .chars()
        .map(|c| if c.is_alphanumeric() { c } else { ' ' })
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn loose_eq(a: &str, b: &str) -> bool {
    !a.is_empty() && !b.is_empty() && (a == b || a.contains(b) || b.contains(a))
}

// ---------- itunes catalog ----------

fn http() -> &'static reqwest::Client {
    static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
    CLIENT.get_or_init(|| {
        reqwest::Client::builder()
            .timeout(Duration::from_secs(6))
            .build()
            .unwrap_or_default()
    })
}

fn cache_dir() -> Option<PathBuf> {
    let dir = dirs::data_local_dir()?.join("Velvet").join("cache").join("artwork");
    std::fs::create_dir_all(&dir).ok()?;
    Some(dir)
}

fn prune(dir: &PathBuf) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    let mut jpgs: Vec<(std::time::SystemTime, PathBuf)> = entries
        .flatten()
        .filter(|e| e.path().extension().is_some_and(|x| x == "jpg"))
        .filter_map(|e| Some((e.metadata().ok()?.modified().ok()?, e.path())))
        .collect();
    if jpgs.len() <= CACHE_LIMIT {
        return;
    }
    jpgs.sort_by_key(|(t, _)| *t);
    let excess = jpgs.len() - CACHE_LIMIT * 3 / 4;
    for (_, p) in jpgs.into_iter().take(excess) {
        let _ = std::fs::remove_file(p.with_extension("txt"));
        let _ = std::fs::remove_file(p);
    }
}

pub async fn lookup_itunes(artist: &str, title: &str, album: &str) -> Option<CatalogHit> {
    let artist_q = primary_artist(artist);
    let title_q = clean_title(title);
    if artist_q.is_empty() || title_q.is_empty() {
        return None;
    }

    let key = format!("{}\u{1}{}\u{1}{}", norm(&artist_q), norm(&title_q), norm(album));
    let dir = cache_dir();
    let jpg = dir.as_ref().map(|d| d.join(format!("{:016x}.jpg", fnv1a_64(&key))));

    // Disk cache: jpg + tiny sidecar ("explicit|clean" on line 1, album on line 2).
    if let Some(path) = &jpg {
        if let Ok(bytes) = std::fs::read(path) {
            if !bytes.is_empty() {
                let meta = std::fs::read_to_string(path.with_extension("txt")).unwrap_or_default();
                let mut lines = meta.lines();
                let is_explicit = lines.next() == Some("explicit");
                let album = lines.next().map(str::to_string).filter(|s| !s.is_empty());
                return Some(CatalogHit { artwork_bytes: bytes, is_explicit, album });
            }
        }
    }

    let term = format!("{} {}", artist_q, title_q);
    let url = reqwest::Url::parse_with_params(
        "https://itunes.apple.com/search",
        &[("media", "music"), ("entity", "song"), ("limit", "6"), ("term", term.as_str())],
    )
    .ok()?;
    let json: serde_json::Value = http().get(url).send().await.ok()?.error_for_status().ok()?.json().await.ok()?;
    let results = json.get("results")?.as_array()?;

    let want_artist = norm(&artist_q);
    let want_title = norm(&title_q);
    let want_album = norm(&clean_title(album));

    let mut best: Option<(i32, &serde_json::Value)> = None;
    for r in results {
        let s = |k: &str| r.get(k).and_then(|v| v.as_str()).unwrap_or("");
        let r_artist = norm(s("artistName"));
        let r_title = norm(&clean_title(s("trackName")));
        if !loose_eq(&r_artist, &want_artist) {
            continue;
        }
        let mut score = if r_title == want_title {
            4
        } else if loose_eq(&r_title, &want_title) {
            2
        } else {
            continue;
        };
        if !want_album.is_empty() {
            let r_album = norm(&clean_title(s("collectionName")));
            if r_album == want_album {
                score += 3;
            } else if loose_eq(&r_album, &want_album) {
                score += 2;
            }
        }
        if best.map_or(true, |(b, _)| score > b) {
            best = Some((score, r));
        }
    }
    let (_, hit) = best?;

    let art = hit.get("artworkUrl100")?.as_str()?.replace("100x100bb", "1200x1200bb");
    let is_explicit = hit.get("trackExplicitness").and_then(|v| v.as_str()) == Some("explicit");
    let album = hit.get("collectionName").and_then(|v| v.as_str()).map(str::to_string);

    let bytes = http().get(&art).send().await.ok()?.error_for_status().ok()?.bytes().await.ok()?.to_vec();
    if bytes.is_empty() {
        return None;
    }

    if let (Some(dir), Some(path)) = (&dir, &jpg) {
        let meta = format!("{}\n{}\n", if is_explicit { "explicit" } else { "clean" }, album.as_deref().unwrap_or(""));
        let _ = std::fs::write(path.with_extension("txt"), meta);
        if std::fs::write(path, &bytes).is_ok() {
            prune(dir);
        }
    }

    Some(CatalogHit { artwork_bytes: bytes, is_explicit, album })
}
