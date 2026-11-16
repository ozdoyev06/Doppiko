use anyhow::{Context, Result, bail, ensure};
use std::{
    fs::{File, OpenOptions},
    io::Write,
    os::{
        fd::AsRawFd,
        unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
    },
    path::{Path, PathBuf},
    process::Command,
};

pub struct InstanceGuard {
    file: File,
}
impl InstanceGuard {
    pub fn acquire(support: &Path) -> Result<Option<Self>> {
        crate::storage::private_directory(support)?;
        let mut file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(support.join("gui-instance.lock"))?;
        ensure!(
            file.metadata()?.uid() == unsafe { libc::geteuid() },
            "Application lock belongs to another user"
        );
        if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
            let error = std::io::Error::last_os_error();
            if error.raw_os_error() == Some(libc::EWOULDBLOCK) {
                return Ok(None);
            }
            return Err(error.into());
        }
        file.set_len(0)?;
        write!(file, "{}", std::process::id())?;
        file.sync_all()?;
        Ok(Some(Self { file }))
    }
}
impl Drop for InstanceGuard {
    fn drop(&mut self) {
        unsafe { libc::flock(self.file.as_raw_fd(), libc::LOCK_UN) };
    }
}

pub fn activate_existing() {
    use objc2_app_kit::{NSApplicationActivationOptions, NSRunningApplication};
    use objc2_foundation::NSString;
    for app in NSRunningApplication::runningApplicationsWithBundleIdentifier(&NSString::from_str(
        "app.doppiko.desktop",
    )) {
        if app.processIdentifier() != std::process::id() as i32 {
            let _ = app.activateWithOptions(NSApplicationActivationOptions::ActivateAllWindows);
        }
    }
}

pub fn bundle_from_executable() -> Option<PathBuf> {
    let executable = std::env::current_exe().ok()?;
    let app = executable.parent()?.parent()?.parent()?;
    (app.extension().and_then(|p| p.to_str()) == Some("app")).then(|| app.to_path_buf())
}

/// Only the application's own, explicitly identified per-user launch agent is
/// replaced. The helper never records audio, reads API keys or sends ordinary keys.
pub fn install_hotkey_helper() -> Result<()> {
    let Some(app) = bundle_from_executable() else {
        return Ok(());
    };
    let helper = app.join("Contents/Helpers/DoppikoHotkeyHelper");
    ensure!(
        helper.is_file() && !helper.symlink_metadata()?.file_type().is_symlink(),
        "Hotkey helper is missing"
    );
    let host = plist::Value::from_file(app.join("Contents/Info.plist"))?;
    ensure!(
        host.as_dictionary()
            .and_then(|d| d.get("CFBundleIdentifier"))
            .and_then(plist::Value::as_string)
            == Some("app.doppiko.desktop"),
        "Unexpected application identity"
    );
    let home = PathBuf::from(std::env::var_os("HOME").context("Home directory unavailable")?);
    let agents = home.join("Library/LaunchAgents");
    std::fs::create_dir_all(&agents)?;
    ensure!(
        !agents.symlink_metadata()?.file_type().is_symlink(),
        "LaunchAgents cannot be a symbolic link"
    );
    let path = agents.join("app.doppiko.hotkey-helper.plist");
    let mut config = plist::Dictionary::new();
    config.insert("Label".into(), "app.doppiko.hotkey-helper".into());
    config.insert(
        "ProgramArguments".into(),
        plist::Value::Array(vec![
            helper.to_string_lossy().into_owned().into(),
            "--app-path".into(),
            app.to_string_lossy().into_owned().into(),
        ]),
    );
    config.insert("RunAtLoad".into(), true.into());
    config.insert("KeepAlive".into(), true.into());
    config.insert("ProcessType".into(), "Background".into());
    config.insert("LimitLoadToSessionType".into(), "Aqua".into());
    config.insert("ThrottleInterval".into(), 3i64.into());
    config.insert("StandardOutPath".into(), "/dev/null".into());
    config.insert("StandardErrorPath".into(), "/dev/null".into());
    config.insert(
        "DoppikoHelperRevision".into(),
        format!(
            "rust-{}-{}-{}",
            env!("CARGO_PKG_VERSION"),
            helper.metadata()?.len(),
            helper.metadata()?.mtime()
        )
        .into(),
    );
    let desired = plist::Value::Dictionary(config);
    if path.exists() {
        ensure!(
            !path.symlink_metadata()?.file_type().is_symlink(),
            "Refusing an unrelated launch agent"
        );
        let previous = plist::Value::from_file(&path)?;
        ensure!(
            previous
                .as_dictionary()
                .and_then(|d| d.get("Label"))
                .and_then(plist::Value::as_string)
                == Some("app.doppiko.hotkey-helper"),
            "Refusing an unrelated launch agent"
        );
        if previous == desired {
            return Ok(());
        }
    }
    let uid = unsafe { libc::geteuid() };
    let service = format!("gui/{uid}/app.doppiko.hotkey-helper");
    let _ = Command::new("/bin/launchctl")
        .args(["bootout", &service])
        .output();
    let mut bytes = Vec::new();
    desired.to_writer_xml(&mut bytes)?;
    let temporary = agents.join(format!(".doppiko-helper-{}.plist", uuid::Uuid::new_v4()));
    let mut output = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(&temporary)?;
    output.write_all(&bytes)?;
    output.sync_all()?;
    if let Err(error) = std::fs::rename(&temporary, &path) {
        let _ = std::fs::remove_file(&temporary);
        return Err(error.into());
    }
    // LaunchAgents may hold other services. Preserve its directory mode and
    // change only Doppiko's explicitly identified file and service.
    File::open(&agents)?.sync_all()?;
    let _ = Command::new("/bin/launchctl")
        .args(["enable", &service])
        .output();
    let output = Command::new("/bin/launchctl")
        .args(["bootstrap", &format!("gui/{uid}")])
        .arg(&path)
        .output()?;
    if !output.status.success() {
        let alive = Command::new("/bin/launchctl")
            .args(["print", &service])
            .output()?;
        if !alive.status.success() {
            bail!("macOS could not start Doppiko's hotkey helper");
        }
    }
    Ok(())
}

pub fn chord_mask(chord: &str) -> u64 {
    const CONTROL: u64 = 1 << 18;
    const OPTION: u64 = 1 << 19;
    const SHIFT: u64 = 1 << 17;
    match chord {
        "controlShift" => CONTROL | SHIFT,
        "optionShift" => OPTION | SHIFT,
        _ => CONTROL | OPTION,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn another_instance_cannot_acquire_the_same_lock() {
        let path = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        let guard = InstanceGuard::acquire(&path).unwrap().unwrap();
        assert!(InstanceGuard::acquire(&path).unwrap().is_none());
        drop(guard);
        assert!(InstanceGuard::acquire(&path).unwrap().is_some());
        std::fs::remove_dir_all(path).unwrap();
    }
    #[test]
    fn chord_selection_preserves_the_two_modifier_contract() {
        assert_eq!(chord_mask("controlOption"), (1 << 18) | (1 << 19));
        assert_eq!(chord_mask("controlShift"), (1 << 18) | (1 << 17));
        assert_eq!(chord_mask("optionShift"), (1 << 19) | (1 << 17));
    }
}
