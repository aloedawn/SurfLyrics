//! One transparent, premultiplied taskbar bitmap. DirectWrite shapes each
//! distinct line once; animation does not create windows, fonts or layouts.
use windows::{
    Win32::{
        Foundation::{COLORREF, E_FAIL, HWND, POINT, RECT, SIZE},
        Graphics::{
            Direct2D::{Common::*, *},
            DirectWrite::*,
            Dxgi::Common::DXGI_FORMAT_B8G8R8A8_UNORM,
            Gdi::*,
        },
        UI::WindowsAndMessaging::{ULW_ALPHA, UpdateLayeredWindow},
    },
    core::{BOOL, Error, PCWSTR, Result, w},
};
use windows_numerics::Vector2;

const FONT: &[u8] =
    include_bytes!("../../../../windows/SurfLyrics.Windows/Assets/Fonts/PretendardJP-Light.otf");

struct FontRegistration {
    factory: IDWriteFactory5,
    loader: IDWriteInMemoryFontFileLoader,
}

impl Drop for FontRegistration {
    fn drop(&mut self) {
        unsafe {
            let _ = self.factory.UnregisterFontFileLoader(&self.loader);
        }
    }
}

pub(super) struct Renderer {
    collection: IDWriteFontCollection1,
    family: PCWSTR,
    registration: FontRegistration,
    d2d: ID2D1Factory,
}

pub(super) struct Line {
    layout: IDWriteTextLayout,
    pub width: f64,
    height: f32,
}

impl Renderer {
    pub fn new() -> Result<Self> {
        unsafe {
            let d2d: ID2D1Factory = D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, None)?;
            let factory: IDWriteFactory5 = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED)?;
            let loader = factory.CreateInMemoryFontFileLoader()?;
            factory.RegisterFontFileLoader(&loader)?;
            let registration = FontRegistration { factory, loader };
            let factory = &registration.factory;
            // FONT lives in the executable for its entire lifetime. Supplying
            // a COM lifetime owner avoids a second, heap-backed font copy.
            let file = registration.loader.CreateInMemoryFontFileReference(
                factory,
                FONT.as_ptr().cast(),
                FONT.len() as u32,
                &d2d,
            )?;
            let builder = factory.CreateFontSetBuilder()?;
            builder.AddFontFile(&file)?;
            let collection = factory.CreateFontCollectionFromFontSet(&builder.CreateFontSet()?)?;
            // The OTF has both typographic and legacy family names.
            for family in [w!("Pretendard JP"), w!("Pretendard JP Light")] {
                let (mut index, mut exists) = (0, BOOL::default());
                collection.FindFamilyName(family, &mut index, &mut exists)?;
                if exists.as_bool() {
                    return Ok(Self {
                        collection,
                        family,
                        registration,
                        d2d,
                    });
                }
            }
            Err(Error::new(E_FAIL, "Missing Pretendard JP font family"))
        }
    }

    pub fn shape(&self, text: &str, size: f64) -> Result<Line> {
        let size = if text == "♫" { 18.0 } else { size };
        let utf16: Vec<u16> = text.encode_utf16().collect();
        unsafe {
            let factory = &self.registration.factory;
            let format = factory.CreateTextFormat(
                self.family,
                &self.collection,
                DWRITE_FONT_WEIGHT_LIGHT,
                DWRITE_FONT_STYLE_NORMAL,
                DWRITE_FONT_STRETCH_NORMAL,
                size as f32,
                w!("ko-KR"),
            )?;
            format.SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP)?;
            // No trimming, stretching, or fitting to the available tray width.
            let layout = factory.CreateTextLayout(&utf16, &format, 1_048_576.0, 256.0)?;
            let mut metrics = DWRITE_TEXT_METRICS::default();
            layout.GetMetrics(&mut metrics)?;
            Ok(Line {
                layout,
                width: f64::from(metrics.widthIncludingTrailingWhitespace.max(16.0)),
                height: metrics.height,
            })
        }
    }
}

/// Owns a top-down BGRA bitmap and its compatible memory DC.
struct Bitmap {
    dc: HDC,
    bitmap: HBITMAP,
    previous: HGDIOBJ,
}

impl Bitmap {
    fn new(size: SIZE) -> Result<Self> {
        let info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: size.cx,
                biHeight: -size.cy,
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };
        unsafe {
            let bitmap = CreateDIBSection(
                None,
                &info,
                DIB_RGB_COLORS,
                &mut std::ptr::null_mut(),
                None,
                0,
            )?;
            let dc = CreateCompatibleDC(None);
            if dc.is_invalid() {
                let _ = DeleteObject(bitmap.into());
                return Err(Error::new(E_FAIL, "Cannot create taskbar memory DC"));
            }
            let previous = SelectObject(dc, bitmap.into());
            if previous.is_invalid() {
                let _ = DeleteDC(dc);
                let _ = DeleteObject(bitmap.into());
                return Err(Error::new(E_FAIL, "Cannot select taskbar bitmap"));
            }
            Ok(Self {
                dc,
                bitmap,
                previous,
            })
        }
    }
}

impl Drop for Bitmap {
    fn drop(&mut self) {
        unsafe {
            let _ = SelectObject(self.dc, self.previous);
            let _ = DeleteObject(self.bitmap.into());
            let _ = DeleteDC(self.dc);
        }
    }
}

pub(super) struct Surface {
    brush: ID2D1SolidColorBrush,
    target: ID2D1DCRenderTarget,
    bitmap: Bitmap,
    origin: POINT,
    size: SIZE,
    height_dip: f32,
}

impl Surface {
    pub fn new(renderer: &Renderer, bounds: RECT, dpi: u32) -> Result<Self> {
        let origin = POINT {
            x: bounds.left,
            y: bounds.top,
        };
        let size = SIZE {
            cx: bounds.right - bounds.left,
            cy: bounds.bottom - bounds.top,
        };
        let bitmap = Bitmap::new(size)?;
        let props = D2D1_RENDER_TARGET_PROPERTIES {
            r#type: D2D1_RENDER_TARGET_TYPE_SOFTWARE,
            pixelFormat: D2D1_PIXEL_FORMAT {
                format: DXGI_FORMAT_B8G8R8A8_UNORM,
                alphaMode: D2D1_ALPHA_MODE_PREMULTIPLIED,
            },
            dpiX: dpi as f32,
            dpiY: dpi as f32,
            ..Default::default()
        };
        unsafe {
            let target = renderer.d2d.CreateDCRenderTarget(&props)?;
            target.BindDC(
                bitmap.dc,
                &RECT {
                    right: size.cx,
                    bottom: size.cy,
                    ..Default::default()
                },
            )?;
            target.SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
            let color = D2D1_COLOR_F {
                r: 1.0,
                g: 1.0,
                b: 1.0,
                a: 1.0,
            };
            let brush = target.CreateSolidColorBrush(&color, None)?;
            Ok(Self {
                brush,
                target,
                bitmap,
                origin,
                size,
                height_dip: size.cy as f32 * 96.0 / dpi as f32,
            })
        }
    }

    fn rasterize<'a>(&self, layers: impl IntoIterator<Item = (&'a Line, f64, f32)>) -> Result<()> {
        unsafe {
            self.target.BeginDraw();
            self.target.Clear(None);
            for (line, x, opacity) in layers {
                if opacity > 0.0 {
                    let origin = Vector2::new(x as f32, (self.height_dip - line.height) / 2.0);
                    self.brush.SetOpacity(opacity);
                    self.target.DrawTextLayout(
                        origin,
                        &line.layout,
                        &self.brush,
                        D2D1_DRAW_TEXT_OPTIONS_NO_SNAP,
                    );
                }
            }
            self.target.EndDraw(None, None)
        }
    }

    pub fn present<'a>(
        &self,
        hwnd: HWND,
        layers: impl IntoIterator<Item = (&'a Line, f64, f32)>,
    ) -> Result<()> {
        self.rasterize(layers)?;
        unsafe {
            let blend = BLENDFUNCTION {
                BlendOp: AC_SRC_OVER as u8,
                BlendFlags: 0,
                SourceConstantAlpha: 255,
                AlphaFormat: AC_SRC_ALPHA as u8,
            };
            UpdateLayeredWindow(
                hwnd,
                None,
                Some(&self.origin),
                Some(&self.size),
                Some(self.bitmap.dc),
                Some(&POINT::default()),
                COLORREF(0),
                Some(&blend),
                ULW_ALPHA,
            )
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows::Win32::System::Com::{COINIT_APARTMENTTHREADED, CoInitializeEx, CoUninitialize};

    struct Apartment;

    impl Drop for Apartment {
        fn drop(&mut self) {
            unsafe {
                CoUninitialize();
            }
        }
    }

    // Off-screen smoke test. Requires Windows, but never creates an HWND,
    // opens a player, inspects other apps or changes the desktop.
    #[test]
    fn embedded_light_font_is_drawn_with_alpha_at_both_scales() -> Result<()> {
        unsafe {
            CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok()?;
        }
        let _apartment = Apartment;
        let renderer = Renderer::new()?;
        let font = unsafe {
            renderer.collection.GetFontFamily(0)?.GetFirstMatchingFont(
                DWRITE_FONT_WEIGHT_LIGHT,
                DWRITE_FONT_STRETCH_NORMAL,
                DWRITE_FONT_STYLE_NORMAL,
            )?
        };
        assert_eq!(unsafe { font.GetWeight() }, DWRITE_FONT_WEIGHT_LIGHT);
        let long = renderer.shape(&"한국어 日本語 ".repeat(32), 13.0)?;
        assert!(long.width > 1280.0);
        let text = renderer.shape("한국어 日本語", 13.0)?;
        for dpi in [96, 144] {
            let rect = RECT {
                right: 320,
                bottom: 64,
                ..Default::default()
            };
            let surface = Surface::new(&renderer, rect, dpi)?;
            surface.rasterize([(&text, 8.0, 1.0)])?;
            let mut bitmap = BITMAP::default();
            unsafe {
                GdiFlush().ok()?;
                assert_eq!(
                    GetObjectW(
                        surface.bitmap.bitmap.into(),
                        size_of::<BITMAP>() as i32,
                        Some((&raw mut bitmap).cast())
                    ),
                    size_of::<BITMAP>() as i32
                );
            }
            assert!(!bitmap.bmBits.is_null());
            assert_eq!(bitmap.bmBitsPixel, 32);
            let len = (bitmap.bmWidthBytes * bitmap.bmHeight.abs()) as usize;
            // The top-down DIB is alive and GDI has finished writing it.
            let pixels = unsafe { std::slice::from_raw_parts(bitmap.bmBits.cast::<u8>(), len) };
            assert!(pixels.as_chunks::<4>().0.iter().any(|p| p[3] > 0));
            assert!(pixels.as_chunks::<4>().0.iter().any(|p| p[3] == 0));
        }
        Ok(())
    }
}
