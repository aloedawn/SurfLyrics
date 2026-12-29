//! Local-only Spotify desktop adapter. Authentication stays inside the existing
//! desktop bridge. Discovery, handshakes and playback reads run off the UI thread.
#![cfg_attr(not(windows), allow(dead_code))]
#[cfg(windows)]
mod native;

// Non-Windows unit tests must never discover or restart a real player.
#[cfg(all(test, not(windows)))]
mod native {
    use super::Port;
    pub(super) fn port() -> Port {
        Port::Free
    }
    pub(super) struct Installation;
    impl Installation {
        pub(super) fn store() -> Option<Self> {
            None
        }
        pub(super) fn find() -> Option<Self> {
            None
        }
        pub(super) fn running_pid(&self) -> Option<u32> {
            None
        }
        pub(super) fn start(&self, _: bool, _: &dyn Fn() -> bool) -> Option<u32> {
            unreachable!()
        }
        pub(super) fn stop(&self, _: u32, _: &dyn Fn() -> bool) -> Result<bool, ()> {
            unreachable!()
        }
    }
}

use native::Installation;
use serde_json::{Value, json};
use std::{
    io::{self, Read, Write},
    net::{Ipv4Addr, TcpStream},
    sync::Mutex,
    thread,
    time::{Duration, Instant},
};
use surflyrics_core::{
    Outcome, Track, matcher,
    spotify::{decode, valid_id},
};
use tungstenite::{
    Message, WebSocket, client::client_with_config, http::Uri, protocol::WebSocketConfig,
};

const PORT: u16 = 43827;
const LIMIT: usize = 1_000_000;
const BRIDGE: &str = include_str!("../../../SurfLyrics/SpotifyClientBridge.js");
const NOW_PLAYING: &str =
    include_str!("../../../windows/SurfLyrics.Windows/SpotifyNowPlayingBridge.js");
const CANCELLED: &str = "Spotify 연결이 취소되었습니다.";
const FAILED: &str = "Spotify 연결을 준비하지 못했습니다. 다른 가사 소스로 계속합니다.";
const BUSY: &str = "연결 포트가 사용 중입니다. Spotify를 완전히 종료한 뒤 다시 시도해 주세요.";

#[derive(Clone, Copy, PartialEq, Eq)]
enum Port {
    Free,
    Spotify,
    Occupied,
    Exposed,
}

pub struct Spotify {
    target: Mutex<Option<String>>,
    connecting: Mutex<()>,
    local: ureq::Agent,
}

impl Spotify {
    pub fn new() -> Self {
        Self {
            target: Mutex::new(None),
            connecting: Mutex::new(()),
            local: ureq::Agent::config_builder()
                .proxy(None)
                .max_redirects(0)
                .timeout_global(Some(Duration::from_secs(2)))
                .build()
                .into(),
        }
    }

    pub fn invalidate(&self) {
        self.target.lock().unwrap_or_else(|e| e.into_inner()).take();
    }

    pub fn store_detected() -> bool {
        Installation::store().is_some()
    }

    fn discover(&self) -> Option<String> {
        if native::port() != Port::Spotify {
            return None;
        }
        let mut response = self
            .local
            .get(format!("http://127.0.0.1:{PORT}/json/list"))
            .header("Connection", "close")
            .call()
            .ok()?;
        if response.status().as_u16() != 200 {
            return None;
        }
        let body = response
            .body_mut()
            .with_config()
            .limit(LIMIT as u64)
            .read_to_vec()
            .ok()?;
        let targets: Vec<Value> = serde_json::from_slice(&body).ok()?;
        targets.iter().find_map(validated_target).map(str::to_owned)
    }

    pub fn ready(&self) -> bool {
        let target = self.discover();
        let ready = target.is_some();
        *self.target.lock().unwrap_or_else(|e| e.into_inner()) = target;
        ready
    }

    /// Call after manual confirmation or with a live opt-in cancellation check.
    /// A cancelled restart restores a normal instance if shutdown already succeeded.
    pub fn connect(&self, cancelled: &dyn Fn() -> bool) -> Result<String, String> {
        let _gate = self
            .connecting
            .try_lock()
            .map_err(|_| "Spotify 연결 준비 중입니다.")?;
        if cancelled() {
            return Err(CANCELLED.into());
        }
        let ready = self.ready();
        if ready && !cancelled() {
            return Ok("Spotify 가사 연결이 준비되었습니다.".into());
        }
        if cancelled() {
            return Err(CANCELLED.into());
        }
        let installation = Installation::find()
            .ok_or("Spotify 데스크톱 앱을 먼저 설치하고 한 번 실행해 주세요.")?;
        if native::port() != Port::Free {
            return Err(BUSY.into());
        }
        let pid = restart(
            installation.running_pid(),
            cancelled,
            |pid| installation.stop(pid, cancelled),
            |enabled| installation.start(enabled, cancelled),
        )?;
        let deadline = Instant::now() + Duration::from_secs(20);
        while Instant::now() < deadline {
            thread::sleep(Duration::from_millis(500));
            // Never leave a new externally listening process running, even if the
            // caller cancelled while Windows was activating the package.
            match native::port() {
                Port::Exposed => {
                    if let Ok(true) = installation.stop(pid, &|| false) {
                        let _ = installation.start(false, cancelled);
                    }
                    return Err("로컬 전용 연결을 만들 수 없어 연결 준비를 중단했습니다.".into());
                }
                _ if cancelled() => return Err(CANCELLED.into()),
                Port::Spotify if self.ready() && !cancelled() => {
                    return Ok("Spotify 가사 연결이 준비되었습니다. 음악을 재생해 주세요.".into());
                }
                _ => {}
            }
        }
        Err(FAILED.into())
    }

    pub fn fetch(&self, track: &Track, cancelled: &dyn Fn() -> bool) -> Outcome {
        if track.player != "Spotify" || track.spotify_id.as_deref().is_some_and(|id| !valid_id(id))
        {
            return Outcome::NotFound;
        }
        let deadline = Instant::now() + Duration::from_secs(10);
        let cached = self
            .target
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        // Rediscover once if a cached socket has gone stale. Use one timeout budget.
        for previous in cached.into_iter().map(Some).chain(std::iter::once(None)) {
            if cancelled() || Instant::now() >= deadline {
                break;
            }
            let target = match previous {
                Some(url) if native::port() == Port::Spotify => url,
                Some(_) => break,
                None => match self.discover() {
                    Some(url) => url,
                    None => break,
                },
            };
            if let Some(result) = query(&target, track, deadline, cancelled) {
                if cancelled() {
                    return Outcome::Transient;
                }
                *self.target.lock().unwrap_or_else(|e| e.into_inner()) = Some(target);
                return result;
            }
        }
        if !cancelled() {
            self.invalidate();
        }
        Outcome::Transient
    }
}

fn restart(
    existing_pid: Option<u32>,
    cancelled: &dyn Fn() -> bool,
    stop: impl FnOnce(u32) -> Result<bool, ()>,
    start: impl Fn(bool) -> Option<u32>,
) -> Result<u32, &'static str> {
    if cancelled() {
        return Err(CANCELLED);
    }
    if let Some(pid) = existing_pid {
        // Err means the process wasn't touched. A timeout after termination
        // still requires a best-effort normal launch.
        if !stop(pid).map_err(|_| if cancelled() { CANCELLED } else { FAILED })? {
            start(false);
            return Err(FAILED);
        }
    }
    if !cancelled()
        && let Some(pid) = start(true)
    {
        return Ok(pid);
    }
    if existing_pid.is_some() {
        start(false);
    }
    Err(if cancelled() { CANCELLED } else { FAILED })
}

fn validated_target(target: &Value) -> Option<&str> {
    if target["type"] != "page" {
        return None;
    }
    let page: Uri = target["url"].as_str()?.parse().ok()?;
    if !matches!(page.scheme_str(), Some("http" | "https"))
        || !page
            .authority()?
            .as_str()
            .eq_ignore_ascii_case("xpui.app.spotify.com")
    {
        return None;
    }
    // Exact authority and a single opaque page ID. No credentials, redirects,
    // query, fragments, encoded separators or remote host resolution.
    let url = target["webSocketDebuggerUrl"].as_str()?;
    let suffix = url.strip_prefix(&format!("ws://127.0.0.1:{PORT}/devtools/page/"))?;
    (!suffix.is_empty()
        && suffix.len() <= 256
        && suffix
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'))
    .then_some(url)
}

fn playing_id<'a>(playing: &'a Value, expected: &Track) -> Option<&'a str> {
    let candidate = Track {
        title: playing["title"].as_str()?.to_owned(),
        artist: playing["artist"].as_str()?.to_owned(),
        ..Track::default()
    };
    let id = playing["id"].as_str()?;
    (valid_id(id)
        && matcher::same_title(&expected.title, &candidate.title)
        && matcher::score(expected, &candidate)? >= 0.74)
        .then_some(id)
}

fn query(
    target: &str,
    track: &Track,
    deadline: Instant,
    cancelled: &dyn Fn() -> bool,
) -> Option<Outcome> {
    if cancelled() {
        return None;
    }
    let stream = TcpStream::connect_timeout(
        &(Ipv4Addr::LOCALHOST, PORT).into(),
        deadline
            .saturating_duration_since(Instant::now())
            .min(Duration::from_secs(2)),
    )
    .ok()?;
    stream
        .set_read_timeout(Some(Duration::from_millis(200)))
        .ok()?;
    stream
        .set_write_timeout(Some(Duration::from_secs(2)))
        .ok()?;
    let config = WebSocketConfig::default()
        .read_buffer_size(8192)
        .write_buffer_size(8192)
        .max_frame_size(Some(LIMIT))
        .max_message_size(Some(LIMIT));
    let transport = BoundedStream {
        stream,
        deadline,
        cancelled,
    };
    let (mut socket, _) = client_with_config(target, transport, Some(config)).ok()?;
    query_on_socket(&mut socket, track)
}

fn query_on_socket<S: Read + Write>(socket: &mut WebSocket<S>, track: &Track) -> Option<Outcome> {
    let playing;
    let id = if let Some(id) = &track.spotify_id {
        id.as_str()
    } else {
        playing = evaluate(socket, 1, NOW_PLAYING)?;
        let Some(id) = playing_id(&playing, track) else {
            // The desktop widget may lag the SMTC event. Never cache that race as
            // proof that synchronized lyrics are unavailable.
            return Some(Outcome::Transient);
        };
        id
    };
    let payload = evaluate(socket, 2, &format!("{BRIDGE}(\"{id}\")"))?;
    Some(decode(&payload, id, track.duration_ms))
}

fn evaluate<S: Read + Write>(
    socket: &mut WebSocket<S>,
    id: u32,
    expression: &str,
) -> Option<Value> {
    let request = json!({
        "id":id, "method":"Runtime.evaluate",
        "params":{"expression":expression, "awaitPromise":true, "returnByValue":true, "timeout":9000}
    });
    socket.send(Message::text(request.to_string())).ok()?;
    loop {
        let message = match socket.read().ok()? {
            Message::Text(text) => text,
            Message::Ping(_) | Message::Pong(_) => continue,
            _ => return None,
        };
        let mut envelope: Value = serde_json::from_str(&message).ok()?;
        if envelope["id"] != id {
            continue;
        }
        if envelope.get("error").is_some() || envelope["result"].get("exceptionDetails").is_some() {
            return None;
        }
        return Some(envelope.pointer_mut("/result/result/value")?.take());
    }
}

// Bound every read, including the handshake and fragmented frames. Never expose
// socket errors or page contents in the user-facing diagnostics.
struct BoundedStream<'a> {
    stream: TcpStream,
    deadline: Instant,
    cancelled: &'a dyn Fn() -> bool,
}

impl BoundedStream<'_> {
    fn check(&self) -> io::Result<()> {
        if (self.cancelled)() || Instant::now() >= self.deadline {
            return Err(io::ErrorKind::TimedOut.into());
        }
        Ok(())
    }
}

impl Read for BoundedStream<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        loop {
            self.check()?;
            match self.stream.read(buf) {
                Err(e)
                    if matches!(
                        e.kind(),
                        io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock
                    ) =>
                {
                    continue;
                }
                other => return other,
            }
        }
    }
}
impl Write for BoundedStream<'_> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.check()?;
        self.stream.write(buf)
    }
    fn flush(&mut self) -> io::Result<()> {
        self.stream.flush()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::{Cell, RefCell};

    #[test]
    fn endpoint_is_one_fixed_local_page() {
        let address = "ws://127.0.0.1:43827/devtools/page/ABC123";
        let target = json!({
            "type": "page", "url": "https://xpui.app.spotify.com/index.html",
            "webSocketDebuggerUrl": address
        });
        assert_eq!(validated_target(&target), Some(address));
        for wrong in [
            address.replace("ws://", "ws://user@"),
            address.replace("127.0.0.1", "example.com"),
            address.replace("43827", "9222"),
            address.replace("ABC123", ""),
            address.replace("ABC123", "../browser/ABC"),
            format!("{address}?q=1"),
            format!("{address}#other"),
            format!("{address}%2Fmore"),
        ] {
            let mut invalid = target.clone();
            invalid["webSocketDebuggerUrl"] = wrong.into();
            assert!(validated_target(&invalid).is_none());
        }
        for field in ["type", "url"] {
            let mut invalid = target.clone();
            invalid[field] = "https://xpui.app.spotify.com.example.com".into();
            assert!(validated_target(&invalid).is_none());
        }
    }

    #[test]
    fn desktop_track_requires_matching_metadata_and_valid_id() {
        let expected = Track {
            title: "Song".into(),
            artist: "Artist".into(),
            ..Track::default()
        };
        let id = "0123456789abcdefghijkl";
        let candidate = json!({ "id":id, "title":"Song", "artist":"Artist" });
        assert_eq!(playing_id(&candidate, &expected), Some(id));
        for (field, value) in [
            ("title", "Old song"),
            ("artist", "Wrong"),
            ("id", "not-a-track"),
        ] {
            let mut invalid = candidate.clone();
            invalid[field] = value.into();
            assert!(playing_id(&invalid, &expected).is_none());
        }
    }

    #[test]
    fn cancellation_prevents_shutdown_and_restores_after_shutdown() {
        let revoked = Cell::new(true);
        let started = RefCell::new(Vec::new());
        let launch = |enabled| {
            started.borrow_mut().push(enabled);
            Some(2)
        };
        assert_eq!(
            restart(Some(1), &|| revoked.get(), |_| panic!(), launch),
            Err(CANCELLED)
        );
        assert!(started.borrow().is_empty());
        revoked.set(false);
        let stop = |_| {
            revoked.set(true);
            Ok(true)
        };
        assert_eq!(
            restart(Some(1), &|| revoked.get(), stop, launch),
            Err(CANCELLED)
        );
        assert_eq!(*started.borrow(), [false]);
    }

    #[test]
    fn launch_failure_after_shutdown_recovers_normal_instance() {
        let started = RefCell::new(Vec::new());
        let result = restart(
            Some(1),
            &|| false,
            |_| Ok(true),
            |enabled| {
                started.borrow_mut().push(enabled);
                (!enabled).then_some(2)
            },
        );
        assert_eq!(result, Err(FAILED));
        assert_eq!(*started.borrow(), [true, false]);
        assert_eq!(
            restart(Some(1), &|| false, |_| Err(()), |_| panic!()),
            Err(FAILED)
        );
    }
}

#[cfg(test)]
mod socket_tests {
    use super::*;
    use std::io::Cursor;
    use tungstenite::protocol::Role;

    // Exchange real WebSocket frames in memory. No local listener or running Spotify required.
    #[derive(Default)]
    struct Duplex {
        input: Cursor<Vec<u8>>,
        output: Vec<u8>,
    }
    impl Read for Duplex {
        fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
            self.input.read(bytes)
        }
    }
    impl Write for Duplex {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            self.output.write(bytes)
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    fn fixture(replies: &[Value]) -> WebSocket<Duplex> {
        let mut server = WebSocket::from_raw_socket(Duplex::default(), Role::Server, None);
        for reply in replies {
            server.send(Message::text(reply.to_string())).unwrap();
        }
        let stream = Duplex {
            input: Cursor::new(server.into_inner().output),
            ..Duplex::default()
        };
        WebSocket::from_raw_socket(stream, Role::Client, None)
    }

    fn response(id: u32, value: Value) -> Value {
        json!({"id": id, "result":{"result":{"value":value}}})
    }

    #[test]
    fn desktop_bridge_ignores_unsolicited_events_and_validates_response() {
        let id = "0123456789abcdefghijkl";
        let track = Track {
            title: "Fixture".into(),
            artist: "Artist".into(),
            duration_ms: 180_000,
            ..Track::default()
        };
        let now = response(1, json!({"id":id, "title":"Fixture", "artist":"Artist"}));
        let found = response(
            2,
            json!({
                "trackID": id, "status":"found", "syncType":"LINE_SYNCED",
                "lines":[{"startTimeMs":"100","words":"synthetic"}]
            }),
        );
        let mut socket = fixture(&[json!({"method":"event"}), now.clone(), found]);
        let result = query_on_socket(&mut socket, &track);
        assert!(
            matches!(result, Some(Outcome::Found(lines)) if lines.len() == 1 && lines[0].time_ms == 100)
        );
        let mut socket = fixture(&[now, json!({"id":2,"result":{"exceptionDetails":{}}})]);
        assert_eq!(query_on_socket(&mut socket, &track), None);
        let stale = response(1, json!({"id":id, "title":"Other", "artist":"Artist"}));
        assert_eq!(
            query_on_socket(&mut fixture(&[stale]), &track),
            Some(Outcome::Transient)
        );
    }
}
