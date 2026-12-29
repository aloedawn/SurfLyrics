# Development

## Build & Run

Install stable Rust with Cargo and the `aarch64-apple-darwin` target. With rustup, run `rustup target add aarch64-apple-darwin`. The Xcode build phase finds Cargo in `$CARGO_HOME/bin`, `~/.cargo/bin`, Homebrew, or PATH. First builds need access to the locked crates. Xcode invokes Cargo on each build so edits under `rust/core/src/` trigger incremental compilation. Cargo puts the optimized static library in the target's intermediate directory. The installed app needs no Rust toolchain.

Open `SurfLyrics.xcodeproj` in Xcode 27. The `SurfLyrics` scheme builds the menu-bar app for macOS 27 on Apple Silicon with Hardened Runtime enabled (non-sandboxed, direct Apple Events and direct Spotify connection management).

## Icons

Edit `SurfLyrics/AppIcon.icon` in Icon Composer. It uses editable SVG layers and native Liquid Glass materials. Xcode compiles the icon into `SurfLyrics.app`. The PNG in `docs/assets/surflyrics.png` is a README preview, not a runtime asset.

## Architecture

### Rust core and Swift integration
- `rust/core` owns LRC parsing, candidate selection, Spotify payload validation, LRCLIB and Musixmatch request and response handling, provider order, per-source cache keys and expiry, and playback timing. The Windows branch links the crate directly. Keep the crate, its lockfile and the C headers identical on both branches.
- Swift calls the C interface in `rust/core/include/SurfCore.h`. Return lyric lines through synchronous callbacks. Copy each borrowed UTF-8 slice before the callback returns. Release every owned `SLBuffer` with `sl_free`. Positive cache entries hold a retained Swift value until eviction, invalidation or teardown.
- The macOS host owns AppKit and SwiftUI, Apple Events, URLSession, Spotify lifecycle and playback notifications. The core has no UI, network or OS callbacks running in the background.

### Playback & Scheduling
- `AppleEventClient` and `AppleEventPlayerProbe` query Spotify and Apple Music directly via `NSAppleEventDescriptor.sendEvent` (no `NSAppleScript` / OSA component loading). Synced playback polls use a 1-property position-only fast path (`pPos`), falling back to the 3-property fast path (`pPlS`, `pPos`, track key) on seek/drift, stall, or near end-of-track, and full metadata on track change or player events.
- `PlaybackCoordinator` merges concurrent refresh requests. `PlaybackClock` projects position from monotonic time. `PlaybackScheduler` schedules a single next-line timer and a correction timer. Stale callbacks cannot fire after a seek or cancellation.
- A line change can check position after 1.5 seconds without a sample. Ordinary synced playback corrects every 2 seconds, loading every 5 seconds, and paused or unsynced playback at most 15 seconds apart. End-of-track and retry deadlines adjust the schedule.
- With no supported player running, both timers stop. Workspace events and distributed notifications wake the app.
- `LyricsCoordinator` discards late replies and retries a transient failure after 30 seconds through the existing sync timer. Individual provider cooldowns remain in force.

### Lyrics & Connection
- `LyricsService` applies `LyricsProvider` order (`spotifyClient` → `lrclib` → `musixmatch`), using `LyricsCache` across all providers (caching `.found` and confirmed `.notFound`, never `.transientFailure`). Manual reloads invalidate cached entries for the current track.
- `SpotifyClientConnection` prepares the local `127.0.0.1:43827` connection directly through `SpotifyConnectionLauncher` (validating loopback-only listening via `/usr/sbin/lsof`) and restores playback via direct Apple Events (`SpotifyPlaybackRestorer`).
- `SpotifyClientBridge.js` discovers Rspack/Webpack chunk runtimes by unique source signatures, caches the validated client privately via a non-enumerable `Symbol.for` entry on `globalThis`, and falls back to full discovery if the cached client becomes stale.
- `SpotifyClientLyricsClient` reuses `SpotifyClientEndpoint.sharedSession`, caches the validated WebSocket debugger URL, and invalidates/retries once on stale socket failures.
- `SharedRequest` coalesces concurrent Musixmatch token refreshes and Spotify metadata lookups.

## Checks

```sh
node --test scripts/spotify-client-bridge.test.mjs
for script in scripts/*.sh; do bash -n "$script" || exit 1; done
cargo test --locked --manifest-path rust/core/Cargo.toml
cargo clippy --locked --manifest-path rust/core/Cargo.toml --all-targets -- -D warnings
xcodebuild test -project SurfLyrics.xcodeproj -scheme SurfLyrics -destination 'platform=macOS'
```

### Repeatable performance comparison

Run `python3 scripts/benchmark-core.py --runs 7` in a checkout with Git history. The script compiles the Swift baseline (`93fab38`, configurable with `--baseline`) and the current Swift/Rust implementation with optimizations. Each run processes 2,000 synthetic tracks per scenario, including a cache hit and 192 line lookups per track. The search scenario uses 16 candidates. It alternates process order, checks the results and reports CPU time, wall time and peak RSS in JSON. Peak RSS includes process startup and fixture creation. The timed loop excludes them. This benchmark does not exercise the UI, players, network or idle wakeups.

## Packaging & Release (GitHub / Homebrew)

```sh
# Local development-signed build check (no notarization):
SURFLYRICS_SIGNING_MODE=development bash scripts/package-app.sh

# Public Developer ID + Xcode notarized DMG (default):
bash scripts/package-app.sh

# Optional: notarize via notarytool keychain profile instead of Xcode upload:
SURFLYRICS_NOTARY_PROFILE="<keychain-profile>" bash scripts/package-app.sh

# Developer ID export without notarization:
SURFLYRICS_NOTARIZE_MODE=none bash scripts/package-app.sh

# Full release (tests, DMG, GitHub Release, aloedawn/homebrew-tap Cask update):
bash scripts/release.sh
```

`scripts/ExportOptions.plist` and `scripts/ExportOptionsNotarize.plist` use `method = developer-id`, `signingStyle = automatic`, and `teamID = 2RDF6J3XVV`. `SURFLYRICS_NOTARIZE_MODE` supports `xcode` (default for `developer-id`), `notarytool`, or `none`. `scripts/render-cask.sh` generates `Casks/surflyrics.rb` for `aloedawn/homebrew-tap` (`depends_on arch: :arm64`, `depends_on macos: :golden_gate`).
