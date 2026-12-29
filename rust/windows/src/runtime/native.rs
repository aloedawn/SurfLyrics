use super::*;
use crate::{
    media::{Media, Snapshot},
    providers::Providers,
    settings::SettingsHost,
    spotify::Spotify,
};
use std::{
    sync::{Mutex, mpsc},
    thread,
};

pub struct Frame {
    pub text: String,
    pub tray: String,
    pub enabled: bool,
    pub font_size: f64,
    pub fade: bool,
    pub next: Option<Duration>,
}

enum Event {
    Playback(Result<Option<Snapshot>, String>),
    Lyrics(u64, Lookup),
    Settings(Preferences),
    Connected,
}

#[derive(Clone)]
struct Updates {
    tx: mpsc::Sender<Event>,
    wake: Arc<dyn Fn() + Send + Sync>,
}
impl Updates {
    fn post(&self, event: Event) {
        if self.tx.send(event).is_ok() {
            (self.wake)();
        }
    }
}

struct Job {
    generation: u64,
    track: Track,
    mask: u8,
    invalidate: bool,
}

struct Connections {
    spotify: Spotify,
    permission: Permission,
    stopping: AtomicBool,
    active: Mutex<()>,
    updates: Updates,
}

impl Connections {
    fn configure(&self, p: &Preferences) {
        self.permission
            .set(p.spotify_lyrics && p.auto_connect_spotify);
    }
    fn connect(&self, auto: Option<u64>) -> Result<String, String> {
        let _guard = self
            .active
            .try_lock()
            .map_err(|_| "Spotify 연결 준비 중입니다.")?;
        let cancelled = || {
            self.stopping.load(Ordering::Acquire)
                || auto.is_some_and(|g| self.permission.cancelled(g))
        };
        if cancelled() {
            return Err("연결 요청을 취소했습니다.".into());
        }
        if auto.is_some() && self.spotify.ready() {
            return Ok(String::new());
        }
        let result = self.spotify.connect(&cancelled)?;
        if !cancelled() {
            self.updates.post(Event::Connected);
        }
        Ok(result)
    }
}

fn lyric_worker(
    receiver: mpsc::Receiver<Job>,
    generation: Arc<AtomicU64>,
    connections: Arc<Connections>,
) {
    let mut providers = Providers::new();
    let mut cache = Cache::new(64, 300_000);
    let start = Instant::now();
    for job in receiver {
        if job.invalidate {
            cache.invalidate(&job.track);
        }
        let cancelled = || generation.load(Ordering::Acquire) != job.generation;
        if cancelled() {
            continue;
        }
        let result = lookup(
            &mut cache,
            &job.track,
            job.mask,
            start.elapsed().as_millis() as u64,
            cancelled,
            |id| {
                if id == 0 {
                    connections.spotify.fetch(&job.track, &cancelled)
                } else {
                    providers.fetch(id, &job.track, &cancelled)
                }
            },
        );
        if !cancelled() {
            connections
                .updates
                .post(Event::Lyrics(job.generation, result));
        }
    }
}

pub struct Runtime {
    media: Media,
    settings: SettingsHost,
    prefs: Preferences,
    connections: Arc<Connections>,
    events: mpsc::Receiver<Event>,
    jobs: mpsc::Sender<Job>,
    generation: Arc<AtomicU64>,
    current: Option<Snapshot>,
    media_available: bool,
    had_spotify: bool,
    fallback: String,
    lyrics: Option<(u8, Lines)>,
    loading: bool,
    retry: Option<Instant>,
    sync: Option<Instant>,
    next_connect: Option<Instant>,
    next_line: Option<Instant>,
}

impl Runtime {
    pub fn new(wake: impl Fn() + Send + Sync + 'static) -> Result<Self, String> {
        let (tx, events) = mpsc::channel();
        let updates = Updates {
            tx,
            wake: Arc::new(wake),
        };
        let prefs = Preferences::load();
        let connections = Arc::new(Connections {
            spotify: Spotify::new(),
            permission: Permission::default(),
            stopping: AtomicBool::new(false),
            active: Mutex::new(()),
            updates: updates.clone(),
        });
        connections.configure(&prefs);
        let on_save = connections.clone();
        let manual = connections.clone();
        let settings = SettingsHost::new(
            move |p| {
                // Revoke opt-in synchronously on save, even if the UI is busy.
                on_save.configure(&p);
                on_save.updates.post(Event::Settings(p));
            },
            move || manual.connect(None),
        );
        let (jobs, rx) = mpsc::channel();
        let generation = Arc::new(AtomicU64::new(0));
        let worker_generation = generation.clone();
        let worker_connections = connections.clone();
        thread::Builder::new()
            .name("lyrics".into())
            .spawn(move || lyric_worker(rx, worker_generation, worker_connections))
            .map_err(|error| format!("가사 처리 스레드를 시작하지 못했습니다. {error}"))?;
        let media = Media::start(move |snapshot| updates.post(Event::Playback(snapshot)));
        media.refresh(true, None);
        Ok(Self {
            media,
            settings,
            prefs,
            connections,
            events,
            jobs,
            generation,
            current: None,
            media_available: false,
            had_spotify: false,
            fallback: String::new(),
            lyrics: None,
            loading: false,
            retry: None,
            sync: None,
            next_connect: None,
            next_line: None,
        })
    }
    pub fn resume(&self) {
        self.media.refresh(true, None);
    }
    pub fn toggle(&self) {
        self.media.toggle();
    }
    pub fn open_settings(&mut self) -> Result<(), String> {
        self.settings.open()
    }
    pub fn reload(&mut self) {
        self.request_lyrics(true);
        self.schedule_sync(Instant::now());
    }

    fn request_lyrics(&mut self, invalidate: bool) {
        let generation = self
            .generation
            .fetch_add(1, Ordering::AcqRel)
            .wrapping_add(1);
        self.lyrics = None;
        self.retry = None;
        self.loading = false;
        self.next_line = None;
        if let Some(s) = &self.current {
            let mask = enabled(&self.prefs, &s.track);
            self.loading = self
                .jobs
                .send(Job {
                    generation,
                    track: s.track.clone(),
                    mask,
                    invalidate,
                })
                .is_ok();
        }
    }

    fn playback(&mut self, result: Result<Option<Snapshot>, String>, now: Instant) {
        self.media_available = result.is_ok();
        let next = result.unwrap_or_default();
        if self.had_spotify && !self.media.has_spotify() {
            self.connections.spotify.invalidate();
        }
        self.had_spotify = self.media.has_spotify();
        let changed = self.current.as_ref().map(|s| &s.track) != next.as_ref().map(|s| &s.track);
        self.current = next;
        if changed {
            self.fallback = self.current.as_ref().map_or_else(String::new, |s| {
                format!("♫ {} — {}", s.track.title, s.track.artist)
            });
            self.request_lyrics(false);
        }
        if self.current.is_none() {
            self.sync = (!self.media_available).then_some(now + Duration::from_secs(15));
        } else {
            self.try_auto_connect(now);
            self.schedule_sync(now);
        }
    }

    fn try_auto_connect(&mut self, now: Instant) {
        if self
            .current
            .as_ref()
            .is_none_or(|s| s.track.player != "Spotify")
            || !self.prefs.auto_connect_spotify
            || !self.prefs.spotify_lyrics
            || self.next_connect.is_some_and(|date| date > now)
        {
            return;
        }
        self.next_connect = Some(now + Duration::from_secs(120));
        let connection = self.connections.clone();
        let generation = connection.permission.current();
        let _ = thread::Builder::new()
            .name("spotify-connect".into())
            .spawn(move || {
                let _ = connection.connect(Some(generation));
            });
    }

    fn schedule_sync(&mut self, now: Instant) {
        if let Some(s) = &self.current {
            let interval = timing::sync_interval_ms(
                s.playing,
                self.loading,
                self.lyrics.is_some(),
                s.track.duration_ms,
                current_position(s, now),
            );
            self.sync = Some(now + Duration::from_millis(interval as u64));
        }
    }

    fn receive(&mut self, event: Event, now: Instant) {
        match event {
            Event::Playback(result) => self.playback(result, now),
            Event::Lyrics(id, res) if id == self.generation.load(Ordering::Acquire) => {
                self.loading = false;
                self.retry = res.is_err().then_some(now + Duration::from_secs(30));
                self.lyrics = res.unwrap_or_default();
                let earlier = self.sync;
                self.schedule_sync(now);
                if self.lyrics.is_some() && earlier < self.sync && earlier.is_some() {
                    self.sync = earlier;
                }
            }
            Event::Lyrics(..) => (),
            Event::Settings(updated) => {
                let reload = self
                    .current
                    .as_ref()
                    .is_some_and(|s| enabled(&self.prefs, &s.track) != enabled(&updated, &s.track));
                self.prefs = updated;
                if reload {
                    self.reload();
                }
                self.try_auto_connect(now);
            }
            Event::Connected => {
                if self
                    .current
                    .as_ref()
                    .is_some_and(|s| s.track.player == "Spotify")
                {
                    self.reload();
                    self.resume();
                }
            }
        }
    }

    pub fn pump(&mut self) -> Frame {
        let now = Instant::now();
        while let Ok(event) = self.events.try_recv() {
            self.receive(event, now);
        }
        if self.retry.is_some_and(|due| due <= now) {
            self.request_lyrics(false);
            self.schedule_sync(now);
        }
        let mut text = "♫";
        let mut tray = "SurfLyrics · 음악을 기다리는 중".to_string();
        if let Some(s) = &self.current {
            let pos = current_position(s, now);
            let piggyback = self.next_line.is_some_and(|due| due <= now)
                && now.saturating_duration_since(s.sampled) >= Duration::from_millis(1500);
            if self.sync.is_some_and(|due| due <= now || piggyback) {
                self.sync = None;
                let fast = timing::position_only(
                    s.playing,
                    self.loading,
                    self.lyrics.is_some(),
                    s.track.duration_ms,
                    pos,
                );
                self.media.refresh(false, fast.then_some(pos));
            }
            let lines = self
                .lyrics
                .as_ref()
                .map_or(&[][..], |(_, value)| value.as_ref());
            let (label, delay) = display(
                lines,
                pos,
                self.prefs.offset_ms,
                s.playing,
                s.track.duration_ms,
                &self.fallback,
            );
            text = label;
            self.next_line = delay.and_then(|d| now.checked_add(d));
            tray = format!("SurfLyrics · {}", s.track.title);
        } else if self.sync.is_some_and(|due| due <= now) {
            self.sync = None;
            self.media.refresh(true, None);
        }
        let next = [self.next_line, self.sync, self.retry]
            .into_iter()
            .flatten()
            .min()
            .map(|deadline| deadline.saturating_duration_since(Instant::now()));
        Frame {
            text: text.to_owned(),
            tray,
            enabled: self.prefs.taskbar_lyrics,
            font_size: self.prefs.taskbar_font_size,
            fade: self.prefs.fade_lyrics,
            next,
        }
    }
    pub fn diagnostics(&self) -> serde_json::Value {
        let source = self
            .lyrics
            .as_ref()
            .map(|(id, _)| ["Spotify 클라이언트", "LRCLIB", "Musixmatch"][*id as usize]);
        serde_json::json!({
            "mediaApiAvailable":self.media_available,"supportedSessions":self.media.supported_count(),
            "hasTrack":self.current.is_some(),"playbackPlayer":self.current.as_ref().map(|s|&s.track.player),
            "isPlaying":self.current.as_ref().map(|s|s.playing),"lyricsSource":source,
            "syncedLineCount":self.lyrics.as_ref().map_or(0,|(_,l)|l.len()),"settingsLoaded":self.settings.is_ready(),
            "spotifyBridgeEmbedded":true,"spotifyStoreDetected":Spotify::store_detected()
        })
    }
}

fn current_position(s: &Snapshot, now: Instant) -> i64 {
    position(
        now,
        s.sampled,
        s.playing,
        s.position_ms,
        s.track.duration_ms,
    )
}

impl Drop for Runtime {
    fn drop(&mut self) {
        self.connections.stopping.store(true, Ordering::Release);
        self.generation.fetch_add(1, Ordering::AcqRel);
        // Wait only for an active Spotify relaunch to complete its recovery.
        drop(self.connections.active.lock());
    }
}
