//! Opt-in local device smoke check: audio is never persisted or sent online.
use super::{AudioService, PlaybackService, microphone_permission};
use anyhow::{Result, ensure};
use serde_json::json;
use std::{path::Path, time::Duration};

pub fn run(directory: &Path) -> Result<()> {
    let result = check(directory);
    if let Err(error) = &result {
        let _ = crate::storage::atomic_json(
            &directory.join("audio-report.json"),
            &json!({"outcome":"failed","error":error.to_string(),"network_used":false,"audio_persisted":false}),
        );
    }
    result
}
fn check(directory: &Path) -> Result<()> {
    crate::storage::private_directory(directory)?;
    let mut report =
        json!({"network_used":false,"audio_persisted":false,"permissions_prompted":false});
    if microphone_permission() {
        let audio = AudioService::new();
        audio.start(false)?;
        let mut level = 0.0_f64;
        for _ in 0..12 {
            std::thread::sleep(Duration::from_millis(100));
            level = level.max(audio.level());
        }
        let recording = audio.stop()?;
        ensure!(
            recording.duration >= 0.8 && !recording.data.is_empty(),
            "Native microphone recording did not produce a complete local file"
        );
        report["microphone"] = json!({"outcome":"passed","duration":recording.duration,"encoded_bytes":recording.data.len(),"mime":recording.mime,"peak_level":level});
        drop(recording);
    } else {
        report["microphone"] = json!({"outcome":"inconclusive","reason":"Microphone permission is not already granted"});
    }
    let output = PlaybackService::new();
    output.start()?;
    output.append_pcm(&vec![0; 24_000])?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    runtime.block_on(output.finish())?;
    output.stop();
    report["playback"] = json!({"outcome":"passed","samples":"silent_PCM_only","queued_samples_after":output.queued_samples()});
    report["outcome"] = json!(if report["microphone"]["outcome"] == "passed" {
        "passed"
    } else {
        "inconclusive"
    });
    crate::storage::atomic_json(&directory.join("audio-report.json"), &report)?;
    println!(
        "DOPPIKO_AUDIO_CHECK_COMPLETE {}",
        directory.join("audio-report.json").display()
    );
    Ok(())
}
