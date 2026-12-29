//! All SMTC objects live on a dedicated MTA thread. WinRT callbacks only
//! enqueue requests. No apartment waits or media calls run on the UI thread.
mod requests;
mod timeline;

#[cfg(windows)]
mod native;
#[cfg(windows)]
pub use native::{Media, Snapshot};

use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

#[derive(Default)]
struct Inventory {
    count: AtomicUsize,
    spotify: AtomicBool,
}

impl Inventory {
    fn update(&self, supported: usize, has_spotify: bool) {
        self.count.store(supported, Ordering::Relaxed);
        self.spotify.store(has_spotify, Ordering::Relaxed);
    }

    fn supported_count(&self) -> usize {
        self.count.load(Ordering::Relaxed)
    }

    fn has_spotify(&self) -> bool {
        self.spotify.load(Ordering::Relaxed)
    }
}

fn player(id: &str) -> Option<&'static str> {
    let id = id.to_ascii_lowercase();
    if id.contains("spotify") {
        Some("Spotify")
    } else if id.contains("applemusic") || id.contains("itunes") {
        Some("Apple Music")
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::{Inventory, player};

    #[test]
    fn inventory_retains_other_players_when_spotify_exits() {
        let sessions = Inventory::default();
        sessions.update(2, true);
        assert_eq!(sessions.supported_count(), 2);
        assert!(sessions.has_spotify());
        sessions.update(1, false);
        assert_eq!(sessions.supported_count(), 1);
        assert!(!sessions.has_spotify());
        sessions.update(0, false);
        assert_eq!(sessions.supported_count(), 0);
    }

    #[test]
    fn supported_apps_match_store_and_desktop_identifiers() {
        assert_eq!(
            player("SpotifyAB.SpotifyMusic_zpdnekdrzrea0!Spotify"),
            Some("Spotify")
        );
        assert_eq!(
            player("AppleInc.AppleMusic_nzyj5cx40ttqa!App"),
            Some("Apple Music")
        );
        assert_eq!(player("iTunes.exe"), Some("Apple Music"));
        assert_eq!(player("Browser"), None);
    }
}
