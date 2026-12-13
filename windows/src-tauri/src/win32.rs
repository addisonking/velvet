use crate::models::DisplayInfo;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct PhysicalRect {
    pub left: i32,
    pub top: i32,
    pub width: i32,
    pub height: i32,
}

#[derive(Debug, Clone)]
pub struct MonitorGeom {
    pub id: String,
    pub name: String,
    pub is_primary: bool,
    pub rect: PhysicalRect,
    pub work: PhysicalRect,
    pub scale: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SystemEvent {
    SessionLocked,
    SessionUnlocked,
    PreviewHotkey,
    ShowSettings,
}

pub fn get_display_infos() -> Vec<DisplayInfo> {
    get_monitors()
        .into_iter()
        .map(|m| DisplayInfo {
            id: m.id,
            name: m.name,
            is_primary: m.is_primary,
            width: m.rect.width,
            height: m.rect.height,
        })
        .collect()
}

#[cfg(windows)]
pub use imp::*;

#[cfg(windows)]
mod imp {
    use super::{MonitorGeom, PhysicalRect, SystemEvent};
    use std::cell::RefCell;
    use std::ffi::c_void;
    use std::sync::mpsc::{channel, Sender};
    use std::sync::{Mutex, OnceLock};
    use std::time::Duration;
    use windows::core::{w, PCWSTR};
    use windows::Win32::Foundation::{
        BOOL, HINSTANCE, HWND, LPARAM, LRESULT, POINT, RECT, TRUE, WPARAM,
    };
    use windows::Win32::Graphics::Dwm::{
        DwmSetWindowAttribute, DWMSBT_MAINWINDOW, DWMSBT_TRANSIENTWINDOW,
        DWMWA_SYSTEMBACKDROP_TYPE, DWMWA_USE_IMMERSIVE_DARK_MODE, DWMWA_WINDOW_CORNER_PREFERENCE,
        DWMWCP_ROUND, DWMWINDOWATTRIBUTE,
    };
    use windows::Win32::Graphics::Gdi::{
        EnumDisplayMonitors, GetMonitorInfoW, MapWindowPoints, RedrawWindow, HDC, HMONITOR,
        MONITORINFO, MONITORINFOEXW, RDW_ALLCHILDREN, RDW_ERASE, RDW_INVALIDATE, RDW_UPDATENOW,
    };
    use windows::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows::Win32::System::Power::{
        SetThreadExecutionState, ES_CONTINUOUS, ES_DISPLAY_REQUIRED, ES_SYSTEM_REQUIRED,
    };
    use windows::Win32::System::RemoteDesktop::{
        WTSRegisterSessionNotification, NOTIFY_FOR_THIS_SESSION,
    };
    use windows::Win32::UI::HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI};
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        RegisterHotKey, MOD_ALT, MOD_CONTROL, MOD_NOREPEAT,
    };
    use windows::Win32::UI::WindowsAndMessaging::{
        AllowSetForegroundWindow, CreateWindowExW, DefWindowProcW, DispatchMessageW, EnumWindows,
        FindWindowExW, FindWindowW, GetMessageW, GetWindowLongPtrW, GetWindowRect, PostMessageW,
        RegisterClassW, RegisterWindowMessageW, SendMessageTimeoutW, SetForegroundWindow,
        SetParent, SetWindowLongPtrW, SetWindowPos, ShowWindow, TranslateMessage, ASFW_ANY,
        GWL_EXSTYLE, GWL_STYLE, HMENU, HWND_BOTTOM, HWND_TOP, HWND_TOPMOST, MONITORINFOF_PRIMARY,
        MSG, SET_WINDOW_POS_FLAGS, SMTO_NORMAL, SWP_FRAMECHANGED, SWP_NOACTIVATE, SWP_NOMOVE,
        SWP_NOSIZE, SWP_NOZORDER, SWP_SHOWWINDOW, SW_HIDE, WM_HOTKEY, WM_WTSSESSION_CHANGE,
        WNDCLASSW, WS_CAPTION, WS_CHILD, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TRANSPARENT,
        WS_POPUP, WS_THICKFRAME, WTS_SESSION_LOCK, WTS_SESSION_UNLOCK,
    };

    fn hwnd(raw: isize) -> HWND {
        HWND(raw as *mut c_void)
    }

    fn physical(r: &RECT) -> PhysicalRect {
        PhysicalRect {
            left: r.left,
            top: r.top,
            width: r.right - r.left,
            height: r.bottom - r.top,
        }
    }

    // Tauri runs per-monitor-v2 DPI aware, so every RECT below is in physical pixels.
    unsafe extern "system" fn monitor_proc(
        hmon: HMONITOR,
        _: HDC,
        _: *mut RECT,
        data: LPARAM,
    ) -> BOOL {
        let list = &mut *(data.0 as *mut Vec<MonitorGeom>);
        let mut info = MONITORINFOEXW::default();
        info.monitorInfo.cbSize = std::mem::size_of::<MONITORINFOEXW>() as u32;
        if !GetMonitorInfoW(hmon, &mut info as *mut MONITORINFOEXW as *mut MONITORINFO).as_bool() {
            return TRUE;
        }
        let (mut dpi_x, mut dpi_y) = (96u32, 96u32);
        if GetDpiForMonitor(hmon, MDT_EFFECTIVE_DPI, &mut dpi_x, &mut dpi_y).is_err() || dpi_x == 0
        {
            dpi_x = 96;
        }
        let len = info
            .szDevice
            .iter()
            .position(|c| *c == 0)
            .unwrap_or(info.szDevice.len());
        let id = String::from_utf16_lossy(&info.szDevice[..len]);
        // "\\.\DISPLAY2" -> "Display 2"
        let digits: String = id
            .chars()
            .rev()
            .take_while(|c| c.is_ascii_digit())
            .collect();
        let name = if digits.is_empty() {
            format!("Display {}", list.len() + 1)
        } else {
            format!("Display {}", digits.chars().rev().collect::<String>())
        };
        list.push(MonitorGeom {
            id,
            name,
            is_primary: info.monitorInfo.dwFlags & MONITORINFOF_PRIMARY != 0,
            rect: physical(&info.monitorInfo.rcMonitor),
            work: physical(&info.monitorInfo.rcWork),
            scale: dpi_x as f64 / 96.0,
        });
        TRUE
    }

    pub fn get_monitors() -> Vec<MonitorGeom> {
        let mut list: Vec<MonitorGeom> = Vec::new();
        unsafe {
            let _ = EnumDisplayMonitors(
                HDC::default(),
                None,
                Some(monitor_proc),
                LPARAM(&mut list as *mut Vec<MonitorGeom> as isize),
            );
        }
        list
    }

    pub fn get_taskbar_and_tray_rects() -> Option<(PhysicalRect, PhysicalRect)> {
        unsafe {
            let taskbar = FindWindowW(w!("Shell_TrayWnd"), PCWSTR::null()).ok()?;
            let tray = FindWindowExW(
                taskbar,
                HWND::default(),
                w!("TrayNotifyWnd"),
                PCWSTR::null(),
            )
            .ok()?;
            let mut taskbar_rect = RECT::default();
            let mut tray_rect = RECT::default();
            GetWindowRect(taskbar, &mut taskbar_rect).ok()?;
            GetWindowRect(tray, &mut tray_rect).ok()?;
            Some((physical(&taskbar_rect), physical(&tray_rect)))
        }
    }

    fn set_dwm_i32(hwnd: HWND, attribute: DWMWINDOWATTRIBUTE, value: i32) {
        unsafe {
            let _ = DwmSetWindowAttribute(
                hwnd,
                attribute,
                &value as *const i32 as *const c_void,
                std::mem::size_of::<i32>() as u32,
            );
        }
    }

    fn add_ex_style(hwnd: HWND, bits: u32) {
        unsafe {
            let ex = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
            SetWindowLongPtrW(hwnd, GWL_EXSTYLE, ex | bits as isize);
            // Style bits are cached until the frame is recalculated.
            let _ = SetWindowPos(
                hwnd,
                HWND::default(),
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED,
            );
        }
    }

    pub fn apply_win11_popup_style(raw: isize, use_acrylic: bool) {
        let h = hwnd(raw);
        set_dwm_i32(h, DWMWA_USE_IMMERSIVE_DARK_MODE, 1);
        set_dwm_i32(h, DWMWA_WINDOW_CORNER_PREFERENCE, DWMWCP_ROUND.0);
        if use_acrylic {
            set_dwm_i32(h, DWMWA_SYSTEMBACKDROP_TYPE, DWMSBT_TRANSIENTWINDOW.0);
        }
        add_ex_style(h, WS_EX_TOOLWINDOW.0);
    }

    pub fn apply_win11_settings_style(raw: isize) {
        let h = hwnd(raw);
        set_dwm_i32(h, DWMWA_USE_IMMERSIVE_DARK_MODE, 1);
        set_dwm_i32(h, DWMWA_SYSTEMBACKDROP_TYPE, DWMSBT_MAINWINDOW.0);
    }

    pub fn apply_pill_style(raw: isize) {
        let h = hwnd(raw);
        add_ex_style(h, WS_EX_TOOLWINDOW.0 | WS_EX_NOACTIVATE.0);
        set_dwm_i32(h, DWMWA_USE_IMMERSIVE_DARK_MODE, 1);
        set_dwm_i32(h, DWMWA_WINDOW_CORNER_PREFERENCE, DWMWCP_ROUND.0);
    }

    pub fn set_window_pos_physical(
        raw: isize,
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        topmost: bool,
        no_activate: bool,
    ) {
        let after = if topmost { HWND_TOPMOST } else { HWND_TOP };
        let flags = if no_activate {
            SWP_NOACTIVATE
        } else {
            SET_WINDOW_POS_FLAGS(0)
        };
        unsafe {
            let _ = SetWindowPos(hwnd(raw), after, x, y, w, h, flags);
        }
    }

    fn find_child(parent: HWND, class: PCWSTR) -> Option<HWND> {
        unsafe { FindWindowExW(parent, HWND::default(), class, PCWSTR::null()).ok() }
    }

    // Classic layout: a top-level WorkerW holds SHELLDLL_DefView; the next
    // top-level WorkerW after it is the one drawing the wallpaper.
    unsafe extern "system" fn find_workerw_proc(top: HWND, data: LPARAM) -> BOOL {
        if find_child(top, w!("SHELLDLL_DefView")).is_some() {
            if let Ok(worker) = FindWindowExW(HWND::default(), top, w!("WorkerW"), PCWSTR::null()) {
                *(data.0 as *mut HWND) = worker;
                return BOOL(0);
            }
        }
        TRUE
    }

    fn make_child(h: HWND) {
        unsafe {
            let style = GetWindowLongPtrW(h, GWL_STYLE) as u32;
            let style = (style & !(WS_POPUP.0 | WS_CAPTION.0 | WS_THICKFRAME.0)) | WS_CHILD.0;
            SetWindowLongPtrW(h, GWL_STYLE, style as isize);
        }
    }

    fn to_client(parent: HWND, rect: &PhysicalRect) -> (i32, i32) {
        let mut points = [POINT {
            x: rect.left,
            y: rect.top,
        }];
        unsafe {
            MapWindowPoints(HWND::default(), parent, &mut points);
        }
        (points[0].x, points[0].y)
    }

    pub fn attach_to_desktop_wallpaper(raw: isize, rect: PhysicalRect) -> bool {
        let h = hwnd(raw);
        unsafe {
            let Ok(progman) = FindWindowW(w!("Progman"), PCWSTR::null()) else {
                return false;
            };
            // Ask Explorer to split the desktop into icon + wallpaper layers.
            let mut result = 0usize;
            SendMessageTimeoutW(
                progman,
                0x052C,
                WPARAM(0xD),
                LPARAM(0x1),
                SMTO_NORMAL,
                1000,
                Some(&mut result),
            );

            add_ex_style(
                h,
                WS_EX_TOOLWINDOW.0 | WS_EX_NOACTIVATE.0 | WS_EX_TRANSPARENT.0,
            );

            // Windows 11 24H2+: SHELLDLL_DefView and the wallpaper WorkerW are
            // both children of Progman. Slot in between them.
            if let Some(def_view) = find_child(progman, w!("SHELLDLL_DefView")) {
                make_child(h);
                if SetParent(h, progman).is_err() {
                    return false;
                }
                let (cx, cy) = to_client(progman, &rect);
                let placed = SetWindowPos(
                    h,
                    def_view,
                    cx,
                    cy,
                    rect.width,
                    rect.height,
                    SWP_NOACTIVATE | SWP_SHOWWINDOW,
                )
                .is_ok();
                if let Some(worker) = find_child(progman, w!("WorkerW")) {
                    let _ = SetWindowPos(
                        worker,
                        HWND_BOTTOM,
                        0,
                        0,
                        0,
                        0,
                        SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
                    );
                }
                return placed;
            }

            // Classic (Win10, Win11 21H2-23H2).
            let mut worker = HWND::default();
            let _ = EnumWindows(
                Some(find_workerw_proc),
                LPARAM(&mut worker as *mut HWND as isize),
            );
            if worker.is_invalid() {
                return false;
            }
            make_child(h);
            if SetParent(h, worker).is_err() {
                return false;
            }
            let (cx, cy) = to_client(worker, &rect);
            SetWindowPos(
                h,
                HWND::default(),
                cx,
                cy,
                rect.width,
                rect.height,
                SWP_NOZORDER | SWP_NOACTIVATE | SWP_SHOWWINDOW,
            )
            .is_ok()
        }
    }

    pub fn detach_from_desktop_wallpaper(raw: isize) {
        let h = hwnd(raw);
        unsafe {
            let _ = ShowWindow(h, SW_HIDE);
            let _ = SetParent(h, HWND::default());
            let style = GetWindowLongPtrW(h, GWL_STYLE) as u32;
            let style = (style & !WS_CHILD.0) | WS_POPUP.0;
            SetWindowLongPtrW(h, GWL_STYLE, style as isize);

            // Force Progman / WorkerW to repaint the user's real desktop wallpaper immediately.
            if let Ok(progman) = FindWindowW(w!("Progman"), PCWSTR::null()) {
                let flags = RDW_INVALIDATE | RDW_ERASE | RDW_ALLCHILDREN | RDW_UPDATENOW;
                let _ = RedrawWindow(progman, None, None, flags);
                if let Some(worker) = find_child(progman, w!("WorkerW")) {
                    let _ = RedrawWindow(worker, None, None, flags);
                }
            }
            let mut classic_worker = HWND::default();
            let _ = EnumWindows(
                Some(find_workerw_proc),
                LPARAM(&mut classic_worker as *mut HWND as isize),
            );
            if !classic_worker.is_invalid() {
                let flags = RDW_INVALIDATE | RDW_ERASE | RDW_ALLCHILDREN | RDW_UPDATENOW;
                let _ = RedrawWindow(classic_worker, None, None, flags);
            }
        }
    }

    pub fn force_foreground(raw: isize) {
        let h = hwnd(raw);
        unsafe {
            let _ = AllowSetForegroundWindow(ASFW_ANY);
            let _ = SetForegroundWindow(h);
        }
    }

    fn show_settings_msg_id() -> u32 {
        static MSG_ID: OnceLock<u32> = OnceLock::new();
        *MSG_ID.get_or_init(|| unsafe { RegisterWindowMessageW(w!("Velvet.ShowSettings")) })
    }

    pub fn notify_running_instance_show_settings() {
        unsafe {
            if let Ok(h) = FindWindowW(w!("VelvetSystemEvents"), w!("Velvet")) {
                let msg = show_settings_msg_id();
                if msg != 0 {
                    let _ = PostMessageW(h, msg, WPARAM(0), LPARAM(0));
                }
            }
        }
    }

    pub fn pin_to_desktop_bottom(raw: isize) {
        let h = hwnd(raw);
        add_ex_style(h, WS_EX_TOOLWINDOW.0 | WS_EX_NOACTIVATE.0);
        unsafe {
            let _ = SetWindowPos(
                h,
                HWND_BOTTOM,
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
            );
        }
    }

    // SetThreadExecutionState is per-thread, so one long-lived thread owns it
    // no matter which thread the caller is on.
    pub fn set_keep_awake(keep_display_on: bool) {
        static TX: OnceLock<Mutex<Sender<bool>>> = OnceLock::new();
        let tx = TX.get_or_init(|| {
            let (tx, rx) = channel::<bool>();
            let _ = std::thread::Builder::new()
                .name("velvet-awake".into())
                .spawn(move || {
                    for keep in rx {
                        let flags = if keep {
                            ES_CONTINUOUS | ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED
                        } else {
                            ES_CONTINUOUS
                        };
                        unsafe {
                            SetThreadExecutionState(flags);
                        }
                    }
                });
            Mutex::new(tx)
        });
        if let Ok(tx) = tx.lock() {
            let _ = tx.send(keep_display_on);
        }
    }

    type Handler = Box<dyn Fn(SystemEvent)>;

    thread_local! {
        static HANDLER: RefCell<Option<Handler>> = const { RefCell::new(None) };
    }

    fn emit(event: SystemEvent) {
        HANDLER.with(|handler| {
            if let Some(f) = handler.borrow().as_ref() {
                f(event);
            }
        });
    }

    unsafe extern "system" fn event_wndproc(
        h: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        let show_settings_msg = show_settings_msg_id();
        if show_settings_msg != 0 && msg == show_settings_msg {
            emit(SystemEvent::ShowSettings);
            return LRESULT(0);
        }
        match msg {
            WM_WTSSESSION_CHANGE => {
                match wparam.0 as u32 {
                    WTS_SESSION_LOCK => emit(SystemEvent::SessionLocked),
                    WTS_SESSION_UNLOCK => emit(SystemEvent::SessionUnlocked),
                    _ => {}
                }
                LRESULT(0)
            }
            WM_HOTKEY if wparam.0 == 1 => {
                emit(SystemEvent::PreviewHotkey);
                LRESULT(0)
            }
            _ => DefWindowProcW(h, msg, wparam, lparam),
        }
    }

    pub fn start_system_event_loop<F>(on_event: F)
    where
        F: Fn(SystemEvent) + Send + Sync + 'static,
    {
        let _ = std::thread::Builder::new()
            .name("velvet-events".into())
            .spawn(move || unsafe {
                HANDLER.with(|handler| *handler.borrow_mut() = Some(Box::new(on_event)));

                let instance = GetModuleHandleW(PCWSTR::null())
                    .map(|m| HINSTANCE(m.0))
                    .unwrap_or_default();
                let class = w!("VelvetSystemEvents");
                let wc = WNDCLASSW {
                    lpfnWndProc: Some(event_wndproc),
                    hInstance: instance,
                    lpszClassName: class,
                    ..Default::default()
                };
                RegisterClassW(&wc);

                // Hidden top-level window (not HWND_MESSAGE): session change
                // notifications are not reliably delivered to message-only windows.
                let Ok(h) = CreateWindowExW(
                    WS_EX_TOOLWINDOW,
                    class,
                    w!("Velvet"),
                    WS_POPUP,
                    0,
                    0,
                    0,
                    0,
                    HWND::default(),
                    HMENU::default(),
                    instance,
                    None,
                ) else {
                    return;
                };

                // At login the session service may not be ready yet; retry briefly.
                for _ in 0..20 {
                    if WTSRegisterSessionNotification(h, NOTIFY_FOR_THIS_SESSION).is_ok() {
                        break;
                    }
                    std::thread::sleep(Duration::from_millis(500));
                }
                let _ = RegisterHotKey(h, 1, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, 'L' as u32);

                let mut msg = MSG::default();
                while GetMessageW(&mut msg, HWND::default(), 0, 0).0 > 0 {
                    let _ = TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                }
            });
    }
}

#[cfg(not(windows))]
pub fn get_monitors() -> Vec<MonitorGeom> {
    Vec::new()
}

#[cfg(not(windows))]
pub fn get_taskbar_and_tray_rects() -> Option<(PhysicalRect, PhysicalRect)> {
    None
}

#[cfg(not(windows))]
pub fn apply_win11_popup_style(_hwnd: isize, _use_acrylic: bool) {}

#[cfg(not(windows))]
pub fn apply_win11_settings_style(_hwnd: isize) {}

#[cfg(not(windows))]
pub fn apply_pill_style(_hwnd: isize) {}

#[cfg(not(windows))]
pub fn set_window_pos_physical(
    _hwnd: isize,
    _x: i32,
    _y: i32,
    _w: i32,
    _h: i32,
    _topmost: bool,
    _no_activate: bool,
) {
}

#[cfg(not(windows))]
pub fn attach_to_desktop_wallpaper(_hwnd: isize, _rect: PhysicalRect) -> bool {
    false
}

#[cfg(not(windows))]
pub fn detach_from_desktop_wallpaper(_hwnd: isize) {}

#[cfg(not(windows))]
pub fn force_foreground(_hwnd: isize) {}

#[cfg(not(windows))]
pub fn notify_running_instance_show_settings() {}

#[cfg(not(windows))]
pub fn pin_to_desktop_bottom(_hwnd: isize) {}

#[cfg(not(windows))]
pub fn set_keep_awake(_keep_display_on: bool) {}

#[cfg(not(windows))]
pub fn start_system_event_loop<F>(on_event: F)
where
    F: Fn(SystemEvent) + Send + Sync + 'static,
{
    let _ = on_event;
}
