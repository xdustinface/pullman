//! The AppImage mount goes away on quit, and an update replaces the macOS
//! bundle. Give long-lived boards their own copy, sharing Python across builds.
use std::env;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::Command;

use tauri::{AppHandle, Manager};

use crate::{Server, host, updates};

pub(crate) fn tool_path() -> io::Result<()> {
    let mut paths = vec![
        PathBuf::from("/opt/homebrew/bin"),
        PathBuf::from("/usr/local/bin"),
    ];
    paths.extend(env::split_paths(&env::var_os("PATH").unwrap_or_default()));
    if let Some(home) = env::var_os("HOME") {
        paths.push(PathBuf::from(home).join(".local/bin"));
    }
    let path = env::join_paths(paths).map_err(io::Error::other)?;
    // SAFETY: called at process entry before Tauri starts threads.
    unsafe { env::set_var("PATH", path) };
    Ok(())
}

fn materialize(source: &Path, dest: &Path) -> io::Result<()> {
    if dest.is_dir() {
        return Ok(());
    }
    let staging = dest.with_added_extension(format!("tmp-{}", std::process::id()));
    if staging.exists() {
        fs::remove_dir_all(&staging)?;
    }
    let status = Command::new("/bin/cp")
        .arg("-R")
        .arg(source)
        .arg(&staging)
        .status()?;
    if !status.success() {
        let _ = fs::remove_dir_all(staging);
        return Err(io::Error::other(format!(
            "could not copy {}",
            source.display()
        )));
    }
    if let Err(err) = fs::rename(&staging, dest) {
        let _ = fs::remove_dir_all(staging);
        if !dest.is_dir() {
            return Err(err);
        }
    }
    Ok(())
}

pub(crate) fn start(app: &AppHandle) -> Result<(), Box<dyn std::error::Error>> {
    let source = app.path().resource_dir()?.join("runtime");
    let dir = app.path().app_local_data_dir()?.join("runtime");
    fs::create_dir_all(&dir)?;
    let python_id = fs::read_to_string(source.join("python-id"))?;
    let python = dir.join(python_id.trim());
    let home = dir.join(format!("board-{}", app.package_info().version));
    materialize(&source.join("python"), &python)?;
    materialize(&source.join("board"), &home)?;
    let python = python.join("bin/python3");
    if !python.is_file() || !home.join("__main__.py").is_file() {
        return Err("The bundled runtime is incomplete. Reinstall Pullman.".into());
    }
    updates::start(app.clone());
    if pullman_host::has_boards()? {
        host::start(app, python.to_string_lossy().into_owned(), Some(home));
    } else {
        let mut command = Command::new(&python);
        command
            .arg("-I")
            .arg(home)
            .arg("setup")
            .current_dir(app.path().home_dir()?);
        app.state::<Server>().launch(app, command)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn board_copies_survive_replacement_of_the_bundle() {
        let dir = env::temp_dir().join(format!("pullman-bundle-{}", std::process::id()));
        let source = dir.join("resources");
        fs::create_dir_all(&source).unwrap();
        let first = dir.join("board-1.0.1");
        let next = dir.join("board-1.0.2");
        fs::write(source.join("__main__.py"), "original").unwrap();
        materialize(&source, &first).unwrap();
        fs::write(source.join("__main__.py"), "updated").unwrap();
        materialize(&source, &first).unwrap();
        materialize(&source, &next).unwrap();
        fs::remove_dir_all(source).unwrap();
        assert_eq!(
            fs::read_to_string(first.join("__main__.py")).unwrap(),
            "original"
        );
        assert_eq!(
            fs::read_to_string(next.join("__main__.py")).unwrap(),
            "updated"
        );
        fs::remove_dir_all(dir).unwrap();
    }
}
