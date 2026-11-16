use crate::types::Usage;

#[derive(Clone, Copy, Debug)]
pub struct Rates {
    pub input: f64,
    pub cached: f64,
    pub write: f64,
    pub output: f64,
}

/// USD per million tokens; verified against official Standard pricing 2026-11-16.
pub fn rates(model: &str) -> Rates {
    match model {
        "gpt-6-luna" => Rates {
            input: 0.10,
            cached: 0.01,
            write: 0.125,
            output: 0.50,
        },
        _ => Rates {
            input: 0.05,
            cached: 0.005,
            write: 0.05,
            output: 0.40,
        },
    }
}

pub fn cost(model: &str, usage: &Usage) -> f64 {
    let r = rates(model);
    let cached = usage.cached_input_tokens.min(usage.input_tokens);
    let written = usage.cache_write_tokens.min(usage.input_tokens - cached);
    ((usage.input_tokens - cached - written) as f64 * r.input
        + cached as f64 * r.cached
        + written as f64 * r.write
        + usage.output_tokens as f64 * r.output)
        / 1_000_000.0
        + usage.web_search_calls as f64 * 0.01
}

pub fn estimate_tokens(value: &serde_json::Value) -> u64 {
    match value {
        serde_json::Value::Object(map)
            if map.get("type").and_then(|v| v.as_str()) == Some("input_image") =>
        {
            16_384
        }
        serde_json::Value::Object(map) => map
            .iter()
            .map(|(k, v)| (k.len() as u64).div_ceil(2) + estimate_tokens(v))
            .sum(),
        serde_json::Value::Array(values) => values.iter().map(estimate_tokens).sum(),
        serde_json::Value::String(value) => (value.len() as u64).div_ceil(2) + 1,
        _ => 4,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn nano_is_cheapest_and_cached_input_is_not_double_charged() {
        let usage = Usage {
            input_tokens: 1_000_000,
            cached_input_tokens: 800_000,
            output_tokens: 50_000,
            ..Usage::default()
        };
        assert!((cost("gpt-5-nano", &usage) - 0.034).abs() < 1e-10);
        assert!(cost("gpt-5-nano", &usage) < cost("gpt-6-luna", &usage));
    }
    #[test]
    fn image_estimation_ignores_base64_transfer_length() {
        let a = serde_json::json!({"type":"input_image","image_url":"data:image/png;base64,AAAA"});
        let b = serde_json::json!({"type":"input_image","image_url":"data:image/png;base64,".to_owned()+&"A".repeat(1_000_000)});
        assert_eq!(estimate_tokens(&a), estimate_tokens(&b));
    }
}
