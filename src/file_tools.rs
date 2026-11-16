use crate::types::{ToolCall, ToolContext, ToolResult, ToolStatus};
use anyhow::{Context, Result, anyhow, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::CString;
use std::fs::{self, File, Metadata, OpenOptions};
use std::io::Write;
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Mutex};
use tokio_util::sync::CancellationToken;

#[derive(Clone)]
pub struct FileTools {
    roots: Arc<BTreeMap<String, PathBuf>>,
    journal: PathBuf,
    lane: Arc<Mutex<()>>,
    #[cfg(test)]
    transfer_test: Arc<Mutex<TransferTest>>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    action: String,
    #[serde(default = "desktop")]
    location: String,
    #[serde(default)]
    path: String,
    #[serde(default)]
    paths: Vec<String>,
    #[serde(
        default,
        rename = "destinationLocation",
        alias = "destination_location"
    )]
    destination_location: Option<String>,
    #[serde(default, rename = "destinationFolder", alias = "destination_folder")]
    destination_folder: String,
    #[serde(
        default,
        rename = "createDestinationFolder",
        alias = "create_destination_folder"
    )]
    create_destination_folder: bool,
    #[serde(default, rename = "transactionID", alias = "transaction_id")]
    transaction_id: Option<String>,
    #[serde(default)]
    offset: usize,
    #[serde(default = "page_size")]
    limit: usize,
}
fn desktop() -> String {
    "desktop".into()
}
fn page_size() -> usize {
    50
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
struct Identity {
    device: u64,
    inode: u64,
    kind: u32,
    mode: u32,
    size: u64,
    #[serde(alias = "modifiedSeconds")]
    modified: i64,
    #[serde(alias = "modifiedNanos")]
    modified_ns: i64,
    #[serde(alias = "changedSeconds")]
    changed: i64,
    #[serde(alias = "changedNanos")]
    changed_ns: i64,
}
impl Identity {
    fn same_entry(&self, other: &Self) -> bool {
        self.device == other.device && self.inode == other.inode && self.kind == other.kind
    }
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
struct Fingerprint {
    identity: Identity,
    #[serde(alias = "treeSignature")]
    tree_signature: String,
    descendants: u64,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
struct MovePlan {
    #[serde(alias = "sourceLocation")]
    source_location: String,
    #[serde(alias = "sourceRelative")]
    source_relative: String,
    #[serde(alias = "destinationLocation")]
    destination_location: String,
    #[serde(alias = "destinationRelative")]
    destination_relative: String,
    #[serde(alias = "sourcePath")]
    source_path: PathBuf,
    #[serde(alias = "destinationPath")]
    destination_path: PathBuf,
    before: Fingerprint,
    after: Option<Fingerprint>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    transfer: Option<Transfer>,
}
/// The original inode is retained on its original volume until every entry in
/// the batch has been published. Recovery only inspects these records; it never
/// replays an interrupted copy, rename, or deletion.
#[derive(Clone, Debug, Serialize, Deserialize)]
struct Transfer {
    phase: String,
    staging: PathBuf,
    backup: PathBuf,
    staging_identity: Option<Identity>,
    copied: Option<Fingerprint>,
    retired: Option<Fingerprint>,
    proof: Option<String>,
}
#[cfg(test)]
#[derive(Default)]
struct TransferTest {
    force_copy: bool,
    fail_phase: Option<String>,
    cancel_phase: Option<String>,
    hook: Option<Arc<dyn Fn(&str, usize, &MovePlan) + Send + Sync>>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
struct Transaction {
    id: String,
    #[serde(default)]
    conversation_id: Option<String>,
    kind: String,
    state: String,
    #[serde(alias = "createdAt", deserialize_with = "deserialize_timestamp")]
    created_at: String,
    plans: Vec<MovePlan>,
}
#[derive(Default, Serialize, Deserialize)]
struct MoveJournal {
    #[serde(default = "version")]
    version: u32,
    #[serde(default)]
    transactions: Vec<Transaction>,
}
fn version() -> u32 {
    1
}

impl FileTools {
    pub fn new(support: PathBuf) -> Self {
        let home = std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| support.clone());
        let roots = BTreeMap::from([
            ("desktop".into(), home.join("Desktop")),
            ("documents".into(), home.join("Documents")),
            ("downloads".into(), home.join("Downloads")),
            ("workspace".into(), support.join("Workspace")),
        ]);
        Self::with_roots(support, roots)
    }
    pub fn with_roots(support: PathBuf, roots: BTreeMap<String, PathBuf>) -> Self {
        Self {
            roots: Arc::new(roots),
            journal: support.join("FileAgent/moves-rust-v1.json"),
            lane: Arc::new(Mutex::new(())),
            #[cfg(test)]
            transfer_test: Arc::new(Mutex::new(TransferTest::default())),
        }
    }
    pub fn schemas(&self) -> Vec<Value> {
        vec![json!({"type":"function","name":"file_action",
        "description":"Native file operations in Desktop, Documents, Downloads and Doppiko Workspace. List actual names and follow pagination. Create folders, move exact entries without overwriting, and undo unchanged completed moves by transactionID. Leaf symbolic links move as links; parent symbolic links are not traversed. Partial or interrupted transactions require inspection; never blindly repeat. No Trash, shell, arbitrary absolute paths or overwrites.",
        "parameters":{"type":"object","properties":{
            "action":{"type":"string","enum":["list","create_folder","move","undo_move"]},
            "location":{"type":"string","enum":["desktop","documents","downloads","workspace"]},
            "path":{"type":"string"},"paths":{"type":"array","minItems":1,"maxItems":100,"items":{"type":"string"}},
            "destinationLocation":{"type":"string","enum":["desktop","documents","downloads","workspace"]},
            "destinationFolder":{"type":"string"},"createDestinationFolder":{"type":"boolean"},
            "transactionID":{"type":"string"},"offset":{"type":"integer","minimum":0},"limit":{"type":"integer","minimum":50,"maximum":200}},
            "required":["action"],"additionalProperties":false}})]
    }

    pub async fn execute(&self, call: &ToolCall, context: &ToolContext) -> Result<ToolResult> {
        let this = self.clone();
        let call = call.clone();
        let cancel = context.cancel.clone();
        let conversation = context.conversation_id.clone();
        tokio::task::spawn_blocking(move||{
            let _guard=this.lane.lock().map_err(|_|anyhow!("File operation lane is unavailable"))?;
            let result=this.execute_scoped(&call,&cancel,conversation.as_deref());
            Ok(match result {
                Ok(result)=>result,
                Err(error)=>{
                    let denied=error.chain().filter_map(|e|e.downcast_ref::<std::io::Error>()).any(|e|e.kind()==std::io::ErrorKind::PermissionDenied);
                    let mut result=ToolResult::rejected(&call,error.to_string());
                    result.output=json!({"status":if denied{"needsFolderAccess"}else{"failed"},"message":error.to_string(),
                        "accessLocation":if denied{call.arguments["location"].as_str().unwrap_or("desktop")}else{""}});
                    result
                }
            })
        }).await.context("File operation worker stopped")?
    }

    #[cfg(test)]
    fn execute_sync(&self, call: &ToolCall, cancel: &CancellationToken) -> Result<ToolResult> {
        self.execute_scoped(call, cancel, None)
    }
    fn execute_scoped(
        &self,
        call: &ToolCall,
        cancel: &CancellationToken,
        conversation: Option<&str>,
    ) -> Result<ToolResult> {
        if call.name != "file_action" {
            return Ok(ToolResult::rejected(call, "Unsupported file tool"));
        }
        check_cancel(cancel)?;
        let request: Request = serde_json::from_value(call.arguments.clone())
            .context("Invalid file_action arguments")?;
        self.root(&request.location)?;
        let mut journal = self.load_journal()?;
        self.reconcile_pending(&mut journal, cancel)?;
        match request.action.as_str() {
            "list" => self.list(call, &request, &journal, cancel, conversation),
            "create_folder" => self.create_folder(call, &request, cancel),
            "move" => self.move_entries(call, &request, &mut journal, cancel, conversation),
            "undo_move" => self.undo(call, &request, &mut journal, cancel, conversation),
            _ => Ok(ToolResult::rejected(call, "Unsupported file action")),
        }
    }

    fn root(&self, location: &str) -> Result<PathBuf> {
        let configured = self
            .roots
            .get(location)
            .context("Unknown logical file location")?;
        if location == "workspace" && !configured.exists() {
            fs::create_dir_all(configured)?;
            private_directory(configured)?;
        }
        let root = fs::canonicalize(configured)
            .with_context(|| format!("Cannot access the {location} folder"))?;
        if !fs::metadata(&root)?.is_dir() {
            bail!("The logical root is not a folder")
        }
        Ok(root)
    }
    fn entry(
        &self,
        location: &str,
        relative: &str,
        allow_root: bool,
        allow_missing: bool,
    ) -> Result<PathBuf> {
        let components = relative_components(relative, allow_root)?;
        let root = self.root(location)?;
        let mut result = root.clone();
        for (index, component) in components.iter().enumerate() {
            result.push(component);
            if index + 1 < components.len() {
                match fs::symlink_metadata(&result) {
                    Ok(meta) if meta.file_type().is_symlink() => {
                        bail!("A parent symbolic link is not traversed")
                    }
                    Ok(meta) if !meta.is_dir() => bail!("A parent path is not a folder"),
                    Ok(_) => {}
                    Err(e) if allow_missing && e.kind() == std::io::ErrorKind::NotFound => {}
                    Err(e) => return Err(e.into()),
                }
            }
        }
        if !result.starts_with(&root) {
            bail!("The relative path leaves its selected location")
        }
        Ok(result)
    }
    fn folder(&self, location: &str, relative: &str) -> Result<PathBuf> {
        let path = self.entry(location, relative, true, false)?;
        let meta = fs::symlink_metadata(&path)?;
        if meta.file_type().is_symlink() || !meta.is_dir() {
            bail!("The requested folder is absent or a symbolic link")
        }
        Ok(path)
    }
    fn list(
        &self,
        call: &ToolCall,
        r: &Request,
        journal: &MoveJournal,
        cancel: &CancellationToken,
        conversation: Option<&str>,
    ) -> Result<ToolResult> {
        if !(50..=200).contains(&r.limit) {
            bail!("List page size must be between 50 and 200")
        }
        let folder = self.folder(&r.location, &r.path)?;
        let mut entries = vec![];
        for entry in fs::read_dir(folder)? {
            check_cancel(cancel)?;
            let entry = entry?;
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') {
                continue;
            }
            let meta = fs::symlink_metadata(entry.path())?;
            entries.push(json!({"name":name,"relativePath":if r.path.is_empty(){name.clone()}else{format!("{}/{}",r.path,name)},"isDirectory":meta.is_dir(),"isSymbolicLink":meta.file_type().is_symlink(),"size":meta.len()}));
        }
        entries.sort_by(|a, b| {
            b["isDirectory"]
                .as_bool()
                .cmp(&a["isDirectory"].as_bool())
                .then_with(|| {
                    a["name"]
                        .as_str()
                        .unwrap_or("")
                        .to_lowercase()
                        .cmp(&b["name"].as_str().unwrap_or("").to_lowercase())
                })
        });
        let total = entries.len();
        let start = r.offset.min(total);
        let mut page = vec![];
        let mut bytes = 2;
        for entry in entries.into_iter().skip(start).take(r.limit) {
            let length = serde_json::to_vec(&entry)?.len() + 1;
            if !page.is_empty() && bytes + length > 24_000 {
                break;
            }
            bytes += length;
            page.push(entry);
        }
        let end = start + page.len();
        let pending = journal
            .transactions
            .iter()
            .filter(|t| scope_matches(t, conversation))
            .filter(|t| matches!(t.state.as_str(), "pending" | "partial" | "unknown"))
            .map(|t| json!({"transactionID":t.id,"state":t.state,"plans":t.plans}))
            .collect::<Vec<_>>();
        let recent=journal.transactions.iter().rev().filter(|t|scope_matches(t,conversation)).take(4).map(|t|json!({"transactionID":t.id,"state":t.state,"kind":t.kind,"entryCount":t.plans.len()})).collect::<Vec<_>>();
        Ok(ToolResult::success(
            call,
            json!({"action":"list","status":"completed","entries":page,"totalCount":total,"nextOffset":if end<total{Some(end)}else{None},"pendingTransactions":pending,"recentTransactions":recent,
            "message":"Actual folder page listed. Pending transaction paths are historical native reports, not permission to repeat them. No user files changed."}),
        ))
    }
    fn create_folder(
        &self,
        call: &ToolCall,
        r: &Request,
        cancel: &CancellationToken,
    ) -> Result<ToolResult> {
        let target = self.entry(&r.location, &r.path, false, true)?;
        check_cancel(cancel)?;
        if let Ok(meta) = fs::symlink_metadata(&target) {
            if meta.file_type().is_symlink() || !meta.is_dir() {
                bail!("That path already exists and is not a plain folder")
            }
            return Ok(ToolResult::success(
                call,
                json!({"action":"create_folder","status":"completed","message":"The folder already exists; no files changed."}),
            ));
        }
        // Parent components have been checked; create one level at a time and
        // revalidate each boundary instead of following a newly inserted link.
        let root = self.root(&r.location)?;
        let mut current = root;
        for component in relative_components(&r.path, false)? {
            check_cancel(cancel)?;
            current.push(component);
            match fs::create_dir(&current) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(e) => return Err(e.into()),
            }
            let meta = fs::symlink_metadata(&current)?;
            if meta.file_type().is_symlink() || !meta.is_dir() {
                bail!("A folder boundary changed during creation")
            }
        }
        let mut result = ToolResult::success(
            call,
            json!({"action":"create_folder","status":"completed","message":"Folder created without moving, deleting or overwriting user entries."}),
        );
        result.mutated = true;
        Ok(result)
    }
    fn move_entries(
        &self,
        call: &ToolCall,
        r: &Request,
        journal: &mut MoveJournal,
        cancel: &CancellationToken,
        conversation: Option<&str>,
    ) -> Result<ToolResult> {
        if r.paths.is_empty() || r.paths.len() > 100 {
            bail!("Choose 1–100 exact source paths")
        }
        let destination_location = r.destination_location.as_deref().unwrap_or(&r.location);
        let destination = self.entry(
            destination_location,
            &r.destination_folder,
            true,
            r.create_destination_folder,
        )?;
        if let Ok(meta) = fs::symlink_metadata(&destination) {
            if meta.file_type().is_symlink() || !meta.is_dir() {
                bail!("The destination is not a plain folder")
            }
        } else if !r.create_destination_folder {
            bail!("The destination folder does not exist")
        }
        let mut plans = vec![];
        let mut sources = BTreeSet::new();
        let mut targets = BTreeSet::new();
        for relative in &r.paths {
            check_cancel(cancel)?;
            let source = self.entry(&r.location, relative, false, false)?;
            let before = fingerprint(&source, cancel)?;
            if !sources.insert((before.identity.device, before.identity.inode)) {
                bail!("The source list contains the same entry twice")
            }
            let name = source.file_name().context("A source name is required")?;
            let target = destination.join(name);
            if source == target {
                bail!("A source is already in the destination")
            }
            if before.identity.kind == libc::S_IFDIR as u32 && destination.starts_with(&source) {
                bail!("A folder cannot be moved into itself or its descendants")
            }
            if exists(&target)? {
                bail!(
                    "Destination already contains {}. Nothing was overwritten",
                    name.to_string_lossy()
                )
            }
            if !targets.insert(target.to_string_lossy().to_lowercase()) {
                bail!("Two source entries have the same destination name")
            }
            let destination_relative = if r.destination_folder.is_empty() {
                name.to_string_lossy().into_owned()
            } else {
                format!("{}/{}", r.destination_folder, name.to_string_lossy())
            };
            plans.push(MovePlan {
                source_location: r.location.clone(),
                source_relative: relative.clone(),
                destination_location: destination_location.into(),
                destination_relative,
                source_path: source,
                destination_path: target,
                before,
                after: None,
                transfer: None,
            });
        }
        for (index, a) in plans.iter().enumerate() {
            for b in plans.iter().skip(index + 1) {
                if a.source_path.starts_with(&b.source_path)
                    || b.source_path.starts_with(&a.source_path)
                {
                    bail!("Choose a folder or its contents, not overlapping paths")
                }
            }
        }
        let transaction = Transaction {
            id: uuid::Uuid::new_v4().to_string(),
            conversation_id: conversation.map(conversation_key),
            kind: "move".into(),
            state: "pending".into(),
            created_at: chrono::Utc::now().to_rfc3339(),
            plans,
        };
        self.apply(
            call,
            transaction,
            journal,
            r.create_destination_folder
                .then_some((destination_location, &r.destination_folder)),
            cancel,
        )
    }
    fn undo(
        &self,
        call: &ToolCall,
        r: &Request,
        journal: &mut MoveJournal,
        cancel: &CancellationToken,
        conversation: Option<&str>,
    ) -> Result<ToolResult> {
        let original = if let Some(id) = &r.transaction_id {
            journal
                .transactions
                .iter()
                .find(|t| &t.id == id && t.kind == "move" && scope_matches(t, conversation))
        } else {
            journal.transactions.iter().rev().find(|t| {
                t.kind == "move" && t.state == "completed" && scope_matches(t, conversation)
            })
        }
        .context("No completed move was found to undo")?
        .clone();
        if original.state != "completed" {
            bail!(
                "This move is interrupted or already undone; inspect its paths instead of repeating undo"
            )
        }
        let mut plans = vec![];
        for plan in original.plans.iter().rev() {
            self.validate_plan(plan)?;
            let expected = plan
                .after
                .as_ref()
                .context("A moved entry has no verified after-state")?;
            if fingerprint(&plan.destination_path, cancel)? != *expected {
                bail!("A moved entry changed or was replaced. Undo refused to preserve newer work")
            }
            if exists(&plan.source_path)? {
                bail!("An original path is occupied. Undo never overwrites it")
            }
            plans.push(MovePlan {
                source_location: plan.destination_location.clone(),
                source_relative: plan.destination_relative.clone(),
                destination_location: plan.source_location.clone(),
                destination_relative: plan.source_relative.clone(),
                source_path: plan.destination_path.clone(),
                destination_path: plan.source_path.clone(),
                before: expected.clone(),
                after: None,
                transfer: None,
            });
        }
        let transaction = Transaction {
            id: uuid::Uuid::new_v4().to_string(),
            conversation_id: conversation.map(conversation_key),
            kind: "undo".into(),
            state: "pending".into(),
            created_at: chrono::Utc::now().to_rfc3339(),
            plans,
        };
        let mut result = self.apply(call, transaction, journal, None, cancel)?;
        if result.status == ToolStatus::Succeeded {
            if let Some(saved) = journal
                .transactions
                .iter_mut()
                .find(|t| t.id == original.id)
            {
                saved.state = "undone".into();
            }
            if let Err(error) = self.persist(journal) {
                result.status = ToolStatus::Partial;
                result.output["status"] = json!("partialFailure");
                result.output["message"] = json!(format!(
                    "Files restored, but history finalization failed: {error}. Do not repeat undo."
                ));
            }
            result.output["transactionID"] = json!(original.id);
        }
        Ok(result)
    }
    fn apply(
        &self,
        call: &ToolCall,
        mut transaction: Transaction,
        journal: &mut MoveJournal,
        create: Option<(&str, &str)>,
        cancel: &CancellationToken,
    ) -> Result<ToolResult> {
        check_cancel(cancel)?;
        journal.transactions.push(transaction.clone());
        self.persist(journal)?; // durable before FIRST mutation
        let outcome = (|| -> Result<()> {
            if let Some((location, path)) = create {
                let request = Request {
                    action: "create_folder".into(),
                    location: location.into(),
                    path: path.into(),
                    paths: vec![],
                    destination_location: None,
                    destination_folder: String::new(),
                    create_destination_folder: false,
                    transaction_id: None,
                    offset: 0,
                    limit: 50,
                };
                self.create_folder(call, &request, cancel)?;
            }
            for index in 0..transaction.plans.len() {
                check_cancel(cancel)?;
                let plan = &transaction.plans[index];
                self.validate_plan(plan)?;
                if fingerprint(&plan.source_path, cancel)? != plan.before {
                    bail!("A source changed during preflight; remaining moves stopped")
                }
                if exists(&plan.destination_path)? {
                    bail!("A destination appeared during the move; nothing was overwritten")
                }
                #[cfg(test)]
                let force_copy = self.transfer_test.lock().unwrap().force_copy;
                #[cfg(not(test))]
                let force_copy = false;
                let renamed = if force_copy {
                    Err(std::io::Error::from_raw_os_error(libc::EXDEV).into())
                } else {
                    rename_exclusive(&plan.source_path, &plan.destination_path)
                };
                if let Err(error) = renamed {
                    if !error.chain().any(|e| {
                        e.downcast_ref::<std::io::Error>()
                            .is_some_and(|e| e.raw_os_error() == Some(libc::EXDEV))
                    }) {
                        return Err(error);
                    }
                    self.copy_across_volumes(&mut transaction, index, journal, cancel)?;
                    continue;
                }
                let plan = &transaction.plans[index];
                let after = fingerprint(&plan.destination_path, cancel)?;
                if exists(&plan.source_path)?
                    || !after.identity.same_entry(&plan.before.identity)
                    || after.tree_signature != plan.before.tree_signature
                    || after.descendants != plan.before.descendants
                {
                    bail!("Move verification failed; inspect this transaction before repeating")
                }
                transaction.plans[index].after = Some(after);
                replace_transaction(journal, &transaction);
                self.persist(journal)?;
            }
            // Before this point every original remains recoverable. Once
            // committing is durable, all published destinations are retained
            // if cleanup is interrupted: deleting an already committed copy
            // would discard the only surviving version of some batch entries.
            transaction.state = "committing".into();
            replace_transaction(journal, &transaction);
            self.persist(journal)?;
            for index in 0..transaction.plans.len() {
                if transaction.plans[index].transfer.is_some() {
                    self.finish_transfer(&mut transaction, index, journal, cancel)?;
                }
            }
            transaction.state = "completed".into();
            replace_transaction(journal, &transaction);
            self.persist(journal)?;
            Ok(())
        })();
        if let Err(error) = outcome {
            let fresh = CancellationToken::new();
            let committing = transaction.state == "committing";
            let mut uncertain = committing;
            // Include an operation which completed but failed before its
            // after-state could be committed. Same-entry identity proves it.
            for plan in &mut transaction.plans {
                if plan.transfer.is_some() {
                    continue;
                }
                if plan.after.is_none() && !exists(&plan.source_path).unwrap_or(true) {
                    if let Ok(after) = fingerprint(&plan.destination_path, &fresh) {
                        if after.identity.same_entry(&plan.before.identity)
                            && after.tree_signature == plan.before.tree_signature
                        {
                            plan.after = Some(after)
                        } else {
                            uncertain = true
                        }
                    } else {
                        uncertain = true
                    }
                }
            }
            for index in (0..transaction.plans.len()).rev() {
                if committing {
                    break;
                }
                if transaction.plans[index].transfer.is_some() {
                    if self
                        .rollback_transfer(&mut transaction, index, journal, &fresh)
                        .is_err()
                    {
                        uncertain = true;
                    }
                    continue;
                }
                let plan = &mut transaction.plans[index];
                if let Some(expected) = &plan.after {
                    let safe = self.validate_plan(plan).is_ok()
                        && !exists(&plan.source_path).unwrap_or(true)
                        && fingerprint(&plan.destination_path, &fresh).ok().as_ref()
                            == Some(expected);
                    if safe && rename_exclusive(&plan.destination_path, &plan.source_path).is_ok() {
                        plan.after = None
                    } else {
                        uncertain = true
                    }
                }
            }
            transaction.state = if uncertain { "partial" } else { "rolled_back" }.into();
            replace_transaction(journal, &transaction);
            let saved = self.persist(journal).is_ok();
            let partial = uncertain || !saved;
            let mut result = ToolResult::success(
                call,
                json!({"action":call.arguments["action"],"status":if partial{"partialFailure"}else{"failed"},"transactionID":transaction.id,"moves":move_results(&transaction),
                "message":format!("{} {}{}",if partial{"Some outcomes remain uncertain. Inspect recorded paths; do not repeat the batch."}else{"Batch stopped; completed moves were conditionally restored. A newly created folder may remain."},error,if saved{""}else{" Recovery journal update also failed."})}),
            );
            result.status = if partial {
                ToolStatus::Partial
            } else {
                ToolStatus::Rejected
            };
            result.mutated = partial || create.is_some();
            return Ok(result);
        }
        let mut result = ToolResult::success(
            call,
            json!({"action":call.arguments["action"],"status":"completed","transactionID":transaction.id,"moves":move_results(&transaction),"message":"Native move verified. No entries were overwritten or trashed."}),
        );
        result.mutated = true;
        Ok(result)
    }
    fn validate_plan(&self, plan: &MovePlan) -> Result<()> {
        if self.entry(&plan.source_location, &plan.source_relative, false, false)?
            != plan.source_path
            || self.entry(
                &plan.destination_location,
                &plan.destination_relative,
                false,
                false,
            )? != plan.destination_path
        {
            bail!("A recorded root or parent changed; historical paths were not followed")
        }
        Ok(())
    }
    fn transfer_phase(
        &self,
        transaction: &mut Transaction,
        index: usize,
        journal: &mut MoveJournal,
        phase: &str,
        cancel: &CancellationToken,
    ) -> Result<()> {
        transaction.plans[index].transfer.as_mut().unwrap().phase = phase.into();
        replace_transaction(journal, transaction);
        self.persist(journal)?;
        #[cfg(test)]
        {
            let test = self.transfer_test.lock().unwrap();
            if let Some(hook) = &test.hook {
                hook(phase, index, &transaction.plans[index]);
            }
            if test.cancel_phase.as_deref() == Some(phase) {
                cancel.cancel();
            }
            if test.fail_phase.as_deref() == Some(phase)
                || test.fail_phase.as_deref() == Some(format!("{phase}:{index}").as_str())
            {
                bail!("Injected transfer failure at {phase}");
            }
        }
        check_cancel(cancel)
    }
    fn copy_across_volumes(
        &self,
        transaction: &mut Transaction,
        index: usize,
        journal: &mut MoveJournal,
        cancel: &CancellationToken,
    ) -> Result<()> {
        let plan = &transaction.plans[index];
        let unique = uuid::Uuid::new_v4();
        let staging = plan
            .destination_path
            .parent()
            .unwrap()
            .join(format!(".doppiko-copy-{unique}"));
        let backup = plan
            .source_path
            .parent()
            .unwrap()
            .join(format!(".doppiko-original-{unique}"));
        transaction.plans[index].transfer = Some(Transfer {
            phase: "prepare".into(),
            staging: staging.clone(),
            backup,
            staging_identity: None,
            copied: None,
            retired: None,
            proof: None,
        });
        self.transfer_phase(transaction, index, journal, "create_staging", cancel)?;
        mkdir_exclusive(&staging)?;
        transaction.plans[index]
            .transfer
            .as_mut()
            .unwrap()
            .staging_identity = Some(identity(&fs::symlink_metadata(&staging)?));
        self.transfer_phase(transaction, index, journal, "copying", cancel)?;
        let source = transaction.plans[index].source_path.clone();
        let payload = staging.join("payload");
        let original_tree = portable_tree(&source, cancel)?;
        let original_proof = original_tree.digest.clone();
        copy_entry(&source, &payload, cancel)?;
        if portable_proof(&payload, cancel)? != original_proof
            || portable_proof(&source, cancel)? != original_proof
            || fingerprint(&source, cancel)? != transaction.plans[index].before
        {
            bail!(
                "Cross-volume verification found changed data or metadata; the original was retained"
            );
        }
        restore_access_times(&payload, &original_tree, cancel)?;
        let copied = fingerprint(&payload, cancel)?;
        let transfer = transaction.plans[index].transfer.as_mut().unwrap();
        transfer.proof = Some(original_proof);
        transfer.copied = Some(copied);
        self.transfer_phase(transaction, index, journal, "retire_original", cancel)?;
        let plan = &transaction.plans[index];
        self.validate_plan(plan)?;
        if fingerprint(&source, cancel)? != plan.before || exists(&plan.destination_path)? {
            bail!("A cross-volume source or destination changed before publication");
        }
        let backup = plan.transfer.as_ref().unwrap().backup.clone();
        rename_exclusive(&source, &backup)?;
        let retired = fingerprint(&backup, cancel)?;
        let plan = &transaction.plans[index];
        if !retired.identity.same_entry(&plan.before.identity)
            || retired.tree_signature != plan.before.tree_signature
            || portable_proof(&backup, cancel)?.as_str()
                != plan.transfer.as_ref().unwrap().proof.as_deref().unwrap()
        {
            bail!("The retired original changed; its private backup was retained");
        }
        transaction.plans[index].transfer.as_mut().unwrap().retired = Some(retired);
        self.transfer_phase(transaction, index, journal, "publish_destination", cancel)?;
        let target = transaction.plans[index].destination_path.clone();
        rename_exclusive(&payload, &target)?;
        let after = fingerprint(&target, cancel)?;
        let copied = transaction.plans[index]
            .transfer
            .as_ref()
            .unwrap()
            .copied
            .as_ref()
            .unwrap();
        if !after.identity.same_entry(&copied.identity)
            || after.tree_signature != copied.tree_signature
        {
            bail!("Cross-volume destination changed during publication");
        }
        transaction.plans[index].after = Some(after);
        self.transfer_phase(transaction, index, journal, "destination_verified", cancel)
    }
    fn finish_transfer(
        &self,
        transaction: &mut Transaction,
        index: usize,
        journal: &mut MoveJournal,
        cancel: &CancellationToken,
    ) -> Result<()> {
        self.transfer_phase(transaction, index, journal, "remove_original", cancel)?;
        let plan = transaction.plans[index].clone();
        self.validate_plan(&plan)?;
        let transfer = plan.transfer.as_ref().unwrap();
        if Some(&fingerprint(&plan.destination_path, cancel)?) != plan.after.as_ref() {
            bail!("The published destination changed; the original backup was retained");
        }
        let destination_tree = portable_tree(&plan.destination_path, cancel)?;
        if destination_tree.digest.as_str() != transfer.proof.as_deref().unwrap() {
            bail!("Published data or metadata changed; the original backup was retained");
        }
        restore_access_times(&plan.destination_path, &destination_tree, cancel)?;
        let final_fingerprint = fingerprint(&plan.destination_path, cancel)?;
        transaction.plans[index].after = Some(final_fingerprint.clone());
        transaction.plans[index].transfer.as_mut().unwrap().copied = Some(final_fingerprint);
        self.transfer_phase(
            transaction,
            index,
            journal,
            "destination_metadata_verified",
            cancel,
        )?;
        remove_verified(
            &transfer.backup,
            transfer.retired.as_ref().unwrap(),
            transfer.proof.as_deref().unwrap(),
            cancel,
        )?;
        self.transfer_phase(transaction, index, journal, "remove_staging", cancel)?;
        remove_owned_empty_directory(
            &transfer.staging,
            transfer.staging_identity.as_ref().unwrap(),
        )?;
        self.transfer_phase(transaction, index, journal, "source_removed", cancel)
    }
    fn rollback_transfer(
        &self,
        transaction: &mut Transaction,
        index: usize,
        journal: &mut MoveJournal,
        cancel: &CancellationToken,
    ) -> Result<()> {
        let plan = transaction.plans[index].clone();
        self.validate_plan(&plan)?;
        let transfer = plan.transfer.as_ref().unwrap();
        let source_present = exists(&plan.source_path)?;
        let backup_present = exists(&transfer.backup)?;
        if backup_present {
            if source_present {
                bail!("The original path is occupied; its retained backup was not overwritten");
            }
            let backup = fingerprint(&transfer.backup, cancel)?;
            if !backup.identity.same_entry(&plan.before.identity)
                || backup.tree_signature != plan.before.tree_signature
                || portable_proof(&transfer.backup, cancel)?.as_str()
                    != transfer.proof.as_deref().context("Missing copy proof")?
            {
                bail!("The original backup changed; rollback preserved it");
            }
            self.transfer_phase(
                transaction,
                index,
                journal,
                "rollback_restore_original",
                cancel,
            )?;
            rename_exclusive(&transfer.backup, &plan.source_path)?;
        } else if !source_present || fingerprint(&plan.source_path, cancel)? != plan.before {
            bail!("Original restoration could not be verified");
        }
        for copy in [&plan.destination_path, &transfer.staging.join("payload")] {
            if exists(copy)? {
                let expected = plan
                    .after
                    .as_ref()
                    .or(transfer.copied.as_ref())
                    .context("An incomplete private copy remains for inspection")?;
                let actual = fingerprint(copy, cancel)?;
                if !actual.identity.same_entry(&expected.identity)
                    || actual.tree_signature != expected.tree_signature
                {
                    bail!("A destination copy changed; rollback preserved it");
                }
                self.transfer_phase(transaction, index, journal, "rollback_remove_copy", cancel)?;
                remove_verified(
                    copy,
                    &actual,
                    transfer.proof.as_deref().context("Missing copy proof")?,
                    cancel,
                )?;
            }
        }
        if exists(&transfer.staging)? {
            self.transfer_phase(
                transaction,
                index,
                journal,
                "rollback_remove_staging",
                cancel,
            )?;
            remove_owned_empty_directory(
                &transfer.staging,
                transfer
                    .staging_identity
                    .as_ref()
                    .context("Unverified staging directory")?,
            )?;
        }
        transaction.plans[index].after = None;
        Ok(())
    }
    fn reconcile_pending(
        &self,
        journal: &mut MoveJournal,
        cancel: &CancellationToken,
    ) -> Result<()> {
        let mut changed = false;
        for transaction in &mut journal.transactions {
            if !matches!(transaction.state.as_str(), "pending" | "committing") {
                continue;
            }
            let mut moved = 0;
            let mut untouched = 0;
            let mut unknown = false;
            for plan in &mut transaction.plans {
                check_cancel(cancel)?;
                if self.validate_plan(plan).is_err() {
                    unknown = true;
                    continue;
                }
                let source = fingerprint(&plan.source_path, cancel).ok();
                let destination = fingerprint(&plan.destination_path, cancel).ok();
                if let Some(transfer) = &plan.transfer {
                    // A cross-volume inode differs from the source inode. Only
                    // the journaled private copy can identify a published entry.
                    let published = destination
                        .as_ref()
                        .zip(transfer.copied.as_ref())
                        .is_some_and(|(a, b)| {
                            a.identity.same_entry(&b.identity)
                                && a.tree_signature == b.tree_signature
                        });
                    let clean = !exists(&transfer.backup).unwrap_or(true)
                        && !exists(&transfer.staging).unwrap_or(true);
                    if source.is_none()
                        && published
                        && clean
                        && transfer.proof.as_deref().is_some_and(|proof| {
                            portable_proof(&plan.destination_path, cancel)
                                .ok()
                                .as_deref()
                                == Some(proof)
                        })
                    {
                        plan.after = destination;
                        moved += 1;
                    } else if source.as_ref() == Some(&plan.before)
                        && destination.is_none()
                        && clean
                    {
                        untouched += 1;
                    } else {
                        // Retained backups/staging are intentionally not deleted
                        // or replayed by startup reconciliation.
                        unknown = true;
                    }
                    continue;
                }
                match (source, destination) {
                    (Some(source), None) if source == plan.before => untouched += 1,
                    (None, Some(after))
                        if after.identity.same_entry(&plan.before.identity)
                            && after.tree_signature == plan.before.tree_signature =>
                    {
                        plan.after = Some(after);
                        moved += 1;
                    }
                    _ => unknown = true,
                }
            }
            transaction.state = if !unknown && moved == transaction.plans.len() {
                "completed"
            } else if !unknown && untouched == transaction.plans.len() {
                "rolled_back"
            } else {
                "partial"
            }
            .into();
            changed = true;
        }
        if changed {
            self.persist(journal)?
        }
        Ok(())
    }
    fn load_journal(&self) -> Result<MoveJournal> {
        match fs::symlink_metadata(&self.journal) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                let legacy = self.journal.with_file_name("moves-v1.json");
                if let Ok(meta) = fs::symlink_metadata(&legacy) {
                    if !meta.is_file()
                        || meta.file_type().is_symlink()
                        || meta.len() > 4 * 1024 * 1024
                    {
                        bail!("Legacy move history is unavailable; no files were changed")
                    }
                    let mut journal: MoveJournal = serde_json::from_reader(File::open(legacy)?)?;
                    if journal.version != 1 {
                        bail!("Unsupported legacy move history")
                    }
                    self.import_legacy_scopes(&mut journal)?;
                    self.persist(&mut journal)?;
                    return Ok(journal);
                }
                Ok(MoveJournal {
                    version: 1,
                    transactions: vec![],
                })
            }
            Err(e) => Err(e.into()),
            Ok(meta) => {
                if !meta.is_file() || meta.file_type().is_symlink() || meta.len() > 4 * 1024 * 1024
                {
                    bail!("Move history is unavailable; no user files were changed")
                }
                let journal: MoveJournal = serde_json::from_reader(File::open(&self.journal)?)?;
                if journal.version != 1 {
                    bail!("Unsupported move journal")
                }
                if journal.transactions.len() > 256 {
                    bail!("Move history exceeds its transaction bound")
                }
                Ok(journal)
            }
        }
    }
    fn import_legacy_scopes(&self, journal: &mut MoveJournal) -> Result<()> {
        let Some(support) = self.journal.parent().and_then(Path::parent) else {
            return Ok(());
        };
        let history = support.join("history.json");
        let Ok(meta) = fs::symlink_metadata(&history) else {
            return Ok(());
        };
        if !meta.is_file() || meta.file_type().is_symlink() || meta.len() > 8 * 1024 * 1024 {
            return Ok(());
        }
        let Ok(history) = serde_json::from_reader::<_, Value>(File::open(history)?) else {
            return Ok(());
        };
        for session in history["sessions"].as_array().into_iter().flatten() {
            let Some(id) = session["id"].as_str() else {
                continue;
            };
            for transaction in &mut journal.transactions {
                if transaction.conversation_id.is_none()
                    && session["memory"]["actions"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(Value::as_str)
                        .any(|text| text.contains(&transaction.id))
                {
                    transaction.conversation_id = Some(conversation_key(id));
                }
            }
        }
        Ok(())
    }

    fn persist(&self, journal: &mut MoveJournal) -> Result<()> {
        while journal.transactions.len() > 32 {
            if let Some(index) = journal
                .transactions
                .iter()
                .take(journal.transactions.len() - 1)
                .position(|t| {
                    !matches!(
                        t.state.as_str(),
                        "pending" | "committing" | "partial" | "unknown"
                    )
                })
            {
                journal.transactions.remove(index);
            } else {
                bail!(
                    "Move history is full of unresolved transactions; inspect them before more changes"
                )
            }
        }
        let parent = self
            .journal
            .parent()
            .context("Move journal has no parent")?;
        fs::create_dir_all(parent)?;
        private_directory(parent)?;
        let bytes = serde_json::to_vec(journal)?;
        if bytes.len() > 4 * 1024 * 1024 {
            bail!("Move history exceeds its durable storage bound")
        }
        let temporary = parent.join(format!(".moves-{}.tmp", uuid::Uuid::new_v4()));
        let mut options = OpenOptions::new();
        options.create_new(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&temporary)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        fs::rename(&temporary, &self.journal)?;
        File::open(parent)?.sync_all()?;
        Ok(())
    }
}

fn relative_components(path: &str, allow_root: bool) -> Result<Vec<std::ffi::OsString>> {
    if path.len() > 4096 || path.contains('\0') {
        bail!("Invalid relative file path")
    }
    if path.is_empty() {
        if allow_root {
            return Ok(vec![]);
        }
        bail!("A nonempty relative file path is required")
    }
    let mut result = vec![];
    for component in Path::new(path).components() {
        match component {
            Component::Normal(name) => result.push(name.to_owned()),
            _ => bail!("Absolute paths, dot paths and parent traversal are not allowed"),
        }
    }
    if result.is_empty() && !allow_root {
        bail!("A file path is required")
    }
    Ok(result)
}
fn check_cancel(cancel: &CancellationToken) -> Result<()> {
    if cancel.is_cancelled() {
        bail!("File operation cancelled; inspect any returned transaction before repeating")
    }
    Ok(())
}
fn exists(path: &Path) -> Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(_) => Ok(true),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e.into()),
    }
}
fn identity(meta: &Metadata) -> Identity {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        Identity {
            device: meta.dev(),
            inode: meta.ino(),
            kind: meta.mode() & libc::S_IFMT as u32,
            mode: meta.mode(),
            size: meta.len(),
            modified: meta.mtime(),
            modified_ns: meta.mtime_nsec(),
            changed: meta.ctime(),
            changed_ns: meta.ctime_nsec(),
        }
    }
    #[cfg(not(unix))]
    {
        Identity {
            device: 0,
            inode: 0,
            kind: if meta.is_dir() {
                libc::S_IFDIR
            } else {
                libc::S_IFREG
            },
            mode: 0,
            size: meta.len(),
            modified: 0,
            modified_ns: 0,
            changed: 0,
            changed_ns: 0,
        }
    }
}
fn fingerprint(path: &Path, cancel: &CancellationToken) -> Result<Fingerprint> {
    check_cancel(cancel)?;
    let metadata = fs::symlink_metadata(path)?;
    let entry_identity = identity(&metadata);
    let mut hash = Sha256::new();
    let mut descendants = 0;
    fn visit(
        directory: &Path,
        prefix: &Path,
        hash: &mut Sha256,
        count: &mut u64,
        cancel: &CancellationToken,
    ) -> Result<()> {
        let mut entries = fs::read_dir(directory)?.collect::<std::io::Result<Vec<_>>>()?;
        entries.sort_by_key(|e| e.file_name());
        for entry in entries {
            check_cancel(cancel)?;
            *count += 1;
            if *count > 1_000_000 {
                bail!("Folder verification exceeds the entry bound")
            }
            let meta = fs::symlink_metadata(entry.path())?;
            let relative = prefix.join(entry.file_name());
            hash.update(relative.as_os_str().as_encoded_bytes());
            hash.update([0]);
            let value = identity(&meta);
            hash.update(
                format!(
                    "{}:{}:{}:{}:{}:{}:{}:{}:{}",
                    value.device,
                    value.inode,
                    value.kind,
                    value.mode,
                    value.size,
                    value.modified,
                    value.modified_ns,
                    value.changed,
                    value.changed_ns
                )
                .as_bytes(),
            );
            hash.update(b"\n");
            if meta.is_dir() {
                visit(&entry.path(), &relative, hash, count, cancel)?
            }
        }
        Ok(())
    }
    if metadata.is_dir() {
        visit(path, Path::new(""), &mut hash, &mut descendants, cancel)?
    }
    Ok(Fingerprint {
        identity: entry_identity,
        tree_signature: format!("{:x}", hash.finalize()),
        descendants,
    })
}
#[cfg(unix)]
fn entry_name(path: &Path) -> Result<CString> {
    Ok(CString::new(
        path.file_name()
            .context("Missing entry name")?
            .as_encoded_bytes(),
    )?)
}
#[cfg(unix)]
fn mkdir_exclusive(path: &Path) -> Result<()> {
    use std::os::fd::AsRawFd;
    let parent = open_parent_nofollow(path)?;
    let name = entry_name(path)?;
    if unsafe { libc::mkdirat(parent.as_raw_fd(), name.as_ptr(), 0o700) } != 0 {
        return Err(std::io::Error::last_os_error())
            .context("Cannot create private transfer staging");
    }
    parent.sync_all()?;
    Ok(())
}
#[cfg(unix)]
fn open_entry(parent: &File, name: &CString) -> Result<File> {
    use std::os::fd::{AsRawFd, FromRawFd};
    let mut stat: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe {
        libc::fstatat(
            parent.as_raw_fd(),
            name.as_ptr(),
            &mut stat,
            libc::AT_SYMLINK_NOFOLLOW,
        )
    } != 0
    {
        return Err(std::io::Error::last_os_error()).context("Cannot inspect transfer entry");
    }
    let kind = stat.st_mode as u32 & libc::S_IFMT as u32;
    let flags = if kind == libc::S_IFDIR as u32 {
        libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW
    } else if kind == libc::S_IFREG as u32 {
        libc::O_RDONLY | libc::O_NOFOLLOW
    } else if kind == libc::S_IFLNK as u32 {
        #[cfg(target_os = "macos")]
        {
            libc::O_RDONLY | libc::O_SYMLINK
        }
        #[cfg(target_os = "linux")]
        {
            libc::O_PATH | libc::O_NOFOLLOW
        }
        #[cfg(not(any(target_os = "macos", target_os = "linux")))]
        {
            bail!("Safe symbolic-link descriptors are unavailable")
        }
    } else {
        bail!("Cross-volume copies support regular files, folders and symbolic links only");
    };
    let raw = unsafe { libc::openat(parent.as_raw_fd(), name.as_ptr(), flags | libc::O_CLOEXEC) };
    if raw < 0 {
        return Err(std::io::Error::last_os_error())
            .context("Cannot open transfer entry without following links");
    }
    let file = unsafe { File::from_raw_fd(raw) };
    let actual = identity(&file.metadata()?);
    if actual.device != stat.st_dev as u64
        || actual.inode != stat.st_ino as u64
        || actual.kind != kind
    {
        bail!("A transfer entry changed while it was being opened");
    }
    Ok(file)
}
#[cfg(unix)]
fn names_in(directory: &File) -> Result<Vec<CString>> {
    use std::os::fd::AsRawFd;
    let raw = unsafe { libc::dup(directory.as_raw_fd()) };
    if raw < 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    let stream = unsafe { libc::fdopendir(raw) };
    if stream.is_null() {
        unsafe {
            libc::close(raw);
        }
        return Err(std::io::Error::last_os_error().into());
    }
    // dup shares the directory offset; rewind this independent enumeration.
    unsafe {
        libc::rewinddir(stream);
    }
    let mut names = Vec::new();
    loop {
        let entry = unsafe { libc::readdir(stream) };
        if entry.is_null() {
            break;
        }
        let name = unsafe { std::ffi::CStr::from_ptr((*entry).d_name.as_ptr()) };
        if name.to_bytes() != b"." && name.to_bytes() != b".." {
            names.push(name.to_owned());
        }
        if names.len() > 1_000_000 {
            unsafe {
                libc::closedir(stream);
            }
            bail!("Folder exceeds the transfer entry bound");
        }
    }
    unsafe {
        libc::closedir(stream);
    }
    names.sort_by(|a, b| a.as_bytes().cmp(b.as_bytes()));
    Ok(names)
}
#[cfg(unix)]
fn link_target(parent: &File, name: &CString) -> Result<Vec<u8>> {
    use std::os::fd::AsRawFd;
    let mut bytes = vec![0; 65537];
    let length = unsafe {
        libc::readlinkat(
            parent.as_raw_fd(),
            name.as_ptr(),
            bytes.as_mut_ptr().cast(),
            bytes.len(),
        )
    };
    if length < 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    if length as usize >= bytes.len() {
        bail!("Symbolic-link target exceeds its bound");
    }
    bytes.truncate(length as usize);
    Ok(bytes)
}
#[derive(Clone)]
struct PortableNode {
    digest: String,
    content_digest: String,
    identity: Identity,
    accessed: (i64, i64),
    children: BTreeMap<Vec<u8>, PortableNode>,
}
/// Data, user-visible metadata and link topology are compared independently of
/// volume/inode/ctime. Access time is intentionally excluded because reading
/// either side may update it; the destination receives the captured source time.
#[cfg(unix)]
fn portable_node(
    parent: &File,
    name: &CString,
    cancel: &CancellationToken,
    depth: usize,
    count: &mut u64,
    links: &mut BTreeMap<(u64, u64), u64>,
) -> Result<PortableNode> {
    use std::io::Read;
    use std::os::unix::fs::MetadataExt;
    check_cancel(cancel)?;
    *count += 1;
    if depth > 128 || *count > 1_000_000 {
        bail!("Transfer verification exceeds its tree bound");
    }
    let file = open_entry(parent, name)?;
    let metadata = file.metadata()?;
    let id = identity(&metadata);
    let mut hash = Sha256::new();
    hash.update(
        format!(
            "{}:{}:{}:{}:{}:{}",
            id.mode,
            metadata.uid(),
            metadata.gid(),
            id.modified,
            id.modified_ns,
            if metadata.is_file() { id.size } else { 0 }
        )
        .as_bytes(),
    );
    native_metadata_hash(&file, &metadata, &mut hash, cancel)?;
    let mut children = BTreeMap::new();
    let mut link_group = None;
    if metadata.is_file() {
        let next = links.len() as u64;
        let group = *links.entry((id.device, id.inode)).or_insert(next);
        link_group = Some(group);
        let mut reader = &file;
        let mut buffer = vec![0; 256 * 1024];
        loop {
            check_cancel(cancel)?;
            let length = reader.read(&mut buffer)?;
            if length == 0 {
                break;
            }
            hash.update(&buffer[..length]);
        }
    } else if metadata.is_dir() {
        for child in names_in(&file)? {
            let node = portable_node(&file, &child, cancel, depth + 1, count, links)?;
            hash.update((child.as_bytes().len() as u64).to_le_bytes());
            hash.update(child.as_bytes());
            hash.update(node.digest.as_bytes());
            children.insert(child.as_bytes().to_vec(), node);
        }
    } else {
        hash.update(link_target(parent, name)?);
    }
    if identity(&file.metadata()?) != id {
        bail!("A source changed during content verification");
    }
    let content_digest = format!("{:x}", hash.clone().finalize());
    if let Some(group) = link_group {
        hash.update(group.to_le_bytes());
    }
    Ok(PortableNode {
        digest: format!("{:x}", hash.finalize()),
        content_digest,
        identity: id,
        accessed: (metadata.atime(), metadata.atime_nsec()),
        children,
    })
}
#[cfg(unix)]
fn portable_proof(path: &Path, cancel: &CancellationToken) -> Result<String> {
    Ok(portable_tree(path, cancel)?.digest)
}
#[cfg(unix)]
fn portable_tree(path: &Path, cancel: &CancellationToken) -> Result<PortableNode> {
    let parent = open_parent_nofollow(path)?;
    portable_node(
        &parent,
        &entry_name(path)?,
        cancel,
        0,
        &mut 0,
        &mut BTreeMap::new(),
    )
}
#[cfg(unix)]
fn restore_access_times(
    path: &Path,
    node: &PortableNode,
    cancel: &CancellationToken,
) -> Result<()> {
    use std::os::fd::AsRawFd;
    fn restore(
        parent: &File,
        name: &CString,
        node: &PortableNode,
        visited: &mut BTreeSet<(u64, u64)>,
        cancel: &CancellationToken,
    ) -> Result<()> {
        check_cancel(cancel)?;
        let file = open_entry(parent, name)?;
        let current = identity(&file.metadata()?);
        if !current.same_entry(&node.identity) {
            // On the initial destination copy the inode differs, while its
            // content proof has already been checked against the source tree.
            if current.kind != node.identity.kind {
                bail!("A copied entry changed while restoring access times");
            }
        }
        if !visited.insert((current.device, current.inode)) {
            return Ok(());
        }
        if current.kind == libc::S_IFDIR as u32 {
            let names = names_in(&file)?;
            if names.len() != node.children.len() {
                bail!("Copied folder changed while restoring access times");
            }
            for child in names {
                restore(
                    &file,
                    &child,
                    node.children
                        .get(child.as_bytes())
                        .context("New copy content was retained")?,
                    visited,
                    cancel,
                )?;
            }
        }
        let times = [
            libc::timespec {
                tv_sec: node.accessed.0,
                tv_nsec: node.accessed.1,
            },
            libc::timespec {
                tv_sec: 0,
                tv_nsec: libc::UTIME_OMIT,
            },
        ];
        if unsafe { libc::futimens(file.as_raw_fd(), times.as_ptr()) } != 0 {
            return Err(std::io::Error::last_os_error())
                .context("Cannot preserve copied access times");
        }
        Ok(())
    }
    restore(
        &open_parent_nofollow(path)?,
        &entry_name(path)?,
        node,
        &mut BTreeSet::new(),
        cancel,
    )
}
#[cfg(target_os = "macos")]
fn native_metadata_hash(
    file: &File,
    metadata: &Metadata,
    hash: &mut Sha256,
    cancel: &CancellationToken,
) -> Result<()> {
    use std::os::fd::AsRawFd;
    use std::os::macos::fs::MetadataExt;
    let fd = file.as_raw_fd();
    hash.update(metadata.st_birthtime().to_le_bytes());
    hash.update(metadata.st_birthtime_nsec().to_le_bytes());
    // Compression is a storage representation; copied data/resource forks are
    // verified separately. Other BSD flags must survive exactly.
    hash.update((metadata.st_flags() & !0x20u32).to_le_bytes());
    let length = unsafe { libc::flistxattr(fd, std::ptr::null_mut(), 0, 0) };
    if length < 0 {
        return Err(std::io::Error::last_os_error()).context("Cannot inspect extended metadata");
    }
    if length > 1024 * 1024 {
        bail!("Extended-attribute names exceed their bound");
    }
    let mut names = vec![0u8; length as usize];
    if length > 0
        && unsafe { libc::flistxattr(fd, names.as_mut_ptr().cast(), names.len(), 0) } != length
    {
        bail!("Extended metadata changed during verification");
    }
    let mut names = names
        .split(|byte| *byte == 0)
        .filter(|name| !name.is_empty() && *name != b"com.apple.decmpfs")
        .map(Vec::from)
        .collect::<Vec<_>>();
    names.sort();
    for name in names {
        check_cancel(cancel)?;
        let c_name = CString::new(name.clone())?;
        let size = unsafe { libc::fgetxattr(fd, c_name.as_ptr(), std::ptr::null_mut(), 0, 0, 0) };
        if size < 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        hash.update((name.len() as u64).to_le_bytes());
        hash.update(&name);
        hash.update((size as u64).to_le_bytes());
        if name == b"com.apple.ResourceFork" {
            let mut position = 0usize;
            let mut buffer = vec![0u8; 256 * 1024];
            while position < size as usize {
                check_cancel(cancel)?;
                let wanted = buffer.len().min(size as usize - position);
                let got = unsafe {
                    libc::fgetxattr(
                        fd,
                        c_name.as_ptr(),
                        buffer.as_mut_ptr().cast(),
                        wanted,
                        position as u32,
                        0,
                    )
                };
                if got <= 0 {
                    bail!("Resource fork changed or became unreadable during verification");
                }
                hash.update(&buffer[..got as usize]);
                position += got as usize;
            }
        } else {
            if size > 64 * 1024 * 1024 {
                bail!("An extended attribute exceeds the verification memory bound");
            }
            let mut value = vec![0u8; size as usize];
            if unsafe {
                libc::fgetxattr(
                    fd,
                    c_name.as_ptr(),
                    value.as_mut_ptr().cast(),
                    value.len(),
                    0,
                    0,
                )
            } != size
            {
                bail!("Extended-attribute content changed during verification");
            }
            hash.update(&value);
        }
    }
    unsafe extern "C" {
        fn acl_get_fd_np(fd: libc::c_int, kind: libc::c_int) -> *mut libc::c_void;
        fn acl_to_text(acl: *mut libc::c_void, length: *mut libc::ssize_t) -> *mut libc::c_char;
        fn acl_get_entry(
            acl: *mut libc::c_void,
            entry_id: libc::c_int,
            entry: *mut *mut libc::c_void,
        ) -> libc::c_int;
        fn acl_free(pointer: *mut libc::c_void) -> libc::c_int;
    }
    let acl = unsafe { acl_get_fd_np(fd, 0x100) };
    if acl.is_null() {
        if std::io::Error::last_os_error().raw_os_error() == Some(libc::ENOENT) {
            hash.update(b"acl:none");
            return Ok(());
        }
        return Err(std::io::Error::last_os_error())
            .context("Cannot verify the native access-control list");
    }
    let mut first_entry = std::ptr::null_mut();
    let entry_status = unsafe { acl_get_entry(acl, 0, &mut first_entry) };
    // Darwin returns 0 for an existing entry and -1/EINVAL at the end (unlike
    // the Linux POSIX draft convention of 1/0).
    if entry_status < 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::EINVAL) {
        hash.update(b"acl:none");
        unsafe {
            acl_free(acl);
        }
        return Ok(());
    }
    if entry_status < 0 {
        unsafe {
            acl_free(acl);
        }
        bail!("Cannot inspect native access-control entries");
    }
    let mut size = 0;
    let text = unsafe { acl_to_text(acl, &mut size) };
    if text.is_null() {
        unsafe {
            acl_free(acl);
        }
        bail!("Cannot serialize native access-control metadata");
    }
    if size < 0 || size > 1024 * 1024 {
        unsafe {
            acl_free(text.cast());
            acl_free(acl);
        }
        bail!("Access-control metadata exceeds its bound");
    }
    hash.update(unsafe { std::slice::from_raw_parts(text.cast::<u8>(), size as usize) });
    unsafe {
        acl_free(text.cast());
        acl_free(acl);
    }
    Ok(())
}
#[cfg(not(target_os = "macos"))]
fn native_metadata_hash(
    _file: &File,
    _metadata: &Metadata,
    _hash: &mut Sha256,
    _cancel: &CancellationToken,
) -> Result<()> {
    Ok(())
}

#[cfg(unix)]
fn copy_entry(source: &Path, destination: &Path, cancel: &CancellationToken) -> Result<()> {
    use std::os::fd::{AsRawFd, FromRawFd};
    use std::os::unix::ffi::OsStrExt;
    struct Copier<'a> {
        cancel: &'a CancellationToken,
        links: BTreeMap<(u64, u64), PathBuf>,
        count: u64,
    }
    impl Copier<'_> {
        fn copy(
            &mut self,
            from_parent: &File,
            from: &CString,
            to_parent: &File,
            to: &CString,
            target: &Path,
            depth: usize,
        ) -> Result<()> {
            check_cancel(self.cancel)?;
            self.count += 1;
            if depth > 128 || self.count > 1_000_000 {
                bail!("Transfer exceeds its tree bound");
            }
            let source = open_entry(from_parent, from)?;
            let metadata = source.metadata()?;
            let before = identity(&metadata);
            if metadata.is_file() {
                if let Some(previous) = self.links.get(&(before.device, before.inode)) {
                    let parent = open_parent_nofollow(previous)?;
                    let name = entry_name(previous)?;
                    if unsafe {
                        libc::linkat(
                            parent.as_raw_fd(),
                            name.as_ptr(),
                            to_parent.as_raw_fd(),
                            to.as_ptr(),
                            0,
                        )
                    } != 0
                    {
                        return Err(std::io::Error::last_os_error())
                            .context("Cannot preserve hard-link topology");
                    }
                    return Ok(());
                }
                let raw = unsafe {
                    libc::openat(
                        to_parent.as_raw_fd(),
                        to.as_ptr(),
                        libc::O_WRONLY
                            | libc::O_CREAT
                            | libc::O_EXCL
                            | libc::O_NOFOLLOW
                            | libc::O_CLOEXEC,
                        0o600,
                    )
                };
                if raw < 0 {
                    return Err(std::io::Error::last_os_error().into());
                }
                let output = unsafe { File::from_raw_fd(raw) };
                native_copy(&source, &output, &metadata, true, self.cancel)?;
                output.sync_all()?;
                self.links
                    .insert((before.device, before.inode), target.to_owned());
            } else if metadata.is_dir() {
                if unsafe { libc::mkdirat(to_parent.as_raw_fd(), to.as_ptr(), 0o700) } != 0 {
                    return Err(std::io::Error::last_os_error().into());
                }
                let output = open_entry(to_parent, to)?;
                for name in names_in(&source)? {
                    let child_target = target.join(std::ffi::OsStr::from_bytes(name.as_bytes()));
                    self.copy(&source, &name, &output, &name, &child_target, depth + 1)?;
                }
                native_copy(&source, &output, &metadata, false, self.cancel)?;
                output.sync_all()?;
            } else {
                let link = CString::new(link_target(from_parent, from)?)?;
                if unsafe { libc::symlinkat(link.as_ptr(), to_parent.as_raw_fd(), to.as_ptr()) }
                    != 0
                {
                    return Err(std::io::Error::last_os_error().into());
                }
                let output = open_entry(to_parent, to)?;
                native_copy(&source, &output, &metadata, false, self.cancel)?;
            }
            if identity(&source.metadata()?) != before {
                bail!("A source changed during its native copy");
            }
            to_parent.sync_all()?;
            Ok(())
        }
    }
    Copier {
        cancel,
        links: BTreeMap::new(),
        count: 0,
    }
    .copy(
        &open_parent_nofollow(source)?,
        &entry_name(source)?,
        &open_parent_nofollow(destination)?,
        &entry_name(destination)?,
        destination,
        0,
    )
}
#[cfg(target_os = "macos")]
fn native_copy(
    source: &File,
    destination: &File,
    metadata: &Metadata,
    data: bool,
    cancel: &CancellationToken,
) -> Result<()> {
    use std::os::fd::AsRawFd;
    use std::os::macos::fs::MetadataExt as MacMetadataExt;
    use std::os::unix::fs::MetadataExt;
    unsafe extern "C" {
        fn fcopyfile(
            source: libc::c_int,
            destination: libc::c_int,
            state: *mut libc::c_void,
            flags: u32,
        ) -> libc::c_int;
        fn copyfile_state_alloc() -> *mut libc::c_void;
        fn copyfile_state_free(state: *mut libc::c_void) -> libc::c_int;
        fn copyfile_state_set(
            state: *mut libc::c_void,
            flag: u32,
            value: *const libc::c_void,
        ) -> libc::c_int;
    }
    unsafe extern "C" fn callback(
        _what: i32,
        stage: i32,
        _state: *mut libc::c_void,
        _source: *const libc::c_char,
        _dest: *const libc::c_char,
        context: *mut libc::c_void,
    ) -> i32 {
        let cancel = unsafe { &*(context as *const CancellationToken) };
        if stage == 3 || cancel.is_cancelled() {
            2
        } else {
            0
        }
    }
    struct State(*mut libc::c_void);
    impl Drop for State {
        fn drop(&mut self) {
            unsafe {
                copyfile_state_free(self.0);
            }
        }
    }
    let state = State(unsafe { copyfile_state_alloc() });
    if state.0.is_null() {
        bail!("Cannot allocate native copy state");
    }
    let preserve = 1i32;
    let block_size = 256 * 1024u32;
    if unsafe { copyfile_state_set(state.0, 6, callback as *const () as *const libc::c_void) } != 0
        || unsafe {
            copyfile_state_set(
                state.0,
                7,
                cancel as *const CancellationToken as *const libc::c_void,
            )
        } != 0
    {
        return Err(std::io::Error::last_os_error())
            .context("Cannot configure cancel-aware native copying");
    }
    // Older macOS versions do not recognize these optional selectors. Mode is
    // explicitly restored and verified even when PRESERVE_SUID is unavailable.
    for (flag, value) in [
        (16, (&preserve as *const i32).cast::<libc::c_void>()),
        (13, (&block_size as *const u32).cast::<libc::c_void>()),
    ] {
        if unsafe { copyfile_state_set(state.0, flag, value) } != 0
            && std::io::Error::last_os_error().raw_os_error() != Some(libc::EINVAL)
        {
            return Err(std::io::Error::last_os_error())
                .context("Cannot configure native copy state");
        }
    }
    check_cancel(cancel)?;
    if unsafe {
        fcopyfile(
            source.as_raw_fd(),
            destination.as_raw_fd(),
            state.0,
            if data { 15 } else { 7 },
        )
    } != 0
    {
        return Err(std::io::Error::last_os_error())
            .context("Native metadata-preserving copy failed");
    }
    // fcopyfile preserves ACLs, xattrs (including resource forks/quarantine),
    // ownership and mode. Birth time requires an explicit public attrlist call.
    // Clear only this newly-created private copy's flags while setting times.
    if unsafe { libc::fchflags(destination.as_raw_fd(), 0) } != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    let copied_metadata = destination.metadata()?;
    if (copied_metadata.uid() != metadata.uid() || copied_metadata.gid() != metadata.gid())
        && unsafe { libc::fchown(destination.as_raw_fd(), metadata.uid(), metadata.gid()) } != 0
    {
        return Err(std::io::Error::last_os_error())
            .context("Cannot preserve native file ownership");
    }
    if !metadata.file_type().is_symlink()
        && unsafe {
            libc::fchmod(
                destination.as_raw_fd(),
                (metadata.mode() & 0o7777) as libc::mode_t,
            )
        } != 0
    {
        return Err(std::io::Error::last_os_error()).context("Cannot preserve native file mode");
    }
    let mut attrs: libc::attrlist = unsafe { std::mem::zeroed() };
    attrs.bitmapcount = 5;
    attrs.commonattr = 0x200;
    let mut birth = libc::timespec {
        tv_sec: MacMetadataExt::st_birthtime(metadata),
        tv_nsec: MacMetadataExt::st_birthtime_nsec(metadata),
    };
    if unsafe {
        libc::fsetattrlist(
            destination.as_raw_fd(),
            (&mut attrs as *mut libc::attrlist).cast(),
            (&mut birth as *mut libc::timespec).cast(),
            std::mem::size_of::<libc::timespec>(),
            0,
        )
    } != 0
    {
        return Err(std::io::Error::last_os_error()).context("Cannot preserve creation time");
    }
    let times = [
        libc::timespec {
            tv_sec: metadata.atime(),
            tv_nsec: metadata.atime_nsec(),
        },
        libc::timespec {
            tv_sec: metadata.mtime(),
            tv_nsec: metadata.mtime_nsec(),
        },
    ];
    if unsafe { libc::futimens(destination.as_raw_fd(), times.as_ptr()) } != 0
        || unsafe {
            libc::fchflags(
                destination.as_raw_fd(),
                MacMetadataExt::st_flags(metadata) & !0x20,
            )
        } != 0
    {
        return Err(std::io::Error::last_os_error()).context("Cannot preserve file times or flags");
    }
    check_cancel(cancel)
}
#[cfg(not(target_os = "macos"))]
fn native_copy(
    source: &File,
    destination: &File,
    metadata: &Metadata,
    data: bool,
    cancel: &CancellationToken,
) -> Result<()> {
    use std::io::Read;
    use std::os::fd::AsRawFd;
    use std::os::unix::fs::MetadataExt;
    if data {
        let mut reader = source;
        let mut writer = destination;
        let mut buffer = vec![0; 256 * 1024];
        loop {
            check_cancel(cancel)?;
            let n = reader.read(&mut buffer)?;
            if n == 0 {
                break;
            }
            writer.write_all(&buffer[..n])?;
        }
    }
    if metadata.file_type().is_symlink() {
        return Ok(());
    }
    destination.set_permissions(metadata.permissions())?;
    let times = [
        libc::timespec {
            tv_sec: metadata.atime(),
            tv_nsec: metadata.atime_nsec(),
        },
        libc::timespec {
            tv_sec: metadata.mtime(),
            tv_nsec: metadata.mtime_nsec(),
        },
    ];
    if unsafe { libc::futimens(destination.as_raw_fd(), times.as_ptr()) } != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    Ok(())
}
#[cfg(unix)]
fn remove_owned_empty_directory(path: &Path, expected: &Identity) -> Result<()> {
    use std::os::fd::AsRawFd;
    let parent = open_parent_nofollow(path)?;
    let name = entry_name(path)?;
    let file = open_entry(&parent, &name)?;
    if !identity(&file.metadata()?).same_entry(expected) || !names_in(&file)?.is_empty() {
        bail!("Private staging changed; it was retained");
    }
    if unsafe { libc::unlinkat(parent.as_raw_fd(), name.as_ptr(), libc::AT_REMOVEDIR) } != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    parent.sync_all()?;
    Ok(())
}
#[cfg(unix)]
fn remove_verified(
    path: &Path,
    expected: &Fingerprint,
    proof: &str,
    cancel: &CancellationToken,
) -> Result<()> {
    let parent = open_parent_nofollow(path)?;
    let name = entry_name(path)?;
    if fingerprint(path, cancel)? != *expected {
        bail!("An entry changed before conditional cleanup; it was retained");
    }
    let node = portable_node(&parent, &name, cancel, 0, &mut 0, &mut BTreeMap::new())?;
    if node.digest != proof || !node.identity.same_entry(&expected.identity) {
        bail!("Data or metadata changed before cleanup; the entry was retained");
    }
    fn remove(
        parent: &File,
        name: &CString,
        node: &PortableNode,
        cancel: &CancellationToken,
    ) -> Result<()> {
        use std::os::fd::AsRawFd;
        check_cancel(cancel)?;
        let file = open_entry(parent, name)?;
        let meta = file.metadata()?;
        if !identity(&meta).same_entry(&node.identity) {
            bail!("An entry changed during conditional cleanup");
        }
        if meta.is_dir() {
            let names = names_in(&file)?;
            if names.len() != node.children.len() {
                bail!("Folder contents changed during cleanup");
            }
            for child in names {
                let expected = node
                    .children
                    .get(child.as_bytes())
                    .context("New folder content was preserved")?;
                remove(&file, &child, expected, cancel)?;
            }
        } else {
            let fresh = portable_node(parent, name, cancel, 0, &mut 0, &mut BTreeMap::new())?;
            // Hard-link group numbers are context-local. Content/metadata were
            // just checked in the complete tree; stable identity+ctime detects
            // concurrent edits while this independent leaf is read again.
            if fresh.content_digest != node.content_digest {
                bail!("File changed during cleanup");
            }
        }
        let current = open_entry(parent, name)?;
        if !identity(&current.metadata()?).same_entry(&node.identity) {
            bail!("Cleanup entry was replaced");
        }
        if unsafe {
            libc::unlinkat(
                parent.as_raw_fd(),
                name.as_ptr(),
                if meta.is_dir() { libc::AT_REMOVEDIR } else { 0 },
            )
        } != 0
        {
            return Err(std::io::Error::last_os_error().into());
        }
        parent.sync_all()?;
        Ok(())
    }
    remove(&parent, &name, &node, cancel)?;
    parent.sync_all()?;
    Ok(())
}

fn rename_exclusive(source: &Path, destination: &Path) -> Result<()> {
    use std::os::fd::AsRawFd;
    let source_parent = open_parent_nofollow(source)?;
    let destination_parent = open_parent_nofollow(destination)?;
    let from = CString::new(
        source
            .file_name()
            .context("Source has no entry name")?
            .as_encoded_bytes(),
    )?;
    let to = CString::new(
        destination
            .file_name()
            .context("Destination has no entry name")?
            .as_encoded_bytes(),
    )?;
    #[cfg(target_os = "macos")]
    let code = {
        unsafe extern "C" {
            fn renameatx_np(
                source_directory: libc::c_int,
                from: *const libc::c_char,
                destination_directory: libc::c_int,
                to: *const libc::c_char,
                flags: libc::c_uint,
            ) -> libc::c_int;
        }
        unsafe {
            renameatx_np(
                source_parent.as_raw_fd(),
                from.as_ptr(),
                destination_parent.as_raw_fd(),
                to.as_ptr(),
                0x00000004,
            )
        }
    };
    #[cfg(target_os = "linux")]
    let code = unsafe {
        libc::syscall(
            libc::SYS_renameat2,
            source_parent.as_raw_fd(),
            from.as_ptr(),
            destination_parent.as_raw_fd(),
            to.as_ptr(),
            1u32,
        ) as i32
    };
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    let code = {
        let _ = (from, to);
        bail!("Atomic no-overwrite moves are unavailable on this platform")
    };
    if code != 0 {
        let error = std::io::Error::last_os_error();
        return Err(error).context("Native no-overwrite move failed");
    }
    source_parent.sync_all()?;
    destination_parent.sync_all()?;
    Ok(())
}

/// Pin every parent directory without following symbolic links. The rename
/// then uses those descriptors, so a swapped path component cannot redirect
/// the mutation between preflight and the no-overwrite syscall.
fn open_parent_nofollow(path: &Path) -> Result<File> {
    use std::os::fd::{AsRawFd, FromRawFd};
    if !path.is_absolute() {
        bail!("Native move needs an anchored absolute path")
    }
    let parent = path.parent().context("File entry has no parent")?;
    let mut directory = File::open("/")?;
    for component in parent.components() {
        match component {
            Component::RootDir => {}
            Component::Normal(name) => {
                let name = CString::new(name.as_encoded_bytes())?;
                let descriptor = unsafe {
                    libc::openat(
                        directory.as_raw_fd(),
                        name.as_ptr(),
                        libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                    )
                };
                if descriptor < 0 {
                    return Err(std::io::Error::last_os_error())
                        .context("A file parent became inaccessible or a symbolic link");
                }
                directory = unsafe { File::from_raw_fd(descriptor) };
            }
            _ => bail!("Invalid anchored file parent"),
        }
    }
    Ok(directory)
}
fn replace_transaction(journal: &mut MoveJournal, transaction: &Transaction) {
    if let Some(saved) = journal
        .transactions
        .iter_mut()
        .find(|t| t.id == transaction.id)
    {
        *saved = transaction.clone();
    }
}
fn move_results(transaction: &Transaction) -> Vec<Value> {
    transaction.plans.iter().map(|p|json!({"sourceLocation":p.source_location,"sourcePath":p.source_relative,"destinationLocation":p.destination_location,"destinationPath":p.destination_relative,"didMove":p.after.is_some()})).collect()
}
fn private_directory(path: &Path) -> Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}
fn conversation_key(value: &str) -> String {
    uuid::Uuid::parse_str(value)
        .map(|id| id.to_string())
        .unwrap_or_else(|_| value.into())
}
fn scope_matches(transaction: &Transaction, conversation: Option<&str>) -> bool {
    conversation.is_none_or(|id| {
        transaction.conversation_id.as_deref() == Some(conversation_key(id).as_str())
    })
}

fn deserialize_timestamp<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> std::result::Result<String, D::Error> {
    let value = Value::deserialize(deserializer)?;
    Ok(value
        .as_str()
        .map(str::to_owned)
        .unwrap_or_else(|| value.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;
    struct Fixture {
        support: PathBuf,
        files: FileTools,
    }
    impl Fixture {
        fn new() -> Self {
            let support =
                std::env::temp_dir().join(format!("doppiko-files-{}", uuid::Uuid::new_v4()));
            fs::create_dir_all(&support).unwrap();
            let support = fs::canonicalize(support).unwrap();
            let roots = ["desktop", "documents", "downloads", "workspace"]
                .into_iter()
                .map(|n| {
                    let p = support.join(n);
                    fs::create_dir(&p).unwrap();
                    (n.into(), p)
                })
                .collect();
            let files = FileTools::with_roots(support.clone(), roots);
            Self { support, files }
        }
        fn call(&self, args: Value) -> ToolResult {
            self.files
                .execute_sync(
                    &ToolCall {
                        id: uuid::Uuid::new_v4().to_string(),
                        name: "file_action".into(),
                        arguments: args,
                    },
                    &CancellationToken::new(),
                )
                .unwrap()
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.support);
        }
    }
    #[test]
    fn move_and_verified_undo_survive_service_restart() {
        let f = Fixture::new();
        fs::write(f.support.join("desktop/a.txt"), "original").unwrap();
        fs::create_dir(f.support.join("documents/sorted")).unwrap();
        let moved=f.call(json!({"action":"move","paths":["a.txt"],"destinationLocation":"documents","destinationFolder":"sorted"}));
        assert_eq!(moved.status, ToolStatus::Succeeded);
        assert!(!f.support.join("desktop/a.txt").exists());
        let restarted = FileTools::with_roots(f.support.clone(), (*f.files.roots).clone());
        let call = ToolCall {
            id: "undo".into(),
            name: "file_action".into(),
            arguments: json!({"action":"undo_move","transactionID":moved.output["transactionID"]}),
        };
        let undone = restarted
            .execute_sync(&call, &CancellationToken::new())
            .unwrap();
        assert_eq!(undone.status, ToolStatus::Succeeded);
        assert_eq!(
            fs::read_to_string(f.support.join("desktop/a.txt")).unwrap(),
            "original"
        );
    }

    #[test]
    fn forced_cross_volume_copy_verifies_tree_links_and_conditional_undo() {
        use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
        let f = Fixture::new();
        f.files.transfer_test.lock().unwrap().force_copy = true;
        let source = f.support.join("desktop/tree");
        fs::create_dir(&source).unwrap();
        fs::write(source.join("a"), "unchanged data\nПривет 👋").unwrap();
        fs::set_permissions(source.join("a"), fs::Permissions::from_mode(0o751)).unwrap();
        fs::hard_link(source.join("a"), source.join("b")).unwrap();
        fs::write(f.support.join("outside"), "never follow this").unwrap();
        symlink("../../outside", source.join("link")).unwrap();
        let before = portable_proof(&source, &CancellationToken::new()).unwrap();
        let result =
            f.call(json!({"action":"move","paths":["tree"],"destinationLocation":"documents"}));
        assert_eq!(result.status, ToolStatus::Succeeded, "{:?}", result.output);
        let target = f.support.join("documents/tree");
        assert!(!source.exists());
        assert_eq!(
            portable_proof(&target, &CancellationToken::new()).unwrap(),
            before
        );
        assert_eq!(
            fs::metadata(target.join("a")).unwrap().ino(),
            fs::metadata(target.join("b")).unwrap().ino()
        );
        assert_eq!(
            fs::read_link(target.join("link")).unwrap(),
            PathBuf::from("../../outside")
        );
        let undo =
            f.call(json!({"action":"undo_move","transactionID":result.output["transactionID"]}));
        assert_eq!(undo.status, ToolStatus::Succeeded, "{:?}", undo.output);
        assert_eq!(
            portable_proof(&source, &CancellationToken::new()).unwrap(),
            before
        );
        assert!(!target.exists());
        assert_eq!(
            fs::read_to_string(f.support.join("outside")).unwrap(),
            "never follow this"
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn cross_volume_preserves_birthtime_acl_quarantine_resource_fork_and_xattrs() {
        use std::os::fd::AsRawFd;
        use std::os::macos::fs::MetadataExt as MacMetadataExt;
        use std::os::unix::fs::MetadataExt;
        unsafe extern "C" {
            fn acl_init(count: libc::c_int) -> *mut libc::c_void;
            fn acl_create_entry(
                acl: *mut *mut libc::c_void,
                entry: *mut *mut libc::c_void,
            ) -> libc::c_int;
            fn acl_set_tag_type(entry: *mut libc::c_void, tag: libc::c_int) -> libc::c_int;
            fn acl_set_qualifier(
                entry: *mut libc::c_void,
                qualifier: *const libc::c_void,
            ) -> libc::c_int;
            fn acl_get_permset(
                entry: *mut libc::c_void,
                perms: *mut *mut libc::c_void,
            ) -> libc::c_int;
            fn acl_add_perm(perms: *mut libc::c_void, perm: libc::c_uint) -> libc::c_int;
            fn acl_set_fd_np(
                fd: libc::c_int,
                acl: *mut libc::c_void,
                kind: libc::c_int,
            ) -> libc::c_int;
            fn acl_free(pointer: *mut libc::c_void) -> libc::c_int;
            fn mbr_uid_to_uuid(uid: libc::uid_t, uuid: *mut u8) -> libc::c_int;
        }
        let f = Fixture::new();
        f.files.transfer_test.lock().unwrap().force_copy = true;
        let source = f.support.join("desktop/metadata");
        fs::write(&source, "data fork").unwrap();
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .open(&source)
            .unwrap();
        for (name, value) in [
            (
                "com.apple.quarantine",
                b"0081;65a00000;Doppiko;12345678-1234-1234-1234-123456789ABC".as_slice(),
            ),
            (
                "com.apple.ResourceFork",
                b"resource fork\0with binary bytes\xff".as_slice(),
            ),
            ("com.doppiko.fixture", b"custom metadata".as_slice()),
        ] {
            let name = CString::new(name).unwrap();
            assert_eq!(
                unsafe {
                    libc::fsetxattr(
                        file.as_raw_fd(),
                        name.as_ptr(),
                        value.as_ptr().cast(),
                        value.len(),
                        0,
                        0,
                    )
                },
                0
            );
        }
        let mut acl = unsafe { acl_init(1) };
        assert!(!acl.is_null());
        let mut entry = std::ptr::null_mut();
        let mut uuid = [0u8; 16];
        assert_eq!(
            unsafe { mbr_uid_to_uuid(libc::getuid(), uuid.as_mut_ptr()) },
            0
        );
        assert_eq!(unsafe { acl_create_entry(&mut acl, &mut entry) }, 0);
        assert_eq!(unsafe { acl_set_tag_type(entry, 1) }, 0);
        assert_eq!(unsafe { acl_set_qualifier(entry, uuid.as_ptr().cast()) }, 0);
        let mut perms = std::ptr::null_mut();
        assert_eq!(unsafe { acl_get_permset(entry, &mut perms) }, 0);
        assert_eq!(unsafe { acl_add_perm(perms, 2) }, 0);
        assert_eq!(unsafe { acl_set_fd_np(file.as_raw_fd(), acl, 0x100) }, 0);
        unsafe {
            acl_free(acl);
        }
        let mut attrs: libc::attrlist = unsafe { std::mem::zeroed() };
        attrs.bitmapcount = 5;
        attrs.commonattr = 0x200;
        let mut birth = libc::timespec {
            tv_sec: 1_600_000_000,
            tv_nsec: 123_000_000,
        };
        assert_eq!(
            unsafe {
                libc::fsetattrlist(
                    file.as_raw_fd(),
                    (&mut attrs as *mut libc::attrlist).cast(),
                    (&mut birth as *mut libc::timespec).cast(),
                    std::mem::size_of_val(&birth),
                    0,
                )
            },
            0
        );
        let times = [
            libc::timespec {
                tv_sec: 1_600_000_100,
                tv_nsec: 0,
            },
            libc::timespec {
                tv_sec: 1_600_000_200,
                tv_nsec: 321_000_000,
            },
        ];
        assert_eq!(
            unsafe { libc::futimens(file.as_raw_fd(), times.as_ptr()) },
            0
        );
        let expected = portable_proof(&source, &CancellationToken::new()).unwrap();
        assert_eq!(
            unsafe { libc::futimens(file.as_raw_fd(), times.as_ptr()) },
            0
        );
        let result =
            f.call(json!({"action":"move","paths":["metadata"],"destinationLocation":"documents"}));
        assert_eq!(result.status, ToolStatus::Succeeded, "{:?}", result.output);
        let target = f.support.join("documents/metadata");
        let meta = fs::metadata(&target).unwrap();
        assert_eq!(meta.atime(), 1_600_000_100);
        assert_eq!(
            portable_proof(&target, &CancellationToken::new()).unwrap(),
            expected
        );
        assert_eq!(MacMetadataExt::st_birthtime(&meta), 1_600_000_000);
        assert_eq!(meta.mtime(), 1_600_000_200);
        assert_ne!(meta.ino(), file.metadata().unwrap().ino());
        // ACL participates in proof, so dropping it must change the digest.
        let output = File::open(&target).unwrap();
        let empty = unsafe { acl_init(0) };
        assert_eq!(
            unsafe { acl_set_fd_np(output.as_raw_fd(), empty, 0x100) },
            0
        );
        unsafe {
            acl_free(empty);
        }
        assert_ne!(
            portable_proof(&target, &CancellationToken::new()).unwrap(),
            expected
        );
    }

    #[test]
    fn failed_cross_volume_publication_restores_retained_original() {
        let f = Fixture::new();
        fs::write(f.support.join("desktop/a"), "original").unwrap();
        {
            let mut test = f.files.transfer_test.lock().unwrap();
            test.force_copy = true;
            test.fail_phase = Some("publish_destination".into());
        }
        let result =
            f.call(json!({"action":"move","paths":["a"],"destinationLocation":"documents"}));
        assert_eq!(result.status, ToolStatus::Rejected, "{:?}", result.output);
        assert_eq!(
            fs::read_to_string(f.support.join("desktop/a")).unwrap(),
            "original"
        );
        assert!(!f.support.join("documents/a").exists());
        assert_eq!(fs::read_dir(f.support.join("desktop")).unwrap().count(), 1);
        assert_eq!(
            fs::read_dir(f.support.join("documents")).unwrap().count(),
            0
        );
    }

    #[test]
    fn cross_volume_batch_retains_originals_until_all_entries_publish() {
        let f = Fixture::new();
        fs::write(f.support.join("desktop/a"), "first").unwrap();
        fs::write(f.support.join("desktop/b"), "second").unwrap();
        {
            let mut test = f.files.transfer_test.lock().unwrap();
            test.force_copy = true;
            test.fail_phase = Some("destination_verified:1".into());
        }
        let result =
            f.call(json!({"action":"move","paths":["a","b"],"destinationLocation":"documents"}));
        assert_eq!(result.status, ToolStatus::Rejected, "{:?}", result.output);
        assert_eq!(
            fs::read_to_string(f.support.join("desktop/a")).unwrap(),
            "first"
        );
        assert_eq!(
            fs::read_to_string(f.support.join("desktop/b")).unwrap(),
            "second"
        );
        assert_eq!(fs::read_dir(f.support.join("desktop")).unwrap().count(), 2);
        assert_eq!(
            fs::read_dir(f.support.join("documents")).unwrap().count(),
            0
        );
    }

    #[test]
    fn cross_volume_source_change_before_retirement_is_preserved() {
        let f = Fixture::new();
        fs::write(f.support.join("desktop/a"), "original").unwrap();
        {
            let mut test = f.files.transfer_test.lock().unwrap();
            test.force_copy = true;
            test.hook = Some(Arc::new(|phase, _, plan| {
                if phase == "retire_original" {
                    fs::write(&plan.source_path, "newer user work").unwrap();
                }
            }));
        }
        let result =
            f.call(json!({"action":"move","paths":["a"],"destinationLocation":"documents"}));
        assert_eq!(result.status, ToolStatus::Partial);
        assert_eq!(
            fs::read_to_string(f.support.join("desktop/a")).unwrap(),
            "newer user work"
        );
        assert!(!f.support.join("documents/a").exists());
        let journal = f.files.load_journal().unwrap();
        assert!(
            !journal.transactions[0].plans[0]
                .transfer
                .as_ref()
                .unwrap()
                .backup
                .exists()
        );
    }

    #[test]
    fn cross_volume_destination_race_never_overwrites_new_entry() {
        let f = Fixture::new();
        fs::write(f.support.join("desktop/a"), "original").unwrap();
        {
            let mut test = f.files.transfer_test.lock().unwrap();
            test.force_copy = true;
            test.hook = Some(Arc::new(|phase, _, plan| {
                if phase == "publish_destination" {
                    fs::write(&plan.destination_path, "new destination").unwrap();
                }
            }));
        }
        let result =
            f.call(json!({"action":"move","paths":["a"],"destinationLocation":"documents"}));
        assert_eq!(result.status, ToolStatus::Partial);
        assert_eq!(
            fs::read_to_string(f.support.join("desktop/a")).unwrap(),
            "original"
        );
        assert_eq!(
            fs::read_to_string(f.support.join("documents/a")).unwrap(),
            "new destination"
        );
    }

    #[test]
    fn cross_volume_cancel_before_retirement_leaves_original_inode_and_no_published_copy() {
        let f = Fixture::new();
        let source = f.support.join("desktop/a");
        fs::write(&source, "original").unwrap();
        let before = identity(&fs::metadata(&source).unwrap());
        {
            let mut test = f.files.transfer_test.lock().unwrap();
            test.force_copy = true;
            test.cancel_phase = Some("retire_original".into());
        }
        let result =
            f.call(json!({"action":"move","paths":["a"],"destinationLocation":"documents"}));
        assert_eq!(result.status, ToolStatus::Rejected, "{:?}", result.output);
        assert_eq!(identity(&fs::metadata(&source).unwrap()), before);
        assert_eq!(
            fs::read_dir(f.support.join("documents")).unwrap().count(),
            0
        );
    }

    #[test]
    fn cross_volume_undo_refuses_newer_destination_work() {
        let f = Fixture::new();
        f.files.transfer_test.lock().unwrap().force_copy = true;
        fs::write(f.support.join("desktop/a"), "original").unwrap();
        let moved =
            f.call(json!({"action":"move","paths":["a"],"destinationLocation":"documents"}));
        assert_eq!(moved.status, ToolStatus::Succeeded);
        fs::write(f.support.join("documents/a"), "newer work").unwrap();
        let error=f.files.execute_sync(&ToolCall{id:"undo".into(),name:"file_action".into(),arguments:json!({"action":"undo_move","transactionID":moved.output["transactionID"]})},&CancellationToken::new()).unwrap_err();
        assert!(error.to_string().contains("changed"));
        assert_eq!(
            fs::read_to_string(f.support.join("documents/a")).unwrap(),
            "newer work"
        );
        assert!(!f.support.join("desktop/a").exists());
    }

    #[test]
    fn cancelled_committed_copy_retains_destination_and_restarts_without_deleting_backup() {
        let f = Fixture::new();
        fs::write(f.support.join("desktop/a"), "original").unwrap();
        {
            let mut test = f.files.transfer_test.lock().unwrap();
            test.force_copy = true;
            test.cancel_phase = Some("remove_original".into());
        }
        let result =
            f.call(json!({"action":"move","paths":["a"],"destinationLocation":"documents"}));
        assert_eq!(result.status, ToolStatus::Partial, "{:?}", result.output);
        assert_eq!(
            fs::read_to_string(f.support.join("documents/a")).unwrap(),
            "original"
        );
        let mut journal = f.files.load_journal().unwrap();
        let transfer = journal.transactions[0].plans[0].transfer.clone().unwrap();
        assert_eq!(fs::read_to_string(&transfer.backup).unwrap(), "original");
        journal.transactions[0].state = "committing".into();
        f.files.persist(&mut journal).unwrap();
        let restarted = FileTools::with_roots(f.support.clone(), (*f.files.roots).clone());
        let result = restarted
            .execute_sync(
                &ToolCall {
                    id: "inspect".into(),
                    name: "file_action".into(),
                    arguments: json!({"action":"list"}),
                },
                &CancellationToken::new(),
            )
            .unwrap();
        assert_eq!(result.status, ToolStatus::Succeeded);
        assert_eq!(fs::read_to_string(&transfer.backup).unwrap(), "original");
        assert_eq!(
            restarted.load_journal().unwrap().transactions[0].state,
            "partial"
        );
    }
    #[test]
    fn collision_never_overwrites_either_entry() {
        let f = Fixture::new();
        fs::write(f.support.join("desktop/a"), "source").unwrap();
        fs::write(f.support.join("documents/a"), "target").unwrap();
        assert!(f.files.execute_sync(&ToolCall{id:"c".into(),name:"file_action".into(),arguments:json!({"action":"move","paths":["a"],"destinationLocation":"documents"})},&CancellationToken::new()).is_err());
        assert_eq!(
            fs::read_to_string(f.support.join("documents/a")).unwrap(),
            "target"
        );
        assert!(f.support.join("desktop/a").exists());
    }
    #[test]
    fn undo_refuses_changed_moved_file() {
        let f = Fixture::new();
        fs::write(f.support.join("desktop/a"), "before").unwrap();
        let moved =
            f.call(json!({"action":"move","paths":["a"],"destinationLocation":"documents"}));
        fs::write(f.support.join("documents/a"), "new user work").unwrap();
        let call = ToolCall {
            id: "u".into(),
            name: "file_action".into(),
            arguments: json!({"action":"undo_move","transactionID":moved.output["transactionID"]}),
        };
        assert!(
            f.files
                .execute_sync(&call, &CancellationToken::new())
                .is_err()
        );
        assert_eq!(
            fs::read_to_string(f.support.join("documents/a")).unwrap(),
            "new user work"
        );
    }
    #[cfg(unix)]
    #[test]
    fn leaf_link_moves_as_link_and_parent_link_is_refused() {
        use std::os::unix::fs::symlink;
        let f = Fixture::new();
        let outside = f.support.join("outside");
        fs::create_dir(&outside).unwrap();
        fs::write(outside.join("target"), "protected").unwrap();
        symlink(outside.join("target"), f.support.join("desktop/link")).unwrap();
        let result =
            f.call(json!({"action":"move","paths":["link"],"destinationLocation":"documents"}));
        assert_eq!(result.status, ToolStatus::Succeeded);
        assert!(
            fs::symlink_metadata(f.support.join("documents/link"))
                .unwrap()
                .file_type()
                .is_symlink()
        );
        assert_eq!(
            fs::read_to_string(outside.join("target")).unwrap(),
            "protected"
        );
        symlink(&outside, f.support.join("desktop/parent")).unwrap();
        assert!(
            f.files
                .entry("desktop", "parent/target", false, false)
                .is_err()
        );
    }
    #[test]
    fn pagination_and_path_boundary_are_real() {
        let f = Fixture::new();
        for n in 0..73 {
            fs::write(f.support.join(format!("desktop/{n:03}.txt")), "x").unwrap();
        }
        let first = f.call(json!({"action":"list"}));
        assert_eq!(first.output["entries"].as_array().unwrap().len(), 50);
        assert_eq!(first.output["nextOffset"], 50);
        let second = f.call(json!({"action":"list","offset":50}));
        assert_eq!(second.output["entries"].as_array().unwrap().len(), 23);
        for path in ["../outside", "/tmp/file", "a/../../outside", "."] {
            assert!(relative_components(path, false).is_err());
        }
    }
    #[test]
    fn restart_reconciles_pending_without_replaying_native_mutations() {
        let f = Fixture::new();
        let source = f.support.join("desktop/a");
        let target = f.support.join("documents/a");
        fs::write(&source, "x").unwrap();
        let before = fingerprint(&source, &CancellationToken::new()).unwrap();
        let mut journal = MoveJournal {
            version: 1,
            transactions: vec![Transaction {
                id: "pending".into(),
                conversation_id: None,
                kind: "move".into(),
                state: "pending".into(),
                created_at: String::new(),
                plans: vec![MovePlan {
                    source_location: "desktop".into(),
                    source_relative: "a".into(),
                    destination_location: "documents".into(),
                    destination_relative: "a".into(),
                    source_path: source.clone(),
                    destination_path: target.clone(),
                    before,
                    after: None,
                    transfer: None,
                }],
            }],
        };
        f.files.persist(&mut journal).unwrap();
        rename_exclusive(&source, &target).unwrap();
        f.call(json!({"action":"list","location":"documents"}));
        assert!(target.exists());
        assert!(!source.exists());
        assert_eq!(
            f.files.load_journal().unwrap().transactions[0].state,
            "completed"
        );
    }

    #[test]
    fn undo_and_transaction_history_are_scoped_to_the_originating_conversation() {
        let f = Fixture::new();
        fs::write(f.support.join("desktop/a"), "original").unwrap();
        let token = CancellationToken::new();
        let moved=f.files.execute_scoped(&ToolCall{id:"move".into(),name:"file_action".into(),arguments:json!({"action":"move","paths":["a"],"destinationLocation":"documents"})},&token,Some("chat-a")).unwrap();
        for args in [
            json!({"action":"undo_move"}),
            json!({"action":"undo_move","transactionID":moved.output["transactionID"]}),
        ] {
            assert!(
                f.files
                    .execute_scoped(
                        &ToolCall {
                            id: "wrong-chat".into(),
                            name: "file_action".into(),
                            arguments: args
                        },
                        &token,
                        Some("chat-b")
                    )
                    .is_err()
            );
        }
        let list = f
            .files
            .execute_scoped(
                &ToolCall {
                    id: "list".into(),
                    name: "file_action".into(),
                    arguments: json!({"action":"list"}),
                },
                &token,
                Some("chat-b"),
            )
            .unwrap();
        assert!(
            list.output["recentTransactions"]
                .as_array()
                .unwrap()
                .is_empty()
        );
        let restored = f
            .files
            .execute_scoped(
                &ToolCall {
                    id: "restore".into(),
                    name: "file_action".into(),
                    arguments: json!({"action":"undo_move"}),
                },
                &token,
                Some("chat-a"),
            )
            .unwrap();
        assert_eq!(restored.status, ToolStatus::Succeeded);
        assert_eq!(
            fs::read_to_string(f.support.join("desktop/a")).unwrap(),
            "original"
        );
    }

    #[test]
    fn swift_move_history_import_preserves_exact_undo_and_conversation_binding() {
        let f = Fixture::new();
        fs::write(f.support.join("desktop/a"), "original").unwrap();
        let moved =
            f.call(json!({"action":"move","paths":["a"],"destinationLocation":"documents"}));
        let mut legacy = serde_json::to_value(f.files.load_journal().unwrap()).unwrap();
        fn swift_keys(value: &mut Value) {
            if let Some(array) = value.as_array_mut() {
                for item in array {
                    swift_keys(item)
                }
            }
            if let Some(object) = value.as_object_mut() {
                for value in object.values_mut() {
                    swift_keys(value)
                }
                object.remove("conversation_id");
                for (rust, swift) in [
                    ("created_at", "createdAt"),
                    ("source_location", "sourceLocation"),
                    ("source_relative", "sourceRelative"),
                    ("destination_location", "destinationLocation"),
                    ("destination_relative", "destinationRelative"),
                    ("source_path", "sourcePath"),
                    ("destination_path", "destinationPath"),
                    ("tree_signature", "treeSignature"),
                    ("modified", "modifiedSeconds"),
                    ("modified_ns", "modifiedNanos"),
                    ("changed", "changedSeconds"),
                    ("changed_ns", "changedNanos"),
                ] {
                    if let Some(value) = object.remove(rust) {
                        object.insert(
                            swift.into(),
                            if rust == "created_at" {
                                json!(1234.5)
                            } else {
                                value
                            },
                        );
                    }
                }
            }
        }
        swift_keys(&mut legacy);
        fs::write(
            f.files.journal.with_file_name("moves-v1.json"),
            serde_json::to_vec(&legacy).unwrap(),
        )
        .unwrap();
        fs::remove_file(&f.files.journal).unwrap();
        fs::write(f.support.join("history.json"),serde_json::to_vec(&json!({"sessions":[{"id":"chat-a","memory":{"actions":[format!("file_action: move, transaction {}",moved.output["transactionID"].as_str().unwrap())]}}]})).unwrap()).unwrap();
        let result = f
            .files
            .execute_scoped(
                &ToolCall {
                    id: "legacy-undo".into(),
                    name: "file_action".into(),
                    arguments: json!({"action":"undo_move"}),
                },
                &CancellationToken::new(),
                Some("chat-a"),
            )
            .unwrap();
        assert_eq!(result.status, ToolStatus::Succeeded);
        assert_eq!(
            fs::read_to_string(f.support.join("desktop/a")).unwrap(),
            "original"
        );
    }
}
