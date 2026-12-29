//! A small per-provider LRU. Successful matches can follow stable track IDs
//! across translations. A negative hit only rules out the exact query.
use std::collections::VecDeque;

use crate::Track;

struct Entry<T> {
    provider: u8,
    track: Track,
    value: T,
}

fn same_recording(a: &Track, b: &Track) -> bool {
    match (&a.spotify_id, &b.spotify_id) {
        (Some(x), Some(y)) if !x.is_empty() => a.player == b.player && x == y,
        _ => a == b,
    }
}

pub struct Cache<T> {
    capacity: usize,
    negative_ttl_ms: u64,
    found: VecDeque<Entry<T>>,
    missing: VecDeque<Entry<u64>>,
}

impl<T> Cache<T> {
    pub fn new(capacity: usize, negative_ttl_ms: u64) -> Self {
        Self {
            capacity: capacity.max(1),
            negative_ttl_ms,
            found: VecDeque::new(),
            missing: VecDeque::new(),
        }
    }

    /// None = uncached, Some(None) = confirmed missing. Never insert transient failures.
    pub fn get(&mut self, provider: u8, track: &Track, now_ms: u64) -> Option<Option<T>>
    where
        T: Clone,
    {
        self.lookup(provider, track, now_ms).map(|v| v.cloned())
    }

    fn lookup(&mut self, provider: u8, track: &Track, now_ms: u64) -> Option<Option<&T>> {
        if let Some(index) = self
            .found
            .iter()
            .position(|entry| entry.provider == provider && same_recording(&entry.track, track))
        {
            let hit = self.found.remove(index)?;
            self.found.push_back(hit);
            return Some(self.found.back().map(|e| &e.value));
        }
        let index = self
            .missing
            .iter()
            .position(|entry| entry.provider == provider && entry.track == *track)?;
        let hit = self.missing.remove(index)?;
        if hit.value <= now_ms {
            return None;
        }
        self.missing.push_back(hit);
        Some(None)
    }

    pub fn put(&mut self, provider: u8, track: &Track, now_ms: u64, value: Option<T>) {
        self.missing
            .retain(|e| e.value > now_ms && !(e.provider == provider && e.track == *track));
        if let Some(value) = value {
            self.found
                .retain(|e| !(e.provider == provider && same_recording(&e.track, track)));
            if self.found.len() >= self.capacity {
                self.found.pop_front();
            }
            self.found.push_back(Entry {
                provider,
                track: track.clone(),
                value,
            });
        } else if self.negative_ttl_ms != 0 {
            if self.missing.len() >= self.capacity {
                self.missing.pop_front();
            }
            self.missing.push_back(Entry {
                provider,
                track: track.clone(),
                value: now_ms.saturating_add(self.negative_ttl_ms),
            });
        }
    }

    /// Remove both kinds of entries for every provider, including localized queries.
    pub fn invalidate(&mut self, track: &Track) {
        self.found.retain(|e| !same_recording(&e.track, track));
        self.missing.retain(|e| !same_recording(&e.track, track));
    }
}

// The Mac stores a retained, immutable Swift box in each positive entry. Rust
// never dereferences it. Hits reuse the original Swift array without conversion.
#[cfg(target_os = "macos")]
mod ffi {
    use super::*;
    use std::ffi::c_void;
    use std::ptr;

    type Store = Cache<OwnedLyrics>;

    struct OwnedLyrics {
        ptr: *mut c_void,
        generation: u64,
        release: extern "C" fn(*mut c_void),
    }

    impl Drop for OwnedLyrics {
        fn drop(&mut self) {
            (self.release)(self.ptr);
        }
    }

    #[repr(C)]
    pub struct Hit {
        value: *mut c_void,
        found: bool,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct Text {
        pub ptr: *const u8,
        pub len: usize,
    }

    impl Text {
        // SAFETY: the caller keeps the bytes initialized during this call.
        unsafe fn decode(self) -> Option<String> {
            if self.len == 0 {
                return Some(String::new());
            }
            if self.ptr.is_null() || self.len > isize::MAX as usize {
                return None;
            }
            let bytes = unsafe { std::slice::from_raw_parts(self.ptr, self.len) };
            std::str::from_utf8(bytes).ok().map(str::to_owned)
        }
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct TrackView {
        pub player: Text,
        pub source_id: Text,
        pub title: Text,
        pub artist: Text,
        pub album: Text,
        pub duration_ms: i64,
    }

    impl TrackView {
        // SAFETY: each field is a borrowed, length-delimited UTF-8 buffer.
        unsafe fn decode(self) -> Option<Track> {
            unsafe {
                let id = self.source_id.decode()?;
                Some(Track {
                    player: self.player.decode()?,
                    title: self.title.decode()?,
                    artist: self.artist.decode()?,
                    album: self.album.decode()?,
                    duration_ms: self.duration_ms,
                    spotify_id: (!id.is_empty()).then_some(id),
                })
            }
        }
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn sl_cache_new(capacity: usize, negative_ttl_ms: u64) -> *mut c_void {
        Box::into_raw(Box::new(Store::new(capacity, negative_ttl_ms))).cast()
    }

    /// # Safety
    /// cache is null or the unique live handle returned by sl_cache_new.
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn sl_cache_free(cache: *mut c_void) {
        if !cache.is_null() {
            drop(unsafe { Box::from_raw(cache.cast::<Store>()) });
        }
    }

    /// # Safety
    /// Exclusive cache access and a valid borrowed key for the duration of the call.
    /// The returned pointer is borrowed until the next operation on the cache.
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn sl_cache_get(
        cache: *mut c_void,
        provider: u8,
        key: TrackView,
        now_ms: u64,
    ) -> Hit {
        let store = unsafe { cache.cast::<Store>().as_mut() };
        let track = unsafe { key.decode() };
        let result = store
            .zip(track)
            .and_then(|(s, t)| s.lookup(provider, &t, now_ms));
        Hit {
            value: result
                .flatten()
                .map_or(ptr::null_mut(), |lyrics| lyrics.ptr),
            found: result.is_some(),
        }
    }

    /// # Safety
    /// Exclusive cache access and a valid borrowed key. Non-null lyrics must
    /// own one reference; release must be valid until the cache is freed and
    /// may neither unwind nor access this cache.
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn sl_cache_put(
        cache: *mut c_void,
        provider: u8,
        key: TrackView,
        now_ms: u64,
        generation: u64,
        lyrics: *mut c_void,
        release: extern "C" fn(*mut c_void),
    ) {
        // Take ownership first so validation failures also release the reference.
        let value = (!lyrics.is_null()).then(|| OwnedLyrics {
            ptr: lyrics,
            generation,
            release,
        });
        let Some(store) = (unsafe { cache.cast::<Store>().as_mut() }) else {
            return;
        };
        let Some(track) = (unsafe { key.decode() }) else {
            return;
        };
        // Distinct localized queries for one ID may finish in either order.
        // Keep an older success only if no newer success was committed.
        if store.found.iter().any(|e| {
            e.provider == provider
                && same_recording(&e.track, &track)
                && e.value.generation > generation
        }) {
            return;
        }
        store.put(provider, &track, now_ms, value);
    }

    /// # Safety
    /// Exclusive cache access and a valid borrowed key for the duration of the call.
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn sl_cache_invalidate(cache: *mut c_void, key: TrackView) {
        let store = unsafe { cache.cast::<Store>().as_mut() };
        if let (Some(store), Some(track)) = (store, unsafe { key.decode() }) {
            store.invalidate(&track);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn track(title: &str) -> Track {
        Track {
            player: "Spotify".into(),
            title: title.into(),
            ..Default::default()
        }
    }

    #[test]
    fn lru_hit_protects_entry_and_negative_pressure_does_not_evict_positive() {
        let mut c = Cache::new(2, 50);
        let (a, b, d) = (track("A"), track("B"), track("D"));
        c.put(0, &a, 0, Some(1));
        c.put(0, &b, 0, Some(2));
        assert_eq!(c.get(0, &a, 0), Some(Some(1)));
        c.put(0, &d, 0, Some(3));
        assert_eq!(c.get(0, &b, 0), None);
        for key in [&a, &b, &d] {
            c.put(1, key, 0, None);
        }
        assert_eq!(c.get(1, &a, 49), None);
        assert_eq!(c.get(1, &b, 49), Some(None));
        assert_eq!(c.get(1, &b, 50), None);
        assert_eq!(c.get(0, &a, 50), Some(Some(1)));
        assert_eq!(c.get(0, &d, 50), Some(Some(3)));
    }

    #[test]
    fn stable_id_shares_only_positives_and_invalidation_clears_every_provider() {
        let mut c = Cache::new(8, 100);
        let local = Track {
            spotify_id: Some("ID".into()),
            ..track("제목")
        };
        let canonical = Track {
            title: "Original".into(),
            ..local.clone()
        };
        let other_player = Track {
            player: "Other".into(),
            ..local.clone()
        };
        c.put(0, &local, 0, None);
        c.put(1, &local, 0, Some("fallback"));
        c.put(2, &other_player, 0, Some("independent"));
        assert_eq!(c.get(0, &canonical, 1), None);
        assert_eq!(c.get(0, &local, 1), Some(None));
        assert_eq!(c.get(1, &canonical, 1), Some(Some("fallback")));
        assert_eq!(c.get(1, &other_player, 1), None);
        c.invalidate(&canonical);
        assert_eq!(c.get(0, &local, 2), None);
        assert_eq!(c.get(1, &local, 2), None);
        assert_eq!(c.get(2, &other_player, 2), Some(Some("independent")));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn ffi_releases_exactly_once_even_for_late_replies_and_bad_keys() {
        use super::ffi::*;
        use std::{cell::Cell, ffi::c_void, rc::Rc};
        extern "C" fn release(ptr: *mut c_void) {
            // SAFETY: each non-null pointer below transfers one strong reference.
            let count = unsafe { Rc::from_raw(ptr.cast::<Cell<usize>>()) };
            count.set(count.get() + 1);
        }
        let count = Rc::new(Cell::new(0_usize));
        let c = sl_cache_new(1, 100);
        let put = |name: &[u8], generation| {
            let ptr = Rc::into_raw(count.clone()).cast_mut().cast();
            let empty = Text {
                ptr: std::ptr::null(),
                len: 0,
            };
            let key = TrackView {
                player: empty,
                source_id: empty,
                artist: empty,
                album: empty,
                duration_ms: 0,
                title: Text {
                    ptr: name.as_ptr(),
                    len: name.len(),
                },
            };
            // SAFETY: synchronous access to a live handle and slices.
            unsafe { sl_cache_put(c, 0, key, 0, generation, ptr, release) };
        };
        let key = b"A";
        put(key, 2);
        put(key, 1);
        put(&[0xff], 3);
        assert_eq!(count.get(), 2);
        put(key, 4);
        assert_eq!(count.get(), 3);
        put(b"B", 5);
        assert_eq!(count.get(), 4);
        // SAFETY: this is the sole owner of the cache.
        unsafe { sl_cache_free(c) };
        assert_eq!(count.get(), 5);
        assert_eq!(Rc::strong_count(&count), 1);
    }
}
