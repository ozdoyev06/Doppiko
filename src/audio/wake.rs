use super::{
    capture::{Recording, microphone_permission},
    dsp::{self, Resampler, SAMPLE_RATE},
    recognizer::{self, Observation, Recognizer},
};
use anyhow::{Result, anyhow, bail};
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use std::{
    collections::VecDeque,
    path::PathBuf,
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicBool, Ordering},
        mpsc::{self, Receiver, SyncSender},
    },
    time::Duration,
};
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WakeState {
    Stopped,
    Starting,
    Armed,
    Listening,
}
#[derive(Clone, Debug)]
pub enum WakeEvent {
    State(WakeState),
    Level(f64),
    Activated { sample: i64 },
    Command(Recording),
    QuietCancel,
    Error(String),
}
#[derive(Clone)]
struct Chunk {
    pcm: Vec<u8>,
    db: f64,
}
#[derive(Clone)]
struct Frame {
    pcm: Vec<u8>,
    first: i64,
    tail: bool,
}
#[derive(Default)]
struct Inbox {
    frame: Mutex<Option<Frame>>,
    signal: Condvar,
}
enum Inference {
    Ready,
    Result(Frame, Observation),
    Failure(String),
}
#[derive(Default)]
pub struct OfflineWakeService {
    cancel: Mutex<Option<Arc<AtomicBool>>>,
}
/// UI language must not change the name detector's phonetic model. The pinned
/// multilingual model recognizes Доппико/Доппика (and spoken Doppiko) reliably
/// with Russian name conditioning; command transcription is handled separately.
fn acoustic_language(_ui_language: &str) -> &'static str {
    "ru"
}
impl OfflineWakeService {
    pub fn new() -> Self {
        Self::default()
    }
    /// `ui_language` is accepted for caller compatibility. Wake-name acoustics
    /// use the same classifier for every UI locale, including the English UI.
    pub fn start(&self, ui_language: &str) -> Result<Receiver<WakeEvent>> {
        self.start_with_model(ui_language, recognizer::model_path())
    }
    pub fn start_with_model(
        &self,
        ui_language: &str,
        model: PathBuf,
    ) -> Result<Receiver<WakeEvent>> {
        self.stop();
        if !microphone_permission() {
            bail!("Разрешите Doppiko доступ к микрофону.")
        }
        let (tx, rx) = mpsc::channel();
        let cancel = Arc::new(AtomicBool::new(false));
        *self.cancel.lock().unwrap_or_else(|e| e.into_inner()) = Some(cancel.clone());
        let language = acoustic_language(ui_language).to_string();
        std::thread::Builder::new()
            .name("doppiko-wake-audio".into())
            .spawn(move || {
                let _ = tx.send(WakeEvent::State(WakeState::Starting));
                if let Err(error) = listen(&language, &model, cancel.clone(), &tx) {
                    if !cancel.load(Ordering::Relaxed) {
                        let _ = tx.send(WakeEvent::Error(error.to_string()));
                    }
                }
                cancel.store(true, Ordering::Relaxed);
                let _ = tx.send(WakeEvent::State(WakeState::Stopped));
            })?;
        Ok(rx)
    }
    pub fn rearm(&self, language: &str) -> Result<Receiver<WakeEvent>> {
        self.start(language)
    }
    pub fn stop(&self) {
        if let Some(cancel) = self.cancel.lock().unwrap_or_else(|e| e.into_inner()).take() {
            cancel.store(true, Ordering::SeqCst)
        }
    }
}
impl Drop for OfflineWakeService {
    fn drop(&mut self) {
        self.stop()
    }
}
struct Ring {
    entries: VecDeque<(i64, Chunk)>,
    end: i64,
    capacity: i64,
}
impl Ring {
    fn new(seconds: f64) -> Self {
        Self {
            entries: VecDeque::new(),
            end: 0,
            capacity: (seconds * 24000.0) as i64,
        }
    }
    fn push(&mut self, c: Chunk) {
        let n = c.pcm.len() as i64 / 2;
        self.entries.push_back((self.end, c));
        self.end += n;
        while self
            .entries
            .front()
            .is_some_and(|(s, c)| *s + c.pcm.len() as i64 / 2 <= self.end - self.capacity)
        {
            self.entries.pop_front();
        }
    }
    fn start(&self) -> i64 {
        self.entries.front().map(|x| x.0).unwrap_or(self.end)
    }
    fn pcm(&self, first: i64) -> Vec<u8> {
        let mut out = Vec::new();
        for (s, c) in &self.entries {
            let end = *s + c.pcm.len() as i64 / 2;
            if end > first {
                let skip = (first - *s).max(0) as usize * 2;
                out.extend_from_slice(&c.pcm[skip.min(c.pcm.len())..]);
            }
        }
        out
    }
}
struct WindowGate {
    ring: Ring,
    requested: i64,
    last_voice: i64,
    voiced: i64,
    floor: f64,
    tail_sent: bool,
}
impl WindowGate {
    fn new() -> Self {
        Self {
            ring: Ring::new(3.0),
            requested: 0,
            last_voice: 0,
            voiced: 0,
            floor: -62.0,
            tail_sent: true,
        }
    }
    fn push(&mut self, c: &Chunk) -> Option<Frame> {
        self.ring.push(c.clone());
        let total = self.ring.end;
        let threshold = (-44.0_f64).max((-28.0_f64).min(self.floor + 12.0));
        let voiced = c.db > threshold;
        self.floor = self.floor * 0.985 + c.db.clamp(-90.0, -25.0) * 0.015;
        if voiced {
            self.voiced += c.pcm.len() as i64 / 2;
            self.last_voice = total;
            self.tail_sent = false
        }
        let regular = voiced && self.voiced >= 14400 && total - self.requested >= 18000;
        let tail =
            !voiced && !self.tail_sent && self.voiced >= 6000 && total - self.last_voice >= 6000;
        if !regular && !tail {
            return None;
        }
        self.requested = total;
        if tail {
            self.tail_sent = true;
            self.voiced = 0
        }
        let pcm = self.ring.pcm((total - 72000).max(0));
        Some(Frame {
            first: total - pcm.len() as i64 / 2,
            pcm,
            tail,
        })
    }
}
struct Command {
    wake_end: i64,
    pcm: Vec<u8>,
    delivered: i64,
    last_voice: i64,
    voiced: i64,
    has_speech: bool,
    has_words: bool,
}
fn listen(
    language: &str,
    model: &std::path::Path,
    cancel: Arc<AtomicBool>,
    events: &mpsc::Sender<WakeEvent>,
) -> Result<()> {
    let inbox = Arc::new(Inbox::default());
    let (itx, irx) = mpsc::channel();
    let worker_inbox = inbox.clone();
    let worker_cancel = cancel.clone();
    let model = model.to_path_buf();
    let language = language.to_string();
    let processing = Arc::new(AtomicBool::new(false));
    let busy = processing.clone();
    std::thread::Builder::new()
        .name("doppiko-wake-inference".into())
        .spawn(move || {
            let mut recognizer = match Recognizer::load(&model, &language, worker_cancel.clone()) {
                Ok(r) => r,
                Err(e) => {
                    let _ = itx.send(Inference::Failure(e.to_string()));
                    return;
                }
            };
            let _ = itx.send(Inference::Ready);
            while !worker_cancel.load(Ordering::Relaxed) {
                let mut guard = worker_inbox.frame.lock().unwrap_or_else(|x| x.into_inner());
                if guard.is_none() {
                    let (g, _) = worker_inbox
                        .signal
                        .wait_timeout(guard, Duration::from_millis(100))
                        .unwrap_or_else(|x| x.into_inner());
                    guard = g;
                }
                let Some(frame) = guard.take() else { continue };
                drop(guard);
                busy.store(true, Ordering::Relaxed);
                let result = recognizer.infer(&frame.pcm, 24000, frame.first);
                busy.store(false, Ordering::Relaxed);
                if worker_cancel.load(Ordering::Relaxed) {
                    break;
                }
                match result {
                    Ok(o) => {
                        let _ = itx.send(Inference::Result(frame, o));
                    }
                    Err(e) => {
                        let _ = itx.send(Inference::Failure(e.to_string()));
                        break;
                    }
                }
            }
        })?;
    loop {
        if cancel.load(Ordering::Relaxed) {
            return Ok(());
        }
        match irx.recv_timeout(Duration::from_millis(100)) {
            Ok(Inference::Ready) => break,
            Ok(Inference::Failure(e)) => bail!(e),
            Err(mpsc::RecvTimeoutError::Timeout) => continue,
            _ => bail!("Локальный распознаватель завершился."),
        }
    }
    let (chunks, rx) = mpsc::sync_channel(256);
    let dropped = Arc::new(AtomicBool::new(false));
    let stream = input_stream(chunks, dropped.clone())?;
    stream.play()?;
    let _ = events.send(WakeEvent::State(WakeState::Armed));
    let mut ring = Ring::new(16.0);
    let mut gate = WindowGate::new();
    let mut command: Option<Command> = None;
    let mut floor = -62.0_f64;
    while !cancel.load(Ordering::Relaxed) {
        if dropped.load(Ordering::Relaxed) {
            bail!("Поток микрофона прервался. Повторите голосовой вызов.")
        }
        while let Ok(item) = irx.try_recv() {
            match item {
                Inference::Failure(e) => bail!(e),
                Inference::Ready => {}
                Inference::Result(frame, o) => {
                    if command.is_none() && o.recognized && (frame.tail || o.has_command_words) {
                        if let Some(end) = o.keyword_end_sample {
                            let first =
                                (o.keyword_start_sample.unwrap_or(end - 30000) - 2400).max(0);
                            if first >= ring.start() && end <= ring.end + 480 {
                                let mut cmd = Command {
                                    wake_end: end,
                                    pcm: ring.pcm(first),
                                    delivered: ring.end,
                                    last_voice: ring.end,
                                    voiced: 0,
                                    has_speech: false,
                                    has_words: o.has_command_words,
                                };
                                for (s, c) in &ring.entries {
                                    let finish = *s + c.pcm.len() as i64 / 2;
                                    if finish > end
                                        && c.db > (-44.0_f64).max((-25.0_f64).min(floor + 12.0))
                                    {
                                        cmd.voiced += (finish - end.max(*s)).max(0);
                                        cmd.last_voice = finish;
                                    }
                                }
                                cmd.has_speech = cmd.voiced >= 5280;
                                command = Some(cmd);
                                let _ = events.send(WakeEvent::Activated { sample: end });
                                let _ = events.send(WakeEvent::State(WakeState::Listening));
                            }
                        }
                    }
                    if let Some(cmd) = command.as_mut() {
                        if o.has_words
                            && o.last_word_start_sample
                                .is_some_and(|s| s >= cmd.wake_end - 480)
                            && o.speech_end_sample.is_some_and(|e| e > cmd.wake_end + 2400)
                        {
                            cmd.has_words = true;
                        }
                    }
                }
            }
        }
        let c = match rx.recv_timeout(Duration::from_millis(50)) {
            Ok(c) => c,
            Err(mpsc::RecvTimeoutError::Timeout) => continue,
            Err(_) => bail!("Микрофон завершил запись."),
        };
        ring.push(c.clone());
        if command.as_ref().is_none_or(|c| !c.has_words) {
            if let Some(frame) = gate.push(&c) {
                *inbox.frame.lock().unwrap_or_else(|x| x.into_inner()) = Some(frame);
                inbox.signal.notify_one();
            }
        }
        let threshold = (-44.0_f64).max((-25.0_f64).min(floor + 12.0));
        let voiced = c.db > threshold;
        if command.is_none() {
            floor = floor * 0.985 + c.db.clamp(-90.0, -25.0) * 0.015;
        }
        if let Some(cmd) = command.as_mut() {
            cmd.pcm.extend_from_slice(&c.pcm);
            let _ = events.send(WakeEvent::Level(((c.db + 55.0) / 55.0).clamp(0.0, 1.0)));
            if ring.end > cmd.wake_end && voiced {
                cmd.voiced += (c.pcm.len() / 2) as i64;
                cmd.last_voice = ring.end;
                if cmd.voiced >= 5280 {
                    cmd.has_speech = true;
                }
            } else if !cmd.has_speech {
                cmd.voiced = 0;
            }
            if cmd.pcm.len() > 7_999_956 {
                bail!("Голосовая команда слишком велика. Повторите короче.")
            }
            let quiet = (ring.end - cmd.last_voice) as f64 / 24000.0;
            let since = (ring.end - cmd.delivered) as f64 / 24000.0;
            let waiting = processing.load(Ordering::Relaxed)
                || inbox
                    .frame
                    .lock()
                    .unwrap_or_else(|x| x.into_inner())
                    .is_some();
            if cmd.has_speech && quiet >= 1.1 {
                if !cmd.has_words && waiting && quiet < 12.5 {
                    continue;
                }
                if cmd.has_words {
                    let (pcm, d) = dsp::condition_pcm(&cmd.pcm, SAMPLE_RATE);
                    if d.valid() && d.has_signal() {
                        let _ = events.send(WakeEvent::Command(Recording::wav(pcm, SAMPLE_RATE)));
                        return Ok(());
                    }
                }
                let _ = events.send(WakeEvent::QuietCancel);
                return Ok(());
            }
            if !cmd.has_speech && since >= 4.0
                || !cmd.has_words && since >= 4.0 && (!waiting || since >= 16.5)
            {
                let _ = events.send(WakeEvent::QuietCancel);
                return Ok(());
            }
        }
    }
    let _ = stream.pause();
    Ok(())
}
fn input_stream(tx: SyncSender<Chunk>, failed: Arc<AtomicBool>) -> Result<cpal::Stream> {
    let host = cpal::default_host();
    let device = host
        .default_input_device()
        .ok_or_else(|| anyhow!("Микрофон недоступен."))?;
    let format = device.default_input_config()?;
    let config: cpal::StreamConfig = format.clone().into();
    match format.sample_format() {
        cpal::SampleFormat::F32 => build_input::<f32>(&device, &config, tx, failed),
        cpal::SampleFormat::I16 => build_input::<i16>(&device, &config, tx, failed),
        cpal::SampleFormat::I32 => build_input::<i32>(&device, &config, tx, failed),
        cpal::SampleFormat::U16 => build_input::<u16>(&device, &config, tx, failed),
        _ => bail!("Неподдерживаемый формат микрофона."),
    }
}
fn build_input<T>(
    device: &cpal::Device,
    config: &cpal::StreamConfig,
    tx: SyncSender<Chunk>,
    failed: Arc<AtomicBool>,
) -> Result<cpal::Stream>
where
    T: cpal::SizedSample + cpal::Sample,
    f32: cpal::FromSample<T>,
{
    let channels = config.channels as usize;
    let mut resampler = Resampler::new(config.sample_rate.0, SAMPLE_RATE);
    let fault = failed.clone();
    Ok(device.build_input_stream(
        config,
        move |data: &[T], _: &cpal::InputCallbackInfo| {
            let mono: Vec<f32> = data
                .chunks_exact(channels)
                .map(|frame| {
                    frame.iter().map(|&s| s.to_sample::<f32>()).sum::<f32>() / channels as f32
                })
                .collect();
            let values = resampler.push(&mono);
            if values.is_empty() {
                return;
            }
            let rms = (values.iter().map(|&x| (x as f64).powi(2)).sum::<f64>()
                / values.len() as f64)
                .sqrt();
            let pcm = dsp::to_pcm(&values);
            if tx
                .try_send(Chunk {
                    pcm,
                    db: dsp::dbfs(rms),
                })
                .is_err()
            {
                fault.store(true, Ordering::Relaxed);
            }
        },
        move |_| {
            failed.store(true, Ordering::Relaxed);
        },
        None,
    )?)
}

/// Same bounded JSONL protocol as the old worker; ordinary transcripts never
/// leave this function. It has no microphone/network/file-of-audio access.
pub fn worker_main(args: &[String]) -> Result<()> {
    use base64::Engine;
    use std::io::{BufRead, Write};
    let mut model = recognizer::model_path();
    let mut language = "ru".to_string();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--model" => {
                i += 1;
                model = PathBuf::from(args.get(i).ok_or_else(|| anyhow!("invalid_arguments"))?);
            }
            "--language" => {
                i += 1;
                language = args
                    .get(i)
                    .ok_or_else(|| anyhow!("invalid_arguments"))?
                    .clone();
            }
            "--ui-language" => {
                i += 1;
                let ui_language = args.get(i).ok_or_else(|| anyhow!("invalid_arguments"))?;
                language = acoustic_language(ui_language).to_string();
            }
            _ => bail!("invalid_arguments"),
        }
        i += 1;
    }
    if language != "ru" && language != "en" {
        bail!("invalid_arguments")
    }
    let mut recognizer = Recognizer::load(&model, &language, Arc::new(AtomicBool::new(false)))?;
    let stdin = std::io::stdin();
    let mut input = stdin.lock();
    let stdout = std::io::stdout();
    let mut out = stdout.lock();
    writeln!(
        out,
        "{}",
        serde_json::json!({"event":"ready","sampleRate":16000,"version":"1.8.3","networkUsed":false,"acousticLanguage":language})
    )?;
    out.flush()?;
    loop {
        let mut line = Vec::new();
        let mut overflow = false;
        loop {
            let bytes = input.fill_buf()?;
            if bytes.is_empty() {
                break;
            }
            let n = bytes
                .iter()
                .position(|&b| b == b'\n')
                .map(|n| n + 1)
                .unwrap_or(bytes.len());
            if line.len() + n <= 512 * 1024 {
                line.extend_from_slice(&bytes[..n]);
            } else {
                overflow = true
            }
            let end = bytes[n - 1] == b'\n';
            input.consume(n);
            if end {
                break;
            }
        }
        if line.is_empty() && !overflow {
            break;
        }
        let result = (|| -> Result<serde_json::Value> {
            if overflow {
                bail!("frame_too_large")
            }
            let v: serde_json::Value = serde_json::from_slice(&line)?;
            let id = v["id"]
                .as_str()
                .filter(|x| uuid::Uuid::parse_str(x).is_ok())
                .ok_or_else(|| anyhow!("invalid_frame"))?;
            let rate = u32::try_from(
                v["sampleRate"]
                    .as_u64()
                    .ok_or_else(|| anyhow!("invalid_frame"))?,
            )?;
            let first = v["firstSample"]
                .as_i64()
                .ok_or_else(|| anyhow!("invalid_frame"))?;
            let pcm = base64::engine::general_purpose::STANDARD.decode(
                v["pcm16"]
                    .as_str()
                    .ok_or_else(|| anyhow!("invalid_frame"))?,
            )?;
            let observation = recognizer.infer(&pcm, rate, first)?;
            let mut object = serde_json::to_value(observation)?;
            object["event"] = "result".into();
            object["id"] = id.into();
            Ok(object)
        })();
        let response =
            result.unwrap_or_else(|_| serde_json::json!({"event":"error","code":"invalid_frame"}));
        writeln!(out, "{response}")?;
        out.flush()?;
    }
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn ui_locale_does_not_disable_russian_wake_names() {
        for ui_language in ["en", "en-US", "ru", "ru-RU", "kk", ""] {
            assert_eq!(acoustic_language(ui_language), "ru");
        }
    }
    #[test]
    fn silence_schedules_no_asr() {
        let mut gate = WindowGate::new();
        for _ in 0..100 {
            assert!(
                gate.push(&Chunk {
                    pcm: vec![0; 2400],
                    db: -100.0
                })
                .is_none()
            );
        }
    }
    #[test]
    fn speech_tail_confirms_short_word() {
        let mut gate = WindowGate::new();
        for _ in 0..10 {
            gate.push(&Chunk {
                pcm: vec![1; 2400],
                db: -14.0,
            });
        }
        let frames: Vec<_> = (0..8)
            .filter_map(|_| {
                gate.push(&Chunk {
                    pcm: vec![0; 2400],
                    db: -100.0,
                })
            })
            .collect();
        assert_eq!(frames.iter().filter(|f| f.tail).count(), 1);
    }
    #[test]
    fn ring_trim_exact() {
        let mut r = Ring::new(1.0);
        r.push(Chunk {
            pcm: vec![1; 24000],
            db: -10.0,
        });
        r.push(Chunk {
            pcm: vec![2; 24000],
            db: -10.0,
        });
        assert_eq!(r.pcm(12000), vec![2; 24000]);
    }
}
