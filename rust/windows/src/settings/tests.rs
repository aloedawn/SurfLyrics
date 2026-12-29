use super::*;
use serde_json::json;
use std::{
    cell::Cell,
    sync::atomic::{AtomicUsize, Ordering},
};

#[test]
fn original_preferences_and_defaults_round_trip() {
    let original = json!({
        "SpotifyLyrics":true, "Lrclib":true, "Musixmatch":true,
        "AutoConnectSpotify":false, "TaskbarLyrics":true, "FadeLyrics":true,
        "TaskbarFontSize":13.0, "OffsetMs":0
    });
    assert_eq!(
        serde_json::to_value(Preferences::default()).unwrap(),
        original
    );
    let old = Preferences::decode(
        b"\xef\xbb\xbf{\"OffsetMs\":9001,\"TaskbarFontSize\":9,\"Lrclib\":false}",
    );
    assert_eq!(
        old,
        Preferences {
            offset_ms: 5000,
            taskbar_font_size: 10.0,
            lrclib: false,
            ..Default::default()
        }
    );
    assert_eq!(Preferences::decode(b"{broken"), Preferences::default());
    assert!(
        !Preferences {
            taskbar_font_size: f64::NAN,
            ..Default::default()
        }
        .valid()
    );
}

#[test]
fn winui_protocol_uses_pascal_case_and_validates_payloads() {
    let get = br#"{"Action":"get","Settings":null,"StartAtLogin":false}"#;
    assert!(matches!(Request::parse(get), Some(Request::Get)));
    assert!(matches!(
        Request::parse(br#"{"Action":"connect"}"#),
        Some(Request::Connect)
    ));
    let mut update = br#"{"Action":"save","Settings":{"TaskbarFontSize":18,"OffsetMs":-5000},"StartAtLogin":true}"#.to_vec();
    update.extend_from_slice(b"\r");
    let Some(Request::Save {
        settings,
        start_at_login,
    }) = Request::parse(&update)
    else {
        panic!()
    };
    assert!(settings.valid() && start_at_login);
    let reply = serde_json::to_value(Response::current(settings, start_at_login)).unwrap();
    assert_eq!(reply["Settings"]["OffsetMs"], -5000);
    assert_eq!(reply["StartAtLogin"], true);
    assert_eq!(reply["Success"], true);
    assert!(!Response::message(Err(SAVE_FAILED.into())).success);
    assert!(Request::parse(br#"{"Action":"save","Settings":null}"#).is_none());
    assert!(Request::parse(br#"{"Action":"unknown"}"#).is_none());
    update.resize(MAX_LINE + 1, b' ');
    assert!(Request::parse(&update).is_none());
}

struct TestDir(PathBuf);
impl TestDir {
    fn new() -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let p = std::env::temp_dir().join(format!(
            "surflyrics-settings-test-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir(&p).unwrap();
        Self(p)
    }
}
impl Drop for TestDir {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.0).unwrap();
    }
}

#[test]
fn startup_failure_preserves_file_and_invalid_input_never_touches_startup() {
    let dir = TestDir::new();
    let path = dir.0.join("settings.json");
    fs::write(&path, b"previous").unwrap();
    let settings = Preferences {
        offset_ms: 5001,
        ..Default::default()
    };
    let update = || -> io::Result<fn() -> io::Result<()>> { panic!("unexpected startup write") };
    assert!(save(&path, &settings, update).is_err());
    let settings = Preferences::default();
    assert_eq!(
        save(&path, &settings, || Err::<fn() -> io::Result<()>, _>(
            io::ErrorKind::PermissionDenied.into()
        )),
        Err(STARTUP_FAILED)
    );
    assert_eq!(fs::read(&path).unwrap(), b"previous");
    assert_eq!(dir.0.read_dir().unwrap().count(), 1);
    save(&path, &settings, || Ok(|| panic!("unexpected rollback"))).unwrap();
    assert_eq!(Preferences::decode(&fs::read(&path).unwrap()), settings);
    assert_eq!(dir.0.read_dir().unwrap().count(), 1);
}

#[test]
fn failed_rename_restores_startup_and_removes_staged_data() {
    let dir = TestDir::new();
    let path = dir.0.join("settings.json");
    fs::create_dir(&path).unwrap();
    let enabled = Cell::new(false);
    let result = save(&path, &Preferences::default(), || {
        enabled.set(true);
        Ok(|| {
            enabled.set(false);
            Ok(())
        })
    });
    assert_eq!(result, Err(SAVE_FAILED));
    assert!(!enabled.get());
    assert!(path.is_dir());
    assert_eq!(dir.0.read_dir().unwrap().count(), 1);
}

#[cfg(windows)]
#[test]
fn windows_pipe_delivers_a_line_and_stops_on_process_signal() {
    use std::{
        io::{BufRead, BufReader},
        os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle},
        ptr::null,
    };
    use windows_sys::Win32::System::Threading::{CreateEventW, SetEvent};
    // Use a private event in place of the child process signal.
    let event = unsafe { CreateEventW(null(), 1, 0, null()) };
    assert!(!event.is_null());
    let stop = unsafe { OwnedHandle::from_raw_handle(event) };
    let signal = stop.try_clone().unwrap();
    let server = pipe::Server::new().unwrap();
    let pipe_name = format!(r"\\.\pipe\{}", server.name);
    let worker = std::thread::spawn(move || {
        server.serve(signal, std::process::id(), |line| {
            assert!(matches!(Request::parse(line), Some(Request::Get)));
            b"ok".to_vec()
        });
    });
    let mut client = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(pipe_name)
        .unwrap();
    client.write_all(b"{\"Action\":\"get\"}\r\n").unwrap();
    let mut reply = String::new();
    BufReader::new(client).read_line(&mut reply).unwrap();
    assert_eq!(reply, "ok\n");
    unsafe {
        SetEvent(stop.as_raw_handle());
    }
    worker.join().unwrap();
}
