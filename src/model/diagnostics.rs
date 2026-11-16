//! Explicit, small live integration check. Never starts wake, microphone,
//! playback, desktop input, history or an agent task.
use super::OpenAiClient;
use crate::{
    audio::Recording,
    bridge::UiBridge,
    config::Settings,
    types::{LanguageModel, ModelRequest},
};
use anyhow::{Result, ensure};
use serde_json::json;
use std::{
    path::Path,
    sync::{Arc, RwLock},
};
use tokio_util::sync::CancellationToken;

pub fn run(directory: &Path) -> Result<()> {
    crate::storage::private_directory(directory)?;
    let support = Settings::support_directory();
    let settings = Arc::new(RwLock::new(Settings::load(&support)?));
    let client = OpenAiClient::new(settings.clone(), support)?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    runtime.block_on(async {
        let before=client.ledger.lock().unwrap().committed();
        let(ui,_)=UiBridge::channel();let cancel=CancellationToken::new();
        let mut request=ModelRequest{
            instructions:"Integration check only. Call probe_echo exactly once with value native-rust-ready. Do not execute any other action.".into(),
            input:vec![json!({"role":"user","content":"Return the requested tool call."})],
            tools:vec![json!({"type":"function","name":"probe_echo","description":"Returns the supplied check value; it does not control the computer.","parameters":{"type":"object","properties":{"value":{"type":"string"}},"required":["value"],"additionalProperties":false}})],
            max_output_tokens:512,cache_key:String::new()
        };
        request.cache_key=crate::agent::production_cache_key(&Settings::support_directory(),&request.tools)?;
        let reply=client.respond(request,&ui,&cancel).await?;
        ensure!(reply.calls.len()==1 && reply.calls[0].name=="probe_echo" && reply.calls[0].arguments["value"]=="native-rust-ready","Live function-call check did not produce the expected complete command");
        let mut pcm=Vec::new();
        client.speech("Open a test window.","coral",&cancel,|chunk|pcm.extend_from_slice(chunk)).await?;
        ensure!(!pcm.is_empty(),"Live speech returned no PCM samples");
        let speech_cost=client.ledger.lock().unwrap().committed();
        let mut cached=Vec::new();
        client.speech("Open a test window.","coral",&cancel,|chunk|cached.extend_from_slice(chunk)).await?;
        ensure!(cached==pcm,"Speech cache did not reproduce the complete audio");
        ensure!(client.ledger.lock().unwrap().committed()==speech_cost,"Repeated cached speech unexpectedly changed spending");
        let mut wave=std::io::Cursor::new(Vec::new());
        {let mut writer=hound::WavWriter::new(&mut wave,hound::WavSpec{channels:1,sample_rate:24_000,bits_per_sample:16,sample_format:hound::SampleFormat::Int})?;
        for chunk in pcm.chunks_exact(2){writer.write_sample(i16::from_le_bytes([chunk[0],chunk[1]]))?;}writer.finalize()?;}
        let duration=pcm.len() as f64/48_000.0;
        let recording=Recording{data:wave.into_inner(),file_name:"generated-integration-speech.wav".into(),mime:"audio/wav".into(),duration};
        let transcript=client.transcribe(&recording,&ui,&cancel).await?;
        let lower=transcript.to_lowercase();
        ensure!(lower.contains("test") && lower.contains("window"),"Live transcription did not recover the generated test sentence");
        let after=client.ledger.lock().unwrap().committed();
        let report=json!({"outcome":"passed","function_call":true,"model":settings.read().unwrap().assistant_model,"usage":reply.usage,"speech_pcm_bytes":pcm.len(),"speech_cache_verified":true,"transcription":transcript,"estimated_total_usd":after-before,"microphone_used":false,"speaker_used":false,"desktop_input_sent":false,"web_search_used":false});
        crate::storage::atomic_json(&directory.join("api-report.json"),&report)?;
        println!("DOPPIKO_API_CHECK_COMPLETE {}",directory.join("api-report.json").display());
        Ok(())
    })
}

/// Explicit live search check; includes the provider's per-search charge.
pub fn web_check(directory: &Path) -> Result<()> {
    crate::storage::private_directory(directory)?;
    let settings = Arc::new(RwLock::new(Settings::load(&Settings::support_directory())?));
    let client = OpenAiClient::new(settings, Settings::support_directory())?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    runtime.block_on(async {
        let(ui,_)=UiBridge::channel();
        let reply=client.respond(ModelRequest{instructions:"Search the official OpenAI website for the API prompt caching documentation. Use web search exactly once. Return one short sentence with a source citation.".into(),input:vec![json!({"role":"user","content":"Find the official API prompt caching documentation."})],tools:vec![json!({"type":"web_search","search_context_size":"low"})],max_output_tokens:2048,cache_key:"doppiko-live-search-integration-v1".into()},&ui,&CancellationToken::new()).await?;
        ensure!(reply.usage.web_search_calls==1 && !reply.citations.is_empty(),"Live web search did not produce metered search and clickable source citations");
        crate::storage::atomic_json(&directory.join("web-report.json"),&json!({"outcome":"passed","usage":reply.usage,"citations":reply.citations,"desktop_input_sent":false}))?;
        println!("DOPPIKO_WEB_CHECK_COMPLETE {}",directory.join("web-report.json").display());
        Ok(())
    })
}
