use super::dsp::{Pcm16StreamDecoder, Resampler};
use anyhow::{Result, anyhow, bail};
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use std::{
    collections::VecDeque,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
        mpsc,
    },
    time::{Duration, Instant},
};
struct State {
    queue: Arc<Mutex<VecDeque<f32>>>,
    stop: Arc<AtomicBool>,
    resampler: Resampler,
    decoder: Pcm16StreamDecoder,
    output_rate: usize,
    generation: u64,
    error: Arc<Mutex<Option<String>>>,
}
#[derive(Default)]
pub struct PlaybackService {
    state: Mutex<Option<State>>,
    generation: AtomicU64,
}
impl Drop for PlaybackService {
    fn drop(&mut self) {
        self.stop();
    }
}
impl PlaybackService {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn start(&self) -> Result<()> {
        self.stop();
        let generation = self.generation.load(Ordering::SeqCst);
        let queue = Arc::new(Mutex::new(VecDeque::new()));
        let error = Arc::new(Mutex::new(None));
        let stop = Arc::new(AtomicBool::new(false));
        let (ready_tx, ready_rx) = mpsc::sync_channel(1);
        let thread_queue = queue.clone();
        let thread_error = error.clone();
        let thread_stop = stop.clone();
        // CPAL's macOS stream is deliberately !Send. Create, run and destroy it
        // on this thread; callers share only its sample queue and stop flag.
        std::thread::Builder::new()
            .name("doppiko-playback".into())
            .spawn(move || {
                let setup = (|| -> Result<(cpal::Stream, u32)> {
                    let host = cpal::default_host();
                    let device = host
                        .default_output_device()
                        .ok_or_else(|| anyhow!("Устройство вывода звука недоступно."))?;
                    let supported = device.default_output_config()?;
                    let config: cpal::StreamConfig = supported.clone().into();
                    let channels = config.channels as usize;
                    let stream = match supported.sample_format() {
                        cpal::SampleFormat::F32 => build::<f32>(
                            &device,
                            &config,
                            channels,
                            thread_queue.clone(),
                            thread_error.clone(),
                        )?,
                        cpal::SampleFormat::I16 => build::<i16>(
                            &device,
                            &config,
                            channels,
                            thread_queue.clone(),
                            thread_error.clone(),
                        )?,
                        cpal::SampleFormat::I32 => build::<i32>(
                            &device,
                            &config,
                            channels,
                            thread_queue.clone(),
                            thread_error.clone(),
                        )?,
                        cpal::SampleFormat::U16 => build::<u16>(
                            &device,
                            &config,
                            channels,
                            thread_queue.clone(),
                            thread_error.clone(),
                        )?,
                        _ => bail!("Неподдерживаемый формат устройства вывода."),
                    };
                    if !thread_stop.load(Ordering::SeqCst) {
                        stream.play()?;
                    }
                    Ok((stream, config.sample_rate.0))
                })();
                match setup {
                    Ok((stream, rate)) => {
                        if ready_tx.send(Ok(rate)).is_err() {
                            return;
                        }
                        while !thread_stop.load(Ordering::SeqCst) {
                            std::thread::sleep(Duration::from_millis(10));
                        }
                        let _ = stream.pause();
                    }
                    Err(err) => {
                        let _ = ready_tx.send(Err(err.to_string()));
                    }
                }
            })?;
        let output_rate = match ready_rx.recv_timeout(Duration::from_secs(10)) {
            Ok(Ok(rate)) => rate,
            Ok(Err(error)) => {
                stop.store(true, Ordering::SeqCst);
                bail!(error);
            }
            Err(_) => {
                stop.store(true, Ordering::SeqCst);
                bail!("Устройство вывода не ответило вовремя.");
            }
        };
        let mut guard = self.state.lock().unwrap_or_else(|x| x.into_inner());
        if generation != self.generation.load(Ordering::SeqCst) {
            stop.store(true, Ordering::SeqCst);
            bail!("Озвучка отменена.");
        }
        *guard = Some(State {
            queue,
            stop,
            resampler: Resampler::new(24000, output_rate),
            decoder: Pcm16StreamDecoder::default(),
            output_rate: output_rate as usize,
            generation,
            error,
        });
        Ok(())
    }
    pub fn append_pcm(&self, data: &[u8]) -> Result<()> {
        let mut guard = self.state.lock().unwrap_or_else(|x| x.into_inner());
        let state = guard
            .as_mut()
            .ok_or_else(|| anyhow!("Воспроизведение остановлено."))?;
        if let Some(error) = state
            .error
            .lock()
            .unwrap_or_else(|x| x.into_inner())
            .clone()
        {
            bail!(error)
        }
        let input = state.decoder.push(data);
        let output = state.resampler.push(&input);
        let mut queue = state.queue.lock().unwrap_or_else(|x| x.into_inner());
        if queue.len() + output.len() > state.output_rate * 120 {
            bail!("Очередь озвучки переполнена.")
        }
        queue.extend(output);
        Ok(())
    }
    pub fn queued_samples(&self) -> usize {
        self.state
            .lock()
            .unwrap_or_else(|x| x.into_inner())
            .as_ref()
            .map(|s| s.queue.lock().unwrap_or_else(|x| x.into_inner()).len())
            .unwrap_or(0)
    }
    pub async fn finish(&self) -> Result<()> {
        let token = self.generation.load(Ordering::SeqCst);
        {
            let mut guard = self.state.lock().unwrap_or_else(|x| x.into_inner());
            let state = guard.as_mut().ok_or_else(|| anyhow!("Озвучка отменена."))?;
            if state.decoder.has_incomplete_sample() {
                bail!("Поток озвучки закончился неполным PCM-сэмплом.");
            }
            let tail = state.resampler.finish();
            state
                .queue
                .lock()
                .unwrap_or_else(|x| x.into_inner())
                .extend(tail);
        }
        let started = Instant::now();
        loop {
            if self.generation.load(Ordering::SeqCst) != token {
                bail!("Озвучка отменена.")
            }
            let (empty, error) = {
                let guard = self.state.lock().unwrap_or_else(|x| x.into_inner());
                let s = guard.as_ref().ok_or_else(|| anyhow!("Озвучка отменена."))?;
                (
                    s.queue.lock().unwrap_or_else(|x| x.into_inner()).is_empty(),
                    s.error.lock().unwrap_or_else(|x| x.into_inner()).clone(),
                )
            };
            if let Some(error) = error {
                bail!(error)
            }
            if empty {
                tokio::time::sleep(Duration::from_millis(120)).await;
                if token == self.generation.load(Ordering::SeqCst) && self.queued_samples() == 0 {
                    return Ok(());
                }
            }
            if started.elapsed() > Duration::from_secs(125) {
                bail!("Устройство вывода не завершило озвучку.")
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
    }
    pub fn stop(&self) {
        self.generation.fetch_add(1, Ordering::SeqCst);
        if let Some(s) = self.state.lock().unwrap_or_else(|x| x.into_inner()).take() {
            s.queue.lock().unwrap_or_else(|x| x.into_inner()).clear();
            s.stop.store(true, Ordering::SeqCst);
        }
    }
    pub fn is_started(&self) -> bool {
        self.state
            .lock()
            .unwrap_or_else(|x| x.into_inner())
            .as_ref()
            .is_some_and(|s| s.generation == self.generation.load(Ordering::SeqCst))
    }
}
fn build<T>(
    device: &cpal::Device,
    config: &cpal::StreamConfig,
    channels: usize,
    queue: Arc<Mutex<VecDeque<f32>>>,
    error: Arc<Mutex<Option<String>>>,
) -> Result<cpal::Stream>
where
    T: cpal::SizedSample + cpal::FromSample<f32>,
{
    Ok(device.build_output_stream(
        config,
        move |data: &mut [T], _: &cpal::OutputCallbackInfo| {
            let mut q = queue.lock().unwrap_or_else(|x| x.into_inner());
            for frame in data.chunks_mut(channels) {
                let sample = q.pop_front().unwrap_or(0.0);
                for v in frame {
                    *v = T::from_sample(sample);
                }
            }
        },
        move |_| {
            *error.lock().unwrap_or_else(|x| x.into_inner()) =
                Some("Устройство вывода звука изменилось. Повторите озвучку.".into());
        },
        None,
    )?)
}
