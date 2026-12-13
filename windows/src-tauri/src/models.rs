use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct TrackPalette {
    pub tint: String,
    pub deep: String,
    pub light: String,
    pub accent: String,
}

impl Default for TrackPalette {
    fn default() -> Self {
        Self {
            tint: "#262830".to_string(),
            deep: "#111216".to_string(),
            light: "#7a8299".to_string(),
            accent: "#5e6a85".to_string(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct TrackState {
    pub has_track: bool,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub app_name: String,
    pub is_playing: bool,
    pub is_explicit: bool,
    pub position: f64,
    pub duration: f64,
    pub rate: f64,
    pub timestamp_ms: i64,
    pub artwork_data_url: Option<String>,
    pub palette: TrackPalette,
    pub track_key: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LyricWord {
    pub text: String,
    pub start: f64,
    pub end: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LyricLine {
    pub text: String,
    pub start: f64,
    pub end: f64,
    pub words: Vec<LyricWord>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LyricsState {
    pub status: String, // "idle" | "loading" | "ready" | "unavailable"
    pub track_key: String,
    pub lines: Vec<LyricLine>,
}

impl Default for LyricsState {
    fn default() -> Self {
        Self {
            status: "idle".to_string(),
            track_key: String::new(),
            lines: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioDevice {
    pub id: String,
    pub name: String,
    pub icon: String, // "headphones" | "speaker" | "tv" | "laptop" | "airpods"
    pub is_default: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioState {
    pub volume: f32,
    pub muted: bool,
    pub devices: Vec<AudioDevice>,
    pub levels: [f32; 5],
    pub signal_present: bool,
}

impl Default for AudioState {
    fn default() -> Self {
        Self {
            volume: 0.75,
            muted: false,
            devices: Vec::new(),
            levels: [0.0; 5],
            signal_present: false,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LevelsPayload {
    pub levels: [f32; 5],
    pub signal_present: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DisplayInfo {
    pub id: String,
    pub name: String,
    pub is_primary: bool,
    pub width: i32,
    pub height: i32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Prefs {
    pub lock_screen: bool,
    pub lock_display: String, // "all" | "main"
    pub desktop: bool,
    pub desktop_lyrics: bool,
    pub desktop_display: String,
    pub taskbar_pill: bool,
    pub animated_artwork: bool,
    pub music_only: bool,
    pub launch_at_login: bool,
    pub linger_minutes: i32, // 0=off, 2, 5, 15, -1=while playing
}

impl Default for Prefs {
    fn default() -> Self {
        Self {
            lock_screen: true,
            lock_display: "all".to_string(),
            desktop: true,
            desktop_lyrics: false,
            desktop_display: String::new(),
            taskbar_pill: true,
            animated_artwork: true,
            music_only: true,
            launch_at_login: false,
            linger_minutes: 0,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct PrefsPatch {
    pub lock_screen: Option<bool>,
    pub lock_display: Option<String>,
    pub desktop: Option<bool>,
    pub desktop_lyrics: Option<bool>,
    pub desktop_display: Option<String>,
    pub taskbar_pill: Option<bool>,
    pub animated_artwork: Option<bool>,
    pub music_only: Option<bool>,
    pub launch_at_login: Option<bool>,
    pub linger_minutes: Option<i32>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AppSnapshot {
    pub track: TrackState,
    pub lyrics: LyricsState,
    pub audio: AudioState,
    pub prefs: Prefs,
    pub displays: Vec<DisplayInfo>,
    pub update: crate::update::UpdateState,
}

pub fn fnv1a_64(input: &str) -> u64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    for b in input.as_bytes() {
        hash ^= *b as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}
