use crate::bridge::UiBridge;
use anyhow::Result;
use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct GestureRegion {
    pub bounds: Rect,
    pub points: Vec<Point>,
    pub started_at: f64,
    pub ended_at: f64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Snapshot {
    pub data_url: String,
    pub width: u32,
    pub height: u32,
    pub display_bounds: Rect,
    pub cursor: Point,
    pub owner_pid: Option<i32>,
    pub fingerprint: String,
    pub revision: u64,
    #[serde(default)]
    pub gestures: Vec<GestureRegion>,
    #[serde(default)]
    pub focus_images: Vec<String>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Usage {
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cached_input_tokens: u64,
    pub cache_write_tokens: u64,
    pub web_search_calls: u32,
    pub estimated_usd: f64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ToolCall {
    pub id: String,
    pub name: String,
    pub arguments: Value,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ToolStatus {
    Succeeded,
    Rejected,
    Partial,
    Unknown,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ToolResult {
    pub call_id: String,
    pub name: String,
    pub status: ToolStatus,
    pub output: Value,
    pub mutated: bool,
    pub requires_observation: bool,
    pub surface: Option<String>,
    pub revision: Option<u64>,
}

impl ToolResult {
    pub fn success(call: &ToolCall, output: Value) -> Self {
        Self {
            call_id: call.id.clone(),
            name: call.name.clone(),
            status: ToolStatus::Succeeded,
            output,
            mutated: false,
            requires_observation: false,
            surface: None,
            revision: None,
        }
    }
    pub fn rejected(call: &ToolCall, reason: impl Into<String>) -> Self {
        Self {
            status: ToolStatus::Rejected,
            ..Self::success(call, serde_json::json!({"error":reason.into()}))
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Citation {
    pub title: String,
    pub url: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ModelReply {
    pub text: String,
    pub calls: Vec<ToolCall>,
    pub usage: Usage,
    pub response_id: Option<String>,
    pub citations: Vec<Citation>,
}

#[derive(Clone, Debug)]
pub struct ModelRequest {
    pub instructions: String,
    pub input: Vec<Value>,
    pub tools: Vec<Value>,
    pub max_output_tokens: u32,
    /// Stable per installation, tool schema version and model. Never a secret.
    pub cache_key: String,
}

#[async_trait]
pub trait LanguageModel: Send + Sync {
    async fn respond(
        &self,
        request: ModelRequest,
        ui: &UiBridge,
        cancel: &CancellationToken,
    ) -> Result<ModelReply>;
}

#[derive(Clone)]
pub struct ToolContext {
    pub task_id: String,
    pub conversation_id: Option<String>,
    pub original_request: String,
    pub snapshot: Option<Snapshot>,
    pub ui: UiBridge,
    pub cancel: CancellationToken,
}

#[async_trait]
pub trait ToolBackend: Send + Sync {
    /// Stable schema ordering enables cached-prefix reuse.
    fn schemas(&self) -> Vec<Value>;
    /// Owned artwork can change through native toolbar actions between model
    /// rounds. This local read must not capture desktop pixels or call a model.
    fn canvas_evidence(&self) -> Option<Value> {
        None
    }
    async fn execute(&self, call: &ToolCall, context: &ToolContext) -> Result<ToolResult>;
    async fn observe(&self, context: &ToolContext) -> Result<Snapshot>;
}
