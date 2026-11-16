use super::dsp::{SignalAnalysis, SignalDecision};
use anyhow::{Result, anyhow, bail};
use objc2::{AnyThread, rc::Retained, runtime::AnyObject};
use objc2_av_foundation::{AVAuthorizationStatus, AVCaptureDevice, AVMediaTypeAudio};
use objc2_avf_audio::{
    AVAudioCommonFormat, AVAudioFile, AVAudioPCMBuffer, AVAudioRecorder, AVEncoderAudioQualityKey,
    AVEncoderBitRateKey, AVFormatIDKey, AVLinearPCMBitDepthKey, AVLinearPCMIsBigEndianKey,
    AVLinearPCMIsFloatKey, AVNumberOfChannelsKey, AVSampleRateKey,
};
use objc2_foundation::{NSDictionary, NSNumber, NSString, NSURL};
use std::{
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::Instant,
};

#[derive(Clone, Debug)]
pub struct Recording {
    pub data: Vec<u8>,
    pub file_name: String,
    pub mime: String,
    pub duration: f64,
}
impl Recording {
    pub fn wav(pcm: Vec<u8>, rate: u32) -> Self {
        Self {
            duration: pcm.len() as f64 / (rate as f64 * 2.0),
            data: super::dsp::pcm_wav(&pcm, rate),
            file_name: "doppiko-command.wav".into(),
            mime: "audio/wav".into(),
        }
    }
}
pub fn microphone_permission() -> bool {
    unsafe {
        AVMediaTypeAudio.is_some_and(|m| {
            AVCaptureDevice::authorizationStatusForMediaType(m) == AVAuthorizationStatus::Authorized
        })
    }
}
pub async fn request_microphone_permission() -> bool {
    let rx = unsafe {
        let Some(media) = AVMediaTypeAudio else {
            return false;
        };
        let status = AVCaptureDevice::authorizationStatusForMediaType(media);
        if status == AVAuthorizationStatus::Authorized {
            return true;
        }
        if status != AVAuthorizationStatus::NotDetermined {
            return false;
        }
        let (tx, rx) = tokio::sync::oneshot::channel();
        let tx = Arc::new(Mutex::new(Some(tx)));
        let block = block2::RcBlock::new(move |granted: objc2::runtime::Bool| {
            if let Some(tx) = tx.lock().unwrap_or_else(|x| x.into_inner()).take() {
                let _ = tx.send(granted.as_bool());
            }
        });
        AVCaptureDevice::requestAccessForMediaType_completionHandler(media, &block);
        rx
    };
    rx.await.unwrap_or(false)
}
struct Session {
    recorder: Retained<AVAudioRecorder>,
    path: PathBuf,
    started: Instant,
    auto_finish: bool,
    elapsed_bits: AtomicU64,
}
impl Session {
    fn elapsed(&self) -> f64 {
        let current = unsafe { self.recorder.currentTime() };
        if current.is_finite() && current >= 0.0 {
            self.elapsed_bits
                .fetch_max(current.to_bits(), Ordering::Relaxed);
        }
        f64::from_bits(self.elapsed_bits.load(Ordering::Relaxed))
    }
}
impl Drop for Session {
    fn drop(&mut self) {
        unsafe { self.recorder.stop() };
        let _ = std::fs::remove_file(&self.path);
    }
}
#[derive(Clone, Default)]
pub struct AudioService {
    inner: Arc<Mutex<Option<Session>>>,
    generation: Arc<AtomicU64>,
}
impl AudioService {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn start(&self, auto_finish: bool) -> Result<()> {
        self.cancel();
        let token = self.generation.load(Ordering::SeqCst);
        if !microphone_permission() {
            bail!("Разрешите Doppiko доступ к микрофону в настройках macOS.")
        }
        for attempt in 0..3 {
            let extension = if attempt == 2 { "wav" } else { "m4a" };
            let path = std::env::temp_dir().join(format!(
                "doppiko-voice-{}.{}",
                uuid::Uuid::new_v4(),
                extension
            ));
            let url = NSURL::fileURLWithPath(&NSString::from_str(&path.to_string_lossy()));
            use cpal::traits::{DeviceTrait, HostTrait};
            let input_rate = cpal::default_host()
                .default_input_device()
                .and_then(|d| d.default_input_config().ok())
                .map(|c| c.sample_rate().0 as f64)
                .unwrap_or(48000.0);
            let settings = audio_settings(
                extension,
                if extension == "wav" {
                    input_rate
                } else {
                    24000.0
                },
            );
            let recorder_result = unsafe {
                AVAudioRecorder::initWithURL_settings_error(
                    AVAudioRecorder::alloc(),
                    &url,
                    &settings,
                )
            };
            let recorder = match recorder_result {
                Ok(recorder) => recorder,
                Err(error) => {
                    let _ = std::fs::remove_file(&path);
                    if self.generation.load(Ordering::SeqCst) != token {
                        bail!("Запись отменена.");
                    }
                    if attempt == 2 {
                        bail!(
                            "Не удалось создать запись: {}",
                            error.localizedDescription()
                        );
                    }
                    std::thread::sleep(std::time::Duration::from_millis(150));
                    continue;
                }
            };
            let started = unsafe {
                recorder.setMeteringEnabled(true);
                recorder.prepareToRecord()
                    && if auto_finish {
                        recorder.recordForDuration(30.0)
                    } else {
                        recorder.record()
                    }
            };
            if self.generation.load(Ordering::SeqCst) != token {
                unsafe { recorder.stop() };
                let _ = std::fs::remove_file(&path);
                bail!("Запись отменена.");
            }
            if started && unsafe { recorder.isRecording() } {
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600));
                let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
                if self.generation.load(Ordering::SeqCst) != token {
                    unsafe { recorder.stop() };
                    let _ = std::fs::remove_file(&path);
                    bail!("Запись отменена.");
                }
                *guard = Some(Session {
                    recorder,
                    path,
                    started: Instant::now(),
                    auto_finish,
                    elapsed_bits: AtomicU64::new(0.0_f64.to_bits()),
                });
                return Ok(());
            }
            unsafe { recorder.stop() };
            let _ = std::fs::remove_file(path);
            if attempt < 2 {
                std::thread::sleep(std::time::Duration::from_millis(150));
            }
        }
        bail!("Не удалось включить микрофон. Проверьте устройство ввода.")
    }
    pub fn is_recording(&self) -> bool {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .is_some_and(|s| unsafe { s.recorder.isRecording() })
    }
    pub fn elapsed(&self) -> f64 {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .map(Session::elapsed)
            .unwrap_or(0.0)
    }
    pub fn level(&self) -> f64 {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .map(|s| unsafe {
                s.elapsed();
                s.recorder.updateMeters();
                let p = s.recorder.averagePowerForChannel(0) as f64;
                if p.is_finite() {
                    ((p + 55.0) / 55.0).clamp(0.0, 1.0)
                } else {
                    0.0
                }
            })
            .unwrap_or(0.0)
    }
    pub fn timed_limit_reached(&self) -> bool {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .is_some_and(|s| {
                s.auto_finish && (s.elapsed() >= 29.8 || s.started.elapsed().as_secs_f64() >= 30.0)
            })
    }
    pub fn cancel(&self) {
        self.generation.fetch_add(1, Ordering::SeqCst);
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).take();
    }
    pub fn stop(&self) -> Result<Recording> {
        self.generation.fetch_add(1, Ordering::SeqCst);
        let session = self
            .inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
            .ok_or_else(|| anyhow!("Запись отменена."))?;
        let duration = session.elapsed();
        let ended_as_expected =
            unsafe { session.recorder.isRecording() } || (session.auto_finish && duration >= 29.7);
        unsafe { session.recorder.stop() };
        if !ended_as_expected {
            bail!("Запись прервалась до отправки. Команда не отправлена; повторите запись.");
        }
        if duration < 0.25 {
            bail!("Запись слишком короткая. Удерживайте Control + Option, пока говорите.")
        }
        let data = std::fs::read(&session.path)?;
        if data.len() < 128 {
            bail!("Микрофон не записал звук.")
        }
        let (data, extension) = condition_file(&session.path, data)?;
        Ok(Recording {
            duration,
            data,
            file_name: format!("utterance.{extension}"),
            mime: if extension == "m4a" {
                "audio/mp4"
            } else {
                "audio/wav"
            }
            .into(),
        })
    }
}
fn audio_settings(extension: &str, rate: f64) -> Retained<NSDictionary<NSString, AnyObject>> {
    unsafe {
        let mut keys = vec![
            AVFormatIDKey.unwrap(),
            AVSampleRateKey.unwrap(),
            AVNumberOfChannelsKey.unwrap(),
        ];
        let mut values = vec![
            NSNumber::new_u32(if extension == "wav" {
                0x6c70636d
            } else {
                0x61616320
            }),
            NSNumber::new_f64(rate),
            NSNumber::new_u32(1),
        ];
        if extension == "wav" {
            keys.extend([
                AVLinearPCMBitDepthKey.unwrap(),
                AVLinearPCMIsFloatKey.unwrap(),
                AVLinearPCMIsBigEndianKey.unwrap(),
            ]);
            values.extend([
                NSNumber::new_u32(16),
                NSNumber::new_bool(false),
                NSNumber::new_bool(false),
            ]);
        } else {
            keys.extend([
                AVEncoderBitRateKey.unwrap(),
                AVEncoderAudioQualityKey.unwrap(),
            ]);
            values.extend([NSNumber::new_u32(64000), NSNumber::new_u32(96)]);
        }
        let refs: Vec<&AnyObject> = values.iter().map(|v| -> &AnyObject { v }).collect();
        NSDictionary::from_slices(&keys, &refs)
    }
}
fn condition_file(path: &Path, original: Vec<u8>) -> Result<(Vec<u8>, String)> {
    unsafe {
        let url = NSURL::fileURLWithPath(&NSString::from_str(&path.to_string_lossy()));
        let input = AVAudioFile::initForReading_commonFormat_interleaved_error(
            AVAudioFile::alloc(),
            &url,
            AVAudioCommonFormat::PCMFormatFloat32,
            false,
        )
        .map_err(|error| {
            anyhow!(
                "Не удалось проверить аудиозапись: {} ({} {}).",
                error.localizedDescription(),
                error.domain(),
                error.code()
            )
        })?;
        let format = input.processingFormat();
        let rate = format.sampleRate();
        let channels = format.channelCount() as usize;
        let buffer = AVAudioPCMBuffer::initWithPCMFormat_frameCapacity(
            AVAudioPCMBuffer::alloc(),
            &format,
            8192,
        )
        .ok_or_else(|| anyhow!("Не удалось подготовить аудио."))?;
        let mut analysis = SignalAnalysis::new(rate);
        while let Some(count) = read_audio_chunk(&input, &buffer)? {
            let ptr = buffer.floatChannelData();
            if ptr.is_null() {
                bail!("Неподдерживаемый формат микрофона.")
            }
            analysis.consume(std::slice::from_raw_parts((*ptr).as_ptr(), count));
        }
        let decision: SignalDecision = analysis.finish();
        if !decision.valid() {
            bail!("Некорректный сигнал микрофона.")
        }
        if !decision.has_signal() {
            bail!("Микрофон не записал звук.")
        }
        let original_extension = path
            .extension()
            .and_then(|x| x.to_str())
            .unwrap_or("wav")
            .to_string();
        if decision.gain <= 1.0 {
            return Ok((original, original_extension));
        }
        let output_path =
            std::env::temp_dir().join(format!("doppiko-conditioned-{}.m4a", uuid::Uuid::new_v4()));
        struct Cleanup(PathBuf);
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = std::fs::remove_file(&self.0);
            }
        }
        let _cleanup = Cleanup(output_path.clone());
        let output_url =
            NSURL::fileURLWithPath(&NSString::from_str(&output_path.to_string_lossy()));
        let settings = audio_settings("m4a", rate);
        let output = AVAudioFile::initForWriting_settings_commonFormat_interleaved_error(
            AVAudioFile::alloc(),
            &output_url,
            &settings,
            AVAudioCommonFormat::PCMFormatFloat32,
            false,
        )
        .map_err(|error| {
            anyhow!(
                "Не удалось подготовить тихую запись: {} ({} {}).",
                error.localizedDescription(),
                error.domain(),
                error.code()
            )
        })?;
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&output_path, std::fs::Permissions::from_mode(0o600))?;
        input.setFramePosition(0);
        while let Some(count) = read_audio_chunk(&input, &buffer)? {
            let ptr = buffer.floatChannelData();
            if ptr.is_null() {
                bail!("Неподдерживаемый формат микрофона.");
            }
            for channel in 0..channels {
                let samples = std::slice::from_raw_parts_mut((*ptr.add(channel)).as_ptr(), count);
                for v in samples {
                    *v = (*v as f64 * decision.gain).clamp(-0.92, 0.92) as f32;
                }
            }
            output.writeFromBuffer_error(&buffer).map_err(|error| {
                anyhow!(
                    "Не удалось сохранить тихую запись: {} ({} {}).",
                    error.localizedDescription(),
                    error.domain(),
                    error.code()
                )
            })?;
        }
        drop(output);
        let data = std::fs::read(&output_path)?;
        Ok((data, "m4a".into()))
    }
}

/// AVAudioFile returns NO (and sometimes no NSError) for a read started exactly
/// at EOF. Do not treat that as decoder failure, or issue that read at all.
/// Request only the remaining frames, including a final partial buffer; real
/// failures before the declared end remain errors and no partial voice is sent.
unsafe fn read_audio_chunk(
    input: &AVAudioFile,
    buffer: &AVAudioPCMBuffer,
) -> Result<Option<usize>> {
    unsafe {
        let position = input.framePosition();
        let length = input.length();
        if position < 0 || length < 0 || position > length {
            bail!("Некорректная позиция аудиодекодера ({position}/{length}).");
        }
        if position == length {
            return Ok(None);
        }
        let frames = (length - position).min(buffer.frameCapacity() as i64) as u32;
        if frames == 0 {
            bail!("Аудиобуфер не содержит свободных кадров.");
        }
        buffer.setFrameLength(0);
        input.readIntoBuffer_frameCount_error(buffer, frames).map_err(|error| {
            anyhow!("Не удалось прочитать аудио: {} ({} {}; кадр {position}/{length}, запрошено {frames}).", error.localizedDescription(), error.domain(), error.code())
        })?;
        let count = buffer.frameLength();
        if count == 0 || count > frames || input.framePosition() <= position {
            bail!("Аудиозапись закончилась до заявленной длины ({position}/{length}).");
        }
        Ok(Some(count as usize))
    }
}

#[cfg(test)]
mod decoder_tests {
    use super::*;
    use std::process::Command;
    struct FixtureDirectory(PathBuf);
    impl FixtureDirectory {
        fn new() -> Self {
            let path = std::env::temp_dir()
                .join(format!("doppiko-decoder-fixture-{}", uuid::Uuid::new_v4()));
            std::fs::create_dir(&path).unwrap();
            Self(path)
        }
    }
    impl Drop for FixtureDirectory {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
    fn fixture(root: &Path, frames: usize, rate: u32, amplitude: f64) -> (PathBuf, PathBuf) {
        let mut pcm = Vec::with_capacity(frames * 2);
        for n in 0..frames {
            let t = n as f64 / rate as f64;
            let envelope = if (t * 3.1).floor() as usize % 3 == 0 {
                0.06
            } else {
                0.6 + 0.4 * (t * 5.0).sin().powi(2)
            };
            let sample = (amplitude
                * envelope
                * (std::f64::consts::TAU * (150.0 * t + 67.0 * t * t)).sin()
                * 32767.0)
                .round() as i16;
            pcm.extend_from_slice(&sample.to_le_bytes());
        }
        let wav = root.join("source.wav");
        let aac = root.join("source.m4a");
        std::fs::write(&wav, super::super::dsp::pcm_wav(&pcm, rate)).unwrap();
        let result = Command::new("/usr/bin/afconvert")
            .arg(&wav)
            .arg(&aac)
            .args(["-f", "m4af", "-d", "aac", "-b", "64000"])
            .output()
            .unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        (wav, aac)
    }
    fn decoded_frames(path: &Path) -> Result<(i64, usize)> {
        unsafe {
            let url = NSURL::fileURLWithPath(&NSString::from_str(path.to_str().unwrap()));
            let input = AVAudioFile::initForReading_commonFormat_interleaved_error(
                AVAudioFile::alloc(),
                &url,
                AVAudioCommonFormat::PCMFormatFloat32,
                false,
            )
            .map_err(|error| anyhow!("{}", error.localizedDescription()))?;
            let format = input.processingFormat();
            let buffer = AVAudioPCMBuffer::initWithPCMFormat_frameCapacity(
                AVAudioPCMBuffer::alloc(),
                &format,
                8192,
            )
            .unwrap();
            let length = input.length();
            let mut total = 0;
            while let Some(count) = read_audio_chunk(&input, &buffer)? {
                total += count;
            }
            // Repeated EOF checks never call the decoder or invent an error.
            assert!(read_audio_chunk(&input, &buffer)?.is_none());
            assert_eq!(input.framePosition(), length);
            Ok((length, total))
        }
    }
    #[test]
    fn native_aac_and_wav_preserve_the_final_partial_buffer_without_eof_read() {
        let root = FixtureDirectory::new();
        let frames = 29689;
        let (wav, aac) = fixture(&root.0, frames, 24000, 0.25);
        for path in [wav, aac] {
            let (declared, decoded) = decoded_frames(&path).unwrap();
            assert_eq!(declared, frames as i64);
            assert_eq!(decoded, frames);
            let original = std::fs::read(&path).unwrap();
            let (conditioned, extension) = condition_file(&path, original.clone()).unwrap();
            assert_eq!(
                conditioned, original,
                "healthy input bytes must remain exact"
            );
            assert_eq!(extension, path.extension().unwrap().to_str().unwrap());
        }
    }
    #[test]
    fn native_quiet_aac_and_native_rate_wav_condition_complete_long_input() {
        for rate in [24000, 48000] {
            let root = FixtureDirectory::new();
            let frames = rate as usize * 13 + 317;
            let (wav, aac) = fixture(&root.0, frames, rate, 0.005);
            for (index, path) in [wav, aac].into_iter().enumerate() {
                let original = std::fs::read(&path).unwrap();
                let (conditioned, extension) = condition_file(&path, original.clone()).unwrap();
                assert_eq!(extension, "m4a");
                assert_ne!(
                    conditioned, original,
                    "quiet variable signal must take the encoding pass"
                );
                let output = root.0.join(format!("conditioned-{index}.m4a"));
                std::fs::write(&output, conditioned).unwrap();
                let (length, decoded) = decoded_frames(&output).unwrap();
                assert_eq!(
                    length, frames as i64,
                    "AAC packet metadata must preserve the complete duration"
                );
                assert_eq!(decoded, frames);
            }
        }
    }
    #[test]
    fn native_decoder_rejects_corrupt_aac_and_wav_instead_of_accepting_partial_voice() {
        let root = FixtureDirectory::new();
        let (wav, aac) = fixture(&root.0, 29689, 24000, 0.25);
        let mut bad_wav = std::fs::read(&wav).unwrap();
        bad_wav[..4].copy_from_slice(b"BAD!");
        let mut bad_aac = std::fs::read(&aac).unwrap();
        bad_aac.truncate(24);
        for (name, bytes) in [("corrupt.wav", bad_wav), ("corrupt.m4a", bad_aac)] {
            let path = root.0.join(name);
            std::fs::write(&path, &bytes).unwrap();
            assert!(condition_file(&path, bytes).is_err(), "{name}");
        }
    }
}
