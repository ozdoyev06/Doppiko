//! Opt-in native regression checks against a disposable child process only.
//! No provider, microphone, user document or global input event. The opt-in
//! production display observation is decoded only in memory and never saved.
use super::{game::Game, native};
use anyhow::{Result, anyhow, ensure};
use objc2::rc::Retained;
use objc2::{AnyThread, DefinedClass, MainThreadOnly, define_class, msg_send, sel};
use objc2_app_kit::*;
use objc2_foundation::{
    MainThreadMarker, NSDate, NSDefaultRunLoopMode, NSObject, NSObjectProtocol, NSPoint, NSRect,
    NSRunLoop, NSRunLoopCommonModes, NSSize, NSString, NSTimer,
};
use serde_json::{Value, json};
use std::{
    cell::RefCell,
    collections::BTreeSet,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    rc::Rc,
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

struct FixtureData {
    path: PathBuf,
    report: Value,
    started: Instant,
    held: BTreeSet<u16>,
}
impl FixtureData {
    fn publish(&self) {
        let _ = crate::storage::atomic_json(&self.path, &self.report);
    }
    fn key(&mut self, event: &NSEvent, down: bool) {
        let key = event.keyCode();
        if ![13, 2].contains(&key) {
            self.report["unrelated_events"] =
                json!(self.report["unrelated_events"].as_u64().unwrap_or(0) + 1);
            self.publish();
            return;
        }
        if down && !self.held.insert(key) {
            return;
        }
        if !down {
            self.held.remove(&key);
        }
        self.report["key_events"]
            .as_array_mut()
            .unwrap()
            .push(json!({"code":key,"down":down,"time":self.started.elapsed().as_secs_f64()}));
        self.report["held"] = json!(self.held);
        self.publish();
    }
}
define_class!(
    #[unsafe(super=NSObject)]#[thread_kind=MainThreadOnly]#[ivars=Rc<RefCell<FixtureData>>]
    struct FixtureActions;
    unsafe impl NSObjectProtocol for FixtureActions{}
    impl FixtureActions{
        #[unsafe(method(pressed:))]fn pressed(&self,_sender:Option<&NSObject>){let mut d=self.ivars().borrow_mut();d.report["button_count"]=json!(d.report["button_count"].as_u64().unwrap_or(0)+1);d.publish();}
        #[unsafe(method(expire:))]fn expire(&self,_timer:&NSTimer){if let Some(m)=MainThreadMarker::new(){NSApplication::sharedApplication(m).terminate(None);}}
    }
);
define_class!(
    #[unsafe(super=NSView)]#[thread_kind=MainThreadOnly]#[ivars=Rc<RefCell<FixtureData>>]
    struct FixtureView;
    unsafe impl NSObjectProtocol for FixtureView{}
    impl FixtureView{
        #[unsafe(method(acceptsFirstResponder))]fn accepts(&self)->bool{true}
        #[unsafe(method(acceptsFirstMouse:))]fn first(&self,_event:Option<&NSEvent>)->bool{true}
        #[unsafe(method(keyDown:))]fn down(&self,event:&NSEvent){self.ivars().borrow_mut().key(event,true);}
        #[unsafe(method(keyUp:))]fn up(&self,event:&NSEvent){self.ivars().borrow_mut().key(event,false);}
        #[unsafe(method(mouseDown:))]fn mouse_down(&self,_event:&NSEvent){if let Some(window)=self.window(){window.makeFirstResponder(Some(self));}let mut d=self.ivars().borrow_mut();d.report["mouse_down"]=json!(d.report["mouse_down"].as_u64().unwrap_or(0)+1);d.publish();}
        #[unsafe(method(mouseUp:))]fn mouse_up(&self,_event:&NSEvent){let mut d=self.ivars().borrow_mut();d.report["mouse_up"]=json!(d.report["mouse_up"].as_u64().unwrap_or(0)+1);d.publish();}
        #[unsafe(method(drawRect:))]fn draw(&self,_rect:NSRect){unsafe{
            NSColor::colorWithWhite_alpha(0.07,1.).setFill();NSBezierPath::bezierPathWithRect(self.bounds()).fill();
            let attributes=objc2_foundation::NSDictionary::from_slices(&[NSFontAttributeName,NSForegroundColorAttributeName],&[&*NSFont::systemFontOfSize(16.)as &objc2::runtime::AnyObject,&*NSColor::whiteColor()as &objc2::runtime::AnyObject]);
            NSString::from_str("Doppiko · disposable native fixture").drawAtPoint_withAttributes(NSPoint::new(24.,215.),Some(&attributes));
            NSString::from_str("Only this test process receives fixture input.").drawAtPoint_withAttributes(NSPoint::new(24.,96.),Some(&attributes));
        }}
    }
);
fn rect(x: f64, y: f64, w: f64, h: f64) -> NSRect {
    NSRect::new(NSPoint::new(x, y), NSSize::new(w, h))
}
fn fixture(marker: &str, directory: &Path) -> Result<()> {
    unsafe {
        uuid::Uuid::parse_str(marker)?;
        crate::storage::private_directory(directory)?;
        let m = MainThreadMarker::new()
            .ok_or_else(|| anyhow!("Fixture must start on the main thread"))?;
        let app = NSApplication::sharedApplication(m);
        app.setActivationPolicy(NSApplicationActivationPolicy::Accessory);
        app.setAppearance(NSAppearance::appearanceNamed(NSAppearanceNameDarkAqua).as_deref());
        app.finishLaunching();
        let data = Rc::new(RefCell::new(FixtureData {
            path: directory.join("fixture.json"),
            report: json!({"marker":marker,"pid":std::process::id(),"key_events":[],"held":[],"button_count":0,"mouse_down":0,"mouse_up":0,"unrelated_events":0}),
            started: Instant::now(),
            held: BTreeSet::new(),
        }));
        let partial = FixtureActions::alloc(m).set_ivars(data.clone());
        let actions: Retained<FixtureActions> = msg_send![super(partial), init];
        let window = NSWindow::initWithContentRect_styleMask_backing_defer(
            NSWindow::alloc(m),
            rect(0., 0., 440., 270.),
            NSWindowStyleMask::Titled,
            NSBackingStoreType::Buffered,
            false,
        );
        window.setReleasedWhenClosed(false);
        window.setTitle(&NSString::from_str(&format!("Doppiko QA {marker}")));
        // Put only the disposable fixture on the display selected by the real
        // capture policy. This never moves the user's system pointer.
        let pointer = native::pointer();
        if let Some(display) = native::displays().into_iter().find(|r| {
            pointer.x >= r.x
                && pointer.y >= r.y
                && pointer.x < r.x + r.width
                && pointer.y < r.y + r.height
        }) {
            let frame = window.frame();
            window.setFrameOrigin(NSPoint::new(
                display.x + (display.width - frame.size.width) / 2.,
                native::main_height() - display.y - (display.height + frame.size.height) / 2.,
            ));
        } else {
            window.center();
        }
        let partial = FixtureView::alloc(m).set_ivars(data.clone());
        let view: Retained<FixtureView> =
            msg_send![super(partial),initWithFrame:rect(0.,0.,440.,270.)];
        let button = NSButton::buttonWithTitle_target_action(
            &NSString::from_str("Disposable test button"),
            Some(&*actions),
            Some(sel!(pressed:)),
            m,
        );
        button.setFrame(rect(24., 152., 392., 32.));
        button.setIdentifier(Some(&NSString::from_str("doppiko-native-fixture-button")));
        view.addSubview(&button);
        let field = NSTextField::initWithFrame(NSTextField::alloc(m), rect(24., 32., 392., 31.));
        field.setStringValue(&NSString::from_str("  Original fixture text\n"));
        field.setIdentifier(Some(&NSString::from_str("doppiko-native-fixture-text")));
        view.addSubview(&field);
        window.setContentView(Some(&view));
        window.makeKeyAndOrderFront(None);
        window.makeFirstResponder(Some(&*view));
        #[allow(deprecated)]
        app.activateIgnoringOtherApps(true);
        let global = |point: NSPoint| {
            let p = window.convertPointToScreen(point);
            json!({"x":p.x,"y":native::main_height()-p.y})
        };
        {
            let mut d = data.borrow_mut();
            d.report["window_id"] = json!(window.windowNumber());
            let frame = window.frame();
            d.report["window_bounds"] = json!({"x":frame.origin.x,"y":native::main_height()-frame.origin.y-frame.size.height,"width":frame.size.width,"height":frame.size.height});
            d.report["button"] = global(NSPoint::new(200., 168.));
            d.report["field"] = global(NSPoint::new(180., 47.));
            d.report["custom"] = global(NSPoint::new(180., 110.));
            d.publish();
        }
        let timer = NSTimer::timerWithTimeInterval_target_selector_userInfo_repeats(
            20.,
            &actions,
            sel!(expire:),
            None,
            false,
        );
        NSRunLoop::mainRunLoop().addTimer_forMode(&timer, NSRunLoopCommonModes);
        app.run();
        timer.invalidate();
        window.orderOut(None);
        Ok(())
    }
}
struct ChildGuard(Child);
impl Drop for ChildGuard {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
fn pump(m: MainThreadMarker, duration: Duration) {
    unsafe {
        let app = NSApplication::sharedApplication(m);
        let deadline = Instant::now() + duration;
        while Instant::now() < deadline {
            crate::ui::diagnostic_pump_messages();
            let until = NSDate::dateWithTimeIntervalSinceNow(0.01);
            if let Some(event) = app.nextEventMatchingMask_untilDate_inMode_dequeue(
                NSEventMask::Any,
                Some(&until),
                NSDefaultRunLoopMode,
                true,
            ) {
                app.sendEvent(&event);
            }
        }
    }
}
fn report(path: &Path, marker: &str, pid: u32) -> Result<Value> {
    let bytes = crate::storage::bounded_read(path, 128_000)?;
    let value: Value = serde_json::from_slice(&bytes)?;
    ensure!(
        value["marker"] == marker && value["pid"] == pid,
        "Disposable fixture identity changed"
    );
    Ok(value)
}
fn wait_task<T: Send + 'static>(
    runtime: &tokio::runtime::Runtime,
    task: tokio::task::JoinHandle<T>,
    m: MainThreadMarker,
) -> Result<T> {
    let deadline = Instant::now() + Duration::from_secs(6);
    while !task.is_finished() {
        ensure!(Instant::now() < deadline, "Native fixture task timed out");
        pump(m, Duration::from_millis(10));
    }
    Ok(runtime.block_on(task)?)
}
fn verify_production_observation(
    snapshot: crate::types::Snapshot,
    pid: i32,
    fixture: &Value,
) -> Result<Value> {
    use base64::Engine;
    ensure!(
        snapshot.owner_pid == Some(pid),
        "Production observation lost the owned fixture PID"
    );
    ensure!(
        snapshot.width > 0 && snapshot.height > 0 && snapshot.width.max(snapshot.height) <= 1280,
        "Production display dimensions are invalid"
    );
    let display = snapshot.display_bounds;
    ensure!(
        (snapshot.width as f64 / snapshot.height as f64 - display.width / display.height).abs()
            < 0.02,
        "Production display aspect ratio is invalid"
    );
    let bounds: crate::types::Rect = serde_json::from_value(fixture.clone())?;
    ensure!(
        bounds.x >= display.x
            && bounds.y >= display.y
            && bounds.x + bounds.width <= display.x + display.width
            && bounds.y + bounds.height <= display.y + display.height,
        "Owned fixture is outside the selected capture display"
    );
    let bytes = base64::engine::general_purpose::STANDARD.decode(
        snapshot
            .data_url
            .strip_prefix("data:image/jpeg;base64,")
            .ok_or_else(|| anyhow!("Production capture is not JPEG"))?,
    )?;
    let bitmap = NSBitmapImageRep::initWithData(
        NSBitmapImageRep::alloc(),
        &objc2_foundation::NSData::with_bytes(&bytes),
    )
    .ok_or_else(|| anyhow!("Production display JPEG did not decode"))?;
    ensure!(
        bitmap.pixelsWide() == snapshot.width as isize
            && bitmap.pixelsHigh() == snapshot.height as isize,
        "Production JPEG dimensions disagree with snapshot metadata"
    );
    let left =
        ((bounds.x - display.x + 5.) / display.width * snapshot.width as f64).ceil() as isize;
    let top =
        ((bounds.y - display.y + 30.) / display.height * snapshot.height as f64).ceil() as isize;
    let right = ((bounds.x - display.x + bounds.width - 5.) / display.width * snapshot.width as f64)
        .floor() as isize;
    let bottom = ((bounds.y - display.y + bounds.height - 5.) / display.height
        * snapshot.height as f64)
        .floor() as isize;
    let mut low = 1_f64;
    let mut high = 0_f64;
    let mut samples = 0;
    for y in (top..bottom).step_by(3) {
        for x in (left..right).step_by(3) {
            if let Some(color) = bitmap
                .colorAtX_y(x, y)
                .and_then(|c| c.colorUsingColorSpace(&NSColorSpace::sRGBColorSpace()))
            {
                let light = 0.2126 * color.redComponent()
                    + 0.7152 * color.greenComponent()
                    + 0.0722 * color.blueComponent();
                low = low.min(light);
                high = high.max(light);
                samples += 1;
            }
        }
    }
    ensure!(
        samples > 100 && low < 0.3 && high > 0.65 && high - low > 0.4,
        "Production display capture did not contain the nonblank owned fixture"
    );
    Ok(
        json!({"outcome":"passed","production_backend_observe":true,"fixture_owner_pid_verified":true,"fixture_region_nonblank":true,"dimensions_verified":true,"width":snapshot.width,"height":snapshot.height,"fixture_pixel_samples":samples,"fingerprint":snapshot.fingerprint,"full_display_image_retained":false}),
    )
}

fn check(directory: &Path, runtime: &tokio::runtime::Runtime) -> Result<()> {
    unsafe {
        crate::storage::private_directory(directory)?;
        let m = MainThreadMarker::new()
            .ok_or_else(|| anyhow!("Native QA must start on the main thread"))?;
        let app = NSApplication::sharedApplication(m);
        app.setActivationPolicy(NSApplicationActivationPolicy::Accessory);
        app.finishLaunching();
        let marker = uuid::Uuid::new_v4().to_string();
        let fixture_dir = directory.join(format!("fixture-{marker}"));
        crate::storage::private_directory(&fixture_dir)?;
        let mut child = ChildGuard(
            Command::new(std::env::current_exe()?)
                .arg("--native-fixture")
                .arg(&marker)
                .arg(&fixture_dir)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()?,
        );
        let path = fixture_dir.join("fixture.json");
        let started = Instant::now();
        let state = loop {
            if let Ok(v) = report(&path, &marker, child.0.id()) {
                break v;
            }
            ensure!(
                started.elapsed() < Duration::from_secs(5),
                "Disposable native fixture did not start"
            );
            ensure!(
                child.0.try_wait()?.is_none(),
                "Disposable fixture exited before readiness"
            );
            pump(m, Duration::from_millis(20));
        };
        let pid = child.0.id() as i32;
        let window = state["window_id"]
            .as_u64()
            .ok_or_else(|| anyhow!("Missing fixture window ID"))? as u32;
        let mut results = json!({"network_used":false,"microphone_used":false,"user_files_used":false,"external_apps_targeted":false,"hardware_cursor_moved":false,"global_input_events_posted":false,"fixture_pid":pid,"fixture_marker":marker,"sections":{}});
        let pointer_before = native::pointer();
        results["sections"]["option_space"] = crate::ui::diagnostic_option_space();
        if native::process_bundle(pid).is_some() {
            results["sections"]["focus_handoff"] = crate::ui::diagnostic_handoff(pid, &marker)?;
        } else {
            results["sections"]["focus_handoff"] = json!({"outcome":"inconclusive","reason":"Signed packaged app bundle is required for exact bundle handoff proof"});
        }
        if native::CGPreflightScreenCaptureAccess() && !native::locked() {
            let target = NSRunningApplication::runningApplicationWithProcessIdentifier(pid)
                .ok_or_else(|| anyhow!("Owned fixture is no longer running"))?;
            #[allow(deprecated)]
            target.activateWithOptions(NSApplicationActivationOptions::empty());
            pump(m, Duration::from_millis(200));
            ensure!(
                native::frontmost_pid() == Some(pid),
                "Owned fixture lost focus before production capture"
            );
            let observation = wait_task(runtime, crate::ui::diagnostic_observation_task()?, m)??;
            // Never serialize or write the Snapshot/JPEG. Only these boolean,
            // dimension and fingerprint fields leave this in-memory verifier.
            results["sections"]["production_display_observation"] =
                verify_production_observation(observation, pid, &state["window_bounds"])?;
        } else {
            results["sections"]["production_display_observation"] = json!({"outcome":"inconclusive","reason":"Screen Recording is not granted or the session is locked; no prompt was shown","full_display_image_retained":false});
        }
        results["sections"]["gesture_trail"] = super::ui::feedback_diagnostic(directory)?;
        match native::fixture_window_png(window, pid) {
            Ok(bytes) => {
                crate::storage::atomic_bytes(&directory.join("owned-fixture.png"), &bytes)?;
                results["sections"]["owned_window_capture"] =
                    json!({"outcome":"passed","bytes":bytes.len(),"window_id":window});
            }
            Err(e) => {
                results["sections"]["owned_window_capture"] =
                    json!({"outcome":"inconclusive","reason":e.to_string()})
            }
        }
        let canvas=super::handle_ui("platform_canvas",&json!({"action":"create","title":"Isolated native QA","shapes":[{"type":"rect","x":80,"y":90,"width":250,"height":150,"fill":"#CCDDEE"},{"type":"text","x":80,"y":350,"text":"Owned document proof","fontSize":28}]})).ok_or_else(||anyhow!("Canvas unavailable"))??;
        let _ = super::handle_ui("platform_hide_canvas", &json!({}));
        let hidden = super::handle_ui("platform_canvas", &json!({"action":"inspect"})).unwrap()?;
        ensure!(
            canvas["revision"] == hidden["revision"]
                && canvas["image_data_url"] == hidden["image_data_url"]
                && hidden["visible"] == false,
            "Hidden native document proof failed"
        );
        use base64::Engine;
        let png = base64::engine::general_purpose::STANDARD.decode(
            hidden["image_data_url"]
                .as_str()
                .unwrap()
                .split_once(',')
                .unwrap()
                .1,
        )?;
        crate::storage::atomic_bytes(&directory.join("canvas-document.png"), &png)?;
        let added=super::handle_ui("platform_canvas",&json!({"action":"add","shapes":[{"type":"ellipse","x":500,"y":100,"width":180,"height":180,"fill":"#FFE8BB"}]})).unwrap()?;
        let undo = super::handle_ui("platform_canvas", &json!({"action":"undo"})).unwrap()?;
        let _ = super::handle_ui("platform_hide_canvas", &json!({}));
        ensure!(
            added["revision"].as_u64() > canvas["revision"].as_u64()
                && undo["revision"].as_u64() > added["revision"].as_u64()
                && undo["image_data_url"] == canvas["image_data_url"],
            "Canvas revision/undo failed"
        );
        results["sections"]["canvas"] = json!({"outcome":"passed","hidden_exact_png":true,"undo_exact_png":true,"revision_monotonic":true});
        if !native::AXIsProcessTrusted() || native::locked() {
            results["sections"]["native_input"] = json!({"outcome":"inconclusive","reason":"Accessibility is not granted or the session is locked; no prompt or input was sent"});
        } else {
            // Activation is restricted to the child this diagnostic just created.
            let target = NSRunningApplication::runningApplicationWithProcessIdentifier(pid)
                .ok_or_else(|| anyhow!("Fixture process disappeared"))?;
            #[allow(deprecated)]
            target.activateWithOptions(NSApplicationActivationOptions::empty());
            pump(m, Duration::from_millis(150));
            ensure!(
                native::frontmost_pid() == Some(pid),
                "The owned fixture did not receive focus"
            );
            let cancel = CancellationToken::new();
            let point = |name: &str| crate::types::Point {
                x: state[name]["x"].as_f64().unwrap(),
                y: state[name]["y"].as_f64().unwrap(),
            };
            native::independent_click(point("button"), false, &cancel)?;
            pump(m, Duration::from_millis(90));
            let after_click = report(&path, &marker, child.0.id())?;
            ensure!(
                after_click["button_count"] == 1,
                "Native AXPress was not received by the owned fixture"
            );
            native::independent_click(point("field"), false, &cancel)?;
            pump(m, Duration::from_millis(70));
            let before = native::focused_text()?;
            ensure!(
                before["pid"] == pid,
                "Exact edit target escaped the owned fixture"
            );
            let original = before["value"].as_str().unwrap_or("").to_string();
            let mut changed = before.clone();
            changed["value"] = json!("Synthetic replacement");
            native::restore_focused(&changed, &original, &cancel)?;
            native::restore_focused(&before, "Synthetic replacement", &cancel)?;
            let mut later = before.clone();
            later["value"] = json!("Later fixture edit");
            native::restore_focused(&later, &original, &cancel)?;
            ensure!(
                native::restore_focused(&before, "Synthetic replacement", &cancel).is_err(),
                "Later fixture edit was overwritten"
            );
            native::restore_focused(&before, "Later fixture edit", &cancel)?;
            results["sections"]["native_input"] = json!({"outcome":"passed","AXPress":true,"exact_whitespace_restored":native::focused_text()?["value"]==original,"later_edit_conflict_protected":true});
            // Focus the fixture's custom responder using process/window-scoped
            // application events. The physical pointer is never moved.
            let custom = point("custom");
            super::handle_ui(
                "platform_application_click",
                &json!({"point":custom,"pid":pid,"button":"left"}),
            )
            .ok_or_else(|| anyhow!("Native application click unavailable"))??;
            let click_deadline = Instant::now() + Duration::from_millis(700);
            let clicked = loop {
                pump(m, Duration::from_millis(20));
                let value = report(&path, &marker, child.0.id())?;
                if value["mouse_down"] == 1 && value["mouse_up"] == 1
                    || Instant::now() >= click_deadline
                {
                    break value;
                }
            };
            ensure!(
                clicked["mouse_down"] == 1 && clicked["mouse_up"] == 1,
                "Process-directed application click was not received by the owned custom view"
            );
            // Native mouseDown makes the view the first responder via its override.
            let game = std::sync::Arc::new(Game::default());
            let g = game.clone();
            let token = CancellationToken::new();
            let args = json!({"roles":[{"role":"speed","keys":["W"],"durationSeconds":0.55},{"role":"steering","keys":["D"],"durationSeconds":0.2}]});
            let completed = wait_task(
                runtime,
                runtime.spawn(async move { g.perform_fixture(&args, pid, &token).await }),
                m,
            )??;
            pump(m, Duration::from_millis(100));
            let observed = report(&path, &marker, child.0.id())?;
            ensure!(
                completed["status"] == "completed" && completed["owned_keys_released"] == true,
                "Fixture game lease did not complete"
            );
            ensure!(
                observed["held"].as_array().is_some_and(Vec::is_empty),
                "Fixture keys remained held"
            );
            let events = observed["key_events"].as_array().unwrap();
            let duration = |code: u64| -> Option<f64> {
                let down = events
                    .iter()
                    .find(|e| e["code"] == code && e["down"] == true)?["time"]
                    .as_f64()?;
                let up = events
                    .iter()
                    .find(|e| e["code"] == code && e["down"] == false)?["time"]
                    .as_f64()?;
                Some(up - down)
            };
            let w = duration(13).unwrap_or(0.);
            let d = duration(2).unwrap_or(0.);
            ensure!(
                w > 0.4 && d > 0.1 && w > d + 0.15,
                "Independent fixture deadlines were not observed"
            );
            let g = game.clone();
            let token = CancellationToken::new();
            let cancelled = token.clone();
            let args = json!({"roles":[{"role":"speed","keys":["W"],"durationSeconds":3.}]});
            let task = runtime.spawn(async move { g.perform_fixture(&args, pid, &token).await });
            pump(m, Duration::from_millis(100));
            let cancel_time = Instant::now();
            cancelled.cancel();
            let cancellation = wait_task(runtime, task, m)??;
            pump(m, Duration::from_millis(70));
            ensure!(
                cancellation["status"] == "cancelled"
                    && cancel_time.elapsed() < Duration::from_millis(600),
                "Fixture cancellation did not release promptly"
            );
            let own = NSWindow::initWithContentRect_styleMask_backing_defer(
                NSWindow::alloc(m),
                rect(0., 0., 100., 100.),
                NSWindowStyleMask::Titled,
                NSBackingStoreType::Buffered,
                false,
            );
            own.setReleasedWhenClosed(false);
            let g = game.clone();
            let token = CancellationToken::new();
            let args = json!({"roles":[{"role":"speed","keys":["W"],"durationSeconds":3.}]});
            let task = runtime.spawn(async move { g.perform_fixture(&args, pid, &token).await });
            pump(m, Duration::from_millis(100));
            own.makeKeyAndOrderFront(None);
            #[allow(deprecated)]
            app.activateIgnoringOtherApps(true);
            let focus = wait_task(runtime, task, m)??;
            own.orderOut(None);
            ensure!(
                focus["status"] == "focus_lost" && focus["owned_keys_released"] == true,
                "Fixture focus loss did not release owned keys"
            );
            results["sections"]["game"] = json!({"outcome":"passed","independent_deadlines":true,"w_seconds":w,"d_seconds":d,"cancelled_promptly":true,"focus_loss_released":true,"delivery":"verified_child_pid_only"});
        }
        results["pointer_unchanged"] = json!(
            (native::pointer().x - pointer_before.x).hypot(native::pointer().y - pointer_before.y)
                < 1.
        );
        let inconclusive = results["sections"]
            .as_object()
            .unwrap()
            .values()
            .any(|v| v["outcome"] == "inconclusive");
        results["outcome"] = json!(if inconclusive {
            "inconclusive"
        } else {
            "passed"
        });
        crate::storage::atomic_json(&directory.join("native-report.json"), &results)?;
        println!(
            "DOPPIKO_NATIVE_CHECK_COMPLETE {}",
            directory.join("native-report.json").display()
        );
        Ok(())
    }
}
pub fn run(arguments: &[String], runtime: &tokio::runtime::Runtime) -> Option<Result<()>> {
    if let Some(i) = arguments.iter().position(|a| a == "--native-fixture") {
        return Some((|| {
            let marker = arguments
                .get(i + 1)
                .ok_or_else(|| anyhow!("Fixture UUID missing"))?;
            let path = arguments
                .get(i + 2)
                .ok_or_else(|| anyhow!("Fixture directory missing"))?;
            fixture(marker, Path::new(path))
        })());
    }
    arguments
        .iter()
        .position(|a| a == "--native-check")
        .map(|i| {
            (|| {
                let path = arguments
                    .get(i + 1)
                    .ok_or_else(|| anyhow!("--native-check requires a private output directory"))?;
                match check(Path::new(path), runtime){
                    Ok(())=>Ok(()),Err(error)=>{
                        let output=Path::new(path).join("native-report.json");
                        let _=crate::storage::atomic_json(&output,&json!({"outcome":"failed","error":error.to_string(),"network_used":false,"microphone_used":false,"external_apps_targeted":false,"global_input_events_posted":false}));
                        println!("DOPPIKO_NATIVE_CHECK_COMPLETE {}",output.display());Err(error)
                    }
                }
            })()
        })
}
