use super::state::TaskState;
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

const MAX_LINE: u64 = 2 * 1024 * 1024;
const MAX_JOURNAL: u64 = 256 * 1024 * 1024;
const COMPACT_AT: u64 = 8 * 1024 * 1024;
struct WriterState {
    // Runtime-only ownership closes the artifact-write/checkpoint gap. The
    // writer barrier protects registration, commit release, Drop and GC alike.
    artifact_pins: BTreeMap<uuid::Uuid, BTreeSet<PathBuf>>,
}
static WRITER: Mutex<WriterState> = Mutex::new(WriterState {
    artifact_pins: BTreeMap::new(),
});

#[derive(Serialize, Deserialize)]
struct Entry {
    version: u32,
    sequence: u64,
    event: String,
    state: TaskState,
}

pub struct Journal {
    directory: PathBuf,
    artifacts: PathBuf,
    owner: uuid::Uuid,
}

impl Journal {
    pub fn new(support: &Path) -> Self {
        Self {
            directory: support.join("Agent/tasks"),
            artifacts: support.join("Agent/artifacts"),
            owner: uuid::Uuid::new_v4(),
        }
    }
    pub fn append(&self, state: &mut TaskState, event: &str) -> Result<()> {
        let mut writer = WRITER.lock().unwrap_or_else(|p| p.into_inner());
        self.prepare()?;
        validate_id(&state.id)?;
        self.ensure_scope(state.conversation_id.as_deref())?;
        state.sanitize_narrative();
        state.updated_at = chrono::Utc::now().to_rfc3339();
        let path = self.directory.join(format!("{}.jsonl", state.id));
        state.event_sequence = state.event_sequence.saturating_add(1);
        let entry = Entry {
            version: 1,
            sequence: state.event_sequence,
            event: event.into(),
            state: state.clone(),
        };
        let mut bytes = serde_json::to_vec(&entry)?;
        if bytes.len() as u64 > MAX_LINE {
            bail!("Task checkpoint exceeds the storage bound; no action was dispatched")
        }
        bytes.push(b'\n');
        // Each line is a complete durable checkpoint, including unresolved
        // mutations. Atomic compaction bounds disk use during multi-hour play
        // without losing pending effects or imposing a task lifetime limit.
        if fs::metadata(&path).map(|m| m.len()).unwrap_or(0) + bytes.len() as u64 > COMPACT_AT {
            crate::storage::atomic_bytes(&path, &bytes)?;
            self.release_committed_pins(&entry.state, &mut writer)?;
            self.collect_unreferenced_artifacts(&writer)?;
            return Ok(());
        }
        let existed = path.exists();
        let mut options = OpenOptions::new();
        options.create(true).append(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        if existed {
            self.repair_tail(&path)?;
        }
        let mut file = options
            .open(&path)
            .context("Cannot persist the task before dispatch")?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        if !existed {
            File::open(&self.directory)?.sync_all()?;
        }
        self.release_committed_pins(&entry.state, &mut writer)?;
        Ok(())
    }
    fn release_committed_pins(&self, state: &TaskState, writer: &mut WriterState) -> Result<()> {
        let Some(pins) = writer.artifact_pins.get_mut(&self.owner) else {
            return Ok(());
        };
        let mut referenced = BTreeSet::new();
        collect_ids(&serde_json::to_value(state)?, &mut referenced);
        pins.retain(|path| {
            !path
                .file_stem()
                .and_then(|name| name.to_str())
                .is_some_and(|id| referenced.contains(id))
        });
        if pins.is_empty() {
            writer.artifact_pins.remove(&self.owner);
        }
        Ok(())
    }
    fn repair_tail(&self, path: &Path) -> Result<()> {
        use std::io::{Seek, SeekFrom};
        let mut file = OpenOptions::new().read(true).write(true).open(path)?;
        let length = file.metadata()?.len();
        if length == 0 {
            return Ok(());
        }
        file.seek(SeekFrom::End(-1))?;
        let mut last = [0];
        file.read_exact(&mut last)?;
        if last[0] == b'\n' {
            return Ok(());
        }
        let mut end = length;
        while end > 0 {
            let start = end.saturating_sub(8192);
            file.seek(SeekFrom::Start(start))?;
            let mut block = vec![0; (end - start) as usize];
            file.read_exact(&mut block)?;
            if let Some(index) = block.iter().rposition(|b| *b == b'\n') {
                file.set_len(start + index as u64 + 1)?;
                file.sync_all()?;
                return Ok(());
            }
            end = start;
        }
        bail!("The task journal has no committed checkpoint; refusing to replace it")
    }
    pub fn load(&self, id: &str) -> Result<TaskState> {
        let state = self.load_raw(id)?;
        self.ensure_scope(state.conversation_id.as_deref())?;
        Ok(state)
    }
    fn load_raw(&self, id: &str) -> Result<TaskState> {
        validate_id(id)?;
        let path = self.directory.join(format!("{id}.jsonl"));
        let file = File::open(&path)?;
        if file.metadata()?.len() > MAX_JOURNAL + MAX_LINE {
            bail!("Task journal exceeds its supported storage bound")
        }
        let mut reader = BufReader::new(file);
        let mut latest = None;
        loop {
            let mut line = Vec::new();
            let n = reader
                .by_ref()
                .take(MAX_LINE + 2)
                .read_until(b'\n', &mut line)?;
            if n == 0 {
                break;
            }
            if line.len() as u64 > MAX_LINE + 1 {
                bail!("Oversized task checkpoint")
            }
            if line.last() != Some(&b'\n') {
                break;
            } // Crash-torn tail: last committed line remains authoritative.
            let entry: Entry = serde_json::from_slice(&line)
                .context("Task journal is corrupt; automatic replay is disabled")?;
            if entry.version != 1 || entry.state.id != id {
                bail!("Unsupported or mismatched task journal")
            }
            latest = Some(entry.state);
        }
        latest.context("No complete task checkpoint was committed")
    }
    pub fn tasks(&self) -> Result<Vec<TaskState>> {
        if !self.directory.exists() {
            return Ok(vec![]);
        }
        let mut tasks = Vec::new();
        for entry in fs::read_dir(&self.directory)? {
            let path = entry?.path();
            if path.extension().and_then(|s| s.to_str()) != Some("jsonl") {
                continue;
            }
            let Some(id) = path.file_stem().and_then(|s| s.to_str()) else {
                continue;
            };
            let state = self.load_raw(id)?;
            if self.ensure_scope(state.conversation_id.as_deref()).is_ok() {
                tasks.push(state);
            }
        }
        tasks.sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
        Ok(tasks)
    }
    pub fn artifact(&self, value: &Value) -> Result<String> {
        self.artifact_scoped(value, None)
    }
    pub fn artifact_scoped(&self, value: &Value, conversation: Option<&str>) -> Result<String> {
        let mut writer = WRITER.lock().unwrap_or_else(|p| p.into_inner());
        self.ensure_scope(conversation)?;
        self.prepare()?;
        let bytes = serde_json::to_vec(value)?;
        if bytes.len() > 24 * 1024 * 1024 {
            bail!("Artifact exceeds the local storage bound")
        }
        let id = format!("{:x}", Sha256::digest(&bytes));
        let path = self.artifacts.join(format!("{id}.json"));
        if !path.exists() {
            let temporary = self.artifacts.join(format!("{}.tmp", uuid::Uuid::new_v4()));
            let mut opts = OpenOptions::new();
            opts.write(true).create_new(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.mode(0o600);
            }
            let mut file = opts.open(&temporary)?;
            file.write_all(&bytes)?;
            file.sync_all()?;
            fs::rename(&temporary, &path)?;
            File::open(&self.artifacts)?.sync_all()?;
        }
        // Normalize directory aliases (such as /var -> /private/var) so a
        // second Journal addressing the same store sees this pin during GC.
        let pinned_path = self.artifacts.canonicalize()?.join(format!("{id}.json"));
        writer
            .artifact_pins
            .entry(self.owner)
            .or_default()
            .insert(pinned_path);
        Ok(id)
    }
    fn scope_path(&self, id: &str) -> PathBuf {
        self.directory
            .parent()
            .unwrap()
            .join("deleted-conversations")
            .join(format!("{:x}.json", Sha256::digest(id.as_bytes())))
    }
    fn ensure_scope(&self, conversation: Option<&str>) -> Result<()> {
        if conversation.is_some_and(|id| self.scope_path(id).exists()) {
            bail!("This conversation was deleted; its task cannot be resumed")
        }
        Ok(())
    }
    pub fn forget_conversation(&self, conversation: &str) -> Result<()> {
        let writer = WRITER.lock().unwrap_or_else(|p| p.into_inner());
        self.prepare()?;
        // Persist the fence before removal so an already-cancelled worker
        // cannot recreate the deleted conversation after this method returns.
        crate::storage::atomic_json(
            &self.scope_path(conversation),
            &serde_json::json!({"version":1,"deleted_at":chrono::Utc::now().to_rfc3339()}),
        )?;
        for entry in fs::read_dir(&self.directory)? {
            let path = entry?.path();
            if path.extension().and_then(|s| s.to_str()) != Some("jsonl") {
                continue;
            }
            let Some(id) = path.file_stem().and_then(|s| s.to_str()) else {
                continue;
            };
            if let Ok(state) = self.load_raw(id) {
                if state.conversation_id.as_deref() == Some(conversation) {
                    fs::remove_file(path)?;
                }
            }
        }
        File::open(&self.directory)?.sync_all()?;
        self.collect_unreferenced_artifacts(&writer)
    }
    fn collect_unreferenced_artifacts(&self, writer: &WriterState) -> Result<()> {
        let mut referenced = std::collections::BTreeSet::new();
        for entry in fs::read_dir(&self.directory)? {
            let path = entry?.path();
            if path.extension().and_then(|s| s.to_str()) != Some("jsonl") {
                continue;
            }
            let Some(id) = path.file_stem().and_then(|s| s.to_str()) else {
                continue;
            };
            // On damaged input skip GC rather than risk deleting evidence
            // needed by another surviving task.
            let Ok(state) = self.load_raw(id) else {
                return Ok(());
            };
            collect_ids(&serde_json::to_value(state)?, &mut referenced);
        }
        let artifact_root = self.artifacts.canonicalize()?;
        for entry in fs::read_dir(&self.artifacts)? {
            let entry = entry?;
            let path = entry.path();
            let Some(id) = path.file_stem().and_then(|s| s.to_str()) else {
                continue;
            };
            if path.extension().and_then(|s| s.to_str()) == Some("json")
                && id.len() == 64
                && id.bytes().all(|b| b.is_ascii_hexdigit())
                && entry.file_type()?.is_file()
                && !referenced.contains(id)
                && !writer
                    .artifact_pins
                    .values()
                    .any(|pins| pins.contains(&artifact_root.join(format!("{id}.json"))))
            {
                fs::remove_file(&path)?;
            }
        }
        File::open(&self.artifacts)?.sync_all()?;
        Ok(())
    }
    pub fn read_artifact(&self, id: &str) -> Result<Value> {
        if id.len() != 64 || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
            bail!("Invalid artifact identifier")
        }
        let file = File::open(self.artifacts.join(format!("{id}.json")))?;
        if file.metadata()?.len() > 24 * 1024 * 1024 {
            bail!("Artifact exceeds its storage bound")
        }
        Ok(serde_json::from_reader(file)?)
    }
    fn prepare(&self) -> Result<()> {
        fs::create_dir_all(&self.directory)?;
        fs::create_dir_all(&self.artifacts)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&self.directory, fs::Permissions::from_mode(0o700))?;
            fs::set_permissions(&self.artifacts, fs::Permissions::from_mode(0o700))?;
        }
        Ok(())
    }
}
impl Drop for Journal {
    fn drop(&mut self) {
        // Unused artifacts become eligible for the next ordinary GC. No age
        // grace, disk pin file, or task lifetime limit is involved.
        let mut writer = WRITER.lock().unwrap_or_else(|p| p.into_inner());
        writer.artifact_pins.remove(&self.owner);
    }
}
fn collect_ids(value: &Value, ids: &mut std::collections::BTreeSet<String>) {
    match value {
        Value::String(s) if s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()) => {
            ids.insert(s.clone());
        }
        Value::Object(map) => {
            for v in map.values() {
                collect_ids(v, ids)
            }
        }
        Value::Array(a) => {
            for v in a {
                collect_ids(v, ids)
            }
        }
        _ => {}
    }
}
fn validate_id(id: &str) -> Result<()> {
    uuid::Uuid::parse_str(id).context("Invalid task identifier")?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    struct TemporaryStore(PathBuf);
    impl TemporaryStore {
        fn new() -> Self {
            Self(
                std::env::temp_dir()
                    .join(format!("doppiko-artifact-pins-{}", uuid::Uuid::new_v4())),
            )
        }
    }
    impl Drop for TemporaryStore {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    #[test]
    fn in_flight_artifact_survives_other_forget_and_compaction_then_becomes_durable() {
        let root = TemporaryStore::new();
        let owner = Journal::new(&root.0);
        // Address the same directory through a canonical spelling to cover
        // macOS's /var and /private/var aliases in the global pin registry.
        owner.prepare().unwrap();
        let other = Journal::new(&root.0.canonicalize().unwrap());
        let mut a = TaskState::new(uuid::Uuid::new_v4().to_string(), "first".into());
        a.conversation_id = Some("a".into());
        owner.append(&mut a, "before_observation").unwrap();
        let artifact = owner
            .artifact_scoped(
                &serde_json::json!({"observation":"new evidence"}),
                Some("a"),
            )
            .unwrap();
        a.snapshot_artifact = Some(artifact.clone()); // Not durably appended yet.
        other.forget_conversation("unrelated_deleted_chat").unwrap();
        assert!(owner.read_artifact(&artifact).is_ok());
        let mut b = TaskState::new(uuid::Uuid::new_v4().to_string(), "other task".into());
        b.conversation_id = Some("b".into());
        other.append(&mut b, "first").unwrap();
        OpenOptions::new()
            .write(true)
            .open(other.directory.join(format!("{}.jsonl", b.id)))
            .unwrap()
            .set_len(COMPACT_AT + 1)
            .unwrap();
        other.append(&mut b, "compacted").unwrap();
        assert!(owner.read_artifact(&artifact).is_ok());
        owner.append(&mut a, "observation_committed").unwrap();
        assert!(
            !WRITER
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .artifact_pins
                .contains_key(&owner.owner)
        );
        drop(owner);
        other.forget_conversation("another_deleted_chat").unwrap();
        assert_eq!(
            other.load(&a.id).unwrap().snapshot_artifact.as_deref(),
            Some(artifact.as_str())
        );
        assert!(other.read_artifact(&artifact).is_ok());
    }
    #[test]
    fn shared_unused_pins_are_released_per_owner_and_collectable_after_drop() {
        let root = TemporaryStore::new();
        let collector = Journal::new(&root.0);
        let first = Journal::new(&root.0);
        let second = Journal::new(&root.0);
        let value = serde_json::json!({"uncommitted":"shared exact value"});
        let artifact = first.artifact(&value).unwrap();
        assert_eq!(second.artifact(&value).unwrap(), artifact);
        drop(first);
        collector.forget_conversation("deleted-one").unwrap();
        assert!(collector.read_artifact(&artifact).is_ok());
        drop(second);
        collector.forget_conversation("deleted-two").unwrap();
        assert!(collector.read_artifact(&artifact).is_err());
    }
    #[test]
    fn failed_checkpoint_does_not_release_its_artifact_pin() {
        let root = TemporaryStore::new();
        let owner = Journal::new(&root.0);
        let collector = Journal::new(&root.0);
        let artifact = owner
            .artifact(&serde_json::json!({"not_yet_durable":true}))
            .unwrap();
        let mut state = TaskState::new(
            uuid::Uuid::new_v4().to_string(),
            "x".repeat(MAX_LINE as usize),
        );
        state.snapshot_artifact = Some(artifact.clone());
        assert!(owner.append(&mut state, "oversized_checkpoint").is_err());
        collector.forget_conversation("unrelated").unwrap();
        assert!(collector.read_artifact(&artifact).is_ok());
        drop(owner);
        collector.forget_conversation("unrelated-again").unwrap();
        assert!(collector.read_artifact(&artifact).is_err());
    }
    #[test]
    fn deleted_scope_is_fenced_and_unshared_artifacts_are_purged() {
        let root = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        let journal = Journal::new(&root);
        let mut a = TaskState::new(uuid::Uuid::new_v4().to_string(), "first".into());
        a.conversation_id = Some("a".into());
        let mut b = TaskState::new(uuid::Uuid::new_v4().to_string(), "second".into());
        b.conversation_id = Some("b".into());
        let old = journal
            .artifact_scoped(&serde_json::json!({"owned":"a"}), Some("a"))
            .unwrap();
        a.snapshot_artifact = Some(old.clone());
        let keep = journal
            .artifact_scoped(&serde_json::json!({"owned":"b"}), Some("b"))
            .unwrap();
        b.snapshot_artifact = Some(keep.clone());
        journal.append(&mut a, "created").unwrap();
        journal.append(&mut b, "created").unwrap();
        journal.forget_conversation("a").unwrap();
        assert!(journal.load(&a.id).is_err());
        assert!(journal.append(&mut a, "late_cancelled_worker").is_err());
        assert!(
            journal
                .artifact_scoped(&serde_json::json!({"late":true}), Some("a"))
                .is_err()
        );
        assert!(journal.read_artifact(&old).is_err());
        assert!(journal.read_artifact(&keep).is_ok());
        assert_eq!(journal.tasks().unwrap().len(), 1);
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn long_running_journal_compacts_with_unknown_invocation_intact() {
        let root = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        let journal = Journal::new(&root);
        let mut state = TaskState::new(
            uuid::Uuid::new_v4().to_string(),
            "Play this game for 4 hours".into(),
        );
        state.reconciliation_required = true;
        state.unresolved.push(super::super::state::Invocation {
            call: crate::types::ToolCall {
                id: "pending".into(),
                name: "game_input".into(),
                arguments: serde_json::json!({"action":"perform"}),
            },
            step: None,
            request_id: "request".into(),
            mutation: true,
        });
        // Simulate a full append journal with one valid prior checkpoint and
        // an interrupted tail, without spending hours on clock sleeps.
        journal.append(&mut state, "first").unwrap();
        let path = journal.directory.join(format!("{}.jsonl", state.id));
        OpenOptions::new()
            .write(true)
            .open(&path)
            .unwrap()
            .set_len(COMPACT_AT + 1)
            .unwrap();
        journal.append(&mut state, "compacted").unwrap();
        assert!(fs::metadata(&path).unwrap().len() < MAX_LINE);
        let loaded = journal.load(&state.id).unwrap();
        assert_eq!(loaded.game.duration_seconds, Some(14_400.0));
        assert_eq!(loaded.unresolved[0].call.id, "pending");
        assert!(loaded.reconciliation_required);
        assert_eq!(loaded.event_sequence, 2);
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn torn_tail_keeps_last_durable_checkpoint() {
        let root = std::env::temp_dir().join(format!("doppiko-journal-{}", uuid::Uuid::new_v4()));
        let journal = Journal::new(&root);
        let mut state = TaskState::new(uuid::Uuid::new_v4().to_string(), "original".into());
        journal.append(&mut state, "created").unwrap();
        let mut file = OpenOptions::new()
            .append(true)
            .open(root.join(format!("Agent/tasks/{}.jsonl", state.id)))
            .unwrap();
        file.write_all(b"{\"state\":").unwrap();
        assert_eq!(
            journal.load(&state.id).unwrap().original_request,
            "original"
        );
        journal.append(&mut state, "recovered").unwrap();
        assert_eq!(journal.load(&state.id).unwrap().event_sequence, 2);
        fs::remove_dir_all(root).unwrap();
    }
}
