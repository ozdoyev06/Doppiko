use crate::types::{ToolCall, ToolResult, ToolStatus, Usage};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    Running,
    Paused,
    Backoff,
    NeedsReconciliation,
    Blocked,
    Completed,
    Cancelled,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Step {
    pub title: String,
    pub status: String,
    pub observation: String,
    pub evidence: Vec<String>,
    pub verified_request: Option<String>,
    pub verified_epoch: Option<u64>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Evidence {
    pub id: String,
    pub tool: String,
    pub step: Option<usize>,
    pub succeeded: bool,
    pub verified: bool,
    pub surface: Option<String>,
    pub revision: Option<u64>,
    pub epoch: u64,
    pub summary: String,
    pub artifact: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Invocation {
    pub call: ToolCall,
    pub step: Option<usize>,
    pub request_id: String,
    pub mutation: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Turn {
    pub text: String,
    pub calls: Vec<ToolCall>,
    pub results: Vec<ToolResult>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct GameGoal {
    pub active: bool,
    pub until_stopped: bool,
    pub duration_seconds: Option<f64>,
    pub controlled_seconds: f64,
    pub completed_plans: u64,
    pub awaiting_observation: bool,
}

impl GameGoal {
    pub fn parse(request: &str) -> Self {
        let lower = request.to_lowercase().replace('ё', "е");
        let words = lower
            .split(|c: char| !c.is_alphanumeric())
            .filter(|w| !w.is_empty())
            .collect::<Vec<_>>();
        let context = ["game", "motor coast", "игр", "гонк", "машин"]
            .iter()
            .any(|s| lower.contains(s))
            || lower.contains("drive for")
            || lower.contains("drive until");
        let imperative = words.iter().any(|word| {
            matches!(
                *word,
                "play"
                    | "drive"
                    | "race"
                    | "играй"
                    | "играйте"
                    | "поиграй"
                    | "поиграйте"
                    | "сыграй"
                    | "сыграйте"
                    | "доедь"
                    | "пройди"
                    | "победи"
                    | "управляй"
                    | "припаркуй"
                    | "рули"
                    | "порули"
                    | "езжай"
                    | "проедь"
            )
        });
        let infinitive = words.iter().any(|word| {
            matches!(
                *word,
                "играть" | "поиграть" | "сыграть" | "доехать" | "пройти" | "выиграть"
            )
        }) && words.first().is_some_and(|word| {
            matches!(
                *word,
                "можешь"
                    | "можете"
                    | "хочу"
                    | "давай"
                    | "надо"
                    | "нужно"
                    | "пожалуйста"
                    | "играть"
                    | "поиграть"
                    | "сыграть"
                    | "доехать"
                    | "пройти"
            )
        });
        let advice = [
            "how",
            "why",
            "what",
            "как ",
            "объясни",
            "расскажи",
            "научи",
            "teach",
        ]
        .iter()
        .any(|s| lower.starts_with(s))
            || lower.contains("teach me")
            || lower.contains("научить")
            || ["не играй", "не надо играть", "don't play", "do not play"]
                .iter()
                .any(|s| lower.starts_with(s));
        let media = [
            "music",
            "song",
            "playlist",
            "video",
            "piano",
            "guitar",
            "музык",
            "песн",
            "ролик",
            "видео",
            "пианино",
            "гитар",
        ]
        .iter()
        .any(|s| lower.contains(s));
        let active = (imperative || infinitive) && context && !advice && !media;
        let until_stopped = active
            && [
                "until i stop",
                "until i say stop",
                "until stopped",
                "пока не скажу",
                "пока я не скажу",
                "пока не остановлю",
                "пока я не остановлю",
            ]
            .iter()
            .any(|s| lower.contains(s));
        let duration_seconds = if active && !until_stopped {
            requested_duration(&lower)
        } else {
            None
        };
        Self {
            active,
            until_stopped,
            duration_seconds,
            ..Self::default()
        }
    }

    pub fn record(&mut self, call: &ToolCall, result: &ToolResult) {
        if call.name != "game_input"
            || call.arguments["action"].as_str().unwrap_or("perform") != "perform"
            || !(result.status == ToolStatus::Succeeded
                || result.output["status"] == "focus_returned")
        {
            return;
        }
        let seconds = result.output["controlledSeconds"]
            .as_f64()
            .or_else(|| result.output["controlled_seconds"].as_f64())
            .unwrap_or(0.0);
        let downs = result.output["keyDownCount"]
            .as_u64()
            .or_else(|| result.output["key_down_count"].as_u64())
            .unwrap_or(0);
        let maximum = call.arguments["roles"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|r| {
                r["durationSeconds"]
                    .as_f64()
                    .or_else(|| r["duration_seconds"].as_f64())
            })
            .fold(0.0_f64, f64::max);
        if result.output["scope"] == "input_lease"
            && downs > 0
            && seconds.is_finite()
            && seconds > 0.0
            && seconds <= maximum + 0.000_001
        {
            self.controlled_seconds += seconds;
            self.completed_plans += 1;
            self.awaiting_observation = true;
        }
    }
}

fn requested_duration(text: &str) -> Option<f64> {
    let tokens = text.split_whitespace().collect::<Vec<_>>();
    for (index, token) in tokens.iter().enumerate() {
        if index > 0
            && matches!(
                tokens[index - 1],
                "по" | "every" | "каждые" | "каждую" | "каждый"
            )
        {
            continue;
        }
        let token = token.trim_matches(|c: char| !c.is_alphanumeric() && c != '.' && c != ',');
        let (value, end) = if token.starts_with(|c: char| c.is_ascii_digit()) {
            let end = token
                .char_indices()
                .find(|(_, c)| !c.is_ascii_digit() && *c != '.' && *c != ',')
                .map(|(i, _)| i)
                .unwrap_or(token.len());
            let Ok(value) = token[..end].replace(',', ".").parse::<f64>() else {
                continue;
            };
            (value, end)
        } else {
            let value = match token {
                "one" | "a" | "an" | "один" | "одну" | "одного" | "одной" => 1.,
                "two" | "два" | "две" => 2.,
                "three" | "три" => 3.,
                "four" | "четыре" => 4.,
                "five" | "пять" => 5.,
                "six" | "шесть" => 6.,
                "seven" | "семь" => 7.,
                "eight" | "восемь" => 8.,
                "nine" | "девять" => 9.,
                "ten" | "десять" => 10.,
                "twelve" | "двенадцать" => 12.,
                "twenty-four" | "сутки" => 24.,
                _ => continue,
            };
            (value, token.len())
        };
        if !value.is_finite() || value <= 0.0 {
            continue;
        }
        let attached = token[end..].trim_matches(|c: char| !c.is_alphabetic());
        let unit = if attached.is_empty() {
            tokens
                .get(index + 1)
                .copied()
                .unwrap_or("")
                .trim_matches(|c: char| !c.is_alphabetic())
        } else {
            attached
        };
        let following = tokens
            .get(index + if attached.is_empty() { 2 } else { 1 })
            .copied()
            .unwrap_or("");
        if following.starts_with("нажат")
            || matches!(
                following,
                "pulses" | "pulse" | "presses" | "lease" | "leases"
            )
        {
            continue;
        }
        let factor = if matches!(
            unit,
            "s" | "sec" | "secs" | "second" | "seconds" | "сек" | "с"
        ) || unit.starts_with("секунд")
        {
            1.0
        } else if matches!(unit, "m" | "min" | "mins" | "мин")
            || unit.starts_with("minute")
            || unit.starts_with("минут")
        {
            60.0
        } else if matches!(unit, "h" | "hr" | "hrs" | "ч")
            || unit.starts_with("hour")
            || unit.starts_with("час")
        {
            3600.0
        } else {
            continue;
        };
        let duration = value * factor;
        if duration.is_finite() {
            return Some(duration);
        }
    }
    None
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct TaskState {
    pub version: u32,
    pub id: String,
    pub original_request: String,
    #[serde(default)]
    pub conversation_id: Option<String>,
    #[serde(default)]
    pub conversation_history: Vec<Value>,
    pub created_at: String,
    pub updated_at: String,
    pub phase: Phase,
    pub steps: Vec<Step>,
    pub evidence: Vec<Evidence>,
    pub surfaces: BTreeMap<String, u64>,
    pub effect_epoch: u64,
    pub pending: Option<Invocation>,
    pub unresolved: Vec<Invocation>,
    pub reconciliation_required: bool,
    pub reconciliation_reason: Option<String>,
    pub recent: Vec<Turn>,
    pub compacted: Vec<String>,
    pub usage: Usage,
    pub rounds: u64,
    pub event_sequence: u64,
    pub final_reminders: u32,
    pub stall_recoveries: u32,
    pub last_progress: Option<String>,
    pub snapshot_artifact: Option<String>,
    pub game: GameGoal,
    pub artwork_required: bool,
    pub artwork_observed: bool,
    #[serde(default)]
    pub artwork_changed: bool,
    pub last_error: Option<String>,
}

impl TaskState {
    pub fn sanitize_narrative(&mut self) {
        self.original_request = crate::privacy::sanitize(&self.original_request);
        for value in &mut self.conversation_history {
            crate::privacy::sanitize_tool_value(value);
        }
        for step in &mut self.steps {
            step.title = crate::privacy::sanitize(&step.title);
            step.observation = crate::privacy::sanitize(&step.observation);
        }
        for item in &mut self.evidence {
            item.summary = crate::privacy::sanitize(&item.summary);
        }
        for turn in &mut self.recent {
            turn.text = crate::privacy::sanitize(&turn.text);
            for result in &mut turn.results {
                crate::privacy::sanitize_tool_value(&mut result.output);
            }
        }
        for text in &mut self.compacted {
            *text = crate::privacy::sanitize(text);
        }
        for value in [
            &mut self.reconciliation_reason,
            &mut self.last_error,
            &mut self.last_progress,
        ] {
            if let Some(text) = value {
                *text = crate::privacy::sanitize(text);
            }
        }
    }
    pub fn new(id: String, request: String) -> Self {
        let lower = request.to_lowercase();
        let artwork_required = [
            "draw ",
            "paint ",
            "нарис",
            "создай рисун",
            "создай иллюстрац",
            "create artwork",
            "make a sketch",
        ]
        .iter()
        .any(|s| lower.contains(s))
            && ![
                "on the screen",
                "на экране",
                "обвед",
                "highlight",
                "wallpaper",
                "обоях",
            ]
            .iter()
            .any(|s| lower.contains(s));
        let game = GameGoal::parse(&request);
        let now = chrono::Utc::now().to_rfc3339();
        Self {
            version: 1,
            id,
            original_request: request,
            conversation_id: None,
            conversation_history: vec![],
            created_at: now.clone(),
            updated_at: now,
            phase: Phase::Running,
            steps: vec![],
            evidence: vec![],
            surfaces: BTreeMap::new(),
            effect_epoch: 0,
            pending: None,
            unresolved: vec![],
            reconciliation_required: false,
            reconciliation_reason: None,
            recent: vec![],
            compacted: vec![],
            usage: Usage::default(),
            rounds: 0,
            event_sequence: 0,
            final_reminders: 0,
            stall_recoveries: 0,
            last_progress: None,
            snapshot_artifact: None,
            game,
            artwork_required,
            artwork_observed: false,
            artwork_changed: false,
            last_error: None,
        }
    }

    pub fn current_step(&self) -> Option<usize> {
        self.steps
            .iter()
            .position(|s| s.status == "in_progress")
            .or_else(|| {
                self.steps
                    .iter()
                    .position(|s| s.status != "completed" || s.evidence.is_empty())
            })
            .map(|i| i + 1)
    }

    pub fn add_evidence(
        &mut self,
        result: &ToolResult,
        step: Option<usize>,
        artifact: Option<String>,
    ) -> String {
        let id = uuid::Uuid::new_v4().to_string();
        if let (Some(surface), Some(revision)) = (&result.surface, result.revision) {
            self.surfaces.insert(surface.clone(), revision);
        }
        self.evidence.push(Evidence {
            id: id.clone(),
            tool: result.name.clone(),
            step,
            succeeded: result.status == ToolStatus::Succeeded,
            verified: result.status == ToolStatus::Succeeded && !result.requires_observation,
            surface: result.surface.clone(),
            revision: result.revision,
            epoch: self.effect_epoch,
            summary: bounded(&result.output.to_string(), 1400),
            artifact,
        });
        if self.evidence.len() > 32 {
            self.evidence.drain(..self.evidence.len() - 32);
        }
        id
    }

    pub fn add_usage(&mut self, usage: &Usage) {
        self.usage.input_tokens = self.usage.input_tokens.saturating_add(usage.input_tokens);
        self.usage.output_tokens = self.usage.output_tokens.saturating_add(usage.output_tokens);
        self.usage.cached_input_tokens = self
            .usage
            .cached_input_tokens
            .saturating_add(usage.cached_input_tokens);
        self.usage.cache_write_tokens = self
            .usage
            .cache_write_tokens
            .saturating_add(usage.cache_write_tokens);
        self.usage.web_search_calls = self
            .usage
            .web_search_calls
            .saturating_add(usage.web_search_calls);
        if usage.estimated_usd.is_finite() && usage.estimated_usd >= 0.0 {
            self.usage.estimated_usd += usage.estimated_usd;
        }
    }

    pub fn evidence_valid(
        &self,
        evidence: &Evidence,
        visible: &BTreeSet<String>,
        step: Option<usize>,
    ) -> bool {
        visible.contains(&evidence.id)
            && evidence.succeeded
            && evidence.verified
            && evidence.step == step
            && evidence.epoch == self.effect_epoch
            && match (&evidence.surface, evidence.revision) {
                (Some(surface), Some(revision)) => self.surfaces.get(surface) == Some(&revision),
                (None, None) => true,
                _ => false,
            }
    }

    pub fn finalization_problem(&self) -> Option<String> {
        if self.reconciliation_required {
            return Some("An interrupted operation has an unknown outcome. Inspect native state and reconcile it before continuing.".into());
        }
        if self.game.awaiting_observation {
            return Some("A fresh frame must be inspected after the last game lease.".into());
        }
        if self.game.active {
            if self.game.until_stopped {
                return Some("The user requested continued play until Stop; keep playing in observed short plans.".into());
            }
            if let Some(seconds) = self.game.duration_seconds {
                if self.game.controlled_seconds + 0.000_001 < seconds {
                    return Some(format!(
                        "The game task still needs {:.2} seconds of actual delivered control; model/network/focus waiting does not count.",
                        seconds - self.game.controlled_seconds
                    ));
                }
            } else if self.steps.is_empty() {
                return Some("The game objective needs a task plan and current observed completion evidence.".into());
            }
        }
        if self.artwork_required && (!self.artwork_observed || !self.artwork_changed) {
            return Some("Create the requested document using canvas_action and inspect its actual rendered image before finalizing.".into());
        }
        if let Some(step) = self.steps.iter().find(|s| s.status == "blocked") {
            return Some(format!("Blocked: {}", step.observation));
        }
        if !self.steps.is_empty() {
            if self.steps.iter().any(|s| {
                s.status != "completed" || s.evidence.is_empty() || s.verified_request.is_none()
            }) {
                return Some("The original task still has incomplete or unverified plan steps. Continue with actual actions or report a specific blocker.".into());
            }
            if self.steps.iter().filter_map(|s| s.verified_epoch).max() != Some(self.effect_epoch) {
                return Some(
                    "The latest mutation has not been verified in a later model request.".into(),
                );
            }
        }
        None
    }

    pub fn prompt(&self) -> Value {
        json!({"task_id":self.id,"original_request":self.original_request,"phase":self.phase,
            "steps":self.steps,"current_step":self.current_step(),"recent_evidence":self.evidence,
            "reconciliation_required":self.reconciliation_required,"reconciliation_reason":self.reconciliation_reason,
            "game":self.game,"artwork_required":self.artwork_required,"artwork_observed":self.artwork_observed,
            "compacted_history":self.compacted,"rounds":self.rounds,"usage":self.usage})
    }
}

pub fn bounded(text: &str, maximum: usize) -> String {
    text.chars().take(maximum).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn user_duration_is_not_a_keyboard_lease() {
        let goal = GameGoal::parse("Play this game for 4 hours");
        assert_eq!(goal.duration_seconds, Some(14400.0));
        assert_eq!(
            GameGoal::parse("Играй в игру четыре часа").duration_seconds,
            Some(14_400.0)
        );
        assert_eq!(
            GameGoal::parse("Play this game for three hours").duration_seconds,
            Some(10_800.0)
        );
        let goal = GameGoal::parse("Играй в игру пока я не скажу стоп");
        assert!(goal.until_stopped);
        assert!(!GameGoal::parse("Как играть в эту игру?").active);
        assert_eq!(
            GameGoal::parse("Drive for 4h").duration_seconds,
            Some(14400.0)
        );
        assert_eq!(
            GameGoal::parse("Поиграй в игру 1,5 минуты").duration_seconds,
            Some(90.0)
        );
        assert!(GameGoal::parse("Играй в игру по 3 секунды пока я не скажу стоп").until_stopped);
        for text in [
            "Display the game window",
            "Я люблю играть в игры",
            "Can you teach me to play this game?",
            "Play game music",
        ] {
            assert!(!GameGoal::parse(text).active, "{text}");
        }
    }
    #[test]
    fn evidence_needs_request_step_and_current_revision() {
        let mut state = TaskState::new("task".into(), "change field".into());
        state.steps.push(Step {
            title: "change".into(),
            status: "pending".into(),
            observation: String::new(),
            evidence: vec![],
            verified_request: None,
            verified_epoch: None,
        });
        let call = ToolCall {
            id: "call".into(),
            name: "read_ui".into(),
            arguments: json!({}),
        };
        let mut result = ToolResult::success(&call, json!({"value":"changed"}));
        result.surface = Some("desktop".into());
        result.revision = Some(1);
        let id = state.add_evidence(&result, Some(1), None);
        assert!(!state.evidence_valid(&state.evidence[0], &BTreeSet::new(), Some(1)));
        let shown = BTreeSet::from([id]);
        assert!(state.evidence_valid(&state.evidence[0], &shown, Some(1)));
        assert!(!state.evidence_valid(&state.evidence[0], &shown, Some(2)));
        state.surfaces.insert("desktop".into(), 2);
        assert!(!state.evidence_valid(&state.evidence[0], &shown, Some(1)));
    }
}
