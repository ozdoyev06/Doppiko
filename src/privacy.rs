//! Credential redaction shared by chat/history and durable task records.
//! Match explicit provider formats and credential assignments; ordinary words
//! such as “token budget”, “password reset” or “API keys” are not credentials.
use regex::Regex;
use std::{ops::Range, sync::OnceLock};

const REDACTED: &str = "[REDACTED]";
struct Patterns {
    openai: Regex,
    github: Regex,
    authorization: Regex,
    scheme: Regex,
    assignment: Regex,
}
fn patterns() -> &'static Patterns {
    static PATTERNS: OnceLock<Patterns> = OnceLock::new();
    PATTERNS.get_or_init(|| Patterns {
        // Provider prefixes and minimum lengths mirror ConversationMemory.swift.
        openai: Regex::new(r"sk-(?:proj-)?[A-Za-z0-9_-]{20,}").expect("constant OpenAI credential pattern"),
        github: Regex::new(r"(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})").expect("constant GitHub credential pattern"),
        authorization: Regex::new(r#"(?i)\b(?:proxy-)?authorization["']?\s*:\s*["']?(?:bearer|basic)\s+(?P<value>[A-Za-z0-9_+/.=-]{12,})"#).expect("constant authorization pattern"),
        scheme: Regex::new(r"(?i)\b(?:bearer|basic)\s+(?P<value>[A-Za-z0-9_+/.=-]{12,})").expect("constant auth scheme pattern"),
        assignment: Regex::new(r#"(?i)(?:^|[^\p{L}\p{N}_])["']?(?:api[_ -]?key|password|пароль|token)["']?\s*[:=]\s*["']?(?P<value>[^"'\s,;}]+)"#).expect("constant credential assignment pattern"),
    })
}

/// Redact credential values without normalizing or truncating the surrounding
/// text. Original UTF-8, whitespace, quoting and line endings remain intact.
/// Already redacted values remain unchanged, so applying this twice is safe.
pub fn sanitize(text: &str) -> String {
    let spans = secret_spans(text);
    if spans.is_empty() {
        return text.to_owned();
    }
    let mut output = String::with_capacity(text.len());
    let mut cursor = 0;
    for span in spans {
        output.push_str(&text[cursor..span.start]);
        output.push_str(REDACTED);
        cursor = span.end;
    }
    output.push_str(&text[cursor..]);
    output
}

/// Uses exactly the same rules as sanitize, including idempotent placeholders.
/// It does not classify a message from vague security-related vocabulary.
pub fn contains_secret(text: &str) -> bool {
    !secret_spans(text).is_empty()
}

/// Redact prose leaves in a typed tool result, without regexing serialized JSON.
/// Exact identities, paths, URLs, image data and numeric geometry remain data.
/// This is for model-facing results, not native protected undo/checkpoint stores.
pub fn sanitize_tool_value(value: &mut serde_json::Value) {
    sanitize_tool_leaf(value, false);
}
fn sanitize_tool_leaf(value: &mut serde_json::Value, exact: bool) {
    match value {
        serde_json::Value::String(text) => {
            let image = text
                .get(..11)
                .is_some_and(|prefix| prefix.eq_ignore_ascii_case("data:image/"));
            if !exact && !image && !is_url(text) {
                *text = sanitize(text);
            }
        }
        serde_json::Value::Array(values) => {
            for value in values {
                sanitize_tool_leaf(value, exact);
            }
        }
        serde_json::Value::Object(fields) => {
            // A directory listing's name is also an exact filename. Generic
            // names/titles elsewhere can be visible prose and are sanitized.
            let file_entry = (fields
                .get("isDirectory")
                .is_some_and(serde_json::Value::is_boolean)
                || fields
                    .get("is_directory")
                    .is_some_and(serde_json::Value::is_boolean))
                && ["path", "relativePath", "relative_path"]
                    .iter()
                    .any(|key| fields.contains_key(*key));
            for (key, value) in fields {
                // Objects always retain their structure; an array of URL
                // records may contain prose titles that still need redaction.
                sanitize_tool_leaf(
                    value,
                    exact_tool_field(key) || (file_entry && key == "name"),
                );
            }
        }
        _ => {}
    }
}
fn exact_tool_field(key: &str) -> bool {
    let lower = key.to_ascii_lowercase();
    if [
        "id",
        "ids",
        "identifier",
        "identifiers",
        "path",
        "paths",
        "url",
        "urls",
        "uri",
        "uris",
        "href",
    ]
    .contains(&lower.as_str())
    {
        return true;
    }
    [
        "_id",
        "_ids",
        "_identifier",
        "_identifiers",
        "_path",
        "_paths",
        "_url",
        "_urls",
        "_uri",
        "_uris",
        "-id",
        "-path",
        "-url",
    ]
    .iter()
    .any(|suffix| lower.ends_with(suffix))
        || [
            "Id",
            "ID",
            "Ids",
            "IDs",
            "Identifier",
            "Identifiers",
            "Path",
            "Paths",
            "Url",
            "URL",
            "Urls",
            "URLs",
            "Uri",
            "URI",
            "Uris",
            "URIs",
        ]
        .iter()
        .any(|suffix| key.ends_with(suffix))
}
fn is_url(value: &str) -> bool {
    let Some((scheme, _)) = value.split_once("://") else {
        return false;
    };
    scheme
        .as_bytes()
        .first()
        .is_some_and(u8::is_ascii_alphabetic)
        && scheme
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"+.-".contains(&byte))
}

fn secret_spans(text: &str) -> Vec<Range<usize>> {
    let patterns = patterns();
    let mut spans = Vec::new();
    for expression in [&patterns.openai, &patterns.github] {
        spans.extend(expression.find_iter(text).map(|value| value.range()));
    }
    for expression in [&patterns.authorization, &patterns.assignment] {
        for captures in expression.captures_iter(text) {
            if let Some(value) = captures.name("value") {
                if !already_redacted(value.as_str()) {
                    spans.push(value.range());
                }
            }
        }
    }
    for captures in patterns.scheme.captures_iter(text) {
        if let Some(value) = captures.name("value") {
            // An explicit Authorization header above accepts any opaque value.
            // For a bare scheme in prose require evidence of an opaque token;
            // otherwise “Basic authentication” would be a false positive.
            if token_shaped(value.as_str()) && !already_redacted(value.as_str()) {
                spans.push(value.range());
            }
        }
    }
    spans.sort_unstable_by_key(|span| (span.start, span.end));
    let mut merged: Vec<Range<usize>> = Vec::with_capacity(spans.len());
    for span in spans {
        if let Some(previous) = merged.last_mut() {
            if span.start <= previous.end {
                previous.end = previous.end.max(span.end);
                continue;
            }
        }
        merged.push(span);
    }
    merged
}
fn already_redacted(value: &str) -> bool {
    value.eq_ignore_ascii_case(REDACTED)
        || value.eq_ignore_ascii_case("<redacted>")
        || (!value.is_empty() && value.bytes().all(|byte| byte == b'*'))
}
fn token_shaped(value: &str) -> bool {
    let has_lower = value.bytes().any(|byte| byte.is_ascii_lowercase());
    // A single leading capital is ordinary title case, not opaque-token proof.
    let has_inner_upper = value.bytes().skip(1).any(|byte| byte.is_ascii_uppercase());
    (has_inner_upper && has_lower) || value.bytes().any(|byte| !byte.is_ascii_alphabetic())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn provider_tokens_match_legacy_formats() {
        for secret in [
            "sk-0123456789abcdefghijklmnop",
            "sk-proj-0123456789abcdefghijklmnopqrstuv",
            "ghp_0123456789abcdefghijklm",
            "gho_0123456789abcdefghijklm",
            "ghu_0123456789abcdefghijklm",
            "ghs_0123456789abcdefghijklm",
            "ghr_0123456789abcdefghijklm",
            "github_pat_0123456789_abcdEFGHIJKLMN",
        ] {
            assert!(contains_secret(secret), "{secret}");
            assert_eq!(sanitize(secret), REDACTED);
            assert_eq!(
                sanitize(&format!("ключ: {secret} 🙂")),
                "ключ: [REDACTED] 🙂"
            );
        }
    }
    #[test]
    fn explicit_assignments_preserve_quotes_spacing_and_unicode() {
        let input = "  {\r\n\t\"API_KEY\" : \"not-a-provider-specific-value\",\n  'password'='Секрет🙂', пароль : цфры123; token = abc123}\n";
        let expected = "  {\r\n\t\"API_KEY\" : \"[REDACTED]\",\n  'password'='[REDACTED]', пароль : [REDACTED]; token = [REDACTED]}\n";
        assert_eq!(sanitize(input), expected);
        assert!(contains_secret(input));
        assert_eq!(sanitize(expected), expected);
        assert!(!contains_secret(expected));
        for name in [
            "api key",
            "api-key",
            "apikey",
            "API key",
            "password",
            "PASSWORD",
            "пароль",
            "ПАРОЛЬ",
            "token",
        ] {
            assert_eq!(
                sanitize(&format!("{name}=secret-value")),
                format!("{name}=[REDACTED]")
            );
        }
    }
    #[test]
    fn authorization_headers_and_opaque_scheme_values_are_redacted() {
        for input in [
            "Authorization: Bearer abcdefghijklmnop",
            "Proxy-Authorization: Basic abcdefghijklmnop",
            "\"Authorization\": \"Bearer abcdefghijklmnop\"",
            "Bearer AbCdEfGhIjKlMnOp",
            "Basic dXNlcjpwYXNzd29yZA==",
            "bearer abcdef1234567890",
            "Bearer abc.def.ghi012345",
        ] {
            assert!(contains_secret(input), "{input}");
            let sanitized = sanitize(input);
            assert!(sanitized.contains(REDACTED));
            assert_eq!(sanitize(&sanitized), sanitized);
            assert!(!contains_secret(&sanitized));
        }
        assert_eq!(
            sanitize("Authorization:\tBearer  abcdefghijklmnop\r\n"),
            "Authorization:\tBearer  [REDACTED]\r\n"
        );
    }
    #[test]
    fn ordinary_technical_words_and_short_examples_are_unchanged() {
        for text in [
            "Token budget: 4000. API keys stay in Keychain. Reset your password.",
            "Basic authentication and Bearer authentication are supported.",
            "Basic Authentication and Bearer Authentication are supported.",
            "Bearer authorization schemes use an Authorization header.",
            "max_tokens=4096; tokenizer=tiktoken; api_key_count=2; passwordless=true",
            "A tokenization example, passwords and encrypted API-key storage.",
            "пароль нужно вводить в защищённое поле, а не в чат",
            "sk-short ghp_short github_pat_example Basic example",
            "🔒  отступы\n\tи Unicode e\u{301} остаются\r\n",
        ] {
            assert!(!contains_secret(text), "{text}");
            assert_eq!(sanitize(text), text);
        }
    }
    #[test]
    fn overlapping_patterns_produce_one_redaction_and_keep_punctuation() {
        assert_eq!(
            sanitize("token=sk-proj-0123456789abcdefghijklmnopqrstuv, next"),
            "token=[REDACTED], next"
        );
        assert_eq!(
            sanitize("password=one;token=two}"),
            "password=[REDACTED];token=[REDACTED]}"
        );
        for text in [
            "token=[REDACTED]",
            "password='********'",
            "API_KEY=<redacted>",
        ] {
            assert!(!contains_secret(text));
            assert_eq!(sanitize(text), text);
        }
    }
    #[test]
    fn preserves_all_noncredential_bytes_around_multiple_unicode_secrets() {
        let text = "前\tpassword='пароль🙂'\n後 token = 'секрет'\r\nконец";
        assert_eq!(
            sanitize(text),
            "前\tpassword='[REDACTED]'\n後 token = '[REDACTED]'\r\nконец"
        );
        assert_eq!(sanitize(""), "");
        assert!(!contains_secret(""));
    }
    #[test]
    fn typed_tool_redaction_preserves_paths_ids_urls_images_and_geometry() {
        let opaque = "sk-proj-0123456789abcdefghijklmnopqrstuv";
        let mut value = serde_json::json!({
            "text":"  password='секрет🙂'\n\tkeep exact whitespace\r\n",
            "path":"/Users/example/API_KEY=literal-folder/file.txt",
            "relativePath":"token=literal-file.txt", "transactionID":opaque,
            "element_id":opaque, "ids":[opaque],
            "url":format!("https://example.com/exact?q={opaque}"),
            "source_url":"custom://target/token=exact-opaque-value",
            "image_data":format!("data:image/png;base64,{opaque}"),
            "coordinates":{"x":12.25,"y":-5,"width":400,"height":300},
            "rows":[{"name":"token=literal-file.txt","relativePath":"token=literal-file.txt","isDirectory":false,"note":"token=private-value"}],
            "before":"password=before-secret", "after":"password=after-secret"
        });
        let original = value.clone();
        sanitize_tool_value(&mut value);
        assert_eq!(
            value["text"],
            "  password='[REDACTED]'\n\tkeep exact whitespace\r\n"
        );
        for field in [
            "path",
            "relativePath",
            "transactionID",
            "element_id",
            "ids",
            "url",
            "source_url",
            "image_data",
            "coordinates",
        ] {
            assert_eq!(value[field], original[field], "{field}");
        }
        assert_eq!(value["rows"][0]["name"], original["rows"][0]["name"]);
        assert_eq!(
            value["rows"][0]["relativePath"],
            original["rows"][0]["relativePath"]
        );
        assert_eq!(value["rows"][0]["note"], "token=[REDACTED]");
        // Native exact backups are outside this helper. Any returned copies
        // sent to the model are ordinary prose and must not expose secrets.
        assert_eq!(value["before"], "password=[REDACTED]");
        assert_eq!(value["after"], "password=[REDACTED]");
        let redacted = value.clone();
        sanitize_tool_value(&mut value);
        assert_eq!(value, redacted);
    }
    #[test]
    fn typed_arrays_and_url_records_keep_shape_but_scrub_prose() {
        let opaque = "ghp_0123456789abcdefghijklmnop";
        let mut value = serde_json::json!({
            "paths":["api_key=relative-file","/exact/password=folder"],
            "urls":[{"url":"https://example.com/?token=exact","title":"token=secret-title"}],
            "other_url_text":"custom+app://exact/password=opaque",
            "valid":opaque,
            "nested":[["token=secret",false,null,12.5],{"label":"Basic Authentication is supported."}]
        });
        let paths = value["paths"].clone();
        sanitize_tool_value(&mut value);
        assert_eq!(value["paths"], paths);
        assert_eq!(value["urls"][0]["url"], "https://example.com/?token=exact");
        assert_eq!(value["urls"][0]["title"], "token=[REDACTED]");
        assert_eq!(
            value["other_url_text"],
            "custom+app://exact/password=opaque"
        );
        assert_eq!(value["valid"], REDACTED); // “valid” is not an ID field.
        assert_eq!(
            value["nested"][0],
            serde_json::json!(["token=[REDACTED]", false, null, 12.5])
        );
        assert_eq!(
            value["nested"][1]["label"],
            "Basic Authentication is supported."
        );
    }
}
