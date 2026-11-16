use std::collections::VecDeque;

pub const SAMPLE_RATE: u32 = 24_000;
#[derive(Clone, Debug)]
pub struct SignalDecision {
    pub samples: usize,
    pub invalid: usize,
    pub peak: f64,
    pub rms: f64,
    pub active_db: f64,
    pub range_db: f64,
    pub gain: f64,
}
impl SignalDecision {
    pub fn valid(&self) -> bool {
        self.invalid == 0 && self.peak.is_finite() && self.gain.is_finite()
    }
    pub fn has_signal(&self) -> bool {
        self.samples > 0 && self.peak > 0.00001
    }
}
#[derive(Clone)]
pub struct SignalAnalysis {
    rate: f64,
    histogram: [u64; 121],
    frame_samples: usize,
    frame_energy: f64,
    crossings: usize,
    previous: f64,
    samples: usize,
    energy: f64,
    peak: f64,
    invalid: usize,
    frames: u64,
    speech_frames: u64,
    last_cross: Option<usize>,
    periods: usize,
    period_sum: f64,
    period_squared: f64,
}
impl SignalAnalysis {
    pub fn new(rate: f64) -> Self {
        Self {
            rate: if rate.is_finite() && (1.0..=384000.0).contains(&rate) {
                rate
            } else {
                24000.0
            },
            histogram: [0; 121],
            frame_samples: 0,
            frame_energy: 0.0,
            crossings: 0,
            previous: 0.0,
            samples: 0,
            energy: 0.0,
            peak: 0.0,
            invalid: 0,
            frames: 0,
            speech_frames: 0,
            last_cross: None,
            periods: 0,
            period_sum: 0.0,
            period_squared: 0.0,
        }
    }
    pub fn consume(&mut self, values: &[f32]) {
        for &raw in values {
            if !raw.is_finite() {
                self.invalid += 1;
                continue;
            }
            let v = raw as f64;
            self.samples += 1;
            self.energy += v * v;
            self.frame_energy += v * v;
            self.peak = self.peak.max(v.abs());
            if (v > 0.0) != (self.previous > 0.0) {
                self.crossings += 1
            }
            if v > 0.0 && self.previous <= 0.0 {
                if let Some(last) = self.last_cross {
                    let p = (self.samples - last) as f64;
                    if p >= 4.0 && p <= self.rate / 40.0 {
                        self.periods += 1;
                        self.period_sum += p;
                        self.period_squared += p * p;
                    }
                }
                self.last_cross = Some(self.samples);
            }
            self.previous = v;
            self.frame_samples += 1;
            if self.frame_samples >= (self.rate * 0.02) as usize {
                self.finish_frame()
            }
        }
    }
    fn finish_frame(&mut self) {
        let db = dbfs((self.frame_energy / self.frame_samples.max(1) as f64).sqrt());
        self.histogram[(db.round() as i32 + 120).clamp(0, 120) as usize] += 1;
        self.frames += 1;
        if db > -80.0
            && self.crossings > 0
            && (self.crossings as f64 / self.frame_samples.max(1) as f64) < 0.28
        {
            self.speech_frames += 1
        }
        self.frame_samples = 0;
        self.frame_energy = 0.0;
        self.crossings = 0;
    }
    pub fn finish(mut self) -> SignalDecision {
        if self.frame_samples > 0 {
            self.finish_frame()
        }
        let percentile = |q: f64| {
            let target = ((self.frames as f64 * q).ceil() as u64).max(1);
            let mut n = 0;
            for (i, &v) in self.histogram.iter().enumerate() {
                n += v;
                if n >= target {
                    return i as f64 - 120.0;
                }
            }
            -120.0
        };
        let quiet = percentile(0.2);
        let active = percentile(0.8);
        let mean = self.period_sum / self.periods.max(1) as f64;
        let sd = (self.period_squared / self.periods.max(1) as f64 - mean * mean)
            .max(0.0)
            .sqrt();
        let tone = self.periods >= 12 && mean > 0.0 && sd / mean < 0.025;
        let variable = self.frames >= 5
            && active - quiet >= 6.0
            && self.speech_frames >= 3
            && !tone
            && active > -68.0;
        let proposed = 4.0_f64
            .min(10f64.powf((-24.0 - active) / 20.0))
            .min(if self.peak > 0.0 {
                0.92 / self.peak
            } else {
                1.0
            });
        let gain = if self.invalid == 0 && variable && active <= -30.0 && proposed >= 1.4 {
            proposed
        } else {
            1.0
        };
        SignalDecision {
            samples: self.samples,
            invalid: self.invalid,
            peak: self.peak,
            rms: (self.energy / self.samples.max(1) as f64).sqrt(),
            active_db: active,
            range_db: active - quiet,
            gain,
        }
    }
}
pub fn dbfs(a: f64) -> f64 {
    if a.is_finite() && a > 0.0 {
        (20.0 * a.log10()).clamp(-120.0, 0.0)
    } else {
        -120.0
    }
}
pub fn pcm_wav(pcm: &[u8], rate: u32) -> Vec<u8> {
    let mut out = Vec::with_capacity(pcm.len() + 44);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(pcm.len() as u32 + 36).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&rate.to_le_bytes());
    out.extend_from_slice(&(rate * 2).to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&16u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&(pcm.len() as u32).to_le_bytes());
    out.extend_from_slice(pcm);
    out
}
pub fn condition_pcm(pcm: &[u8], rate: u32) -> (Vec<u8>, SignalDecision) {
    let values: Vec<f32> = pcm
        .chunks_exact(2)
        .map(|x| i16::from_le_bytes([x[0], x[1]]) as f32 / 32768.0)
        .collect();
    let mut a = SignalAnalysis::new(rate as f64);
    a.consume(&values);
    let d = a.finish();
    if d.gain <= 1.0 {
        return (pcm.to_vec(), d);
    }
    let mut out = Vec::with_capacity(pcm.len());
    for v in values {
        let v = ((v as f64 * d.gain).clamp(-0.92, 0.92) * 32768.0).round() as i16;
        out.extend_from_slice(&v.to_le_bytes())
    }
    (out, d)
}

/// Streaming linear converter with a carried fractional source position; packet
/// boundaries neither duplicate nor lose samples. Device channels are averaged.
pub struct Resampler {
    source_rate: f64,
    target_rate: f64,
    buffer: VecDeque<f32>,
    position: f64,
}
impl Resampler {
    pub fn new(source: u32, target: u32) -> Self {
        Self {
            source_rate: source as f64,
            target_rate: target as f64,
            buffer: VecDeque::new(),
            position: 0.0,
        }
    }
    pub fn finish(&mut self) -> Vec<f32> {
        let mut out = Vec::new();
        while self.position < self.buffer.len() as f64 {
            let i = self.position.floor() as usize;
            let last = self.buffer.len().saturating_sub(1);
            let mix = (self.position - i as f64) as f32;
            out.push(self.buffer[i.min(last)] * (1.0 - mix) + self.buffer[(i + 1).min(last)] * mix);
            self.position += self.source_rate / self.target_rate;
        }
        self.buffer.clear();
        self.position = 0.0;
        out
    }
    pub fn push(&mut self, mono: &[f32]) -> Vec<f32> {
        self.buffer.extend(mono.iter().copied());
        let mut out = Vec::new();
        while self.position.floor() as usize + 1 < self.buffer.len() {
            let i = self.position.floor() as usize;
            let mix = (self.position - i as f64) as f32;
            out.push(self.buffer[i] * (1.0 - mix) + self.buffer[i + 1] * mix);
            self.position += self.source_rate / self.target_rate;
        }
        let consumed = (self.position.floor() as usize).min(self.buffer.len().saturating_sub(1));
        self.buffer.drain(..consumed);
        self.position -= consumed as f64;
        out
    }
}
pub fn to_pcm(values: &[f32]) -> Vec<u8> {
    values
        .iter()
        .flat_map(|&v| {
            (((if v.is_finite() { v } else { 0.0 }).clamp(-1.0, 0.9999695) * 32768.0).round()
                as i16)
                .to_le_bytes()
        })
        .collect()
}

pub fn stationary_envelope(samples: &[f32]) -> bool {
    let energies: Vec<f64> = samples
        .chunks_exact(320)
        .map(|x| {
            let mean = x.iter().map(|&v| v as f64).sum::<f64>() / 320.0;
            (x.iter().map(|&v| (v as f64).powi(2)).sum::<f64>() / 320.0 - mean * mean)
                .max(0.0)
                .sqrt()
        })
        .collect();
    let peak = energies.iter().copied().fold(0.0, f64::max);
    if peak < 0.00001 {
        return true;
    }
    let active: Vec<f64> = energies.into_iter().filter(|v| *v > peak * 0.15).collect();
    if active.len() < 4 {
        return true;
    }
    let mean = active.iter().sum::<f64>() / active.len() as f64;
    let variance = active.iter().map(|v| v * v).sum::<f64>() / active.len() as f64 - mean * mean;
    variance.max(0.0).sqrt() / mean < 0.10
}
pub fn stationary_tone(samples: &[f32]) -> bool {
    let mut previous = None;
    let mut periods = Vec::new();
    let energy = samples.iter().map(|&v| (v as f64).powi(2)).sum::<f64>();
    for i in 1..samples.len() {
        if samples[i] > 0.0 && samples[i - 1] <= 0.0 {
            if let Some(last) = previous {
                let d = (i - last) as f64;
                if (4.0..=400.0).contains(&d) {
                    periods.push(d)
                }
            }
            previous = Some(i)
        }
    }
    if periods.len() < 12 || energy / (samples.len().max(1) as f64) < 0.00001 {
        return false;
    }
    let mean = periods.iter().sum::<f64>() / periods.len() as f64;
    let variance = periods.iter().map(|v| v * v).sum::<f64>() / periods.len() as f64 - mean * mean;
    variance.max(0.0).sqrt() / mean < 0.025
        && periods.iter().sum::<f64>() > samples.len() as f64 * 0.55
}
pub fn speech_bounds(samples: &[f32]) -> (usize, usize) {
    let energies: Vec<f64> = samples
        .chunks_exact(320)
        .map(|x| {
            let mean = x.iter().map(|&v| v as f64).sum::<f64>() / 320.0;
            (x.iter().map(|&v| (v as f64).powi(2)).sum::<f64>() / 320.0 - mean * mean)
                .max(0.0)
                .sqrt()
        })
        .collect();
    let peak = energies.iter().copied().fold(0.0, f64::max);
    let first = energies.iter().position(|v| *v > peak * 0.08);
    let last = energies.iter().rposition(|v| *v > peak * 0.08);
    match (first, last) {
        (Some(a), Some(b)) => {
            let range = (
                a.saturating_mul(320).saturating_sub(3200),
                ((b + 1) * 320 + 4000).min(samples.len()),
            );
            if range.1 - range.0 > 24000 {
                (0, samples.len())
            } else {
                range
            }
        }
        _ => (0, samples.len()),
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reject_silence_dc_tone() {
        for v in [
            vec![0.0; 48000],
            vec![0.3; 48000],
            (0..48000)
                .map(|n| (n as f32 * std::f32::consts::TAU * 440.0 / 16000.0).sin() * 0.1)
                .collect(),
        ] {
            assert!(stationary_envelope(&v) || stationary_tone(&v));
        }
    }
    #[test]
    fn wav_layout() {
        let b = pcm_wav(&[0; 48000], 24000);
        assert_eq!(&b[..4], b"RIFF");
        assert_eq!(b.len(), 48044);
        assert_eq!(u32::from_le_bytes(b[24..28].try_into().unwrap()), 24000);
    }
    #[test]
    fn resampler_packet_boundaries() {
        let input: Vec<f32> = (0..48000).map(|i| i as f32 / 48000.0).collect();
        let mut a = Resampler::new(48000, 24000);
        let one = a.push(&input);
        let mut b = Resampler::new(48000, 24000);
        let many: Vec<f32> = input.chunks(735).flat_map(|x| b.push(x)).collect();
        assert_eq!(one, many);
        assert!((one.len() as i64 - 24000).abs() <= 1);
    }
}

/// HTTP streaming may split a 16-bit sample between any two byte chunks.
#[derive(Default)]
pub struct Pcm16StreamDecoder {
    carry: Option<u8>,
}
impl Pcm16StreamDecoder {
    pub fn push(&mut self, data: &[u8]) -> Vec<f32> {
        let mut bytes = Vec::with_capacity(data.len() + 1);
        if let Some(first) = self.carry.take() {
            bytes.push(first);
        }
        bytes.extend_from_slice(data);
        if bytes.len() % 2 != 0 {
            self.carry = bytes.pop();
        }
        bytes
            .chunks_exact(2)
            .map(|x| i16::from_le_bytes([x[0], x[1]]) as f32 / 32768.0)
            .collect()
    }
    pub fn has_incomplete_sample(&self) -> bool {
        self.carry.is_some()
    }
}
#[cfg(test)]
mod pcm_stream_tests {
    use super::*;
    #[test]
    fn every_http_split_preserves_samples() {
        let samples = [i16::MIN, -1100, 0, 1532, i16::MAX];
        let bytes: Vec<u8> = samples.iter().flat_map(|s| s.to_le_bytes()).collect();
        let expected: Vec<f32> = samples.iter().map(|&s| s as f32 / 32768.0).collect();
        for split in 1..=bytes.len() {
            let mut decoder = Pcm16StreamDecoder::default();
            let decoded: Vec<f32> = bytes.chunks(split).flat_map(|p| decoder.push(p)).collect();
            assert_eq!(decoded, expected);
            assert!(!decoder.has_incomplete_sample());
        }
    }
    #[test]
    fn incomplete_final_sample_is_detected() {
        let mut d = Pcm16StreamDecoder::default();
        assert!(d.push(&[1]).is_empty());
        assert!(d.has_incomplete_sample());
        assert_eq!(d.push(&[0]), vec![1.0 / 32768.0]);
        assert!(!d.has_incomplete_sample());
    }
}
