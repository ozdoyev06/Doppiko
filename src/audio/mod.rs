//! Native microphone capture, playback and offline name detection. All custom
//! control/DSP/protocol code is Rust; whisper.cpp is the pinned third-party CPU runtime.
mod capture;
mod dsp;
mod playback;
pub mod recognizer;
pub mod wake;
mod whisper_ffi;
pub mod diagnostics;
pub use capture::{AudioService, Recording, microphone_permission, request_microphone_permission};
pub use dsp::{SignalAnalysis, SignalDecision, condition_pcm, pcm_wav};
pub use playback::PlaybackService;
pub use wake::{OfflineWakeService, WakeEvent, WakeState};

pub use recognizer::ensure_local_model;

#[cfg(test)]
mod thread_contract_tests {
    use super::*;
    fn require_send_sync<T: Send + Sync>() {}
    fn require_send<T: Send>(_: T) {}
    #[test]
    fn native_services_and_async_completion_are_worker_safe() {
        require_send_sync::<AudioService>();
        require_send_sync::<PlaybackService>();
        require_send_sync::<OfflineWakeService>();
        let output = PlaybackService::new();
        // Constructing these futures does not run audio or request permission.
        require_send(output.finish());
        require_send(request_microphone_permission());
    }
}
