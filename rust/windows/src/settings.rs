//! On-disk and WinUI contracts are shared with SurfLyrics.Settings.
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::{self, Write},
    path::{Path, PathBuf},
};

#[cfg(windows)]
mod host;
#[cfg(windows)]
mod pipe;
#[cfg(windows)]
mod startup;
#[cfg(windows)]
pub use host::SettingsHost;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "PascalCase")]
pub struct Preferences {
    pub spotify_lyrics: bool,
    pub lrclib: bool,
    pub musixmatch: bool,
    pub auto_connect_spotify: bool,
    pub taskbar_lyrics: bool,
    pub fade_lyrics: bool,
    pub taskbar_font_size: f64,
    pub offset_ms: i64,
}

impl Default for Preferences {
    fn default() -> Self {
        Self {
            spotify_lyrics: true,
            lrclib: true,
            musixmatch: true,
            auto_connect_spotify: false,
            taskbar_lyrics: true,
            fade_lyrics: true,
            taskbar_font_size: 13.0,
            offset_ms: 0,
        }
    }
}

impl Preferences {
    #[cfg(windows)]
    fn path() -> Option<PathBuf> {
        let root = PathBuf::from(std::env::var_os("LOCALAPPDATA")?);
        root.is_absolute()
            .then(|| root.join("SurfLyrics").join("settings.json"))
    }

    #[cfg(windows)]
    pub fn load() -> Self {
        Self::path()
            .and_then(|p| fs::read(p).ok())
            .map(|bytes| Self::decode(&bytes))
            .unwrap_or_default()
    }

    fn decode(bytes: &[u8]) -> Self {
        let mut prefs: Self =
            serde_json::from_slice(bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(bytes))
                .unwrap_or_default();
        prefs.taskbar_font_size = prefs.taskbar_font_size.clamp(10.0, 18.0);
        prefs.offset_ms = prefs.offset_ms.clamp(-5000, 5000);
        prefs
    }

    fn valid(&self) -> bool {
        (10.0..=18.0).contains(&self.taskbar_font_size) && (-5000..=5000).contains(&self.offset_ms)
    }
}

// The settings app sends a single UTF-8 JSON line per connection.
const MAX_LINE: usize = 16_384;

#[derive(Deserialize)]
#[serde(
    tag = "Action",
    rename_all = "lowercase",
    rename_all_fields = "PascalCase"
)]
enum Request {
    Get,
    Save {
        settings: Preferences,
        start_at_login: bool,
    },
    Connect,
}

impl Request {
    fn parse(line: &[u8]) -> Option<Self> {
        if line.len() > MAX_LINE {
            return None;
        }
        serde_json::from_slice(line).ok()
    }
}

#[derive(Serialize)]
#[serde(rename_all = "PascalCase")]
struct Response {
    success: bool,
    message: String,
    settings: Option<Preferences>,
    start_at_login: bool,
}

impl Response {
    fn message(result: Result<String, String>) -> Self {
        Self {
            success: result.is_ok(),
            message: result.unwrap_or_else(|message| message),
            settings: None,
            start_at_login: false,
        }
    }

    fn current(settings: Preferences, start_at_login: bool) -> Self {
        Self {
            success: true,
            message: String::new(),
            settings: Some(settings),
            start_at_login,
        }
    }
}

const SAVE_FAILED: &str = "설정을 저장하지 못했습니다.";
const STARTUP_FAILED: &str = "Windows 시작 설정을 저장하지 못했습니다.";
const RESTORE_FAILED: &str =
    "저장에 실패하고 Windows 시작 설정을 복원하지 못했습니다. 로그인 설정을 확인해 주세요.";

// Stage and sync the new file before touching HKCU. Keep the previous value
// and its registry type until the final same-directory rename succeeds.
fn save<R>(
    path: &Path,
    prefs: &Preferences,
    update_startup: impl FnOnce() -> io::Result<R>,
) -> Result<(), &'static str>
where
    R: FnOnce() -> io::Result<()>,
{
    if !prefs.valid() {
        return Err("설정 값이 허용 범위를 벗어났습니다.");
    }
    let dir = path.parent().ok_or(SAVE_FAILED)?;
    fs::create_dir_all(dir).map_err(|_| SAVE_FAILED)?;
    let tmp = dir.join(format!("settings.{}.tmp", std::process::id()));
    let mut file = fs::File::create_new(&tmp).map_err(|_| SAVE_FAILED)?;
    let stage = serde_json::to_writer_pretty(&mut file, prefs)
        .map_err(io::Error::from)
        .and_then(|_| file.flush())
        .and_then(|_| file.sync_all());
    drop(file);
    let result = stage.map_err(|_| SAVE_FAILED).and_then(|_| {
        let restore = update_startup().map_err(|_| STARTUP_FAILED)?;
        if fs::rename(&tmp, path).is_err() {
            restore().map_err(|_| RESTORE_FAILED)?;
            return Err(SAVE_FAILED);
        }
        Ok(())
    });
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    result
}

#[cfg(test)]
mod tests;
