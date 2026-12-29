use super::requests::{Probe, Requests};
use super::timeline::Timing;
use super::{Inventory, player};
use std::sync::{Arc, mpsc};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use surflyrics_core::Track;
use windows::{
    Foundation::TypedEventHandler,
    Media::Control::{
        GlobalSystemMediaTransportControlsSession as Session,
        GlobalSystemMediaTransportControlsSessionManager as Manager,
        GlobalSystemMediaTransportControlsSessionPlaybackStatus as Status,
    },
    Win32::{
        Foundation::{E_ABORT, ERROR_NOT_READY},
        System::WinRT::{RO_INIT_MULTITHREADED, RoInitialize, RoUninitialize},
    },
    core::{Result as WinResult, RuntimeType},
};
use windows_future::IAsyncOperation;

#[derive(Clone, Debug)]
pub struct Snapshot {
    pub track: Track,
    pub position_ms: i64,
    pub playing: bool,
    pub sampled: Instant,
}

pub struct Media {
    queue: Arc<Requests>,
    inventory: Arc<Inventory>,
}

impl Media {
    pub fn start(
        report: impl Fn(Result<Option<Snapshot>, String>) + Send + Sync + 'static,
    ) -> Self {
        let queue = Arc::new(Requests::default());
        let worker_queue = queue.clone();
        let inventory = Arc::new(Inventory::default());
        let worker_inventory = inventory.clone();
        let report = Arc::new(report);
        let notify = report.clone();
        if thread::Builder::new()
            .name("media-sessions".into())
            .spawn(move || {
                // Dropping the reader first unregisters listeners before the
                // apartment is uninitialized, even after a failed probe.
                let mut apartment = None;
                let mut reader = None;
                while let Some((probe, toggle)) = worker_queue.next() {
                    let result = (|| -> WinResult<_> {
                        if apartment.is_none() {
                            apartment = Some(Apartment::open()?);
                        }
                        if reader.is_none() {
                            reader = Some(Reader::open(&worker_queue)?);
                        }
                        let reader = reader.as_mut().unwrap();
                        if toggle && let Some(active) = &reader.active {
                            let _ = active
                                .session
                                .TryTogglePlayPauseAsync()
                                .and_then(|op| wait(op, 3));
                        }
                        reader.read(probe, &worker_queue, &worker_inventory)
                    })();
                    if result
                        .as_ref()
                        .is_err_and(|e| e.code() != ERROR_NOT_READY.to_hresult())
                    {
                        // The next request will reacquire the manager and
                        // events after disconnects, timeouts or cancellations.
                        reader = None;
                    }
                    if !worker_queue.superseded() {
                        notify(result.map_err(|_| "미디어 세션을 다시 확인합니다.".to_owned()));
                    }
                }
            })
            .is_err()
        {
            report(Err("미디어 감시를 시작하지 못했습니다.".to_owned()));
        }
        Self { queue, inventory }
    }

    /// Last successful enumeration. A failed probe is not a session-loss event.
    pub fn supported_count(&self) -> usize {
        self.inventory.supported_count()
    }

    pub fn has_spotify(&self) -> bool {
        self.inventory.has_spotify()
    }

    pub fn refresh(&self, full: bool, expected_ms: Option<i64>) {
        let mode = if full {
            Probe::Full
        } else {
            expected_ms.map_or(Probe::State, Probe::Position)
        };
        self.queue.submit(mode, false);
    }

    pub fn toggle(&self) {
        self.queue.submit(Probe::State, true);
    }
}

impl Drop for Media {
    fn drop(&mut self) {
        // Shutdown never waits for a hung player on the GUI thread.
        self.queue.stop();
    }
}

struct Apartment;

impl Apartment {
    fn open() -> WinResult<Self> {
        // SAFETY: this is a newly spawned thread and the guard is thread-local.
        unsafe { RoInitialize(RO_INIT_MULTITHREADED)? };
        Ok(Self)
    }
}

impl Drop for Apartment {
    fn drop(&mut self) {
        // SAFETY: one matching uninitialize for a successful RoInitialize.
        unsafe { RoUninitialize() };
    }
}

fn wait<T: RuntimeType + Send + 'static>(op: IAsyncOperation<T>, seconds: u64) -> WinResult<T> {
    let (tx, rx) = mpsc::sync_channel(1);
    op.when(move |result| {
        let _ = tx.try_send(result);
    })?;
    match rx.recv_timeout(Duration::from_secs(seconds)) {
        Ok(result) => result,
        Err(_) => {
            let _ = op.Cancel();
            Err(E_ABORT.into())
        }
    }
}

fn handler<S: RuntimeType, A: RuntimeType>(
    queue: &Arc<Requests>,
    probe: Probe,
) -> TypedEventHandler<S, A> {
    let queue = queue.clone();
    TypedEventHandler::new(move |_, _| {
        queue.submit(probe, false);
        Ok(())
    })
}

struct Reader {
    manager: Manager,
    sessions_changed: i64,
    current_changed: Option<i64>,
    active: Option<Active>,
}

impl Drop for Reader {
    fn drop(&mut self) {
        let _ = self.manager.RemoveSessionsChanged(self.sessions_changed);
        if let Some(token) = self.current_changed {
            let _ = self.manager.RemoveCurrentSessionChanged(token);
        }
    }
}

impl Reader {
    fn open(queue: &Arc<Requests>) -> WinResult<Self> {
        let manager = wait(Manager::RequestAsync()?, 5)?;
        let mut reader = Self {
            sessions_changed: manager.SessionsChanged(&handler(queue, Probe::Full))?,
            current_changed: None,
            manager,
            active: None,
        };
        reader.current_changed = Some(
            reader
                .manager
                .CurrentSessionChanged(&handler(queue, Probe::Full))?,
        );
        Ok(reader)
    }

    fn read(
        &mut self,
        probe: Probe,
        queue: &Arc<Requests>,
        inventory: &Inventory,
    ) -> WinResult<Option<Snapshot>> {
        if let Probe::Position(expected) = probe
            && let Some(active) = self.active.as_mut()
            && let Some(before) = &mut active.cached
            && let Ok(timing) = timing(&active.session)
            && timing.continuous(before.timing, expected)
        {
            return Ok(Some(before.update(timing)));
        }

        let Some((session, player)) = select(&self.manager, inventory)? else {
            self.active = None;
            return Ok(None);
        };
        if self.active.as_ref().is_none_or(|a| a.session != session) {
            self.active = Some(Active::open(session, queue)?);
        }
        let active = self.active.as_mut().unwrap();
        if probe == Probe::State
            && let Some(before) = &mut active.cached
        {
            let now = timing(&active.session)?;
            // A rewind can be a new song with the same duration. A metadata
            // event can also still be in transit at this point.
            if before.timing.duration == now.duration
                && now.position + 1000 >= before.timing.position
            {
                return Ok(Some(before.update(now)));
            }
        }

        let info = wait(active.session.TryGetMediaPropertiesAsync()?, 3)?;
        let title = info.Title()?.to_string_lossy().trim().to_owned();
        if title.is_empty() {
            // A session with incomplete metadata is not an empty session list.
            // Let the caller schedule a retry in case no subsequent event fires.
            active.cached = None;
            return Err(ERROR_NOT_READY.into());
        }
        let artist = info.Artist()?.to_string_lossy().trim().to_owned();
        let album = info.AlbumTitle()?.to_string_lossy().trim().to_owned();
        let now = timing(&active.session)?;
        let track = Track {
            player: player.into(),
            title,
            artist,
            album,
            duration_ms: now.duration,
            spotify_id: None,
        };
        let cache = active.cached.insert(CachedTrack { track, timing: now });
        Ok(Some(cache.update(now)))
    }
}

struct Active {
    session: Session,
    metadata: i64,
    playback: Option<i64>,
    timeline: Option<i64>,
    cached: Option<CachedTrack>,
}

impl Drop for Active {
    fn drop(&mut self) {
        let _ = self.session.RemoveMediaPropertiesChanged(self.metadata);
        if let Some(token) = self.playback {
            let _ = self.session.RemovePlaybackInfoChanged(token);
        }
        if let Some(token) = self.timeline {
            let _ = self.session.RemoveTimelinePropertiesChanged(token);
        }
    }
}

impl Active {
    fn open(session: Session, queue: &Arc<Requests>) -> WinResult<Self> {
        let mut active = Self {
            metadata: session.MediaPropertiesChanged(&handler(queue, Probe::Full))?,
            session,
            playback: None,
            timeline: None,
            cached: None,
        };
        active.playback = Some(
            active
                .session
                .PlaybackInfoChanged(&handler(queue, Probe::State))?,
        );
        active.timeline = Some(
            active
                .session
                .TimelinePropertiesChanged(&handler(queue, Probe::State))?,
        );
        Ok(active)
    }
}

struct CachedTrack {
    track: Track,
    timing: Timing,
}

impl CachedTrack {
    fn update(&mut self, timing: Timing) -> Snapshot {
        self.timing = timing;
        Snapshot {
            track: self.track.clone(),
            position_ms: timing.position,
            playing: timing.playing,
            sampled: Instant::now(),
        }
    }
}

fn select(manager: &Manager, inventory: &Inventory) -> WinResult<Option<(Session, &'static str)>> {
    let current = manager
        .GetCurrentSession()
        .and_then(|s| s.SourceAppUserModelId())
        .ok();
    let sessions = manager.GetSessions()?;
    let mut best = None;
    let mut rank = None;
    let mut supported = 0;
    let mut has_spotify = false;
    for i in 0..sessions.Size()? {
        let session = sessions.GetAt(i)?;
        let id = session.SourceAppUserModelId()?;
        let Some(player) = player(&id.to_string_lossy()) else {
            continue;
        };
        supported += 1;
        has_spotify |= player == "Spotify";
        let playing = session.GetPlaybackInfo()?.PlaybackStatus()? == Status::Playing;
        // Prefer a playing app, then the system-selected app, then list order.
        let priority = (playing, Some(&id) == current.as_ref());
        if Some(priority) > rank {
            rank = Some(priority);
            best = Some((session, player));
        }
    }
    inventory.update(supported, has_spotify);
    Ok(best)
}

fn timing(session: &Session) -> WinResult<Timing> {
    let playing = session.GetPlaybackInfo()?.PlaybackStatus()? == Status::Playing;
    let timeline = session.GetTimelineProperties()?;
    Ok(Timing::from_ticks(
        timeline.StartTime()?.Duration,
        timeline.EndTime()?.Duration,
        timeline.Position()?.Duration,
        timeline.LastUpdatedTime()?.UniversalTime,
        playing,
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as i64,
    ))
}
