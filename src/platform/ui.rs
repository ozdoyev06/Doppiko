use super::native;
use crate::canvas::Document;
use anyhow::{Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use objc2::rc::Retained;
use objc2::runtime::ProtocolObject;
use objc2::{AnyThread, DefinedClass, MainThreadOnly, define_class, msg_send, sel};
use objc2_app_kit::*;
use objc2_foundation::{
    MainThreadMarker, NSData, NSObject, NSObjectProtocol, NSPoint, NSRect, NSSize, NSString, NSURL,
};
use serde_json::{Value, json};
use std::cell::RefCell;
use std::sync::Mutex;
use std::time::Instant;
static CANVAS_EVIDENCE: Mutex<Option<Value>> = Mutex::new(None);
pub fn canvas_evidence() -> Option<Value> {
    CANVAS_EVIDENCE
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .clone()
}

thread_local! {
    static CANVAS: RefCell<Option<CanvasUi>> = const { RefCell::new(None) };
    static OVERLAYS: RefCell<Vec<(Retained<NSPanel>,Retained<FeedbackView>)>> = const { RefCell::new(vec![]) };
    static MONITORS: RefCell<Vec<Retained<objc2::runtime::AnyObject>>> = const { RefCell::new(vec![]) };
    static CANVAS_PATH:RefCell<Option<std::path::PathBuf>>=const{RefCell::new(None)};
    static TRAIL_END:RefCell<Option<Instant>>=const{RefCell::new(None)};
}

define_class!(
    #[unsafe(super = NSObject)]
    #[thread_kind = MainThreadOnly]
    #[ivars = ()]
    struct CanvasActions;
    unsafe impl NSObjectProtocol for CanvasActions {}
    unsafe impl NSWindowDelegate for CanvasActions {
        #[unsafe(method(windowShouldClose:))]
        fn should_close(&self, window:&NSWindow)->bool { window.miniaturize(None); false }
    }
    impl CanvasActions {
        #[unsafe(method(undoDrawing:))]
        fn undo_drawing(&self,_sender:Option<&NSObject>){let _=canvas(&json!({"action":"undo"}));}
        #[unsafe(method(clearDrawing:))]
        fn clear_drawing(&self,_sender:Option<&NSObject>){let _=canvas(&json!({"action":"clear"}));}
        #[unsafe(method(saveDrawing:))]
        fn save_drawing(&self,_sender:Option<&NSObject>){let _=save_canvas();}
    }
);

struct CanvasUi {
    document: Document,
    window: Retained<NSWindow>,
    image: Retained<NSImageView>,
    undo: Retained<NSButton>,
    clear: Retained<NSButton>,
    count: Retained<NSTextField>,
    _actions: Retained<CanvasActions>,
    png: Vec<u8>,
    rendered_revision: u64,
    storage: Option<std::path::PathBuf>,
}
impl CanvasUi {
    fn new(
        mtm: MainThreadMarker,
        document: Document,
        storage: Option<std::path::PathBuf>,
    ) -> Result<Self> {
        unsafe {
            let window = NSWindow::initWithContentRect_styleMask_backing_defer(
                NSWindow::alloc(mtm),
                NSRect::new(NSPoint::new(0., 0.), NSSize::new(1000., 744.)),
                NSWindowStyleMask::Titled
                    | NSWindowStyleMask::Closable
                    | NSWindowStyleMask::Miniaturizable
                    | NSWindowStyleMask::Resizable,
                NSBackingStoreType::Buffered,
                false,
            );
            window.setReleasedWhenClosed(false);
            window.setContentMinSize(NSSize::new(640., 492.));
            window.setCollectionBehavior(
                NSWindowCollectionBehavior::Primary | NSWindowCollectionBehavior::MoveToActiveSpace,
            );
            window.setBackgroundColor(Some(&NSColor::whiteColor()));
            let partial = CanvasActions::alloc(mtm).set_ivars(());
            let actions: Retained<CanvasActions> = msg_send![super(partial), init];
            window.setDelegate(Some(ProtocolObject::from_ref(&*actions)));
            let content = NSView::initWithFrame(
                NSView::alloc(mtm),
                NSRect::new(NSPoint::new(0., 0.), NSSize::new(1000., 744.)),
            );
            let image = NSImageView::initWithFrame(
                NSImageView::alloc(mtm),
                NSRect::new(NSPoint::new(0., 0.), NSSize::new(1000., 700.)),
            );
            image.setImageScaling(NSImageScaling::ScaleProportionallyUpOrDown);
            image.setAutoresizingMask(
                NSAutoresizingMaskOptions::ViewWidthSizable
                    | NSAutoresizingMaskOptions::ViewHeightSizable,
            );
            content.addSubview(&image);
            let bar = NSView::initWithFrame(
                NSView::alloc(mtm),
                NSRect::new(NSPoint::new(0., 700.), NSSize::new(1000., 44.)),
            );
            bar.setAutoresizingMask(
                NSAutoresizingMaskOptions::ViewMinYMargin
                    | NSAutoresizingMaskOptions::ViewWidthSizable,
            );
            content.addSubview(&bar);
            fn button(
                mtm: MainThreadMarker,
                title: &str,
                x: f64,
                width: f64,
                action: objc2::runtime::Sel,
                target: &CanvasActions,
            ) -> Retained<NSButton> {
                unsafe {
                    let button = NSButton::buttonWithTitle_target_action(
                        &NSString::from_str(title),
                        Some(target),
                        Some(action),
                        mtm,
                    );
                    button.setFrame(NSRect::new(NSPoint::new(x, 10.), NSSize::new(width, 25.)));
                    button
                }
            }
            let undo = button(mtm, "Undo", 14., 70., sel!(undoDrawing:), &actions);
            bar.addSubview(&undo);
            let clear = button(mtm, "Clear", 94., 70., sel!(clearDrawing:), &actions);
            bar.addSubview(&clear);
            let save = button(mtm, "Save PNG…", 870., 116., sel!(saveDrawing:), &actions);
            save.setAutoresizingMask(NSAutoresizingMaskOptions::ViewMinXMargin);
            bar.addSubview(&save);
            let count = NSTextField::labelWithString(&NSString::from_str("1000 × 700"), mtm);
            count.setFrame(NSRect::new(NSPoint::new(650., 13.), NSSize::new(210., 20.)));
            count.setAutoresizingMask(NSAutoresizingMaskOptions::ViewMinXMargin);
            bar.addSubview(&count);
            window.setContentView(Some(&content));
            window.center();
            Ok(Self {
                document,
                window,
                image,
                undo,
                clear,
                count,
                _actions: actions,
                png: vec![],
                rendered_revision: 0,
                storage,
            })
        }
    }
    fn refresh(&mut self) -> Result<()> {
        unsafe {
            if self.png.is_empty() || self.rendered_revision != self.document.revision {
                self.png = native::render_canvas(&self.document)?;
                let data = NSData::with_bytes(&self.png);
                let image = NSImage::initWithData(NSImage::alloc(), &data)
                    .ok_or_else(|| anyhow::anyhow!("Unable to display rendered drawing"))?;
                self.image.setImage(Some(&image));
                self.rendered_revision = self.document.revision;
            }
            self.window.setTitle(&NSString::from_str(&format!(
                "Doppiko — {}",
                self.document.title
            )));
            let state = self.document.state();
            self.undo
                .setEnabled(state["undoAvailable"].as_bool().unwrap_or(false));
            self.clear.setEnabled(!self.document.shapes.is_empty());
            self.count.setStringValue(&NSString::from_str(&format!(
                "{} · 1000 × 700",
                self.document.shapes.len()
            )));
            Ok(())
        }
    }
    fn publish(&self, changed: bool) -> Value {
        let mut state = self.document.state();
        state["mutated"] = json!(changed);
        state["visible"] = json!(self.window.isVisible() && !self.window.isMiniaturized());
        state["minimized"] = json!(self.window.isMiniaturized());
        state["autosaved"] = json!(self.storage.is_some());
        let url = format!("data:image/png;base64,{}", STANDARD.encode(&self.png));
        state["data_url"] = json!(url);
        state["image_data_url"] = state["data_url"].clone();
        *CANVAS_EVIDENCE.lock().unwrap_or_else(|p| p.into_inner()) = Some(state.clone());
        state
    }
    fn reveal(&self) {
        if self.window.isMiniaturized() {
            self.window.deminiaturize(None)
        }
        self.window.makeKeyAndOrderFront(None);
        if let Some(mtm) = MainThreadMarker::new() {
            let app = NSApplication::sharedApplication(mtm);
            app.unhide(None);
            #[allow(deprecated)]
            app.activateIgnoringOtherApps(true);
        }
    }
}

fn canvas(args: &Value) -> Result<Value> {
    let mtm = MainThreadMarker::new()
        .ok_or_else(|| anyhow::anyhow!("Canvas must run on AppKit's main thread"))?;
    CANVAS.with(|slot| {
        let mut slot = slot.borrow_mut();
        if slot.is_none() {
            ensure!(
                args["action"] == "create",
                "Create a drawing workspace first"
            );
            *slot = Some(CanvasUi::new(
                mtm,
                Document::default(),
                CANVAS_PATH.with(|p| p.borrow().clone()),
            )?);
        }
        let ui = slot.as_mut().unwrap();
        let mut next = ui.document.clone();
        let changed = next.apply(args)?;
        if changed {
            if let Some(path) = ui.storage.as_ref() {
                next.save(path)?;
            }
            ui.document = next;
        }
        ui.refresh()?;
        if args["action"] != "inspect" {
            ui.reveal();
        }
        let state = ui.publish(changed);
        Ok(state)
    })
}
fn install_canvas_storage(payload: &Value) -> Result<()> {
    let Some(support) = payload["support_directory"].as_str() else {
        return Ok(());
    };
    let path = std::path::PathBuf::from(support).join("canvas-document.json");
    let same = CANVAS_PATH.with(|p| {
        let same = p.borrow().as_ref() == Some(&path);
        *p.borrow_mut() = Some(path.clone());
        same
    });
    if same {
        return Ok(());
    }
    CANVAS.with(|slot| {
        if let Some(previous) = slot.borrow_mut().take() {
            previous.window.orderOut(None);
        }
    });
    *CANVAS_EVIDENCE.lock().unwrap_or_else(|p| p.into_inner()) = None;
    if let Some(document) = Document::load(&path)? {
        let m = MainThreadMarker::new()
            .ok_or_else(|| anyhow::anyhow!("Drawing restore must run on the main thread"))?;
        let mut restored = CanvasUi::new(m, document, Some(path))?;
        restored.refresh()?;
        restored.window.orderOut(None);
        restored.publish(false);
        CANVAS.with(|slot| *slot.borrow_mut() = Some(restored));
    }
    Ok(())
}
fn save_canvas() -> Result<Value> {
    let mtm =
        MainThreadMarker::new().ok_or_else(|| anyhow::anyhow!("Save requires main thread"))?;
    let (title, png) = CANVAS.with(|slot| {
        let slot = slot.borrow();
        let ui = slot
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("No drawing is open"))?;
        Ok::<_, anyhow::Error>((ui.document.title.clone(), ui.png.clone()))
    })?;
    let panel = NSSavePanel::savePanel(mtm);
    unsafe {
        panel.setCanCreateDirectories(true);
        panel.setNameFieldStringValue(&NSString::from_str(&format!(
            "{}.png",
            title.replace('/', "-")
        )));
    }
    if panel.runModal() == 1 {
        let url = panel
            .URL()
            .ok_or_else(|| anyhow::anyhow!("No export location selected"))?;
        let path = unsafe { url.path() }
            .ok_or_else(|| anyhow::anyhow!("Export must be a local file"))?
            .to_string();
        use std::io::Write;
        use std::os::unix::fs::OpenOptionsExt;
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .mode(0o600)
            .open(path)?;
        file.write_all(&png)?;
        file.sync_all()?;
        return Ok(json!({"saved":true}));
    }
    Ok(json!({"saved":false,"cancelled":true}))
}

#[derive(Default)]
struct FeedbackIvars {
    items: RefCell<Vec<Value>>,
    origin: crate::types::Point,
}
define_class!(
    #[unsafe(super = NSView)]
    #[thread_kind = MainThreadOnly]
    #[ivars = FeedbackIvars]
    struct FeedbackView;
    unsafe impl NSObjectProtocol for FeedbackView {}
    impl FeedbackView {
        #[unsafe(method(isFlipped))]fn flipped(&self)->bool{true}
        #[unsafe(method(isOpaque))]fn opaque(&self)->bool{false}
        #[unsafe(method(drawRect:))]
        fn draw_rect(&self,_rect:NSRect){unsafe{
            if let Some(context)=NSGraphicsContext::currentContext(){let cg=Retained::as_ptr(&context.CGContext()).cast();
                for item in self.ivars().items.borrow().iter(){draw_feedback(cg,item,self.ivars().origin);}
            }
        }}
    }
);
unsafe fn draw_feedback(c: native::CF, item: &Value, origin: crate::types::Point) {
    unsafe {
        let color = crate::canvas::paint(item.get("color"))
            .ok()
            .flatten()
            .unwrap_or([0.98, 0.35, 0.21]);
        native::CGContextSaveGState(c);
        native::CGContextSetRGBStrokeColor(c, color[0], color[1], color[2], 1.);
        native::CGContextSetRGBFillColor(c, color[0], color[1], color[2], 0.15);
        native::CGContextSetLineWidth(c, item["width"].as_f64().unwrap_or(4.).clamp(1., 12.));
        native::CGContextSetLineCap(c, 1);
        native::CGContextSetLineJoin(c, 1);
        native::CGContextBeginPath(c);
        let x = item["x"].as_f64().unwrap_or(0.) - origin.x;
        let y = item["y"].as_f64().unwrap_or(0.) - origin.y;
        let shape = item["shape"].as_str().unwrap_or("path");
        if shape == "trail" {
            if let Some(points) = item["points"].as_array() {
                for segment in points.windows(2) {
                    let a = &segment[0];
                    let b = &segment[1];
                    let alpha = a["alpha"]
                        .as_f64()
                        .unwrap_or(1.)
                        .min(b["alpha"].as_f64().unwrap_or(1.))
                        * item["fade"].as_f64().unwrap_or(1.)
                        * 0.72;
                    native::CGContextSetRGBStrokeColor(c, 1., 1., 1., alpha);
                    native::CGContextSetLineWidth(c, 2.8);
                    native::CGContextBeginPath(c);
                    native::CGContextMoveToPoint(
                        c,
                        a["x"].as_f64().unwrap_or(0.) - origin.x,
                        a["y"].as_f64().unwrap_or(0.) - origin.y,
                    );
                    native::CGContextAddLineToPoint(
                        c,
                        b["x"].as_f64().unwrap_or(0.) - origin.x,
                        b["y"].as_f64().unwrap_or(0.) - origin.y,
                    );
                    native::CGContextDrawPath(c, 2);
                }
            }
        } else if shape == "caption" {
            if let Some(text) = item["text"].as_str().filter(|s| !s.is_empty()) {
                let _ = native::draw_caption(c, text, x + 18., y - 8.);
            }
        } else if shape == "circle" || shape == "ellipse" {
            let w = item["radius"]
                .as_f64()
                .map(|v| v * 2.)
                .or_else(|| item["width"].as_f64())
                .unwrap_or(80.);
            let h = item["height"].as_f64().unwrap_or(w);
            native::CGContextAddEllipseInRect(
                c,
                crate::types::Rect {
                    x,
                    y,
                    width: w,
                    height: h,
                }
                .into(),
            );
            native::CGContextDrawPath(c, 2);
        } else if shape == "rect" {
            native::CGContextAddRect(
                c,
                crate::types::Rect {
                    x,
                    y,
                    width: item["width"].as_f64().unwrap_or(80.),
                    height: item["height"].as_f64().unwrap_or(60.),
                }
                .into(),
            );
            native::CGContextDrawPath(c, 2);
        } else {
            let points = item["points"].as_array();
            if let Some(points) = points {
                for (i, p) in points.iter().enumerate() {
                    let px = p["x"].as_f64().unwrap_or(0.) - origin.x;
                    let py = p["y"].as_f64().unwrap_or(0.) - origin.y;
                    if i == 0 {
                        native::CGContextMoveToPoint(c, px, py)
                    } else {
                        native::CGContextAddLineToPoint(c, px, py)
                    }
                }
                if item["closed"] == true {
                    native::CGContextClosePath(c)
                }
                native::CGContextDrawPath(c, 2);
            }
        }
        native::CGContextRestoreGState(c);
    }
}
fn overlay(payload: &Value) -> Result<Value> {
    unsafe {
        let mtm = MainThreadMarker::new()
            .ok_or_else(|| anyhow::anyhow!("Overlay requires main thread"))?;
        let action = payload["action"].as_str().unwrap_or("add");
        if action == "trail_end" {
            TRAIL_END.with(|end| *end.borrow_mut() = Some(Instant::now()));
            return Ok(json!({"fading":true}));
        }
        if action == "trail" {
            TRAIL_END.with(|end| *end.borrow_mut() = None);
        }
        OVERLAYS.with(|windows|{let mut windows=windows.borrow_mut();if action=="clear"{for(w,_)in windows.drain(..){w.orderOut(None)}return Ok(json!({"cleared":true}));}
        if windows.is_empty()&&["suspend","resume"].contains(&action){return Ok(json!({"visible":false}));}
        if windows.is_empty(){for display in native::displays(){
            let frame=NSRect::new(NSPoint::new(display.x,native::main_height()-display.y-display.height),NSSize::new(display.width,display.height));
            let panel=NSPanel::initWithContentRect_styleMask_backing_defer(NSPanel::alloc(mtm),frame,NSWindowStyleMask::Borderless|NSWindowStyleMask::NonactivatingPanel,NSBackingStoreType::Buffered,false);
            panel.setReleasedWhenClosed(false);panel.setOpaque(false);panel.setBackgroundColor(Some(&NSColor::clearColor()));panel.setHasShadow(false);panel.setIgnoresMouseEvents(true);panel.setHidesOnDeactivate(false);panel.setLevel(27);
            panel.setCollectionBehavior(NSWindowCollectionBehavior::CanJoinAllSpaces|NSWindowCollectionBehavior::FullScreenAuxiliary|NSWindowCollectionBehavior::Stationary|NSWindowCollectionBehavior::IgnoresCycle);
            let partial=FeedbackView::alloc(mtm).set_ivars(FeedbackIvars{items:RefCell::new(vec![]),origin:crate::types::Point{x:display.x,y:display.y}});
            let view:Retained<FeedbackView>=msg_send![super(partial),initWithFrame:NSRect::new(NSPoint::new(0.,0.),NSSize::new(display.width,display.height))];
            panel.setContentView(Some(&view));windows.push((panel,view));
        }}
        for(window,view)in windows.iter(){if action=="suspend"{window.orderOut(None);continue}if action!="resume"{
            let mut items=view.ivars().items.borrow_mut();if action=="trail"{items.retain(|i|i["shape"]!="trail");}items.push(payload.clone());if items.len()>128{items.remove(0);}
        }view.setNeedsDisplay(true);window.orderFrontRegardless();}
        Ok(json!({"visible":action!="suspend"}))
    })
    }
}

pub fn tick() {
    let elapsed = TRAIL_END.with(|end| end.borrow().map(|t| t.elapsed().as_secs_f64()));
    if let Some(elapsed) = elapsed {
        OVERLAYS.with(|windows| {
            for (_, view) in windows.borrow().iter() {
                let mut items = view.ivars().items.borrow_mut();
                if elapsed >= 0.45 {
                    items.retain(|item| item["shape"] != "trail");
                } else {
                    for item in items.iter_mut().filter(|i| i["shape"] == "trail") {
                        item["fade"] = json!(1. - elapsed / 0.45);
                    }
                }
                view.setNeedsDisplay(true);
            }
        });
        if elapsed >= 0.45 {
            TRAIL_END.with(|end| *end.borrow_mut() = None);
        }
    }
}

fn state() -> Result<Value> {
    unsafe {
        let workspace = NSWorkspace::sharedWorkspace();
        let app = workspace.frontmostApplication();
        Ok(
            json!({"pid":app.as_ref().map(|a|a.processIdentifier()),"bundle_id":app.as_ref().and_then(|a|a.bundleIdentifier()).map(|s|s.to_string()),"name":app.and_then(|a|a.localizedName()).map(|s|s.to_string())}),
        )
    }
}
fn open_app(payload: &Value) -> Result<Value> {
    unsafe {
        let name = payload["name"].as_str().unwrap_or("");
        ensure!(
            !name.is_empty()
                && name.len() <= 160
                && !name.contains(['/', '\\'])
                && !name.chars().any(char::is_control),
            "Invalid application name"
        );
        let canonical = match name.to_lowercase().as_str() {
            "calculator" | "калькулятор" => "com.apple.calculator",
            "safari" | "сафари" => "com.apple.Safari",
            "notes" | "заметки" => "com.apple.Notes",
            "finder" => "com.apple.finder",
            "textedit" => "com.apple.TextEdit",
            _ => name,
        };
        let workspace = NSWorkspace::sharedWorkspace();
        let url = workspace
            .URLForApplicationWithBundleIdentifier(&NSString::from_str(canonical))
            .or_else(|| {
                #[allow(deprecated)]
                workspace
                    .fullPathForApplication(&NSString::from_str(name))
                    .map(|p| NSURL::fileURLWithPath(&p))
            })
            .ok_or_else(|| anyhow::anyhow!("Application is not installed"))?;
        ensure!(workspace.openURL(&url), "Application launch request failed");
        Ok(json!({"launch_requested":true,"name":name}))
    }
}
fn application_click(payload: &Value) -> Result<Value> {
    unsafe {
        let point: crate::types::Point = serde_json::from_value(payload["point"].clone())?;
        let expected = payload["pid"].as_i64().unwrap_or(0) as i32;
        ensure!(
            state()?["pid"].as_i64() == Some(expected as i64),
            "Foreground application changed; no application click was sent"
        );
        let hit = native::window_at(point)
            .ok_or_else(|| anyhow::anyhow!("No visible window at this point"))?;
        ensure!(
            hit["pid"].as_i64() == Some(expected as i64),
            "Target window is covered by another application"
        );
        let bounds: crate::types::Rect = serde_json::from_value(hit["bounds"].clone())?;
        let window = hit["window_id"].as_i64().unwrap_or(0) as isize;
        let location = NSPoint::new(
            point.x - bounds.x,
            native::main_height() - (point.y - bounds.y),
        );
        let right = payload["button"] == "right";
        let uptime = objc2_foundation::NSProcessInfo::processInfo().systemUptime();
        let number = (uptime * 1000.) as isize & 0x3fffffff;
        let mut events = Vec::new();
        for down in [true, false] {
            let kind = match (right, down) {
                (true, true) => NSEventType::RightMouseDown,
                (true, false) => NSEventType::RightMouseUp,
                (false, true) => NSEventType::LeftMouseDown,
                _ => NSEventType::LeftMouseUp,
            };
            let event=NSEvent::mouseEventWithType_location_modifierFlags_timestamp_windowNumber_context_eventNumber_clickCount_pressure(kind,location,NSEventModifierFlags::empty(),uptime,window,None,number,1,if down{1.}else{0.});
            let e = event
                .and_then(|e| e.CGEvent())
                .ok_or_else(|| anyhow::anyhow!("Cannot create native application mouse event"))?;
            let p = Retained::as_ptr(&e).cast();
            native::CGEventSetIntegerValueField(p, 42, native::EVENT_TAG);
            native::CGEventSetIntegerValueField(p, 0, number as i64);
            native::CGEventSetIntegerValueField(p, 1, 1);
            native::CGEventSetIntegerValueField(p, 3, if right { 1 } else { 0 });
            native::CGEventSetIntegerValueField(p, 40, expected as i64);
            native::CGEventSetIntegerValueField(p, 91, window as i64);
            native::CGEventSetIntegerValueField(p, 92, window as i64);
            events.push(e);
        }
        native::validate_hit(point, Some(expected))?;
        native::post_application_pair(
            Retained::as_ptr(&events[0]).cast(),
            Retained::as_ptr(&events[1]).cast(),
            expected,
        )?;
        Ok(
            json!({"dispatched":true,"verified":false,"method":"application","pid":expected,"window_id":window}),
        )
    }
}

fn install_monitors() -> Result<Value> {
    unsafe {
        MONITORS.with(|monitors| {
            let mut monitors = monitors.borrow_mut();
            if !monitors.is_empty() {
                return;
            }
            let mask = NSEventMask::KeyDown
                | NSEventMask::KeyUp
                | NSEventMask::ScrollWheel
                | NSEventMask::LeftMouseDragged
                | NSEventMask::RightMouseDragged
                | NSEventMask::OtherMouseDragged
                | NSEventMask::FlagsChanged
                | NSEventMask::LeftMouseDown
                | NSEventMask::RightMouseDown
                | NSEventMask::OtherMouseDown;
            let global = block2::RcBlock::new(|event: std::ptr::NonNull<NSEvent>| {
                let event = event.as_ref();
                let own = event
                    .CGEvent()
                    .map(|e| {
                        native::CGEventGetIntegerValueField(Retained::as_ptr(&e).cast(), 42)
                            == native::EVENT_TAG
                    })
                    .unwrap_or(false);
                if !own {
                    super::physical_input();
                }
            });
            if let Some(m) = NSEvent::addGlobalMonitorForEventsMatchingMask_handler(mask, &global) {
                monitors.push(m);
            }
            let local = block2::RcBlock::new(|event: std::ptr::NonNull<NSEvent>| -> *mut NSEvent {
                let e = event.as_ref();
                let own = e
                    .CGEvent()
                    .map(|v| {
                        native::CGEventGetIntegerValueField(Retained::as_ptr(&v).cast(), 42)
                            == native::EVENT_TAG
                    })
                    .unwrap_or(false);
                if !own {
                    super::physical_input();
                }
                event.as_ptr()
            });
            if let Some(m) = NSEvent::addLocalMonitorForEventsMatchingMask_handler(mask, &local) {
                monitors.push(m);
            }
        });
        Ok(json!({"installed":true}))
    }
}

pub fn handle(kind: &str, payload: &Value) -> Option<Result<Value>> {
    Some(match kind {
        "platform_canvas" => canvas(payload),
        "platform_canvas_save" => save_canvas(),
        "platform_hide_canvas" => {
            CANVAS.with(|slot| {
                if let Some(canvas) = slot.borrow().as_ref() {
                    canvas.window.orderOut(None);
                }
            });
            Ok(json!({"hidden":true}))
        }
        "platform_overlay" => overlay(payload),
        "platform_state" => state(),
        "platform_open_app" => open_app(payload),
        "platform_application_click" => application_click(payload),
        "platform_install" => {
            let result = install_monitors();
            if install_canvas_storage(payload).is_err() {
                eprintln!(
                    "Doppiko: saved drawing could not be restored; its vector file was left unchanged"
                );
            }
            result
        }
        "platform_settings" => {
            let key = payload["kind"].as_str().unwrap_or("accessibility");
            let pane = match key {
                "screen" | "screenrecording" => "Privacy_ScreenCapture",
                "microphone" | "mic" => "Privacy_Microphone",
                "speech" => "Privacy_SpeechRecognition",
                _ => "Privacy_Accessibility",
            };
            let url = NSURL::URLWithString(&NSString::from_str(&format!(
                "x-apple.systempreferences:com.apple.preference.security?{pane}"
            )));
            match url {
                Some(url) => {
                    unsafe { NSWorkspace::sharedWorkspace().openURL(&url) };
                    Ok(json!({"opened":true}))
                }
                None => Err(anyhow::anyhow!("Invalid settings URL")),
            }
        }
        _ => return None,
    })
}

pub(super) fn feedback_diagnostic(directory: &std::path::Path) -> Result<Value> {
    let m = MainThreadMarker::new()
        .ok_or_else(|| anyhow::anyhow!("Feedback QA must run on main thread"))?;
    let points = (0..40)
        .map(|i| {
            let t = i as f64 / 39.;
            json!({"x":45.+t*300.,"y":120.+(t*std::f64::consts::TAU).sin()*55.,"alpha":t})
        })
        .collect::<Vec<_>>();
    let partial = FeedbackView::alloc(m).set_ivars(FeedbackIvars {
        items: RefCell::new(vec![json!({"shape":"trail","points":points,"fade":1.})]),
        origin: crate::types::Point::default(),
    });
    let view: Retained<FeedbackView> = unsafe {
        msg_send![super(partial),initWithFrame:NSRect::new(NSPoint::new(0.,0.),NSSize::new(400.,240.))]
    };
    let window = unsafe {
        NSWindow::initWithContentRect_styleMask_backing_defer(
            NSWindow::alloc(m),
            view.frame(),
            NSWindowStyleMask::Borderless,
            NSBackingStoreType::Buffered,
            false,
        )
    };
    unsafe {
        window.setReleasedWhenClosed(false);
    }
    window.setContentView(Some(&view));
    crate::ui::snapshot_view(&view, directory, "gesture-trail.png")?;
    view.ivars().items.borrow_mut()[0]["fade"] = json!(0.25);
    view.setNeedsDisplay(true);
    crate::ui::snapshot_view(&view, directory, "gesture-trail-fading.png")?;
    view.ivars().items.borrow_mut().clear();
    view.setNeedsDisplay(true);
    crate::ui::snapshot_view(&view, directory, "gesture-trail-ended.png")?;
    window.orderOut(None);
    Ok(
        json!({"outcome":"passed","production_feedback_view":true,"bounded_points":40,"release_fade_seconds":0.45,"files":["gesture-trail.png","gesture-trail-fading.png","gesture-trail-ended.png"]}),
    )
}
