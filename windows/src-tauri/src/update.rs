use base64::Engine;
use ed25519_dalek::{Signature, VerifyingKey};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

const REPO: &str = "addisonking/velvet";
// same ed25519 key as Sources/Velvet/UpdateChecker.swift; the private key lives only in the
// maintainer's keychain (scripts/sign-release.sh)
pub const UPDATE_PUBLIC_KEY: &str = "NlnYjkUafYCk3xSybSmo1A/bvrK7dEhcf27V50EvsKQ=";

#[derive(Debug, Clone, Serialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct UpdateState {
    pub current_version: String,
    pub available_version: Option<String>,
    pub is_checking: bool,
    pub is_updating: bool,
    pub status_message: Option<String>,
    #[serde(skip)]
    pub release: Option<Release>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Release {
    pub version: String,
    pub installer_url: String,
    pub signature_url: String,
}

#[derive(Deserialize)]
struct GitHubRelease {
    tag_name: String,
    assets: Vec<Asset>,
}

#[derive(Deserialize)]
struct Asset {
    name: String,
    browser_download_url: String,
}

pub fn installer_name() -> &'static str {
    if cfg!(target_arch = "aarch64") {
        "Velvet-Setup-arm64.exe"
    } else {
        "Velvet-Setup-x64.exe"
    }
}

fn version_parts(v: &str) -> Vec<u64> {
    v.trim_start_matches(['v', 'V'])
        .split('.')
        .map(|p| p.parse().unwrap_or(0))
        .collect()
}

pub fn is_newer(remote: &str, current: &str) -> bool {
    let (mut r, mut c) = (version_parts(remote), version_parts(current));
    let len = r.len().max(c.len());
    r.resize(len, 0);
    c.resize(len, 0);
    r > c
}

pub fn parse_release(json: &str, current: &str) -> Option<Release> {
    let payload: GitHubRelease = serde_json::from_str(json).ok()?;
    let version = payload.tag_name.trim_start_matches(['v', 'V']).to_string();
    if !is_newer(&version, current) {
        return None;
    }
    let url = |name: &str| {
        payload
            .assets
            .iter()
            .find(|a| a.name == name)
            .map(|a| a.browser_download_url.clone())
    };
    Some(Release {
        installer_url: url(installer_name())?,
        signature_url: url(&format!("{}.sig", installer_name()))?,
        version,
    })
}

pub fn is_valid_signature(signature_b64: &str, data: &[u8], public_key: &str) -> bool {
    let b64 = base64::engine::general_purpose::STANDARD;
    let Some(key) = b64
        .decode(public_key)
        .ok()
        .and_then(|k| <[u8; 32]>::try_from(k).ok())
        .and_then(|k| VerifyingKey::from_bytes(&k).ok())
    else {
        return false;
    };
    let Some(signature) = b64
        .decode(signature_b64.trim())
        .ok()
        .and_then(|s| Signature::from_slice(&s).ok())
    else {
        return false;
    };
    key.verify_strict(data, &signature).is_ok()
}

fn client(current: &str) -> Result<reqwest::Client, String> {
    reqwest::Client::builder()
        .user_agent(format!("Velvet/{current}"))
        .build()
        .map_err(|e| e.to_string())
}

/// Ok(None) means up to date (or no release has a Windows build yet).
pub async fn fetch_latest(current: &str) -> Result<Option<Release>, String> {
    let res = client(current)?
        .get(format!("https://api.github.com/repos/{REPO}/releases/latest"))
        .header("Accept", "application/vnd.github+json")
        .send()
        .await
        .map_err(|e| e.to_string())?;
    match res.status().as_u16() {
        404 => Ok(None),
        200 => Ok(parse_release(&res.text().await.map_err(|e| e.to_string())?, current)),
        code => Err(format!("latest release check returned {code}")),
    }
}

pub enum DownloadError {
    BadSignature,
    Failed(String),
}

/// Downloads the installer and only returns it once its signature and embedded version check out.
pub async fn download(release: &Release, current: &str) -> Result<PathBuf, DownloadError> {
    let failed = |e: String| DownloadError::Failed(e);
    let http = client(current).map_err(failed)?;
    let get = |url: String| {
        let http = http.clone();
        async move {
            let res = http.get(url).send().await.map_err(|e| e.to_string())?;
            if !res.status().is_success() {
                return Err(format!("download returned {}", res.status()));
            }
            res.bytes().await.map_err(|e| e.to_string())
        }
    };
    let installer = get(release.installer_url.clone()).await.map_err(failed)?;
    let signature = get(release.signature_url.clone()).await.map_err(failed)?;
    let signature = String::from_utf8_lossy(&signature);
    if !is_valid_signature(&signature, &installer, UPDATE_PUBLIC_KEY) {
        return Err(DownloadError::BadSignature);
    }

    let dir = std::env::temp_dir().join("velvet-update");
    std::fs::create_dir_all(&dir).map_err(|e| failed(e.to_string()))?;
    let path = dir.join(installer_name());
    std::fs::write(&path, &installer).map_err(|e| failed(e.to_string()))?;

    // the signature covers the installer's version resource, so trust that over the unsigned tag
    match installer_version(&path) {
        Some(v) if is_newer(&v, current) => Ok(path),
        v => Err(failed(format!("installer version {v:?} isn't newer than {current}"))),
    }
}

/// Runs the installer silently; it replaces this exe and relaunches Velvet (/R) once we exit.
pub fn launch_installer(path: &Path) -> Result<(), String> {
    std::process::Command::new(path)
        .args(["/S", "/UPDATE", "/R"])
        .spawn()
        .map(|_| ())
        .map_err(|e| e.to_string())
}

#[cfg(windows)]
fn installer_version(path: &Path) -> Option<String> {
    use windows::core::{w, HSTRING};
    use windows::Win32::Storage::FileSystem::{
        GetFileVersionInfoSizeW, GetFileVersionInfoW, VerQueryValueW, VS_FIXEDFILEINFO,
    };

    let path = HSTRING::from(path.as_os_str());
    unsafe {
        let size = GetFileVersionInfoSizeW(&path, None);
        if size == 0 {
            return None;
        }
        let mut buf = vec![0u8; size as usize];
        GetFileVersionInfoW(&path, 0, size, buf.as_mut_ptr().cast()).ok()?;
        let mut info: *mut core::ffi::c_void = std::ptr::null_mut();
        let mut len = 0u32;
        if !VerQueryValueW(buf.as_ptr().cast(), w!("\\"), &mut info, &mut len).as_bool()
            || info.is_null()
            || (len as usize) < std::mem::size_of::<VS_FIXEDFILEINFO>()
        {
            return None;
        }
        let info = &*(info as *const VS_FIXEDFILEINFO);
        Some(format!(
            "{}.{}.{}",
            info.dwProductVersionMS >> 16,
            info.dwProductVersionMS & 0xffff,
            info.dwProductVersionLS >> 16
        ))
    }
}

#[cfg(not(windows))]
fn installer_version(_path: &Path) -> Option<String> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compares_versions_numerically() {
        assert!(is_newer("1.10.0", "1.9.3"));
        assert!(is_newer("v2.0.0", "1.99.99"));
        assert!(is_newer("1.0.1", "1.0"));
        assert!(!is_newer("1.0.0", "1.0.0"));
        assert!(!is_newer("1.0.0", "1.0.1"));
    }

    #[test]
    fn picks_this_arch_installer_and_signature() {
        let json = format!(
            r#"{{"tag_name":"v1.2.0","assets":[
                {{"name":"Velvet.zip","browser_download_url":"https://x/Velvet.zip"}},
                {{"name":"Velvet.zip.sig","browser_download_url":"https://x/Velvet.zip.sig"}},
                {{"name":"{n}","browser_download_url":"https://x/{n}"}},
                {{"name":"{n}.sig","browser_download_url":"https://x/{n}.sig"}}]}}"#,
            n = installer_name()
        );
        let release = parse_release(&json, "1.1.0").unwrap();
        assert_eq!(release.version, "1.2.0");
        assert_eq!(release.installer_url, format!("https://x/{}", installer_name()));
        assert_eq!(release.signature_url, format!("https://x/{}.sig", installer_name()));
        assert_eq!(parse_release(&json, "1.2.0"), None);
    }

    #[test]
    fn skips_releases_without_a_windows_installer() {
        let json = r#"{"tag_name":"v9.0.0","assets":[
            {"name":"Velvet.zip","browser_download_url":"https://x/Velvet.zip"}]}"#;
        assert_eq!(parse_release(json, "1.0.0"), None);
    }

    // signed with scripts/sign-update.swift (CryptoKit) using a throwaway key
    const TEST_KEY: &str = "bN6ioPcnpCZcjy1l7Gy1kI0EyCbJFC88zLCNRKPTazs=";
    const TEST_SIG: &str = "JppNwk5KRyHEQfUP0jP8HzeFzWsTWLewISFOclN9r6dXn2TS2rnBRI/FsOKiNEbSXow2wUFM7emCal0hTKMkDA==";

    #[test]
    fn verifies_cryptokit_signatures() {
        assert!(is_valid_signature(TEST_SIG, b"velvet update", TEST_KEY));
        assert!(!is_valid_signature(TEST_SIG, b"velvet updatf", TEST_KEY));
        assert!(!is_valid_signature(TEST_SIG, b"velvet update", UPDATE_PUBLIC_KEY));
        assert!(!is_valid_signature("not base64", b"velvet update", TEST_KEY));
    }
}
