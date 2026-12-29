//! One private duplex pipe per settings process. Overlapped operations sleep
//! until the request completes or that process exits. Nothing polls at idle.
use super::MAX_LINE;
use std::{
    io,
    os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle},
    ptr::{null, null_mut},
    time::{Duration, Instant},
};
use windows_sys::{
    Win32::{
        Foundation::*,
        Security::*,
        Storage::FileSystem::*,
        System::{
            Com::CoCreateGuid, IO::*, Pipes::*, SystemServices::SECURITY_DESCRIPTOR_REVISION,
            Threading::*,
        },
    },
    core::GUID,
};

pub(super) struct Server {
    pub(super) name: String,
    pipe: OwnedHandle,
}

fn check(ok: i32) -> io::Result<()> {
    if ok == 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

// Variable-size Win32 structures require the SID/ACE bytes to follow an
// aligned header. Both buffers live through CreateNamedPipeW.
#[repr(C)]
struct UserBuffer(TOKEN_USER, [u8; SECURITY_MAX_SID_SIZE as usize]);
#[repr(C, align(4))]
struct AclBuffer(
    ACL,
    [u8; size_of::<ACCESS_ALLOWED_ACE>() + SECURITY_MAX_SID_SIZE as usize],
);

impl Server {
    pub(super) fn new() -> io::Result<Self> {
        let mut guid = GUID::default();
        let mut token = null_mut();
        // SAFETY: only current-process user information is used. All handles
        // are private and released by OwnedHandle; the DACL grants only the
        // current user's SID access and rejects remote connections.
        unsafe {
            if CoCreateGuid(&mut guid) < 0 {
                return Err(io::Error::other("GUID"));
            }
            let name = format!(
                "SurfLyrics.Settings.{:08x}{:04x}{:04x}{:016x}",
                guid.data1,
                guid.data2,
                guid.data3,
                u64::from_be_bytes(guid.data4)
            );
            let wide: Vec<u16> = format!(r"\\.\pipe\{name}")
                .encode_utf16()
                .chain([0])
                .collect();

            check(OpenProcessToken(
                GetCurrentProcess(),
                TOKEN_QUERY,
                &mut token,
            ))?;
            let token = OwnedHandle::from_raw_handle(token);
            let mut user = UserBuffer(TOKEN_USER::default(), [0; SECURITY_MAX_SID_SIZE as usize]);
            let mut written = 0;
            check(GetTokenInformation(
                token.as_raw_handle(),
                TokenUser,
                (&raw mut user).cast(),
                size_of::<UserBuffer>() as u32,
                &mut written,
            ))?;
            let mut buffer = AclBuffer(
                ACL::default(),
                [0; size_of::<ACCESS_ALLOWED_ACE>() + SECURITY_MAX_SID_SIZE as usize],
            );
            let acl = (&raw mut buffer).cast::<ACL>();
            check(InitializeAcl(
                acl,
                size_of::<AclBuffer>() as u32,
                ACL_REVISION,
            ))?;
            check(AddAccessAllowedAce(
                acl,
                ACL_REVISION,
                GENERIC_ALL,
                user.0.User.Sid,
            ))?;
            let mut descriptor = SECURITY_DESCRIPTOR::default();
            let sd = (&raw mut descriptor).cast();
            check(InitializeSecurityDescriptor(
                sd,
                SECURITY_DESCRIPTOR_REVISION,
            ))?;
            check(SetSecurityDescriptorDacl(sd, 1, acl, 0))?;
            let security = SECURITY_ATTRIBUTES {
                nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
                lpSecurityDescriptor: sd,
                bInheritHandle: 0,
            };
            let raw = CreateNamedPipeW(
                wide.as_ptr(),
                PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
                PIPE_TYPE_BYTE | PIPE_REJECT_REMOTE_CLIENTS,
                1,
                MAX_LINE as u32,
                MAX_LINE as u32,
                0,
                &security,
            );
            if raw == INVALID_HANDLE_VALUE {
                return Err(io::Error::last_os_error());
            }
            Ok(Self {
                name,
                pipe: OwnedHandle::from_raw_handle(raw),
            })
        }
    }

    pub(super) fn serve(self, child: OwnedHandle, pid: u32, handle: impl Fn(&[u8]) -> Vec<u8>) {
        let session = Session {
            pipe: self.pipe,
            child,
        };
        while session.running() {
            // SAFETY: run_io owns the OVERLAPPED and both handles until completion.
            let connected =
                session.run_io(INFINITE, |pipe, op| unsafe { ConnectNamedPipe(pipe, op) });
            if let Err(error) = connected {
                match error.raw_os_error().map(|code| code as u32) {
                    Some(ERROR_PIPE_CONNECTED) => {}
                    Some(ERROR_NO_DATA) => {}
                    _ => break,
                }
            }
            let mut client = 0;
            // SAFETY: PID output is live and pipe is the server end.
            let known_client = unsafe {
                GetNamedPipeClientProcessId(session.pipe.as_raw_handle(), &mut client) != 0
            };
            if known_client && client == pid && session.running() {
                let _ = session.exchange(&handle);
            }
            // SAFETY: outstanding reads/writes are complete or drained.
            unsafe {
                DisconnectNamedPipe(session.pipe.as_raw_handle());
            }
        }
    }
}

struct Session {
    pipe: OwnedHandle,
    child: OwnedHandle,
}

impl Session {
    fn running(&self) -> bool {
        // SAFETY: child is a duplicate of the launched process handle.
        unsafe { WaitForSingleObject(self.child.as_raw_handle(), 0) == WAIT_TIMEOUT }
    }

    fn run_io(
        &self,
        timeout_ms: u32,
        start: impl FnOnce(HANDLE, *mut OVERLAPPED) -> i32,
    ) -> io::Result<u32> {
        let pipe = self.pipe.as_raw_handle();
        // SAFETY: op, event and all caller buffers stay alive until the
        // operation completes, including when process exit races completion.
        unsafe {
            let event = CreateEventW(null(), 1, 0, null());
            if event.is_null() {
                return Err(io::Error::last_os_error());
            }
            let event = OwnedHandle::from_raw_handle(event);
            let mut op = OVERLAPPED {
                hEvent: event.as_raw_handle(),
                ..Default::default()
            };
            let mut bytes = 0;
            let op_ptr = &raw mut op;
            if start(pipe, op_ptr) == 0 {
                let error = io::Error::last_os_error();
                if error.raw_os_error() != Some(ERROR_IO_PENDING as i32) {
                    return Err(error);
                }
                let handles = [event.as_raw_handle(), self.child.as_raw_handle()];
                let wait = WaitForMultipleObjects(2, handles.as_ptr(), 0, timeout_ms);
                if wait != WAIT_OBJECT_0 {
                    CancelIoEx(pipe, op_ptr);
                    GetOverlappedResult(pipe, op_ptr, &mut bytes, 1);
                    return Err(io::ErrorKind::Interrupted.into());
                }
            }
            check(GetOverlappedResult(pipe, op_ptr, &mut bytes, 1))?;
            Ok(bytes)
        }
    }

    fn read(&self, chunk: &mut [u8], ms: u32) -> io::Result<usize> {
        // SAFETY: chunk remains borrowed until run_io returns.
        self.run_io(ms, |h, op| unsafe {
            ReadFile(h, chunk.as_mut_ptr(), chunk.len() as u32, null_mut(), op)
        })
        .map(|n| n as usize)
    }

    fn exchange(&self, handle: &impl Fn(&[u8]) -> Vec<u8>) -> io::Result<()> {
        let end = Instant::now() + Duration::from_secs(45);
        let mut line = Vec::new();
        let mut chunk = [0; 1024];
        loop {
            let ms = end.saturating_duration_since(Instant::now()).as_millis() as u32;
            if ms == 0 {
                return Err(io::ErrorKind::TimedOut.into());
            }
            let count = self.read(&mut chunk, ms)?;
            if count == 0 {
                return Err(io::ErrorKind::UnexpectedEof.into());
            }
            let input = &chunk[..count];
            let copied = input.iter().position(|&b| b == b'\n').unwrap_or(count);
            if line.len() + copied > MAX_LINE {
                return Err(io::ErrorKind::InvalidData.into());
            }
            line.extend_from_slice(&input[..copied]);
            if copied != count {
                break;
            }
        }
        let mut response = handle(&line);
        if response.len() > MAX_LINE {
            return Err(io::ErrorKind::InvalidData.into());
        }
        response.push(b'\n');
        // SAFETY: response storage is valid through completion.
        let sent = self.run_io(5000, |h, op| unsafe {
            WriteFile(h, response.as_ptr(), response.len() as u32, null_mut(), op)
        })?;
        if sent as usize != response.len() {
            return Err(io::ErrorKind::WriteZero.into());
        }
        // DisconnectNamedPipe would discard unread bytes. The WinUI client
        // closes after reading one reply. Wait for EOF with a finite deadline.
        let _ = self.read(&mut chunk[..1], 5000);
        Ok(())
    }
}
