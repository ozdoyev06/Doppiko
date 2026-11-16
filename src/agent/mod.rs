mod context;
pub(crate) mod journal;
mod state;
#[cfg(test)]
mod tests;

use crate::bridge::UiBridge;
use crate::types::{
    LanguageModel, ModelRequest, Snapshot, ToolBackend, ToolCall, ToolContext, ToolResult,
    ToolStatus,
};
use anyhow::{Context, Result, anyhow, bail};
use journal::Journal;
use serde::Serialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use state::{Invocation, Phase, Step, TaskState, Turn, bounded};
use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use std::sync::Arc;
use tokio::sync::Mutex;
use tokio_util::sync::CancellationToken;

#[derive(Clone, Debug, Serialize)]
pub struct PendingTask {
    pub id: String,
    pub conversation_id: Option<String>,
    pub original_request: String,
    pub phase: String,
    pub updated_at: String,
    pub remaining_steps: Vec<String>,
    pub requires_reconciliation: bool,
}

/// One durable task lane. Native tools own their own platform threads; this
/// engine never holds keys, moves a pointer, or infers a tool ran from prose.
pub struct Agent {
    model: Arc<dyn LanguageModel>,
    backend: Arc<dyn ToolBackend>,
    ui: UiBridge,
    journal: Journal,
    support: PathBuf,
    active: Mutex<()>,
    conversation: Option<(String, Vec<Value>)>,
}

impl Agent {
    pub fn new(
        model: Arc<dyn LanguageModel>,
        backend: Arc<dyn ToolBackend>,
        ui: UiBridge,
        support: PathBuf,
    ) -> Self {
        Self {
            model,
            backend,
            ui,
            journal: Journal::new(&support),
            support,
            active: Mutex::new(()),
            conversation: None,
        }
    }

    pub fn with_conversation(mut self, conversation_id: String, history: Vec<Value>) -> Self {
        self.conversation = Some((conversation_id, conversation_history(history)));
        self
    }

    pub fn pending(&self) -> Result<Vec<PendingTask>> {
        Ok(self
            .journal
            .tasks()?
            .into_iter()
            .filter(|s| !matches!(s.phase, Phase::Completed | Phase::Cancelled))
            .filter(|s| {
                self.conversation
                    .as_ref()
                    .is_none_or(|(id, _)| s.conversation_id.as_ref() == Some(id))
            })
            .map(|s| PendingTask {
                id: s.id,
                conversation_id: s.conversation_id,
                original_request: s.original_request,
                phase: format!("{:?}", s.phase).to_lowercase(),
                updated_at: s.updated_at,
                remaining_steps: s
                    .steps
                    .into_iter()
                    .filter(|p| p.status != "completed" || p.evidence.is_empty())
                    .map(|p| p.title)
                    .collect(),
                requires_reconciliation: s.reconciliation_required || s.pending.is_some(),
            })
            .collect())
    }

    pub async fn run(
        &self,
        request: String,
        initial_snapshot: Option<Snapshot>,
        cancel: CancellationToken,
    ) -> Result<()> {
        if request.trim().is_empty() {
            bail!("The task is empty")
        }
        if request.len() > 128_000 {
            bail!("The task exceeds the supported input size")
        }
        if crate::privacy::contains_secret(&request) {
            bail!("Credentials belong in secure settings, not an agent task");
        }
        if is_continue(&request) {
            if let Some((conversation_id, _)) = &self.conversation {
                if let Some(previous) = self.journal.tasks()?.into_iter().find(|s| {
                    s.conversation_id.as_ref() == Some(conversation_id)
                        && s.phase != Phase::Completed
                }) {
                    return self.resume(&previous.id, cancel).await;
                }
            }
        }
        let _lane = self
            .active
            .try_lock()
            .map_err(|_| anyhow!("Another task is active; stop it before starting this task"))?;
        let mut state = TaskState::new(uuid::Uuid::new_v4().to_string(), request);
        if let Some((id, history)) = &self.conversation {
            state.conversation_id = Some(id.clone());
            state.conversation_history = history.clone();
        }
        self.journal.append(&mut state, "task_created")?;
        self.ui.emit(
            "task",
            json!({"task_id":state.id,"phase":"running","original_request":state.original_request}),
        );
        self.drive(&mut state, initial_snapshot, cancel).await
    }

    pub async fn resume(&self, task_id: &str, cancel: CancellationToken) -> Result<()> {
        let _lane = self
            .active
            .try_lock()
            .map_err(|_| anyhow!("Another task is active"))?;
        let mut state = self.journal.load(task_id)?;
        if let Some((id, history)) = &self.conversation {
            if state
                .conversation_id
                .as_ref()
                .is_some_and(|stored| stored != id)
            {
                bail!("This task belongs to another conversation")
            }
            state.conversation_id = Some(id.clone());
            if !history.is_empty() {
                state.conversation_history = history.clone();
            }
        }
        if state.phase == Phase::Completed {
            bail!("This task already completed")
        }
        if let Some(pending) = state.pending.take() {
            if pending.mutation {
                state.reconciliation_required = true;
                state.reconciliation_reason = Some(format!(
                    "Invocation {} ({}) was dispatched without a committed outcome. Do not replay it. Inspect native state first.",
                    pending.call.id, pending.call.name
                ));
                state.unresolved.push(pending);
            }
        }
        state.phase = if state.reconciliation_required {
            Phase::NeedsReconciliation
        } else {
            Phase::Running
        };
        state.last_error = None;
        self.journal.append(&mut state, "task_resumed")?;
        // Saved coordinates are history, never authority for resumed input.
        let context = self.tool_context(&state, None, &cancel);
        let snapshot = if state.reconciliation_required || state.game.active {
            match self.backend.observe(&context).await {
                Ok(screen) => Some(screen),
                Err(error) => {
                    state.last_error = Some(format!(
                        "Fresh desktop observation unavailable: {error}. Use native read-only tools to reconcile."
                    ));
                    None
                }
            }
        } else {
            None
        };
        self.drive(&mut state, snapshot, cancel).await
    }

    async fn drive(
        &self,
        state: &mut TaskState,
        mut snapshot: Option<Snapshot>,
        cancel: CancellationToken,
    ) -> Result<()> {
        let result = self.drive_inner(state, &mut snapshot, &cancel).await;
        if let Err(error) = &result {
            if let Some(pending) = state.pending.take() {
                if pending.mutation {
                    state.reconciliation_required = true;
                    state.reconciliation_reason = Some(format!(
                        "Outcome of {} ({}) is unknown: {}. Inspect actual state before another mutation.",
                        pending.call.id,
                        pending.call.name,
                        bounded(&error.to_string(), 300)
                    ));
                    state.unresolved.push(pending);
                }
            }
            state.phase = if cancel.is_cancelled() {
                Phase::Cancelled
            } else if state.reconciliation_required {
                Phase::NeedsReconciliation
            } else {
                Phase::Blocked
            };
            state.last_error = Some(bounded(&error.to_string(), 1600));
            self.journal.append(state, "task_stopped")?;
            self.status(
                state,
                if cancel.is_cancelled() {
                    "Stopped"
                } else {
                    "Needs attention"
                },
            );
            if !cancel.is_cancelled() {
                self.ui.emit("message",json!({"role":"assistant","text":format!("Task unfinished: {error}"),"task_id":state.id}));
            }
        }
        result
    }

    async fn drive_inner(
        &self,
        state: &mut TaskState,
        snapshot: &mut Option<Snapshot>,
        cancel: &CancellationToken,
    ) -> Result<()> {
        let mut canvases = BTreeMap::<String, (u64, String)>::new();
        // Owned document renders survive bookkeeping and process restarts.
        for evidence in &state.evidence {
            if evidence
                .surface
                .as_deref()
                .is_some_and(|s| s.starts_with("canvas"))
            {
                if let Some(artifact) = &evidence.artifact {
                    if let Ok(value) = self.journal.read_artifact(artifact) {
                        if let Some(url) = image_url(&value) {
                            if let (Some(surface), Some(revision)) =
                                (&evidence.surface, evidence.revision)
                            {
                                canvases.clear();
                                canvases.insert(surface.clone(), (revision, url));
                            }
                        }
                    }
                }
            }
        }
        if let Some(screen) = snapshot.as_ref() {
            self.record_snapshot(state, screen)?;
        }
        let tools = self.tools_for(state);
        let available_names = tools
            .iter()
            .filter_map(|tool| tool["name"].as_str().map(str::to_owned))
            .collect::<BTreeSet<_>>();
        let cache_key = production_cache_key(&self.support, &tools)?;
        let mut no_progress_rounds = 0u32;
        let mut model_failures = 0u32;
        loop {
            if cancel.is_cancelled() {
                bail!("cancelled")
            }
            self.refresh_canvas(state, &mut canvases)?;
            context::compact_history(state);
            let request_id = uuid::Uuid::new_v4().to_string();
            let canvas_images = canvases
                .iter()
                .map(|(s, (r, u))| (s.clone(), *r, u.clone()))
                .collect::<Vec<_>>();
            let (mut input, mut visible) =
                context::project(state, snapshot.as_ref(), &canvas_images, &request_id);
            if state.final_reminders > 0 {
                input.push(json!({"role":"user","content":format!("The prior final was not accepted: {} Continue with an actual supported action or record the specific observed blocker. Do not claim Done.",state.finalization_problem().unwrap_or_else(||"The current result still lacks observed evidence".into()))}));
            }
            self.status(state, "Thinking");
            self.journal.append(state, "model_request_prepared")?;
            let mut reply = match self
                .model
                .respond(
                    ModelRequest {
                        instructions: context::INSTRUCTIONS.into(),
                        input,
                        tools: tools.clone(),
                        max_output_tokens: if state.artwork_required { 8192 } else { 4096 },
                        cache_key: cache_key.clone(),
                    },
                    &self.ui,
                    cancel,
                )
                .await
            {
                Ok(reply) => {
                    model_failures = 0;
                    reply
                }
                Err(error)
                    if !cancel.is_cancelled()
                        && model_failures < 3
                        && transient(&error.to_string()) =>
                {
                    model_failures += 1;
                    state.phase = Phase::Backoff;
                    state.last_error = Some(bounded(&error.to_string(), 500));
                    self.journal.append(state, "model_backoff")?;
                    self.status(state, "Connection interrupted · retaining progress");
                    tokio::select! {_ = cancel.cancelled()=>bail!("cancelled"),_ = tokio::time::sleep(std::time::Duration::from_millis(500u64<<model_failures))=>{}}
                    state.phase = if state.reconciliation_required {
                        Phase::NeedsReconciliation
                    } else {
                        Phase::Running
                    };
                    continue;
                }
                Err(error) => return Err(error),
            };
            if cancel.is_cancelled() {
                bail!("cancelled")
            }
            reply.text = crate::privacy::sanitize(&reply.text);
            for citation in &mut reply.citations {
                citation.title = crate::privacy::sanitize(&citation.title);
            }
            state.rounds = state.rounds.saturating_add(1);
            state.add_usage(&reply.usage);
            if !canvas_images.is_empty()
                && state.evidence.iter().any(|e| {
                    visible.contains(&e.id)
                        && e.tool == "canvas_render"
                        && e.epoch == state.effect_epoch
                })
            {
                state.artwork_observed = true;
            }
            self.journal.append(state, "model_reply_received")?;
            if reply.calls.is_empty() {
                let problem=state.finalization_problem().or_else(||{
                    (state.effect_epoch>0&&!state.evidence.iter().any(|e|state.evidence_valid(e,&visible,e.step)))
                        .then(||"The latest change still needs a current successful observation before completion.".into())
                });
                if let Some(problem) = problem {
                    if state.steps.iter().any(|s| s.status == "blocked") {
                        bail!("{problem}")
                    }
                    state.final_reminders += 1;
                    if state.final_reminders > 2 {
                        if state.stall_recoveries > 0 {
                            bail!("{problem} Recovery did not resolve the blocker.")
                        }
                        state.stall_recoveries += 1;
                        state.final_reminders = 1;
                        if let Ok(screen) = self
                            .backend
                            .observe(&self.tool_context(state, snapshot.clone(), cancel))
                            .await
                        {
                            self.record_snapshot(state, &screen)?;
                            *snapshot = Some(screen);
                        }
                        state.compacted.push(format!("Recovery: {problem} Inspect the current controls and change the attempted method."));
                    }
                    self.journal.append(state, "premature_final_rejected")?;
                    continue;
                }
                if reply.text.trim().is_empty() {
                    bail!("The model returned no answer or tool calls")
                }
                state.phase = Phase::Completed;
                state.last_error = None;
                self.journal.append(state, "task_completed")?;
                self.ui.emit("message",json!({"role":"assistant","text":reply.text,"citations":reply.citations,"task_id":state.id}));
                self.status(state, "Done");
                return Ok(());
            }
            if reply.calls.len() > 24 {
                bail!(
                    "The model returned too many operations in one response; no calls were dispatched"
                )
            }
            let call_ids = reply
                .calls
                .iter()
                .map(|c| c.id.as_str())
                .collect::<BTreeSet<_>>();
            if call_ids.len() != reply.calls.len() || call_ids.iter().any(|id| id.trim().is_empty())
            {
                bail!(
                    "The model returned duplicate or empty invocation IDs; no tool calls were dispatched"
                )
            }
            // Inspect the entire reply before retaining any call. Later calls
            // may be discarded after a mutation/denial, or use an unavailable
            // tool, but their history must never retain credential arguments.
            let credential_calls = reply
                .calls
                .iter_mut()
                .filter_map(|call| {
                    if contains_secret_argument(&call.arguments) {
                        call.arguments = json!({"redacted":true});
                        Some(call.id.clone())
                    } else {
                        None
                    }
                })
                .collect::<BTreeSet<_>>();
            let mut turn = Turn {
                text: bounded(&reply.text, 2000),
                calls: reply.calls.clone(),
                results: vec![],
            };
            let mut progress = false;
            for call in reply.calls {
                if cancel.is_cancelled() {
                    bail!("cancelled")
                }
                if credential_calls.contains(&call.id) {
                    turn.results.push(ToolResult::rejected(
                        &call,
                        "Credential-like content was excluded; no action was dispatched.",
                    ));
                    continue;
                }
                if !available_names.contains(&call.name) {
                    turn.results.push(ToolResult::rejected(&call,"This tool was not supplied in the current request. No action was dispatched."));
                    continue;
                }
                let mut step = state.current_step();
                if call.name == "task_state" {
                    let result = self.bookkeeping(state, &call, &visible, &request_id);
                    turn.results.push(result);
                    continue;
                }
                let mutation = is_mutation(&call);
                if mutation && state.steps.is_empty() {
                    state.steps.push(Step {
                        title: format!(
                            "Complete original task: {}",
                            bounded(&state.original_request, 130)
                        ),
                        status: "in_progress".into(),
                        observation: String::new(),
                        evidence: vec![],
                        verified_request: None,
                        verified_epoch: None,
                    });
                    step = Some(1);
                }
                if mutation && step.is_none() && !state.steps.is_empty() {
                    let index = state.steps.len() - 1;
                    let current = &mut state.steps[index];
                    current.status = "in_progress".into();
                    current.evidence.clear();
                    current.verified_request = None;
                    current.verified_epoch = None;
                    step = Some(index + 1);
                }
                if state.reconciliation_required && mutation {
                    turn.results.push(ToolResult::rejected(&call,"An earlier operation has unknown outcome. Use read-only native inspection then task_state reconcile with current evidence before any mutation."));
                    continue;
                }
                if requires_frame(&call) && snapshot.is_none() {
                    let screen = self
                        .backend
                        .observe(&self.tool_context(state, None, cancel))
                        .await?;
                    self.record_snapshot(state, &screen)?;
                    *snapshot = Some(screen);
                    turn.results.push(ToolResult::rejected(&call,"No input sent: a fresh desktop frame was acquired. Inspect it in the next request and issue a new plan."));
                    break;
                }
                if mutation {
                    visible.clear();
                    state.effect_epoch = state.effect_epoch.saturating_add(1);
                    state.artwork_observed = false;
                }
                state.pending = Some(Invocation {
                    call: call.clone(),
                    step,
                    request_id: request_id.clone(),
                    mutation,
                });
                self.journal.append(state, "tool_dispatch_intent")?; // fsync MUST succeed before native mutation.
                self.status(state, "Working");
                let mut result = if call.name == "read_screen" {
                    let screen = self
                        .backend
                        .observe(&self.tool_context(state, snapshot.clone(), cancel))
                        .await?;
                    let result = self.record_snapshot(state, &screen)?;
                    *snapshot = Some(screen);
                    result
                } else {
                    match self
                        .backend
                        .execute(&call, &self.tool_context(state, snapshot.clone(), cancel))
                        .await
                    {
                        Ok(result) => result,
                        Err(error) if !mutation && !cancel.is_cancelled() => {
                            ToolResult::rejected(&call, error.to_string())
                        }
                        Err(error) => return Err(error),
                    }
                };
                if result.call_id != call.id {
                    result.call_id = call.id.clone();
                }
                if result.name != call.name {
                    result.name = call.name.clone();
                }
                crate::privacy::sanitize_tool_value(&mut result.output);
                let artifact = self.journal.artifact_scoped(
                    &serde_json::to_value(&result)?,
                    state.conversation_id.as_deref(),
                )?;
                if let Some(url) = image_url(&result.output) {
                    if let (Some(surface), Some(revision)) = (&result.surface, result.revision) {
                        if surface.starts_with("canvas") && result.status == ToolStatus::Succeeded {
                            canvases.clear();
                            canvases.insert(surface.clone(), (revision, url));
                            if result.mutated {
                                state.artwork_changed = true;
                            }
                            let shape_count = result.output["shapeCount"]
                                .as_u64()
                                .or_else(|| result.output["shape_count"].as_u64())
                                .unwrap_or(0);
                            if shape_count > 0 {
                                let mut render = ToolResult::success(
                                    &call,
                                    json!({"document_rendered":true,"shape_count":shape_count}),
                                );
                                render.name = "canvas_render".into();
                                render.surface = Some(surface.clone());
                                render.revision = Some(revision);
                                state.add_evidence(&render, step, Some(artifact.clone()));
                            }
                            result.requires_observation = false;
                        }
                    }
                }
                strip_images(&mut result.output);
                result.output = context::compact_output(&result.output);
                state.add_evidence(&result, step, Some(artifact));
                state.game.record(&call, &result);
                if mutation && result.status == ToolStatus::Succeeded && result.mutated {
                    let signature = format!("{}:{}", call.name, result.output);
                    if state.last_progress.as_ref() != Some(&signature) {
                        progress = true;
                        state.last_progress = Some(signature);
                        state.final_reminders = 0;
                        state.stall_recoveries = 0;
                    }
                }
                let focus_lost = result.output["status"].as_str() == Some("focus_lost")
                    || result.output["paused"].as_bool() == Some(true);
                let discard_remaining = result.output["discard_remaining_calls"] == true
                    || call.name == "request_confirmation" && result.output["approved"] == false;
                let hard_game_stop = call.name == "game_input"
                    && matches!(
                        result.output["status"].as_str(),
                        Some(
                            "interrupted"
                                | "stopped"
                                | "physical_input"
                                | "cancelled"
                                | "locked"
                                | "target_exited"
                        )
                    );
                if (result.status == ToolStatus::Unknown || result.status == ToolStatus::Partial)
                    && !focus_lost
                    && !hard_game_stop
                {
                    state.reconciliation_required = true;
                    state.phase = Phase::NeedsReconciliation;
                    state.reconciliation_reason = Some(format!(
                        "{} returned {:?}; inspect actual state before repeating.",
                        call.name, result.status
                    ));
                    if let Some(invocation) = state.pending.take() {
                        state.unresolved.push(invocation);
                    }
                } else {
                    state.pending = None;
                }
                self.journal.append(state, "tool_result_committed")?;
                let needs_observation = result.requires_observation
                    || requires_frame(&call)
                    || call.name == "edit_memory" && mutation;
                if call.name == "game_input" && result.output["status"] == "focus_returned" {
                    progress = true;
                }
                if hard_game_stop {
                    bail!("Game control stopped: {}", result.output)
                }
                turn.results.push(result);
                if focus_lost {
                    self.status(state, "Game paused · return to the game · Esc to stop");
                    state.phase = Phase::Paused;
                    self.journal.append(state, "focus_paused")?;
                    let params = json!({"target_pid":turn.results.last().map(|r|r.output["target_pid"].clone()),"targetBundleID":call.arguments["targetBundleID"]});
                    self.ui.call("game_wait_for_focus", params, cancel).await?;
                    state.phase = Phase::Running;
                    self.journal.append(state, "focus_resumed")?;
                    let screen = self
                        .backend
                        .observe(&self.tool_context(state, None, cancel))
                        .await?;
                    self.record_snapshot(state, &screen)?;
                    *snapshot = Some(screen);
                    progress = true;
                    break;
                }
                if needs_observation {
                    let screen = self
                        .backend
                        .observe(&self.tool_context(state, snapshot.clone(), cancel))
                        .await?;
                    self.record_snapshot(state, &screen)?;
                    *snapshot = Some(screen);
                }
                // Any subsequent pixel-dependent call was computed from an old
                // frame, including calls following an interrupted input lease.
                if mutation || discard_remaining {
                    break;
                }
            }
            state.recent.push(turn);
            context::compact_history(state);
            self.journal.append(state, "tool_group_finished")?;
            no_progress_rounds = if progress { 0 } else { no_progress_rounds + 1 };
            if no_progress_rounds >= 6 {
                if state.stall_recoveries > 0 {
                    bail!(
                        "Repeated read/status/bookkeeping calls did not advance the original task after recovery"
                    )
                }
                state.stall_recoveries += 1;
                no_progress_rounds = 0;
                state.compacted.push("Recovery required: the last six rounds did not change native state. Inspect the actual blocker, choose a different supported method, or mark the remaining step blocked.".into());
            }
        }
    }

    fn bookkeeping(
        &self,
        state: &mut TaskState,
        call: &ToolCall,
        visible: &BTreeSet<String>,
        request_id: &str,
    ) -> ToolResult {
        let apply = || -> Result<Value> {
            match call.arguments["action"].as_str().unwrap_or("") {
                "plan" => {
                    if !state.steps.is_empty() {
                        bail!("The original plan already exists; update its steps")
                    }
                    let titles = call.arguments["steps"]
                        .as_array()
                        .context("A plan needs steps")?;
                    if !(1..=8).contains(&titles.len()) {
                        bail!("A plan needs 1–8 steps")
                    }
                    let mut steps = vec![];
                    for title in titles {
                        let title = title.as_str().context("Step titles must be text")?.trim();
                        if title.is_empty() || title.chars().count() > 160 {
                            bail!("Invalid step title")
                        }
                        steps.push(Step {
                            title: title.into(),
                            status: "pending".into(),
                            observation: String::new(),
                            evidence: vec![],
                            verified_request: None,
                            verified_epoch: None,
                        });
                    }
                    state.steps = steps;
                }
                "update" => {
                    let index = call.arguments["step"]
                        .as_u64()
                        .context("A 1-based step is required")?
                        as usize;
                    if index == 0 || index > state.steps.len() {
                        bail!("Unknown task step")
                    }
                    let status = call.arguments["status"]
                        .as_str()
                        .context("Step status is required")?;
                    if !["pending", "in_progress", "completed", "blocked"].contains(&status) {
                        bail!("Invalid step status")
                    }
                    let note = bounded(call.arguments["observation"].as_str().unwrap_or(""), 1200);
                    if status == "blocked" && note.trim().is_empty() {
                        bail!("A blocked step needs the actual observed blocker")
                    }
                    let ids = call.arguments["evidence_ids"]
                        .as_array()
                        .map(|a| {
                            a.iter()
                                .filter_map(Value::as_str)
                                .map(String::from)
                                .collect::<Vec<_>>()
                        })
                        .unwrap_or_else(|| {
                            state
                                .evidence
                                .iter()
                                .rev()
                                .find(|e| state.evidence_valid(e, visible, Some(index)))
                                .map(|e| vec![e.id.clone()])
                                .unwrap_or_default()
                        });
                    if status == "completed"
                        && (note.trim().is_empty()
                            || ids.is_empty()
                            || ids.iter().any(|id| {
                                !state.evidence.iter().any(|e| {
                                    &e.id == id && state.evidence_valid(e, visible, Some(index))
                                })
                            }))
                    {
                        bail!(
                            "Completion needs a concise observation and successful evidence from this request, the same step, and the current surface revision"
                        )
                    }
                    if status == "in_progress" {
                        for step in &mut state.steps {
                            if step.status == "in_progress" {
                                step.status = "pending".into();
                            }
                        }
                    }
                    let step = &mut state.steps[index - 1];
                    step.status = status.into();
                    step.observation = note;
                    step.evidence = if status == "completed" { ids } else { vec![] };
                    step.verified_request = (status == "completed").then(|| request_id.into());
                    step.verified_epoch = (status == "completed").then_some(state.effect_epoch);
                }
                "reconcile" => {
                    let note = call.arguments["observation"].as_str().unwrap_or("").trim();
                    if note.is_empty() {
                        bail!("Reconciliation needs the actual observed outcome")
                    }
                    let required_tool = state.unresolved.first().map(|p| p.call.name.as_str());
                    let inspected = state.evidence.iter().any(|e| {
                        state.evidence_valid(e, visible, e.step)
                            && match required_tool {
                                Some("file_action") => e.tool == "file_action",
                                Some("canvas_action") => {
                                    e.tool == "canvas_render" || e.tool == "canvas_action"
                                }
                                _ => ["read_screen", "read_ui", "edit_memory"]
                                    .contains(&e.tool.as_str()),
                            }
                    });
                    if !inspected {
                        bail!(
                            "Read current native state for the interrupted operation before reconciling"
                        )
                    }
                    state.reconciliation_required = false;
                    state.reconciliation_reason = None;
                    state.unresolved.clear();
                    state.phase = Phase::Running;
                    state.compacted.push(format!(
                        "Reconciled after native inspection: {}",
                        bounded(note, 800)
                    ));
                }
                "status" => {}
                _ => bail!("Unknown task_state action"),
            }
            Ok(state.prompt())
        };
        let mut apply = apply;
        match apply() {
            Ok(value) => ToolResult::success(call, value),
            Err(error) => ToolResult::rejected(call, error.to_string()),
        }
    }

    fn refresh_canvas(
        &self,
        state: &mut TaskState,
        canvases: &mut BTreeMap<String, (u64, String)>,
    ) -> Result<()> {
        let requested = state.artwork_required
            || !canvases.is_empty()
            || [
                "рисунк",
                "drawing",
                "artwork",
                "canvas",
                "иллюстрац",
                "картин",
            ]
            .iter()
            .any(|word| state.original_request.to_lowercase().contains(word));
        if !requested {
            return Ok(());
        }
        let Some(value) = self.backend.canvas_evidence() else {
            return Ok(());
        };
        let Some(surface) = value["surface"]
            .as_str()
            .filter(|s| s.starts_with("canvas"))
        else {
            return Ok(());
        };
        let Some(revision) = value["revision"].as_u64() else {
            return Ok(());
        };
        let Some(url) = image_url(&value) else {
            return Ok(());
        };
        if canvases
            .get(surface)
            .is_some_and(|(known, _)| *known == revision)
        {
            return Ok(());
        }
        if !canvases.is_empty() {
            state.effect_epoch = state.effect_epoch.saturating_add(1);
            state.artwork_observed = false;
            if state.current_step().is_none() {
                if let Some(step) = state.steps.last_mut() {
                    step.status = "in_progress".into();
                    step.evidence.clear();
                    step.verified_request = None;
                    step.verified_epoch = None;
                }
            }
            state.compacted.push("The owned document changed through its native toolbar. Inspect the newly attached current revision; previous artwork completion claims are historical.".into());
        }
        canvases.clear();
        canvases.insert(surface.into(), (revision, url));
        let artifact = self
            .journal
            .artifact_scoped(&value, state.conversation_id.as_deref())?;
        let call = ToolCall {
            id: uuid::Uuid::new_v4().to_string(),
            name: "canvas_render".into(),
            arguments: json!({}),
        };
        let count = value["shapeCount"]
            .as_u64()
            .or_else(|| value["shape_count"].as_u64())
            .unwrap_or(0);
        let mut result =
            ToolResult::success(&call, json!({"shape_count":count,"document_rendered":true}));
        if count == 0 {
            result.name = "canvas_empty_render".into();
        }
        result.surface = Some(surface.into());
        result.revision = Some(revision);
        state.add_evidence(&result, state.current_step(), Some(artifact));
        self.journal.append(state, "owned_document_observed")?;
        Ok(())
    }

    fn record_snapshot(&self, state: &mut TaskState, snapshot: &Snapshot) -> Result<ToolResult> {
        let artifact = self.journal.artifact_scoped(
            &serde_json::to_value(snapshot)?,
            state.conversation_id.as_deref(),
        )?;
        state.snapshot_artifact = Some(artifact.clone());
        let call = ToolCall {
            id: uuid::Uuid::new_v4().to_string(),
            name: "read_screen".into(),
            arguments: json!({}),
        };
        let mut result = ToolResult::success(
            &call,
            json!({"captured":true,"width":snapshot.width,"height":snapshot.height,"owner_pid":snapshot.owner_pid,"fingerprint":snapshot.fingerprint,"revision":snapshot.revision}),
        );
        result.surface = Some("desktop".into());
        result.revision = Some(snapshot.revision);
        state.add_evidence(&result, state.current_step(), Some(artifact));
        state.game.awaiting_observation = false;
        self.journal.append(state, "observation_committed")?;
        Ok(result)
    }
    fn tool_context(
        &self,
        state: &TaskState,
        snapshot: Option<Snapshot>,
        cancel: &CancellationToken,
    ) -> ToolContext {
        ToolContext {
            task_id: state.id.clone(),
            original_request: state.original_request.clone(),
            conversation_id: state.conversation_id.clone(),
            snapshot,
            ui: self.ui.clone(),
            cancel: cancel.clone(),
        }
    }
    fn status(&self, state: &TaskState, detail: &str) {
        self.ui.emit("status",json!({"mode":if state.phase==Phase::Completed{"idle"}else{"working"},"detail":detail,"task_id":state.id,"phase":state.phase}));
    }
    fn tools_for(&self, state: &TaskState) -> Vec<Value> {
        let mut tools = self.backend.schemas();
        tools.retain(|s| s["name"] != "task_state");
        if !needs_web(&state.original_request)
            && (state.game.active
                || state.artwork_required
                || local_native_request(&state.original_request))
        {
            tools.retain(|s| s["type"] != "web_search");
        }
        if state.game.active {
            tools.retain(|s| {
                s["type"] != "function"
                    || [
                        "game_input",
                        "desktop_action",
                        "read_screen",
                        "read_ui",
                        "request_confirmation",
                    ]
                    .contains(&s["name"].as_str().unwrap_or(""))
            });
        } else if state.artwork_required {
            tools.retain(|s| {
                s["type"] != "function"
                    || [
                        "canvas_action",
                        "read_screen",
                        "read_ui",
                        "desktop_action",
                        "request_confirmation",
                    ]
                    .contains(&s["name"].as_str().unwrap_or(""))
            });
        }
        tools.push(json!({"type":"function","name":"task_state","description":"Local durable task bookkeeping; preserves the complete original objective. Completion requires current evidence_ids for the same step. After an interrupted unknown outcome, inspect native state and reconcile before another mutation.","parameters":{"type":"object","properties":{
            "action":{"type":"string","enum":["plan","update","status","reconcile"]},"steps":{"type":"array","minItems":1,"maxItems":8,"items":{"type":"string","maxLength":160}},
            "step":{"type":"integer","minimum":1,"maximum":8},"status":{"type":"string","enum":["pending","in_progress","completed","blocked"]},
            "observation":{"type":"string","maxLength":1200},"evidence_ids":{"type":"array","maxItems":8,"items":{"type":"string"}}},"required":["action"],"additionalProperties":false}}));
        tools.sort_by_key(|v| format!("{}:{}", v["type"], v["name"]));
        tools
    }
}

/// Stable per installation and selected tool schemas, within the provider's
/// 64-character cache-key bound. Keep the version prefix without appending an
/// entire 64-character digest to it.
pub(crate) fn production_cache_key(support: &std::path::Path, tools: &[Value]) -> Result<String> {
    let digest = format!(
        "{:x}",
        Sha256::digest(
            format!("{}{}", support.display(), serde_json::to_string(tools)?).as_bytes()
        )
    );
    Ok(format!("doppiko-v1-{}", &digest[..53]))
}

fn needs_web(request: &str) -> bool {
    let lower = request.to_lowercase();
    [
        "web",
        "internet",
        "online",
        "search",
        "latest",
        "current",
        "today",
        "weather",
        "http://",
        "https://",
        "в интернете",
        "поищи",
        "найди информацию",
        "актуальн",
        "сегодня",
        "погод",
        "новост",
        "стоимость",
        "цену",
        "цены",
    ]
    .iter()
    .any(|word| lower.contains(word))
}

fn local_native_request(request: &str) -> bool {
    let lower = request.to_lowercase().replace('ё', "е");
    if [
        "what is on my screen",
        "what's on my screen",
        "read the screen",
        "look at the screen",
        "inspect the window",
        "что на экране",
        "что у меня на экране",
        "прочитай экран",
        "посмотри на экран",
        "покажи файлы",
        "список файлов",
        "list files",
        "list folders",
        "create a folder",
        "make a folder",
        "создай папк",
        "создать папк",
    ]
    .iter()
    .any(|phrase| lower.contains(phrase))
    {
        return true;
    }
    let action = [
        "move ",
        "rename ",
        "sort ",
        "organize ",
        "undo ",
        "restore ",
        "open ",
        "click ",
        "type ",
        "scroll ",
        "copy ",
        "paste ",
        "save ",
        "перемест",
        "перенес",
        "разлож",
        "упорядоч",
        "отмени",
        "восстанов",
        "открой",
        "нажми",
        "клик",
        "введи",
        "напечат",
        "прокрут",
        "сохран",
    ]
    .iter()
    .any(|word| {
        lower.starts_with(word)
            || lower.starts_with(&format!("please {word}"))
            || lower.starts_with(&format!("пожалуйста, {word}"))
    });
    let target = [
        "file",
        "folder",
        "desktop",
        "documents",
        "downloads",
        "workspace",
        "window",
        "screen",
        "button",
        "field",
        "файл",
        "папк",
        "рабоч",
        "экран",
        "окн",
        "приложен",
        "поле",
        "кнопк",
        "загрузк",
        "документ",
    ]
    .iter()
    .any(|word| lower.contains(word));
    action && target
}

fn contains_secret_argument(value: &Value) -> bool {
    match value {
        Value::String(text) => crate::privacy::contains_secret(text),
        Value::Array(values) => values.iter().any(contains_secret_argument),
        Value::Object(fields) => fields.iter().any(|(key, value)| {
            value
                .as_str()
                .is_some_and(|text| crate::privacy::contains_secret(&format!("{key}: {text}")))
                || contains_secret_argument(value)
        }),
        _ => false,
    }
}

fn is_mutation(call: &ToolCall) -> bool {
    match call.name.as_str() {
        "task_state" | "read_screen" | "read_ui" | "web_search" | "web_search_preview" => false,
        "file_action" => call.arguments["action"] != "list",
        "edit_memory" => call.arguments["action"] == "restore",
        "canvas_action" => !matches!(
            call.arguments["action"].as_str(),
            Some("inspect" | "reveal" | "status")
        ),
        "game_input" => call.arguments["action"].as_str().unwrap_or("perform") == "perform",
        "request_confirmation" => false,
        "desktop_action" => !matches!(
            call.arguments["action"].as_str(),
            Some("point" | "move" | "draw")
        ),
        _ => true,
    }
}
fn requires_frame(call: &ToolCall) -> bool {
    matches!(call.name.as_str(), "desktop_action" | "game_input") && is_mutation(call)
}
fn transient(text: &str) -> bool {
    let s = text.to_lowercase();
    [
        "timeout",
        "timed out",
        "429",
        "502",
        "503",
        "504",
        "connection",
        "temporarily",
        "cooldown",
        "rate limit",
    ]
    .iter()
    .any(|x| s.contains(x))
}
fn image_url(value: &Value) -> Option<String> {
    ["image_data_url", "data_url", "image_url"]
        .iter()
        .find_map(|key| {
            value[*key]
                .as_str()
                .filter(|s| s.starts_with("data:image/"))
                .map(String::from)
        })
        .or_else(|| value.get("output").and_then(image_url))
}
fn strip_images(value: &mut Value) {
    if let Some(object) = value.as_object_mut() {
        for key in ["image_data_url", "data_url", "image_url"] {
            if object
                .get(key)
                .and_then(Value::as_str)
                .is_some_and(|s| s.starts_with("data:image/"))
            {
                object.remove(key);
            }
        }
    }
}

fn is_continue(request: &str) -> bool {
    matches!(
        request
            .trim()
            .trim_end_matches(['.', '!', '?'])
            .to_lowercase()
            .as_str(),
        "continue" | "keep going" | "продолжай" | "продолжи" | "дальше" | "давай дальше"
    )
}

fn conversation_history(history: Vec<Value>) -> Vec<Value> {
    let mut history = history
        .into_iter()
        .filter_map(|message| {
            let role = message["role"].as_str()?;
            if !matches!(role, "user" | "assistant") {
                return None;
            }
            let text = message["content"]
                .as_str()
                .or_else(|| message["text"].as_str())?;
            Some(json!({"role":role,"content":bounded(text,4000)}))
        })
        .collect::<Vec<_>>();
    if history.len() > 12 {
        history.drain(..history.len() - 12);
    }
    while history
        .iter()
        .map(|m| m["content"].as_str().unwrap_or("").len())
        .sum::<usize>()
        > 24_000
        && history.len() > 1
    {
        history.remove(0);
    }
    history
}
