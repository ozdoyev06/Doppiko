use crate::{
    agent::Agent,
    audio::{AudioService, OfflineWakeService, PlaybackService, Recording, WakeEvent},
    bridge::UiBridge,
    config::Settings,
    conversations::Conversations,
    file_tools::FileTools,
    model::OpenAiClient,
    platform::MacPlatform,
    types::*,
};
use anyhow::{Result, anyhow, bail};
use async_trait::async_trait;
use serde_json::{Value, json};
use std::{
    path::PathBuf,
    sync::{
        Arc, Mutex, RwLock,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

struct Router {
    native: Arc<MacPlatform>,
    files: FileTools,
    settings: Arc<RwLock<Settings>>,
}
#[async_trait]
impl ToolBackend for Router {
    fn canvas_evidence(&self) -> Option<Value> {
        self.native.canvas_evidence()
    }
    fn schemas(&self) -> Vec<Value> {
        let settings = self.settings.read().unwrap_or_else(|p| p.into_inner());
        let mut tools = if settings.computer_enabled {
            self.native.schemas()
        } else {
            Vec::new()
        };
        if !settings.screen_enabled {
            tools.retain(|s| s["name"] != "read_screen");
        }
        if settings.computer_enabled {
            tools.extend(self.files.schemas());
        }
        if settings.web_search_enabled {
            tools.push(json!({"type":"web_search","search_context_size":"low"}));
        }
        tools
    }
    async fn execute(&self, call: &ToolCall, context: &ToolContext) -> Result<ToolResult> {
        let settings = self
            .settings
            .read()
            .unwrap_or_else(|p| p.into_inner())
            .clone();
        if !settings.computer_enabled {
            return Ok(ToolResult::rejected(
                call,
                "Computer control is disabled in Doppiko settings",
            ));
        }
        if context.cancel.is_cancelled() {
            bail!("cancelled");
        }
        if call.name == "file_action" {
            self.files.execute(call, context).await
        } else {
            self.native.execute(call, context).await
        }
    }
    async fn observe(&self, context: &ToolContext) -> Result<Snapshot> {
        if !self
            .settings
            .read()
            .unwrap_or_else(|p| p.into_inner())
            .screen_enabled
        {
            bail!("Screen context is disabled in Doppiko settings");
        }
        self.native.observe(context).await
    }
}

struct Job {
    id: String,
    cancel: CancellationToken,
    activity: Option<crate::power::WorkActivity>,
}
#[derive(Default)]
struct SpeechQueue {
    generation: u64,
    pending: usize,
    cancel: Option<CancellationToken>,
}

/// AppKit owns presentation only. This coordinator serializes complete tasks,
/// keeps native callbacks off the UI thread and scopes late events to their chat.
pub struct AppController {
    addons: crate::addons::AddonManager,
    support: PathBuf,
    settings: Arc<RwLock<Settings>>,
    ui: UiBridge,
    pub platform: Arc<MacPlatform>,
    backend: Arc<dyn ToolBackend>,
    model: Arc<OpenAiClient>,
    conversations: Mutex<Conversations>,
    runtime: tokio::runtime::Runtime,
    lane: tokio::sync::Mutex<()>,
    job: Mutex<Option<Job>>,
    speech: Mutex<SpeechQueue>,
    speech_plan: Mutex<crate::speech::SpeechTextPlan>,
    speech_lane: tokio::sync::Mutex<()>,
    speaking: AtomicBool,
    pub audio: AudioService,
    playback: Arc<PlaybackService>,
    wake: OfflineWakeService,
    wake_generation: AtomicU64,
    wake_running: AtomicBool,
    wake_listening: AtomicBool,
    record_generation: AtomicU64,
    record_requested: AtomicBool,
    capture_lane: Mutex<()>,
    control: Mutex<()>,
    latest_job: Mutex<Option<String>>,
    busy: AtomicBool,
    shutting_down: AtomicBool,
    offline: bool,
}

impl AppController {
    pub fn new(ui: UiBridge, support: PathBuf) -> Result<Arc<Self>> {
        Self::create(ui, support, false)
    }
    pub fn new_offline(ui: UiBridge, support: PathBuf) -> Result<Arc<Self>> {
        Self::create(ui, support, true)
    }
    fn create(ui: UiBridge, support: PathBuf, offline: bool) -> Result<Arc<Self>> {
        crate::storage::private_directory(&support)?;
        let settings = Arc::new(RwLock::new(Settings::load(&support)?));
        let conversations = Conversations::open(&support)?;
        let platform = Arc::new(MacPlatform::new(ui.clone(), support.clone()));
        let backend: Arc<dyn ToolBackend> = Arc::new(Router {
            native: platform.clone(),
            files: FileTools::new(support.clone()),
            settings: settings.clone(),
        });
        let model = Arc::new(if offline {
            OpenAiClient::offline(settings.clone(), support.clone())?
        } else {
            OpenAiClient::new(settings.clone(), support.clone())?
        });
        let addons = crate::addons::AddonManager::new(support.clone(), ui.clone());
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .thread_name("doppiko-agent")
            .build()?;
        Ok(Arc::new(Self {
            addons,
            support,
            settings,
            ui,
            platform,
            backend,
            model,
            conversations: Mutex::new(conversations),
            runtime,
            lane: tokio::sync::Mutex::new(()),
            job: Mutex::new(None),
            speech: Mutex::new(SpeechQueue::default()),
            speech_plan: Mutex::new(crate::speech::SpeechTextPlan::default()),
            speech_lane: tokio::sync::Mutex::new(()),
            speaking: AtomicBool::new(false),
            audio: AudioService::new(),
            playback: Arc::new(PlaybackService::new()),
            wake: OfflineWakeService::new(),
            wake_generation: AtomicU64::new(0),
            wake_running: AtomicBool::new(false),
            wake_listening: AtomicBool::new(false),
            record_generation: AtomicU64::new(0),
            record_requested: AtomicBool::new(false),
            capture_lane: Mutex::new(()),
            control: Mutex::new(()),
            latest_job: Mutex::new(None),
            busy: AtomicBool::new(false),
            shutting_down: AtomicBool::new(false),
            offline,
        }))
    }
    pub fn runtime(&self) -> &tokio::runtime::Runtime {
        &self.runtime
    }
    /// Feed the real UI channel only in an isolated offline diagnostic process.
    pub(crate) fn diagnostic_emit(&self, kind: &str, payload: Value) -> Result<()> {
        if !self.offline {
            bail!("UI stream diagnostics require an offline controller");
        }
        self.ui.emit(kind, payload);
        Ok(())
    }
    pub fn addon_state(&self) -> Value {
        self.addons.state()
    }
    pub fn addon_action(self: &Arc<Self>, action: &str, path: Option<PathBuf>) {
        let this = self.clone();
        let action = action.to_owned();
        self.runtime.spawn(async move {
            if let Err(error) = this
                .addons
                .action(&action, path, CancellationToken::new())
                .await
            {
                this.error(error);
            }
        });
    }
    pub fn settings(&self) -> Settings {
        self.settings
            .read()
            .unwrap_or_else(|p| p.into_inner())
            .clone()
    }
    pub fn save_settings(self: &Arc<Self>, mut settings: Settings) -> Result<()> {
        let _control = self.control.lock().unwrap_or_else(|p| p.into_inner());
        settings.normalize();
        settings.save(&self.support)?;
        self.model
            .ledger
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .set_limit(settings.total_limit_usd)?;
        let old = self.settings();
        *self.settings.write().unwrap_or_else(|p| p.into_inner()) = settings.clone();
        if old.language != settings.language || old.wake_enabled != settings.wake_enabled {
            self.pause_wake();
        }
        if !settings.sound_enabled {
            self.stop_speech();
        }
        if (old.screen_enabled && !settings.screen_enabled)
            || (old.computer_enabled && !settings.computer_enabled)
        {
            self.stop_inner();
        }
        self.ui
            .emit("settings_changed", serde_json::to_value(settings)?);
        Ok(())
    }
    pub fn is_busy(&self) -> bool {
        self.busy.load(Ordering::Acquire)
    }
    pub fn is_speaking(&self) -> bool {
        self.speaking.load(Ordering::Acquire)
    }
    pub fn is_recording(&self) -> bool {
        self.record_requested.load(Ordering::Acquire)
            || self.audio.is_recording()
            || self.wake_listening.load(Ordering::Acquire)
    }
    pub fn mic_level(&self) -> f64 {
        self.audio.level()
    }
    pub fn history(&self) -> Value {
        let store = self.conversations.lock().unwrap_or_else(|p| p.into_inner());
        json!({"active_id":store.active_id(),"sessions":store.list(),"messages":store.active().messages})
    }
    pub fn new_conversation(&self) -> Result<()> {
        self.conversations
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .new_conversation()?;
        self.ui.emit("history_changed", json!({}));
        Ok(())
    }
    pub fn select_conversation(&self, id: &str) -> Result<()> {
        self.conversations
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .select(id)?;
        self.ui.emit("history_changed", json!({}));
        Ok(())
    }
    pub fn delete_conversation(&self, id: &str) -> Result<()> {
        let _control = self.control.lock().unwrap_or_else(|p| p.into_inner());
        self.stop_inner();
        crate::agent::journal::Journal::new(&self.support).forget_conversation(id)?;
        self.platform.forget_conversation(id)?;
        self.conversations
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .delete(id)?;
        self.ui.emit("history_changed", json!({}));
        Ok(())
    }
    pub fn pending_tasks(&self) -> Value {
        let store = self.conversations.lock().unwrap_or_else(|p| p.into_inner());
        serde_json::to_value(
            Agent::new(
                self.model.clone(),
                self.backend.clone(),
                self.ui.clone(),
                self.support.clone(),
            )
            .pending()
            .unwrap_or_default()
            .into_iter()
            .filter(|task| {
                task.conversation_id
                    .as_ref()
                    .is_some_and(|id| store.contains(id))
            })
            .collect::<Vec<_>>(),
        )
        .unwrap_or(json!([]))
    }
    pub fn permissions(&self) -> Value {
        let mut value = self.platform.permission_status();
        value["microphone"] = json!(crate::audio::microphone_permission());
        value
    }
    pub fn event_is_current(&self, payload: &Value) -> bool {
        let job_matches = payload["job_id"].as_str().is_none_or(|id| {
            self.latest_job
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .as_deref()
                == Some(id)
        });
        let chat_matches = payload["conversation_id"].as_str().is_none_or(|id| {
            self.conversations
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .active_id()
                == id
        });
        job_matches && chat_matches
    }
    pub fn budget(&self) -> Value {
        let ledger = self.model.ledger.lock().unwrap_or_else(|p| p.into_inner());
        json!({"spent":ledger.committed(),"reserved":ledger.reserved(),"remaining":ledger.remaining(),"model":self.settings().assistant_model})
    }
    pub fn request_permission(self: &Arc<Self>, kind: &str) {
        if self.offline {
            self.error(anyhow!(
                "Offline preview does not request macOS permissions"
            ));
            return;
        }
        let this = self.clone();
        let kind = kind.to_owned();
        self.runtime.spawn(async move {
            let result = if kind == "microphone" {
                Ok(json!({"granted":crate::audio::request_microphone_permission().await}))
            } else {
                this.platform
                    .request_permission(&kind, &CancellationToken::new())
                    .await
            };
            match result {
                Ok(value) => this
                    .ui
                    .emit("permission_changed", json!({"kind":kind,"result":value})),
                Err(error) => this.error(error),
            }
        });
    }
    pub fn open_permission_settings(self: &Arc<Self>, kind: &str) {
        let this = self.clone();
        let kind = kind.to_owned();
        self.runtime.spawn(async move {
            if let Err(e) = this
                .platform
                .open_settings(&kind, &CancellationToken::new())
                .await
            {
                this.error(e);
            }
        });
    }
    pub fn submit(self: &Arc<Self>, text: String) {
        let text = text.trim().to_owned();
        if text.is_empty() {
            return;
        }
        if contains_credential(&text) {
            self.error(anyhow!("Введите API key в защищённом поле настроек. Ключ не отправлен модели и не сохранён в чате."));
            return;
        }
        let _control = self.control.lock().unwrap_or_else(|p| p.into_inner());
        self.stop_inner();
        let (job_id, cancel, conversation, history, ui) = self.begin_job();
        if let Err(error) = self
            .conversations
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .append(&conversation, "user", &text, Vec::new())
        {
            self.error(error);
            self.finish_job(&job_id, &ui);
            return;
        }
        ui.emit("message", json!({"role":"user","text":text}));
        let this = self.clone();
        self.runtime.spawn(async move {
            let _lane = this.lane.lock().await;
            if cancel.is_cancelled() {
                this.finish_job(&job_id, &ui);
                return;
            }
            let context = this.context(&conversation, &text, &cancel);
            let snapshot = if this.settings().screen_enabled && needs_screen(&text) {
                this.backend.observe(&context).await.ok()
            } else {
                None
            };
            let agent = Agent::new(
                this.model.clone(),
                this.backend.clone(),
                ui.clone(),
                this.support.clone(),
            )
            .with_conversation(conversation, history);
            if let Err(error) = agent.run(text, snapshot, cancel.clone()).await {
                if !cancel.is_cancelled() {
                    ui.emit("error", json!({"text":error.to_string()}));
                }
            }
            this.finish_job(&job_id, &ui);
        });
    }
    pub fn resume_task(self: &Arc<Self>, task_id: &str) {
        let _control = self.control.lock().unwrap_or_else(|p| p.into_inner());
        self.stop_inner();
        let state = match crate::agent::journal::Journal::new(&self.support).load(task_id) {
            Ok(state) => state,
            Err(error) => {
                self.error(error);
                return;
            }
        };
        let selected = (|| -> Result<()> {
            let mut store = self.conversations.lock().unwrap_or_else(|p| p.into_inner());
            let conversation = state
                .conversation_id
                .or_else(|| store.conversation_for_task(task_id))
                .ok_or_else(|| anyhow!("The saved task has no recoverable conversation"))?;
            if !store.contains(&conversation) {
                bail!("The task's conversation no longer exists");
            }
            store.select(&conversation)?;
            store.attach_task(&conversation, task_id)?;
            Ok(())
        })();
        if let Err(error) = selected {
            self.error(error);
            return;
        }
        let (job_id, cancel, conversation, history, ui) = self.begin_job();
        let task_id = task_id.to_owned();
        let this = self.clone();
        self.runtime.spawn(async move {
            let _lane = this.lane.lock().await;
            if !cancel.is_cancelled() {
                let agent = Agent::new(
                    this.model.clone(),
                    this.backend.clone(),
                    ui.clone(),
                    this.support.clone(),
                )
                .with_conversation(conversation, history);
                if let Err(error) = agent.resume(&task_id, cancel.clone()).await {
                    if !cancel.is_cancelled() {
                        ui.emit("error", json!({"text":error.to_string()}));
                    }
                }
            }
            this.finish_job(&job_id, &ui);
        });
    }
    fn context(
        &self,
        conversation: &str,
        request: &str,
        cancel: &CancellationToken,
    ) -> ToolContext {
        ToolContext {
            task_id: "initial-capture".into(),
            conversation_id: Some(conversation.into()),
            original_request: request.into(),
            snapshot: None,
            ui: self.ui.clone(),
            cancel: cancel.clone(),
        }
    }
    fn begin_job(&self) -> (String, CancellationToken, String, Vec<Value>, UiBridge) {
        let id = uuid::Uuid::new_v4().to_string();
        let cancel = CancellationToken::new();
        let store = self.conversations.lock().unwrap_or_else(|p| p.into_inner());
        let conversation = store.active_id();
        let history = store
            .active()
            .messages
            .iter()
            .rev()
            .take(12)
            .rev()
            .map(|m| json!({"role":m.role,"content":m.text}))
            .collect();
        *self.job.lock().unwrap_or_else(|p| p.into_inner()) = Some(Job {
            id: id.clone(),
            cancel: cancel.clone(),
            activity: crate::power::WorkActivity::begin(),
        });
        self.busy.store(true, Ordering::Release);
        *self.latest_job.lock().unwrap_or_else(|p| p.into_inner()) = Some(id.clone());
        let ui = self
            .ui
            .scoped(json!({"conversation_id":conversation,"job_id":id}));
        ui.emit(
            "status",
            json!({"mode":"thinking","detail":"Понимаю задачу"}),
        );
        (id, cancel, conversation, history, ui)
    }
    fn finish_job(&self, id: &str, ui: &UiBridge) {
        let mut current = self.job.lock().unwrap_or_else(|p| p.into_inner());
        if current.as_ref().is_some_and(|j| j.id == id) {
            current.take();
            self.busy.store(false, Ordering::Release);
            ui.emit("status", json!({"mode":"idle","detail":""}));
        }
    }
    pub fn start_recording(self: &Arc<Self>) {
        let _control = self.control.lock().unwrap_or_else(|p| p.into_inner());
        self.stop_inner();
        if let Err(error) = self.model.can_transcribe() {
            self.error(error);
            return;
        }
        self.platform.begin_gesture();
        self.record_requested.store(true, Ordering::Release);
        let generation = self.record_generation.fetch_add(1, Ordering::AcqRel) + 1;
        let this = self.clone();
        self.ui.emit(
            "status",
            json!({"mode":"listening","detail":"Включаю микрофон"}),
        );
        self.runtime.spawn(async move {
            if !crate::audio::microphone_permission()
                && !crate::audio::request_microphone_permission().await
            {
                let _control = this.control.lock().unwrap_or_else(|p| p.into_inner());
                if this.record_generation.load(Ordering::Acquire) == generation
                    && this.record_requested.load(Ordering::Acquire)
                {
                    this.record_requested.store(false, Ordering::Release);
                    this.error(anyhow!("Разрешите микрофон для Doppiko в настройках macOS"));
                }
                return;
            }
            let _capture = this.capture_lane.lock().unwrap_or_else(|p| p.into_inner());
            if this.record_generation.load(Ordering::Acquire) != generation
                || !this.record_requested.load(Ordering::Acquire)
            {
                return;
            }
            match this.audio.start(false) {
                Ok(())
                    if this.record_generation.load(Ordering::Acquire) == generation
                        && this.record_requested.load(Ordering::Acquire) =>
                {
                    this.ui
                        .emit("status", json!({"mode":"listening","detail":"Слушаю"}))
                }
                Ok(()) => this.audio.cancel(),
                Err(error) => {
                    if this.record_generation.load(Ordering::Acquire) == generation {
                        this.record_requested.store(false, Ordering::Release);
                        this.error(error);
                    }
                }
            }
        });
    }
    pub fn stop_recording(self: &Arc<Self>) {
        let _control = self.control.lock().unwrap_or_else(|p| p.into_inner());
        self.record_requested.store(false, Ordering::Release);
        self.record_generation.fetch_add(1, Ordering::AcqRel);
        self.platform.end_gesture();
        if !self.audio.is_recording() {
            self.audio.cancel();
            self.ui.emit("status", json!({"mode":"idle","detail":""}));
            return;
        }
        match self.audio.stop() {
            Ok(recording) => self.transcribe_inner(recording),
            Err(error) => self.error(error),
        }
    }
    pub fn transcribe_recording(self: &Arc<Self>, recording: Recording) {
        let _control = self.control.lock().unwrap_or_else(|p| p.into_inner());
        self.transcribe_inner(recording);
    }
    fn transcribe_inner(self: &Arc<Self>, recording: Recording) {
        self.pause_wake();
        self.stop_speech();
        let (job_id, cancel, conversation, history, ui) = self.begin_job();
        let this = self.clone();
        self.runtime.spawn(async move {
            let _lane = this.lane.lock().await;
            if cancel.is_cancelled() {
                this.finish_job(&job_id, &ui);
                return;
            }
            let context = this.context(
                &conversation,
                "Spoken command with pointer context",
                &cancel,
            );
            let capture = async {
                if this.settings().screen_enabled {
                    this.backend.observe(&context).await.ok()
                } else {
                    None
                }
            };
            let (transcript, snapshot) =
                tokio::join!(this.model.transcribe(&recording, &ui, &cancel), capture);
            match transcript {
                Ok(text) if !cancel.is_cancelled() => {
                    if contains_credential(&text) {
                        ui.emit("error",json!({"text":"В записи обнаружены учётные данные. Команда не сохранена и не передана помощнику."}));
                        this.finish_job(&job_id,&ui);
                        return;
                    }
                    if let Err(error) = this
                        .conversations
                        .lock()
                        .unwrap_or_else(|p| p.into_inner())
                        .append(&conversation, "user", &text, Vec::new())
                    {
                        this.error(error);
                        this.finish_job(&job_id, &ui);
                        return;
                    }
                    ui.emit("message", json!({"role":"user","text":text}));
                    let agent = Agent::new(
                        this.model.clone(),
                        this.backend.clone(),
                        ui.clone(),
                        this.support.clone(),
                    )
                    .with_conversation(conversation, history);
                    if let Err(error)=agent.run(text,snapshot,cancel.clone()).await {
                        if !cancel.is_cancelled(){ui.emit("error",json!({"text":error.to_string()}));}
                    }
                }
                Err(error) if !cancel.is_cancelled() => ui.emit("error",json!({"text":error.to_string()})),
                _ => {}
            }
            this.finish_job(&job_id, &ui);
        });
    }
    pub fn stop(&self) {
        let _control = self.control.lock().unwrap_or_else(|p| p.into_inner());
        self.stop_inner();
    }
    fn stop_inner(&self) {
        *self.latest_job.lock().unwrap_or_else(|p| p.into_inner()) = None;
        self.record_requested.store(false, Ordering::Release);
        self.record_generation.fetch_add(1, Ordering::AcqRel);
        if let Some(job) = self.job.lock().unwrap_or_else(|p| p.into_inner()).take() {
            job.cancel.cancel();
        }
        self.busy.store(false, Ordering::Release);
        self.audio.cancel();
        self.pause_wake();
        self.stop_speech();
        self.platform.stop();
        self.ui.emit("status", json!({"mode":"idle","detail":""}));
    }
    pub fn sample_gesture(&self) {
        if self.is_recording() {
            self.platform.sample_gesture();
        }
    }
    fn pause_wake(&self) {
        self.wake_generation.fetch_add(1, Ordering::AcqRel);
        self.wake.stop();
        self.wake_running.store(false, Ordering::Release);
        self.wake_listening.store(false, Ordering::Release);
    }
    pub fn tick_wake(self: &Arc<Self>) {
        let _control = self.control.lock().unwrap_or_else(|p| p.into_inner());
        if self.shutting_down.load(Ordering::Acquire) {
            return;
        }
        let settings = self.settings();
        let locked = self.platform.permission_status()["locked"]
            .as_bool()
            .unwrap_or(true);
        if locked {
            if self.is_busy() || self.is_recording() || self.wake_running.load(Ordering::Acquire) {
                self.stop_inner();
            }
            return;
        }
        if !settings.wake_enabled
            || !settings.setup_completed
            || self.is_busy()
            || self.is_speaking()
            || self.is_recording()
            || locked
            || !crate::audio::microphone_permission()
        {
            if self.wake_running.load(Ordering::Acquire)
                && !self.wake_listening.load(Ordering::Acquire)
            {
                self.pause_wake();
            }
            return;
        }
        if self.wake_running.swap(true, Ordering::AcqRel) {
            return;
        }
        let generation = self.wake_generation.fetch_add(1, Ordering::AcqRel) + 1;
        let this = self.clone();
        self.runtime.spawn(async move {
            if let Err(error) = crate::audio::ensure_local_model().await {
                let _control = this.control.lock().unwrap_or_else(|p| p.into_inner());
                if this.wake_generation.load(Ordering::Acquire) == generation {
                    this.wake_running.store(false, Ordering::Release);
                    this.ui
                        .emit("wake_error", json!({"text":error.to_string()}));
                }
                return;
            }
            if this.wake_generation.load(Ordering::Acquire) != generation {
                return;
            }
            let receiver = {
                let _control = this.control.lock().unwrap_or_else(|p| p.into_inner());
                if this.wake_generation.load(Ordering::Acquire) != generation
                    || this.is_busy()
                    || this.is_recording()
                    || this.is_speaking()
                {
                    return;
                }
                match this.wake.start(&settings.language) {
                    Ok(rx) => rx,
                    Err(error) => {
                        this.wake_running.store(false, Ordering::Release);
                        this.error(error);
                        return;
                    }
                }
            };
            std::thread::spawn(move || {
                while this.wake_generation.load(Ordering::Acquire) == generation {
                    let event = match receiver.recv_timeout(std::time::Duration::from_millis(250)) {
                        Ok(v) => v,
                        Err(std::sync::mpsc::RecvTimeoutError::Timeout) => continue,
                        Err(_) => break,
                    };
                    let _control = this.control.lock().unwrap_or_else(|p| p.into_inner());
                    if this.wake_generation.load(Ordering::Acquire) != generation {
                        break;
                    }
                    match event {
                        WakeEvent::State(state) => this.ui.emit(
                            "wake_state",
                            json!({"state":format!("{state:?}").to_lowercase()}),
                        ),
                        WakeEvent::Level(level) => this.ui.emit("level", json!({"level":level})),
                        WakeEvent::Activated { .. } => {
                            this.wake_listening.store(true, Ordering::Release);
                            this.platform.begin_gesture();
                            this.ui
                                .emit("status", json!({"mode":"listening","detail":"Слушаю"}));
                        }
                        WakeEvent::Command(recording) => {
                            this.platform.end_gesture();
                            this.transcribe_inner(recording);
                            break;
                        }
                        WakeEvent::QuietCancel => {
                            this.wake_listening.store(false, Ordering::Release);
                            this.ui.emit("status", json!({"mode":"idle","detail":""}));
                        }
                        WakeEvent::Error(error) => {
                            this.ui.emit("wake_error", json!({"text":error}));
                            break;
                        }
                    }
                }
                if this.wake_generation.load(Ordering::Acquire) == generation {
                    this.wake_running.store(false, Ordering::Release);
                    this.wake_listening.store(false, Ordering::Release);
                }
            });
        });
    }
    pub fn handle_event(self: &Arc<Self>, kind: &str, payload: &Value) -> Result<()> {
        if kind == "status" && self.event_is_current(payload) {
            if let Some(job) = self.job.lock().unwrap_or_else(|p| p.into_inner()).as_mut() {
                if matches!(
                    payload["mode"].as_str(),
                    Some("paused" | "waiting_for_focus")
                ) {
                    job.activity.take();
                } else if !matches!(payload["mode"].as_str(), Some("idle" | "listening"))
                    && job.activity.is_none()
                {
                    job.activity = crate::power::WorkActivity::begin();
                }
            }
        }
        if kind == "speech_preview"
            && payload["phase"] == "answer"
            && self.settings().sound_enabled
            && self.event_is_current(payload)
        {
            let fragment = {
                self.speech_plan
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .preview(payload["text"].as_str().unwrap_or(""))
            };
            if let Some(fragment) = fragment {
                self.queue_speech(fragment);
            }
        }
        if kind == "delta" && payload["text"] == "" && self.event_is_current(payload) {
            self.speech_plan
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .reset_for_retry();
        }
        if kind == "addon_action" {
            let action = payload["action"].as_str().unwrap_or("refresh");
            let path = payload["path"].as_str().map(PathBuf::from);
            self.addon_action(action, path);
        }
        let conversation = payload["conversation_id"]
            .as_str()
            .map(String::from)
            .unwrap_or_else(|| {
                self.conversations
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .active_id()
            });
        if kind == "message" && payload["role"] == "assistant" {
            let text = payload["text"].as_str().unwrap_or("");
            let citations =
                serde_json::from_value(payload["citations"].clone()).unwrap_or_default();
            self.conversations
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .append(&conversation, "assistant", text, citations)?;
            if self.settings().sound_enabled
                && self.event_is_current(payload)
                && !text.starts_with("Task unfinished:")
            {
                let fragment = {
                    self.speech_plan
                        .lock()
                        .unwrap_or_else(|p| p.into_inner())
                        .finalize(text)
                };
                if let Some(fragment) = fragment {
                    self.queue_speech(fragment);
                }
            }
        }
        if kind == "task" {
            if let Some(id) = payload["task_id"].as_str() {
                self.conversations
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .attach_task(&conversation, id)?;
            }
        }
        Ok(())
    }
    pub fn preview_voice(self: &Arc<Self>) {
        let settings = self.settings();
        self.stop_speech();
        self.queue_speech(
            settings
                .text(
                    "Hi, I'm Doppiko. Ready when you are.",
                    "Привет, я Доппико. Готов помочь.",
                )
                .into(),
        );
    }
    fn queue_speech(self: &Arc<Self>, text: String) {
        if text.trim().is_empty() {
            return;
        }
        let _control = self.control.lock().unwrap_or_else(|p| p.into_inner());
        self.pause_wake();
        let (generation, cancel) = {
            let mut queue = self.speech.lock().unwrap_or_else(|p| p.into_inner());
            let cancel = queue
                .cancel
                .get_or_insert_with(CancellationToken::new)
                .clone();
            queue.pending += 1;
            (queue.generation, cancel)
        };
        self.speaking.store(true, Ordering::Release);
        self.ui.emit("speech_state", json!({"speaking":true}));
        let this = self.clone();
        let settings = self.settings();
        let text = text
            .chars()
            .take(settings.max_spoken_chars)
            .collect::<String>();
        self.runtime.spawn(async move {
            let _lane = this.speech_lane.lock().await;
            let result = async {
                if cancel.is_cancelled() {
                    bail!("cancelled");
                }
                this.playback.start()?;
                let player = this.playback.clone();
                let stream_cancel = cancel.child_token();
                let abort_stream = stream_cancel.clone();
                let output_error = Arc::new(Mutex::new(None));
                let callback_error = output_error.clone();
                let speech = this
                    .model
                    .speech(&text, &settings.voice, &stream_cancel, move |pcm| {
                        if let Err(error) = player.append_pcm(pcm) {
                            *callback_error.lock().unwrap_or_else(|p| p.into_inner()) =
                                Some(error.to_string());
                            abort_stream.cancel();
                        }
                    })
                    .await;
                if let Some(error) = output_error
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .take()
                {
                    bail!("{error}");
                }
                speech?;
                if cancel.is_cancelled() {
                    bail!("cancelled");
                }
                this.playback.finish().await
            }
            .await;
            // Keep this inside speech_lane: neither a truncated paid stream nor
            // a cache failure may leave PCM playing after wake listening re-arms.
            this.playback.stop();
            if !cancel.is_cancelled() {
                if let Err(error) = result {
                    this.error(error);
                }
            }
            let mut queue = this.speech.lock().unwrap_or_else(|p| p.into_inner());
            if queue.generation == generation {
                queue.pending = queue.pending.saturating_sub(1);
                if queue.pending == 0 {
                    this.speaking.store(false, Ordering::Release);
                    this.ui.emit("speech_state", json!({"speaking":false}));
                }
            }
        });
    }
    fn stop_speech(&self) {
        {
            let mut queue = self.speech.lock().unwrap_or_else(|p| p.into_inner());
            if let Some(cancel) = queue.cancel.take() {
                cancel.cancel();
            }
            queue.pending = 0;
            queue.generation = queue.generation.wrapping_add(1);
        }
        let maximum = self.settings().max_spoken_chars;
        *self.speech_plan.lock().unwrap_or_else(|p| p.into_inner()) =
            crate::speech::SpeechTextPlan::new(maximum, 2);
        self.speaking.store(false, Ordering::Release);
        self.ui.emit("speech_state", json!({"speaking":false}));
        self.playback.stop();
    }
    pub fn shutdown(&self) {
        self.shutting_down.store(true, Ordering::Release);
        self.stop();
    }
    fn error(&self, error: anyhow::Error) {
        self.ui.emit("error", json!({"text":error.to_string()}));
    }
}

pub fn needs_screen(text: &str) -> bool {
    let text = text.to_lowercase();
    [
        "экран",
        "обвел",
        "обвёл",
        "курсор",
        "смотри",
        "здесь",
        "обои",
        "wallpaper",
        "screen",
        "cursor",
        "click",
        "нажми",
        "играй",
        "play ",
        "drive ",
        "открой",
        "open ",
    ]
    .iter()
    .any(|word| text.contains(word))
}
fn contains_credential(text: &str) -> bool {
    crate::privacy::contains_secret(text)
}
