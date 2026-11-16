use anyhow::Result;
use doppiko::{app::AppController, bridge::UiBridge, config::Settings, launch::InstanceGuard};

fn main() {
    if let Err(error) = run() {
        eprintln!("Doppiko: {error}");
        std::process::exit(1);
    }
}
fn run() -> Result<()> {
    let arguments = std::env::args().collect::<Vec<_>>();
    if let Some(i) = arguments.iter().position(|s| s == "--web-check") {
        let directory = arguments
            .get(i + 1)
            .ok_or_else(|| anyhow::anyhow!("--web-check requires an output directory"))?;
        return doppiko::model::diagnostics::web_check(std::path::Path::new(directory));
    }
    if let Some(i) = arguments.iter().position(|s| s == "--audio-check") {
        let directory = arguments
            .get(i + 1)
            .ok_or_else(|| anyhow::anyhow!("--audio-check requires an output directory"))?;
        return doppiko::audio::diagnostics::run(std::path::Path::new(directory));
    }
    if let Some(i) = arguments.iter().position(|s| s == "--api-check") {
        let directory = arguments
            .get(i + 1)
            .ok_or_else(|| anyhow::anyhow!("--api-check requires an output directory"))?;
        return doppiko::model::diagnostics::run(std::path::Path::new(directory));
    }
    if arguments.iter().any(|s| s == "--version") {
        println!("Doppiko {} · Rust · macOS", env!("CARGO_PKG_VERSION"));
        return Ok(());
    }
    if arguments.iter().any(|s| s == "--help" || s == "-h") {
        println!(
            "Doppiko — native Rust macOS voice and desktop agent\n\nDoppiko                      Launch the application\nDoppiko --hotkey-launch      Background hotkey launch\nDoppiko --preview            Offline interface preview (no API requests)\nDoppiko --snapshot DIRECTORY Export owned-interface QA images offline\nDoppiko --stream-check DIR   Offline chat stream delivery and responsiveness check\nDoppiko --native-check DIR   Check native services using disposable owned windows\nDoppiko --audio-check DIR    Local microphone/silent-playback check, no API\nDoppiko --api-check DIR      Small live function/speech/transcription check (paid API)\nDoppiko --web-check DIR      One live web search with citations (paid API)\nDoppiko --version            Show the installed version"
        );
        return Ok(());
    }
    let preview = arguments.iter().any(|s| {
        matches!(
            s.as_str(),
            "--preview" | "--snapshot" | "--native-check" | "--native-fixture" | "--stream-check"
        )
    });
    let hotkey = arguments.iter().any(|s| s == "--hotkey-launch");
    let support = if let Some(i) = arguments.iter().position(|s| s == "--native-fixture") {
        let directory = arguments
            .get(i + 2)
            .ok_or_else(|| anyhow::anyhow!("--native-fixture requires an ID and directory"))?;
        std::path::PathBuf::from(directory).join("support")
    } else if preview {
        std::env::temp_dir().join(format!("Doppiko-preview-{}", uuid::Uuid::new_v4()))
    } else {
        Settings::support_directory()
    };
    let guard = if preview {
        None
    } else {
        match InstanceGuard::acquire(&support)? {
            Some(guard) => Some(guard),
            None => {
                if !hotkey {
                    doppiko::launch::activate_existing();
                }
                return Ok(());
            }
        }
    };
    if preview {
        let mut settings = Settings::default();
        settings.setup_completed = true;
        settings.sound_enabled = false;
        settings.wake_enabled = false;
        settings.screen_enabled = false;
        settings.computer_enabled = false;
        settings.legacy_spent_usd = 0.0;
        settings.save(&support)?;
    }
    let (ui, receiver) = UiBridge::channel();
    let controller = if preview {
        AppController::new_offline(ui, support.clone())?
    } else {
        AppController::new(ui, support.clone())?
    };
    if !preview {
        if let Err(error) = doppiko::launch::install_hotkey_helper() {
            eprintln!("Doppiko hotkey helper: {error}");
        }
    }
    let result = doppiko::ui::run(controller.clone(), receiver, hotkey);
    controller.shutdown();
    drop(guard);
    if preview {
        let _ = std::fs::remove_dir_all(&support);
    }
    result
}
