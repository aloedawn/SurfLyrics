//! One wake-up per batch. SMTC may emit a burst of timeline, playback and
//! metadata changes while a previous async operation is still running.
use std::sync::{Condvar, Mutex};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Probe {
    Position(i64),
    State,
    Full,
}

impl Probe {
    fn merge(self, newer: Self) -> Self {
        match (self, newer) {
            (Self::Full, _) | (_, Self::Full) => Self::Full,
            (Self::State, _) | (_, Self::State) => Self::State,
            _ => newer,
        }
    }
}

#[derive(Default)]
struct Pending {
    probe: Option<Probe>,
    toggle: bool,
    stopping: bool,
}

#[derive(Default)]
pub(super) struct Requests {
    pending: Mutex<Pending>,
    ready: Condvar,
}

impl Requests {
    pub(super) fn submit(&self, probe: Probe, toggle: bool) {
        let mut p = self.pending.lock().unwrap();
        if p.stopping {
            return;
        }
        p.probe = Some(p.probe.map_or(probe, |old| old.merge(probe)));
        p.toggle ^= toggle;
        self.ready.notify_one();
    }

    pub(super) fn next(&self) -> Option<(Probe, bool)> {
        let mut p = self
            .ready
            .wait_while(self.pending.lock().unwrap(), |p| {
                !p.stopping && p.probe.is_none()
            })
            .unwrap();
        if p.stopping {
            return None;
        }
        Some((p.probe.take()?, std::mem::take(&mut p.toggle)))
    }

    pub(super) fn superseded(&self) -> bool {
        let p = self.pending.lock().unwrap();
        p.stopping || p.probe == Some(Probe::Full)
    }

    pub(super) fn stop(&self) {
        self.pending.lock().unwrap().stopping = true;
        self.ready.notify_one();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strongest_request_wins_and_late_metadata_invalidates_previous_response() {
        let queue = Requests::default();
        queue.submit(Probe::Position(1000), false);
        queue.submit(Probe::Position(1100), false);
        assert_eq!(queue.next(), Some((Probe::Position(1100), false)));
        queue.submit(Probe::State, false);
        assert!(!queue.superseded());
        queue.submit(Probe::Full, false);
        queue.submit(Probe::State, true);
        queue.submit(Probe::Position(1200), false);
        assert!(queue.superseded());
        assert_eq!(queue.next(), Some((Probe::Full, true)));
        assert!(!queue.superseded());
        queue.stop();
        queue.submit(Probe::Full, false);
        assert!(queue.superseded());
        assert_eq!(queue.next(), None);
    }

    #[test]
    fn cancelling_one_probe_does_not_latch_a_busy_flag() {
        let queue = Requests::default();
        queue.submit(Probe::Full, false);
        let _cancelled = queue.next();
        queue.submit(Probe::State, true);
        queue.submit(Probe::State, true);
        assert_eq!(queue.next(), Some((Probe::State, false)));
    }
}
