mod artwork;
mod audio;
mod lockscreen;
mod lyrics;
mod media;
mod models;
mod prefs;
mod update;
mod win32;

use std::sync::{
    atomic::{AtomicBool, AtomicI64, Ordering},
    Arc, Mutex,
};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use tauri::{
    image::Image,
    tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent},
    AppHandle, Emitter, Manager, State, WebviewUrl, WebviewWindow, WebviewWindowBuilder, WindowEvent,
};
use tokio::sync::{mpsc, Mutex as AsyncMutex};

use crate::media::MediaCommand;
use crate::models::{AppSnapshot, AudioState, LyricsState, Prefs, PrefsPatch, TrackState};
use crate::win32::SystemEvent;

const POPOVER_W: f64 = 340.0;
const POPOVER_H: f64 = 510.0;
const MENU_W: f64 = 256.0;
const MENU_H: f64 = 224.0;
const MENU_ROW_H: f64 = 32.0;
const PILL_W: f64 = 216.0;
const PILL_H: f64 = 32.0;

/// Hide desktop backdrop/player after playback has been continuously paused this long.
const PAUSE_DESKTOP_HIDE_MS: i64 = 10_000;
/// Velvet runs for weeks from the tray, so look for updates periodically, not just at launch.
const UPDATE_CHECK_INTERVAL: Duration = Duration::from_secs(12 * 60 * 60);
/// Ignore spurious blur events immediately after showing a tray popup (Win11 overflow dismissal race).
const POPUP_BLUR_GRACE_MS: i64 = 400;

struct AppState {
    track: Arc<Mutex<TrackState>>,
    lyrics: Arc<Mutex<LyricsState>>,
    audio: Arc<Mutex<AudioState>>,
    prefs: Arc<Mutex<Prefs>>,
    music_only: Arc<AtomicBool>,
    levels_active: Arc<AtomicBool>,
    media_tx: mpsc::UnboundedSender<MediaCommand>,
    /// Serializes ALL WebviewWindowBuilder::build / show / hide / close calls on async tasks
    /// so we NEVER deadlock WebView2 on the main thread and NEVER race two creates for one label.
    win_ops: Arc<AsyncMutex<()>>,
    last_popover_show_ms: AtomicI64,
    last_popover_blur_ms: AtomicI64,
    last_menu_show_ms: AtomicI64,
    last_menu_blur_ms: AtomicI64,
    paused_since_ms: AtomicI64,
    desktop_paused_hidden: AtomicBool,
    lock_is_preview: AtomicBool,
    update: Mutex<update::UpdateState>,
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

#[cfg(windows)]
fn hwnd_of(win: &WebviewWindow) -> Option<isize> {
    win.hwnd().ok().map(|h| h.0 as isize)
}

#[cfg(not(windows))]
fn hwnd_of(_win: &WebviewWindow) -> Option<isize> {
    None
}

fn primary_monitor() -> win32::MonitorGeom {
    let mons = win32::get_monitors();
    mons.iter()
        .find(|m| m.is_primary)
        .cloned()
        .or_else(|| mons.into_iter().next())
        .unwrap_or(win32::MonitorGeom {
            id: "primary".into(),
            name: "Primary".into(),
            is_primary: true,
            rect: win32::PhysicalRect {
                left: 0,
                top: 0,
                width: 1920,
                height: 1080,
            },
            work: win32::PhysicalRect {
                left: 0,
                top: 0,
                width: 1920,
                height: 1032,
            },
            scale: 1.0,
        })
}

fn update_levels_demand(app: &AppHandle) {
    let state = app.state::<AppState>();
    let playing = state
        .track
        .lock()
        .map(|t| t.has_track && t.is_playing)
        .unwrap_or(false);
    let any_visible = ["popover", "lock", "desktop-artwork"]
        .iter()
        .any(|label| {
            app.get_webview_window(label)
                .and_then(|w| w.is_visible().ok())
                .unwrap_or(false)
        });
    state
        .levels_active
        .store(playing && any_visible, Ordering::Relaxed);
}

// =========================================================================
// ALL window builders & mutations run ONLY from async tasks (never from a
// sync #[tauri::command] or run_on_main_thread) so WebView2's re-entrant
// CreateCoreWebView2Controller pump can NEVER deadlock on Windows.
// =========================================================================

fn ensure_popover_locked(app: &AppHandle) -> Option<WebviewWindow> {
    if let Some(w) = app.get_webview_window("popover") {
        return Some(w);
    }
    let w = WebviewWindowBuilder::new(app, "popover", WebviewUrl::App("index.html#/popover".into()))
        .title("Velvet")
        .inner_size(POPOVER_W, POPOVER_H)
        .decorations(false)
        .transparent(false)
        .shadow(true)
        .resizable(false)
        .skip_taskbar(true)
        .always_on_top(true)
        .visible(false)
        .build()
        .ok()?;

    if let Some(hwnd) = hwnd_of(&w) {
        win32::apply_win11_popup_style(hwnd, false);
    }

    let app_handle = app.clone();
    w.on_window_event(move |event| {
        if let WindowEvent::Focused(false) = event {
            let state = app_handle.state::<AppState>();
            let since_show = now_ms() - state.last_popover_show_ms.load(Ordering::Relaxed);
            if since_show < POPUP_BLUR_GRACE_MS {
                // Win11 tray overflow dismissal briefly steals focus; reclaim once instead of hiding.
                let h = app_handle.clone();
                tauri::async_runtime::spawn(async move {
                    tokio::time::sleep(Duration::from_millis(60)).await;
                    if let Some(win) = h.get_webview_window("popover") {
                        if win.is_visible().unwrap_or(false) {
                            if let Some(hwnd) = hwnd_of(&win) {
                                win32::force_foreground(hwnd);
                            }
                            let _ = win.set_focus();
                        }
                    }
                });
                return;
            }
            state.last_popover_blur_ms.store(now_ms(), Ordering::Relaxed);
            if let Some(win) = app_handle.get_webview_window("popover") {
                let _ = win.hide();
            }
            update_levels_demand(&app_handle);
        }
    });
    Some(w)
}

fn ensure_menu_locked(app: &AppHandle) -> Option<WebviewWindow> {
    if let Some(w) = app.get_webview_window("menu") {
        return Some(w);
    }
    let w = WebviewWindowBuilder::new(app, "menu", WebviewUrl::App("index.html#/menu".into()))
        .title("Velvet Menu")
        .inner_size(MENU_W, MENU_H)
        .decorations(false)
        .transparent(false)
        .shadow(true)
        .resizable(false)
        .skip_taskbar(true)
        .always_on_top(true)
        .visible(false)
        .build()
        .ok()?;

    if let Some(hwnd) = hwnd_of(&w) {
        win32::apply_win11_popup_style(hwnd, false);
    }

    let app_handle = app.clone();
    w.on_window_event(move |event| {
        if let WindowEvent::Focused(false) = event {
            let state = app_handle.state::<AppState>();
            let since_show = now_ms() - state.last_menu_show_ms.load(Ordering::Relaxed);
            if since_show < POPUP_BLUR_GRACE_MS {
                let h = app_handle.clone();
                tauri::async_runtime::spawn(async move {
                    tokio::time::sleep(Duration::from_millis(60)).await;
                    if let Some(win) = h.get_webview_window("menu") {
                        if win.is_visible().unwrap_or(false) {
                            if let Some(hwnd) = hwnd_of(&win) {
                                win32::force_foreground(hwnd);
                            }
                            let _ = win.set_focus();
                        }
                    }
                });
                return;
            }
            state.last_menu_blur_ms.store(now_ms(), Ordering::Relaxed);
            if let Some(win) = app_handle.get_webview_window("menu") {
                let _ = win.hide();
            }
        }
    });
    Some(w)
}

fn position_bottom_right(win: &WebviewWindow, logical_w: f64, logical_h: f64) {
    let mon = primary_monitor();
    let w = (logical_w * mon.scale).round() as i32;
    let h = (logical_h * mon.scale).round() as i32;
    let margin = (12.0 * mon.scale).round() as i32;
    let x = mon.work.left + mon.work.width - w - margin;
    let y = mon.work.top + mon.work.height - h - margin;
    if let Some(hwnd) = hwnd_of(win) {
        win32::set_window_pos_physical(hwnd, x, y, w, h, true, false);
    }
}

async fn show_popover_async(app: &AppHandle) {
    let lock = app.state::<AppState>().win_ops.clone();
    let _g = lock.lock().await;
    if let Some(menu) = app.get_webview_window("menu") {
        let _ = menu.hide();
    }
    if let Some(win) = ensure_popover_locked(app) {
        app.state::<AppState>()
            .last_popover_show_ms
            .store(now_ms(), Ordering::Relaxed);
        position_bottom_right(&win, POPOVER_W, POPOVER_H);
        let _ = app.emit("velvet:window-shown", "popover");
        let _ = win.show();
        if let Some(hwnd) = hwnd_of(&win) {
            win32::force_foreground(hwnd);
        }
        let _ = win.set_focus();
        update_levels_demand(app);
    }
}

async fn show_menu_async(app: &AppHandle) {
    let lock = app.state::<AppState>().win_ops.clone();
    let _g = lock.lock().await;
    if let Some(pop) = app.get_webview_window("popover") {
        let _ = pop.hide();
    }
    if let Some(win) = ensure_menu_locked(app) {
        app.state::<AppState>()
            .last_menu_show_ms
            .store(now_ms(), Ordering::Relaxed);
        let has_update = app.state::<AppState>().update.lock().unwrap().release.is_some();
        position_bottom_right(&win, MENU_W, MENU_H + if has_update { MENU_ROW_H } else { 0.0 });
        let _ = app.emit("velvet:window-shown", "menu");
        let _ = win.show();
        if let Some(hwnd) = hwnd_of(&win) {
            win32::force_foreground(hwnd);
        }
        let _ = win.set_focus();
        update_levels_demand(app);
    }
}

async fn toggle_popover_async(app: &AppHandle) {
    let state = app.state::<AppState>();
    let recently_blurred = now_ms() - state.last_popover_blur_ms.load(Ordering::Relaxed) < 250;
    if let Some(win) = app.get_webview_window("popover") {
        if win.is_visible().unwrap_or(false) {
            let lock = state.win_ops.clone();
            let _g = lock.lock().await;
            let _ = win.hide();
            update_levels_demand(app);
            return;
        }
    }
    if recently_blurred {
        return;
    }
    show_popover_async(app).await;
}

async fn toggle_menu_async(app: &AppHandle) {
    let state = app.state::<AppState>();
    let recently_blurred = now_ms() - state.last_menu_blur_ms.load(Ordering::Relaxed) < 250;
    if let Some(win) = app.get_webview_window("menu") {
        if win.is_visible().unwrap_or(false) {
            let lock = state.win_ops.clone();
            let _g = lock.lock().await;
            let _ = win.hide();
            return;
        }
    }
    if recently_blurred {
        return;
    }
    show_menu_async(app).await;
}

fn ensure_pill_locked(app: &AppHandle) -> Option<WebviewWindow> {
    if let Some(w) = app.get_webview_window("pill") {
        return Some(w);
    }
    let w = WebviewWindowBuilder::new(app, "pill", WebviewUrl::App("index.html#/pill".into()))
        .title("Velvet Pill")
        .inner_size(PILL_W, PILL_H)
        .decorations(false)
        .transparent(false)
        .shadow(false)
        .resizable(false)
        .skip_taskbar(true)
        .always_on_top(true)
        .focused(false)
        .visible(false)
        .build()
        .ok()?;
    if let Some(hwnd) = hwnd_of(&w) {
        win32::apply_pill_style(hwnd);
    }
    Some(w)
}

async fn sync_pill_async(app: &AppHandle) {
    let lock = app.state::<AppState>().win_ops.clone();
    let _g = lock.lock().await;
    sync_pill_locked(app);
}

fn sync_pill_locked(app: &AppHandle) {
    let state = app.state::<AppState>();
    let show = {
        let p = state.prefs.lock().map(|p| p.taskbar_pill).unwrap_or(true);
        let has = state.track.lock().map(|t| t.has_track).unwrap_or(false);
        p && has
    };

    if !show {
        if let Some(w) = app.get_webview_window("pill") {
            let _ = w.hide();
        }
        return;
    }

    if let Some(win) = ensure_pill_locked(app) {
        let mon = primary_monitor();
        let w = (PILL_W * mon.scale).round() as i32;
        let h = (PILL_H * mon.scale).round() as i32;
        let gap = (10.0 * mon.scale).round() as i32;

        let (x, y) = if let Some((taskbar, tray)) = win32::get_taskbar_and_tray_rects() {
            let px = (tray.left - w - gap).max(taskbar.left + gap);
            let py = taskbar.top + (taskbar.height - h) / 2;
            (px, py)
        } else {
            let tb_top = mon.work.top + mon.work.height;
            let tb_h = (mon.rect.top + mon.rect.height - tb_top).max(h);
            let px = mon.rect.left + mon.rect.width - (240.0 * mon.scale).round() as i32 - w;
            let py = tb_top + (tb_h - h) / 2;
            (px, py)
        };

        if let Some(hwnd) = hwnd_of(&win) {
            win32::apply_pill_style(hwnd);
            win32::set_window_pos_physical(hwnd, x, y, w, h, true, true);
        }
        if !win.is_visible().unwrap_or(false) {
            let _ = win.show();
        }
    }
}

fn teardown_desktop_backdrop_locked(app: &AppHandle) {
    if let Some(w) = app.get_webview_window("desktop-backdrop") {
        if let Some(hwnd) = hwnd_of(&w) {
            win32::detach_from_desktop_wallpaper(hwnd);
        }
        let _ = w.close();
    }
}

fn desktop_should_show(app: &AppHandle) -> bool {
    let state = app.state::<AppState>();
    let enabled = state.prefs.lock().map(|p| p.desktop).unwrap_or(false);
    let has_track = state.track.lock().map(|t| t.has_track).unwrap_or(false);
    let paused_hidden = state.desktop_paused_hidden.load(Ordering::Relaxed);
    enabled && has_track && !paused_hidden
}

fn sync_lock_wallpaper_from_state(app: &AppHandle) {
    let Some(state) = app.try_state::<AppState>() else {
        return;
    };
    let enabled = state.prefs.lock().map(|p| p.lock_screen).unwrap_or(true);
    let (has_track, art_url, palette) = state
        .track
        .lock()
        .map(|t| (t.has_track, t.artwork_data_url.clone(), t.palette.clone()))
        .unwrap_or((false, None, Default::default()));
    let mon = primary_monitor();
    lockscreen::sync_lock_wallpaper(
        enabled && has_track,
        if has_track { art_url } else { None },
        palette,
        mon.rect.width,
        mon.rect.height,
    );
}

async fn sync_desktop_async(app: &AppHandle) {
    // If desktop is currently showing and needs to turn off, fade out smoothly before tearing down.
    let should_show = desktop_should_show(app);
    if !should_show {
        let any_showing = app.get_webview_window("desktop-backdrop").is_some()
            || app
                .get_webview_window("desktop-artwork")
                .and_then(|w| w.is_visible().ok())
                .unwrap_or(false);
        if any_showing {
            let _ = app.emit(
                "velvet:desktop-stage",
                serde_json::json!({ "visible": false }),
            );
            tokio::time::sleep(Duration::from_millis(420)).await;
        }
    }

    let lock = app.state::<AppState>().win_ops.clone();
    let _g = lock.lock().await;
    sync_desktop_locked(app);
}

fn sync_desktop_locked(app: &AppHandle) {
    let state = app.state::<AppState>();
    let (enabled, target_display, has_track, paused_hidden) = {
        let p = state.prefs.lock().ok();
        let has = state.track.lock().map(|t| t.has_track).unwrap_or(false);
        (
            p.as_ref().map(|x| x.desktop).unwrap_or(false),
            p.as_ref()
                .map(|x| x.desktop_display.clone())
                .unwrap_or_default(),
            has,
            state.desktop_paused_hidden.load(Ordering::Relaxed),
        )
    };

    if !(enabled && has_track && !paused_hidden) {
        teardown_desktop_backdrop_locked(app);
        if let Some(w) = app.get_webview_window("desktop-artwork") {
            let _ = w.hide();
        }
        update_levels_demand(app);
        return;
    }

    let mons = win32::get_monitors();
    let mon = mons
        .iter()
        .find(|m| !target_display.is_empty() && m.id == target_display)
        .or_else(|| mons.iter().find(|m| m.is_primary))
        .cloned()
        .unwrap_or_else(primary_monitor);

    // 1. Ambient wallpaper backdrop attached behind desktop icons
    if app.get_webview_window("desktop-backdrop").is_none() {
        if let Ok(w) = WebviewWindowBuilder::new(
            app,
            "desktop-backdrop",
            WebviewUrl::App("index.html#/desktop-backdrop".into()),
        )
        .title("Velvet Backdrop")
        .inner_size(
            (mon.rect.width as f64 / mon.scale).max(640.0),
            (mon.rect.height as f64 / mon.scale).max(480.0),
        )
        .decorations(false)
        .transparent(false)
        .shadow(false)
        .resizable(false)
        .skip_taskbar(true)
        .focused(false)
        .visible(false)
        .build()
        {
            if let Some(hwnd) = hwnd_of(&w) {
                if !win32::attach_to_desktop_wallpaper(hwnd, mon.rect) {
                    win32::set_window_pos_physical(
                        hwnd,
                        mon.rect.left,
                        mon.rect.top,
                        mon.rect.width,
                        mon.rect.height,
                        false,
                        true,
                    );
                    win32::pin_to_desktop_bottom(hwnd);
                }
            }
            let _ = w.show();
        }
    }

    // 2. Centered interactive desktop artwork / lyrics card pinned to desktop bottom
    let art_w = (mon.work.width as f64 * 0.86).clamp(720.0, 1400.0 * mon.scale) as i32;
    let art_h = (mon.work.height as f64 * 0.80).clamp(560.0, 820.0 * mon.scale) as i32;
    let art_x = mon.work.left + (mon.work.width - art_w) / 2;
    let art_y = mon.work.top + (mon.work.height - art_h) / 2;

    let art_win = match app.get_webview_window("desktop-artwork") {
        Some(w) => Some(w),
        None => {
            let built = WebviewWindowBuilder::new(
                app,
                "desktop-artwork",
                WebviewUrl::App("index.html#/desktop-artwork".into()),
            )
            .title("Velvet Desktop")
            .inner_size(art_w as f64 / mon.scale, art_h as f64 / mon.scale)
            .decorations(false)
            .transparent(true)
            .shadow(false)
            .resizable(false)
            .skip_taskbar(true)
            .focused(false)
            .visible(false)
            .build()
            .ok();
            if let Some(ref w) = built {
                let w_pin = w.clone();
                w.on_window_event(move |event| {
                    if let WindowEvent::Focused(true) = event {
                        if let Some(hwnd) = hwnd_of(&w_pin) {
                            win32::pin_to_desktop_bottom(hwnd);
                        }
                    }
                });
            }
            built
        }
    };

    if let Some(w) = art_win {
        if let Some(hwnd) = hwnd_of(&w) {
            win32::set_window_pos_physical(hwnd, art_x, art_y, art_w, art_h, false, true);
            win32::pin_to_desktop_bottom(hwnd);
        }
        if !w.is_visible().unwrap_or(false) {
            let _ = w.show();
        }
        if let Some(hwnd) = hwnd_of(&w) {
            win32::pin_to_desktop_bottom(hwnd);
        }
    }
    let _ = app.emit(
        "velvet:desktop-stage",
        serde_json::json!({ "visible": true }),
    );
    update_levels_demand(app);
}

async fn show_lock_screen_async(app: &AppHandle, is_preview: bool) {
    let lock = app.state::<AppState>().win_ops.clone();
    let _g = lock.lock().await;
    app.state::<AppState>()
        .lock_is_preview
        .store(is_preview, Ordering::Relaxed);

    if let Some(pop) = app.get_webview_window("popover") {
        let _ = pop.hide();
    }
    if let Some(menu) = app.get_webview_window("menu") {
        let _ = menu.hide();
    }

    let mon = primary_monitor();
    let win = match app.get_webview_window("lock") {
        Some(w) => Some(w),
        None => WebviewWindowBuilder::new(app, "lock", WebviewUrl::App("index.html#/lock".into()))
            .title("Velvet Lock Screen")
            .inner_size(
                mon.rect.width as f64 / mon.scale,
                mon.rect.height as f64 / mon.scale,
            )
            .decorations(false)
            .transparent(false)
            .shadow(false)
            .resizable(false)
            .skip_taskbar(true)
            .always_on_top(true)
            .visible(false)
            .build()
            .ok(),
    };

    if let Some(w) = win {
        if let Some(hwnd) = hwnd_of(&w) {
            win32::set_window_pos_physical(
                hwnd,
                mon.rect.left,
                mon.rect.top,
                mon.rect.width,
                mon.rect.height,
                true,
                false,
            );
        }
        let _ = w.show();
        let _ = app.emit("velvet:lock-stage", serde_json::json!({ "visible": true }));
        if let Some(hwnd) = hwnd_of(&w) {
            win32::force_foreground(hwnd);
        }
        let _ = w.set_focus();
    }
    update_levels_demand(app);
}

async fn hide_lock_screen_async(app: &AppHandle) {
    let is_vis = app
        .get_webview_window("lock")
        .and_then(|w| w.is_visible().ok())
        .unwrap_or(false);
    if is_vis {
        let _ = app.emit("velvet:lock-stage", serde_json::json!({ "visible": false }));
        tokio::time::sleep(Duration::from_millis(260)).await;
    }
    let lock = app.state::<AppState>().win_ops.clone();
    let _g = lock.lock().await;
    if let Some(w) = app.get_webview_window("lock") {
        let _ = w.hide();
    }
    win32::set_keep_awake(false);
    update_levels_demand(app);
}

async fn show_settings_async(app: &AppHandle) {
    let lock = app.state::<AppState>().win_ops.clone();
    let _g = lock.lock().await;

    if let Some(pop) = app.get_webview_window("popover") {
        let _ = pop.hide();
    }
    if let Some(menu) = app.get_webview_window("menu") {
        let _ = menu.hide();
    }

    if let Some(w) = app.get_webview_window("settings") {
        let _ = w.unminimize();
        let _ = w.show();
        if let Some(hwnd) = hwnd_of(&w) {
            win32::force_foreground(hwnd);
        }
        let _ = w.set_focus();
        return;
    }

    if let Ok(w) = WebviewWindowBuilder::new(
        app,
        "settings",
        WebviewUrl::App("index.html#/settings".into()),
    )
    .title("Velvet Settings")
    .inner_size(520.0, 690.0)
    .min_inner_size(460.0, 520.0)
    .decorations(true)
    .resizable(true)
    .center()
    .visible(false)
    .build()
    {
        if let Some(hwnd) = hwnd_of(&w) {
            win32::apply_win11_settings_style(hwnd);
        }
        let w_clone = w.clone();
        w.on_window_event(move |event| {
            if let WindowEvent::CloseRequested { api, .. } = event {
                api.prevent_close();
                let _ = w_clone.hide();
            }
        });
        let _ = w.show();
        if let Some(hwnd) = hwnd_of(&w) {
            win32::force_foreground(hwnd);
        }
        let _ = w.set_focus();
    }
}

// ============================= Tauri Commands =============================
// Every command is `async fn` so it runs on Tokio and NEVER blocks the UI /
// WebView2 IPC thread!

#[tauri::command]
async fn get_snapshot(state: State<'_, AppState>) -> Result<AppSnapshot, String> {
    let track = state.track.lock().map(|g| g.clone()).unwrap_or_default();
    let lyrics = state.lyrics.lock().map(|g| g.clone()).unwrap_or_default();
    let audio = tokio::task::spawn_blocking(audio::get_audio_state)
        .await
        .unwrap_or_default();
    if let Ok(mut guard) = state.audio.lock() {
        *guard = audio.clone();
    }
    let prefs = state.prefs.lock().map(|g| g.clone()).unwrap_or_default();
    let displays = win32::get_display_infos();
    let update = state.update.lock().map(|g| g.clone()).unwrap_or_default();
    Ok(AppSnapshot {
        track,
        lyrics,
        audio,
        prefs,
        displays,
        update,
    })
}

#[tauri::command]
async fn media_play_pause(state: State<'_, AppState>) -> Result<(), String> {
    let _ = state.media_tx.send(MediaCommand::PlayPause);
    Ok(())
}

#[tauri::command]
async fn media_next(state: State<'_, AppState>) -> Result<(), String> {
    let _ = state.media_tx.send(MediaCommand::Next);
    Ok(())
}

#[tauri::command]
async fn media_previous(state: State<'_, AppState>) -> Result<(), String> {
    let _ = state.media_tx.send(MediaCommand::Previous);
    Ok(())
}

#[tauri::command]
async fn media_seek(seconds: f64, state: State<'_, AppState>) -> Result<(), String> {
    let _ = state.media_tx.send(MediaCommand::Seek(seconds));
    Ok(())
}

#[tauri::command]
async fn audio_set_volume(
    volume: f32,
    app: AppHandle,
    state: State<'_, AppState>,
) -> Result<(), String> {
    let updated = tokio::task::spawn_blocking(move || -> Result<AudioState, String> {
        audio::set_master_volume(volume)?;
        Ok(audio::get_audio_state())
    })
    .await
    .map_err(|e| e.to_string())??;
    if let Ok(mut guard) = state.audio.lock() {
        *guard = updated.clone();
    }
    let _ = app.emit("velvet:audio", &updated);
    Ok(())
}

#[tauri::command]
async fn audio_select_device(
    id: String,
    app: AppHandle,
    state: State<'_, AppState>,
) -> Result<(), String> {
    let updated = tokio::task::spawn_blocking(move || -> Result<AudioState, String> {
        audio::select_audio_device(&id)?;
        Ok(audio::get_audio_state())
    })
    .await
    .map_err(|e| e.to_string())??;
    if let Ok(mut guard) = state.audio.lock() {
        *guard = updated.clone();
    }
    let _ = app.emit("velvet:audio", &updated);
    Ok(())
}

#[tauri::command]
async fn audio_refresh(app: AppHandle, state: State<'_, AppState>) -> Result<AudioState, String> {
    let updated = tokio::task::spawn_blocking(audio::get_audio_state)
        .await
        .unwrap_or_default();
    if let Ok(mut guard) = state.audio.lock() {
        *guard = updated.clone();
    }
    let _ = app.emit("velvet:audio", &updated);
    Ok(updated)
}

#[tauri::command]
async fn prefs_update(
    patch: PrefsPatch,
    app: AppHandle,
    state: State<'_, AppState>,
) -> Result<Prefs, String> {
    let enabling_desktop = patch.desktop == Some(true);
    let updated = {
        let mut guard = state.prefs.lock().unwrap();
        prefs::apply_patch(&mut guard, patch);
        state
            .music_only
            .store(guard.music_only, Ordering::Relaxed);
        guard.clone()
    };
    if enabling_desktop {
        // Explicit user toggle ON immediately shows desktop even if track is paused.
        state.desktop_paused_hidden.store(false, Ordering::Relaxed);
        state.paused_since_ms.store(0, Ordering::Relaxed);
    }
    let _ = app.emit("velvet:prefs", &updated);
    sync_lock_wallpaper_from_state(&app);
    sync_pill_async(&app).await;
    sync_desktop_async(&app).await;
    Ok(updated)
}

#[tauri::command]
async fn open_settings(app: AppHandle) -> Result<(), String> {
    show_settings_async(&app).await;
    Ok(())
}

#[tauri::command]
async fn preview_lock_screen(app: AppHandle) -> Result<(), String> {
    show_lock_screen_async(&app, true).await;
    Ok(())
}

#[tauri::command]
async fn dismiss_lock_screen(app: AppHandle) -> Result<(), String> {
    hide_lock_screen_async(&app).await;
    Ok(())
}

#[tauri::command]
async fn toggle_popover(app: AppHandle) -> Result<(), String> {
    toggle_popover_async(&app).await;
    Ok(())
}

#[tauri::command]
async fn toggle_menu(app: AppHandle) -> Result<(), String> {
    toggle_menu_async(&app).await;
    Ok(())
}

#[tauri::command]
async fn hide_popups(app: AppHandle) -> Result<(), String> {
    let lock = app.state::<AppState>().win_ops.clone();
    let _g = lock.lock().await;
    if let Some(w) = app.get_webview_window("popover") {
        let _ = w.hide();
    }
    if let Some(w) = app.get_webview_window("menu") {
        let _ = w.hide();
    }
    update_levels_demand(&app);
    Ok(())
}

#[tauri::command]
async fn quit_app(app: AppHandle) -> Result<(), String> {
    quit_async(&app).await;
    Ok(())
}

async fn quit_async(app: &AppHandle) {
    {
        let lock = app.state::<AppState>().win_ops.clone();
        let _g = lock.lock().await;
        teardown_desktop_backdrop_locked(app);
    }
    let mon = primary_monitor();
    lockscreen::sync_lock_wallpaper(false, None, Default::default(), mon.rect.width, mon.rect.height);
    win32::set_keep_awake(false);
    app.exit(0);
}

// ============================= Updates =============================

fn set_update(app: &AppHandle, f: impl FnOnce(&mut update::UpdateState)) {
    let state = app.state::<AppState>();
    let updated = {
        let mut g = state.update.lock().unwrap();
        f(&mut g);
        g.clone()
    };
    let _ = app.emit("velvet:update", &updated);
}

async fn check_for_updates_async(app: &AppHandle, user_initiated: bool) {
    let current = {
        let state = app.state::<AppState>();
        let mut g = state.update.lock().unwrap();
        if g.is_checking || g.is_updating {
            return;
        }
        g.is_checking = true;
        g.current_version.clone()
    };
    set_update(app, |u| u.status_message = None);
    let result = update::fetch_latest(&current).await;
    set_update(app, |u| {
        u.is_checking = false;
        match result {
            Ok(release) => {
                if release.is_none() && user_initiated {
                    u.status_message = Some("Up to date".into());
                }
                u.available_version = release.as_ref().map(|r| r.version.clone());
                u.release = release;
            }
            Err(e) => {
                eprintln!("velvet: update check failed: {e}");
                if user_initiated {
                    u.status_message = Some("Couldn't check for updates".into());
                }
            }
        }
    });
}

#[tauri::command]
async fn update_check(app: AppHandle, user_initiated: bool) -> Result<(), String> {
    check_for_updates_async(&app, user_initiated).await;
    Ok(())
}

#[tauri::command]
async fn update_install(app: AppHandle) -> Result<(), String> {
    let (release, current) = {
        let state = app.state::<AppState>();
        let mut g = state.update.lock().unwrap();
        let Some(release) = g.release.clone().filter(|_| !g.is_updating) else {
            return Ok(());
        };
        g.is_updating = true;
        (release, g.current_version.clone())
    };
    set_update(&app, |u| u.status_message = Some(format!("Downloading v{}…", release.version)));

    let result = match update::download(&release, &current).await {
        Ok(path) => update::launch_installer(&path).map_err(update::DownloadError::Failed),
        Err(e) => Err(e),
    };
    match result {
        Ok(()) => quit_async(&app).await,
        Err(e) => {
            let message = match e {
                update::DownloadError::BadSignature => "Update signature invalid".to_string(),
                update::DownloadError::Failed(e) => {
                    eprintln!("velvet: update install failed: {e}");
                    "Update failed".to_string()
                }
            };
            set_update(&app, |u| {
                u.is_updating = false;
                u.status_message = Some(message);
            });
        }
    }
    Ok(())
}

// ============================= Single Instance =============================

#[cfg(windows)]
fn acquire_single_instance() -> Option<isize> {
    use windows::core::PCWSTR;
    use windows::Win32::Foundation::{GetLastError, ERROR_ALREADY_EXISTS};
    use windows::Win32::System::Threading::CreateMutexW;

    let name: Vec<u16> = "Local\\Velvet.Tauri.SingleInstance\0".encode_utf16().collect();
    unsafe {
        let handle = CreateMutexW(None, true, PCWSTR(name.as_ptr())).ok()?;
        if GetLastError() == ERROR_ALREADY_EXISTS {
            return None;
        }
        Some(handle.0 as isize)
    }
}

#[cfg(not(windows))]
fn acquire_single_instance() -> Option<isize> {
    Some(1)
}

pub fn run() {
    let args: Vec<String> = std::env::args().collect();
    let show_arg = args
        .windows(2)
        .find(|w| w[0] == "--show")
        .map(|w| w[1].clone());

    let _mutex_guard = match acquire_single_instance() {
        Some(h) => h,
        None => {
            // Re-launching Velvet from Start Menu / Desktop opens Settings on the running instance!
            win32::notify_running_instance_show_settings();
            return;
        }
    };

    let initial_prefs = prefs::load_prefs();
    let music_only = Arc::new(AtomicBool::new(initial_prefs.music_only));
    let levels_active = Arc::new(AtomicBool::new(false));
    let prefs_arc = Arc::new(Mutex::new(initial_prefs));
    let audio_arc = Arc::new(Mutex::new(AudioState::default()));

    tauri::Builder::default()
        .setup(move |app| {
            let handle = app.handle().clone();

            // Build system tray icon
            let icon = Image::from_bytes(include_bytes!("../icons/32x32.png"))
                .expect("embedded tray icon png");
            let tray_handle = handle.clone();
            let _tray = TrayIconBuilder::with_id("velvet-tray")
                .icon(icon)
                .tooltip("Velvet")
                .on_tray_icon_event(move |_tray, event| match event {
                    TrayIconEvent::Click {
                        button,
                        button_state: MouseButtonState::Up,
                        ..
                    } => {
                        let h = tray_handle.clone();
                        match button {
                            MouseButton::Left => {
                                tauri::async_runtime::spawn(async move {
                                    toggle_popover_async(&h).await;
                                });
                            }
                            MouseButton::Right => {
                                tauri::async_runtime::spawn(async move {
                                    toggle_menu_async(&h).await;
                                });
                            }
                            _ => {}
                        }
                    }
                    TrayIconEvent::DoubleClick {
                        button: MouseButton::Left,
                        ..
                    } => {
                        let h = tray_handle.clone();
                        tauri::async_runtime::spawn(async move {
                            show_settings_async(&h).await;
                        });
                    }
                    _ => {}
                })
                .build(app)?;

            // Start SMTC media + lyrics service
            let h_track = handle.clone();
            let h_lyrics = handle.clone();
            let (media_tx, track_arc, lyrics_arc) = media::MediaService::start(
                music_only.clone(),
                move |track| {
                    let _ = h_track.emit("velvet:track", &track);
                    if let Some(tray) = h_track.tray_by_id("velvet-tray") {
                        let tip = if track.has_track {
                            if track.artist.is_empty() {
                                track.title.clone()
                            } else {
                                format!("{} — {}", track.title, track.artist)
                            }
                        } else {
                            "Velvet".to_string()
                        };
                        let _ = tray.set_tooltip(Some(&tip));
                    }

                    if let Some(st) = h_track.try_state::<AppState>() {
                        if !track.has_track || track.is_playing {
                            st.paused_since_ms.store(0, Ordering::Relaxed);
                            st.desktop_paused_hidden.store(false, Ordering::Relaxed);
                        } else if st.paused_since_ms.load(Ordering::Relaxed) == 0 {
                            st.paused_since_ms.store(now_ms(), Ordering::Relaxed);
                        }
                    }

                    let h_async = h_track.clone();
                    tauri::async_runtime::spawn(async move {
                        if h_async.try_state::<AppState>().is_none() {
                            return;
                        }
                        sync_lock_wallpaper_from_state(&h_async);
                        sync_pill_async(&h_async).await;
                        sync_desktop_async(&h_async).await;
                        update_levels_demand(&h_async);
                    });
                },
                move |lyrics| {
                    let _ = h_lyrics.emit("velvet:lyrics", &lyrics);
                },
            );

            // Start WASAPI 5-band levels monitor (idle until a surface + playback is active)
            let h_levels = handle.clone();
            audio::start_levels_monitor(levels_active.clone(), move |payload| {
                let _ = h_levels.emit("velvet:levels", &payload);
            });

            // Start WTS session lock/unlock + Ctrl+Alt+L hotkey + second-instance Settings listener
            let h_sys = handle.clone();
            win32::start_system_event_loop(move |ev| {
                let h = h_sys.clone();
                tauri::async_runtime::spawn(async move {
                    match ev {
                        SystemEvent::ShowSettings => {
                            show_settings_async(&h).await;
                        }
                        SystemEvent::PreviewHotkey => {
                            let already_open = h
                                .get_webview_window("lock")
                                .and_then(|w| w.is_visible().ok())
                                .unwrap_or(false);
                            if already_open {
                                hide_lock_screen_async(&h).await;
                            } else {
                                show_lock_screen_async(&h, true).await;
                            }
                        }
                        SystemEvent::SessionLocked => {
                            let st = h.state::<AppState>();
                            let (want_lock, linger) = st
                                .prefs
                                .lock()
                                .map(|p| (p.lock_screen, p.linger_minutes))
                                .unwrap_or((true, 0));
                            let (has_track, playing) = st
                                .track
                                .lock()
                                .map(|t| (t.has_track, t.is_playing))
                                .unwrap_or((false, false));
                            if want_lock && has_track {
                                show_lock_screen_async(&h, false).await;
                                if playing && linger != 0 {
                                    win32::set_keep_awake(true);
                                }
                            }
                        }
                        SystemEvent::SessionUnlocked => {
                            hide_lock_screen_async(&h).await;
                        }
                    }
                });
            });

            app.manage(AppState {
                track: track_arc,
                lyrics: lyrics_arc,
                audio: audio_arc,
                prefs: prefs_arc,
                music_only,
                levels_active,
                media_tx,
                win_ops: Arc::new(AsyncMutex::new(())),
                last_popover_show_ms: AtomicI64::new(0),
                last_popover_blur_ms: AtomicI64::new(0),
                last_menu_show_ms: AtomicI64::new(0),
                last_menu_blur_ms: AtomicI64::new(0),
                paused_since_ms: AtomicI64::new(0),
                desktop_paused_hidden: AtomicBool::new(false),
                lock_is_preview: AtomicBool::new(false),
                update: Mutex::new(update::UpdateState {
                    current_version: app.package_info().version.to_string(),
                    ..Default::default()
                }),
            });

            let h_update = handle.clone();
            tauri::async_runtime::spawn(async move {
                let mut tick = tokio::time::interval(UPDATE_CHECK_INTERVAL);
                loop {
                    tick.tick().await;
                    check_for_updates_async(&h_update, false).await;
                }
            });

            // Background pause watchdog: auto-dismiss desktop background if paused > 10s
            let h_watch = handle.clone();
            tauri::async_runtime::spawn(async move {
                let mut tick = tokio::time::interval(Duration::from_secs(1));
                loop {
                    tick.tick().await;
                    let st = h_watch.state::<AppState>();
                    let (has_track, is_playing) = st
                        .track
                        .lock()
                        .map(|t| (t.has_track, t.is_playing))
                        .unwrap_or((false, false));

                    if has_track && !is_playing {
                        let since = st.paused_since_ms.load(Ordering::Relaxed);
                        if since == 0 {
                            st.paused_since_ms.store(now_ms(), Ordering::Relaxed);
                        } else if now_ms() - since >= PAUSE_DESKTOP_HIDE_MS
                            && !st.desktop_paused_hidden.swap(true, Ordering::Relaxed)
                        {
                            sync_desktop_async(&h_watch).await;
                        }
                    } else if st.desktop_paused_hidden.swap(false, Ordering::Relaxed) {
                        st.paused_since_ms.store(0, Ordering::Relaxed);
                        sync_desktop_async(&h_watch).await;
                    }
                }
            });

            // Pre-warm popover & menu off the setup thread so startup never blocks or deadlocks
            let h_init = handle.clone();
            tauri::async_runtime::spawn(async move {
                {
                    let lock = h_init.state::<AppState>().win_ops.clone();
                    let _g = lock.lock().await;
                    let _ = ensure_popover_locked(&h_init);
                    let _ = ensure_menu_locked(&h_init);
                    sync_pill_locked(&h_init);
                    sync_desktop_locked(&h_init);
                }
                sync_lock_wallpaper_from_state(&h_init);

                // Optional CLI surface trigger (e.g. `--show popover` for live verification)
                if let Some(surface) = show_arg {
                    tokio::time::sleep(Duration::from_millis(1200)).await;
                    match surface.as_str() {
                        "popover" => show_popover_async(&h_init).await,
                        "menu" => show_menu_async(&h_init).await,
                        "settings" => show_settings_async(&h_init).await,
                        "lock" => show_lock_screen_async(&h_init, true).await,
                        "desktop" | "desktop-lyrics" => {
                            let want_lyrics = surface == "desktop-lyrics";
                            let updated = {
                                let st = h_init.state::<AppState>();
                                st.desktop_paused_hidden.store(false, Ordering::Relaxed);
                                st.paused_since_ms.store(0, Ordering::Relaxed);
                                let mut p = st.prefs.lock().unwrap();
                                p.desktop = true;
                                p.desktop_lyrics = want_lyrics;
                                p.clone()
                            };
                            let _ = h_init.emit("velvet:prefs", &updated);
                            sync_desktop_async(&h_init).await;
                        }
                        _ => {}
                    }
                }
            });

            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            get_snapshot,
            media_play_pause,
            media_next,
            media_previous,
            media_seek,
            audio_set_volume,
            audio_select_device,
            audio_refresh,
            prefs_update,
            open_settings,
            preview_lock_screen,
            dismiss_lock_screen,
            toggle_popover,
            toggle_menu,
            hide_popups,
            quit_app,
            update_check,
            update_install,
        ])
        .build(tauri::generate_context!())
        .expect("error building velvet")
        .run(|_app, event| {
            if let tauri::RunEvent::ExitRequested { api, code, .. } = event {
                if code.is_none() {
                    api.prevent_exit();
                }
            }
        });
}
