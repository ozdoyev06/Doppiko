use super::*;
use crate::types::{ModelReply, Point, Rect, Usage};
use async_trait::async_trait;
use std::collections::VecDeque;
use std::sync::Mutex as StdMutex;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

struct FakeModel {
    replies: StdMutex<VecDeque<ModelReply>>,
    requests: StdMutex<Vec<ModelRequest>>,
}
impl FakeModel {
    fn new(replies: Vec<ModelReply>) -> Self {
        Self {
            replies: StdMutex::new(replies.into()),
            requests: StdMutex::new(vec![]),
        }
    }
}
#[async_trait]
impl LanguageModel for FakeModel {
    async fn respond(
        &self,
        request: ModelRequest,
        _: &UiBridge,
        _: &CancellationToken,
    ) -> Result<ModelReply> {
        self.requests.lock().unwrap().push(request);
        self.replies
            .lock()
            .unwrap()
            .pop_front()
            .context("No offline model fixture remains")
    }
}
#[derive(Default)]
struct FakeBackend {
    writes: AtomicU64,
    reads: AtomicU64,
    fail_after_write: AtomicBool,
    canvas: StdMutex<Option<Value>>,
    web_enabled: AtomicBool,
}
#[async_trait]
impl ToolBackend for FakeBackend {
    fn canvas_evidence(&self) -> Option<Value> {
        self.canvas.lock().unwrap().clone()
    }
    fn schemas(&self) -> Vec<Value> {
        let mut schemas= ["desktop_action","read_ui","request_confirmation"].into_iter().map(|name|json!({"type":"function","name":name,"parameters":{"type":"object","properties":{},"additionalProperties":true}})).collect::<Vec<_>>();
        if self.web_enabled.load(Ordering::SeqCst) {
            schemas.push(json!({"type":"web_search","search_context_size":"low"}));
        }
        schemas
    }
    async fn execute(&self, call: &ToolCall, _: &ToolContext) -> Result<ToolResult> {
        if call.name == "request_confirmation" {
            let mut result = ToolResult::rejected(call, "User declined");
            result.output = json!({"approved":false,"discard_remaining_calls":true});
            return Ok(result);
        }
        if call.name == "desktop_action" {
            self.writes.fetch_add(1, Ordering::SeqCst);
            if self.fail_after_write.swap(false, Ordering::SeqCst) {
                bail!("The action may have executed before the connection failed")
            }
            let mut result = ToolResult::success(call, json!({"dispatched":true}));
            result.mutated = true;
            result.requires_observation = true;
            Ok(result)
        } else {
            self.reads.fetch_add(1, Ordering::SeqCst);
            let mut result = ToolResult::success(
                call,
                json!({"observed_value":self.writes.load(Ordering::SeqCst)}),
            );
            result.surface = Some("native_ui".into());
            result.revision = Some(self.writes.load(Ordering::SeqCst));
            Ok(result)
        }
    }
    async fn observe(&self, _: &ToolContext) -> Result<Snapshot> {
        Ok(screen(self.writes.load(Ordering::SeqCst)))
    }
}
fn screen(revision: u64) -> Snapshot {
    Snapshot {
        data_url: "data:image/jpeg;base64,b2ZmbGluZQ==".into(),
        width: 64,
        height: 40,
        display_bounds: Rect {
            x: 0.0,
            y: 0.0,
            width: 64.0,
            height: 40.0,
        },
        cursor: Point { x: 10.0, y: 10.0 },
        owner_pid: Some(42),
        fingerprint: format!("frame{revision}"),
        revision,
        gestures: vec![],
        focus_images: vec![],
    }
}
fn call(name: &str, args: Value) -> ToolCall {
    ToolCall {
        id: uuid::Uuid::new_v4().to_string(),
        name: name.into(),
        arguments: args,
    }
}
fn calls(calls: Vec<ToolCall>) -> ModelReply {
    ModelReply {
        text: String::new(),
        calls,
        usage: Usage::default(),
        response_id: None,
        citations: vec![],
    }
}
fn answer(text: &str) -> ModelReply {
    ModelReply {
        text: text.into(),
        ..calls(vec![])
    }
}
fn plan() -> ToolCall {
    call(
        "task_state",
        json!({"action":"plan","steps":["Change and verify the requested control"]}),
    )
}
fn complete() -> ToolCall {
    call(
        "task_state",
        json!({"action":"update","step":1,"status":"completed","observation":"The current native observation shows the requested result."}),
    )
}
fn support() -> PathBuf {
    std::env::temp_dir().join(format!("doppiko-agent-{}", uuid::Uuid::new_v4()))
}

#[tokio::test]
async fn completion_cannot_cite_a_result_from_the_same_model_response() {
    let root = support();
    let (ui, events) = UiBridge::channel();
    let backend = Arc::new(FakeBackend::default());
    let model = Arc::new(FakeModel::new(vec![
        calls(vec![plan(), call("read_ui", json!({})), complete()]),
        answer("Premature completion"),
        calls(vec![complete()]),
        answer("Verified native result"),
    ]));
    let agent = Agent::new(model.clone(), backend.clone(), ui, root.clone());
    agent
        .run(
            "Inspect the requested control".into(),
            None,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    let messages = events
        .try_iter()
        .filter(|e| e.kind == "message")
        .map(|e| e.payload["text"].as_str().unwrap_or("").to_owned())
        .collect::<Vec<_>>();
    assert_eq!(messages, vec!["Verified native result"]);
    assert_eq!(backend.reads.load(Ordering::SeqCst), 1);
    let requests = model.requests.lock().unwrap();
    assert_eq!(requests.len(), 4);
    assert!(
        requests
            .iter()
            .all(|r| r.cache_key == requests[0].cache_key)
    );
    assert!(requests.iter().all(|request| request.cache_key.len() <= 64));
    assert_eq!(
        requests[0].cache_key,
        production_cache_key(&root, &requests[0].tools).unwrap()
    );
    assert!(agent.pending().unwrap().is_empty());
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn production_cache_key_is_bounded_stable_and_scoped_to_installation_and_tools() {
    let support = std::path::Path::new("/private/tmp/Доппико offline installation");
    let tools = vec![
        json!({"type":"function","name":"read_ui","parameters":{"type":"object","properties":{},"required":[],"additionalProperties":false}}),
    ];
    let key = production_cache_key(support, &tools).unwrap();
    assert_eq!(key.len(), 64);
    assert!(key.is_ascii());
    assert!(key.starts_with("doppiko-v1-"));
    assert_eq!(key, production_cache_key(support, &tools.clone()).unwrap());
    assert_ne!(
        key,
        production_cache_key(
            std::path::Path::new("/private/tmp/another-installation"),
            &tools
        )
        .unwrap()
    );
    let mut changed = tools.clone();
    changed[0]["parameters"]["properties"] = json!({"scope":{"type":"string"}});
    assert_ne!(key, production_cache_key(support, &changed).unwrap());
    assert!(production_cache_key(support, &[]).unwrap().len() <= 64);
}

#[tokio::test]
async fn unknown_native_dispatch_is_reconciled_after_restart_without_replaying() {
    let root = support();
    let (ui, _events) = UiBridge::channel();
    let backend = Arc::new(FakeBackend::default());
    backend.fail_after_write.store(true, Ordering::SeqCst);
    let model = Arc::new(FakeModel::new(vec![calls(vec![
        plan(),
        call("desktop_action", json!({"action":"click","x":5,"y":5})),
    ])]));
    let agent = Agent::new(model, backend.clone(), ui.clone(), root.clone());
    assert!(
        agent
            .run(
                "Change the control".into(),
                Some(screen(0)),
                CancellationToken::new()
            )
            .await
            .is_err()
    );
    let pending = agent.pending().unwrap();
    assert_eq!(pending.len(), 1);
    assert!(pending[0].requires_reconciliation);
    assert_eq!(backend.writes.load(Ordering::SeqCst), 1);
    drop(agent);
    let resumed_model = Arc::new(FakeModel::new(vec![
        calls(vec![
            call(
                "task_state",
                json!({"action":"reconcile","observation":"The fresh screen shows that the original click already executed; no repeat is needed."}),
            ),
            complete(),
        ]),
        answer("Observed after restart"),
    ]));
    let resumed = Agent::new(resumed_model, backend.clone(), ui, root.clone());
    resumed
        .resume(&pending[0].id, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(
        backend.writes.load(Ordering::SeqCst),
        1,
        "Restart must never replay an unknown dispatch"
    );
    assert!(resumed.pending().unwrap().is_empty());
    let _ = std::fs::remove_dir_all(root);
}

#[tokio::test]
async fn unseen_artwork_cannot_be_claimed_done_by_repeated_prose() {
    let root = support();
    let (ui, events) = UiBridge::channel();
    let backend = Arc::new(FakeBackend::default());
    let model = Arc::new(FakeModel::new(
        (0..8).map(|_| answer("Done: artwork created")).collect(),
    ));
    let agent = Agent::new(model.clone(), backend, ui, root.clone());
    assert!(
        agent
            .run(
                "Draw a house illustration".into(),
                None,
                CancellationToken::new()
            )
            .await
            .is_err()
    );
    assert!(
        events
            .try_iter()
            .filter(|e| e.kind == "message")
            .all(|e| e.payload["text"] != "Done: artwork created")
    );
    assert!(model.requests.lock().unwrap().len() <= 5);
    assert_eq!(agent.pending().unwrap().len(), 1);
    let _ = std::fs::remove_dir_all(root);
}

#[tokio::test]
async fn cancellation_before_inference_sends_no_model_or_native_requests() {
    let root = support();
    let (ui, _) = UiBridge::channel();
    let model = Arc::new(FakeModel::new(vec![]));
    let backend = Arc::new(FakeBackend::default());
    let token = CancellationToken::new();
    token.cancel();
    let agent = Agent::new(model.clone(), backend.clone(), ui, root.clone());
    assert!(
        agent
            .run("Change a setting".into(), None, token)
            .await
            .is_err()
    );
    assert!(model.requests.lock().unwrap().is_empty());
    assert_eq!(backend.writes.load(Ordering::SeqCst), 0);
    let _ = std::fs::remove_dir_all(root);
}

#[tokio::test]
async fn one_mutation_discards_other_calls_from_the_old_frame() {
    let root = support();
    let (ui, _) = UiBridge::channel();
    let backend = Arc::new(FakeBackend::default());
    let model = Arc::new(FakeModel::new(vec![
        calls(vec![
            call("desktop_action", json!({"action":"click","x":5,"y":5})),
            call("desktop_action", json!({"action":"click","x":9,"y":9})),
        ]),
        calls(vec![complete()]),
        answer("Verified the current control"),
    ]));
    let agent = Agent::new(model.clone(), backend.clone(), ui, root.clone());
    agent
        .run(
            "Change the requested control".into(),
            Some(screen(0)),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(backend.writes.load(Ordering::SeqCst), 1);
    let requests = model.requests.lock().unwrap();
    assert!(requests[1].input.iter().any(|item| {
        item["output"]
            .as_str()
            .is_some_and(|s| s.contains("not dispatched"))
    }));
    let _ = std::fs::remove_dir_all(root);
}

#[tokio::test]
async fn conversation_history_survives_checkpoint_and_other_chats_cannot_resume_it() {
    let root = support();
    let (ui, _) = UiBridge::channel();
    let backend = Arc::new(FakeBackend::default());
    let model = Arc::new(FakeModel::new(vec![]));
    let agent=Agent::new(model.clone(),backend.clone(),ui.clone(),root.clone()).with_conversation("chat-a".into(),vec![json!({"role":"user","content":"My earlier requested target is the violet control."}),json!({"role":"assistant","text":"I recorded the target."})]);
    assert!(
        agent
            .run("Inspect that target".into(), None, CancellationToken::new())
            .await
            .is_err()
    );
    let pending = agent.pending().unwrap();
    assert_eq!(pending.len(), 1);
    assert_eq!(pending[0].conversation_id.as_deref(), Some("chat-a"));
    let requests = model.requests.lock().unwrap();
    assert!(requests[0].input.iter().any(|v| {
        v["content"]
            .as_str()
            .is_some_and(|s| s.contains("violet control"))
    }));
    drop(requests);
    let other = Agent::new(Arc::new(FakeModel::new(vec![])), backend, ui, root.clone())
        .with_conversation("chat-b".into(), vec![]);
    assert!(other.pending().unwrap().is_empty());
    assert!(
        other
            .resume(&pending[0].id, CancellationToken::new())
            .await
            .unwrap_err()
            .to_string()
            .contains("another conversation")
    );
    let persisted = agent.journal.load(&pending[0].id).unwrap();
    assert_eq!(persisted.conversation_history.len(), 2);
    let _ = std::fs::remove_dir_all(root);
}

#[tokio::test]
async fn declined_confirmation_discards_same_reply_mutations() {
    let root = support();
    let (ui, _) = UiBridge::channel();
    let backend = Arc::new(FakeBackend::default());
    let model = Arc::new(FakeModel::new(vec![
        calls(vec![
            call(
                "request_confirmation",
                json!({"reason":"Perform the described action"}),
            ),
            call("desktop_action", json!({"action":"click","x":5,"y":5})),
        ]),
        answer("User declined; no input was sent."),
    ]));
    let agent = Agent::new(model.clone(), backend.clone(), ui, root.clone());
    agent
        .run(
            "Ask before acting".into(),
            Some(screen(0)),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(backend.writes.load(Ordering::SeqCst), 0);
    assert!(model.requests.lock().unwrap()[1].input.iter().any(|v| {
        v["output"]
            .as_str()
            .is_some_and(|s| s.contains("approved") && s.contains("false"))
    }));
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn native_toolbar_revision_replaces_the_image_and_invalidates_old_completion() {
    let root = support();
    let (ui, _) = UiBridge::channel();
    let backend = Arc::new(FakeBackend::default());
    *backend.canvas.lock().unwrap() = Some(
        json!({"surface":"canvas:doc","revision":2,"shapeCount":0,"image_data_url":"data:image/png;base64,bmV3"}),
    );
    let agent = Agent::new(Arc::new(FakeModel::new(vec![])), backend, ui, root.clone());
    let mut state = TaskState::new(uuid::Uuid::new_v4().to_string(), "Draw a house".into());
    state.effect_epoch = 1;
    state.artwork_changed = true;
    state.artwork_observed = true;
    state.steps.push(Step {
        title: "Verify drawing".into(),
        status: "completed".into(),
        observation: "Old render looked correct".into(),
        evidence: vec!["old-evidence".into()],
        verified_request: Some("old-request".into()),
        verified_epoch: Some(1),
    });
    let mut canvases = BTreeMap::from([(
        "canvas:doc".into(),
        (1, "data:image/png;base64,b2xk".into()),
    )]);
    agent.refresh_canvas(&mut state, &mut canvases).unwrap();
    assert_eq!(state.effect_epoch, 2);
    assert_eq!(state.steps[0].status, "in_progress");
    assert!(state.steps[0].evidence.is_empty());
    assert!(!state.artwork_observed);
    assert_eq!(canvases["canvas:doc"].0, 2);
    assert_eq!(canvases["canvas:doc"].1, "data:image/png;base64,bmV3");
    assert!(state.finalization_problem().is_some());
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn ordinary_knowledge_keeps_web_but_known_local_tasks_skip_it_without_online_intent() {
    let root = support();
    let (ui, _) = UiBridge::channel();
    let backend = Arc::new(FakeBackend::default());
    backend.web_enabled.store(true, Ordering::SeqCst);
    let agent = Agent::new(Arc::new(FakeModel::new(vec![])), backend, ui, root);
    for (request, web) in [
        ("Who is the president of France?", true),
        ("Кто сейчас президент Франции?", true),
        ("Сколько стоит iPhone?", true),
        ("Explain photosynthesis", true),
        ("Move a.txt from Desktop to Documents", false),
        ("Открой папку Загрузки", false),
        ("What is on my screen?", false),
        ("Draw a red circle", false),
        ("Play this game for 4 hours", false),
        ("Play this game and search online for a guide", true),
        ("Draw a monument using an online reference", true),
    ] {
        let state = TaskState::new("fixture".into(), request.into());
        assert_eq!(
            agent
                .tools_for(&state)
                .iter()
                .any(|tool| tool["type"] == "web_search"),
            web,
            "{request}"
        );
    }
}

fn assert_no_secret_in_journals(root: &std::path::Path, secret: &str) {
    for entry in std::fs::read_dir(root.join("Agent/tasks")).unwrap() {
        let text = std::fs::read_to_string(entry.unwrap().path()).unwrap();
        assert!(
            !text.contains(secret),
            "A credential reached a durable task checkpoint"
        );
    }
}

#[tokio::test]
async fn credentials_in_discarded_calls_never_reach_checkpoints_or_next_request() {
    let secret = "sk-proj-offlineFixtureCredential0123456789";
    let root = support();
    let (ui, _) = UiBridge::channel();
    let backend = Arc::new(FakeBackend::default());
    let exact = json!({"action":"click","x":5,"y":5});
    let model = Arc::new(FakeModel::new(vec![
        calls(vec![
            call("desktop_action", exact.clone()),
            call(
                "desktop_action",
                json!({"action":"type_text","text":secret}),
            ),
            call("not_available", json!({"token":secret})),
        ]),
        calls(vec![complete()]),
        answer("Verified the requested control"),
    ]));
    let agent = Agent::new(model.clone(), backend.clone(), ui, root.clone());
    agent
        .run(
            "Click the requested control".into(),
            Some(screen(0)),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(backend.writes.load(Ordering::SeqCst), 1);
    let requests = model.requests.lock().unwrap();
    assert!(requests.iter().all(|request| {
        !serde_json::to_string(&request.input)
            .unwrap()
            .contains(secret)
    }));
    let projected = requests[1]
        .input
        .iter()
        .filter(|value| value["type"] == "function_call")
        .collect::<Vec<_>>();
    assert_eq!(
        serde_json::from_str::<Value>(projected[0]["arguments"].as_str().unwrap()).unwrap(),
        exact
    );
    assert_eq!(
        serde_json::from_str::<Value>(projected[1]["arguments"].as_str().unwrap()).unwrap(),
        json!({"redacted":true})
    );
    assert_eq!(
        serde_json::from_str::<Value>(projected[2]["arguments"].as_str().unwrap()).unwrap(),
        json!({"redacted":true})
    );
    assert_no_secret_in_journals(&root, secret);
    let _ = std::fs::remove_dir_all(root);
}

#[tokio::test]
async fn unavailable_and_reached_secret_calls_are_rejected_before_dispatch_and_history() {
    let secret = concat!("ghp_", "ABCDEFGHIJKLMNOPQRSTUVWXYZ", "0123456789");
    let root = support();
    let (ui, _) = UiBridge::channel();
    let backend = Arc::new(FakeBackend::default());
    let model = Arc::new(FakeModel::new(vec![
        calls(vec![
            call(
                "not_available",
                json!({"nested":[{"password":"this-is-an-exact-password"}]}),
            ),
            call(
                "desktop_action",
                json!({"action":"type_text","text":secret}),
            ),
            call("read_ui", json!({})),
        ]),
        answer("The unsafe calls were excluded."),
    ]));
    let agent = Agent::new(model.clone(), backend.clone(), ui, root.clone());
    agent
        .run(
            "Inspect the requested control".into(),
            None,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(backend.writes.load(Ordering::SeqCst), 0);
    assert_eq!(backend.reads.load(Ordering::SeqCst), 1);
    for request in model.requests.lock().unwrap().iter() {
        let input = serde_json::to_string(&request.input).unwrap();
        assert!(!input.contains(secret));
        assert!(!input.contains("this-is-an-exact-password"));
    }
    assert_no_secret_in_journals(&root, secret);
    assert_no_secret_in_journals(&root, "this-is-an-exact-password");
    let _ = std::fs::remove_dir_all(root);
}

#[tokio::test]
async fn confirmation_denial_cannot_retain_a_trailing_secret_call() {
    let secret = "sk-proj-offlineDeniedFixture0123456789012345";
    let root = support();
    let (ui, _) = UiBridge::channel();
    let backend = Arc::new(FakeBackend::default());
    let model = Arc::new(FakeModel::new(vec![
        calls(vec![
            call(
                "request_confirmation",
                json!({"reason":"Perform the exact requested change"}),
            ),
            call(
                "desktop_action",
                json!({"action":"type_text","text":secret}),
            ),
        ]),
        answer("User declined; no input was sent."),
    ]));
    let agent = Agent::new(model.clone(), backend.clone(), ui, root.clone());
    agent
        .run(
            "Ask before acting".into(),
            Some(screen(0)),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(backend.writes.load(Ordering::SeqCst), 0);
    assert!(model.requests.lock().unwrap().iter().all(|request| {
        !serde_json::to_string(&request.input)
            .unwrap()
            .contains(secret)
    }));
    assert_no_secret_in_journals(&root, secret);
    let _ = std::fs::remove_dir_all(root);
}
