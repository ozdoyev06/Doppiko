use std::{
    fs::OpenOptions,
    os::{fd::AsRawFd, unix::fs::OpenOptionsExt},
    path::PathBuf,
    time::{Duration, Instant},
};

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGEventSourceFlagsState(state: i32) -> u64;
}
fn main() {
    let arguments = std::env::args().collect::<Vec<_>>();
    let Some(index) = arguments.iter().position(|s| s == "--app-path") else {
        return;
    };
    let Some(app) = arguments.get(index + 1).map(PathBuf::from) else {
        return;
    };
    if app.extension().and_then(|v| v.to_str()) != Some("app") {
        return;
    }
    let support = doppiko::config::Settings::support_directory();
    let settings = support.join("settings.json");
    let mut chord = "controlOption".to_string();
    let mut checked = Instant::now() - Duration::from_secs(3);
    let mut armed = false;
    let mut last_launch = Instant::now() - Duration::from_secs(10);
    loop {
        if checked.elapsed() > Duration::from_secs(2) {
            if let Ok(bytes) = doppiko::storage::bounded_read(&settings, 65_536) {
                if let Ok(value) = serde_json::from_slice::<doppiko::config::Settings>(&bytes) {
                    chord = value.activation_chord;
                }
            }
            checked = Instant::now();
        }
        let flags = unsafe { CGEventSourceFlagsState(1) };
        let mask = doppiko::launch::chord_mask(&chord);
        let held = flags & mask == mask;
        if !held {
            armed = true;
        }
        if held && armed && last_launch.elapsed() > Duration::from_secs(3) {
            armed = false;
            let locked = doppiko::platform::session_locked();
            if !locked {
                if let Ok(file) = OpenOptions::new()
                    .read(true)
                    .write(true)
                    .custom_flags(libc::O_NOFOLLOW)
                    .open(support.join("gui-instance.lock"))
                {
                    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0
                    {
                        unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_UN) };
                        let _ = std::process::Command::new("/usr/bin/open")
                            .arg("-g")
                            .arg(&app)
                            .args(["--args", "--hotkey-launch"])
                            .status();
                        last_launch = Instant::now();
                    }
                } else if !support.join("gui-instance.lock").exists() {
                    let _ = std::process::Command::new("/usr/bin/open")
                        .arg("-g")
                        .arg(&app)
                        .args(["--args", "--hotkey-launch"])
                        .status();
                    last_launch = Instant::now();
                }
            }
        }
        std::thread::sleep(Duration::from_millis(35));
    }
}
