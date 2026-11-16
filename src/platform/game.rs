use super::native;
use anyhow::{Result, ensure};
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

#[derive(Clone, Debug)]
pub struct Lease {
    pub role: String,
    pub keys: BTreeSet<u16>,
    pub duration: Duration,
}
pub fn key_code(key: &str) -> Option<u16> {
    Some(match key.trim().to_uppercase().as_str() {
        "A" => 0,
        "S" => 1,
        "D" => 2,
        "F" => 3,
        "H" => 4,
        "G" => 5,
        "Z" => 6,
        "X" => 7,
        "C" => 8,
        "W" => 13,
        "Q" => 12,
        "E" => 14,
        "R" => 15,
        "1" => 18,
        "2" => 19,
        "3" => 20,
        "4" => 21,
        "5" => 23,
        "6" => 22,
        "7" => 26,
        "8" => 28,
        "9" => 25,
        "0" => 29,
        "SPACE" | "SPACEBAR" => 49,
        "SHIFT" | "LEFTSHIFT" => 56,
        "TAB" => 48,
        "UP" | "ARROWUP" => 126,
        "DOWN" | "ARROWDOWN" => 125,
        "LEFT" | "ARROWLEFT" => 123,
        "RIGHT" | "ARROWRIGHT" => 124,
        _ => return None,
    })
}
pub fn leases(args: &Value) -> Result<Vec<Lease>> {
    let roles = args["roles"]
        .as_array()
        .ok_or_else(|| anyhow::anyhow!("Provide one to three game roles"))?;
    ensure!(
        (1..=3).contains(&roles.len()),
        "Use one to three coordinated game roles"
    );
    let mut seen = BTreeSet::new();
    roles
        .iter()
        .map(|v| {
            let role = v["role"].as_str().unwrap_or("");
            ensure!(
                ["steering", "speed", "auxiliary"].contains(&role) && seen.insert(role.to_string()),
                "Roles must be distinct steering, speed or auxiliary"
            );
            let d = v["durationSeconds"].as_f64().unwrap_or(f64::NAN);
            ensure!(
                d.is_finite() && (0.05..=3.).contains(&d),
                "Game key leases must last 0.05–3 seconds"
            );
            let keys = v["keys"]
                .as_array()
                .ok_or_else(|| anyhow::anyhow!("Game role requires keys"))?;
            ensure!((1..=6).contains(&keys.len()), "Each role needs 1–6 keys");
            let keys = keys
                .iter()
                .map(|v| {
                    key_code(v.as_str().unwrap_or("")).ok_or_else(|| {
                        anyhow::anyhow!(
                            "Unsupported game key; system shortcuts and Escape are excluded"
                        )
                    })
                })
                .collect::<Result<BTreeSet<_>>>()?;
            Ok(Lease {
                role: role.into(),
                keys,
                duration: Duration::from_secs_f64(d),
            })
        })
        .collect()
}
pub fn combined<'a>(roles: impl Iterator<Item = &'a Lease>) -> BTreeSet<u16> {
    let mut keys: BTreeSet<_> = roles.flat_map(|r| r.keys.iter().copied()).collect();
    if (keys.contains(&0) || keys.contains(&123)) && (keys.contains(&2) || keys.contains(&124)) {
        for k in [0, 123, 2, 124] {
            keys.remove(&k);
        }
    }
    if keys.contains(&1) || keys.contains(&125) {
        keys.remove(&13);
        keys.remove(&126);
    }
    keys
}

#[derive(Clone)]
pub struct Game {
    active: Arc<AtomicBool>,
    status: Arc<Mutex<Value>>,
    cancel: Arc<Mutex<Option<CancellationToken>>>,
}
impl Default for Game {
    fn default() -> Self {
        Self {
            active: Arc::new(AtomicBool::new(false)),
            status: Arc::new(Mutex::new(json!({"status":"idle","taskComplete":false}))),
            cancel: Arc::new(Mutex::new(None)),
        }
    }
}
impl Game {
    pub fn status(&self) -> Value {
        self.status.lock().unwrap().clone()
    }
    pub fn release(&self) {
        if let Some(c) = self.cancel.lock().unwrap().as_ref() {
            c.cancel();
        }
    }
    pub async fn perform(
        &self,
        args: &Value,
        pid: i32,
        parent: &CancellationToken,
    ) -> Result<Value> {
        self.perform_with_delivery(args, pid, parent, None).await
    }
    pub(crate) async fn perform_fixture(
        &self,
        args: &Value,
        pid: i32,
        parent: &CancellationToken,
    ) -> Result<Value> {
        ensure!(
            pid != std::process::id() as i32,
            "Fixture must be a separate owned process"
        );
        self.perform_with_delivery(args, pid, parent, Some(pid))
            .await
    }
    async fn perform_with_delivery(
        &self,
        args: &Value,
        pid: i32,
        parent: &CancellationToken,
        post_to: Option<i32>,
    ) -> Result<Value> {
        let roles = leases(args)?;
        ensure!(
            !self.active.swap(true, Ordering::AcqRel),
            "Another coordinated game plan owns the keyboard lane"
        );
        let cancel = parent.child_token();
        *self.cancel.lock().unwrap() = Some(cancel.clone());
        let status = self.status.clone();
        let active = self.active.clone();
        let (tx, rx) = tokio::sync::oneshot::channel();
        std::thread::Builder::new().name("doppiko-key-deadlines".into()).spawn(move||{
            struct OwnedKeys{keys:BTreeSet<u16>,active:Arc<AtomicBool>,post_to:Option<i32>}
            impl Drop for OwnedKeys{fn drop(&mut self){for &key in &self.keys{let _=native::post_key(key,false,0,self.post_to);}self.active.store(false,Ordering::Release);}}
            let mut owned=OwnedKeys{keys:BTreeSet::new(),active,post_to};let started=Instant::now();let physical=super::PHYSICAL_INPUT.load(Ordering::Acquire);let mut reason="completed";
            let initial=native::physical_keys();
            if !initial.is_empty()||native::physical_buttons(){reason="physical_input";}
            let duration=roles.iter().map(|r|r.duration).max().unwrap_or_default();
            let mut accounted=Duration::ZERO;let mut controlled=Duration::ZERO;let mut key_down_count=0u64;
            while reason=="completed"&&started.elapsed()<duration{
                if cancel.is_cancelled(){reason="cancelled";break}
                if unsafe{native::CGEventSourceKeyState(1,53)}||super::PHYSICAL_INPUT.load(Ordering::Acquire)!=physical{reason="physical_input";break}
                if native::locked(){reason="locked";break}
                if unsafe{libc::kill(pid,0)}!=0&&std::io::Error::last_os_error().raw_os_error()!=Some(libc::EPERM){reason="target_exited";break}
                if native::frontmost_pid()!=Some(pid){reason="focus_lost";break}
                if native::physical_buttons()||native::physical_keys().iter().any(|k|!owned.keys.contains(k)){reason="physical_input";break}
                let elapsed=started.elapsed().min(duration);if !owned.keys.is_empty(){controlled+=elapsed.saturating_sub(accounted);}accounted=elapsed;let desired=combined(roles.iter().filter(|r|elapsed<r.duration));
                for key in owned.keys.difference(&desired){let _=native::post_key(*key,false,0,post_to);}
                for key in desired.difference(&owned.keys){if cancel.is_cancelled(){reason="cancelled";break}if native::frontmost_pid()!=Some(pid){reason="focus_lost";break}if native::post_key(*key,true,0,post_to).is_err(){reason="event_failed";}else{key_down_count+=1;}}
                owned.keys=desired;*status.lock().unwrap()=json!({"status":"running","scope":"input_lease","target_pid":pid,"held_keys":owned.keys,"taskComplete":false});
                std::thread::sleep(Duration::from_millis(4));
            }
            let final_elapsed=started.elapsed().min(duration);if !owned.keys.is_empty(){controlled+=final_elapsed.saturating_sub(accounted);}let elapsed=final_elapsed.as_secs_f64();drop(owned);
            let result=json!({"status":reason,"scope":"input_lease","target_pid":pid,"seconds":elapsed,"controlledSeconds":controlled.as_secs_f64(),"keyDownCount":key_down_count,"taskComplete":false,"owned_keys_released":true,
                "requires_fresh_frame":true,"paused":reason=="focus_lost","message":"Key delivery is not evidence of game progress or task completion."});
            *status.lock().unwrap()=result.clone();let _=tx.send(result);
        }).map_err(|e|{self.active.store(false,Ordering::Release);e})?;
        // The worker observes cancellation independently of the main/UI thread;
        // await its cleanup result rather than abandoning held keys on cancel.
        Ok(rx.await?)
    }
}

pub fn schema() -> Value {
    json!({"type":"function","name":"game_input","description":"Short coordinated keyboard leases for the exact foreground virtual game's targetBundleID. Never launches a game. Only a single handoff from Doppiko to the exact previously observed game is allowed; that sends no keys and requires fresh observation and replanning. steering/speed/auxiliary roles start together, expire independently within0.05–3seconds. Opposite steering neutralizes and braking overrides throttle. Each completed lease proves only key delivery; inspect a fresh frame and continue the user's duration/objective. Focus loss releases all keys, pauses locally, then requires a fresh frame and new plan when the same game returns. Physical input, Escape, lock or target exit stops control.","parameters":{"type":"object","properties":{"action":{"type":"string","enum":["perform","release","status"]},"targetBundleID":{"type":"string"},"roles":{"type":"array","maxItems":3,"items":{"type":"object","properties":{"role":{"type":"string","enum":["steering","speed","auxiliary"]},"keys":{"type":"array","minItems":1,"maxItems":6,"items":{"type":"string"}},"durationSeconds":{"type":"number","minimum":0.05,"maximum":3},"x":{"type":"number"},"y":{"type":"number"},"caption":{"type":"string"}},"required":["role","keys","durationSeconds"],"additionalProperties":false}}},"required":["action"],"additionalProperties":false}})
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn conflicting_roles_do_not_fight() {
        let roles=leases(&json!({"roles":[{"role":"steering","keys":["A","D"],"durationSeconds":1},{"role":"speed","keys":["W","DOWN"],"durationSeconds":3}]})).unwrap();
        let keys = combined(roles.iter());
        assert_eq!(keys, BTreeSet::from([125]));
    }
    #[test]
    fn deadline_and_shortcut_validation_precede_input() {
        for duration in [0., 3.001, -1.] {
            assert!(
                leases(
                    &json!({"roles":[{"role":"speed","keys":["W"],"durationSeconds":duration}]})
                )
                .is_err()
            );
        }
        assert!(
            leases(&json!({"roles":[{"role":"speed","keys":["CMD"],"durationSeconds":1}]}))
                .is_err()
        );
    }
}
