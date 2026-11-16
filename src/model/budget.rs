use anyhow::{Result, bail};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
};

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Reservation {
    amount: f64,
    created_at: i64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct LedgerState {
    version: u32,
    settled_usd: f64,
    limit_usd: f64,
    reservations: BTreeMap<String, Reservation>,
    #[serde(default)]
    cooldowns: BTreeMap<String, i64>,
}

pub struct BudgetLedger {
    path: PathBuf,
    state: LedgerState,
}

impl BudgetLedger {
    pub fn open(support: &Path, legacy_spent: f64, limit: f64) -> Result<Self> {
        if !legacy_spent.is_finite()
            || legacy_spent < 0.0
            || !limit.is_finite()
            || !(0.0..=10.0).contains(&limit)
        {
            bail!("Invalid spending settings");
        }
        let path = support.join("spending.json");
        let mut state = if path.exists() {
            serde_json::from_slice::<LedgerState>(&crate::storage::bounded_read(&path, 1_000_000)?)?
        } else {
            LedgerState {
                version: 1,
                settled_usd: legacy_spent,
                limit_usd: limit,
                reservations: BTreeMap::new(),
                cooldowns: BTreeMap::new(),
            }
        };
        if !state.settled_usd.is_finite()
            || state.settled_usd < 0.0
            || state
                .reservations
                .values()
                .any(|r| !r.amount.is_finite() || r.amount < 0.0)
        {
            bail!("Stored spending ledger is invalid");
        }
        state.limit_usd = limit;
        let ledger = Self { path, state };
        ledger.persist()?;
        Ok(ledger)
    }
    pub fn committed(&self) -> f64 {
        self.state.settled_usd
    }
    pub fn reserved(&self) -> f64 {
        self.state.reservations.values().map(|r| r.amount).sum()
    }
    pub fn remaining(&self) -> f64 {
        (self.state.limit_usd - self.committed() - self.reserved()).max(0.0)
    }
    pub fn set_limit(&mut self, limit: f64) -> Result<()> {
        if !limit.is_finite() || !(0.0..=10.0).contains(&limit) {
            bail!("Budget must be between $0 and $10");
        }
        self.state.limit_usd = limit;
        self.persist()
    }
    pub fn reserve(&mut self, amount: f64) -> Result<String> {
        if !amount.is_finite() || amount < 0.0 {
            bail!("Invalid budget reservation");
        }
        if amount > self.remaining() + 1e-9 {
            bail!("Достигнут общий предел расходов Doppiko. Проверьте бюджет в настройках.");
        }
        let id = uuid::Uuid::new_v4().to_string();
        self.state.reservations.insert(
            id.clone(),
            Reservation {
                amount,
                created_at: chrono::Utc::now().timestamp(),
            },
        );
        if let Err(error) = self.persist() {
            self.state.reservations.remove(&id);
            return Err(error);
        }
        Ok(id)
    }
    /// Ambiguous transport failures intentionally retain their reservation.
    /// Reopening the app must not turn potentially billable requests into free retries.
    pub fn settle(&mut self, id: &str, actual: f64) -> Result<()> {
        if !actual.is_finite() || actual < 0.0 {
            bail!("Invalid usage cost");
        }
        if let Some(reservation) = self.state.reservations.remove(id) {
            let old = self.state.settled_usd;
            self.state.settled_usd += actual;
            if let Err(error) = self.persist() {
                self.state.settled_usd = old;
                self.state.reservations.insert(id.into(), reservation);
                return Err(error);
            }
        }
        Ok(())
    }
    pub fn record_cooldown(&mut self, model: &str, seconds: u64) -> Result<()> {
        let deadline = chrono::Utc::now()
            .timestamp()
            .saturating_add(seconds.min(86_400) as i64);
        let previous = self.state.cooldowns.get(model).copied().unwrap_or(0);
        self.state
            .cooldowns
            .insert(model.into(), previous.max(deadline));
        self.persist()
    }
    pub fn cooldown_seconds(&self, model: &str) -> u64 {
        self.state
            .cooldowns
            .get(model)
            .copied()
            .unwrap_or(0)
            .saturating_sub(chrono::Utc::now().timestamp())
            .max(0) as u64
    }
    fn persist(&self) -> Result<()> {
        crate::storage::atomic_json(&self.path, &self.state)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn restart_preserves_spending_and_uncertain_reservations() {
        let path = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        let id = {
            let mut ledger = BudgetLedger::open(&path, 1.25, 9.0).unwrap();
            ledger.reserve(0.5).unwrap()
        };
        let mut ledger = BudgetLedger::open(&path, 0.0, 9.0).unwrap();
        assert_eq!(ledger.committed(), 1.25);
        assert_eq!(ledger.reserved(), 0.5);
        ledger.settle(&id, 0.1).unwrap();
        ledger.settle(&id, 100.0).unwrap();
        assert!((ledger.committed() - 1.35).abs() < 1e-9);
        assert_eq!(ledger.reserved(), 0.0);
        std::fs::remove_dir_all(path).unwrap();
    }
    #[test]
    fn there_is_no_daily_or_short_task_stop() {
        let path = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        let mut ledger = BudgetLedger::open(&path, 0.0, 9.0).unwrap();
        for _ in 0..100 {
            let id = ledger.reserve(0.06).unwrap();
            ledger.settle(&id, 0.06).unwrap();
        }
        assert!((ledger.committed() - 6.0).abs() < 1e-8);
        assert!(ledger.reserve(4.0).is_err());
        std::fs::remove_dir_all(path).unwrap();
    }
}
