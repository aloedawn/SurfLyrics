//! Synchronous C ABI. No borrowed input or caller-owned closure survives a call.
use crate::{Outcome, lrc, spotify, timing};
use std::ffi::c_void;
use std::{ptr, slice, str};

#[repr(C)]
pub struct SLBuffer {
    ptr: *const u8,
    len: usize,
}

impl SLBuffer {
    pub fn json<T: serde::Serialize + ?Sized>(value: &T) -> Self {
        let bytes = serde_json::to_vec(value)
            .unwrap_or_default()
            .into_boxed_slice();
        let len = bytes.len();
        Self {
            ptr: Box::into_raw(bytes).cast(),
            len,
        }
    }
}

// SAFETY: caller returns an unchanged SLBuffer exactly once.
#[unsafe(no_mangle)]
unsafe extern "C" fn sl_free(buffer: SLBuffer) {
    if !buffer.ptr.is_null() {
        let slice = ptr::slice_from_raw_parts_mut(buffer.ptr.cast_mut(), buffer.len);
        unsafe { drop(Box::from_raw(slice)) };
    }
}

unsafe fn string<'a>(data: *const u8, len: usize) -> Option<&'a str> {
    if len == 0 {
        return Some("");
    }
    if data.is_null() || len > 1_000_000 {
        return None;
    }
    str::from_utf8(unsafe { slice::from_raw_parts(data, len) }).ok()
}

pub(crate) type Receiver = unsafe extern "C" fn(*mut c_void, i64, *const u8, usize, usize);

/// Pass already validated lines directly to the caller without encoding another JSON document.
///
/// # Safety
/// The caller must keep context and callback valid for this synchronous call.
/// The receiver may read text bytes only until that callback returns.
pub(crate) unsafe fn emit(
    outcome: Outcome,
    context: *mut c_void,
    callback: Option<Receiver>,
) -> i32 {
    let lines = match outcome {
        Outcome::NotFound => return 0,
        Outcome::Transient => return -1,
        Outcome::Found(lines) => lines,
    };
    let (Some(receive), Ok(count)) = (callback, i32::try_from(lines.len())) else {
        return -1;
    };
    for line in &lines {
        unsafe {
            receive(
                context,
                line.time_ms,
                line.text.as_ptr(),
                line.text.len(),
                lines.len(),
            )
        };
    }
    count
}

#[unsafe(no_mangle)]
unsafe extern "C" fn sl_parse_lrc(
    input: *const u8,
    len: usize,
    context: *mut c_void,
    callback: Option<Receiver>,
) -> i32 {
    let Some(text) = (unsafe { string(input, len) }) else {
        return -1;
    };
    unsafe { emit(Outcome::Found(lrc::parse(text)), context, callback) }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn sl_instrumental(data: *const u8, len: usize) -> bool {
    unsafe { string(data, len) }.is_some_and(lrc::is_instrumental)
}

#[unsafe(no_mangle)]
unsafe extern "C" fn sl_spotify_decode(
    data: *const u8,
    len: usize,
    id: *const u8,
    id_len: usize,
    duration: i64,
    context: *mut c_void,
    callback: Option<Receiver>,
) -> i32 {
    let result = unsafe { string(data, len) }
        .and_then(|v| serde_json::from_str(v).ok())
        .zip(unsafe { string(id, id_len) })
        .map_or(Outcome::Transient, |(v, id)| {
            spotify::decode(&v, id, duration)
        });
    unsafe { emit(result, context, callback) }
}

#[unsafe(no_mangle)]
extern "C" fn sl_next_provider(mask: u8, after: i32) -> i32 {
    crate::next_provider(mask, after).map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
extern "C" fn sl_progress(anchor: i64, elapsed: i64, duration: i64) -> i64 {
    timing::progress(anchor, elapsed, duration)
}

#[unsafe(no_mangle)]
extern "C" fn sl_interval(playing: bool, loading: bool, has: bool, duration: i64, pos: i64) -> i64 {
    timing::sync_interval_ms(playing, loading, has, duration, pos)
}

#[unsafe(no_mangle)]
extern "C" fn sl_position_only(
    playing: bool,
    loading: bool,
    has: bool,
    duration: i64,
    pos: i64,
) -> bool {
    timing::position_only(playing, loading, has, duration, pos)
}
