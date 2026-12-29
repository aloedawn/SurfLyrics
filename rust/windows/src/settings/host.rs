use super::{Preferences, Request, Response, SAVE_FAILED, pipe::Server, save, startup};
use std::{
    io,
    os::windows::io::AsHandle,
    process::{Child, Command},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
};
use windows_sys::Win32::{
    Foundation::{HWND, LPARAM},
    UI::WindowsAndMessaging::*,
};

struct Callbacks {
    save: Box<dyn Fn(Preferences) + Send + Sync>,
    connect: Box<dyn Fn() -> Result<String, String> + Send + Sync>,
}

pub struct SettingsHost {
    callbacks: Arc<Callbacks>,
    child: Option<Child>,
    ready: Arc<AtomicBool>,
}

impl SettingsHost {
    pub fn new(
        on_save: impl Fn(Preferences) + Send + Sync + 'static,
        on_connect: impl Fn() -> Result<String, String> + Send + Sync + 'static,
    ) -> Self {
        Self {
            callbacks: Arc::new(Callbacks {
                save: Box::new(on_save),
                connect: Box::new(on_connect),
            }),
            child: None,
            ready: Arc::default(),
        }
    }

    pub fn open(&mut self) -> Result<(), String> {
        if let Some(child) = &mut self.child {
            match child.try_wait() {
                Ok(None) => {
                    // SAFETY: EnumWindows is synchronous and receives only a process ID.
                    unsafe {
                        EnumWindows(Some(focus_window), child.id() as LPARAM);
                    }
                    return Ok(());
                }
                Err(_) => return Err("열려 있는 설정창을 확인하지 못했습니다.".into()),
                Ok(Some(_)) => self.child = None,
            }
        }
        self.ready = Arc::default();
        self.launch().map_err(|_| {
            "설정창을 열지 못했습니다. SurfLyrics와 Settings 폴더가 함께 있는지 확인해 주세요."
                .to_string()
        })
    }

    fn launch(&mut self) -> io::Result<()> {
        let exe = std::env::current_exe()?;
        let app = exe
            .parent()
            .ok_or(io::ErrorKind::NotFound)?
            .join("Settings")
            .join("SurfLyrics.Settings.exe");
        let server = Server::new()?;
        let mut child = Command::new(app).arg("--pipe").arg(&server.name).spawn()?;
        let pid = child.id();
        let callbacks = self.callbacks.clone();
        let ready = self.ready.clone();
        // A duplicate process handle wakes the pipe reader on exit. The
        // worker can finish without blocking the tray on a Spotify request.
        let worker = child.as_handle().try_clone_to_owned().and_then(|handle| {
            thread::Builder::new()
                .name("winui-pipe".into())
                .spawn(move || {
                    server.serve(handle, pid, |line| {
                        let response = callbacks.handle(Request::parse(line), &ready);
                        serde_json::to_vec(&response).unwrap_or_default()
                    })
                })
        });
        if let Err(error) = worker {
            stop(&mut child);
            return Err(error);
        }
        self.child = Some(child);
        Ok(())
    }

    pub fn is_ready(&self) -> bool {
        self.ready.load(Ordering::Acquire)
    }
}

impl Callbacks {
    fn handle(&self, request: Option<Request>, ready: &AtomicBool) -> Response {
        match request {
            Some(Request::Get) => match startup::enabled() {
                Ok(enabled) => {
                    let response = Response::current(Preferences::load(), enabled);
                    ready.store(true, Ordering::Release);
                    response
                }
                Err(_) => Response::message(Err("Windows 시작 설정을 읽지 못했습니다.".into())),
            },
            Some(Request::Connect) => Response::message((self.connect)()),
            Some(Request::Save {
                settings,
                start_at_login,
            }) => {
                let result = Preferences::path()
                    .ok_or(SAVE_FAILED)
                    .and_then(|path| save(&path, &settings, || startup::update(start_at_login)));
                match result {
                    Ok(()) => {
                        (self.save)(settings);
                        Response::message(Ok("설정을 저장했습니다.".into()))
                    }
                    Err(message) => Response::message(Err(message.into())),
                }
            }
            None => Response::message(Err("잘못된 설정 요청입니다.".into())),
        }
    }
}

unsafe extern "system" fn focus_window(window: HWND, process: LPARAM) -> i32 {
    let mut pid = 0;
    // SAFETY: window is a top-level HWND supplied by EnumWindows.
    unsafe {
        GetWindowThreadProcessId(window, &mut pid);
        if pid == process as u32 && IsWindowVisible(window) != 0 {
            if IsIconic(window) != 0 {
                ShowWindowAsync(window, SW_RESTORE);
            }
            SetForegroundWindow(window);
            return 0;
        }
    }
    1
}

fn stop(child: &mut Child) {
    if matches!(child.try_wait(), Ok(None)) && child.kill().is_ok() {
        let _ = child.wait();
    }
}

impl Drop for SettingsHost {
    fn drop(&mut self) {
        if let Some(child) = &mut self.child {
            stop(child);
        }
    }
}
