//! Exact ABI transcription of whisper.cpp1.8.3/whisper.h (commit2eeeba56).
//! The x86_64 layouts were checked with clang -fdump-record-layouts-complete:
//! ContextParams48/8,TokenData56/8,FullParams304/8. No custom C/C++ shim.
#![allow(dead_code)]
use std::ffi::{c_char, c_int, c_void};
#[repr(C)]
pub struct Context {
    _private: [u8; 0],
}
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Ahead {
    pub layer: c_int,
    pub head: c_int,
}
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Aheads {
    pub count: usize,
    pub heads: *const Ahead,
}
#[repr(C)]
#[derive(Clone, Copy)]
pub struct ContextParams {
    pub use_gpu: bool,
    pub flash_attn: bool,
    pub gpu_device: c_int,
    pub dtw_token_timestamps: bool,
    pub dtw_aheads_preset: c_int,
    pub dtw_n_top: c_int,
    pub dtw_aheads: Aheads,
    pub dtw_mem_size: usize,
}
#[repr(C)]
#[derive(Clone, Copy)]
pub struct TokenData {
    pub id: i32,
    pub tid: i32,
    pub p: f32,
    pub plog: f32,
    pub pt: f32,
    pub ptsum: f32,
    pub t0: i64,
    pub t1: i64,
    pub t_dtw: i64,
    pub vlen: f32,
}
#[repr(C)]
#[derive(Clone, Copy)]
pub struct VadParams {
    pub threshold: f32,
    pub min_speech_duration_ms: c_int,
    pub min_silence_duration_ms: c_int,
    pub max_speech_duration_s: f32,
    pub speech_pad_ms: c_int,
    pub samples_overlap: f32,
}
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Greedy {
    pub best_of: c_int,
}
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Beam {
    pub beam_size: c_int,
    pub patience: f32,
}
type Callback = Option<unsafe extern "C" fn()>;
#[repr(C)]
#[derive(Clone, Copy)]
pub struct FullParams {
    pub strategy: c_int,
    pub n_threads: c_int,
    pub n_max_text_ctx: c_int,
    pub offset_ms: c_int,
    pub duration_ms: c_int,
    pub translate: bool,
    pub no_context: bool,
    pub no_timestamps: bool,
    pub single_segment: bool,
    pub print_special: bool,
    pub print_progress: bool,
    pub print_realtime: bool,
    pub print_timestamps: bool,
    pub token_timestamps: bool,
    pub thold_pt: f32,
    pub thold_ptsum: f32,
    pub max_len: c_int,
    pub split_on_word: bool,
    pub max_tokens: c_int,
    pub debug_mode: bool,
    pub audio_ctx: c_int,
    pub tdrz_enable: bool,
    pub suppress_regex: *const c_char,
    pub initial_prompt: *const c_char,
    pub carry_initial_prompt: bool,
    pub prompt_tokens: *const i32,
    pub prompt_n_tokens: c_int,
    pub language: *const c_char,
    pub detect_language: bool,
    pub suppress_blank: bool,
    pub suppress_nst: bool,
    pub temperature: f32,
    pub max_initial_ts: f32,
    pub length_penalty: f32,
    pub temperature_inc: f32,
    pub entropy_thold: f32,
    pub logprob_thold: f32,
    pub no_speech_thold: f32,
    pub greedy: Greedy,
    pub beam_search: Beam,
    pub new_segment_callback: Callback,
    pub new_segment_callback_user_data: *mut c_void,
    pub progress_callback: Callback,
    pub progress_callback_user_data: *mut c_void,
    pub encoder_begin_callback: Callback,
    pub encoder_begin_callback_user_data: *mut c_void,
    pub abort_callback: Option<unsafe extern "C" fn(*mut c_void) -> bool>,
    pub abort_callback_user_data: *mut c_void,
    pub logits_filter_callback: Callback,
    pub logits_filter_callback_user_data: *mut c_void,
    pub grammar_rules: *const *const c_void,
    pub n_grammar_rules: usize,
    pub i_start_rule: usize,
    pub grammar_penalty: f32,
    pub vad: bool,
    pub vad_model_path: *const c_char,
    pub vad_params: VadParams,
}
unsafe extern "C" {
    pub fn whisper_context_default_params() -> ContextParams;
    pub fn whisper_init_from_file_with_params(
        path: *const c_char,
        params: ContextParams,
    ) -> *mut Context;
    pub fn whisper_free(ctx: *mut Context);
    pub fn whisper_full_default_params(strategy: c_int) -> FullParams;
    pub fn whisper_full(
        ctx: *mut Context,
        params: FullParams,
        samples: *const f32,
        n_samples: c_int,
    ) -> c_int;
    pub fn whisper_full_n_segments(ctx: *mut Context) -> c_int;
    pub fn whisper_full_n_tokens(ctx: *mut Context, segment: c_int) -> c_int;
    pub fn whisper_full_get_token_data(
        ctx: *mut Context,
        segment: c_int,
        token: c_int,
    ) -> TokenData;
    pub fn whisper_full_get_token_text(
        ctx: *mut Context,
        segment: c_int,
        token: c_int,
    ) -> *const c_char;
    pub fn whisper_full_get_segment_no_speech_prob(ctx: *mut Context, segment: c_int) -> f32;
    pub fn whisper_token_eot(ctx: *mut Context) -> i32;
    pub fn whisper_log_set(
        callback: Option<unsafe extern "C" fn(c_int, *const c_char, *mut c_void)>,
        user_data: *mut c_void,
    );
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pinned_whisper_abi() {
        assert_eq!(std::mem::size_of::<ContextParams>(), 48);
        assert_eq!(std::mem::size_of::<TokenData>(), 56);
        assert_eq!(std::mem::size_of::<FullParams>(), 304);
        assert_eq!(std::mem::offset_of!(FullParams, initial_prompt), 72);
        assert_eq!(std::mem::offset_of!(FullParams, abort_callback), 208);
        assert_eq!(std::mem::offset_of!(FullParams, vad_params), 280);
    }
}
