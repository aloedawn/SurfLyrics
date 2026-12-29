use std::env;
use std::path::{Path, PathBuf};
use std::process::Command;

fn resource_compiler() -> PathBuf {
    if let Some(rc) = env::var_os("RC") {
        return rc.into();
    }
    if !cfg!(windows) {
        return "llvm-rc".into();
    }
    // Cargo can locate link.exe even when not run from a developer prompt.
    // Find the Windows SDK resource compiler in that case, too.
    if let Some(search) = env::var_os("PATH")
        && let Some(path) = env::split_paths(&search)
            .map(|bin| bin.join("rc.exe"))
            .find(|path| path.is_file())
    {
        return path;
    }
    for kit in [
        env::var_os("WindowsSdkDir").map(PathBuf::from),
        env::var_os("ProgramFiles(x86)").map(|base| Path::new(&base).join("Windows Kits/10")),
    ]
    .into_iter()
    .flatten()
    {
        let Ok(versions) = kit.join("bin").read_dir() else {
            continue;
        };
        if let Some(rc) = versions
            .flatten()
            .map(|entry| entry.path().join("x64/rc.exe"))
            .filter(|path| path.is_file())
            .max()
        {
            return rc;
        }
    }
    "rc.exe".into()
}

fn main() {
    println!("cargo:rerun-if-env-changed=RC");
    println!("cargo:rerun-if-env-changed=WindowsSdkDir");
    println!("cargo:rerun-if-changed=resources.rc");
    println!("cargo:rerun-if-changed=../../windows/SurfLyrics.Windows/Assets/SurfLyrics.ico");
    println!("cargo:rerun-if-changed=../../windows/SurfLyrics.Windows/app.manifest");
    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }
    let rc = resource_compiler();
    let output = PathBuf::from(env::var_os("OUT_DIR").unwrap()).join("SurfLyrics.res");
    let mut command = Command::new(&rc);
    if rc.file_stem() == Some("llvm-rc".as_ref()) {
        command.arg("/no-preprocess");
    }
    let status = command
        .arg("/fo")
        .arg(&output)
        .arg("resources.rc")
        .status()
        .unwrap_or_else(|err| panic!("{}: {err}. Set RC to rc.exe or llvm-rc.", rc.display()));
    assert!(
        status.success(),
        "Failed to compile Windows icon and manifest"
    );
    println!("cargo:rustc-link-arg={}", output.display());
}
