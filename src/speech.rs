//! Pure text planning for one streamed spoken answer. No audio or network IO.
//!
//! A returned fragment is committed to the caller's serialized TTS queue and
//! immediately consumes its allowance. An ambiguous audio failure must not
//! cause the caller to request the same fragment again. A changed committed
//! prefix is surfaced explicitly instead of blindly replaying the answer.

#[derive(Clone, Debug)]
pub struct SpeechTextPlan {
    max_chars: usize,
    max_utterances: usize,
    reserved_chars: usize,
    utterances: usize,
    committed_prefix: Option<String>,
    latest_preview: String,
    finalized: bool,
    revision_changed: bool,
    generation: u64,
}

impl Default for SpeechTextPlan {
    fn default() -> Self {
        Self::new(320, 2)
    }
}

impl SpeechTextPlan {
    pub fn new(max_chars: usize, max_utterances: usize) -> Self {
        Self {
            max_chars,
            max_utterances,
            reserved_chars: 0,
            utterances: 0,
            committed_prefix: None,
            latest_preview: String::new(),
            finalized: false,
            revision_changed: false,
            generation: 0,
        }
    }

    /// Accept an accumulated public final-answer text snapshot. At most one
    /// complete early sentence is returned. Tool commentary is filtered by
    /// the caller before this method; it is not an accepted final answer.
    pub fn preview(&mut self, text: &str) -> Option<String> {
        if self.finalized || self.max_utterances == 0 || self.max_chars == 0 {
            return None;
        }
        let text = spoken_text(text);
        if let Some(prefix) = &self.committed_prefix {
            // A shorter snapshot can be a reconnect/retry prefix. It is not
            // evidence that previously committed speech should be repeated.
            if !text.starts_with(prefix) && !prefix.starts_with(&text) {
                self.revision_changed = true;
            }
            self.latest_preview = text;
            return None;
        }
        self.latest_preview = text.clone();
        if self.utterances >= self.max_utterances {
            return None;
        }
        let limit = self.remaining().min(180);
        let sentence = first_sentence(&text, limit)?;
        self.commit(&sentence);
        self.committed_prefix = Some(sentence.clone());
        Some(sentence)
    }

    /// Finalize once using the authoritative completed text. Only the exact
    /// unsaid suffix is eligible after early speech. A rewritten or shortened
    /// prefix yields no speculative audio; the caller can inspect
    /// `needs_correction()` and show/correct the final answer explicitly.
    pub fn finalize(&mut self, full: &str) -> Option<String> {
        if self.finalized {
            return None;
        }
        self.finalized = true;
        let full = spoken_text(full);
        let remainder = if let Some(prefix) = &self.committed_prefix {
            if let Some(remainder) = full.strip_prefix(prefix) {
                remainder.trim_start().to_string()
            } else {
                self.revision_changed = true;
                return None;
            }
        } else {
            full
        };
        if self.utterances >= self.max_utterances {
            return None;
        }
        let fragment = bounded_text(&remainder, self.remaining());
        if fragment.is_empty() {
            return None;
        }
        self.commit(&fragment);
        Some(fragment)
    }

    /// Start another provider attempt within the same spoken answer. Already
    /// committed speech and its budget remain; an identical regenerated
    /// sentence cannot enter the audio queue twice.
    pub fn reset_for_retry(&mut self) {
        self.latest_preview.clear();
        self.finalized = false;
        self.revision_changed = false;
    }

    /// Start a new answer. The caller must cancel old audio tasks/queues and
    /// reject their callbacks using the changed generation before continuing.
    pub fn reset(&mut self) {
        self.generation = self.generation.wrapping_add(1);
        self.reserved_chars = 0;
        self.utterances = 0;
        self.committed_prefix = None;
        self.latest_preview.clear();
        self.finalized = false;
        self.revision_changed = false;
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }
    pub fn needs_correction(&self) -> bool {
        self.revision_changed
    }
    pub fn reserved_characters(&self) -> usize {
        self.reserved_chars
    }
    pub fn utterance_count(&self) -> usize {
        self.utterances
    }
    pub fn remaining(&self) -> usize {
        self.max_chars.saturating_sub(self.reserved_chars)
    }
    fn commit(&mut self, text: &str) {
        self.reserved_chars += text.chars().count();
        self.utterances += 1;
    }
}

/// Stable normalization for both preview and final-prefix matching. Preserve
/// readable link labels and mathematical symbols; omit URLs and code fences.
pub fn spoken_text(raw: &str) -> String {
    let raw = raw.chars().take(64_000).collect::<String>();
    let lines = raw
        .lines()
        .map(strip_line_markup)
        .collect::<Vec<_>>()
        .join("\n");
    let mut output = String::new();
    let mut index = 0;
    let mut code = false;
    while index < lines.len() {
        let tail = &lines[index..];
        if tail.starts_with("```") {
            code = !code;
            index += 3;
            output.push(' ');
            continue;
        }
        let character = tail.chars().next().expect("nonempty UTF-8 tail");
        if code {
            index += character.len_utf8();
            continue;
        }
        if tail.starts_with("https://") || tail.starts_with("http://") {
            index += tail.find(char::is_whitespace).unwrap_or(tail.len());
            output.push(' ');
            continue;
        }
        if character == '【' {
            index += tail
                .find('】')
                .map(|end| end + '】'.len_utf8())
                .unwrap_or(tail.len());
            output.push(' ');
            continue;
        }
        if character == '[' {
            if let Some(end) = tail.find(']') {
                let label = &tail[1..end];
                if tail[end + 1..].starts_with('(') {
                    if let Some(close) = tail[end + 2..].find(')') {
                        output.push_str(label);
                        index += end + 2 + close + 1;
                        continue;
                    }
                }
                if !label.is_empty()
                    && label.chars().all(|c| {
                        c.is_ascii_digit() || c.is_whitespace() || matches!(c, ',' | '-' | '–')
                    })
                {
                    index += end + 1;
                    output.push(' ');
                    continue;
                }
            }
        }
        if tail.starts_with("**") || tail.starts_with("__") {
            index += 2;
            continue;
        }
        if character == '`' {
            index += 1;
            continue;
        }
        output.push(character);
        index += character.len_utf8();
    }
    output.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn strip_line_markup(line: &str) -> &str {
    let mut line = line.trim_start();
    while line.starts_with('#') || line.starts_with('>') {
        line = line[1..].trim_start();
    }
    if line.starts_with("- ") || line.starts_with("* ") || line.starts_with("+ ") {
        return line[2..].trim_start();
    }
    let digits = line.bytes().take_while(u8::is_ascii_digit).count();
    if digits > 0 {
        let suffix = &line[digits..];
        if suffix.starts_with(". ") || suffix.starts_with(") ") {
            return suffix[2..].trim_start();
        }
    }
    line
}

fn first_sentence(text: &str, max_chars: usize) -> Option<String> {
    if max_chars == 0 {
        return None;
    }
    let characters = text.char_indices().collect::<Vec<_>>();
    for (position, (offset, character)) in characters.iter().enumerate() {
        if position + 1 > max_chars {
            return None;
        }
        if !matches!(character, '.' | '!' | '?' | '。' | '！' | '？' | '…') {
            continue;
        }
        let mut end = offset + character.len_utf8();
        while let Some(next) = text[end..].chars().next() {
            if matches!(next, '"' | '\'' | '”' | '’' | '»' | ')' | ']') {
                end += next.len_utf8();
            } else {
                break;
            }
        }
        let following = text[end..].chars().next();
        let ideographic = matches!(character, '。' | '！' | '？');
        if !ideographic && following.is_some_and(|c| !c.is_whitespace()) {
            continue;
        }
        if *character == '.' && abbreviation_or_decimal(text, *offset) {
            continue;
        }
        let sentence = text[..end].trim();
        let length = sentence.chars().count();
        if length > max_chars {
            return None;
        }
        let cjk = sentence.chars().filter(|c| is_cjk(*c)).count();
        if (length >= 16 && sentence.split_whitespace().count() >= 2) || cjk >= 8 {
            return Some(sentence.to_string());
        }
    }
    None
}

fn abbreviation_or_decimal(text: &str, period: usize) -> bool {
    let before = &text[..period];
    let after = &text[period + 1..];
    if before.chars().last().is_some_and(|c| c.is_ascii_digit())
        && after.chars().next().is_some_and(|c| c.is_ascii_digit())
    {
        return true;
    }
    let token = before
        .split_whitespace()
        .last()
        .unwrap_or("")
        .trim_start_matches(['(', '[', '"', '\'', '«']);
    let lower = token.to_lowercase();
    if [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc", "e.g", "i.e", "no", "fig",
        "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec", "г",
        "ул", "д", "им", "рис", "см", "напр", "проф", "тов", "др", "т.д", "т.п", "т.е",
    ]
    .contains(&lower.as_str())
    {
        return true;
    }
    if token.chars().count() == 1 && token.chars().next().is_some_and(|c| c.is_ascii_uppercase()) {
        return true;
    }
    ["т. д", "т. п", "т. е"]
        .iter()
        .any(|suffix| before.to_lowercase().ends_with(suffix))
}

fn is_cjk(c: char) -> bool {
    matches!(c as u32,0x3400..=0x9fff|0x3040..=0x30ff|0xac00..=0xd7af)
}

/// The allowance counts Unicode scalar values, never UTF-8 bytes. Prefer a
/// word boundary and avoid ending in a combining/emoji join sequence.
fn bounded_text(text: &str, limit: usize) -> String {
    if limit == 0 {
        return String::new();
    }
    if text.chars().count() <= limit {
        return text.trim().into();
    }
    let mut end = text
        .char_indices()
        .nth(limit)
        .map(|(i, _)| i)
        .unwrap_or(text.len());
    let mut prefix = &text[..end];
    if let Some(space) = prefix.rfind(char::is_whitespace) {
        if prefix[..space].chars().count() >= limit / 2 {
            end = space;
            prefix = &text[..end];
        }
    }
    let next = text[end..].chars().next();
    let last = prefix.chars().last();
    if next.is_some_and(is_continuation) || last == Some('\u{200d}') {
        let safe = prefix.rfind(char::is_whitespace).unwrap_or(0);
        prefix = &prefix[..safe];
    } else if next.is_some_and(is_regional_indicator) && last.is_some_and(is_regional_indicator) {
        let trailing = prefix
            .chars()
            .rev()
            .take_while(|c| is_regional_indicator(*c))
            .count();
        if trailing % 2 == 1 {
            prefix = &prefix[..prefix.char_indices().last().map(|(i, _)| i).unwrap_or(0)];
        }
    }
    prefix.trim().to_string()
}
fn is_continuation(c: char) -> bool {
    matches!(c as u32,0x0300..=0x036f|0x1ab0..=0x1aff|0x1dc0..=0x1dff|0x20d0..=0x20ff|0xfe00..=0xfe0f|0xfe20..=0xfe2f|0x1f3fb..=0x1f3ff|0xe0100..=0xe01ef)
        || c == '\u{200d}'
}
fn is_regional_indicator(c: char) -> bool {
    matches!(c as u32, 0x1f1e6..=0x1f1ff)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn early_sentence_and_final_suffix_are_each_emitted_once() {
        let mut plan = SpeechTextPlan::default();
        let first = "The requested result is visible.";
        assert_eq!(plan.preview("The requested result is vis"), None);
        assert_eq!(plan.preview(first), Some(first.into()));
        assert_eq!(
            plan.preview(&format!("{first} More text is arriving")),
            None
        );
        assert_eq!(
            plan.finalize(&format!("{first} Everything is saved.")),
            Some("Everything is saved.".into())
        );
        assert_eq!(plan.finalize("Everything is saved."), None);
        assert_eq!(plan.utterance_count(), 2);
    }
    #[test]
    fn decimals_titles_and_initials_do_not_end_the_sentence() {
        let mut plan = SpeechTextPlan::default();
        let text =
            "I asked Dr. A. Smith to inspect version 2.5 before continuing. Another sentence.";
        assert_eq!(
            plan.preview(text),
            Some("I asked Dr. A. Smith to inspect version 2.5 before continuing.".into())
        );
        let mut russian = SpeechTextPlan::default();
        assert_eq!(
            russian.preview("На ул. Абая показано 3.14 метра. Всё готово."),
            Some("На ул. Абая показано 3.14 метра.".into())
        );
    }
    #[test]
    fn multilingual_quotes_and_emoji_are_not_broken() {
        let mut russian = SpeechTextPlan::default();
        let first = "Готово: рисунок уже открыт!";
        assert_eq!(russian.preview(first), Some(first.into()));
        let mut cjk = SpeechTextPlan::default();
        assert_eq!(
            cjk.preview("这个任务已经顺利完成。现在继续检查。"),
            Some("这个任务已经顺利完成。".into())
        );
        let mut quoted = SpeechTextPlan::default();
        assert_eq!(
            quoted.preview("The result is «already visible.» Next."),
            Some("The result is «already visible.»".into())
        );
        let mut emoji = SpeechTextPlan::new(12, 2);
        let text = emoji.finalize("Hello 👨‍👩‍👧‍👦 wonderful world").unwrap();
        assert!(text.chars().count() <= 12);
        assert!(!text.ends_with('\u{200d}'));
    }
    #[test]
    fn changed_or_shortened_final_never_blindly_replays_committed_speech() {
        let mut plan = SpeechTextPlan::default();
        assert!(plan.preview("The current setting is disabled.").is_some());
        assert_eq!(plan.preview("The current setting is enabled."), None);
        assert!(plan.needs_correction());
        assert_eq!(
            plan.finalize("The current setting is enabled. It was saved."),
            None
        );
        let mut shortened = SpeechTextPlan::default();
        shortened.preview("The result is already visible.");
        assert_eq!(shortened.finalize("The result is already"), None);
        assert!(shortened.needs_correction());
    }
    #[test]
    fn incomplete_retry_keeps_committed_prefix_and_budget() {
        let mut plan = SpeechTextPlan::default();
        let first = "The result is already visible.";
        plan.preview(first);
        let charged = plan.reserved_characters();
        plan.reset_for_retry();
        assert_eq!(plan.preview(first), None);
        assert_eq!(plan.reserved_characters(), charged);
        assert_eq!(
            plan.finalize(&format!("{first} Now the final text is complete.")),
            Some("Now the final text is complete.".into())
        );
        assert_eq!(plan.utterance_count(), 2);
        let old = plan.generation();
        plan.reset();
        assert_ne!(old, plan.generation());
        assert_eq!(plan.reserved_characters(), 0);
        assert_eq!(plan.preview(first), Some(first.into()));
    }
    #[test]
    fn code_urls_citations_and_markdown_do_not_leak_into_speech() {
        let text = "## Result\n**See [the report](https://example.test/a)** [1, 2].\n```rust\nlet secret = 42;\n```\nDone. https://example.test";
        let spoken = spoken_text(text);
        assert_eq!(spoken, "Result See the report . Done.");
        assert!(!spoken.contains("secret"));
        assert_eq!(spoken_text("2 * 3 = 6."), "2 * 3 = 6.");
    }
    #[test]
    fn total_allowance_and_utterance_limits_are_strict_unicode_counts() {
        let mut plan = SpeechTextPlan::new(40, 2);
        let first = plan.preview("Этот рисунок уже готов.").unwrap();
        let rest = plan
            .finalize("Этот рисунок уже готов. Остальные детали показаны на экране.")
            .unwrap();
        assert!(first.chars().count() + rest.chars().count() <= 40);
        assert_eq!(plan.utterance_count(), 2);
        let mut one = SpeechTextPlan::new(320, 1);
        one.preview("The drawing is already visible.");
        assert_eq!(
            one.finalize("The drawing is already visible. More text."),
            None
        );
        let mut zero = SpeechTextPlan::new(0, 0);
        assert_eq!(zero.preview("This sentence should never be spoken."), None);
        assert_eq!(zero.finalize("Nor this one."), None);
    }
    #[test]
    fn long_incomplete_sentence_waits_for_final_instead_of_cutting_early() {
        let mut plan = SpeechTextPlan::default();
        let long = format!("{}.", "word ".repeat(50));
        assert_eq!(plan.preview(&long), None);
        assert!(plan.finalize(&long).is_some());
        assert_eq!(plan.utterance_count(), 1);
        assert_eq!(bounded_text("🇰🇿🇨🇦", 1), "");
        assert_eq!(bounded_text("cafe\u{301}", 4), "");
    }
}
