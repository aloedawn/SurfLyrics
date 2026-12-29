//! Windows discovery and activation. Only a Spotify main window belonging to this
//! session and the resolved installation is eligible for a user-approved restart.
use super::{PORT, Port};
use std::{
    env,
    ffi::OsString,
    mem::size_of,
    os::windows::ffi::OsStringExt,
    path::{Path, PathBuf},
    process::Command,
};
use windows::{
    Management::Deployment::PackageManager,
    Win32::{
        Foundation::{CloseHandle, ERROR_INSUFFICIENT_BUFFER, HANDLE, HWND, LPARAM, WAIT_OBJECT_0},
        NetworkManagement::IpHelper::{
            GetExtendedTcpTable, MIB_TCP6ROW_OWNER_PID, MIB_TCPROW_OWNER_PID,
            TCP_TABLE_OWNER_PID_LISTENER,
        },
        Networking::WinSock::{AF_INET, AF_INET6},
        System::{
            Com::{CLSCTX_ALL, CoCreateInstance},
            RemoteDesktop::ProcessIdToSessionId,
            Threading::{
                GetCurrentProcessId, OpenProcess, PROCESS_NAME_WIN32,
                PROCESS_QUERY_LIMITED_INFORMATION, PROCESS_SYNCHRONIZE, PROCESS_TERMINATE,
                QueryFullProcessImageNameW, TerminateProcess, WaitForSingleObject,
            },
            WinRT::{RO_INIT_MULTITHREADED, RoInitialize, RoUninitialize},
        },
        UI::{
            Shell::{AO_NONE, ApplicationActivationManager, IApplicationActivationManager},
            WindowsAndMessaging::{
                EnumWindows, GW_OWNER, GetWindow, GetWindowThreadProcessId, IsWindowVisible,
            },
        },
    },
    core::{BOOL, HSTRING, PWSTR},
};

struct Apartment(bool);
impl Apartment {
    fn enter() -> Self {
        // A caller may already have initialized an STA. Balance only our successful calls.
        Self(unsafe { RoInitialize(RO_INIT_MULTITHREADED).is_ok() })
    }
}
impl Drop for Apartment {
    fn drop(&mut self) {
        if self.0 {
            unsafe { RoUninitialize() };
        }
    }
}

struct Process(HANDLE);
impl Drop for Process {
    fn drop(&mut self) {
        unsafe {
            let _ = CloseHandle(self.0);
        }
    }
}

fn session(pid: u32) -> Option<u32> {
    let mut id = 0;
    unsafe { ProcessIdToSessionId(pid, &mut id) }.ok()?;
    Some(id)
}

fn spotify_process(pid: u32, for_restart: bool) -> Option<(Process, PathBuf)> {
    let access = if for_restart {
        PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_TERMINATE | PROCESS_SYNCHRONIZE
    } else {
        PROCESS_QUERY_LIMITED_INFORMATION
    };
    let process = Process(unsafe { OpenProcess(access, false, pid) }.ok()?);
    if session(pid)? != session(unsafe { GetCurrentProcessId() })? {
        return None;
    }
    let mut image = vec![0u16; 32768];
    let mut length = image.len() as u32;
    unsafe {
        QueryFullProcessImageNameW(
            process.0,
            PROCESS_NAME_WIN32,
            PWSTR(image.as_mut_ptr()),
            &mut length,
        )
    }
    .ok()?;
    let exe = PathBuf::from(OsString::from_wide(&image[..length as usize]));
    exe.file_name()?
        .eq_ignore_ascii_case("Spotify.exe")
        .then_some((process, exe))
}

// Both owner-PID table formats contain a DWORD count followed by DWORD-aligned rows.
fn listeners(family: u16) -> Option<Vec<u32>> {
    let mut words = vec![0u32; 1024];
    for _ in 0..3 {
        let mut bytes = (words.len() * size_of::<u32>()) as u32;
        let status = unsafe {
            GetExtendedTcpTable(
                Some(words.as_mut_ptr().cast()),
                &mut bytes,
                false,
                u32::from(family),
                TCP_TABLE_OWNER_PID_LISTENER,
                0,
            )
        };
        if status == 0 {
            return Some(words);
        }
        if status != ERROR_INSUFFICIENT_BUFFER.0 || bytes > 16 * 1024 * 1024 {
            return None;
        }
        words.resize((bytes as usize).div_ceil(4), 0);
    }
    None
}

pub(super) fn port() -> Port {
    let mut state = Port::Free;
    macro_rules! inspect {
        ($family:expr, $row:ty, $address:expr) => {{
            let Some(words) = listeners($family.0) else {
                return Port::Occupied;
            };
            // SAFETY: The IP Helper owner-PID rows have only integer fields, alignment
            // of a DWORD, and every element is fully inside this initialized buffer.
            let rows = unsafe { words[1..].align_to::<$row>() }.1;
            let Some(rows) = rows.get(..words[0] as usize) else {
                return Port::Occupied;
            };
            for row in rows {
                if u16::from_be(row.dwLocalPort as u16) != PORT {
                    continue;
                }
                if !$address(row) {
                    return Port::Exposed;
                }
                if !matches!(state, Port::Occupied) {
                    state = if spotify_process(row.dwOwningPid, false).is_some() {
                        Port::Spotify
                    } else {
                        Port::Occupied
                    };
                }
            }
        }};
    }
    inspect!(
        AF_INET,
        MIB_TCPROW_OWNER_PID,
        |row: &MIB_TCPROW_OWNER_PID| {
            std::net::Ipv4Addr::from(row.dwLocalAddr.to_ne_bytes()) == std::net::Ipv4Addr::LOCALHOST
        }
    );
    inspect!(
        AF_INET6,
        MIB_TCP6ROW_OWNER_PID,
        |row: &MIB_TCP6ROW_OWNER_PID| { std::net::Ipv6Addr::from(row.ucLocalAddr).is_loopback() }
    );
    state
}

unsafe extern "system" fn collect_windows(window: HWND, ctx: LPARAM) -> BOOL {
    if unsafe { IsWindowVisible(window).as_bool() && GetWindow(window, GW_OWNER).is_err() } {
        let mut pid = 0;
        unsafe {
            GetWindowThreadProcessId(window, Some(&mut pid));
        }
        // EnumWindows invokes the callback synchronously on this thread.
        let pids = unsafe { &mut *(ctx.0 as *mut Vec<u32>) };
        if pid != 0 && !pids.contains(&pid) {
            pids.push(pid);
        }
    }
    BOOL(1)
}

pub(super) struct Installation {
    exe: PathBuf,
    app_id: Option<HSTRING>,
    running_pid: Option<u32>,
}

impl Installation {
    pub(super) fn store() -> Option<Self> {
        let _apartment = Apartment::enter();
        let packages = PackageManager::new()
            .ok()?
            .FindPackagesByUserSecurityId(&HSTRING::new())
            .ok()?;
        for package in packages {
            let Ok(id) = package.Id() else { continue };
            if id
                .Name()
                .ok()
                .as_ref()
                .is_none_or(|s| s != "SpotifyAB.SpotifyMusic")
            {
                continue;
            }
            let directory = package.InstalledPath().ok()?;
            return Some(Self {
                exe: PathBuf::from(directory.to_os_string()).join("Spotify.exe"),
                app_id: Some(format!("{}!Spotify", id.FamilyName().ok()?).into()),
                running_pid: None,
            });
        }
        None
    }

    pub(super) fn find() -> Option<Self> {
        let mut pids: Vec<u32> = Vec::new();
        unsafe {
            EnumWindows(
                Some(collect_windows),
                LPARAM(std::ptr::from_mut(&mut pids) as isize),
            )
        }
        .ok()?;
        let mut candidates = pids
            .into_iter()
            .filter_map(|pid| spotify_process(pid, false).map(|(_, path)| (pid, path)));
        if let Some((pid, exe)) = candidates.next() {
            if candidates.next().is_some() {
                // Ambiguous installation, never terminate either process.
                return None;
            }
            if exe
                .components()
                .any(|c| c.as_os_str().eq_ignore_ascii_case("WindowsApps"))
            {
                let mut store = Self::store()?;
                if !same_image(&store.exe, &exe) {
                    return None;
                }
                store.running_pid = Some(pid);
                return Some(store);
            }
            return Some(Self {
                exe,
                app_id: None,
                running_pid: Some(pid),
            });
        }
        if let Some(exe) = env::var_os("APPDATA")
            .map(|path| PathBuf::from(path).join("Spotify").join("Spotify.exe"))
            .filter(|path| path.is_file())
        {
            return Some(Self {
                exe,
                app_id: None,
                running_pid: None,
            });
        }
        Self::store()
    }

    pub(super) fn stop(&self, pid: u32, cancelled: &dyn Fn() -> bool) -> Result<bool, ()> {
        // Recheck the image on the very same handle that will be used for shutdown.
        let (process, exe) = spotify_process(pid, true).ok_or(())?;
        if !same_image(&self.exe, &exe) || cancelled() {
            return Err(());
        }
        unsafe {
            TerminateProcess(process.0, 0).map_err(|_| ())?;
            Ok(WaitForSingleObject(process.0, 5000) == WAIT_OBJECT_0)
        }
    }

    pub(super) fn running_pid(&self) -> Option<u32> {
        self.running_pid
    }

    pub(super) fn start(&self, with_connection: bool, cancelled: &dyn Fn() -> bool) -> Option<u32> {
        let mut args = Vec::new();
        if with_connection {
            args.push("--remote-debugging-address=127.0.0.1".to_owned());
            args.push(format!("--remote-debugging-port={PORT}"));
        }
        match &self.app_id {
            Some(app_id) => {
                let _apartment = Apartment::enter();
                let manager: IApplicationActivationManager =
                    unsafe { CoCreateInstance(&ApplicationActivationManager, None, CLSCTX_ALL) }
                        .ok()?;
                if with_connection && cancelled() {
                    return None;
                }
                unsafe {
                    manager.ActivateApplication(app_id, &HSTRING::from(args.join(" ")), AO_NONE)
                }
                .ok()
            }
            None if with_connection && cancelled() => None,
            None => Some(Command::new(&self.exe).args(args).spawn().ok()?.id()),
        }
    }
}

fn same_image(expected: &Path, actual: &Path) -> bool {
    expected
        .as_os_str()
        .eq_ignore_ascii_case(actual.as_os_str())
}
