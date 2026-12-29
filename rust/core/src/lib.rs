//! Platform-neutral lyric selection and playback policy. No device or network access.
use serde::{Deserialize, Serialize};

pub mod cache;
mod ffi;
pub mod lrc;
pub mod matcher;
pub mod providers;
pub mod spotify;
pub mod timing;
pub use ffi::SLBuffer;

#[derive(Clone, Debug, Default, Eq, PartialEq, Hash, Serialize, Deserialize)]
#[serde(default)]
pub struct Track {
    pub player: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub duration_ms: i64,
    pub spotify_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Line {
    pub time_ms: i64,
    pub text: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Outcome {
    Found(Vec<Line>),
    NotFound,
    Transient,
}

impl Outcome {
    pub fn from_lrc(text: &str) -> Self {
        let lines = lrc::parse(text);
        if lines.iter().any(|l| !lrc::is_instrumental(&l.text)) {
            Self::Found(lines)
        } else {
            Self::NotFound
        }
    }
}

/// Bit i enables provider i. Spotify (0), LRCLIB (1), Musixmatch (2).
pub fn next_provider(enabled: u8, after: i32) -> Option<u8> {
    (0_u8..3).find(|&id| i32::from(id) > after && enabled & (1 << id) != 0)
}
