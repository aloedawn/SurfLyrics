//! A hidden top-level window receives Explorer, display and power notifications.
//! Workers post a wake-up without passing Rust pointers through Win32.
mod menu;
mod tray;

use crate::{overlay::Overlay, runtime::Runtime};
use std::cell::{Cell, RefCell};
use std::io;
use std::path::PathBuf;
use std::ptr::{null, null_mut};
use std::time::Duration;
use tray::Tray;
use windows_sys::Win32::{
    Foundation::{
        CloseHandle, ERROR_ALREADY_EXISTS, GetLastError, HANDLE, HWND, LPARAM, LRESULT, WPARAM,
    },
    System::{
        Com::{COINIT_APARTMENTTHREADED, CoInitializeEx, CoUninitialize},
        LibraryLoader::GetModuleHandleW,
        SystemInformation::{GetVersionExW, OSVERSIONINFOW},
        Threading::CreateMutexW,
    },
    UI::{HiDpi::*, WindowsAndMessaging::*},
};
use windows_sys::core::w;

const WAKE: u32 = WM_APP + 1;
const TRAY: u32 = WM_APP + 2;
const RESTART_SHELL: u32 = WM_APP + 3;
const RELAYOUT: u32 = WM_APP + 4;
const RESUME: u32 = WM_APP + 5;
const TICK: usize = 1;
const OPEN_DIAGNOSTICS: usize = 2;
const SAVE_DIAGNOSTICS: usize = 3;
const RETRY_TRAY: usize = 4;

thread_local! {
    static HOST: RefCell<Option<Host>> = const { RefCell::new(None) };
    static SHELL_RESTART_MESSAGE: Cell<u32> = const { Cell::new(0) };
}

struct Host {
    runtime: Runtime,
    overlay: Overlay,
    tray: Tray,
    diagnostics: Option<PathBuf>,
    error: Option<String>,
}

impl Host {
    fn pump(&mut self, hwnd: HWND) {
        let frame = self.runtime.pump();
        self.overlay
            .render(&frame.text, frame.enabled, frame.font_size, frame.fade);
        self.tray.update(&frame.tray);
        // Re-arm only when the engine actually has a deadline.
        unsafe {
            KillTimer(hwnd, TICK);
            if let Some(next) = frame.next {
                SetTimer(hwnd, TICK, delay_ms(next), None);
            }
        }
    }

    fn event(&mut self, hwnd: HWND, msg: u32, id: usize) -> Result<(), String> {
        match msg {
            RESTART_SHELL => {
                self.tray.restore();
                self.overlay.relayout();
            }
            RELAYOUT => self.overlay.relayout(),
            RESUME => {
                self.runtime.resume();
                self.overlay.relayout();
                self.pump(hwnd);
            }
            WAKE => self.pump(hwnd),
            WM_COMMAND => match id {
                menu::SETTINGS => self.runtime.open_settings()?,
                menu::TOGGLE => self.runtime.toggle(),
                menu::RELOAD => {
                    self.runtime.reload();
                    self.pump(hwnd);
                }
                menu::EXIT => unsafe { PostQuitMessage(0) },
                _ => {}
            },
            WM_TIMER => match id {
                TICK => self.pump(hwnd),
                RETRY_TRAY => self.tray.restore(),
                OPEN_DIAGNOSTICS if self.diagnostics.is_some() => {
                    unsafe {
                        KillTimer(hwnd, OPEN_DIAGNOSTICS);
                        SetTimer(hwnd, SAVE_DIAGNOSTICS, 2500, None);
                    }
                    // If launch fails the report still records settingsLoaded=false.
                    let _ = self.runtime.open_settings();
                }
                SAVE_DIAGNOSTICS if self.diagnostics.is_some() => {
                    self.error = self.save_diagnostics().err();
                    unsafe { PostQuitMessage(0) };
                }
                _ => {}
            },
            _ => {}
        }
        Ok(())
    }

    fn save_diagnostics(&self) -> Result<(), String> {
        let Some(path) = &self.diagnostics else {
            return Ok(());
        };
        // Only status and counts from each subsystem, never frame text or tooltip.
        let mut report = self.runtime.diagnostics();
        if let (Some(output), Some(overlay)) = (
            report.as_object_mut(),
            self.overlay.diagnostics().as_object(),
        ) {
            output.extend(overlay.clone());
        }
        report["trayVisible"] = self.tray.visible().into();
        report["trayIconColored"] = self.tray.has_color().into();
        let mut version = OSVERSIONINFOW {
            dwOSVersionInfoSize: size_of::<OSVERSIONINFOW>() as u32,
            ..Default::default()
        };
        if unsafe { GetVersionExW(&mut version) } != 0 {
            report["osVersion"] = format!(
                "{}.{}.{}",
                version.dwMajorVersion, version.dwMinorVersion, version.dwBuildNumber
            )
            .into();
        }
        let bytes = serde_json::to_vec_pretty(&report).map_err(|e| e.to_string())?;
        std::fs::write(path, bytes).map_err(|e| e.to_string())
    }
}

fn delay_ms(delay: Duration) -> u32 {
    delay
        .as_nanos()
        .div_ceil(1_000_000)
        .clamp(1, i32::MAX as u128) as u32
}

unsafe extern "system" fn window_proc(hwnd: HWND, msg: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    // The menu runs a nested message pump. Keep it and all modal UI outside
    // the mutable borrow so lyric deadlines still run while the menu is open.
    unsafe {
        match msg {
            WM_CLOSE | WM_ENDSESSION if msg == WM_CLOSE || w != 0 => PostQuitMessage(0),
            WM_QUERYENDSESSION => return 1,
            WM_POWERBROADCAST => {
                if matches!(
                    w as u32,
                    PBT_APMRESUMEAUTOMATIC | PBT_APMRESUMESUSPEND | PBT_APMRESUMECRITICAL
                ) {
                    PostMessageW(hwnd, RESUME, 0, 0);
                }
                return 1;
            }
            WM_DPICHANGED | WM_SETTINGCHANGE | WM_DISPLAYCHANGE | WM_THEMECHANGED => {
                PostMessageW(hwnd, RELAYOUT, 0, 0);
            }
            TRAY => {
                if let Some(anchor) = tray::menu_anchor(hwnd, w, l) {
                    menu::show(hwnd, anchor);
                }
            }
            WM_DRAWITEM | WM_MEASUREITEM => return menu::draw(hwnd, msg, l),
            WAKE | RELAYOUT | RESTART_SHELL | RESUME | WM_COMMAND | WM_TIMER => {
                let result = HOST.with(|slot| {
                    let Ok(mut slot) = slot.try_borrow_mut() else {
                        // Synchronous re-entry during a shell or COM call.
                        PostMessageW(hwnd, msg, w, l);
                        return Ok(());
                    };
                    if let Some(host) = slot.as_mut() {
                        host.event(hwnd, msg, w)?;
                    }
                    Ok::<(), String>(())
                });
                if let Err(message) = result {
                    let message: Vec<_> = message.encode_utf16().chain([0]).collect();
                    MessageBoxW(
                        hwnd,
                        message.as_ptr(),
                        w!("SurfLyrics"),
                        MB_OK | MB_ICONERROR,
                    );
                }
            }
            _ if msg != 0 && SHELL_RESTART_MESSAGE.get() == msg => {
                PostMessageW(hwnd, RESTART_SHELL, 0, 0);
            }
            _ => return DefWindowProcW(hwnd, msg, w, l),
        }
    }
    0
}

struct Window(HWND);

impl Window {
    fn create() -> Result<Self, String> {
        unsafe {
            SHELL_RESTART_MESSAGE.set(RegisterWindowMessageW(w!("TaskbarCreated")));
            let class = WNDCLASSW {
                hInstance: GetModuleHandleW(null()),
                lpszClassName: w!("SurfLyrics.Host"),
                lpfnWndProc: Some(window_proc),
                ..Default::default()
            };
            if RegisterClassW(&class) == 0 {
                return Err(io::Error::last_os_error().to_string());
            }
            // HWND_MESSAGE cannot receive broadcast messages, including Explorer restart.
            let hwnd = CreateWindowExW(
                WS_EX_TOOLWINDOW,
                class.lpszClassName,
                w!("SurfLyrics"),
                WS_POPUP,
                0,
                0,
                0,
                0,
                null_mut(),
                null_mut(),
                class.hInstance,
                null(),
            );
            if hwnd.is_null() {
                return Err(io::Error::last_os_error().to_string());
            }
            Ok(Self(hwnd))
        }
    }

    fn run(&self, diagnostics: Option<PathBuf>) -> Result<(), String> {
        let hwnd = self.0;
        let address = hwnd as usize;
        let overlay = Overlay::new().map_err(|e| e.to_string())?;
        let tray = Tray::new(hwnd)?;
        let runtime = Runtime::new(move || unsafe {
            PostMessageW(address as HWND, WAKE, 0, 0);
        })?;
        if diagnostics.is_some() {
            unsafe {
                SetTimer(hwnd, OPEN_DIAGNOSTICS, 15_000, None);
            }
        }
        HOST.set(Some(Host {
            runtime,
            overlay,
            tray,
            diagnostics,
            error: None,
        }));
        let mut message = MSG::default();
        let result = unsafe {
            PostMessageW(hwnd, WAKE, 0, 0);
            loop {
                match GetMessageW(&mut message, null_mut(), 0, 0) {
                    -1 => break Err(io::Error::last_os_error().to_string()),
                    0 => break Ok(()),
                    _ => {
                        TranslateMessage(&message);
                        DispatchMessageW(&message);
                    }
                }
            }
        };
        // Stop workers and remove the icon before releasing the HWND and COM.
        if let Some(mut host) = HOST.take()
            && let Some(error) = host.error.take()
        {
            return Err(error);
        }
        result
    }
}

impl Drop for Window {
    fn drop(&mut self) {
        unsafe {
            DestroyWindow(self.0);
        }
    }
}

struct Instance(HANDLE);
impl Drop for Instance {
    fn drop(&mut self) {
        unsafe {
            CloseHandle(self.0);
        }
    }
}

pub fn run() -> Result<(), String> {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let diagnostics = match args.as_slice() {
        [] => None,
        [flag] if flag == "--minimized" => None,
        [flag, path] if flag == "--diagnostics" => Some(PathBuf::from(path)),
        _ => return Err("SurfLyrics [--minimized | --diagnostics FILE]".into()),
    };
    let _instance = if diagnostics.is_none() {
        let mutex = unsafe { CreateMutexW(null(), 0, w!("Local\\SurfLyrics.Windows")) };
        if mutex.is_null() {
            return Err(io::Error::last_os_error().to_string());
        }
        let guard = Instance(mutex);
        if unsafe { GetLastError() } == ERROR_ALREADY_EXISTS {
            return Ok(());
        }
        Some(guard)
    } else {
        None
    };
    unsafe {
        SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        if CoInitializeEx(null(), COINIT_APARTMENTTHREADED as u32) < 0 {
            return Err("Windows COM 초기화에 실패했습니다.".into());
        }
    }
    let result = Window::create().and_then(|window| window.run(diagnostics));
    unsafe {
        CoUninitialize();
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deadlines_round_up_without_wrapping() {
        assert_eq!(delay_ms(Duration::ZERO), 1);
        assert_eq!(delay_ms(Duration::from_micros(50_001)), 51);
        assert_eq!(delay_ms(Duration::MAX), i32::MAX as u32);
    }
}
