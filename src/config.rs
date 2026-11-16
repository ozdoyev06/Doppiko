use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::path::{Path, PathBuf};

/// Official shutdown is 2026-12-11; don't ship a cheapest-model choice that
/// silently stops working a few weeks after this release.
pub fn available_economy_model(selected: &str, today: chrono::NaiveDate) -> &str {
    if selected == "gpt-5-nano" && today >= chrono::NaiveDate::from_ymd_opt(2026, 12, 11).unwrap() {
        "gpt-6-luna"
    } else {
        selected
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    pub version: u32,
    pub language: String,
    pub display_name: String,
    pub motion: String,
    pub voice: String,
    pub setup_completed: bool,
    pub activation_chord: String,
    pub wake_enabled: bool,
    pub sound_enabled: bool,
    pub screen_enabled: bool,
    pub computer_enabled: bool,
    pub web_search_enabled: bool,
    pub assistant_model: String,
    pub total_limit_usd: f64,
    pub legacy_spent_usd: f64,
    pub max_spoken_chars: usize,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            version: 1,
            language: "en".into(),
            display_name: String::new(),
            motion: "balanced".into(),
            voice: "coral".into(),
            setup_completed: false,
            activation_chord: "controlOption".into(),
            wake_enabled: true,
            sound_enabled: true,
            screen_enabled: true,
            computer_enabled: true,
            web_search_enabled: true,
            assistant_model: "gpt-5-nano".into(),
            total_limit_usd: 9.0,
            legacy_spent_usd: 0.0,
            max_spoken_chars: 320,
        }
    }
}

impl Settings {
    pub fn support_directory() -> PathBuf {
        PathBuf::from(std::env::var_os("HOME").unwrap_or_else(|| "/tmp".into()))
            .join("Library/Application Support/Doppiko")
    }

    pub fn load(support: &Path) -> Result<Self> {
        let path = support.join("settings.json");
        if path.exists() {
            let mut settings: Self =
                serde_json::from_slice(&crate::storage::bounded_read(&path, 65_536)?)?;
            settings.normalize();
            return Ok(settings);
        }
        let mut settings = Self::default();
        let legacy = PathBuf::from(std::env::var_os("HOME").unwrap_or_default())
            .join("Library/Preferences/app.doppiko.desktop.plist");
        if legacy.exists() {
            settings.import_legacy(&legacy)?;
        }
        settings.normalize();
        settings.save(support)?;
        Ok(settings)
    }

    pub fn import_legacy(&mut self, path: &Path) -> Result<()> {
        let value = plist::Value::from_reader(std::io::Cursor::new(crate::storage::bounded_read(
            path,
            4 * 1024 * 1024,
        )?))?;
        let map = value
            .as_dictionary()
            .context("Invalid legacy preferences")?;
        if let Some(data) = map
            .get("doppiko.userProfile.v1")
            .and_then(plist::Value::as_data)
        {
            if let Ok(profile) = serde_json::from_slice::<Value>(data) {
                self.language = profile["language"].as_str().unwrap_or("en").into();
                self.display_name = profile["displayName"].as_str().unwrap_or("").into();
                self.motion = profile["motion"].as_str().unwrap_or("balanced").into();
                self.voice = profile["voice"].as_str().unwrap_or("coral").into();
                self.setup_completed = profile["hasCompletedSetup"].as_bool().unwrap_or(false);
            }
        }
        for (key, destination) in [
            ("doppiko.soundEnabled", &mut self.sound_enabled),
            ("doppiko.screenEnabled", &mut self.screen_enabled),
            ("doppiko.computerEnabled", &mut self.computer_enabled),
            ("doppiko.webSearchEnabled", &mut self.web_search_enabled),
            ("doppiko.wakeWordEnabled", &mut self.wake_enabled),
        ] {
            if let Some(value) = map.get(key).and_then(plist::Value::as_boolean) {
                *destination = value;
            }
        }
        if let Some(value) = map
            .get("doppiko.activationChord")
            .and_then(plist::Value::as_string)
        {
            self.activation_chord = value.into();
        }
        let number = |key: &str| {
            map.get(key).and_then(|v| {
                v.as_real()
                    .or_else(|| v.as_signed_integer().map(|n| n as f64))
            })
        };
        if let Some(value) = number("doppiko.budget.total") {
            self.legacy_spent_usd = value;
        }
        if let Some(value) = number("doppiko.budget.totalLimit") {
            self.total_limit_usd = value;
        }
        // The new explicit economy preference supersedes the old fixed Terra.
        self.assistant_model = "gpt-5-nano".into();
        // Voice activation with the expanded name variants is explicitly
        // requested for this migration. It stays entirely local while idle.
        self.wake_enabled = true;
        Ok(())
    }

    pub fn normalize(&mut self) {
        if self.language != "ru" {
            self.language = "en".into();
        }
        self.display_name = crate::privacy::sanitize(&self.display_name);
        self.display_name = self
            .display_name
            .chars()
            .filter(|c| !c.is_control())
            .take(40)
            .collect();
        if !["minimal", "balanced", "expressive"].contains(&self.motion.as_str()) {
            self.motion = "balanced".into();
        }
        if ![
            "alloy", "ash", "ballad", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer",
            "verse", "marin", "cedar",
        ]
        .contains(&self.voice.as_str())
        {
            self.voice = "coral".into();
        }
        if !["controlOption", "controlShift", "optionShift"]
            .contains(&self.activation_chord.as_str())
        {
            self.activation_chord = "controlOption".into();
        }
        if !["gpt-5-nano", "gpt-6-luna"].contains(&self.assistant_model.as_str()) {
            self.assistant_model = "gpt-5-nano".into();
        }
        self.assistant_model =
            available_economy_model(&self.assistant_model, chrono::Utc::now().date_naive()).into();
        if !self.total_limit_usd.is_finite() || self.total_limit_usd < 0.0 {
            self.total_limit_usd = 9.0;
        }
        self.total_limit_usd = self.total_limit_usd.min(10.0);
        if !self.legacy_spent_usd.is_finite() || self.legacy_spent_usd < 0.0 {
            self.legacy_spent_usd = 0.0;
        }
        self.max_spoken_chars = self.max_spoken_chars.clamp(80, 1000);
    }

    pub fn save(&self, support: &Path) -> Result<()> {
        crate::storage::atomic_json(&support.join("settings.json"), self)
    }
    pub fn text<'a>(&self, english: &'a str, russian: &'a str) -> &'a str {
        if self.language == "ru" {
            russian
        } else {
            english
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn retired_nano_is_not_used_after_official_shutdown() {
        let before = chrono::NaiveDate::from_ymd_opt(2026, 12, 10).unwrap();
        let shutdown = chrono::NaiveDate::from_ymd_opt(2026, 12, 11).unwrap();
        assert_eq!(available_economy_model("gpt-5-nano", before), "gpt-5-nano");
        assert_eq!(
            available_economy_model("gpt-5-nano", shutdown),
            "gpt-6-luna"
        );
        assert_eq!(available_economy_model("gpt-6-luna", before), "gpt-6-luna");
    }
    #[test]
    fn migration_keeps_profile_and_spending_but_selects_economy() {
        let directory = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        std::fs::create_dir_all(&directory).unwrap();
        let path = directory.join("legacy.plist");
        let mut map = plist::Dictionary::new();
        map.insert("doppiko.userProfile.v1".into(), plist::Value::Data(br#"{"language":"ru","displayName":"Anna","voice":"cedar","hasCompletedSetup":true}"#.to_vec()));
        map.insert("doppiko.budget.total".into(), plist::Value::Real(1.25));
        plist::Value::Dictionary(map).to_file_binary(&path).unwrap();
        let mut settings = Settings::default();
        settings.import_legacy(&path).unwrap();
        assert_eq!(settings.language, "ru");
        assert_eq!(settings.display_name, "Anna");
        assert_eq!(settings.legacy_spent_usd, 1.25);
        assert_eq!(settings.assistant_model, "gpt-5-nano");
        assert!(settings.setup_completed);
        std::fs::remove_dir_all(directory).unwrap();
    }
}
