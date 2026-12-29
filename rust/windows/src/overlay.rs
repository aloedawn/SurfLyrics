//! Win32 taskbar overlay. The host dispatches this window's messages on the
//! same STA, with per-monitor v2 DPI awareness. No pointers cross threads.
mod graphics;
mod motion;
mod shell;

use graphics::{Line, Renderer, Surface};
use motion::{Spring, opacities};
use shell::{Placement, Watch};
use std::{
    cell::RefCell,
    sync::{
        Arc, Mutex,
        mpsc::{SyncSender, sync_channel},
    },
    thread,
    time::{Duration, Instant},
};
use windows::{
    Win32::{
        Foundation::{HINSTANCE, HWND, LPARAM, LRESULT, WPARAM},
        Graphics::{
            Dwm::DwmFlush,
            Gdi::{DEVMODEW, ENUM_CURRENT_SETTINGS, EnumDisplaySettingsW},
        },
        System::LibraryLoader::GetModuleHandleW,
        UI::WindowsAndMessaging::*,
    },
    core::{Error, PCWSTR, Result, w},
};

const CLASS: PCWSTR = w!("SurfLyrics.Taskbar");
const FRAME: u32 = WM_APP + 10;
const RELAYOUT: u32 = WM_APP + 11;
const RETRY: usize = 1;
const PASSIVE: WINDOW_EX_STYLE = WINDOW_EX_STYLE(
    WS_EX_NOACTIVATE.0 | WS_EX_TOOLWINDOW.0 | WS_EX_LAYERED.0 | WS_EX_TRANSPARENT.0,
);

thread_local! {
    static STATE: RefCell<Option<State>> = const { RefCell::new(None) };
}

pub struct Overlay {
    hwnd: HWND,
    instance: HINSTANCE,
}

impl Overlay {
    pub fn new() -> Result<Self> {
        unsafe {
            let instance = GetModuleHandleW(None)?.into();
            let class = WNDCLASSW {
                hInstance: instance,
                lpfnWndProc: Some(window_proc),
                lpszClassName: CLASS,
                ..Default::default()
            };
            if RegisterClassW(&class) == 0 {
                return Err(Error::from_thread());
            }
            let hwnd = CreateWindowExW(
                PASSIVE | WS_EX_TOPMOST,
                CLASS,
                w!("SurfLyrics 작업 표시줄 가사"),
                WS_POPUP,
                0,
                0,
                0,
                0,
                None,
                None,
                Some(instance),
                None,
            )
            .inspect_err(|_| {
                let _ = UnregisterClassW(CLASS, Some(instance));
            })?;
            STATE.set(Some(State::new(hwnd)));
            Ok(Self { hwnd, instance })
        }
    }

    pub fn render(&mut self, text: &str, enabled: bool, font_size: f64, fade: bool) {
        STATE.with_borrow_mut(|state| {
            if let Some(s) = state {
                if s.enabled == enabled && s.text == text && s.size == font_size && s.fade == fade {
                    return;
                }
                let changed = s.text != text || s.size != font_size;
                s.text.clear();
                s.text.push_str(text);
                s.size = font_size;
                s.enabled = enabled;
                s.fade = fade;
                s.update(changed);
            }
        });
    }

    pub fn relayout(&mut self) {
        STATE.with_borrow_mut(|state| {
            if let Some(s) = state {
                s.update(false);
            }
        });
    }

    pub fn diagnostics(&self) -> serde_json::Value {
        STATE.with_borrow(|state| {
            let flags = unsafe { GetWindowLongPtrW(self.hwnd, GWL_EXSTYLE) } as u32;
            serde_json::json!({
                "taskbarLoaded": unsafe { IsWindow(Some(self.hwnd)).as_bool() },
                "taskbarLocated": state.as_ref().is_some_and(|s| s.watch.located),
                "taskbarVisible": unsafe { IsWindowVisible(self.hwnd).as_bool() },
                "clickThrough": flags & PASSIVE.0 == PASSIVE.0,
                "pretendardJpBundled": state.as_ref().is_some_and(|s| s.renderer.is_some())
                    || Renderer::new().is_ok(),
                "taskbarRenderError": state.as_ref().and_then(|s| s.error),
            })
        })
    }
}

impl Drop for Overlay {
    fn drop(&mut self) {
        drop(STATE.take());
        unsafe {
            let _ = DestroyWindow(self.hwnd);
            let _ = UnregisterClassW(CLASS, Some(self.instance));
        }
    }
}

unsafe extern "system" fn window_proc(hwnd: HWND, msg: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    match msg {
        WM_NCHITTEST => LRESULT(HTTRANSPARENT as isize),
        WM_MOUSEACTIVATE => LRESULT(MA_NOACTIVATE as isize),
        WM_CLOSE => LRESULT(0),
        FRAME | RELAYOUT | WM_TIMER => {
            STATE.with(|slot| {
                let Ok(mut slot) = slot.try_borrow_mut() else {
                    unsafe {
                        let _ = PostMessageW(Some(hwnd), msg, w, l);
                    }
                    return;
                };
                if let Some(state) = slot.as_mut() {
                    if msg == FRAME {
                        state.frame();
                    } else {
                        shell::acknowledge();
                        state.update(false);
                    }
                }
            });
            LRESULT(0)
        }
        _ => unsafe { DefWindowProcW(hwnd, msg, w, l) },
    }
}

struct State {
    hwnd: HWND,
    watch: Watch,
    panel: Option<Panel>,
    renderer: Option<Renderer>,
    pacer: Option<FramePacer>,
    pending: bool,
    enabled: bool,
    fade: bool,
    text: String,
    size: f64,
    error: Option<i32>,
}

impl State {
    fn new(hwnd: HWND) -> Self {
        Self {
            hwnd,
            watch: Watch::new(),
            panel: None,
            renderer: None,
            pacer: None,
            pending: false,
            enabled: false,
            fade: false,
            text: String::new(),
            size: 13.0,
            error: None,
        }
    }

    fn hide(&mut self) {
        self.panel = None;
        unsafe {
            let _ = ShowWindow(self.hwnd, SW_HIDE);
        }
    }

    fn retry(&self) {
        unsafe {
            SetTimer(Some(self.hwnd), RETRY, 2_000, None);
        }
    }

    fn update(&mut self, changed: bool) {
        unsafe {
            let _ = KillTimer(Some(self.hwnd), RETRY);
        }
        if !self.enabled {
            self.hide();
            self.watch = Watch::new();
            self.renderer = None;
            return;
        }
        let placement = self.watch.measure(self.hwnd);
        if !self.watch.ready() {
            self.retry();
        }
        let Some(placement) = placement else {
            self.hide();
            return;
        };
        match self.show(placement, changed) {
            Ok(()) => self.error = None,
            Err(error) => self.recover(error),
        }
    }

    fn recover(&mut self, error: Error) {
        // A device or shell reset invalidates the DC. Rebuild on the next
        // layout attempt without reusing a failed target or stale text.
        self.error = Some(error.code().0);
        self.hide();
        self.retry();
    }

    fn show(&mut self, placement: Placement, changed: bool) -> Result<()> {
        if self.renderer.is_none() {
            self.renderer = Some(Renderer::new()?);
        }
        let renderer = self.renderer.as_ref().unwrap();
        let animate = self.fade && shell::animations_enabled();
        match &mut self.panel {
            Some(p) if p.placement == placement => {
                if changed {
                    p.replace(renderer.shape(&self.text, self.size)?, animate);
                } else if animate || !p.animating() {
                    return Ok(());
                } else {
                    p.snap();
                }
            }
            _ => {
                let line = renderer.shape(&self.text, self.size)?;
                self.panel = Some(Panel::new(renderer, placement, line)?);
            }
        }
        self.present()?;
        unsafe {
            SetWindowPos(
                self.hwnd,
                Some(HWND_TOPMOST),
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW,
            )
        }
    }

    fn frame(&mut self) {
        self.pending = false;
        if let Some(p) = &mut self.panel
            && p.animating()
        {
            p.advance();
            if let Err(e) = self.present() {
                self.recover(e);
            }
        }
    }

    fn present(&mut self) -> Result<()> {
        let Some(p) = &mut self.panel else {
            return Ok(());
        };
        if p.animating() && !self.pending {
            if self.pacer.is_none() {
                self.pacer = FramePacer::new(self.hwnd);
            }
            self.pending = self
                .pacer
                .as_ref()
                .is_some_and(|pacer| pacer.tx.try_send(p.interval).is_ok());
            if !self.pending {
                p.snap();
            }
        }
        p.draw(self.hwnd)
    }
}

struct Outgoing {
    line: Line,
    left: f64,
    opacity: f32,
}

struct Panel {
    placement: Placement,
    surface: Surface,
    current: Line,
    old: Option<Outgoing>,
    spring: Spring,
    last: Instant,
    fade_time: f64,
    interval: Duration,
}

impl Panel {
    fn new(renderer: &Renderer, placement: Placement, current: Line) -> Result<Self> {
        let surface = Surface::new(renderer, placement.bounds, placement.dpi)?;
        let mut spring = Spring::default();
        spring.snap(placement.right_dip - current.width);
        Ok(Self {
            placement,
            surface,
            current,
            old: None,
            spring,
            last: Instant::now(),
            fade_time: 1.0,
            interval: refresh_interval(),
        })
    }

    fn snap(&mut self) {
        self.spring
            .snap(self.placement.right_dip - self.current.width);
        self.old = None;
        self.fade_time = 1.0;
    }

    fn animating(&self) -> bool {
        self.fade_time < 0.180 || !self.spring.settled()
    }

    fn advance(&mut self) {
        let now = Instant::now();
        let elapsed = (now - self.last).as_secs_f64();
        self.last = now;
        self.spring.advance(elapsed);
        self.fade_time += elapsed;
        if self.fade_time >= 0.120 {
            self.old = None;
        }
    }

    fn opacity(&self) -> (f32, f32) {
        opacities(self.fade_time, self.old.as_ref().map_or(0.0, |o| o.opacity))
    }

    fn replace(&mut self, line: Line, animate: bool) {
        if !animate {
            self.current = line;
            self.snap();
            return;
        }
        self.advance();
        let (incoming, outgoing) = self.opacity();
        let previous = std::mem::replace(&mut self.current, line);
        if incoming >= outgoing {
            self.old = Some(Outgoing {
                line: previous,
                left: self.spring.position(),
                opacity: incoming,
            });
        } else if let Some(old) = &mut self.old {
            old.opacity = outgoing;
        }
        self.fade_time = 0.0;
        self.spring
            .retarget(self.placement.right_dip - self.current.width);
    }

    fn draw(&self, hwnd: HWND) -> Result<()> {
        let (incoming, outgoing) = self.opacity();
        let old = self.old.iter().map(|o| (&o.line, o.left, outgoing));
        self.surface.present(
            hwnd,
            old.chain([(&self.current, self.spring.position(), incoming)]),
        )
    }
}

fn refresh_interval() -> Duration {
    let mut mode = DEVMODEW {
        dmSize: size_of::<DEVMODEW>() as u16,
        ..Default::default()
    };
    let ok = unsafe { EnumDisplaySettingsW(None, ENUM_CURRENT_SETTINGS, &mut mode) };
    let hz = if ok.as_bool() && mode.dmDisplayFrequency > 1 {
        mode.dmDisplayFrequency
    } else {
        60
    };
    Duration::from_secs_f64(1.0 / f64::from(hz))
}

// Never block the UI on a compositor wait (especially with the screen off).
// There is at most one outstanding request. The worker sleeps on the channel
// whenever both spring and fade have settled.
struct FramePacer {
    tx: SyncSender<Duration>,
    live: Arc<Mutex<bool>>,
}

impl FramePacer {
    fn new(hwnd: HWND) -> Option<Self> {
        let (tx, rx) = sync_channel::<Duration>(1);
        let address = hwnd.0 as usize;
        let live = Arc::new(Mutex::new(true));
        let worker_live = live.clone();
        thread::Builder::new()
            .name("taskbar-vsync".into())
            .spawn(move || {
                while let Ok(interval) = rx.recv() {
                    let start = Instant::now();
                    if unsafe { DwmFlush() }.is_err() || start.elapsed() < Duration::from_millis(1)
                    {
                        thread::sleep(interval.saturating_sub(start.elapsed()));
                    }
                    let Ok(alive) = worker_live.lock() else { break };
                    if !*alive
                        || unsafe {
                            PostMessageW(Some(HWND(address as _)), FRAME, WPARAM(0), LPARAM(0))
                        }
                        .is_err()
                    {
                        break;
                    }
                }
            })
            .ok()?;
        Some(Self { tx, live })
    }
}

impl Drop for FramePacer {
    fn drop(&mut self) {
        // Revoke the HWND before DestroyWindow. A blocked DwmFlush may finish
        // much later, so never hold this lock across the compositor wait.
        if let Ok(mut alive) = self.live.lock() {
            *alive = false;
        }
    }
}
