//! The GUI thread owns display state. The network worker owns the cache and
//! transports. Only immutable results cross the boundary.
use crate::settings::Preferences;
use std::sync::{
    Arc,
    atomic::{AtomicBool, AtomicU64, Ordering},
};
use std::time::{Duration, Instant};
use surflyrics_core::{
    Line, Outcome, Track, cache::Cache, lrc::is_instrumental, next_provider, timing,
};

#[cfg(windows)]
mod native;
#[cfg(windows)]
pub use native::Runtime;

type Lines = Arc<[Line]>;
type Lookup = Result<Option<(u8, Lines)>, ()>;

fn enabled(prefs: &Preferences, track: &Track) -> u8 {
    u8::from(prefs.spotify_lyrics && track.player == "Spotify")
        | (u8::from(prefs.lrclib) << 1)
        | (u8::from(prefs.musixmatch) << 2)
}

/// An invalidation is an ordered worker message. Cache each provider separately
/// so that a recovered higher priority source can beat a cached fallback.
fn lookup(
    cache: &mut Cache<Lines>,
    track: &Track,
    mask: u8,
    now_ms: u64,
    cancelled: impl Fn() -> bool,
    mut fetch: impl FnMut(u8) -> Outcome,
) -> Lookup {
    let mut transient = false;
    let mut previous = -1;
    while let Some(provider) = next_provider(mask, previous) {
        if cancelled() {
            return Err(());
        }
        previous = provider.into();
        if let Some(hit) = cache.get(provider, track, now_ms) {
            if let Some(lines) = hit {
                return Ok(Some((provider, lines)));
            }
            continue;
        }
        let response = fetch(provider);
        if cancelled() {
            return Err(());
        }
        match response {
            Outcome::Found(lines) => {
                let lines = Lines::from(lines);
                cache.put(provider, track, now_ms, Some(lines.clone()));
                return Ok(Some((provider, lines)));
            }
            Outcome::Transient => transient = true,
            Outcome::NotFound => cache.put(provider, track, now_ms, None),
        }
    }
    if transient { Err(()) } else { Ok(None) }
}

#[derive(Default)]
struct Permission {
    allow: AtomicBool,
    generation: AtomicU64,
}
impl Permission {
    fn set(&self, enabled: bool) {
        if self.allow.swap(enabled, Ordering::AcqRel) != enabled {
            self.generation.fetch_add(1, Ordering::AcqRel);
        }
    }
    fn current(&self) -> u64 {
        self.generation.load(Ordering::Acquire)
    }
    fn cancelled(&self, generation: u64) -> bool {
        !self.allow.load(Ordering::Acquire) || self.current() != generation
    }
}

fn position(at: Instant, sampled: Instant, playing: bool, anchor: i64, duration: i64) -> i64 {
    let elapsed = if playing {
        at.saturating_duration_since(sampled)
            .as_millis()
            .min(i64::MAX as u128) as i64
    } else {
        0
    };
    timing::progress(anchor, elapsed, duration)
}

fn display<'a>(
    lines: &'a [Line],
    pos: i64,
    offset: i64,
    playing: bool,
    duration: i64,
    fallback: &'a str,
) -> (&'a str, Option<Duration>) {
    let adjusted = pos.saturating_add(offset);
    let index = lines.partition_point(|l| l.time_ms <= adjusted);
    let text = if index == 0 {
        fallback
    } else {
        let current = &lines[index - 1].text;
        if is_instrumental(current) {
            "♫"
        } else {
            current
        }
    };
    let next = lines
        .get(index)
        .filter(|l| playing && (duration <= 0 || l.time_ms.saturating_sub(offset) <= duration))
        .map(|l| Duration::from_millis(l.time_ms.saturating_sub(adjusted).max(50) as u64));
    (text, next)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn found() -> Outcome {
        Outcome::from_lrc("[00:01]sample")
    }
    #[test]
    fn first_provider_can_recover_after_fallback() {
        let mut cache = Cache::new(2, 300_000);
        let track = Track {
            player: "Spotify".to_string(),
            ..Default::default()
        };
        let mask = enabled(&Preferences::default(), &track);
        let first = lookup(
            &mut cache,
            &track,
            mask,
            0,
            || false,
            |id| if id == 0 { Outcome::Transient } else { found() },
        );
        assert!(matches!(first, Ok(Some((1, _)))));
        let second = lookup(&mut cache, &track, mask, 1, || false, |_| found());
        assert!(matches!(second, Ok(Some((0, _)))));
        let fallback = lookup(
            &mut cache,
            &track,
            mask & !1,
            2,
            || false,
            |_| panic!("cache miss"),
        );
        assert!(matches!(fallback, Ok(Some((1, _)))));
    }
    #[test]
    fn cancellation_blocks_old_result_and_cache_write() {
        let mut cache = Cache::new(2, 300_000);
        let track = Track::default();
        let cancelled = AtomicBool::new(false);
        let r = lookup(
            &mut cache,
            &track,
            2,
            0,
            || cancelled.load(Ordering::Acquire),
            |_| {
                cancelled.store(true, Ordering::Release);
                found()
            },
        );
        assert!(r.is_err());
        assert!(cache.get(1, &track, 0).is_none());
        assert!(
            lookup(
                &mut cache,
                &track,
                6,
                0,
                || false,
                |id| if id == 1 {
                    Outcome::NotFound
                } else {
                    Outcome::Transient
                }
            )
            .is_err()
        );
        assert!(matches!(
            lookup(&mut cache, &track, 2, 0, || false, |_| panic!()),
            Ok(None)
        ));
    }
    #[test]
    fn toggling_off_revokes_in_flight_auto_connect_even_after_reenable() {
        let p = Permission::default();
        p.set(true);
        let generation = p.current();
        p.set(false);
        p.set(true);
        assert!(p.cancelled(generation));
        assert!(!p.cancelled(p.current()));
    }
    #[test]
    fn display_handles_offsets_pauses_seek_and_gaps() {
        let now = Instant::now();
        let anchor = now - Duration::from_secs(1);
        assert_eq!(position(now, anchor, true, 1200, 3000), 2200);
        assert_eq!(position(now, anchor, false, 1200, 3000), 1200);
        let lines = surflyrics_core::lrc::parse("[0:01]a\n[0:02]♫\n[0:03]b");
        assert_eq!(
            display(&lines, 500, 500, true, 3000, "title"),
            ("a", Some(Duration::from_secs(1)))
        );
        assert_eq!(display(&lines, 2500, 0, false, 3000, "title"), ("♫", None));
        assert_eq!(
            display(&lines, 3000, -200, true, 3000, "title"),
            ("♫", None)
        );
        assert_eq!(
            display(&lines, 0, -100, true, 3000, "title"),
            ("title", Some(Duration::from_millis(1100)))
        );
    }
}
