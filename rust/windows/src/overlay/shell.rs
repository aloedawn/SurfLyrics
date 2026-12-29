//! Observe Explorer's tray and the foreground window. Only poll if the
//! taskbar is absent or a hook could not be installed.
use std::cell::Cell;
use windows::Win32::{
    Foundation::{HWND, LPARAM, RECT, WPARAM},
    Graphics::Gdi::{GetMonitorInfoW, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromWindow},
    UI::{Accessibility::*, HiDpi::GetDpiForWindow, WindowsAndMessaging::*},
};
use windows::core::{BOOL, w};

#[derive(Clone, Copy, PartialEq)]
pub(super) struct Placement {
    pub bounds: RECT,
    pub dpi: u32,
    pub right_dip: f64,
}

#[derive(Clone, Copy, Default)]
struct Observed {
    overlay: HWND,
    bar: HWND,
    tray: HWND,
    foreground: HWND,
}

// Out-of-context hooks dispatch on the UI thread which registered them.
// Post, rather than paint from an accessibility callback, to avoid reentry.
thread_local! {
    static WINDOWS: Cell<Observed> = Cell::default();
    static POSTED: Cell<bool> = const { Cell::new(false) };
}

unsafe extern "system" fn changed(
    _: HWINEVENTHOOK,
    event: u32,
    hwnd: HWND,
    object: i32,
    _: i32,
    _: u32,
    _: u32,
) {
    let observed = WINDOWS.get();
    if event != EVENT_SYSTEM_FOREGROUND
        && (object != OBJID_WINDOW.0
            || ![observed.bar, observed.tray, observed.foreground].contains(&hwnd))
    {
        return;
    }
    if !observed.overlay.is_invalid() && !POSTED.replace(true) {
        let result = unsafe {
            PostMessageW(
                Some(observed.overlay),
                super::RELAYOUT,
                WPARAM(0),
                LPARAM(0),
            )
        };
        if result.is_err() {
            POSTED.set(false);
        }
    }
}

pub(super) fn acknowledge() {
    POSTED.set(false);
}

struct Hook(HWINEVENTHOOK);

impl Hook {
    fn new(first: u32, last: u32, thread: u32) -> Self {
        Self(unsafe {
            SetWinEventHook(
                first,
                last,
                None,
                Some(changed),
                0,
                thread,
                WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS,
            )
        })
    }
}

impl Drop for Hook {
    fn drop(&mut self) {
        if !self.0.is_invalid() {
            unsafe {
                let _ = UnhookWinEvent(self.0);
            }
        }
    }
}

pub(super) struct Watch {
    threads: [u32; 3],
    hooks: Vec<Hook>,
    pub located: bool,
}

impl Watch {
    pub fn new() -> Self {
        Self {
            threads: [0; 3],
            hooks: Vec::new(),
            located: false,
        }
    }

    fn update(&mut self, observed: Observed) {
        WINDOWS.set(observed);
        self.located = !observed.bar.is_invalid() && !observed.tray.is_invalid();
        let threads = [observed.bar, observed.tray, observed.foreground].map(|hwnd| {
            if hwnd.is_invalid() {
                0
            } else {
                unsafe { GetWindowThreadProcessId(hwnd, None) }
            }
        });
        if threads == self.threads && self.ready() {
            return;
        }
        self.threads = threads;
        self.hooks.clear();
        self.hooks.push(Hook::new(
            EVENT_SYSTEM_FOREGROUND,
            EVENT_SYSTEM_FOREGROUND,
            0,
        ));
        // Limit window geometry notifications to the three relevant threads.
        // The taskbar and its tray frequently share a single Explorer thread.
        for (i, id) in threads.iter().copied().enumerate() {
            if id != 0 && !threads[..i].contains(&id) {
                self.hooks.push(Hook::new(
                    EVENT_OBJECT_LOCATIONCHANGE,
                    EVENT_OBJECT_LOCATIONCHANGE,
                    id,
                ));
                if i < 2 {
                    self.hooks
                        .push(Hook::new(EVENT_OBJECT_DESTROY, EVENT_OBJECT_HIDE, id));
                }
            }
        }
    }

    pub fn ready(&self) -> bool {
        self.located
            && self.threads[0] != 0
            && self.threads[1] != 0
            && self.hooks.iter().all(|hook| !hook.0.is_invalid())
    }

    pub fn measure(&mut self, overlay: HWND) -> Option<Placement> {
        unsafe {
            let bar = FindWindowW(w!("Shell_TrayWnd"), None).unwrap_or_default();
            let tray = if bar.is_invalid() {
                HWND::default()
            } else {
                FindWindowExW(Some(bar), None, w!("TrayNotifyWnd"), None).unwrap_or_default()
            };
            let foreground = GetForegroundWindow();
            self.update(Observed {
                overlay,
                bar,
                tray,
                foreground,
            });
            if !self.located || !IsWindowVisible(bar).as_bool() {
                return None;
            }
            let mut bounds = RECT::default();
            let mut icons = RECT::default();
            GetWindowRect(bar, &mut bounds).ok()?;
            GetWindowRect(tray, &mut icons).ok()?;
            let mut monitor = MONITORINFO {
                cbSize: size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            GetMonitorInfoW(
                MonitorFromWindow(bar, MONITOR_DEFAULTTONEAREST),
                &mut monitor,
            )
            .ok()
            .ok()?;
            let screen = monitor.rcMonitor;
            let dpi = match GetDpiForWindow(bar) {
                0 => 96,
                d => d,
            };
            let scale = f64::from(dpi) / 96.0;
            let visible = bounds.bottom.min(screen.bottom) - bounds.top.max(screen.top);
            if bounds.right - bounds.left <= bounds.bottom - bounds.top
                || f64::from(visible) < 20.0 * scale
                || icons.left <= bounds.left
                || icons.left > bounds.right
                || fullscreen(foreground, screen)
            {
                return None;
            }
            Some(Placement {
                bounds,
                dpi,
                right_dip: f64::from(icons.left - bounds.left) / scale - 6.0,
            })
        }
    }
}

impl Drop for Watch {
    fn drop(&mut self) {
        WINDOWS.set(Observed::default());
        POSTED.set(false);
    }
}

fn fullscreen(foreground: HWND, screen: RECT) -> bool {
    if foreground.is_invalid() {
        return false;
    }
    unsafe {
        let mut name = [0; 128];
        let n = GetClassNameW(foreground, &mut name) as usize;
        for desktop in ["Progman", "WorkerW", "Shell_TrayWnd"] {
            if name[..n].iter().copied().eq(desktop.encode_utf16()) {
                return false;
            }
        }
        let mut r = RECT::default();
        GetWindowRect(foreground, &mut r).is_ok()
            && r.left <= screen.left
            && r.top <= screen.top
            && r.right >= screen.right
            && r.bottom >= screen.bottom
    }
}

pub(super) fn animations_enabled() -> bool {
    let mut allowed = BOOL::default();
    unsafe {
        SystemParametersInfoW(
            SPI_GETCLIENTAREAANIMATION,
            0,
            Some((&raw mut allowed).cast()),
            SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS::default(),
        )
        .is_ok()
            && allowed.as_bool()
    }
}
