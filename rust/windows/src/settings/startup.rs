use std::{
    io,
    os::windows::ffi::OsStrExt,
    path::Path,
    ptr::{null, null_mut},
};
use windows_sys::{
    Win32::{
        Foundation::{ERROR_FILE_NOT_FOUND, ERROR_SUCCESS},
        System::Registry::*,
    },
    core::{PCWSTR, w},
};

const KEY: PCWSTR = w!("Software\\Microsoft\\Windows\\CurrentVersion\\Run");
const NAME: PCWSTR = w!("SurfLyrics");

struct Key(HKEY);

impl Drop for Key {
    fn drop(&mut self) {
        // SAFETY: a Key owns the handle from RegOpenKeyExW/RegCreateKeyExW.
        unsafe {
            RegCloseKey(self.0);
        }
    }
}

#[derive(PartialEq)]
struct Value {
    kind: REG_VALUE_TYPE,
    data: Vec<u8>,
}

impl Value {
    fn command(exe: &Path) -> Self {
        let data = "\""
            .encode_utf16()
            .chain(exe.as_os_str().encode_wide())
            .chain("\" --minimized\0".encode_utf16())
            .flat_map(u16::to_le_bytes)
            .collect();
        Self { kind: REG_SZ, data }
    }

    fn ours(&self, exe: &Path) -> bool {
        if self.kind != REG_SZ || !self.data.len().is_multiple_of(2) {
            return false;
        }
        let utf16: Vec<_> = self
            .data
            .as_chunks::<2>()
            .0
            .iter()
            .map(|pair| u16::from_le_bytes(*pair))
            .collect();
        let Ok(text) = String::from_utf16(&utf16) else {
            return false;
        };
        let Some(target) = text
            .strip_prefix('"')
            .and_then(|s| s.strip_suffix("\" --minimized\0"))
        else {
            return false;
        };
        if target.eq_ignore_ascii_case(&exe.to_string_lossy()) {
            return true;
        }
        // A moved portable installation can repair its own stale local path.
        // Do not delete or replace an entry owned by another installed copy.
        let old = Path::new(target);
        old.is_absolute()
            && target.as_bytes().get(1) == Some(&b':')
            && old
                .file_name()
                .is_some_and(|f| f.eq_ignore_ascii_case("SurfLyrics.exe"))
            && matches!(old.try_exists(), Ok(false))
    }
}

fn check(status: u32) -> io::Result<()> {
    match status {
        ERROR_SUCCESS => Ok(()),
        error => Err(io::Error::from_raw_os_error(error as i32)),
    }
}

impl Key {
    fn open(write: bool) -> io::Result<Option<Key>> {
        let mut key = null_mut();
        // SAFETY: static UTF-16 key name, valid output handle, no inherited handles.
        let status = unsafe {
            if write {
                RegCreateKeyExW(
                    HKEY_CURRENT_USER,
                    KEY,
                    0,
                    null(),
                    REG_OPTION_NON_VOLATILE,
                    KEY_QUERY_VALUE | KEY_SET_VALUE,
                    null(),
                    &mut key,
                    null_mut(),
                )
            } else {
                RegOpenKeyExW(HKEY_CURRENT_USER, KEY, 0, KEY_QUERY_VALUE, &mut key)
            }
        };
        if status == ERROR_FILE_NOT_FOUND && !write {
            return Ok(None);
        }
        check(status)?;
        Ok(Some(Key(key)))
    }

    fn read(&self) -> io::Result<Option<Value>> {
        let mut kind = 0;
        let mut size = 0;
        // SAFETY: first query returns the byte count. The second call cannot
        // write more than the supplied capacity even if the value has changed.
        unsafe {
            let status = RegQueryValueExW(self.0, NAME, null(), &mut kind, null_mut(), &mut size);
            if status == ERROR_FILE_NOT_FOUND {
                return Ok(None);
            }
            check(status)?;
            if size > 128 * 1024 {
                return Err(io::ErrorKind::InvalidData.into());
            }
            let mut data = vec![0; size as usize];
            check(RegQueryValueExW(
                self.0,
                NAME,
                null(),
                &mut kind,
                data.as_mut_ptr(),
                &mut size,
            ))?;
            data.truncate(size as usize);
            Ok(Some(Value { kind, data }))
        }
    }

    fn write(&self, value: Option<&Value>) -> io::Result<()> {
        // SAFETY: Value carries the exact backing bytes for the type and length.
        unsafe {
            match value {
                Some(value) => check(RegSetValueExW(
                    self.0,
                    NAME,
                    0,
                    value.kind,
                    value.data.as_ptr(),
                    value.data.len() as u32,
                )),
                None => match RegDeleteValueW(self.0, NAME) {
                    ERROR_FILE_NOT_FOUND => Ok(()),
                    status => check(status),
                },
            }
        }
    }
}

pub(super) fn enabled() -> io::Result<bool> {
    let Some(key) = Key::open(false)? else {
        return Ok(false);
    };
    let exe = std::env::current_exe()?;
    Ok(key.read()?.is_some_and(|v| v.ours(&exe)))
}

pub(super) fn update(enabled: bool) -> io::Result<impl FnOnce() -> io::Result<()>> {
    let key = Key::open(true)?.ok_or(io::ErrorKind::NotFound)?;
    let before = key.read()?;
    let exe = std::env::current_exe()?;
    let foreign = before.as_ref().is_some_and(|v| !v.ours(&exe));
    if foreign && enabled {
        return Err(io::ErrorKind::AlreadyExists.into());
    }
    let after = enabled.then(|| Value::command(&exe));
    let changed = !foreign && before != after;
    if changed {
        key.write(after.as_ref())?;
    }
    Ok(move || {
        if changed {
            // Respect an external change made after the attempted save.
            if key.read()? != after {
                return Err(io::ErrorKind::AlreadyExists.into());
            }
            key.write(before.as_ref())?;
        }
        Ok(())
    })
}

#[cfg(test)]
#[test]
fn registry_commands_are_exact_and_preserve_other_apps() {
    let exe = Path::new(r"C:\내 앱\SurfLyrics.exe");
    let value = Value::command(exe);
    assert!(value.ours(exe));
    assert!(value.ours(Path::new(r"c:\내 앱\surflyrics.exe")));
    assert!(!Value::command(Path::new(r"C:\other\unrelated.exe")).ours(exe));
    assert!(
        !Value {
            kind: REG_BINARY,
            data: value.data
        }
        .ours(exe)
    );
}
