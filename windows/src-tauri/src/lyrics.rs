use std::path::PathBuf;
use std::sync::OnceLock;
use std::time::Duration;

use crate::artwork::{clean_title, primary_artist};
use crate::models::{fnv1a_64, LyricLine, LyricWord, LyricsState};

// ---------- LRC parsing ----------

/// Parses "mm:ss", "mm:ss.xx", "mm:ss.xxx" and "mm:ss:xx".
fn parse_time(tag: &str) -> Option<f64> {
    let tag = tag.trim();
    let (min, rest) = tag.split_once(':')?;
    let min: f64 = min.trim().parse().ok()?;
    let (sec, frac) = match rest.find(['.', ':']) {
        Some(i) => (&rest[..i], &rest[i + 1..]),
        None => (rest, ""),
    };
    if sec.is_empty() || !sec.chars().all(|c| c.is_ascii_digit()) || !frac.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let sec: f64 = sec.parse().ok()?;
    let frac = if frac.is_empty() {
        0.0
    } else {
        frac.parse::<f64>().ok()? / 10f64.powi(frac.len() as i32)
    };
    Some(min * 60.0 + sec + frac)
}

struct RawLine {
    start: f64,
    text: String,
    // Enhanced word timings relative to the line's first timestamp, plus an optional trailing end.
    words: Vec<(f64, String)>,
    tail: Option<f64>,
}

/// Splits "<00:01.00>Hello <00:01.50>world<00:02.10>" into display text + (time, word) segments.
fn parse_enhanced(body: &str) -> (String, Vec<(f64, String)>, Option<f64>) {
    let mut text = String::new();
    let mut segs: Vec<(Option<f64>, String)> = vec![(None, String::new())];
    let mut rest = body;
    while let Some(i) = rest.find('<') {
        let Some(j) = rest[i..].find('>') else { break };
        match parse_time(&rest[i + 1..i + j]) {
            Some(t) => {
                segs.last_mut().unwrap().1.push_str(&rest[..i]);
                text.push_str(&rest[..i]);
                segs.push((Some(t), String::new()));
            }
            None => {
                segs.last_mut().unwrap().1.push_str(&rest[..=i + j]);
                text.push_str(&rest[..=i + j]);
            }
        }
        rest = &rest[i + j + 1..];
    }
    segs.last_mut().unwrap().1.push_str(rest);
    text.push_str(rest);

    let mut words = Vec::new();
    let mut tail = None;
    for (t, s) in segs {
        let Some(t) = t else { continue };
        let w = s.trim();
        if w.is_empty() {
            tail = Some(t);
        } else {
            words.push((t, w.to_string()));
            tail = None;
        }
    }
    let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
    (text, words, tail)
}

pub fn parse_lrc(raw: &str) -> Vec<LyricLine> {
    let mut offset = 0.0;
    let mut raws: Vec<RawLine> = Vec::new();

    for line in raw.lines() {
        let mut rest = line.trim();
        let mut stamps = Vec::new();
        while rest.starts_with('[') {
            let Some(j) = rest.find(']') else { break };
            let tag = &rest[1..j];
            if let Some(t) = parse_time(tag) {
                stamps.push(t);
            } else if let Some((k, v)) = tag.split_once(':') {
                if k.trim().eq_ignore_ascii_case("offset") {
                    if let Ok(ms) = v.trim().parse::<f64>() {
                        offset = ms / 1000.0;
                    }
                }
            } else {
                break;
            }
            rest = rest[j + 1..].trim_start();
        }
        if stamps.is_empty() {
            continue;
        }
        let (text, words, tail) = parse_enhanced(rest);
        let first = stamps[0];
        for &t in &stamps {
            let shift = t - first;
            raws.push(RawLine {
                start: t,
                text: text.clone(),
                words: words.iter().map(|(wt, w)| (wt + shift, w.clone())).collect(),
                tail: tail.map(|x| x + shift),
            });
        }
    }

    for r in &mut raws {
        r.start = (r.start - offset).max(0.0);
        for w in &mut r.words {
            w.0 = (w.0 - offset).max(0.0);
        }
        r.tail = r.tail.map(|x| (x - offset).max(0.0));
    }
    raws.sort_by(|a, b| a.start.partial_cmp(&b.start).unwrap_or(std::cmp::Ordering::Equal));

    let mut out = Vec::with_capacity(raws.len());
    for (i, r) in raws.iter().enumerate() {
        let end = raws[i + 1..]
            .iter()
            .map(|n| n.start)
            .find(|&s| s > r.start)
            .unwrap_or(r.start + 4.0);
        if r.text.is_empty() {
            continue; // gap marker: already used to end the previous line
        }

        let words = if !r.words.is_empty() {
            let mut ws = Vec::with_capacity(r.words.len());
            for (k, (t, w)) in r.words.iter().enumerate() {
                let ws_start = t.max(r.start);
                let we = match r.words.get(k + 1) {
                    Some((nt, _)) => *nt,
                    None => r.tail.unwrap_or(end).min(end).min(ws_start + 2.5),
                };
                ws.push(LyricWord { text: w.clone(), start: ws_start, end: we.max(ws_start) });
            }
            ws
        } else {
            let span = (end.min(r.start + 6.0) - r.start).max(0.0);
            let parts: Vec<&str> = r.text.split_whitespace().collect();
            let total: f64 = parts.iter().map(|p| p.chars().count() as f64 + 1.0).sum();
            let mut t = r.start;
            parts
                .iter()
                .map(|p| {
                    let d = span * (p.chars().count() as f64 + 1.0) / total;
                    let w = LyricWord { text: p.to_string(), start: t, end: t + d };
                    t += d;
                    w
                })
                .collect()
        };

        out.push(LyricLine { text: r.text.clone(), start: r.start, end, words });
    }
    out
}

// ---------- LRCLIB ----------

fn http() -> &'static reqwest::Client {
    static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
    CLIENT.get_or_init(|| {
        reqwest::Client::builder()
            .user_agent("Velvet/1.0 (Windows now playing)")
            .timeout(Duration::from_secs(8))
            .build()
            .unwrap_or_default()
    })
}

fn cache_path(key: &str) -> Option<PathBuf> {
    let dir = dirs::data_local_dir()?.join("Velvet").join("cache").join("lyrics");
    std::fs::create_dir_all(&dir).ok()?;
    Some(dir.join(format!("{:016x}.lrc", fnv1a_64(key))))
}

fn synced(v: &serde_json::Value) -> Option<String> {
    v.get("syncedLyrics")
        .and_then(|s| s.as_str())
        .map(str::to_string)
        .filter(|s| !s.trim().is_empty())
}

async fn get_json(url: reqwest::Url) -> Option<serde_json::Value> {
    http().get(url).send().await.ok()?.error_for_status().ok()?.json().await.ok()
}

async fn fetch_remote(artist: &str, title: &str, album: &str, duration: f64) -> Option<String> {
    let mut params = vec![("artist_name", artist.to_string()), ("track_name", title.to_string())];
    if !album.is_empty() {
        params.push(("album_name", album.to_string()));
    }
    if duration > 0.0 {
        params.push(("duration", format!("{}", duration.round() as i64)));
    }
    if let Ok(url) = reqwest::Url::parse_with_params("https://lrclib.net/api/get", &params) {
        if let Some(lrc) = get_json(url).await.as_ref().and_then(synced) {
            return Some(lrc);
        }
    }

    let url = reqwest::Url::parse_with_params(
        "https://lrclib.net/api/search",
        &[("artist_name", artist), ("track_name", title)],
    )
    .ok()?;
    let json = get_json(url).await?;
    let mut best: Option<(f64, String)> = None;
    for item in json.as_array()? {
        let Some(lrc) = synced(item) else { continue };
        let diff = match item.get("duration").and_then(|d| d.as_f64()) {
            Some(d) if duration > 0.0 => (d - duration).abs(),
            _ if duration > 0.0 => continue,
            _ => 0.0,
        };
        if diff > 8.0 {
            continue;
        }
        if best.as_ref().map_or(true, |(b, _)| diff < *b) {
            best = Some((diff, lrc));
        }
    }
    best.map(|(_, lrc)| lrc)
}

pub async fn fetch_lyrics(artist: &str, title: &str, album: &str, duration: f64, track_key: &str) -> LyricsState {
    let artist = primary_artist(artist);
    let title = clean_title(title);
    let unavailable = LyricsState {
        status: "unavailable".to_string(),
        track_key: track_key.to_string(),
        lines: Vec::new(),
    };
    if artist.is_empty() || title.is_empty() {
        return unavailable;
    }

    let key = format!("{}\u{1}{}\u{1}{}", artist, title, album).to_lowercase();
    let path = cache_path(&key);

    if let Some(p) = &path {
        if let Ok(raw) = std::fs::read_to_string(p) {
            let lines = parse_lrc(&raw);
            if !lines.is_empty() {
                return LyricsState { status: "ready".to_string(), track_key: track_key.to_string(), lines };
            }
        }
    }

    let Some(raw) = fetch_remote(&artist, &title, album, duration).await else {
        return unavailable;
    };
    let lines = parse_lrc(&raw);
    if lines.is_empty() {
        return unavailable;
    }
    if let Some(p) = &path {
        let _ = std::fs::write(p, &raw);
    }
    LyricsState { status: "ready".to_string(), track_key: track_key.to_string(), lines }
}
