//! Keep the native modal menu and keyboard navigation. Draw the menu in the
//! app color scheme except in High Contrast, where Windows owns all painting.
use std::cell::Cell;
use std::ptr::{null, null_mut};
use windows_sys::Win32::{
    Foundation::{HWND, LPARAM, LRESULT, POINT, RECT},
    Graphics::Gdi::*,
    System::Registry::{HKEY_CURRENT_USER, RRF_RT_REG_DWORD, RegGetValueW},
    UI::{
        Accessibility::{HCF_HIGHCONTRASTON, HIGHCONTRASTW},
        Controls::{DRAWITEMSTRUCT, MEASUREITEMSTRUCT, ODS_SELECTED, ODT_MENU},
        HiDpi::{GetDpiForWindow, SystemParametersInfoForDpi},
        WindowsAndMessaging::*,
    },
};
use windows_sys::core::{PCWSTR, w};

pub(super) const SETTINGS: usize = 1;
pub(super) const TOGGLE: usize = 2;
pub(super) const RELOAD: usize = 3;
pub(super) const EXIT: usize = 4;
const LABELS: [PCWSTR; 4] = [
    w!("설정"),
    w!("재생 / 일시정지"),
    w!("가사 다시 불러오기"),
    w!("종료"),
];

#[derive(Clone, Copy)]
struct Style {
    font: HFONT,
    inset: i32,
    background: u32,
    text: u32,
    selection: u32,
}

thread_local! {
    static STYLE: Cell<Option<Style>> = const { Cell::new(None) };
}

impl Style {
    fn load(hwnd: HWND) -> Option<Self> {
        unsafe {
            let mut high = HIGHCONTRASTW {
                cbSize: size_of::<HIGHCONTRASTW>() as u32,
                ..Default::default()
            };
            if SystemParametersInfoW(SPI_GETHIGHCONTRAST, high.cbSize, (&raw mut high).cast(), 0)
                == 0
                || high.dwFlags & HCF_HIGHCONTRASTON != 0
            {
                return None;
            }
            let mut light = 1u32;
            let mut bytes = size_of::<u32>() as u32;
            RegGetValueW(
                HKEY_CURRENT_USER,
                w!("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"),
                w!("AppsUseLightTheme"),
                RRF_RT_REG_DWORD,
                null_mut(),
                (&raw mut light).cast(),
                &mut bytes,
            );
            let dpi = GetDpiForWindow(hwnd).max(96);
            let mut metrics = NONCLIENTMETRICSW {
                cbSize: size_of::<NONCLIENTMETRICSW>() as u32,
                ..Default::default()
            };
            if SystemParametersInfoForDpi(
                SPI_GETNONCLIENTMETRICS,
                metrics.cbSize,
                (&raw mut metrics).cast(),
                0,
                dpi,
            ) == 0
            {
                return None;
            }
            let font = CreateFontIndirectW(&metrics.lfMenuFont);
            if font.is_null() {
                return None;
            }
            let dark = light == 0;
            Some(Self {
                font,
                inset: (dpi / 8) as i32,
                background: if dark { 0x202020 } else { 0xfafafa },
                text: if dark { 0xffffff } else { 0x181818 },
                selection: if dark { 0x3e3e3e } else { 0xf8ece0 },
            })
        }
    }
}

pub(super) fn show(hwnd: HWND, point: POINT) {
    unsafe {
        if STYLE.get().is_some() {
            return;
        }
        let menu = CreatePopupMenu();
        if menu.is_null() {
            return;
        }
        let style = Style::load(hwnd);
        let mut brush = null_mut();
        if let Some(style) = style {
            brush = CreateSolidBrush(style.background);
            let info = MENUINFO {
                cbSize: size_of::<MENUINFO>() as u32,
                fMask: MIM_BACKGROUND,
                hbrBack: brush,
                ..Default::default()
            };
            SetMenuInfo(menu, &info);
        }
        STYLE.set(style);
        for (index, label) in LABELS.iter().enumerate() {
            let command = index + 1;
            if command == EXIT {
                AppendMenuW(menu, MF_SEPARATOR, 0, null());
            }
            // Keep the UTF-16 label for accessibility, even when owner drawn.
            let info = MENUITEMINFOW {
                cbSize: size_of::<MENUITEMINFOW>() as u32,
                fMask: MIIM_FTYPE | MIIM_ID | MIIM_STRING,
                fType: if style.is_some() {
                    MFT_OWNERDRAW
                } else {
                    MFT_STRING
                },
                wID: command as u32,
                dwTypeData: label.cast_mut(),
                ..Default::default()
            };
            if InsertMenuItemW(menu, u32::MAX, 1, &info) == 0 {
                AppendMenuW(menu, MF_STRING, command, *label);
            }
        }
        SetForegroundWindow(hwnd);
        let selected = TrackPopupMenu(
            menu,
            TPM_RIGHTBUTTON
                | TPM_RETURNCMD
                | TPM_NONOTIFY
                | TPM_RIGHTALIGN
                | TPM_BOTTOMALIGN
                | TPM_WORKAREA,
            point.x,
            point.y,
            0,
            hwnd,
            null(),
        );
        PostMessageW(hwnd, WM_NULL, 0, 0);
        DestroyMenu(menu);
        if let Some(style) = STYLE.take() {
            DeleteObject(style.font);
            DeleteObject(brush);
        }
        if selected > 0 {
            PostMessageW(hwnd, WM_COMMAND, selected as usize, 0);
        }
    }
}

// SAFETY: called with WM_DRAWITEM or WM_MEASUREITEM's Win32-provided lParam.
pub(super) unsafe fn draw(hwnd: HWND, message: u32, parameter: LPARAM) -> LRESULT {
    let Some(style) = STYLE.get() else {
        return 0;
    };
    if parameter == 0 {
        return 0;
    }
    unsafe {
        if message == WM_MEASUREITEM {
            let row = &mut *(parameter as *mut MEASUREITEMSTRUCT);
            if row.CtlType != ODT_MENU {
                return 0;
            }
            let Some(&label) = LABELS.get(row.itemID.wrapping_sub(1) as usize) else {
                return 0;
            };
            let dc = GetDC(hwnd);
            if dc.is_null() {
                return 0;
            }
            let old = SelectObject(dc, style.font);
            let mut size = RECT::default();
            DrawTextW(
                dc,
                label,
                -1,
                &mut size,
                DT_CALCRECT | DT_SINGLELINE | DT_NOPREFIX,
            );
            row.itemWidth = (size.right + 2 * style.inset) as u32;
            row.itemHeight = (size.bottom + style.inset) as u32;
            SelectObject(dc, old);
            ReleaseDC(hwnd, dc);
        } else {
            let row = &*(parameter as *const DRAWITEMSTRUCT);
            if row.CtlType != ODT_MENU {
                return 0;
            }
            let Some(&label) = LABELS.get(row.itemID.wrapping_sub(1) as usize) else {
                return 0;
            };
            let dc = row.hDC;
            let saved = SaveDC(dc);
            let color = if row.itemState & ODS_SELECTED != 0 {
                style.selection
            } else {
                style.background
            };
            let brush = CreateSolidBrush(color);
            FillRect(dc, &row.rcItem, brush);
            DeleteObject(brush);
            SelectObject(dc, style.font);
            SetBkMode(dc, TRANSPARENT as i32);
            SetTextColor(dc, style.text);
            let mut rect = row.rcItem;
            rect.left += style.inset;
            DrawTextW(
                dc,
                label,
                -1,
                &mut rect,
                DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX,
            );
            RestoreDC(dc, saved);
        }
    }
    1
}
