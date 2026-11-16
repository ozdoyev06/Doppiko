use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Message {
    pub id: String,
    pub role: String,
    pub text: String,
    pub timestamp: String,
    #[serde(default)]
    pub citations: Vec<crate::types::Citation>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Conversation {
    pub id: String,
    pub title: String,
    pub updated_at: String,
    pub messages: Vec<Message>,
    #[serde(default)]
    pub task_ids: Vec<String>,
    /// Exact legacy edit memory is retained for migration/reconciliation.
    #[serde(default)]
    pub legacy_memory: Value,
}
#[derive(Serialize, Deserialize)]
struct History {
    version: u32,
    active: String,
    sessions: Vec<Conversation>,
}
pub struct Conversations {
    path: PathBuf,
    history: History,
}

impl Conversations {
    pub fn open(support: &Path) -> Result<Self> {
        let path = support.join("conversations.json");
        let history = if path.exists() {
            serde_json::from_slice(&crate::storage::bounded_read(&path, 64_000_000)?)?
        } else {
            let legacy = support.join("history.json");
            if legacy.exists() {
                Self::import_legacy(&legacy)?
            } else {
                let session = Self::empty();
                History {
                    version: 1,
                    active: session.id.clone(),
                    sessions: vec![session],
                }
            }
        };
        let mut store = Self { path, history };
        // Rewrite only user-facing prose. In particular legacy_memory contains
        // exact native edit backups/paths and must remain byte-for-byte data.
        for conversation in &mut store.history.sessions {
            sanitize_conversation(conversation);
        }
        if !store
            .history
            .sessions
            .iter()
            .any(|s| s.id == store.history.active)
        {
            let session = Self::empty();
            store.history.active = session.id.clone();
            store.history.sessions.push(session);
        }
        store.save()?;
        Ok(store)
    }
    fn empty() -> Conversation {
        Conversation {
            id: uuid::Uuid::new_v4().to_string(),
            title: "New conversation".into(),
            updated_at: chrono::Utc::now().to_rfc3339(),
            messages: Vec::new(),
            task_ids: Vec::new(),
            legacy_memory: Value::Null,
        }
    }
    fn import_legacy(path: &Path) -> Result<History> {
        let value: Value =
            serde_json::from_slice(&crate::storage::bounded_read(path, 64_000_000)?)?;
        let mut sessions = Vec::new();
        for session in value["sessions"]
            .as_array()
            .context("Legacy chat history is invalid")?
        {
            let id = session["id"]
                .as_str()
                .context("Legacy chat has no id")?
                .to_string();
            let mut messages = Vec::new();
            for message in session["messages"].as_array().unwrap_or(&Vec::new()) {
                let role = message["role"].as_str().unwrap_or("assistant");
                if !["user", "assistant", "system"].contains(&role) {
                    continue;
                }
                messages.push(Message {
                    id: message["id"].as_str().unwrap_or("").into(),
                    role: role.into(),
                    text: message["text"].as_str().unwrap_or("").into(),
                    timestamp: legacy_date(&message["timestamp"]),
                    citations: serde_json::from_value(message["citations"].clone())
                        .unwrap_or_default(),
                });
            }
            sessions.push(Conversation {
                id,
                title: session["title"].as_str().unwrap_or("Conversation").into(),
                updated_at: legacy_date(&session["date"]),
                messages,
                task_ids: Vec::new(),
                legacy_memory: session["memory"].clone(),
            });
        }
        if sessions.is_empty() {
            let empty = Self::empty();
            return Ok(History {
                version: 1,
                active: empty.id.clone(),
                sessions: vec![empty],
            });
        }
        if value["version"].as_u64() == Some(2) && value["activeConversationID"].is_null() {
            let empty = Self::empty();
            let active = empty.id.clone();
            sessions.push(empty);
            return Ok(History {
                version: 1,
                active,
                sessions,
            });
        }
        let active = value["activeConversationID"]
            .as_str()
            .or_else(|| value["activeSessionID"].as_str())
            .or_else(|| value["activeSessionId"].as_str())
            .unwrap_or(&sessions[0].id)
            .to_string();
        Ok(History {
            version: 1,
            active,
            sessions,
        })
    }
    pub fn active_id(&self) -> String {
        self.history.active.clone()
    }
    pub fn contains(&self, id: &str) -> bool {
        self.history.sessions.iter().any(|session|session.id==id)
    }
    pub fn active(&self) -> &Conversation {
        self.history
            .sessions
            .iter()
            .find(|s| s.id == self.history.active)
            .expect("active conversation invariant")
    }
    pub fn list(&self) -> Value {
        let mut sessions = self.history.sessions.iter().collect::<Vec<_>>();
        // RFC3339 strings with different UTC offsets do not sort by instant.
        // Stable sorting also keeps imported order for ties/unknown dates.
        sessions.sort_by_cached_key(|session| {
            std::cmp::Reverse(
                chrono::DateTime::parse_from_rfc3339(&session.updated_at)
                    .ok()
                    .map(|date| date.with_timezone(&chrono::Utc)),
            )
        });
        json!(sessions.iter().map(|s|json!({"id":s.id,"title":s.title,"updated_at":s.updated_at,"messages":s.messages.len(),"task_ids":s.task_ids})).collect::<Vec<_>>())
    }
    pub fn select(&mut self, id: &str) -> Result<()> {
        if !self.history.sessions.iter().any(|s| s.id == id) {
            bail!("Unknown conversation");
        }
        self.history.active = id.into();
        self.save()
    }
    pub fn new_conversation(&mut self) -> Result<String> {
        let session = Self::empty();
        let id = session.id.clone();
        self.history.active = id.clone();
        self.history.sessions.push(session);
        self.save()?;
        Ok(id)
    }
    pub fn delete(&mut self, id: &str) -> Result<()> {
        self.history.sessions.retain(|s| s.id != id);
        if self.history.sessions.is_empty() {
            self.history.sessions.push(Self::empty());
        }
        if self.history.active == id {
            self.history.active = self.history.sessions.last().unwrap().id.clone();
        }
        self.save()
    }
    pub fn append(
        &mut self,
        conversation_id: &str,
        role: &str,
        text: &str,
        citations: Vec<crate::types::Citation>,
    ) -> Result<()> {
        // Sanitize before truncating a title; truncating a token first could
        // leave a recognizable fragment below the provider-pattern threshold.
        let text = crate::privacy::sanitize(text);
        let citations = sanitize_citation_titles(citations);
        let session = self
            .history
            .sessions
            .iter_mut()
            .find(|s| s.id == conversation_id)
            .context("Conversation no longer exists")?;
        let now = chrono::Utc::now().to_rfc3339();
        session.updated_at = now.clone();
        if role == "user" && session.messages.is_empty() {
            session.title = text.chars().take(60).collect();
        }
        session.messages.push(Message {
            id: uuid::Uuid::new_v4().to_string(),
            role: role.into(),
            text,
            timestamp: now,
            citations,
        });
        self.save()
    }
    pub fn attach_task(&mut self, conversation_id: &str, task_id: &str) -> Result<()> {
        if let Some(session) = self
            .history
            .sessions
            .iter_mut()
            .find(|s| s.id == conversation_id)
        {
            if !session.task_ids.iter().any(|id| id == task_id) {
                session.task_ids.push(task_id.into());
                self.save()?;
            }
        }
        Ok(())
    }
    pub fn conversation_for_task(&self, id: &str) -> Option<String> {
        self.history
            .sessions
            .iter()
            .find(|s| s.task_ids.iter().any(|t| t == id))
            .map(|s| s.id.clone())
    }
    fn save(&self) -> Result<()> {
        crate::storage::atomic_json(&self.path, &self.history)
    }
}
fn sanitize_conversation(conversation: &mut Conversation) {
    conversation.title = crate::privacy::sanitize(&conversation.title);
    for message in &mut conversation.messages {
        message.text = crate::privacy::sanitize(&message.text);
        for citation in &mut message.citations {
            citation.title = crate::privacy::sanitize(&citation.title);
        }
    }
}
fn sanitize_citation_titles(
    mut citations: Vec<crate::types::Citation>,
) -> Vec<crate::types::Citation> {
    for citation in &mut citations {
        citation.title = crate::privacy::sanitize(&citation.title);
    }
    citations
}
fn legacy_date(value: &Value) -> String {
    if let Some(text) = value.as_str() {
        return text.into();
    }
    let seconds = value.as_f64().unwrap_or(0.0) + 978_307_200.0;
    chrono::DateTime::from_timestamp(seconds as i64, 0)
        .map(|d| d.to_rfc3339())
        .unwrap_or_else(|| chrono::Utc::now().to_rfc3339())
}

#[cfg(test)]
mod tests {
    use super::*;
    struct TemporaryHistory(PathBuf);
    impl TemporaryHistory {
        fn new() -> Self {
            let path =
                std::env::temp_dir().join(format!("doppiko-history-{}", uuid::Uuid::new_v4()));
            std::fs::create_dir(&path).unwrap();
            Self(path)
        }
    }
    impl Drop for TemporaryHistory {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
    #[test]
    fn legacy_unicode_chats_and_exact_memory_survive_import_without_overwrite() {
        let root = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        std::fs::create_dir_all(&root).unwrap();
        let old = json!({"sessions":[{"id":"one","title":"Проект","date":0,"messages":[{"id":"m","role":"user","text":"Текст\n  с пробелами 👋","timestamp":0}],"memory":{"edits":[{"before":"  original\n"}]}}],"activeSessionID":"one"});
        let encoded = serde_json::to_vec(&old).unwrap();
        std::fs::write(root.join("history.json"), &encoded).unwrap();
        let history = Conversations::open(&root).unwrap();
        assert_eq!(history.active_id(), "one");
        assert_eq!(history.active().messages[0].text, "Текст\n  с пробелами 👋");
        assert_eq!(
            history.active().legacy_memory["edits"][0]["before"],
            "  original\n"
        );
        assert_eq!(std::fs::read(root.join("history.json")).unwrap(), encoded);
        std::fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn legacy_v2_blank_selection_stays_blank_and_redacts_only_prose() {
        let root = TemporaryHistory::new();
        let secret = "ghp_0123456789abcdefghijklmnop";
        let before = format!("  token={secret}\nkeep exact edit backup 🙂  ");
        let path = "/Users/example/API_KEY=literal-folder/source.txt";
        let legacy = json!({"version":2,"activeConversationID":null,"sessions":[{
            "id":"old-chat","title":format!("Title {secret}"),"date":"2020-01-01T00:00:00Z",
            "messages":[{"id":"m","role":"user","text":"  password='секрет🙂'\n  whitespace stays\r\n","timestamp":0}],
            "memory":{"edits":[{"before":before,"path":path}]}
        }]});
        let encoded = serde_json::to_vec(&legacy).unwrap();
        std::fs::write(root.0.join("history.json"), &encoded).unwrap();
        let store = Conversations::open(&root.0).unwrap();
        assert_ne!(store.active_id(), "old-chat");
        assert!(store.active().messages.is_empty());
        let old = store
            .history
            .sessions
            .iter()
            .find(|s| s.id == "old-chat")
            .unwrap();
        assert_eq!(old.title, "Title [REDACTED]");
        assert_eq!(
            old.messages[0].text,
            "  password='[REDACTED]'\n  whitespace stays\r\n"
        );
        assert_eq!(old.legacy_memory["edits"][0]["before"], before);
        assert_eq!(old.legacy_memory["edits"][0]["path"], path);
        assert_eq!(std::fs::read(root.0.join("history.json")).unwrap(), encoded);
        assert!(
            Conversations::open(&root.0)
                .unwrap()
                .active()
                .messages
                .is_empty()
        );
    }
    #[test]
    fn legacy_v1_selection_and_v2_empty_history_keep_their_invariants() {
        for legacy in [
            json!({"version":1,"sessions":[{"id":"first","title":"Saved","date":0,"messages":[]}]}),
            json!({"version":2,"activeConversationID":null,"sessions":[]}),
        ] {
            let root = TemporaryHistory::new();
            std::fs::write(
                root.0.join("history.json"),
                serde_json::to_vec(&legacy).unwrap(),
            )
            .unwrap();
            let store = Conversations::open(&root.0).unwrap();
            assert_eq!(store.history.sessions.len(), 1);
            if legacy["version"] == 1 {
                assert_eq!(store.active_id(), "first");
            } else {
                assert!(store.active().messages.is_empty());
            }
        }
    }
    #[test]
    fn existing_rust_history_is_scrubbed_without_changing_ids_or_exact_backups() {
        let root = TemporaryHistory::new();
        let backup = "password=do-not-change-the-native-undo-bytes\n";
        let value = json!({"version":1,"active":"saved","sessions":[{
            "id":"saved","title":"API_KEY=title-secret","updated_at":"2026-01-01T00:00:00Z",
            "messages":[{"id":"m","role":"assistant","text":"Authorization: Bearer abcdefghijklmnop","timestamp":"2026-01-01T00:00:00Z","citations":[{"title":"token=citation-secret","url":"https://example.com/exact/source?q=one%20two"}]}],
            "task_ids":["task-reference"],"legacy_memory":{"before":backup}
        }]});
        std::fs::write(
            root.0.join("conversations.json"),
            serde_json::to_vec(&value).unwrap(),
        )
        .unwrap();
        let store = Conversations::open(&root.0).unwrap();
        assert_eq!(store.active().title, "API_KEY=[REDACTED]");
        assert_eq!(
            store.active().messages[0].text,
            "Authorization: Bearer [REDACTED]"
        );
        assert_eq!(
            store.active().messages[0].citations[0].title,
            "token=[REDACTED]"
        );
        assert_eq!(
            store.active().messages[0].citations[0].url,
            "https://example.com/exact/source?q=one%20two"
        );
        assert_eq!(store.active().task_ids, vec!["task-reference"]);
        assert_eq!(store.active().legacy_memory["before"], backup);
        let persisted: Value =
            serde_json::from_slice(&std::fs::read(root.0.join("conversations.json")).unwrap())
                .unwrap();
        assert_eq!(
            persisted["sessions"][0]["messages"][0]["text"],
            "Authorization: Bearer [REDACTED]"
        );
        assert_eq!(persisted["sessions"][0]["legacy_memory"]["before"], backup);
    }
    #[test]
    fn append_redacts_before_title_truncation_and_preserves_nonsecret_text() {
        let root = TemporaryHistory::new();
        let mut store = Conversations::open(&root.0).unwrap();
        let id = store.active_id();
        let prefix = "x".repeat(40);
        let text =
            format!("{prefix} sk-proj-0123456789abcdefghijklmnopqrstuv\n  original spacing 🙂\r\n");
        store.append(&id, "user", &text, vec![]).unwrap();
        assert_eq!(
            store.active().title,
            format!("{prefix} [REDACTED]\n  origin")
        );
        assert_eq!(store.active().title.chars().count(), 60);
        assert_eq!(
            store.active().messages[0].text,
            format!("{prefix} [REDACTED]\n  original spacing 🙂\r\n")
        );
        let ordinary =
            "Token budget: 4000. Basic Authentication is enabled.\n\tKeep Unicode e\u{301}.";
        store.append(&id, "assistant", ordinary, vec![]).unwrap();
        assert_eq!(store.active().messages[1].text, ordinary);
    }
    #[test]
    fn history_order_uses_instants_and_updated_old_chats_move_to_top() {
        let root = TemporaryHistory::new();
        let sessions = [
            ("earlier", "2026-01-01T12:00:00+14:00"),
            ("later", "2026-01-01T01:00:00Z"),
            ("unknown", "not a timestamp"),
        ]
        .into_iter()
        .map(|(id, date)| json!({"id":id,"title":id,"updated_at":date,"messages":[]}))
        .collect::<Vec<_>>();
        std::fs::write(
            root.0.join("conversations.json"),
            serde_json::to_vec(&json!({"version":1,"active":"earlier","sessions":sessions}))
                .unwrap(),
        )
        .unwrap();
        let mut store = Conversations::open(&root.0).unwrap();
        let list = store.list();
        assert_eq!(list[0]["id"], "later");
        assert_eq!(list[1]["id"], "earlier");
        assert_eq!(list[2]["id"], "unknown");
        store
            .append("earlier", "user", "A new message", vec![])
            .unwrap();
        assert_eq!(store.list()[0]["id"], "earlier");
        assert_eq!(store.history.sessions[1].updated_at, "2026-01-01T01:00:00Z");
    }
}
