use anyhow::{Result, bail};
use serde_json::Value;

/// Incremental byte framing retains split UTF-8 and CRLF boundaries. Partial
/// deltas are previews; only a complete terminal object can expose tool calls.
#[derive(Default)]
pub struct SseDecoder {
    pending: Vec<u8>,
    lines: Vec<String>,
    event_bytes: usize,
    previous_cr: bool,
}

impl SseDecoder {
    pub fn push(&mut self, bytes: &[u8]) -> Result<Vec<Value>> {
        let mut events = Vec::new();
        for &byte in bytes {
            if byte == b'\n' && self.previous_cr {
                self.previous_cr = false;
                continue;
            }
            self.previous_cr = byte == b'\r';
            if byte == b'\n' || byte == b'\r' {
                let line = String::from_utf8(std::mem::take(&mut self.pending))?;
                if line.is_empty() {
                    if let Some(value) = self.finish_event()? {
                        events.push(value);
                    }
                } else if let Some(data) = line.strip_prefix("data:") {
                    self.event_bytes += data.len();
                    if self.event_bytes > 4 * 1024 * 1024 {
                        bail!("Response event exceeds its size bound");
                    }
                    self.lines
                        .push(data.strip_prefix(' ').unwrap_or(data).into());
                }
            } else {
                if self.pending.len() >= 4 * 1024 * 1024 {
                    bail!("Response line exceeds its size bound");
                }
                self.pending.push(byte);
            }
        }
        Ok(events)
    }
    fn finish_event(&mut self) -> Result<Option<Value>> {
        if self.lines.is_empty() {
            return Ok(None);
        }
        let payload = self.lines.join("\n");
        self.lines.clear();
        self.event_bytes = 0;
        if payload == "[DONE]" {
            return Ok(None);
        }
        Ok(Some(serde_json::from_str(&payload)?))
    }
    pub fn finish(&mut self) -> Result<Vec<Value>> {
        let mut out = self.push(b"\n\n")?;
        if let Some(event) = self.finish_event()? {
            out.push(event);
        }
        Ok(out)
    }
}

pub fn decode_reply(response: &Value, model: &str) -> Result<crate::types::ModelReply> {
    use crate::types::*;
    if response["status"].as_str() != Some("completed") {
        bail!("OpenAI response was not completed");
    }
    let mut text = Vec::new();
    let mut calls = Vec::new();
    let mut citations = Vec::new();
    let output = response["output"]
        .as_array()
        .ok_or_else(|| anyhow::anyhow!("Response has no output"))?;
    for item in output {
        if item["type"] == "message" {
            if let Some(content) = item["content"].as_array() {
                for part in content {
                    if let Some(value) = part["text"].as_str().or_else(|| part["refusal"].as_str())
                    {
                        text.push(value.to_string());
                    }
                    if let Some(annotations) = part["annotations"].as_array() {
                        for annotation in annotations {
                            if annotation["type"] == "url_citation" {
                                let url = annotation["url"].as_str().unwrap_or("");
                                if reqwest::Url::parse(url).is_ok_and(|u| {
                                    ["https", "http"].contains(&u.scheme())
                                        && u.username().is_empty()
                                        && u.password().is_none()
                                }) {
                                    citations.push(Citation {
                                        url: url.into(),
                                        title: annotation["title"].as_str().unwrap_or(url).into(),
                                    });
                                }
                            }
                        }
                    }
                }
            }
        } else if item["type"] == "function_call" {
            if item.get("status").is_some_and(|s| s != "completed") {
                bail!("Incomplete tool call was discarded");
            }
            let name = item["name"]
                .as_str()
                .filter(|s| !s.is_empty())
                .ok_or_else(|| anyhow::anyhow!("Invalid tool name"))?;
            let id = item["call_id"]
                .as_str()
                .filter(|s| !s.is_empty())
                .ok_or_else(|| anyhow::anyhow!("Invalid tool id"))?;
            let encoded = item["arguments"]
                .as_str()
                .ok_or_else(|| anyhow::anyhow!("Invalid tool arguments"))?;
            let arguments: Value = serde_json::from_str(encoded)?;
            if !arguments.is_object() {
                bail!("Tool arguments must be a complete object");
            }
            calls.push(ToolCall {
                id: id.into(),
                name: name.into(),
                arguments,
            });
        }
    }
    if text.is_empty() && calls.is_empty() {
        bail!("OpenAI returned an empty response");
    }
    let usage_json = &response["usage"];
    let mut usage = Usage {
        input_tokens: usage_json["input_tokens"].as_u64().unwrap_or(0),
        output_tokens: usage_json["output_tokens"].as_u64().unwrap_or(0),
        cached_input_tokens: usage_json["input_tokens_details"]["cached_tokens"]
            .as_u64()
            .unwrap_or(0),
        cache_write_tokens: usage_json["input_tokens_details"]["cache_write_tokens"]
            .as_u64()
            .unwrap_or(0),
        web_search_calls: output
            .iter()
            .filter(|v| v["type"] == "web_search_call" && v["action"]["type"] == "search")
            .count() as u32,
        ..Usage::default()
    };
    usage.estimated_usd = super::pricing::cost(model, &usage);
    Ok(ModelReply {
        text: text.join("\n"),
        calls,
        usage,
        response_id: response["id"].as_str().map(String::from),
        citations,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn unicode_split_at_every_byte_and_crlf_remains_valid() {
        let stream =
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Привет 👋\"}\r\n\r\n";
        let mut decoder = SseDecoder::default();
        let mut events = Vec::new();
        for byte in stream.as_bytes() {
            events.extend(decoder.push(&[*byte]).unwrap());
        }
        assert_eq!(events.len(), 1);
        assert_eq!(events[0]["delta"], "Привет 👋");
    }
    #[test]
    fn truncated_tool_never_escapes_even_with_a_valid_first_call() {
        let response = serde_json::json!({"status":"incomplete","output":[{"type":"function_call","name":"x","call_id":"1","arguments":"{}"}]});
        assert!(decode_reply(&response, "gpt-5-nano").is_err());
        let malformed = serde_json::json!({"status":"completed","output":[{"type":"function_call","name":"x","call_id":"1","arguments":"{}"},{"type":"function_call","name":"y","call_id":"2","arguments":"{"}]});
        assert!(decode_reply(&malformed, "gpt-5-nano").is_err());
    }
}
