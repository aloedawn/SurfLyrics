//! SMTC reports timestamps in 100 ns units, with a 1601 epoch for DateTime.
const TICKS_PER_MS: i64 = 10_000;
const UNIX_EPOCH_MS: i64 = 11_644_473_600_000;
const YEAR_2000_MS: i64 = 946_684_800_000;
const DAY_MS: i64 = 86_400_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Timing {
    pub duration: i64,
    pub position: i64,
    pub playing: bool,
}

impl Timing {
    pub(super) fn from_ticks(
        start: i64,
        end: i64,
        position: i64,
        updated: i64,
        playing: bool,
        now_unix_ms: i64,
    ) -> Self {
        let duration = end.saturating_sub(start).max(0) / TICKS_PER_MS;
        let position = position.saturating_sub(start).max(0) / TICKS_PER_MS;
        let updated_ms = updated / TICKS_PER_MS - UNIX_EPOCH_MS;
        // Some players return a default timestamp or a future time after wake.
        let elapsed = if playing && (YEAR_2000_MS..=now_unix_ms).contains(&updated_ms) {
            (now_unix_ms - updated_ms).min(DAY_MS)
        } else {
            0
        };
        let maximum = if duration > 0 { duration } else { DAY_MS };
        Self {
            duration,
            position: (position + elapsed).min(maximum),
            playing,
        }
    }

    pub(super) fn continuous(self, previous: Self, expected: i64) -> bool {
        self.playing
            && previous.playing
            && self.duration == previous.duration
            && self.position.abs_diff(expected) <= 1_000
            && !(expected.saturating_sub(previous.position) >= 1_100
                && self.position <= previous.position)
            && (self.duration == 0 || self.position < self.duration - 1_500)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn timeline_uses_start_time_and_only_extrapolates_valid_playing_samples() {
        let now = 1_800_000_000_000;
        let sample = |updated, playing| {
            Timing::from_ticks(10_000_000, 101_000_000, 30_000_000, updated, playing, now)
        };
        let update = |delay: i64| (UNIX_EPOCH_MS + now - delay) * TICKS_PER_MS;
        assert_eq!(sample(update(500), true).position, 2500);
        assert_eq!(sample(update(500), false).position, 2000);
        assert_eq!(sample(0, true).position, 2000);
        assert_eq!(sample(update(-50), true).position, 2000);
        assert_eq!(sample(update(100_000), true).position, 9100);
        assert_eq!(
            Timing::from_ticks(0, 0, i64::MAX, 0, true, now).position,
            DAY_MS
        );
    }

    #[test]
    fn position_only_requires_uninterrupted_progress_away_from_end() {
        let before = Timing {
            position: 2000,
            duration: 10_000,
            playing: true,
        };
        let current = Timing {
            position: 4000,
            ..before
        };
        assert!(current.continuous(before, 4000));
        assert!(!current.continuous(before, 100));
        assert!(!before.continuous(before, 4000));
        assert!(
            !Timing {
                playing: false,
                ..current
            }
            .continuous(before, 4000)
        );
        assert!(
            !Timing {
                duration: 9000,
                ..current
            }
            .continuous(before, 4000)
        );
        assert!(
            !Timing {
                position: 8500,
                ..current
            }
            .continuous(before, 8500)
        );
    }
}
