//! Optional Komek application boundary. Doppiko never loads camera/tracking code
//! or runs an installer. Only an explicitly selected local .app/.zip is installed.
use crate::bridge::UiBridge;
use anyhow::{Context, Result, anyhow, bail, ensure};
use objc2_app_kit::{NSRunningApplication, NSWorkspace, NSWorkspaceOpenConfiguration};
use objc2_foundation::{NSArray, NSError, NSFileManager, NSString, NSURL};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    ffi::{CString, c_char, c_int, c_uint, c_ulong, c_void},
    fs::{self, OpenOptions},
    io::Read,
    os::unix::{
        ffi::OsStrExt,
        fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
    },
    path::{Component, Path, PathBuf},
    process::Stdio,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

const BUNDLE_ID: &str = "ai.komek.headcontrol";
const APP_NAME: &str = "Komek.AI Head Control.app";
const EXECUTABLE: &str = "KomekHead";
const RELEASE_PAGE: &str = "https://github.com/ozdoyev06/Doppiko/releases/tag/komek-v0.3.1";
const MAX_BYTES: u64 = 128 * 1024 * 1024;
const MAX_ENTRIES: usize = 4096;

#[derive(Default)]
struct Status {
    message: String,
    error: Option<String>,
}
struct Inner {
    status: Mutex<Status>,
    busy: AtomicBool,
}
#[derive(Clone)]
pub struct AddonManager {
    _support: PathBuf,
    install_directory: PathBuf,
    search_directories: Vec<PathBuf>,
    inner: Arc<Inner>,
    ui: UiBridge,
}
impl AddonManager {
    pub fn new(support: PathBuf, ui: UiBridge) -> Self {
        let home = std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                // The host normally supplies HOME; Foundation is the fallback.
                PathBuf::from(objc2_foundation::NSHomeDirectory().to_string())
            });
        let install_directory = home.join("Applications/Doppiko Add-ons");
        Self {
            _support: support,
            search_directories: vec![
                install_directory.clone(),
                home.join("Applications"),
                PathBuf::from("/Applications"),
            ],
            install_directory,
            inner: Arc::new(Inner {
                status: Mutex::new(Status::default()),
                busy: AtomicBool::new(false),
            }),
            ui,
        }
    }
    fn installed(&self) -> Option<(PathBuf, String)> {
        self.search_directories.iter().find_map(|folder| {
            let app = folder.join(APP_NAME);
            app_info(&app).ok().map(|info| (app, info.version))
        })
    }
    pub fn state(&self) -> Value {
        let installed = self.installed();
        let status = self.inner.status.lock().unwrap_or_else(|p| p.into_inner());
        json!({
            "installed":installed.is_some(),
            "path":installed.as_ref().map(|(p,_)|p.to_string_lossy().into_owned()),
            "version":installed.as_ref().map(|(_,v)|v.as_str()).unwrap_or(""),
            "running":is_running(),
            "busy":self.inner.busy.load(Ordering::SeqCst),
            "status":status.message,
            "error":status.error,
        })
    }
    fn publish(&self) {
        self.ui.emit("addon_state", self.state());
    }
    fn message(&self, message: &str, error: Option<String>) {
        *self.inner.status.lock().unwrap_or_else(|p| p.into_inner()) = Status {
            message: message.into(),
            error,
        };
    }
    /// Download opens the original release page. There is no automatic download,
    /// unpinned online catalogue, installer execution, or Gatekeeper bypass.
    pub async fn action(
        &self,
        action: &str,
        path: Option<PathBuf>,
        cancel: CancellationToken,
    ) -> Result<Value> {
        check_cancel(&cancel)?;
        if action == "refresh" {
            self.publish();
            return Ok(self.state());
        }
        ensure!(
            [
                "download",
                "install",
                "launch",
                "stop",
                "reveal",
                "uninstall"
            ]
            .contains(&action),
            "Неизвестное действие дополнения."
        );
        ensure!(
            !self.inner.busy.swap(true, Ordering::SeqCst),
            "Дождитесь завершения операции с дополнением."
        );
        let mut guard = BusyGuard {
            manager: self.clone(),
            completed: false,
        };
        self.message(
            match action {
                "install" => "Устанавливаю Komek.AI…",
                "launch" => "Открываю Komek.AI…",
                "stop" => "Останавливаю Komek.AI и камеру…",
                "uninstall" => "Удаляю дополнение…",
                _ => "",
            },
            None,
        );
        self.publish();
        let result = self.perform(action, path, &cancel).await;
        match &result {
            Ok(message) => self.message(message, None),
            Err(error) => self.message("", Some(error.to_string())),
        }
        guard.completed = true;
        drop(guard);
        result?;
        Ok(self.state())
    }
    async fn perform(
        &self,
        action: &str,
        source: Option<PathBuf>,
        cancel: &CancellationToken,
    ) -> Result<String> {
        match action {
            "download" => {
                let url = NSURL::URLWithString(&NSString::from_str(RELEASE_PAGE))
                    .ok_or_else(|| anyhow!("Некорректная ссылка выпуска."))?;
                check_cancel(cancel)?;
                ensure!(
                    NSWorkspace::sharedWorkspace().openURL(&url),
                    "Не удалось открыть страницу загрузки."
                );
                Ok("Скачайте ZIP-пакет выпуска и выберите «Установить пакет».".into())
            }
            "install" => {
                ensure!(
                    !is_running(),
                    "Сначала остановите Komek.AI перед обновлением."
                );
                let source =
                    source.ok_or_else(|| anyhow!("Выберите локальный .app или .zip пакет."))?;
                install(&source, &self.install_directory, cancel).await?;
                Ok("Установлено. Камера и управление включаются в окне Komek.AI.".into())
            }
            "launch" => {
                let (app, _) = self
                    .installed()
                    .ok_or_else(|| anyhow!("Сначала установите Komek.AI."))?;
                validate_app(&app, cancel).await?;
                open_application(&app, cancel).await?;
                Ok("Окно Komek.AI открыто. Нажмите «Начать», когда будете готовы.".into())
            }
            "stop" => {
                check_cancel(cancel)?;
                let applications = NSRunningApplication::runningApplicationsWithBundleIdentifier(
                    &NSString::from_str(BUNDLE_ID),
                );
                let mut accepted = true;
                for app in applications.iter() {
                    if !app.isTerminated() {
                        accepted = app.terminate() && accepted;
                    }
                }
                ensure!(
                    accepted,
                    "Остановите управление в окне Komek.AI и повторите."
                );
                Ok("Останавливаю Komek.AI и камеру…".into())
            }
            "reveal" => {
                let (app, _) = self
                    .installed()
                    .ok_or_else(|| anyhow!("Дополнение не установлено."))?;
                check_cancel(cancel)?;
                let url = file_url(&app)?;
                NSWorkspace::sharedWorkspace()
                    .activateFileViewerSelectingURLs(&NSArray::from_slice(&[&*url]));
                Ok("".into())
            }
            "uninstall" => {
                ensure!(!is_running(), "Сначала остановите Komek.AI.");
                let (app, _) = self
                    .installed()
                    .ok_or_else(|| anyhow!("Дополнение не установлено."))?;
                validate_app(&app, cancel).await?;
                ensure!(
                    !is_running(),
                    "Komek.AI был запущен. Сначала остановите его."
                );
                check_cancel(cancel)?;
                let url = file_url(&app)?;
                NSFileManager::defaultManager()
                    .trashItemAtURL_resultingItemURL_error(&url, None)
                    .map_err(|e| {
                        anyhow!(
                            "Не удалось переместить Komek.AI в Корзину: {}",
                            e.localizedDescription()
                        )
                    })?;
                Ok("Komek.AI перемещён в Корзину.".into())
            }
            _ => bail!("Неизвестное действие дополнения."),
        }
    }
}
struct BusyGuard {
    manager: AddonManager,
    completed: bool,
}
impl Drop for BusyGuard {
    fn drop(&mut self) {
        self.manager.inner.busy.store(false, Ordering::SeqCst);
        if !self.completed {
            self.manager.message("", Some("Операция отменена.".into()));
        }
        self.manager.publish();
    }
}
fn check_cancel(cancel: &CancellationToken) -> Result<()> {
    ensure!(!cancel.is_cancelled(), "Операция отменена.");
    Ok(())
}
fn file_url(path: &Path) -> Result<objc2::rc::Retained<NSURL>> {
    let path = path
        .to_str()
        .ok_or_else(|| anyhow!("Путь должен быть корректным UTF-8."))?;
    ensure!(!path.contains('\0'), "Некорректный путь.");
    Ok(NSURL::fileURLWithPath(&NSString::from_str(path)))
}
fn is_running() -> bool {
    NSRunningApplication::runningApplicationsWithBundleIdentifier(&NSString::from_str(BUNDLE_ID))
        .iter()
        .any(|app| !app.isTerminated())
}
async fn open_application(app: &Path, cancel: &CancellationToken) -> Result<()> {
    check_cancel(cancel)?;
    let rx = {
        let (tx, rx) = tokio::sync::oneshot::channel();
        let tx = Arc::new(Mutex::new(Some(tx)));
        let block = block2::RcBlock::new(
            move |application: *mut NSRunningApplication, error: *mut NSError| {
                let result = if let Some(error) = unsafe { error.as_ref() } {
                    Err(error.localizedDescription().to_string())
                } else if application.is_null() {
                    Err("Не удалось запустить Komek.AI.".into())
                } else {
                    Ok(())
                };
                if let Some(tx) = tx.lock().unwrap_or_else(|p| p.into_inner()).take() {
                    let _ = tx.send(result);
                }
            },
        );
        let configuration = NSWorkspaceOpenConfiguration::configuration();
        configuration.setActivates(true);
        let url = file_url(app)?;
        NSWorkspace::sharedWorkspace().openApplicationAtURL_configuration_completionHandler(
            &url,
            &configuration,
            Some(&block),
        );
        rx
    };
    tokio::select! {
        biased;
        _ = cancel.cancelled() => bail!("Операция отменена."),
        result = tokio::time::timeout(Duration::from_secs(30), rx) => {
            result.context("macOS не завершила запуск дополнения вовремя.")?
                .context("Запуск дополнения был прерван.")?.map_err(anyhow::Error::msg)
        }
    }
}

#[derive(Debug)]
struct AppInfo {
    version: String,
}
fn app_info(app: &Path) -> Result<AppInfo> {
    ensure!(
        app.extension()
            .and_then(|s| s.to_str())
            .is_some_and(|s| s.eq_ignore_ascii_case("app")),
        "Выберите приложение .app."
    );
    ordinary_directory(app)?;
    ordinary_directory(&app.join("Contents"))?;
    let path = app.join("Contents/Info.plist");
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(&path)?;
    let metadata = file.metadata()?;
    ensure!(
        metadata.is_file() && metadata.len() <= 1024 * 1024,
        "Некорректный Info.plist дополнения."
    );
    let value = plist::Value::from_reader(file)?;
    let info = value
        .as_dictionary()
        .ok_or_else(|| anyhow!("Некорректный Info.plist дополнения."))?;
    ensure!(
        info.get("CFBundleIdentifier")
            .and_then(plist::Value::as_string)
            == Some(BUNDLE_ID),
        "Пакет не является Komek.AI."
    );
    let version = info
        .get("CFBundleShortVersionString")
        .and_then(plist::Value::as_string)
        .unwrap_or("");
    ensure!(
        !version.is_empty() && version.len() <= 128,
        "В пакете не указана версия."
    );
    Ok(AppInfo {
        version: version.into(),
    })
}
fn ordinary_directory(path: &Path) -> Result<()> {
    let meta = fs::symlink_metadata(path)?;
    ensure!(
        meta.is_dir() && !meta.file_type().is_symlink(),
        "Пакет и папки не должны быть символическими ссылками."
    );
    Ok(())
}
fn validate_tree(root: &Path, cancel: &CancellationToken) -> Result<()> {
    ordinary_directory(root)?;
    let mut pending = vec![(root.to_path_buf(), 0usize)];
    let mut total = 0u64;
    let mut entries = 0usize;
    while let Some((directory, depth)) = pending.pop() {
        check_cancel(cancel)?;
        ensure!(depth <= 64, "Слишком глубокая структура пакета.");
        for entry in fs::read_dir(directory)? {
            check_cancel(cancel)?;
            let entry = entry?;
            let path = entry.path();
            let meta = fs::symlink_metadata(&path)?;
            entries += 1;
            ensure!(
                entries <= MAX_ENTRIES,
                "Пакет содержит более 4096 файлов и папок."
            );
            ensure!(
                !meta.file_type().is_symlink() && (meta.is_file() || meta.is_dir()),
                "Пакет содержит ссылки или специальные файлы."
            );
            if meta.is_file() {
                ensure!(meta.nlink() == 1, "Пакет содержит жёсткую ссылку.");
                total = total
                    .checked_add(meta.len())
                    .ok_or_else(|| anyhow!("Некорректный размер пакета."))?;
                ensure!(total <= MAX_BYTES, "Размер дополнения превышает 128 МБ.");
            } else {
                pending.push((path, depth + 1));
            }
        }
    }
    Ok(())
}
async fn validate_app(app: &Path, cancel: &CancellationToken) -> Result<()> {
    validate_tree(app, cancel)?;
    app_info(app)?;
    let value = plist::Value::from_file(app.join("Contents/Info.plist"))?;
    let info = value
        .as_dictionary()
        .ok_or_else(|| anyhow!("Некорректный пакет."))?;
    ensure!(
        info.get("CFBundlePackageType")
            .and_then(plist::Value::as_string)
            == Some("APPL")
            && info
                .get("CFBundleExecutable")
                .and_then(plist::Value::as_string)
                == Some(EXECUTABLE),
        "Выберите собранный Komek.AI Head Control.app. Архив исходников не является установочным пакетом."
    );
    ordinary_directory(&app.join("Contents/MacOS"))?;
    let executable = fs::symlink_metadata(app.join("Contents/MacOS").join(EXECUTABLE))?;
    ensure!(
        executable.is_file()
            && !executable.file_type().is_symlink()
            && executable.mode() & 0o111 != 0,
        "Исполняемый файл KomekHead отсутствует."
    );
    command(
        "/usr/bin/codesign",
        &[
            "--verify".as_ref(),
            "--deep".as_ref(),
            "--strict".as_ref(),
            app.as_os_str(),
        ],
        cancel,
        45,
    )
    .await
}
async fn command(
    executable: &str,
    arguments: &[&std::ffi::OsStr],
    cancel: &CancellationToken,
    timeout: u64,
) -> Result<()> {
    check_cancel(cancel)?;
    let mut child = tokio::process::Command::new(executable)
        .args(arguments)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()?;
    let result = tokio::select! {
        biased;
        _=cancel.cancelled()=>Err(anyhow!("Операция отменена.")),
        result=tokio::time::timeout(Duration::from_secs(timeout),child.wait())=>match result {
            Ok(Ok(status)) if status.success()=>Ok(()),
            Ok(Ok(_))=>Err(anyhow!("Не удалось проверить или скопировать пакет ({}).",Path::new(executable).file_name().unwrap_or_default().to_string_lossy())),
            Ok(Err(error))=>Err(error.into()),
            Err(_)=>Err(anyhow!("Операция с пакетом не завершилась вовремя.")),
        }
    };
    if result.is_err() {
        let _ = child.kill().await;
        let _ = child.wait().await;
    }
    result
}
fn validate_install_directory(directory: &Path) -> Result<()> {
    ensure!(
        directory.is_absolute(),
        "Папка установки должна находиться на этом Mac."
    );
    let mut prefix = PathBuf::from("/");
    for component in directory.components() {
        match component {
            Component::RootDir => continue,
            Component::Normal(name) => prefix.push(name),
            _ => bail!("Некорректный путь установки."),
        }
        match fs::symlink_metadata(&prefix) {
            Ok(meta) if meta.file_type().is_symlink() => {
                let allowed = match prefix.to_str() {
                    Some("/tmp") => Some("/private/tmp"),
                    Some("/var") => Some("/private/var"),
                    _ => None,
                };
                let target = fs::read_link(&prefix)?;
                let resolved = if target.is_absolute() {
                    target
                } else {
                    Path::new("/").join(target)
                };
                ensure!(
                    meta.uid() == 0 && allowed.is_some_and(|p| resolved == Path::new(p)),
                    "Папка установки и её родители не должны быть символическими ссылками."
                );
            }
            Ok(meta) => ensure!(meta.is_dir(), "Место установки должно быть обычной папкой."),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
    }
    Ok(())
}
struct Staging {
    path: PathBuf,
    preserve: bool,
}
impl Drop for Staging {
    fn drop(&mut self) {
        if !self.preserve {
            let _ = fs::remove_dir_all(&self.path);
        }
    }
}
async fn install(source: &Path, directory: &Path, cancel: &CancellationToken) -> Result<PathBuf> {
    validate_install_directory(directory)?;
    let extension = source
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    ensure!(
        ["zip", "app"].contains(&extension.as_str()),
        "Поддерживаются только .app и .zip."
    );
    let meta = fs::symlink_metadata(source)?;
    ensure!(
        !meta.file_type().is_symlink(),
        "Выберите сам пакет, а не ссылку."
    );
    if extension == "app" {
        validate_tree(source, cancel)?;
    } else {
        ensure!(
            meta.is_file() && meta.len() <= MAX_BYTES,
            "ZIP должен быть обычным файлом размером не более 128 МБ."
        );
    }
    fs::create_dir_all(directory)?;
    validate_install_directory(directory)?;
    ordinary_directory(directory)?;
    let identity = fs::metadata(directory)?;
    let staging = directory.join(format!(".install-{}", uuid::Uuid::new_v4()));
    fs::DirBuilder::new().mode(0o700).create(&staging)?;
    let mut cleanup = Staging {
        path: staging.clone(),
        preserve: false,
    };
    let copied = staging.join(format!("package.{extension}"));
    command(
        "/usr/bin/ditto",
        &[
            "--rsrc".as_ref(),
            "--extattr".as_ref(),
            source.as_os_str(),
            copied.as_os_str(),
        ],
        cancel,
        120,
    )
    .await?;
    let candidate = if extension == "zip" {
        let mut data = Vec::new();
        OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&copied)?
            .take(MAX_BYTES + 1)
            .read_to_end(&mut data)?;
        ensure!(data.len() as u64 <= MAX_BYTES, "ZIP превышает 128 МБ.");
        let token = cancel.clone();
        tokio::task::spawn_blocking(move || checked_archive_paths(&data, &token)).await??;
        let extracted = staging.join("expanded");
        fs::create_dir(&extracted)?;
        command(
            "/usr/bin/ditto",
            &[
                "-x".as_ref(),
                "-k".as_ref(),
                copied.as_os_str(),
                extracted.as_os_str(),
            ],
            cancel,
            120,
        )
        .await?;
        validate_tree(&extracted, cancel)?;
        application_bundle(&extracted)?
    } else {
        copied
    };
    validate_app(&candidate, cancel).await?;
    preserve_quarantine(source, &candidate)?;
    check_cancel(cancel)?;
    validate_install_directory(directory)?;
    let current = fs::metadata(directory)?;
    ensure!(
        (identity.dev(), identity.ino()) == (current.dev(), current.ino()),
        "Папка установки изменилась во время проверки."
    );
    ensure!(
        !is_running(),
        "Komek.AI был запущен во время установки. Остановите его и повторите."
    );
    let destination = directory.join(APP_NAME);
    let previous = match fs::symlink_metadata(&destination) {
        Ok(meta) => {
            ensure!(
                meta.is_dir() && !meta.file_type().is_symlink(),
                "Место установки занято другим файлом или ссылкой. Оно сохранено."
            );
            app_info(&destination)
                .context("Место установки занято другим приложением. Оно сохранено.")?;
            let info = plist::Value::from_file(destination.join("Contents/Info.plist"))?;
            ensure!(
                info.as_dictionary()
                    .and_then(|i| i.get("CFBundleExecutable"))
                    .and_then(plist::Value::as_string)
                    == Some(EXECUTABLE),
                "Место установки занято другим приложением. Оно сохранено."
            );
            true
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => false,
        Err(error) => return Err(error.into()),
    };
    // This synchronous commit cannot be interrupted between the two renames.
    // A failed replacement always restores the previous app before returning.
    let backup = staging.join("previous.app");
    if let Err(error) =
        commit_replacement(&candidate, &destination, &backup, previous, |from, to| {
            fs::rename(from, to)
        })
    {
        if backup.exists() {
            cleanup.preserve = true;
        }
        return Err(error);
    }
    Ok(destination)
}
fn commit_replacement(
    candidate: &Path,
    destination: &Path,
    backup: &Path,
    previous: bool,
    mut rename: impl FnMut(&Path, &Path) -> std::io::Result<()>,
) -> Result<()> {
    if previous {
        rename(destination, backup)?;
    }
    if let Err(error) = rename(candidate, destination) {
        if previous {
            if let Err(restore) = rename(backup, destination) {
                bail!(
                    "Не удалось завершить установку и восстановить прежнюю версию. Резервная копия сохранена: {}. Ошибка установки: {error}; восстановление: {restore}",
                    backup.display()
                );
            }
        }
        return Err(error.into());
    }
    Ok(())
}
fn application_bundle(root: &Path) -> Result<PathBuf> {
    let mut pending = vec![root.to_path_buf()];
    let mut apps = vec![];
    while let Some(path) = pending.pop() {
        for entry in fs::read_dir(path)? {
            let entry = entry?;
            let path = entry.path();
            let meta = fs::symlink_metadata(&path)?;
            ensure!(
                !meta.file_type().is_symlink(),
                "Пакет содержит символическую ссылку."
            );
            if !meta.is_dir() {
                continue;
            }
            if path
                .file_name()
                .and_then(|s| s.to_str())
                .is_some_and(|s| s.eq_ignore_ascii_case("__MACOSX"))
            {
                continue;
            }
            if path
                .extension()
                .and_then(|s| s.to_str())
                .is_some_and(|s| s.eq_ignore_ascii_case("app"))
            {
                apps.push(path);
            } else {
                pending.push(path);
            }
        }
    }
    ensure!(
        apps.len() == 1,
        "Пакет должен содержать ровно одно приложение Komek.AI."
    );
    Ok(apps.pop().unwrap())
}
fn preserve_quarantine(source: &Path, destination: &Path) -> Result<()> {
    let key = c"com.apple.quarantine";
    let source = CString::new(source.as_os_str().as_bytes())?;
    let destination = CString::new(destination.as_os_str().as_bytes())?;
    unsafe {
        let count = libc::getxattr(
            source.as_ptr(),
            key.as_ptr(),
            std::ptr::null_mut(),
            0,
            0,
            libc::XATTR_NOFOLLOW,
        );
        if count < 0 {
            let error = std::io::Error::last_os_error();
            if matches!(
                error.raw_os_error(),
                Some(libc::ENOATTR) | Some(libc::ENOTSUP)
            ) {
                return Ok(());
            }
            return Err(error).context("Не удалось прочитать защитную метку macOS.");
        }
        if count == 0 {
            return Ok(());
        }
        ensure!(count <= 65536, "Некорректная защитная метка macOS.");
        let mut data = vec![0u8; count as usize];
        ensure!(
            libc::getxattr(
                source.as_ptr(),
                key.as_ptr(),
                data.as_mut_ptr().cast(),
                data.len(),
                0,
                libc::XATTR_NOFOLLOW
            ) == count,
            "Защитная метка macOS изменилась во время установки."
        );
        ensure!(
            libc::setxattr(
                destination.as_ptr(),
                key.as_ptr(),
                data.as_ptr().cast(),
                data.len(),
                0,
                libc::XATTR_NOFOLLOW
            ) == 0,
            "Не удалось сохранить защитную метку macOS."
        );
    }
    Ok(())
}

// ZIP is parsed before ditto sees it. Local and central records must agree,
// every compressed stream is bounded and CRC checked, and no hidden/overlapping
// local records, links, encryption, split archives or ZIP64 records are accepted.
fn word(data: &[u8], offset: usize) -> Result<u16> {
    Ok(u16::from_le_bytes(
        data.get(offset..offset + 2)
            .ok_or_else(|| anyhow!("Повреждённый ZIP."))?
            .try_into()?,
    ))
}
fn dword(data: &[u8], offset: usize) -> Result<u32> {
    Ok(u32::from_le_bytes(
        data.get(offset..offset + 4)
            .ok_or_else(|| anyhow!("Повреждённый ZIP."))?
            .try_into()?,
    ))
}
fn extra_fields(extra: &[u8]) -> Result<()> {
    let mut at = 0;
    while at < extra.len() {
        let id = word(extra, at)?;
        let len = word(extra, at + 2)? as usize;
        ensure!(id != 1, "ZIP64 не поддерживается.");
        // These legacy UNIX fields can encode link targets/device metadata
        // separately from the central directory's file type.
        ensure!(
            ![0x000d, 0x756e].contains(&id),
            "ZIP содержит UNIX-метаданные ссылок или специальных файлов."
        );
        at = at
            .checked_add(4 + len)
            .ok_or_else(|| anyhow!("Повреждённый ZIP."))?;
        ensure!(at <= extra.len(), "Повреждённые дополнительные поля ZIP.");
    }
    Ok(())
}
fn normalized_path(path: &str) -> Result<String> {
    ensure!(
        !path.is_empty()
            && !path.starts_with('/')
            && !path.contains(['\\', ':'])
            && !path.chars().any(|c| c < ' ' || c == '\u{7f}'),
        "Небезопасный путь в ZIP-пакете."
    );
    let components: Vec<_> = path.split('/').collect();
    ensure!(
        !components.iter().any(|c| *c == "." || *c == "..")
            && !components[..components.len() - 1].contains(&"")
            && components.iter().all(|c| c.len() <= 255),
        "Небезопасный путь в ZIP-пакете."
    );
    let value = NSString::from_str(path)
        .precomposedStringWithCanonicalMapping()
        .to_string()
        .to_lowercase();
    Ok(value.trim_end_matches('/').to_string())
}
fn checked_archive_paths(data: &[u8], cancel: &CancellationToken) -> Result<Vec<String>> {
    ensure!(
        (22..=MAX_BYTES as usize).contains(&data.len()),
        "ZIP повреждён или превышает 128 МБ."
    );
    let low = data.len().saturating_sub(65557);
    let end = (low..=data.len() - 22)
        .rev()
        .find(|&at| {
            dword(data, at).ok() == Some(0x06054b50)
                && word(data, at + 20).is_ok_and(|n| at + 22 + n as usize == data.len())
        })
        .ok_or_else(|| anyhow!("ZIP не содержит корректного оглавления."))?;
    let entries = word(data, end + 10)? as usize;
    ensure!(
        word(data, end + 4)? == 0
            && word(data, end + 6)? == 0
            && word(data, end + 8)? as usize == entries
            && entries > 0
            && entries <= MAX_ENTRIES
            && entries < 65535,
        "Многотомный ZIP, ZIP64 или более 4096 записей не поддерживается."
    );
    let central = dword(data, end + 16)? as usize;
    let central_size = dword(data, end + 12)? as usize;
    ensure!(
        central.checked_add(central_size) == Some(end),
        "Повреждённое оглавление ZIP или ZIP64."
    );
    let mut at = central;
    let mut expanded = 0u64;
    let mut paths = vec![];
    let mut seen = BTreeMap::<String, bool>::new();
    let mut ranges = vec![];
    let started = Instant::now();
    for _ in 0..entries {
        check_cancel(cancel)?;
        ensure!(
            started.elapsed() < Duration::from_secs(90),
            "Проверка ZIP не завершилась вовремя."
        );
        ensure!(
            at + 46 <= end && dword(data, at)? == 0x02014b50,
            "Повреждённая запись ZIP."
        );
        let flags = word(data, at + 8)?;
        let method = word(data, at + 10)?;
        ensure!(
            flags & !0x080e == 0
                && [0, 8].contains(&method)
                && (method == 8 || flags & 6 == 0)
                && word(data, at + 6)? <= 20,
            "Шифрованный или неизвестный формат ZIP не поддерживается."
        );
        let crc = dword(data, at + 16)?;
        let compressed = dword(data, at + 20)? as usize;
        let size = dword(data, at + 24)? as u64;
        ensure!(
            compressed != u32::MAX as usize && size != u32::MAX as u64 && word(data, at + 34)? == 0,
            "ZIP64 и многотомный ZIP не поддерживаются."
        );
        let names = word(data, at + 28)? as usize;
        let extra = word(data, at + 30)? as usize;
        let comment = word(data, at + 32)? as usize;
        let next = at + 46 + names + extra + comment;
        ensure!(next <= end, "Повреждённое имя ZIP.");
        let name_bytes = &data[at + 46..at + 46 + names];
        let name = std::str::from_utf8(name_bytes).context("Имя в ZIP должно быть UTF-8.")?;
        let normalized = normalized_path(name)?;
        let directory = name.ends_with('/');
        ensure!(!normalized.is_empty(), "Пустой путь ZIP.");
        extra_fields(&data[at + 46 + names..at + 46 + names + extra])?;
        let mode = dword(data, at + 38)? >> 16;
        let kind = mode & 0xf000;
        ensure!(
            [0, 0x8000, 0x4000].contains(&kind)
                && (kind != 0x4000 || directory)
                && (kind != 0x8000 || !directory),
            "ZIP содержит ссылки или специальные файлы."
        );
        ensure!(
            seen.insert(normalized.clone(), directory).is_none(),
            "ZIP содержит повторяющиеся пути."
        );
        let mut prefix = String::new();
        let parts: Vec<_> = normalized.split('/').collect();
        for part in &parts[..parts.len() - 1] {
            if !prefix.is_empty() {
                prefix.push('/');
            }
            prefix.push_str(part);
            ensure!(
                seen.get(&prefix) != Some(&false),
                "Файл ZIP используется как папка."
            );
        }
        if !directory {
            let prefix = format!("{normalized}/");
            ensure!(
                !seen.keys().any(|p| p.starts_with(&prefix)),
                "Файл ZIP перекрывает папку."
            );
        }
        expanded = expanded
            .checked_add(size)
            .ok_or_else(|| anyhow!("Некорректный размер ZIP."))?;
        ensure!(
            expanded <= MAX_BYTES && (!directory || size == 0),
            "Распакованный модуль превышает 128 МБ."
        );
        let local = dword(data, at + 42)? as usize;
        ensure!(
            local + 30 <= central
                && dword(data, local)? == 0x04034b50
                && word(data, local + 4)? <= 20
                && word(data, local + 6)? == flags
                && word(data, local + 8)? == method,
            "Локальная запись ZIP не совпадает с оглавлением."
        );
        let local_names = word(data, local + 26)? as usize;
        let local_extra = word(data, local + 28)? as usize;
        let payload = local + 30 + local_names + local_extra;
        let finish = payload
            .checked_add(compressed)
            .ok_or_else(|| anyhow!("Некорректный размер ZIP."))?;
        ensure!(
            payload <= central
                && finish <= central
                && local_names == names
                && data.get(local + 30..local + 30 + local_names) == Some(name_bytes),
            "Имя или размер локальной записи ZIP не совпадает с оглавлением."
        );
        extra_fields(&data[local + 30 + local_names..payload])?;
        let mut record_end = finish;
        if flags & 8 == 0 {
            ensure!(
                dword(data, local + 14)? == crc
                    && dword(data, local + 18)? as usize == compressed
                    && dword(data, local + 22)? as u64 == size,
                "Контрольная сумма или размер локальной записи ZIP не совпадает с оглавлением."
            );
        } else {
            for (offset, expected) in [(14, crc), (18, compressed as u32), (22, size as u32)] {
                let value = dword(data, local + offset)?;
                ensure!(
                    value == 0 || value == expected,
                    "Некорректная локальная запись ZIP."
                );
            }
            let descriptor = finish
                + if dword(data, finish).ok() == Some(0x08074b50) {
                    4
                } else {
                    0
                };
            record_end = descriptor + 12;
            ensure!(
                record_end <= central
                    && dword(data, descriptor)? == crc
                    && dword(data, descriptor + 4)? as usize == compressed
                    && dword(data, descriptor + 8)? as u64 == size,
                "Некорректный дескриптор ZIP."
            );
        }
        validate_payload(&data[payload..finish], method, size, crc, cancel)?;
        ranges.push((local, record_end));
        paths.push(name.to_owned());
        at = next;
    }
    ensure!(at == end, "Лишние записи в оглавлении ZIP.");
    ranges.sort_unstable();
    let mut expected = 0;
    for (begin, finish) in ranges {
        ensure!(
            begin == expected && finish > begin,
            "ZIP содержит перекрывающиеся или скрытые локальные записи."
        );
        expected = finish;
    }
    ensure!(
        expected == central,
        "ZIP содержит данные вне объявленных записей."
    );
    Ok(paths)
}

// Exact system zlib ABI from the macOS SDK's zlib.h. No custom C shim is used.
#[repr(C)]
struct ZStream {
    next_in: *const u8,
    avail_in: c_uint,
    total_in: c_ulong,
    next_out: *mut u8,
    avail_out: c_uint,
    total_out: c_ulong,
    msg: *const c_char,
    state: *mut c_void,
    zalloc: Option<unsafe extern "C" fn(*mut c_void, c_uint, c_uint) -> *mut c_void>,
    zfree: Option<unsafe extern "C" fn(*mut c_void, *mut c_void)>,
    opaque: *mut c_void,
    data_type: c_int,
    adler: c_ulong,
    reserved: c_ulong,
}
#[link(name = "z")]
unsafe extern "C" {
    fn zlibVersion() -> *const c_char;
    fn inflateInit2_(
        stream: *mut ZStream,
        window_bits: c_int,
        version: *const c_char,
        size: c_int,
    ) -> c_int;
    fn inflate(stream: *mut ZStream, flush: c_int) -> c_int;
    fn inflateEnd(stream: *mut ZStream) -> c_int;
    fn crc32(crc: c_ulong, data: *const u8, len: c_uint) -> c_ulong;
}
fn validate_payload(
    input: &[u8],
    method: u16,
    expected: u64,
    checksum: u32,
    cancel: &CancellationToken,
) -> Result<()> {
    if method == 0 {
        ensure!(
            input.len() as u64 == expected
                && unsafe { crc32(0, input.as_ptr(), input.len() as c_uint) } as u32 == checksum,
            "Некорректная контрольная сумма ZIP."
        );
        return Ok(());
    }
    unsafe {
        let mut stream: ZStream = std::mem::zeroed();
        ensure!(
            inflateInit2_(
                &mut stream,
                -15,
                zlibVersion(),
                std::mem::size_of::<ZStream>() as c_int
            ) == 0,
            "Не удалось проверить сжатие ZIP."
        );
        struct Cleanup(*mut ZStream);
        impl Drop for Cleanup {
            fn drop(&mut self) {
                unsafe {
                    inflateEnd(self.0);
                }
            }
        }
        let _cleanup = Cleanup(&mut stream);
        stream.next_in = input.as_ptr();
        stream.avail_in = input.len() as c_uint;
        let mut output = [0u8; 65536];
        let mut crc = 0;
        let mut total = 0u64;
        loop {
            check_cancel(cancel)?;
            let room = ((expected - total).min(output.len() as u64 - 1) + 1) as usize;
            stream.next_out = output.as_mut_ptr();
            stream.avail_out = room as c_uint;
            let before = stream.total_in;
            let result = inflate(&mut stream, 0);
            let written = room - stream.avail_out as usize;
            total += written as u64;
            ensure!(
                total <= expected,
                "Сжатый ZIP превышает объявленный размер."
            );
            crc = crc32(crc, output.as_ptr(), written as c_uint);
            if result == 1 {
                ensure!(
                    stream.avail_in == 0 && total == expected && crc as u32 == checksum,
                    "Повреждённый DEFLATE или контрольная сумма ZIP."
                );
                break;
            }
            ensure!(
                result == 0 && (written > 0 || stream.total_in > before),
                "Повреждённый DEFLATE в ZIP."
            );
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;
    struct Temp(PathBuf);
    impl Temp {
        fn new() -> Self {
            let p =
                std::env::temp_dir().join(format!("doppiko-addon-test-{}", uuid::Uuid::new_v4()));
            fs::create_dir(&p).unwrap();
            Self(p)
        }
    }
    impl Drop for Temp {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    #[derive(Clone)]
    struct Entry {
        name: String,
        content: Vec<u8>,
        compressed: Option<Vec<u8>>,
        mode: u32,
    }
    fn entry(name: &str, content: &[u8]) -> Entry {
        Entry {
            name: name.into(),
            content: content.into(),
            compressed: None,
            mode: 0x81ed,
        }
    }
    struct Zip {
        bytes: Vec<u8>,
        local: Vec<usize>,
        payload: Vec<usize>,
        central: Vec<usize>,
        end: usize,
    }
    fn put16(bytes: &mut Vec<u8>, v: u16) {
        bytes.extend(v.to_le_bytes());
    }
    fn put32(bytes: &mut Vec<u8>, v: u32) {
        bytes.extend(v.to_le_bytes());
    }
    fn set16(bytes: &mut [u8], at: usize, v: u16) {
        bytes[at..at + 2].copy_from_slice(&v.to_le_bytes());
    }
    fn set32(bytes: &mut [u8], at: usize, v: u32) {
        bytes[at..at + 4].copy_from_slice(&v.to_le_bytes());
    }
    fn checksum(data: &[u8]) -> u32 {
        unsafe { crc32(0, data.as_ptr(), data.len() as c_uint) as u32 }
    }
    fn zip(entries: Vec<Entry>) -> Zip {
        let mut bytes = vec![];
        let mut local = vec![];
        let mut payload = vec![];
        let mut central = vec![];
        for e in &entries {
            local.push(bytes.len());
            let encoded = e.compressed.as_ref().unwrap_or(&e.content);
            let method = if e.compressed.is_some() { 8 } else { 0 };
            put32(&mut bytes, 0x04034b50);
            put16(&mut bytes, 20);
            put16(&mut bytes, 0);
            put16(&mut bytes, method);
            put32(&mut bytes, 0);
            put32(&mut bytes, checksum(&e.content));
            put32(&mut bytes, encoded.len() as u32);
            put32(&mut bytes, e.content.len() as u32);
            put16(&mut bytes, e.name.len() as u16);
            put16(&mut bytes, 0);
            bytes.extend(e.name.as_bytes());
            payload.push(bytes.len());
            bytes.extend(encoded);
        }
        let central_start = bytes.len();
        for (index, e) in entries.iter().enumerate() {
            central.push(bytes.len());
            let encoded = e.compressed.as_ref().unwrap_or(&e.content);
            let method = if e.compressed.is_some() { 8 } else { 0 };
            put32(&mut bytes, 0x02014b50);
            put16(&mut bytes, 0x0314);
            put16(&mut bytes, 20);
            put16(&mut bytes, 0);
            put16(&mut bytes, method);
            put32(&mut bytes, 0);
            put32(&mut bytes, checksum(&e.content));
            put32(&mut bytes, encoded.len() as u32);
            put32(&mut bytes, e.content.len() as u32);
            put16(&mut bytes, e.name.len() as u16);
            put16(&mut bytes, 0);
            put16(&mut bytes, 0);
            put16(&mut bytes, 0);
            put16(&mut bytes, 0);
            put32(&mut bytes, e.mode << 16);
            put32(&mut bytes, local[index] as u32);
            bytes.extend(e.name.as_bytes());
        }
        let end = bytes.len();
        put32(&mut bytes, 0x06054b50);
        put16(&mut bytes, 0);
        put16(&mut bytes, 0);
        put16(&mut bytes, entries.len() as u16);
        put16(&mut bytes, entries.len() as u16);
        put32(&mut bytes, (end - central_start) as u32);
        put32(&mut bytes, central_start as u32);
        put16(&mut bytes, 0);
        Zip {
            bytes,
            local,
            payload,
            central,
            end,
        }
    }
    fn validate(bytes: &[u8]) -> Result<Vec<String>> {
        checked_archive_paths(bytes, &CancellationToken::new())
    }
    #[test]
    fn accepts_stored_deflate_and_resource_metadata() {
        let mut compressed = entry("Komek.app/Contents/hello", b"hello");
        compressed.compressed = Some(vec![203, 72, 205, 201, 201, 7, 0]);
        let archive = zip(vec![compressed, entry("__MACOSX/._Komek.app", b"metadata")]);
        assert_eq!(validate(&archive.bytes).unwrap().len(), 2);
        assert_eq!(std::mem::size_of::<ZStream>(), 112);
    }
    #[test]
    fn unsafe_paths_case_and_unicode_collisions_are_refused() {
        for name in [
            "../bad", "/bad", "a/../bad", "a/./bad", "a//bad", "a\\bad", "a:bad", "a\0bad",
        ] {
            assert!(
                validate(&zip(vec![entry(name, b"x")]).bytes).is_err(),
                "{name:?}"
            );
        }
        for (a, b) in [("App/A", "app/a"), ("App/é", "App/e\u{301}")] {
            assert!(validate(&zip(vec![entry(a, b"x"), entry(b, b"y")]).bytes).is_err());
        }
        for names in [["App/a", "App/a/child"], ["App/a/child", "App/a"]] {
            assert!(validate(&zip(names.iter().map(|n| entry(n, b"x")).collect()).bytes).is_err());
        }
    }
    #[test]
    fn rejects_symlinks_devices_encryption_and_zip64() {
        for mode in [0xa1ff, 0x21ff, 0x11ff, 0x61ff] {
            let mut item = entry("app/link", b"target");
            item.mode = mode;
            assert!(validate(&zip(vec![item]).bytes).is_err());
        }
        for flag in [1, 0x40, 0x2000] {
            let mut z = zip(vec![entry("x", b"y")]);
            set16(&mut z.bytes, z.local[0] + 6, flag);
            set16(&mut z.bytes, z.central[0] + 8, flag);
            assert!(validate(&z.bytes).is_err());
        }
        let mut z = zip(vec![entry("x", b"y")]);
        set16(&mut z.bytes, z.end + 6, 1);
        assert!(validate(&z.bytes).is_err());
        let mut z = zip(vec![entry("x", b"y")]);
        set32(&mut z.bytes, z.central[0] + 24, u32::MAX);
        assert!(validate(&z.bytes).is_err());
        assert!(extra_fields(&[1, 0, 0, 0]).is_err());
        assert!(extra_fields(&[2, 0, 9, 0]).is_err());
        assert!(extra_fields(&[0x0d, 0, 0, 0]).is_err());
        assert!(extra_fields(&[0x6e, 0x75, 0, 0]).is_err());
    }
    #[test]
    fn local_headers_payload_crc_and_inflate_bounds_are_checked() {
        let mut z = zip(vec![entry("app/file", b"payload")]);
        z.bytes[z.local[0] + 30] = b'X';
        assert!(validate(&z.bytes).is_err());
        let mut z = zip(vec![entry("app/file", b"payload")]);
        z.bytes[z.payload[0]] ^= 1;
        assert!(validate(&z.bytes).is_err());
        let mut z = zip(vec![entry("app/file", b"payload")]);
        set32(&mut z.bytes, z.local[0] + 14, 123);
        assert!(validate(&z.bytes).is_err());
        let mut e = entry("app/hello", b"hello");
        e.compressed = Some(vec![203, 72, 205, 201, 201, 7, 0]);
        let mut z = zip(vec![e.clone()]);
        set32(&mut z.bytes, z.local[0] + 22, 4);
        set32(&mut z.bytes, z.central[0] + 24, 4);
        assert!(validate(&z.bytes).is_err());
        e.compressed.as_mut().unwrap().extend(b"trailing");
        assert!(validate(&zip(vec![e]).bytes).is_err());
        assert!(validate_payload(&[203, 72], 8, 5, 0, &CancellationToken::new()).is_err());
    }
    #[test]
    fn overlapping_valid_local_records_are_rejected() {
        let mut z = zip(vec![entry("a", b"first"), entry("b", b"second")]);
        let end = z.payload[1] + b"second".len();
        let size = (end - z.payload[0]) as u32;
        let crc = checksum(&z.bytes[z.payload[0]..end]);
        for base in [z.local[0] + 14, z.central[0] + 16] {
            set32(&mut z.bytes, base, crc);
            set32(&mut z.bytes, base + 4, size);
            set32(&mut z.bytes, base + 8, size);
        }
        assert!(
            validate(&z.bytes)
                .unwrap_err()
                .to_string()
                .contains("перекрывающиеся")
        );
    }
    #[test]
    fn descriptors_are_validated_and_unreferenced_bytes_are_rejected() {
        let mut z = zip(vec![entry("x", b"payload")]);
        let old_central = z.central[0];
        let mut descriptor = vec![];
        put32(&mut descriptor, 0x08074b50);
        put32(&mut descriptor, checksum(b"payload"));
        put32(&mut descriptor, 7);
        put32(&mut descriptor, 7);
        z.bytes.splice(old_central..old_central, descriptor);
        z.central[0] += 16;
        z.end += 16;
        set32(&mut z.bytes, z.end + 16, z.central[0] as u32);
        set16(&mut z.bytes, z.local[0] + 6, 8);
        set16(&mut z.bytes, z.central[0] + 8, 8);
        for offset in [14, 18, 22] {
            set32(&mut z.bytes, z.local[0] + offset, 0);
        }
        assert!(validate(&z.bytes).is_ok());
        z.bytes[old_central + 4] ^= 1;
        assert!(validate(&z.bytes).is_err());
        let mut z = zip(vec![entry("x", b"payload")]);
        z.bytes.insert(0, 0);
        z.central[0] += 1;
        z.end += 1;
        set32(&mut z.bytes, z.central[0] + 42, 1);
        set32(&mut z.bytes, z.end + 16, z.central[0] as u32);
        assert!(validate(&z.bytes).is_err());
    }
    #[test]
    fn archive_counts_sizes_truncations_and_cancellation_are_bounded() {
        let many = zip((0..MAX_ENTRIES + 1)
            .map(|i| entry(&format!("app/{i}"), b""))
            .collect());
        assert!(validate(&many.bytes).is_err());
        let mut z = zip(vec![entry("app/x", b"x")]);
        set32(&mut z.bytes, z.central[0] + 24, MAX_BYTES as u32 + 1);
        assert!(validate(&z.bytes).is_err());
        let z = zip(vec![entry("app/x", b"hello")]);
        for end in 0..z.bytes.len() {
            assert!(validate(&z.bytes[..end]).is_err());
        }
        let cancel = CancellationToken::new();
        cancel.cancel();
        assert!(checked_archive_paths(&z.bytes, &cancel).is_err());
        for index in 0..z.bytes.len() {
            let mut bytes = z.bytes.clone();
            bytes[index] ^= 0xff;
            assert!(std::panic::catch_unwind(|| validate(&bytes)).is_ok());
        }
    }
    #[test]
    fn tree_rejects_links_and_sparse_oversize_without_touching_external_files() {
        let temp = Temp::new();
        let root = temp.0.join("app");
        fs::create_dir(&root).unwrap();
        let outside = temp.0.join("outside");
        fs::write(&outside, b"untouched").unwrap();
        symlink(&outside, root.join("link")).unwrap();
        assert!(validate_tree(&root, &CancellationToken::new()).is_err());
        fs::remove_file(root.join("link")).unwrap();
        fs::hard_link(&outside, root.join("hard")).unwrap();
        assert!(validate_tree(&root, &CancellationToken::new()).is_err());
        fs::remove_file(root.join("hard")).unwrap();
        OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(root.join("large"))
            .unwrap()
            .set_len(MAX_BYTES + 1)
            .unwrap();
        assert!(validate_tree(&root, &CancellationToken::new()).is_err());
        assert_eq!(fs::read(outside).unwrap(), b"untouched");
    }
    #[test]
    fn install_directory_rejects_user_links_and_foreign_files() {
        let temp = Temp::new();
        let target = temp.0.join("real");
        fs::create_dir(&target).unwrap();
        symlink(&target, temp.0.join("alias")).unwrap();
        assert!(validate_install_directory(&temp.0.join("alias/install")).is_err());
        fs::write(temp.0.join("file"), b"keep").unwrap();
        assert!(validate_install_directory(&temp.0.join("file/install")).is_err());
    }
    #[test]
    fn staged_commit_restores_previous_and_preserves_backup_if_rollback_fails() {
        let temp = Temp::new();
        let destination = temp.0.join("destination");
        let candidate = temp.0.join("candidate");
        let backup = temp.0.join("backup");
        fs::write(&destination, b"previous").unwrap();
        fs::write(&candidate, b"next").unwrap();
        let mut calls = 0;
        assert!(
            commit_replacement(&candidate, &destination, &backup, true, |from, to| {
                calls += 1;
                if calls == 2 {
                    return Err(std::io::Error::other("injected replacement failure"));
                }
                fs::rename(from, to)
            })
            .is_err()
        );
        assert_eq!(fs::read(&destination).unwrap(), b"previous");
        assert!(!backup.exists());
        assert_eq!(fs::read(&candidate).unwrap(), b"next");
        let mut calls = 0;
        let error = commit_replacement(&candidate, &destination, &backup, true, |from, to| {
            calls += 1;
            if calls >= 2 {
                return Err(std::io::Error::other("injected failure"));
            }
            fs::rename(from, to)
        })
        .unwrap_err();
        assert!(error.to_string().contains(&backup.display().to_string()));
        assert_eq!(fs::read(&backup).unwrap(), b"previous");
    }
    #[test]
    fn bundle_discovery_ignores_resource_fork_metadata_and_checks_identity() {
        let temp = Temp::new();
        let app = temp.0.join(APP_NAME);
        fs::create_dir_all(app.join("Contents")).unwrap();
        fs::create_dir_all(temp.0.join("__MACOSX/ignored.app")).unwrap();
        fs::write(app.join("Contents/Info.plist"),format!("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>{BUNDLE_ID}</string><key>CFBundleShortVersionString</key><string>0.3.1</string></dict></plist>")).unwrap();
        assert_eq!(application_bundle(&temp.0).unwrap(), app);
        assert_eq!(app_info(&app).unwrap().version, "0.3.1");
        fs::create_dir(temp.0.join("other.app")).unwrap();
        assert!(application_bundle(&temp.0).is_err());
        fs::remove_file(app.join("Contents/Info.plist")).unwrap();
        symlink("/etc/passwd", app.join("Contents/Info.plist")).unwrap();
        assert!(app_info(&app).is_err());
    }
    #[test]
    fn native_manager_and_action_future_are_send_sync() {
        fn send_sync<T: Send + Sync>() {}
        fn send<T: Send>(_: T) {}
        send_sync::<AddonManager>();
        let (ui, _) = UiBridge::channel();
        let manager = AddonManager::new(PathBuf::from("/unused-test-support"), ui);
        send(manager.action("refresh", None, CancellationToken::new()));
    }
    #[test]
    fn native_ditto_archives_pass_the_same_preflight() {
        let temp = Temp::new();
        let app = temp.0.join(APP_NAME);
        fs::create_dir_all(app.join("Contents/MacOS")).unwrap();
        fs::write(app.join("Contents/Info.plist"), b"private test fixture").unwrap();
        fs::write(app.join("Contents/MacOS/KomekHead"), b"fixture bytes").unwrap();
        let archive = temp.0.join("package.zip");
        let status = std::process::Command::new("/usr/bin/ditto")
            .args(["-c", "-k", "--sequesterRsrc", "--keepParent"])
            .arg(&app)
            .arg(&archive)
            .status()
            .unwrap();
        assert!(status.success());
        let paths = validate(&fs::read(archive).unwrap()).unwrap();
        assert!(
            paths
                .iter()
                .any(|p| p.ends_with("Contents/MacOS/KomekHead"))
        );
    }
    #[test]
    fn quarantine_is_preserved_on_private_fixture_files() {
        let temp = Temp::new();
        let source = temp.0.join("source.zip");
        let target = temp.0.join("candidate.app");
        fs::write(&source, b"fixture").unwrap();
        fs::create_dir(&target).unwrap();
        let value = b"0083;00000000;DoppikoTest;private-fixture";
        let source_c = CString::new(source.as_os_str().as_bytes()).unwrap();
        let target_c = CString::new(target.as_os_str().as_bytes()).unwrap();
        unsafe {
            assert_eq!(
                libc::setxattr(
                    source_c.as_ptr(),
                    c"com.apple.quarantine".as_ptr(),
                    value.as_ptr().cast(),
                    value.len(),
                    0,
                    libc::XATTR_NOFOLLOW
                ),
                0
            );
        }
        preserve_quarantine(&source, &target).unwrap();
        let mut result = [0u8; 128];
        let count = unsafe {
            libc::getxattr(
                target_c.as_ptr(),
                c"com.apple.quarantine".as_ptr(),
                result.as_mut_ptr().cast(),
                result.len(),
                0,
                libc::XATTR_NOFOLLOW,
            )
        };
        assert_eq!(count, value.len() as isize);
        assert_eq!(&result[..value.len()], value);
    }
}
