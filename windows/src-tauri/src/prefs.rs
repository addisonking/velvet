use crate::models::{Prefs, PrefsPatch};
use std::path::PathBuf;

fn prefs_path() -> Option<PathBuf> {
    dirs::data_local_dir().map(|dir| dir.join("Velvet").join("prefs.json"))
}

fn merge(current: &mut Prefs, patch: PrefsPatch) {
    if let Some(v) = patch.lock_screen {
        current.lock_screen = v;
    }
    if let Some(v) = patch.lock_display {
        current.lock_display = v;
    }
    if let Some(v) = patch.desktop {
        current.desktop = v;
    }
    if let Some(v) = patch.desktop_lyrics {
        current.desktop_lyrics = v;
    }
    if let Some(v) = patch.desktop_display {
        current.desktop_display = v;
    }
    if let Some(v) = patch.taskbar_pill {
        current.taskbar_pill = v;
    }
    if let Some(v) = patch.animated_artwork {
        current.animated_artwork = v;
    }
    if let Some(v) = patch.music_only {
        current.music_only = v;
    }
    if let Some(v) = patch.launch_at_login {
        current.launch_at_login = v;
    }
    if let Some(v) = patch.linger_minutes {
        current.linger_minutes = v;
    }
}

pub fn load_prefs() -> Prefs {
    let mut prefs = Prefs::default();
    // PrefsPatch is all-optional, so a file missing fields (or from an older
    // version) still loads and the gaps keep their defaults.
    if let Some(stored) = prefs_path()
        .and_then(|path| std::fs::read_to_string(path).ok())
        .and_then(|text| serde_json::from_str::<PrefsPatch>(text.trim_start_matches('\u{FEFF}')).ok())
    {
        merge(&mut prefs, stored);
    }
    if let Some(enabled) = run_entry_exists() {
        prefs.launch_at_login = enabled;
        // repoint the entry at this exe, in case velvet was reinstalled somewhere else
        if enabled {
            let _ = set_run_entry(true);
        }
    }
    prefs
}

pub fn save_prefs(prefs: &Prefs) -> Result<(), String> {
    let path = prefs_path().ok_or("no local app data directory")?;
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    }
    let json = serde_json::to_string_pretty(prefs).map_err(|e| e.to_string())?;
    std::fs::write(&path, json).map_err(|e| e.to_string())
}

pub fn apply_patch(current: &mut Prefs, patch: PrefsPatch) {
    let launch = patch.launch_at_login;
    merge(current, patch);
    if let Some(enabled) = launch {
        if let Err(e) = set_run_entry(enabled) {
            eprintln!("velvet: launch at login: {e}");
        }
        if let Some(actual) = run_entry_exists() {
            current.launch_at_login = actual;
        }
    }
    if let Err(e) = save_prefs(current) {
        eprintln!("velvet: save prefs: {e}");
    }
}

#[cfg(windows)]
fn run_entry_exists() -> Option<bool> {
    Some(registry::exists())
}

#[cfg(windows)]
fn set_run_entry(enabled: bool) -> Result<(), String> {
    registry::set(enabled)
}

#[cfg(not(windows))]
fn run_entry_exists() -> Option<bool> {
    None
}

#[cfg(not(windows))]
fn set_run_entry(_enabled: bool) -> Result<(), String> {
    Ok(())
}

#[cfg(windows)]
mod registry {
    use windows::core::w;
    use windows::Win32::Foundation::{ERROR_FILE_NOT_FOUND, ERROR_SUCCESS};
    use windows::Win32::System::Registry::{
        RegCloseKey, RegDeleteValueW, RegOpenKeyExW, RegQueryValueExW, RegSetValueExW, HKEY,
        HKEY_CURRENT_USER, KEY_QUERY_VALUE, KEY_SET_VALUE, REG_SAM_FLAGS, REG_SZ,
    };

    fn open(access: REG_SAM_FLAGS) -> Option<HKEY> {
        let mut key = HKEY::default();
        let rc = unsafe {
            RegOpenKeyExW(
                HKEY_CURRENT_USER,
                w!("Software\\Microsoft\\Windows\\CurrentVersion\\Run"),
                0,
                access,
                &mut key,
            )
        };
        (rc == ERROR_SUCCESS).then_some(key)
    }

    pub fn exists() -> bool {
        let Some(key) = open(KEY_QUERY_VALUE) else {
            return false;
        };
        unsafe {
            let rc = RegQueryValueExW(key, w!("Velvet"), None, None, None, None);
            let _ = RegCloseKey(key);
            rc == ERROR_SUCCESS
        }
    }

    pub fn set(enabled: bool) -> Result<(), String> {
        let key = open(KEY_SET_VALUE).ok_or("cannot open Run key")?;
        let rc = unsafe {
            if enabled {
                match std::env::current_exe() {
                    Ok(exe) => {
                        let command = format!("\"{}\"", exe.display());
                        let wide: Vec<u16> = command.encode_utf16().chain(Some(0)).collect();
                        let bytes =
                            std::slice::from_raw_parts(wide.as_ptr() as *const u8, wide.len() * 2);
                        RegSetValueExW(key, w!("Velvet"), 0, REG_SZ, Some(bytes))
                    }
                    Err(e) => {
                        let _ = RegCloseKey(key);
                        return Err(e.to_string());
                    }
                }
            } else {
                match RegDeleteValueW(key, w!("Velvet")) {
                    ERROR_FILE_NOT_FOUND => ERROR_SUCCESS,
                    rc => rc,
                }
            }
        };
        unsafe {
            let _ = RegCloseKey(key);
        }
        if rc == ERROR_SUCCESS {
            Ok(())
        } else {
            Err(format!("registry error {}", rc.0))
        }
    }
}
