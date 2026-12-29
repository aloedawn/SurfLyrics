//! Provider semantics are shared. HTTP and credential storage stay in the clients.
use crate::{Outcome, Track, matcher};
use serde::Serialize;
use serde_json::Value;
use std::collections::BTreeMap;

pub const MAX_RESPONSE_BYTES: usize = 1_000_000;
const MIN_SCORE: f64 = 0.74;
const AMBIGUITY_MARGIN: f64 = 0.06;

pub fn exact_album(track: &Track) -> String {
    let album = track.album.trim();
    if track.player == "Apple Music" {
        for suffix in [" - Single", " - EP"] {
            if let Some(name) = album
                .strip_suffix(suffix)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                return name.into();
            }
        }
    }
    album.into()
}

#[derive(Serialize)]
pub struct Lookup {
    pub endpoint: &'static str,
    pub parameters: BTreeMap<&'static str, String>,
}

/// Exact signature, artist-constrained search, then title-only search.
/// Skip queries without their required fields rather than issuing a duplicate.
pub fn lrclib_query(track: &Track, step: u8) -> Option<Lookup> {
    let name = track.title.trim();
    let artist = track.artist.trim();
    if name.is_empty() || step > 2 || (step != 2 && artist.is_empty()) {
        return None;
    }
    let mut parameters = BTreeMap::from([("track_name", name.to_owned())]);
    if step != 2 {
        parameters.insert("artist_name", artist.to_owned());
    }
    if step == 0 {
        let album = exact_album(track);
        if track.duration_ms <= 0 || album.is_empty() {
            return None;
        }
        parameters.insert("album_name", album);
        parameters.insert(
            "duration",
            (track.duration_ms.saturating_add(500) / 1_000).to_string(),
        );
    }
    Some(Lookup {
        endpoint: if step == 0 { "get" } else { "search" },
        parameters,
    })
}

fn duration_ms(seconds: &Value) -> i64 {
    let seconds = seconds
        .as_f64()
        .or_else(|| seconds.as_str()?.parse().ok())
        .unwrap_or(0.0);
    let ms = (seconds * 1000.0).round();
    if (1.0..=86_400_000.0).contains(&ms) {
        ms as i64
    } else {
        0
    }
}

fn field(value: &Value) -> String {
    value.as_str().unwrap_or_default().to_owned()
}

pub fn decode_exact(payload: &Value) -> Outcome {
    if !payload.is_object() {
        return Outcome::Transient;
    }
    match &payload["syncedLyrics"] {
        Value::String(lrc) => Outcome::from_lrc(lrc),
        Value::Null => Outcome::NotFound,
        _ => Outcome::Transient,
    }
}

pub fn decode_search(payload: &Value, track: &Track) -> Outcome {
    let Some(rows) = payload.as_array() else {
        return Outcome::Transient;
    };
    let (candidates, texts): (Vec<_>, Vec<_>) = rows
        .iter()
        .take(200)
        .filter_map(|row| {
            let lrc = row["syncedLyrics"]
                .as_str()
                .filter(|text| !text.is_empty())?;
            let metadata = Track {
                title: field(&row["trackName"]),
                artist: field(&row["artistName"]),
                album: field(&row["albumName"]),
                duration_ms: duration_ms(&row["duration"]),
                ..Track::default()
            };
            Some((metadata, lrc))
        })
        .unzip();

    match matcher::best(track, &candidates, MIN_SCORE, AMBIGUITY_MARGIN) {
        Some(index) => Outcome::from_lrc(texts[index]),
        None => Outcome::NotFound,
    }
}

fn status(message: &Value) -> Option<i64> {
    let value = &message["header"]["status_code"];
    value.as_i64().or_else(|| value.as_str()?.parse().ok())
}

pub fn musixmatch_token(payload: &Value) -> Option<&str> {
    let message = &payload["message"];
    if status(message).is_some_and(|s| s != 200) {
        return None;
    }
    message["body"]["user_token"]
        .as_str()
        .filter(|s| !s.trim().is_empty())
}

/// The status may be nested even on HTTP 200. Inspect it before handling empty
/// array bodies, which Musixmatch also uses to represent an authorization error.
pub fn decode_musixmatch(payload: &Value, track: &Track) -> (bool, Outcome) {
    let outer = &payload["message"];
    let calls = &outer["body"]["macro_calls"];
    let matched = &calls["matcher.track.get"]["message"];
    let subtitles = &calls["track.subtitles.get"]["message"];
    let statuses = [status(outer), status(matched), status(subtitles)];
    if statuses.contains(&Some(401)) {
        return (true, Outcome::Transient);
    }
    if statuses.iter().flatten().any(|&s| s != 200 && s != 404) {
        return (false, Outcome::Transient);
    }
    if statuses.contains(&Some(404)) {
        return (false, Outcome::NotFound);
    }
    if !calls.is_object() {
        return (false, Outcome::Transient);
    }
    let candidate = &matched["body"]["track"];
    if !candidate.is_object() {
        return (false, Outcome::NotFound);
    }

    // The same Spotify recording can have different localized display names.
    let expected_id = track
        .spotify_id
        .as_deref()
        .filter(|s| !s.is_empty() && track.player == "Spotify");
    let matched_id = candidate["track_spotify_id"]
        .as_str()
        .filter(|s| !s.is_empty());
    let verified = if let (Some(expected), Some(actual)) = (expected_id, matched_id) {
        expected == actual
    } else {
        let metadata = Track {
            title: field(&candidate["track_name"]),
            artist: field(&candidate["artist_name"]),
            album: field(&candidate["album_name"]),
            duration_ms: duration_ms(&candidate["track_length"]),
            ..Track::default()
        };
        matcher::score(track, &metadata).is_some_and(|score| score >= MIN_SCORE)
    };
    if !verified {
        return (false, Outcome::NotFound);
    }
    let subtitle = &subtitles["body"]["subtitle_list"][0]["subtitle"]["subtitle_body"];
    (
        false,
        subtitle
            .as_str()
            .map_or(Outcome::NotFound, Outcome::from_lrc),
    )
}

#[cfg(target_os = "macos")]
mod ffi {
    use super::*;
    use crate::SLBuffer;
    use crate::ffi::{Receiver, emit};
    use serde::de::DeserializeOwned;
    use std::ffi::c_void;

    // The Swift caller lends immutable Data storage for the duration of this call.
    unsafe fn decode<T: DeserializeOwned>(ptr: *const u8, len: usize) -> Option<T> {
        if ptr.is_null() || len == 0 || len > MAX_RESPONSE_BYTES {
            return None;
        }
        serde_json::from_slice(unsafe { std::slice::from_raw_parts(ptr, len) }).ok()
    }

    #[unsafe(no_mangle)]
    unsafe extern "C" fn sl_lrclib_query(step: u8, track: *const u8, len: usize) -> SLBuffer {
        let track = unsafe { decode::<Track>(track, len) };
        if step == 3 {
            return SLBuffer::json(&track.as_ref().map(exact_album));
        }
        SLBuffer::json(&track.as_ref().and_then(|value| lrclib_query(value, step)))
    }

    #[unsafe(no_mangle)]
    unsafe extern "C" fn sl_musixmatch_token(bytes: *const u8, len: usize) -> SLBuffer {
        let payload = unsafe { decode::<Value>(bytes, len) }.unwrap_or(Value::Null);
        SLBuffer::json(&musixmatch_token(&payload))
    }

    #[unsafe(no_mangle)]
    unsafe extern "C" fn sl_provider_decode(
        source: u8,
        bytes: *const u8,
        len: usize,
        track: *const u8,
        track_len: usize,
        refresh: *mut bool,
        context: *mut c_void,
        callback: Option<Receiver>,
    ) -> i32 {
        let payload = unsafe { decode::<Value>(bytes, len) }.unwrap_or(Value::Null);
        let expected = if source == 0 {
            None
        } else {
            unsafe { decode::<Track>(track, track_len) }
        };
        let (retry, outcome) = match (source, expected) {
            (0, _) => (false, decode_exact(&payload)),
            (1, Some(t)) => (false, decode_search(&payload, &t)),
            (2, Some(t)) => decode_musixmatch(&payload, &t),
            _ => (false, Outcome::Transient),
        };
        if !refresh.is_null() {
            unsafe { *refresh = retry };
        }
        unsafe { emit(outcome, context, callback) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn song() -> Track {
        Track {
            player: "Apple Music".into(),
            title: "Song".into(),
            artist: "Artist".into(),
            album: " Song - EP ".into(),
            duration_ms: 180_500,
            ..Track::default()
        }
    }

    #[test]
    fn exact_query_uses_common_rounding_and_apple_album_rules() {
        let mut track = song();
        let exact = lrclib_query(&track, 0).unwrap();
        assert_eq!(exact.parameters["duration"], "181");
        assert_eq!(exact.parameters["album_name"], "Song");
        track.player = "Spotify".into();
        assert_eq!(exact_album(&track), "Song - EP");
        track.artist.clear();
        assert!(lrclib_query(&track, 1).is_none());
        assert_eq!(lrclib_query(&track, 2).unwrap().parameters.len(), 1);
    }

    #[test]
    fn search_rejects_ambiguity_and_retains_instrumental_gaps() {
        let mut track = song();
        track.album.clear();
        let mut rows = json!([{
            "trackName":"Song", "artistName":"Artist", "albumName":"One",
            "syncedLyrics":"[00:01]fixture\n[00:02]", "duration":"NaN"
        }]);
        let Outcome::Found(lines) = decode_search(&rows, &track) else {
            panic!("missing lyrics")
        };
        assert_eq!(lines.len(), 2);
        assert!(lines[1].text.is_empty());
        let mut second = rows[0].clone();
        second["albumName"] = json!("Two");
        rows.as_array_mut().unwrap().push(second);
        assert!(matches!(decode_search(&rows, &track), Outcome::NotFound));
        assert!(matches!(
            decode_exact(&json!({"syncedLyrics":"[00:01]♪"})),
            Outcome::NotFound
        ));
        assert!(matches!(
            decode_search(&Value::Null, &track),
            Outcome::Transient
        ));
    }

    #[test]
    fn nested_status_is_checked_even_when_body_is_an_array() {
        let mut payload = json!({"message":{"body":{"macro_calls":{
            "matcher.track.get":{"message":{"header":{"status_code":"401"},"body":[]}}
        }}}});
        assert!(matches!(
            decode_musixmatch(&payload, &song()),
            (true, Outcome::Transient)
        ));
        payload["message"]["body"]["macro_calls"]["matcher.track.get"]["message"]["header"]["status_code"] =
            json!(404);
        assert!(matches!(
            decode_musixmatch(&payload, &song()),
            (false, Outcome::NotFound)
        ));
        assert!(
            musixmatch_token(
                &json!({"message":{"header":{"status_code":401},"body":{"user_token":"fixture"}}})
            )
            .is_none()
        );
    }

    #[test]
    fn require_correct_recording_id_and_check_metadata_if_id_unavailable() {
        let mut track = song();
        track.player = "Spotify".into();
        track.spotify_id = Some("fixture-id".into());
        let data = json!({"message":{"body":{"macro_calls":{
            "matcher.track.get":{"message":{"body":{"track":{"track_spotify_id":"fixture-id","track_name":"다른 표기"}}}},
            "track.subtitles.get":{"message":{"body":{"subtitle_list":[{"subtitle":{"subtitle_body":"[00:01]fixture"}}]}}}
        }}}});
        assert!(matches!(
            decode_musixmatch(&data, &track),
            (false, Outcome::Found(_))
        ));
        track.spotify_id = Some("other-id".into());
        assert!(matches!(
            decode_musixmatch(&data, &track),
            (false, Outcome::NotFound)
        ));
        track.spotify_id = None;
        assert!(matches!(
            decode_musixmatch(&data, &track),
            (false, Outcome::NotFound)
        ));
    }
}
