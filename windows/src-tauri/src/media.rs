#![cfg_attr(not(windows), allow(dead_code))]

use std::sync::atomic::AtomicBool;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::sync::mpsc;

use crate::artwork;
use crate::lyrics;
use crate::models::{fnv1a_64, LyricsState, TrackState};

#[derive(Debug, Clone, Copy)]
pub enum MediaCommand {
    PlayPause,
    Next,
    Previous,
    Seek(f64),
}

#[derive(Clone)]
pub struct MediaService;

type TrackCb = Arc<dyn Fn(TrackState) + Send + Sync>;
type LyricsCb = Arc<dyn Fn(LyricsState) + Send + Sync>;

#[derive(Clone)]
struct Ctx {
    track: Arc<Mutex<TrackState>>,
    lyrics: Arc<Mutex<LyricsState>>,
    // track_key whose artwork was upgraded from the catalog (SMTC thumbs must not overwrite it).
    upgraded: Arc<Mutex<String>>,
    on_track: TrackCb,
    on_lyrics: LyricsCb,
    rt: tokio::runtime::Handle,
}

impl MediaService {
    pub fn start<FTrack, FLyrics>(
        music_only: Arc<AtomicBool>,
        on_track: FTrack,
        on_lyrics: FLyrics,
    ) -> (mpsc::UnboundedSender<MediaCommand>, Arc<Mutex<TrackState>>, Arc<Mutex<LyricsState>>)
    where
        FTrack: Fn(TrackState) + Send + Sync + 'static,
        FLyrics: Fn(LyricsState) + Send + Sync + 'static,
    {
        let (tx, rx) = mpsc::unbounded_channel();
        let track = Arc::new(Mutex::new(TrackState::default()));
        let lyrics = Arc::new(Mutex::new(LyricsState::default()));
        let on_track: TrackCb = Arc::new(on_track);
        let on_lyrics: LyricsCb = Arc::new(on_lyrics);

        #[cfg(windows)]
        {
            let (track, lyrics) = (track.clone(), lyrics.clone());
            std::thread::Builder::new()
                .name("velvet-media".into())
                .spawn(move || imp::run(music_only, rx, track, lyrics, on_track, on_lyrics))
                .expect("spawn media thread");
        }
        #[cfg(not(windows))]
        {
            let _ = (music_only, rx, on_track, on_lyrics);
        }

        (tx, track, lyrics)
    }
}

// ---------- shared helpers ----------

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn make_track_key(artist: &str, title: &str) -> String {
    let src = format!("{}\u{1}{}", artist, title).to_lowercase();
    format!("{:016x}", fnv1a_64(&src))
}

#[derive(Debug, Clone, Copy, PartialEq)]
enum AppKind {
    Music,
    Browser,
    Other,
}

const MUSIC_APPS: &[(&str, &str)] = &[
    ("applemusicwin", "Apple Music"),
    ("applemusic", "Apple Music"),
    ("itunes", "iTunes"),
    ("spotify", "Spotify"),
    ("tidal", "TIDAL"),
    ("amazonmusic", "Amazon Music"),
    ("youtubemusic", "YouTube Music"),
    ("foobar2000", "foobar2000"),
    ("musicbee", "MusicBee"),
    ("aimp", "AIMP"),
    ("vlc", "VLC"),
    ("zunemusic", "Media Player"),
    ("deezer", "Deezer"),
    ("soundcloud", "SoundCloud"),
    ("qobuz", "Qobuz"),
    ("cider", "Cider"),
    ("plexamp", "Plexamp"),
];

const BROWSERS: &[(&str, &str)] = &[
    ("chrome", "Chrome"),
    ("msedge", "Edge"),
    ("firefox", "Firefox"),
    ("308046b0af4a39cb", "Firefox"), // Firefox's hashed AUMID
    ("brave", "Brave"),
    ("arc", "Arc"),
    ("opera", "Opera"),
    ("vivaldi", "Vivaldi"),
    ("zen", "Zen"),
];

/// Returns the app kind and its friendly display name for an SMTC AUMID.
fn classify(aumid: &str) -> (AppKind, String) {
    let lower = aumid.to_lowercase();
    let compact: String = lower.chars().filter(|c| c.is_ascii_alphanumeric()).collect();
    if let Some((_, name)) = MUSIC_APPS.iter().find(|(k, _)| compact.contains(k)) {
        return (AppKind::Music, name.to_string());
    }
    let tokens: Vec<&str> = lower.split(|c: char| !c.is_ascii_alphanumeric()).filter(|t| !t.is_empty()).collect();
    if let Some((_, name)) = BROWSERS.iter().find(|(k, _)| tokens.contains(k)) {
        return (AppKind::Browser, name.to_string());
    }
    let base = aumid.rsplit('!').next().unwrap_or(aumid);
    let base = base.strip_suffix(".exe").or_else(|| base.strip_suffix(".EXE")).unwrap_or(base);
    let base = base.rsplit(['.', '\\', '/']).next().unwrap_or(base);
    let mut chars = base.chars();
    let name = match chars.next() {
        Some(c) => c.to_uppercase().collect::<String>() + chars.as_str(),
        None => "Media".to_string(),
    };
    (AppKind::Other, name)
}

fn set_lyrics(ctx: &Ctx, state: LyricsState) {
    *ctx.lyrics.lock().unwrap() = state.clone();
    (ctx.on_lyrics)(state);
}

/// Kicks off catalog artwork + lyrics lookups for a freshly detected track.
fn spawn_lookups(ctx: &Ctx, key: String, artist: String, title: String, album: String) {
    set_lyrics(ctx, LyricsState { status: "loading".into(), track_key: key.clone(), lines: Vec::new() });

    {
        let ctx = ctx.clone();
        let (key, artist, title, album) = (key.clone(), artist.clone(), title.clone(), album.clone());
        ctx.rt.clone().spawn(async move {
            let Some(hit) = artwork::lookup_itunes(&artist, &title, &album).await else { return };
            let bytes = hit.artwork_bytes;
            let Ok((url, palette)) =
                tokio::task::spawn_blocking(move || (artwork::bytes_to_data_url(&bytes), artwork::extract_palette(&bytes))).await
            else {
                return;
            };
            let snapshot = {
                let mut t = ctx.track.lock().unwrap();
                if t.track_key != key {
                    return;
                }
                if let Some(url) = url {
                    t.artwork_data_url = Some(url);
                    t.palette = palette;
                    *ctx.upgraded.lock().unwrap() = key.clone();
                }
                t.is_explicit = hit.is_explicit;
                t.clone()
            };
            (ctx.on_track)(snapshot);
        });
    }

    let ctx = ctx.clone();
    ctx.rt.clone().spawn(async move {
        // SMTC often publishes the timeline a beat after the title; give duration a moment to land.
        let mut duration = 0.0;
        for _ in 0..8 {
            {
                let t = ctx.track.lock().unwrap();
                if t.track_key != key {
                    return;
                }
                duration = t.duration;
            }
            if duration > 0.0 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(250)).await;
        }
        let state = lyrics::fetch_lyrics(&artist, &title, &album, duration, &key).await;
        if ctx.track.lock().unwrap().track_key != key {
            return;
        }
        set_lyrics(&ctx, state);
    });
}

fn same_state(a: &TrackState, b: &TrackState) -> bool {
    a.has_track == b.has_track
        && a.track_key == b.track_key
        && a.title == b.title
        && a.artist == b.artist
        && a.album == b.album
        && a.app_name == b.app_name
        && a.is_playing == b.is_playing
        && a.is_explicit == b.is_explicit
        && a.position == b.position
        && a.duration == b.duration
        && a.rate == b.rate
        && a.timestamp_ms == b.timestamp_ms
        && a.palette == b.palette
        && a.artwork_data_url == b.artwork_data_url
}

// ---------- Windows SMTC worker ----------

#[cfg(windows)]
mod imp {
    use super::*;

    use std::collections::hash_map::DefaultHasher;
    use std::collections::HashMap;
    use std::hash::{Hash, Hasher};
    use std::io::Cursor;
    use std::sync::atomic::Ordering;
    use std::time::Instant;

    use windows::Media::Control::{
        GlobalSystemMediaTransportControlsSession as Session,
        GlobalSystemMediaTransportControlsSessionManager as Manager,
        GlobalSystemMediaTransportControlsSessionMediaProperties as Props,
        GlobalSystemMediaTransportControlsSessionPlaybackStatus as Status,
    };
    use windows::Media::MediaPlaybackType;
    use windows::Storage::Streams::DataReader;
    use windows::Win32::System::Com::{CoInitializeEx, COINIT_MULTITHREADED};

    const RESTAMP_THRESHOLD: f64 = 1.2;
    const FILETIME_UNIX_EPOCH: i64 = 116_444_736_000_000_000;
    const THUMB_RETRY_POLLS: u32 = 8;

    struct Candidate {
        session: Session,
        props: Props,
        aumid: String,
        app_name: String,
        title: String,
        artist: String,
        album: String,
        playing: bool,
    }

    struct Worker {
        ctx: Ctx,
        music_only: Arc<AtomicBool>,
        manager: Option<Manager>,
        manager_retry: u32,
        selected: Option<Session>,
        selected_aumid: String,
        start_ticks: i64,
        last_key: String,
        thumb_hash: u64,
        thumb_polls_left: u32,
        empty_polls: u32,
        seek_guard: Option<Instant>,
        // Browser thumbnail aspect ratios keyed by aumid+title+artist.
        aspect_cache: HashMap<String, f32>,
    }

    pub(super) fn run(
        music_only: Arc<AtomicBool>,
        mut rx: mpsc::UnboundedReceiver<MediaCommand>,
        track: Arc<Mutex<TrackState>>,
        lyrics: Arc<Mutex<LyricsState>>,
        on_track: TrackCb,
        on_lyrics: LyricsCb,
    ) {
        // Dedicated MTA thread: WinRT calls block here, never on async workers.
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        }

        let Ok(bg) = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("velvet-lookup")
            .enable_all()
            .build()
        else {
            return;
        };
        let Ok(local) = tokio::runtime::Builder::new_current_thread().enable_time().build() else {
            return;
        };

        let mut worker = Worker {
            ctx: Ctx {
                track,
                lyrics,
                upgraded: Arc::new(Mutex::new(String::new())),
                on_track,
                on_lyrics,
                rt: bg.handle().clone(),
            },
            music_only,
            manager: None,
            manager_retry: 0,
            selected: None,
            selected_aumid: String::new(),
            start_ticks: 0,
            last_key: String::new(),
            thumb_hash: 0,
            thumb_polls_left: 0,
            empty_polls: 0,
            seek_guard: None,
            aspect_cache: HashMap::new(),
        };

        local.block_on(async move {
            let mut tick = tokio::time::interval(Duration::from_millis(500));
            tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            let mut open = true;
            loop {
                tokio::select! {
                    cmd = rx.recv(), if open => match cmd {
                        Some(cmd) => {
                            worker.command(cmd);
                            worker.poll();
                        }
                        None => open = false,
                    },
                    _ = tick.tick() => worker.poll(),
                }
            }
        });
        drop(bg);
    }

    fn hstr(r: windows::core::Result<windows::core::HSTRING>) -> String {
        r.map(|h| h.to_string().trim().to_string()).unwrap_or_default()
    }

    fn read_thumb(props: &Props) -> Option<Vec<u8>> {
        let stream = props.Thumbnail().ok()?.OpenReadAsync().ok()?.get().ok()?;
        let size = stream.Size().ok()?;
        if size == 0 || size > 32 * 1024 * 1024 {
            return None;
        }
        let reader = DataReader::CreateDataReader(&stream).ok()?;
        let n = reader.LoadAsync(size as u32).ok()?.get().ok()?;
        let mut buf = vec![0u8; n as usize];
        reader.ReadBytes(&mut buf).ok()?;
        Some(buf).filter(|b| !b.is_empty())
    }

    fn aspect(bytes: &[u8]) -> Option<f32> {
        let (w, h) = image::ImageReader::new(Cursor::new(bytes)).with_guessed_format().ok()?.into_dimensions().ok()?;
        (h > 0).then(|| w as f32 / h as f32)
    }

    fn hash_bytes(bytes: &[u8]) -> u64 {
        let mut h = DefaultHasher::new();
        bytes.hash(&mut h);
        h.finish()
    }

    impl Worker {
        fn manager(&mut self) -> Option<Manager> {
            if self.manager.is_none() {
                if self.manager_retry > 0 {
                    self.manager_retry -= 1;
                    return None;
                }
                self.manager = Manager::RequestAsync().and_then(|op| op.get()).ok();
                if self.manager.is_none() {
                    self.manager_retry = 10;
                }
            }
            self.manager.clone()
        }

        fn allowed(&mut self, kind: AppKind, aumid: &str, c: &Candidate) -> bool {
            if !self.music_only.load(Ordering::Relaxed) || kind == AppKind::Music {
                return true;
            }
            let ptype = c.props.PlaybackType().and_then(|r| r.Value()).ok();
            match kind {
                AppKind::Music => true,
                AppKind::Other => ptype == Some(MediaPlaybackType::Music) && !c.artist.is_empty(),
                AppKind::Browser => {
                    if ptype == Some(MediaPlaybackType::Video) {
                        return false;
                    }
                    let sig = format!("{}\u{1}{}\u{1}{}", aumid, c.title, c.artist);
                    let ratio = match self.aspect_cache.get(&sig) {
                        Some(r) => Some(*r),
                        None => {
                            let r = read_thumb(&c.props).as_deref().and_then(aspect);
                            if let Some(r) = r {
                                if self.aspect_cache.len() > 64 {
                                    self.aspect_cache.clear();
                                }
                                self.aspect_cache.insert(sig, r);
                            }
                            r
                        }
                    };
                    // A thumbnail is the strongest signal (16:9 = video); without one, need album metadata.
                    match ratio {
                        Some(r) => (0.85..=1.18).contains(&r),
                        None => !c.album.is_empty(),
                    }
                }
            }
        }

        fn pick(&mut self, manager: &Manager) -> Option<Candidate> {
            let sessions = match manager.GetSessions() {
                Ok(s) => s,
                Err(_) => {
                    self.manager = None;
                    return None;
                }
            };
            let current = manager.GetCurrentSession().map(|s| hstr(s.SourceAppUserModelId())).unwrap_or_default();

            let mut best: Option<(u8, Candidate)> = None;
            for session in &sessions {
                let aumid = hstr(session.SourceAppUserModelId());
                let Ok(props) = session.TryGetMediaPropertiesAsync().and_then(|op| op.get()) else { continue };
                let raw_title = hstr(props.Title());
                if raw_title.is_empty() {
                    continue;
                }
                let (kind, app_name) = classify(&aumid);
                let mut artist = hstr(props.Artist());
                let mut album = hstr(props.AlbumTitle());
                // Apple Music for Windows packs "Artist — Album" into the artist field.
                if app_name == "Apple Music" && album.is_empty() {
                    if let Some((a, b)) = artist.split_once(" \u{2014} ") {
                        let (a, b) = (a.trim().to_string(), b.trim().to_string());
                        artist = a;
                        album = b;
                    }
                }
                if artist.is_empty() {
                    artist = hstr(props.AlbumArtist());
                }
                let artist = artist.strip_suffix(" - Topic").unwrap_or(&artist).trim().to_string();
                let status = session
                    .GetPlaybackInfo()
                    .and_then(|p| p.PlaybackStatus())
                    .ok();
                if matches!(status, Some(Status::Closed) | Some(Status::Stopped)) {
                    continue;
                }
                let playing = status == Some(Status::Playing);

                let cand = Candidate {
                    session: session.clone(),
                    props,
                    aumid: aumid.clone(),
                    app_name,
                    title: artwork::display_title(&raw_title),
                    artist,
                    album,
                    playing,
                };
                if !self.allowed(kind, &aumid, &cand) {
                    continue;
                }
                // playing > current > any; stick with the previous pick on ties to avoid flip-flopping.
                let rank = (if playing { 6 } else if aumid == current { 4 } else { 2 }) + (aumid == self.selected_aumid) as u8;
                if best.as_ref().map_or(true, |(r, _)| rank > *r) {
                    best = Some((rank, cand));
                }
            }
            best.map(|(_, c)| c)
        }

        fn clear(&mut self) {
            self.selected = None;
            self.selected_aumid.clear();
            self.empty_polls += 1;
            if self.empty_polls < 2 || self.last_key.is_empty() && !self.ctx.track.lock().unwrap().has_track {
                return;
            }
            self.last_key.clear();
            self.thumb_hash = 0;
            let empty = TrackState::default();
            *self.ctx.track.lock().unwrap() = empty.clone();
            (self.ctx.on_track)(empty);
            set_lyrics(&self.ctx, LyricsState::default());
        }

        fn poll(&mut self) {
            let Some(manager) = self.manager() else { return self.clear() };
            let Some(c) = self.pick(&manager) else { return self.clear() };
            self.empty_polls = 0;

            let now = now_ms();
            let (mut start, mut end, mut pos, mut updated) = (0i64, 0i64, 0i64, 0i64);
            if let Ok(tl) = c.session.GetTimelineProperties() {
                start = tl.StartTime().map(|t| t.Duration).unwrap_or(0);
                end = tl.EndTime().map(|t| t.Duration).unwrap_or(0);
                pos = tl.Position().map(|t| t.Duration).unwrap_or(0);
                updated = tl.LastUpdatedTime().map(|t| t.UniversalTime).unwrap_or(0);
            }
            self.start_ticks = start;
            let duration = ((end - start) as f64 / 1e7).max(0.0);
            let rate = c
                .session
                .GetPlaybackInfo()
                .and_then(|p| p.PlaybackRate())
                .and_then(|r| r.Value())
                .ok()
                .filter(|r| *r > 0.0)
                .unwrap_or(1.0);

            // Project the reported position forward from SMTC's own update time.
            let mut smtc_pos = ((pos - start) as f64 / 1e7).max(0.0);
            if c.playing && updated > FILETIME_UNIX_EPOCH {
                let elapsed = (now - (updated - FILETIME_UNIX_EPOCH) / 10_000) as f64 / 1000.0;
                if (0.0..86_400.0).contains(&elapsed) {
                    smtc_pos += elapsed * rate;
                }
            }
            if duration > 0.0 {
                smtc_pos = smtc_pos.min(duration);
            }

            let key = make_track_key(&c.artist, &c.title);
            let key_changed = key != self.last_key;
            if key_changed {
                self.last_key = key.clone();
                self.thumb_hash = 0;
                self.thumb_polls_left = THUMB_RETRY_POLLS;
                self.seek_guard = None;
            }

            // Re-read the thumbnail for a few polls after a change: apps often publish it late or swap it.
            let mut new_art = None;
            if self.thumb_polls_left > 0 {
                self.thumb_polls_left -= 1;
                if let Some(bytes) = read_thumb(&c.props) {
                    let h = hash_bytes(&bytes);
                    if h != self.thumb_hash {
                        self.thumb_hash = h;
                        new_art = Some((artwork::bytes_to_data_url(&bytes), artwork::extract_palette(&bytes)));
                    }
                }
            }

            let snapshot = {
                let mut shared = self.ctx.track.lock().unwrap();
                let same_track = shared.has_track && shared.track_key == key;
                let upgraded = *self.ctx.upgraded.lock().unwrap() == key;

                let (artwork_data_url, palette) = match new_art {
                    Some(art) if !(same_track && upgraded) => art,
                    _ if same_track => (shared.artwork_data_url.clone(), shared.palette.clone()),
                    _ => (None, Default::default()),
                };

                let guarded = self.seek_guard.is_some_and(|g| g.elapsed() < Duration::from_millis(2000));
                let keep_clock = same_track && shared.is_playing == c.playing && shared.rate == rate && {
                    let expected = if shared.is_playing {
                        shared.position + (now - shared.timestamp_ms) as f64 / 1000.0 * shared.rate
                    } else {
                        shared.position
                    };
                    guarded || (expected - smtc_pos).abs() <= RESTAMP_THRESHOLD
                };
                let (position, timestamp_ms) =
                    if keep_clock { (shared.position, shared.timestamp_ms) } else { (smtc_pos, now) };

                let next = TrackState {
                    has_track: true,
                    title: c.title.clone(),
                    artist: c.artist.clone(),
                    album: c.album.clone(),
                    app_name: c.app_name.clone(),
                    is_playing: c.playing,
                    is_explicit: same_track && shared.is_explicit,
                    position,
                    duration,
                    rate,
                    timestamp_ms,
                    artwork_data_url,
                    palette,
                    track_key: key.clone(),
                };
                if same_state(&shared, &next) {
                    None
                } else {
                    *shared = next.clone();
                    Some(next)
                }
            };

            self.selected = Some(c.session);
            self.selected_aumid = c.aumid;

            if let Some(s) = snapshot {
                (self.ctx.on_track)(s);
            }
            if key_changed {
                spawn_lookups(&self.ctx, key, c.artist, c.title, c.album);
            }
        }

        fn command(&mut self, cmd: MediaCommand) {
            let Some(s) = self.selected.clone() else { return };
            let _ = match cmd {
                MediaCommand::PlayPause => s.TryTogglePlayPauseAsync().and_then(|op| op.get()),
                MediaCommand::Next => s.TrySkipNextAsync().and_then(|op| op.get()),
                MediaCommand::Previous => s.TrySkipPreviousAsync().and_then(|op| op.get()),
                MediaCommand::Seek(secs) => {
                    let secs = secs.max(0.0);
                    let snapshot = {
                        let mut t = self.ctx.track.lock().unwrap();
                        t.position = if t.duration > 0.0 { secs.min(t.duration) } else { secs };
                        t.timestamp_ms = now_ms();
                        t.clone()
                    };
                    self.seek_guard = Some(Instant::now());
                    (self.ctx.on_track)(snapshot);
                    s.TryChangePlaybackPositionAsync(self.start_ticks + (secs * 10_000_000.0) as i64)
                        .and_then(|op| op.get())
                }
            };
        }
    }
}
