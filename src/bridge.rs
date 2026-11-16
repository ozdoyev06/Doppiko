use anyhow::{Result, anyhow};
use serde_json::Value;
use std::sync::mpsc::{self, Receiver, Sender};
use tokio::sync::oneshot;
use tokio_util::sync::CancellationToken;

/// Only Rust-owned JSON and channels cross the AppKit main-thread boundary.
pub struct UiMessage {
    pub kind: String,
    pub payload: Value,
    pub reply: Option<oneshot::Sender<std::result::Result<Value, String>>>,
    /// The main thread must check this before executing an enqueued mutation.
    pub cancel: CancellationToken,
}

#[derive(Clone)]
pub struct UiBridge {
    sender: Sender<UiMessage>,
    context: serde_json::Map<String, Value>,
}

impl UiBridge {
    pub fn channel() -> (Self, Receiver<UiMessage>) {
        let (tx, rx) = mpsc::channel();
        (
            Self {
                sender: tx,
                context: Default::default(),
            },
            rx,
        )
    }

    pub fn scoped(&self, context: Value) -> Self {
        let mut scoped = self.clone();
        if let Some(values) = context.as_object() {
            scoped.context.extend(values.clone());
        }
        scoped
    }

    pub fn emit(&self, kind: &str, mut payload: Value) {
        if let Some(object) = payload.as_object_mut() {
            object.extend(self.context.clone());
        }
        let _ = self.sender.send(UiMessage {
            kind: kind.into(),
            payload,
            reply: None,
            cancel: CancellationToken::new(),
        });
    }

    pub async fn call(
        &self,
        kind: &str,
        payload: Value,
        cancel: &CancellationToken,
    ) -> Result<Value> {
        let (tx, rx) = oneshot::channel();
        self.sender
            .send(UiMessage {
                kind: kind.into(),
                payload,
                reply: Some(tx),
                cancel: cancel.clone(),
            })
            .map_err(|_| anyhow!("The application interface is closed"))?;
        tokio::select! {
            biased;
            _ = cancel.cancelled() => Err(anyhow!("cancelled")),
            response = rx => response.map_err(|_| anyhow!("The interface operation was interrupted"))?
                .map_err(anyhow::Error::msg),
        }
    }
}
