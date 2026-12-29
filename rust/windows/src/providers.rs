//! HTTPS adapters used only on the lyric worker. Tokens, connection pooling and
//! rate limits survive a track change, independently of the result cache.
use serde_json::Value;
use std::time::{Duration, Instant, SystemTime};
use surflyrics_core::{Outcome, Track, providers::*};
use ureq::tls::{RootCerts, TlsConfig, TlsProvider};

const GET: &str = "https://lrclib.net/api/get";
const SEARCH: &str = "https://lrclib.net/api/search";
const TOKEN: &str = "https://apic-desktop.musixmatch.com/ws/1.1/token.get";
const SUBTITLES: &str = "https://apic-desktop.musixmatch.com/ws/1.1/macro.subtitles.get";
const APP_ID: (&str, &str) = ("app_id", "web-desktop-app-v1.0");
const MIN_INTERVAL: Duration = Duration::from_millis(250);

// Do not propagate HTTP library errors. Their URLs can include a user token.
enum Failure {
    Unavailable,
    Missing,
    Unauthorized,
    Backoff(Duration),
}

fn retry_after(header: Option<&str>) -> Duration {
    let delay = header.and_then(|value| {
        value
            .trim()
            .parse::<u64>()
            .ok()
            .map(Duration::from_secs)
            .or_else(|| {
                let date = httpdate::parse_http_date(value).ok()?;
                Some(date.duration_since(SystemTime::now()).unwrap_or_default())
            })
    });
    delay
        .unwrap_or(Duration::from_secs(60))
        .max(Duration::from_secs(1))
}

trait Http: Send {
    fn get(
        &mut self,
        url: &str,
        params: &[(&str, &str)],
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Value, Failure>;
}

impl Http for ureq::Agent {
    fn get(
        &mut self,
        url: &str,
        params: &[(&str, &str)],
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Value, Failure> {
        let user_agent = match url {
            TOKEN | SUBTITLES => "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36",
            _ => concat!(
                "SurfLyrics/",
                env!("CARGO_PKG_VERSION"),
                " (https://github.com/aloedawn/SurfLyrics)"
            ),
        };
        let mut request = ureq::Agent::get(self, url).header("User-Agent", user_agent);
        for (key, value) in params {
            request = request.query(key, value);
        }
        if cancelled() {
            return Err(Failure::Unavailable);
        }
        let mut response = request.call().map_err(|_| Failure::Unavailable)?;
        match response.status().as_u16() {
            200 => {}
            401 => return Err(Failure::Unauthorized),
            404 => return Err(Failure::Missing),
            429 => {
                return Err(Failure::Backoff(retry_after(
                    response
                        .headers()
                        .get("Retry-After")
                        .and_then(|v| v.to_str().ok()),
                )));
            }
            _ => return Err(Failure::Unavailable),
        }
        if cancelled() {
            return Err(Failure::Unavailable);
        }
        let bytes = response
            .body_mut()
            .with_config()
            .limit(MAX_RESPONSE_BYTES as u64)
            .read_to_vec()
            .map_err(|_| Failure::Unavailable)?;
        if cancelled() {
            return Err(Failure::Unavailable);
        }
        serde_json::from_slice(&bytes).map_err(|_| Failure::Unavailable)
    }
}

pub struct Providers {
    http: Box<dyn Http>,
    next_lrclib: Option<Instant>,
    cooldown: [Option<Instant>; 2],
    token: Option<(String, Instant)>,
}

impl Default for Providers {
    fn default() -> Self {
        Self::new()
    }
}

impl Providers {
    pub fn new() -> Self {
        let agent = ureq::Agent::config_builder()
            .tls_config(
                TlsConfig::builder()
                    .provider(TlsProvider::NativeTls)
                    .root_certs(RootCerts::PlatformVerifier)
                    .build(),
            )
            .https_only(true)
            .max_redirects(0)
            .max_idle_connections(2)
            .max_idle_connections_per_host(1)
            .timeout_global(Some(Duration::from_secs(10)))
            .http_status_as_error(false)
            .build()
            .new_agent();
        Self {
            http: Box::new(agent),
            next_lrclib: None,
            cooldown: [None; 2],
            token: None,
        }
    }

    pub fn fetch(&mut self, provider: u8, track: &Track, cancelled: &dyn Fn() -> bool) -> Outcome {
        if cancelled() {
            return Outcome::Transient;
        }
        if !matches!(provider, 1 | 2) {
            return Outcome::NotFound;
        }
        let index = usize::from(provider - 1);
        if self.cooldown[index].is_some_and(|until| Instant::now() < until) {
            return Outcome::Transient;
        }
        let result = if provider == 1 {
            self.lrclib(track, cancelled)
        } else {
            self.musixmatch(track, cancelled)
        };
        match result {
            Err(Failure::Backoff(delay)) => {
                let now = Instant::now();
                self.cooldown[index] = Some(
                    now.checked_add(delay)
                        .unwrap_or(now + Duration::from_secs(60)),
                );
                Outcome::Transient
            }
            _ if cancelled() => Outcome::Transient,
            Ok(outcome) => outcome,
            Err(Failure::Missing) => Outcome::NotFound,
            Err(_) => Outcome::Transient,
        }
    }

    fn lrclib(&mut self, track: &Track, cancelled: &dyn Fn() -> bool) -> Result<Outcome, Failure> {
        for step in 0..3 {
            let Some(query) = lrclib_query(track, step) else {
                continue;
            };
            if let Some(deadline) = self.next_lrclib {
                while Instant::now() < deadline {
                    if cancelled() {
                        return Err(Failure::Unavailable);
                    }
                    std::thread::sleep(
                        deadline
                            .saturating_duration_since(Instant::now())
                            .min(Duration::from_millis(25)),
                    );
                }
            }
            if cancelled() {
                return Err(Failure::Unavailable);
            }
            let params: Vec<_> = query
                .parameters
                .iter()
                .map(|(&key, value)| (key, value.as_str()))
                .collect();
            let exact = query.endpoint == "get";
            self.next_lrclib = Some(Instant::now() + MIN_INTERVAL);
            let response = self
                .http
                .get(if exact { GET } else { SEARCH }, &params, cancelled);
            let outcome = match response {
                Err(Failure::Missing) => continue,
                Err(other) => return Err(other),
                Ok(data) if exact => decode_exact(&data),
                Ok(data) => decode_search(&data, track),
            };
            if outcome != Outcome::NotFound {
                return Ok(outcome);
            }
        }
        Ok(Outcome::NotFound)
    }

    fn musixmatch(
        &mut self,
        track: &Track,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Outcome, Failure> {
        for _ in 0..2 {
            if cancelled() {
                return Err(Failure::Unavailable);
            }
            if self
                .token
                .as_ref()
                .is_none_or(|(_, expires)| Instant::now() >= *expires)
            {
                // A token endpoint failure never says anything about the track.
                let response = self
                    .http
                    .get(TOKEN, &[APP_ID], cancelled)
                    .map_err(|failure| match failure {
                        Failure::Missing => Failure::Unavailable,
                        other => other,
                    })?;
                let token = musixmatch_token(&response).ok_or(Failure::Unavailable)?;
                self.token = Some((token.to_owned(), Instant::now() + Duration::from_secs(3600)));
            }
            if cancelled() {
                return Err(Failure::Unavailable);
            }
            let token = &self.token.as_ref().ok_or(Failure::Unavailable)?.0;
            let duration = (track.duration_ms / 1000).to_string();
            let mut params = vec![
                APP_ID,
                ("format", "json"),
                ("namespace", "lyrics_richsynced"),
                ("subtitle_format", "lrc"),
                ("q_track", &track.title),
                ("q_artist", &track.artist),
                ("q_album", &track.album),
                ("q_duration", &duration),
                ("usertoken", token),
            ];
            if track.player == "Spotify"
                && let Some(id) = track.spotify_id.as_deref().filter(|id| !id.is_empty())
            {
                params.push(("track_spotify_id", id));
            }
            match self.http.get(SUBTITLES, &params, cancelled) {
                Err(Failure::Unauthorized) => {}
                Err(other) => return Err(other),
                Ok(data) => {
                    let (refresh, result) = decode_musixmatch(&data, track);
                    if !refresh {
                        return Ok(result);
                    }
                }
            }
            self.token = None;
        }
        Err(Failure::Unauthorized)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::collections::VecDeque;

    struct Mock(VecDeque<(&'static str, Result<Value, Failure>)>);
    impl Http for Mock {
        fn get(
            &mut self,
            url: &str,
            params: &[(&str, &str)],
            _: &dyn Fn() -> bool,
        ) -> Result<Value, Failure> {
            let (expected, response) = self.0.pop_front().expect("unexpected request");
            assert_eq!(expected, url);
            if url == GET {
                assert!(params.contains(&("album_name", "Album")));
            }
            response
        }
    }

    fn fixture(replies: Vec<(&'static str, Result<Value, Failure>)>) -> Providers {
        Providers {
            http: Box::new(Mock(replies.into())),
            ..Providers::new()
        }
    }
    fn track() -> Track {
        Track {
            player: "Apple Music".into(),
            title: "Song".into(),
            artist: "Artist".into(),
            album: "Album - EP".into(),
            duration_ms: 180_000,
            ..Track::default()
        }
    }

    #[test]
    fn unsynced_exact_result_falls_back_to_search() {
        let mut service = fixture(vec![
            (GET, Ok(json!({"syncedLyrics":""}))),
            (
                SEARCH,
                Ok(
                    json!([{"trackName":"Song","artistName":"Artist","syncedLyrics":"[00:01]fixture"}]),
                ),
            ),
        ]);
        assert!(matches!(
            service.fetch(1, &track(), &|| false),
            Outcome::Found(_)
        ));
    }

    #[test]
    fn backoff_survives_track_changes_and_is_scoped_to_provider() {
        let mut service = fixture(vec![
            (GET, Err(Failure::Backoff(Duration::from_secs(60)))),
            (
                TOKEN,
                Ok(json!({"message":{"body":{"user_token":"fixture"}}})),
            ),
            (SUBTITLES, Err(Failure::Missing)),
        ]);
        assert_eq!(service.fetch(1, &track(), &|| false), Outcome::Transient);
        let next = Track {
            title: "Next".into(),
            ..track()
        };
        assert_eq!(service.fetch(1, &next, &|| false), Outcome::Transient);
        assert_eq!(service.fetch(2, &next, &|| false), Outcome::NotFound);
        assert_eq!(retry_after(Some("0")), Duration::from_secs(1));
        assert_eq!(retry_after(Some("invalid")), Duration::from_secs(60));
        assert_eq!(
            retry_after(Some("Thu, 01 Jan 1970 00:00:00 GMT")),
            Duration::from_secs(1)
        );
    }

    #[test]
    fn cancelled_or_repeated_token_rejection_stops() {
        let mut service = fixture(vec![
            (
                TOKEN,
                Ok(json!({"message":{"body":{"user_token":"fixture"}}})),
            ),
            (SUBTITLES, Err(Failure::Unauthorized)),
            (
                TOKEN,
                Ok(json!({"message":{"body":{"user_token":"fixture"}}})),
            ),
            (
                SUBTITLES,
                Ok(json!({"message":{"header":{"status_code":401}}})),
            ),
        ]);
        assert_eq!(service.fetch(2, &track(), &|| true), Outcome::Transient);
        assert_eq!(service.fetch(2, &track(), &|| false), Outcome::Transient);
        assert!(service.token.is_none());
    }
}
