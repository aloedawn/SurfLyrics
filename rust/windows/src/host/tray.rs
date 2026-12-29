use super::{RETRY_TRAY, TRAY};
use std::io;
use std::ptr::{null, null_mut};
use windows_sys::Win32::{
    Foundation::{HWND, LPARAM, POINT, RECT, WPARAM},
    Graphics::Gdi::*,
    System::LibraryLoader::GetModuleHandleW,
    UI::{Shell::*, WindowsAndMessaging::*},
};

const ICON_ID: u32 = 1;

// V4 sends WM_CONTEXTMENU for keyboard activation, even when the pointer
// is far from the tray. Legacy callbacks send only the mouse event.
pub(super) fn menu_anchor(hwnd: HWND, w: WPARAM, l: LPARAM) -> Option<POINT> {
    let event = l as u32 & 0xffff;
    if (l as u32 >> 16) == ICON_ID && event == WM_CONTEXTMENU {
        let id = NOTIFYICONIDENTIFIER {
            cbSize: size_of::<NOTIFYICONIDENTIFIER>() as u32,
            hWnd: hwnd,
            uID: ICON_ID,
            ..Default::default()
        };
        let mut rect = RECT::default();
        if unsafe { Shell_NotifyIconGetRect(&id, &mut rect) } >= 0 {
            return Some(POINT {
                x: rect.right,
                y: rect.top,
            });
        }
    } else if (l as u32 >> 16) == ICON_ID && event == WM_RBUTTONUP {
        return Some(POINT {
            x: (w as i16).into(),
            y: ((w >> 16) as i16).into(),
        });
    } else if l as u32 != WM_RBUTTONUP || w != ICON_ID as usize {
        return None;
    }
    let mut point = POINT::default();
    (unsafe { GetCursorPos(&mut point) } != 0).then_some(point)
}

pub(super) struct Tray {
    data: NOTIFYICONDATAW,
    visible: bool,
}

impl Tray {
    pub(super) fn new(hwnd: HWND) -> Result<Self, String> {
        let icon = unsafe {
            LoadImageW(
                GetModuleHandleW(null()),
                101usize as _,
                IMAGE_ICON,
                GetSystemMetrics(SM_CXSMICON),
                GetSystemMetrics(SM_CYSMICON),
                LR_DEFAULTCOLOR,
            )
        };
        if icon.is_null() {
            return Err(io::Error::last_os_error().to_string());
        }
        let mut tray = Self {
            data: NOTIFYICONDATAW {
                cbSize: size_of::<NOTIFYICONDATAW>() as u32,
                hWnd: hwnd,
                uID: ICON_ID,
                uCallbackMessage: TRAY,
                uFlags: NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP,
                hIcon: icon,
                szTip: tooltip("SurfLyrics"),
                ..Default::default()
            },
            visible: false,
        };
        tray.restore();
        Ok(tray)
    }

    pub(super) fn restore(&mut self) {
        unsafe {
            KillTimer(self.data.hWnd, RETRY_TRAY);
            self.visible = Shell_NotifyIconW(NIM_ADD, &self.data) != 0
                || Shell_NotifyIconW(NIM_MODIFY, &self.data) != 0;
            if self.visible {
                self.data.Anonymous.uVersion = NOTIFYICON_VERSION_4;
                Shell_NotifyIconW(NIM_SETVERSION, &self.data);
            } else {
                // Explorer may still be starting at login.
                SetTimer(self.data.hWnd, RETRY_TRAY, 3000, None);
            }
        }
    }

    pub(super) fn update(&mut self, title: &str) {
        let tip = tooltip(title);
        if self.data.szTip != tip {
            self.data.szTip = tip;
            if self.visible && unsafe { Shell_NotifyIconW(NIM_MODIFY, &self.data) } == 0 {
                self.restore();
            }
        }
    }

    pub(super) fn visible(&self) -> bool {
        self.visible
    }

    pub(super) fn has_color(&self) -> bool {
        // Only used by --diagnostics. Inspect the actual loaded icon, not the source ICO.
        unsafe {
            let mut info = ICONINFO::default();
            if GetIconInfo(self.data.hIcon, &mut info) == 0 {
                return false;
            }
            let mut colored = false;
            if !info.hbmColor.is_null() {
                let dc = CreateCompatibleDC(null_mut());
                if !dc.is_null() {
                    let mut bmp = BITMAP::default();
                    GetObjectW(
                        info.hbmColor,
                        size_of::<BITMAP>() as i32,
                        (&raw mut bmp).cast(),
                    );
                    let old = SelectObject(dc, info.hbmColor);
                    colored = (0..bmp.bmHeight).any(|y| {
                        (0..bmp.bmWidth).any(|x| {
                            let [r, g, b, _] = GetPixel(dc, x, y).to_le_bytes();
                            r.max(g).max(b) - r.min(g).min(b) > 32
                        })
                    });
                    SelectObject(dc, old);
                    DeleteDC(dc);
                }
                DeleteObject(info.hbmColor);
            }
            DeleteObject(info.hbmMask);
            colored
        }
    }
}

impl Drop for Tray {
    fn drop(&mut self) {
        unsafe {
            KillTimer(self.data.hWnd, RETRY_TRAY);
            Shell_NotifyIconW(NIM_DELETE, &self.data);
            DestroyIcon(self.data.hIcon);
        }
    }
}

fn tooltip(text: &str) -> [u16; 128] {
    let mut tip = [0; 128];
    let mut index = 0;
    for character in text.chars() {
        if index + character.len_utf16() >= tip.len() {
            break;
        }
        index += character.encode_utf16(&mut tip[index..]).len();
    }
    tip
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn tooltip_reserves_a_terminator_without_splitting_surrogate_pairs() {
        let tip = tooltip(&format!("{}🎵", "한".repeat(126)));
        assert_eq!(&tip[126..], &[0, 0]);
        let full = tooltip(&format!("{}🎵", "한".repeat(125)));
        assert_eq!(full[127], 0);
        assert!(String::from_utf16(&full[..127]).unwrap().ends_with('🎵'));
    }
}
