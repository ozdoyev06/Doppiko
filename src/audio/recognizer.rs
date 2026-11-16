use super::{dsp, whisper_ffi as ffi};
use anyhow::{Result, anyhow, bail};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    ffi::{CStr, CString},
    io::Read,
    path::{Path, PathBuf},
    ptr::NonNull,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};
pub const MODEL_BYTES: u64 = 32_152_673;
pub const MODEL_SHA: &str = "818710568da3ca15689e31a743197b520007872ff9576237bda97bd1b469c3d7";
pub fn model_path() -> PathBuf {
    PathBuf::from(std::env::var_os("HOME").unwrap_or_default())
        .join("Library/Application Support/Doppiko/Voice/ggml-tiny-q5_1.bin")
}
pub fn validate_model(path: &Path) -> Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    let mut f = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)?;
    let meta = f.metadata()?;
    if !meta.is_file() || meta.len() != MODEL_BYTES {
        bail!("Локальная модель голосового вызова повреждена.")
    }
    let mut digest = Sha256::new();
    let mut buffer = [0; 65536];
    loop {
        let n = f.read(&mut buffer)?;
        if n == 0 {
            break;
        }
        digest.update(&buffer[..n]);
    }
    let actual = format!("{:x}", digest.finalize());
    if actual != MODEL_SHA {
        bail!("Модель голосового вызова не прошла проверку целостности.")
    }
    Ok(())
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Observation {
    pub recognized: bool,
    pub keyword: String,
    pub keyword_start_sample: Option<i64>,
    pub keyword_end_sample: Option<i64>,
    pub confidence: f64,
    pub compute_ms: f64,
    pub has_command_words: bool,
    pub command_end_sample: Option<i64>,
    pub has_words: bool,
    pub speech_end_sample: Option<i64>,
    pub last_word_start_sample: Option<i64>,
    pub sample_rate: u32,
    #[serde(default)]
    pub acoustic_rejected: bool,
}
#[derive(Clone)]
struct Token {
    begin: usize,
    end: usize,
    t0: i64,
    t1: i64,
    p: f32,
}
pub fn is_wake_name(value: &str) -> bool {
    matches!(
        value.to_lowercase().as_str(),
        "doppiko" | "dopiko" | "doppika" | "dopika" | "доппико" | "допико" | "доппика" | "допика"
    )
}
fn words(text: &str) -> Vec<(usize, usize)> {
    let mut spans = Vec::new();
    let mut start = None;
    for (i, c) in text.char_indices() {
        if c.is_alphanumeric() || c == '_' {
            start.get_or_insert(i);
        } else if let Some(a) = start.take() {
            spans.push((a, i));
        }
    }
    if let Some(a) = start {
        spans.push((a, text.len()))
    }
    spans
}
pub struct Recognizer {
    ctx: NonNull<ffi::Context>,
    language: CString,
    prompt: CString,
    pub cancelled: Arc<AtomicBool>,
}
impl Drop for Recognizer {
    fn drop(&mut self) {
        unsafe { ffi::whisper_free(self.ctx.as_ptr()) }
    }
}
unsafe extern "C" fn discard(_: i32, _: *const std::ffi::c_char, _: *mut std::ffi::c_void) {}
struct AbortState {
    cancelled: Arc<AtomicBool>,
    deadline: Instant,
}
unsafe extern "C" fn abort(p: *mut std::ffi::c_void) -> bool {
    let state = unsafe { &*(p as *const AbortState) };
    state.cancelled.load(Ordering::Relaxed) || Instant::now() >= state.deadline
}
impl Recognizer {
    pub fn load(model: &Path, language: &str, cancelled: Arc<AtomicBool>) -> Result<Self> {
        validate_model(model)?;
        let path = CString::new(model.as_os_str().as_encoded_bytes())?;
        unsafe {
            ffi::whisper_log_set(Some(discard), std::ptr::null_mut());
            let mut params = ffi::whisper_context_default_params();
            params.use_gpu = false;
            params.flash_attn = false;
            let ctx = NonNull::new(ffi::whisper_init_from_file_with_params(
                path.as_ptr(),
                params,
            ))
            .ok_or_else(|| anyhow!("Не удалось загрузить локальную модель голосового вызова."))?;
            Ok(Self {
                ctx,
                language: CString::new(if language.starts_with("ru") {
                    "ru"
                } else {
                    "en"
                })?,
                prompt: CString::new(if language.starts_with("ru") {
                    "Доппико."
                } else {
                    "Doppiko."
                })?,
                cancelled,
            })
        }
    }
    pub fn infer(&mut self, pcm: &[u8], rate: u32, first: i64) -> Result<Observation> {
        if ![16000, 24000].contains(&rate)
            || pcm.len() % 2 != 0
            || pcm.len() / 2 < rate as usize / 4
            || pcm.len() / 2 > rate as usize * 3
            || first < 0
            || first > i64::MAX - 1_000_000
        {
            bail!("invalid_pcm_length")
        }
        let source: Vec<f32> = pcm
            .chunks_exact(2)
            .map(|x| i16::from_le_bytes([x[0], x[1]]) as f32 / 32768.0)
            .collect();
        let out_count = source.len() * 16000 / rate as usize;
        let mut samples: Vec<f32> = (0..out_count)
            .map(|i| {
                let pos = i as f64 * rate as f64 / 16000.0;
                let lo = pos.floor() as usize;
                let mix = (pos - lo as f64) as f32;
                source[lo.min(source.len() - 1)] * (1.0 - mix)
                    + source[(lo + 1).min(source.len() - 1)] * mix
            })
            .collect();
        let mut result = Observation {
            recognized: false,
            keyword: String::new(),
            keyword_start_sample: None,
            keyword_end_sample: None,
            confidence: 0.0,
            compute_ms: 0.0,
            has_command_words: false,
            command_end_sample: None,
            has_words: false,
            speech_end_sample: None,
            last_word_start_sample: None,
            sample_rate: rate,
            acoustic_rejected: false,
        };
        if dsp::stationary_envelope(&samples) || dsp::stationary_tone(&samples) {
            result.acoustic_rejected = true;
            return Ok(result);
        }
        let peak = samples.iter().map(|v| v.abs()).fold(0.0, f32::max);
        if peak > 0.00001 && peak < 0.2 {
            let gain = 12.0_f32.min(0.5 / peak);
            for v in &mut samples {
                *v *= gain
            }
        }
        let (a, b) = dsp::speech_bounds(&samples);
        let inferred_first = first + a as i64 * rate as i64 / 16000;
        let inferred_count = (b - a) as i64 * rate as i64 / 16000;
        let sample_at =
            |cs: i64| inferred_first + (cs * rate as i64 / 100).clamp(0, inferred_count);
        unsafe {
            let ctx = self.ctx.as_ptr();
            let mut p = ffi::whisper_full_default_params(0);
            p.n_threads = 2;
            p.max_tokens = 24;
            p.no_context = true;
            p.temperature = 0.0;
            p.temperature_inc = 0.0;
            p.greedy.best_of = 1;
            p.language = self.language.as_ptr();
            p.detect_language = false;
            p.initial_prompt = self.prompt.as_ptr();
            p.single_segment = true;
            p.no_timestamps = false;
            p.token_timestamps = true;
            p.audio_ctx = 192;
            p.print_special = false;
            p.print_progress = false;
            p.print_realtime = false;
            p.print_timestamps = false;
            let abort_state = AbortState {
                cancelled: self.cancelled.clone(),
                deadline: Instant::now() + Duration::from_secs(12),
            };
            p.abort_callback = Some(abort);
            p.abort_callback_user_data = &abort_state as *const AbortState as *mut _;
            let started = Instant::now();
            if ffi::whisper_full(ctx, p, samples[a..b].as_ptr(), (b - a) as i32) != 0 {
                bail!("decode_failed")
            }
            result.compute_ms = started.elapsed().as_secs_f64() * 1000.0;
            let mut bytes = Vec::new();
            let mut tokens = Vec::new();
            let mut no_speech = 1.0_f32;
            for segment in 0..ffi::whisper_full_n_segments(ctx) {
                no_speech =
                    no_speech.min(ffi::whisper_full_get_segment_no_speech_prob(ctx, segment));
                for token in 0..ffi::whisper_full_n_tokens(ctx, segment) {
                    let data = ffi::whisper_full_get_token_data(ctx, segment, token);
                    if data.id >= ffi::whisper_token_eot(ctx) {
                        continue;
                    }
                    let ptr = ffi::whisper_full_get_token_text(ctx, segment, token);
                    if ptr.is_null() {
                        continue;
                    }
                    let part = CStr::from_ptr(ptr).to_bytes();
                    let begin = bytes.len();
                    bytes.extend_from_slice(part);
                    tokens.push(Token {
                        begin,
                        end: bytes.len(),
                        t0: data.t0,
                        t1: data.t1,
                        p: data.p,
                    });
                }
            }
            let valid = match std::str::from_utf8(&bytes) {
                Ok(v) => v,
                Err(e) => std::str::from_utf8(&bytes[..e.valid_up_to()]).unwrap_or(""),
            };
            let lexical = words(valid);
            let name = lexical
                .iter()
                .find(|&&(s, e)| is_wake_name(&valid[s..e]))
                .copied();
            let mut confidence = 0.0;
            let mut matching = 0;
            let mut wake_start = i64::MAX;
            let mut wake_end = -1;
            let mut speech_end = -1;
            let mut command_end = -1;
            for span in &tokens {
                if span.t1 < 0 {
                    continue;
                }
                let end = sample_at(span.t1);
                speech_end = speech_end.max(end);
                if let Some((begin, finish)) = name {
                    if span.begin < finish && span.end > begin {
                        confidence += span.p as f64;
                        matching += 1;
                        wake_end = wake_end.max(end);
                        if span.t0 >= 0 {
                            wake_start = wake_start.min(sample_at(span.t0));
                        }
                    } else if span.begin >= finish {
                        command_end = command_end.max(end);
                    }
                }
            }
            let mut last_word_start = None;
            for &(begin, end) in &lexical {
                if is_wake_name(&valid[begin..end]) {
                    continue;
                }
                let onset = tokens
                    .iter()
                    .filter(|t| t.t0 >= 0 && t.begin < end && t.end > begin)
                    .map(|t| sample_at(t.t0))
                    .min();
                if onset.is_some() {
                    last_word_start = onset;
                }
            }
            let evidence = speech_end > first && no_speech <= 0.65;
            result.confidence = if matching > 0 {
                confidence / matching as f64
            } else {
                0.0
            };
            result.recognized =
                name.is_some() && wake_end > first && result.confidence >= 0.75 && evidence;
            result.has_command_words = result.recognized
                && lexical
                    .iter()
                    .any(|&(s, e)| s >= name.unwrap().1 && !is_wake_name(&valid[s..e]))
                && command_end > wake_end;
            result.has_words =
                evidence && lexical.iter().any(|&(s, e)| !is_wake_name(&valid[s..e]));
            if result.recognized {
                result.keyword = "Доппико".into();
                result.keyword_end_sample = Some(wake_end);
                if wake_start < wake_end {
                    result.keyword_start_sample = Some(wake_start)
                }
            }
            if result.has_command_words {
                result.command_end_sample = Some(command_end)
            }
            if speech_end >= first {
                result.speech_end_sample = Some(speech_end)
            }
            if result.has_words {
                result.last_word_start_sample =
                    last_word_start.filter(|&x| x >= first && x < speech_end);
            }
            Ok(result)
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn exact_names_and_confusables() {
        for name in [
            "Doppiko",
            "Doppika",
            "Доппико",
            "доппика",
            "Допико",
            "Допика",
        ] {
            assert!(is_wake_name(name))
        }
        for name in [
            "дополнительные",
            "допустим",
            "домик",
            "допинг",
            "дополни",
            "до пика",
            "до Пекина",
            "тропики",
            "doppio",
            "_доппико",
        ] {
            assert!(!is_wake_name(name))
        }
    }
    #[test]
    fn unicode_word_boundaries() {
        let text = "Эй, Доппика! Открой калькулятор.";
        let ws = words(text);
        assert_eq!(
            ws.iter()
                .filter(|&&(a, b)| is_wake_name(&text[a..b]))
                .count(),
            1
        );
        let negative = "доппиковой дополнительный";
        assert!(
            !words(negative)
                .iter()
                .any(|&(a, b)| is_wake_name(&negative[a..b]))
        );
    }
}

/// Explicit first-use asset setup. The recognizer/worker itself is always
/// offline. No credentials, microphone data or transcripts enter this request.
pub async fn ensure_local_model() -> Result<PathBuf> {
    let path = model_path();
    if validate_model(&path).is_ok() {
        return Ok(path);
    }
    let parent = path
        .parent()
        .ok_or_else(|| anyhow!("Invalid model directory"))?;
    std::fs::create_dir_all(parent)?;
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
    if std::fs::symlink_metadata(parent)?.file_type().is_symlink() {
        bail!("Voice model directory must not be a symlink");
    }
    std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700))?;
    let temporary = parent.join(format!(".wake-model-{}.part", uuid::Uuid::new_v4()));
    struct Cleanup(PathBuf);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }
    let _cleanup = Cleanup(temporary.clone());
    let mut output = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&temporary)?;
    let client = reqwest::Client::builder()
        .https_only(true)
        .timeout(std::time::Duration::from_secs(180))
        .redirect(reqwest::redirect::Policy::limited(8))
        .build()?;
    let url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/f281eb45af861ab5e5297d23694b7d46e090c02c/ggml-tiny-q5_1.bin";
    let mut response = client.get(url).send().await?.error_for_status()?;
    if response.content_length().is_some_and(|n| n != MODEL_BYTES) {
        bail!("Unexpected voice model size");
    }
    let mut total = 0u64;
    let mut digest = Sha256::new();
    use std::io::Write;
    while let Some(chunk) = response.chunk().await? {
        total += chunk.len() as u64;
        if total > MODEL_BYTES {
            bail!("Voice model exceeded its pinned size");
        }
        output.write_all(&chunk)?;
        digest.update(&chunk);
    }
    output.sync_all()?;
    drop(output);
    if total != MODEL_BYTES || format!("{:x}", digest.finalize()) != MODEL_SHA {
        bail!("Voice model failed its integrity check");
    }
    std::fs::rename(&temporary, &path)?;
    validate_model(&path)?;
    Ok(path)
}
