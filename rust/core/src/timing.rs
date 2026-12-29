//! All values are in milliseconds, driven by a monotonic clock supplied by the host.
pub fn progress(anchor: i64, elapsed: i64, duration: i64) -> i64 {
    let projected = anchor.saturating_add(elapsed.max(0)).max(0);
    if duration > 0 {
        projected.min(duration)
    } else {
        projected
    }
}

fn near_end(duration: i64, position: i64) -> bool {
    duration > 0 && duration.saturating_sub(position) < 8_000
}

pub fn sync_interval_ms(
    playing: bool,
    loading: bool,
    has_lyrics: bool,
    duration: i64,
    position: i64,
) -> i64 {
    let remaining = duration.saturating_sub(position).max(0);
    if !playing {
        15_000
    } else if loading {
        5_000
    } else if has_lyrics && near_end(duration, position) {
        (remaining + 200).max(500)
    } else if has_lyrics {
        2_000
    } else if duration > 0 {
        remaining.saturating_add(500).clamp(1_000, 15_000)
    } else {
        15_000
    }
}

pub fn position_only(
    playing: bool,
    loading: bool,
    has_lyrics: bool,
    duration: i64,
    position: i64,
) -> bool {
    playing && !loading && has_lyrics && !near_end(duration, position)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn saturated_clock_and_sync() {
        assert_eq!(progress(9_000, 2_000, 10_000), 10_000);
        assert_eq!(progress(9_000, -250, 0), 9_000);
        assert_eq!(progress(100, i64::MAX, 0), i64::MAX);
        assert_eq!(sync_interval_ms(false, false, true, 10_000, 9_000), 15_000);
        assert_eq!(sync_interval_ms(true, true, false, 0, 0), 5_000);
        assert_eq!(sync_interval_ms(true, false, true, 20_000, 12_000), 2_000);
        assert_eq!(sync_interval_ms(true, false, true, 10_000, 9_500), 700);
        assert_eq!(sync_interval_ms(true, false, false, 10_000, 9_500), 1_000);
        assert!(!position_only(true, false, true, 10_000, 9_500));
    }
    #[test]
    fn source_order() {
        assert_eq!(crate::next_provider(7, -1), Some(0));
        assert_eq!(crate::next_provider(5, 0), Some(2));
        assert_eq!(crate::next_provider(0, -1), None);
        assert_eq!(crate::next_provider(7, 2), None);
    }
}
