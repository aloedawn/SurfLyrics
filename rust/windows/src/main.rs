#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(windows)]
mod host;
#[cfg(any(windows, test))]
mod media;
#[cfg(windows)]
mod overlay;
#[cfg(any(windows, test))]
mod providers;
#[cfg(any(windows, test))]
mod runtime;
#[cfg(any(windows, test))]
mod settings;
#[cfg(any(windows, test))]
mod spotify;

#[cfg(windows)]
fn main() -> Result<(), String> {
    host::run()
}

#[cfg(not(windows))]
fn main() {
    eprintln!("The SurfLyrics taskbar app runs on Windows.");
}

#[cfg(all(not(windows), test))]
#[path = "overlay/motion.rs"]
mod motion;
