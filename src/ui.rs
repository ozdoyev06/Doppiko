//! Native AppKit presentation. Workers exchange owned JSON only; all AppKit
//! controls, windows, event monitors and sheets remain on the main thread.
#![allow(unused_unsafe)]
use crate::{app::AppController, bridge::UiMessage, config::Settings};
use anyhow::{Result, anyhow, ensure};
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, ProtocolObject};
use objc2::{AnyThread, DefinedClass, MainThreadOnly, define_class, msg_send, sel};
use objc2_app_kit::*;
use objc2_foundation::{
    MainThreadMarker, NSBundle, NSMutableAttributedString, NSNotification, NSObject,
    NSObjectProtocol, NSPoint, NSRange, NSRect, NSRunLoop, NSRunLoopCommonModes, NSSize, NSString,
    NSTimer,
};
use serde_json::{Value, json};
use std::{
    cell::{Cell, RefCell},
    collections::{HashMap, HashSet},
    path::PathBuf,
    sync::{Arc, Mutex, OnceLock, mpsc::Receiver},
    time::{Duration, Instant},
};

static CONTROLLER: OnceLock<Arc<AppController>> = OnceLock::new();
thread_local! {static UI:RefCell<Option<UiState>>=const{RefCell::new(None)};}
fn with_ui<R>(f: impl FnOnce(&mut UiState) -> R) -> Option<R> {
    UI.with(|slot| {
        let Ok(mut slot) = slot.try_borrow_mut() else {
            return None;
        };
        slot.as_mut().map(f)
    })
}

define_class!(
    #[unsafe(super=NSObject)] #[thread_kind=MainThreadOnly] #[ivars=()]
    struct Delegate;
    unsafe impl NSObjectProtocol for Delegate{}
    unsafe impl NSApplicationDelegate for Delegate{
        #[unsafe(method(applicationDidFinishLaunching:))]
        fn launched(&self,_notification:&NSNotification){with_ui(|ui|ui.show_initial());}
        #[unsafe(method(applicationShouldTerminateAfterLastWindowClosed:))]
        fn keep_running(&self,_app:&NSApplication)->bool{false}
        #[unsafe(method(applicationShouldHandleReopen:hasVisibleWindows:))]
        fn reopen(&self,_app:&NSApplication,_visible:bool)->bool{with_ui(|ui|ui.show_main(Page::Chat));true}
        #[unsafe(method(applicationWillTerminate:))]
        fn terminate(&self,_notification:&NSNotification){if let Some(c)=CONTROLLER.get(){c.shutdown();}}
    }
    unsafe impl NSWindowDelegate for Delegate{
        #[unsafe(method(windowShouldClose:))]
        fn close(&self,window:&NSWindow)->bool{window.orderOut(None);false}
    }
    impl Delegate{
        #[unsafe(method(tick:))]fn tick(&self,_timer:&NSTimer){with_ui(|ui|ui.tick());}
        #[unsafe(method(activate:))]fn activate(&self,sender:&AnyObject){let tag:isize=unsafe{msg_send![sender,tag]};with_ui(|ui|{if let Some(action)=ui.actions.get(&tag).cloned(){if let Err(error)=ui.perform(action){ui.show_error(&error.to_string());}}});}
        #[unsafe(method(quit:))]fn quit(&self,_sender:Option<&AnyObject>){if let Some(c)=CONTROLLER.get(){c.shutdown();}if let Some(m)=MainThreadMarker::new(){NSApplication::sharedApplication(m).terminate(None);}}
    }
);
define_class!(
    #[unsafe(super=NSView)] #[thread_kind=MainThreadOnly] #[ivars=()]
    struct FlippedView;
    unsafe impl NSObjectProtocol for FlippedView{}
    impl FlippedView{#[unsafe(method(isFlipped))]fn flipped(&self)->bool{true}}
);
define_class!(
    #[unsafe(super=NSTextView)] #[thread_kind=MainThreadOnly] #[ivars=bool]
    struct ComposerView;
    unsafe impl NSObjectProtocol for ComposerView{}
    impl ComposerView{
        #[unsafe(method(acceptsFirstMouse:))]fn first_mouse(&self,_event:Option<&NSEvent>)->bool{true}
        #[unsafe(method(drawRect:))]fn draw_composer(&self,dirty:NSRect){unsafe{
            let _:()=msg_send![super(self),drawRect:dirty];
            if self.string().is_empty(){
                let ru=CONTROLLER.get().is_some_and(|c|c.settings().language=="ru");
                let text=NSString::from_str(if ru{"Напишите Doppiko…"}else{"Message Doppiko…"});
                let attributes=objc2_foundation::NSDictionary::from_slices(&[NSFontAttributeName,NSForegroundColorAttributeName],&[&*NSFont::systemFontOfSize(14.) as &AnyObject,&*color(0.45) as &AnyObject]);
                text.drawAtPoint_withAttributes(NSPoint::new(16.,11.),Some(&attributes));
            }
        }}
        #[unsafe(method(keyDown:))]fn key_down(&self,event:&NSEvent){unsafe{
            if event.keyCode()==53{if let Some(c)=CONTROLLER.get(){c.stop();}return}
            if event.keyCode()==36&&!event.modifierFlags().contains(NSEventModifierFlags::Shift)&&!NSTextInputClient::hasMarkedText(&**self){let island=*self.ivars();with_ui(|ui|{if let Err(e)=ui.send(island){ui.show_error(&e.to_string());}});return}
            let _:()=msg_send![super(self),keyDown:event];
        }}
    }
);
#[derive(Default)]
struct IslandIvars {
    progress: Cell<f64>,
    level: Cell<f64>,
    caption: RefCell<String>,
}
define_class!(
    #[unsafe(super=NSView)] #[thread_kind=MainThreadOnly] #[ivars=IslandIvars]
    struct IslandSurface;
    unsafe impl NSObjectProtocol for IslandSurface{}
    impl IslandSurface{
        #[unsafe(method(isOpaque))]fn opaque(&self)->bool{false}
        #[unsafe(method(acceptsFirstMouse:))]fn first_mouse(&self,_event:Option<&NSEvent>)->bool{true}
        #[unsafe(method(mouseDown:))]fn clicked(&self,_event:&NSEvent){with_ui(|ui|ui.set_island_expanded(true));}
        #[unsafe(method(drawRect:))]fn draw(&self,_dirty:NSRect){unsafe{
            let b=self.bounds();let radius=(12.+self.ivars().progress.get()*16.).min(b.size.height/2.);
            NSColor::blackColor().setFill();NSBezierPath::bezierPathWithRoundedRect_xRadius_yRadius(b,radius,radius).fill();
            if self.ivars().progress.get()<0.8{
                let caption=self.ivars().caption.borrow();let text=NSString::from_str(&caption);
                let attributes=objc2_foundation::NSDictionary::from_slices(&[NSFontAttributeName,NSForegroundColorAttributeName],&[&*NSFont::systemFontOfSize_weight(11.,0.18) as &AnyObject,&*NSColor::whiteColor() as &AnyObject]);
                let size=text.sizeWithAttributes(Some(&attributes));text.drawAtPoint_withAttributes(NSPoint::new((b.size.width-size.width)/2.,(b.size.height-size.height)/2.),Some(&attributes));
                let level=self.ivars().level.get();if level>0.{NSColor::colorWithWhite_alpha(1.,0.88).setFill();for i in 0..5{let h=3.+level*14.*(0.5+(i as f64*1.7).sin().abs()*0.5);NSBezierPath::bezierPathWithRoundedRect_xRadius_yRadius(NSRect::new(NSPoint::new(15.+i as f64*4.,(b.size.height-h)/2.),NSSize::new(2.,h)),1.,1.).fill();}}
            }
        }}
    }
);
define_class!(
    #[unsafe(super=NSPanel)] #[thread_kind=MainThreadOnly] #[ivars=()]
    struct IslandPanel;
    unsafe impl NSObjectProtocol for IslandPanel{}
    impl IslandPanel{#[unsafe(method(canBecomeKeyWindow))]fn can_key(&self)->bool{true}#[unsafe(method(canBecomeMainWindow))]fn can_main(&self)->bool{false}}
);

#[derive(Clone, Copy, PartialEq)]
enum Page {
    Chat,
    History,
    Settings,
    Addons,
    Setup,
}
#[derive(Clone)]
enum Action {
    Page(Page),
    NewChat,
    Select(String),
    Delete(String),
    Resume(String),
    Send(bool),
    Mic,
    Latest(bool),
    SaveSettings,
    SaveKey,
    DeleteKey,
    Preview,
    Permission(String),
    PermissionSettings(String),
    SetupNext,
    SetupBack,
    FolderAccess,
    Addon(String),
}
struct Chat {
    container: Retained<NSView>,
    scroll: Retained<NSScrollView>,
    document: Retained<FlippedView>,
    composer: Retained<ComposerView>,
    send: Retained<NSButton>,
    mic: Retained<NSButton>,
    latest: Retained<NSButton>,
    rendered: String,
    width: f64,
    recording_icon: bool,
    rows: Vec<ChatRow>,
    placeholder: Vec<Retained<NSTextField>>,
    paints: u64,
    created_rows: u64,
}
struct ChatRow {
    signature: String,
    heading: Retained<NSTextField>,
    text: Retained<NSTextView>,
    height: f64,
}
struct SettingsForm {
    name: Retained<NSTextField>,
    language: Retained<NSPopUpButton>,
    motion: Retained<NSPopUpButton>,
    voice: Retained<NSPopUpButton>,
    chord: Retained<NSPopUpButton>,
    model: Retained<NSPopUpButton>,
    budget: Retained<NSTextField>,
    wake: Retained<NSButton>,
    sound: Retained<NSButton>,
    screen: Retained<NSButton>,
    computer: Retained<NSButton>,
    web: Retained<NSButton>,
    key: Retained<NSSecureTextField>,
}
struct PendingConfirmation {
    alert: Retained<NSAlert>,
    cancel: tokio_util::sync::CancellationToken,
    reply: Arc<Mutex<Option<tokio::sync::oneshot::Sender<std::result::Result<Value, String>>>>>,
}
struct Tween {
    from: NSRect,
    to: NSRect,
    start: Instant,
    from_progress: f64,
    to_progress: f64,
}
struct UiState {
    controller: Arc<AppController>,
    rx: Receiver<UiMessage>,
    delegate: Retained<Delegate>,
    mtm: MainThreadMarker,
    main: Retained<NSWindow>,
    content: Retained<NSView>,
    page: Page,
    main_chat: Chat,
    island_chat: Chat,
    island: Retained<IslandPanel>,
    surface: Retained<IslandSurface>,
    expanded: bool,
    progress: f64,
    tween: Option<Tween>,
    screen: Retained<NSScreen>,
    leave_since: Option<Instant>,
    actions: HashMap<isize, Action>,
    next_tag: isize,
    page_tags: Vec<isize>,
    rendering_page: bool,
    settings: Option<SettingsForm>,
    page_scroll: Option<Retained<NSScrollView>>,
    setup_step: usize,
    setup_name: Option<Retained<NSTextField>>,
    setup_language: Option<Retained<NSPopUpButton>>,
    setup_key: Option<Retained<NSSecureTextField>>,
    key_configured: bool,
    header: Retained<NSTextField>,
    status: Retained<NSTextField>,
    island_status: Retained<NSTextField>,
    mode: String,
    detail: String,
    streaming: String,
    chat_dirty: bool,
    transcript: String,
    capture_depth: usize,
    capture_main: bool,
    capture_island: bool,
    control_task: Option<String>,
    handoff_tasks: HashSet<String>,
    last_external_pid: Option<i32>,
    pending: Option<PendingConfirmation>,
    chord_held: bool,
    ptt_started: bool,
    preview: bool,
    fixture_history: Option<Value>,
    wait_release: bool,
    last_chord: String,
    last_wake: Instant,
    folders: Vec<Retained<objc2_foundation::NSURL>>,
    hotkey_launch: bool,
    wake_level: f64,
    was_active: bool,
    feedback_expiry: Option<Instant>,
    last_resize: NSSize,
}

fn rect(x: f64, y: f64, w: f64, h: f64) -> NSRect {
    NSRect::new(NSPoint::new(x, y), NSSize::new(w, h))
}
fn color(white: f64) -> Retained<NSColor> {
    NSColor::colorWithWhite_alpha(white, 1.)
}
fn background(view: &NSView, white: f64, corner: f64) {
    unsafe {
        view.setWantsLayer(true);
        if let Some(layer) = view.layer() {
            layer.setBackgroundColor(Some(&color(white).CGColor()));
            layer.setCornerRadius(corner);
            layer.setMasksToBounds(true);
        }
    }
}
fn label(
    m: MainThreadMarker,
    text: &str,
    size: f64,
    muted: bool,
    frame: NSRect,
) -> Retained<NSTextField> {
    let v = NSTextField::labelWithString(&NSString::from_str(text), m);
    v.setFrame(frame);
    if frame.size.height >= 30. && size <= 14. {
        v.setMaximumNumberOfLines(0);
        v.setPreferredMaxLayoutWidth(frame.size.width);
        if let Some(cell) = v.cell() {
            cell.setWraps(true);
            cell.setScrollable(false);
            cell.setLineBreakMode(NSLineBreakMode::ByWordWrapping);
        }
    }
    v.setFont(Some(&NSFont::systemFontOfSize_weight(
        size,
        if size >= 20. { 0.2 } else { 0. },
    )));
    v.setTextColor(Some(&color(if muted { 0.58 } else { 0.94 })));
    v
}
fn flip(m: MainThreadMarker, frame: NSRect) -> Retained<FlippedView> {
    unsafe {
        let partial = FlippedView::alloc(m).set_ivars(());
        msg_send![super(partial),initWithFrame:frame]
    }
}
fn text_field(
    m: MainThreadMarker,
    text: &str,
    placeholder: &str,
    frame: NSRect,
) -> Retained<NSTextField> {
    let field = NSTextField::initWithFrame(NSTextField::alloc(m), frame);
    field.setStringValue(&NSString::from_str(text));
    let placeholder_text = NSMutableAttributedString::initWithString(
        NSMutableAttributedString::alloc(),
        &NSString::from_str(placeholder),
    );
    unsafe {
        placeholder_text.addAttribute_value_range(
            NSForegroundColorAttributeName,
            &color(0.53),
            NSRange::new(0, placeholder.encode_utf16().count()),
        );
    }
    field.setPlaceholderAttributedString(Some(&placeholder_text));
    field.setFont(Some(&NSFont::systemFontOfSize(14.)));
    field.setTextColor(Some(&NSColor::whiteColor()));
    field.setBackgroundColor(Some(&color(0.105)));
    field.setBordered(false);
    field.setBezeled(false);
    background(&field, 0.105, 10.);
    field
}

fn style_secure(field: &NSSecureTextField) {
    field.setFont(Some(&NSFont::systemFontOfSize(14.)));
    field.setTextColor(Some(&NSColor::whiteColor()));
    field.setBackgroundColor(Some(&color(0.105)));
    field.setBordered(false);
    field.setBezeled(false);
    background(field, 0.105, 10.);
}
impl Drop for UiState {
    fn drop(&mut self) {
        for url in &self.folders {
            unsafe {
                url.stopAccessingSecurityScopedResource();
            }
        }
    }
}

impl UiState {
    fn t<'a>(&self, en: &'a str, ru: &'a str) -> &'a str {
        if self.controller.settings().language == "ru" {
            ru
        } else {
            en
        }
    }
    fn button(
        &mut self,
        parent: &NSView,
        text: &str,
        frame: NSRect,
        action: Action,
        primary: bool,
    ) -> Retained<NSButton> {
        unsafe {
            let b = NSButton::buttonWithTitle_target_action(
                &NSString::from_str(text),
                Some(&*self.delegate),
                Some(sel!(activate:)),
                self.mtm,
            );
            b.setFrame(frame);
            b.setFont(Some(&NSFont::systemFontOfSize_weight(13., 0.15)));
            b.setBordered(false);
            b.setContentTintColor(Some(&color(if primary { 0.06 } else { 0.91 })));
            background(&b, if primary { 0.96 } else { 0.105 }, 11.);
            let tag = self.next_tag;
            self.next_tag += 1;
            b.setTag(tag);
            self.actions.insert(tag, action);
            if self.rendering_page {
                self.page_tags.push(tag);
            }
            parent.addSubview(&b);
            b
        }
    }
    fn make_chat(&mut self, size: NSSize, island: bool) -> Chat {
        unsafe {
            let container = NSView::initWithFrame(
                NSView::alloc(self.mtm),
                rect(0., 0., size.width, size.height),
            );
            let margin = if island { 18. } else { 30. };
            let header = if island { 52. } else { 126. };
            let composer_height = if island { 46. } else { 56. };
            let scroll = NSScrollView::initWithFrame(
                NSScrollView::alloc(self.mtm),
                rect(
                    margin,
                    composer_height + 35.,
                    size.width - margin * 2.,
                    size.height - header - composer_height - 35.,
                ),
            );
            scroll.setDrawsBackground(false);
            scroll.setHasVerticalScroller(true);
            scroll.setAutohidesScrollers(true);
            scroll.setBorderType(NSBorderType::NoBorder);
            scroll.setAutoresizingMask(
                NSAutoresizingMaskOptions::ViewWidthSizable
                    | NSAutoresizingMaskOptions::ViewHeightSizable,
            );
            let document = flip(self.mtm, rect(0., 0., scroll.frame().size.width, 1.));
            scroll.setDocumentView(Some(&document));
            container.addSubview(&scroll);
            let composer_scroll = NSScrollView::initWithFrame(
                NSScrollView::alloc(self.mtm),
                rect(
                    margin,
                    18.,
                    size.width - margin * 2. - 104.,
                    composer_height,
                ),
            );
            composer_scroll.setDrawsBackground(false);
            composer_scroll.setHasVerticalScroller(true);
            composer_scroll.setAutohidesScrollers(true);
            composer_scroll.setBorderType(NSBorderType::NoBorder);
            composer_scroll.setAutoresizingMask(NSAutoresizingMaskOptions::ViewWidthSizable);
            background(&composer_scroll, 0.105, 14.);
            let partial = ComposerView::alloc(self.mtm).set_ivars(island);
            let composer: Retained<ComposerView> = msg_send![super(partial),initWithFrame:rect(0.,0.,composer_scroll.frame().size.width,composer_height)];
            composer.setFont(Some(&NSFont::systemFontOfSize(14.)));
            composer.setTextColor(Some(&color(0.95)));
            composer.setDrawsBackground(false);
            composer.setRichText(false);
            composer.setTextContainerInset(NSSize::new(11., 11.));
            composer.setHorizontallyResizable(false);
            composer.setVerticallyResizable(true);
            composer.setAutoresizingMask(NSAutoresizingMaskOptions::ViewWidthSizable);
            if let Some(c) = composer.textContainer() {
                c.setWidthTracksTextView(true);
            }
            composer_scroll.setDocumentView(Some(&composer));
            container.addSubview(&composer_scroll);
            let send = self.button(
                &container,
                "↑",
                rect(size.width - margin - 42., 21., 42., composer_height - 6.),
                Action::Send(island),
                true,
            );
            send.setFont(Some(&NSFont::systemFontOfSize_weight(23., 0.2)));
            send.setAutoresizingMask(NSAutoresizingMaskOptions::ViewMinXMargin);
            let mic = self.button(
                &container,
                "◉",
                rect(size.width - margin - 94., 21., 42., composer_height - 6.),
                Action::Mic,
                false,
            );
            mic.setAutoresizingMask(NSAutoresizingMaskOptions::ViewMinXMargin);
            set_symbol(
                &mic,
                "mic.fill",
                self.t("Record a voice command", "Записать голосовую команду"),
            );
            let latest = self.button(
                &container,
                self.t("Latest ↓", "К последнему ↓"),
                rect(size.width / 2. - 56., composer_height + 38., 112., 26.),
                Action::Latest(island),
                false,
            );
            latest.setHidden(true);
            latest.setAutoresizingMask(
                NSAutoresizingMaskOptions::ViewMinXMargin
                    | NSAutoresizingMaskOptions::ViewMaxXMargin,
            );
            Chat {
                container,
                scroll,
                document,
                composer,
                send,
                mic,
                latest,
                rendered: String::new(),
                rows: Vec::new(),
                placeholder: Vec::new(),
                paints: 0,
                created_rows: 0,
                recording_icon: false,
                width: size.width - margin * 2.,
            }
        }
    }
    fn show_initial(&mut self) {
        if !self.controller.settings().setup_completed {
            self.show_main(Page::Setup);
        } else if !self.hotkey_launch {
            self.show_main(Page::Chat);
        }
        self.island.orderFrontRegardless();
    }
    fn show_main(&mut self, page: Page) {
        self.control_task = None;
        self.island.orderFrontRegardless();
        self.render_page(if !self.controller.settings().setup_completed {
            Page::Setup
        } else {
            page
        });
        if self.main.isMiniaturized() {
            self.main.deminiaturize(None)
        }
        self.main.makeKeyAndOrderFront(None);
        let app = NSApplication::sharedApplication(self.mtm);
        #[allow(deprecated)]
        app.activateIgnoringOtherApps(true);
    }
    fn show_error(&mut self, text: &str) {
        self.detail = text.into();
        self.status.setStringValue(&NSString::from_str(text));
        self.status
            .setTextColor(Some(&NSColor::colorWithSRGBRed_green_blue_alpha(
                1., 0.49, 0.4, 1.,
            )));
        self.island_status.setStringValue(&NSString::from_str(text));
    }
    fn send(&mut self, island: bool) -> Result<()> {
        let composer = if island {
            &self.island_chat.composer
        } else {
            &self.main_chat.composer
        };
        let text = composer.string().to_string();
        if text.trim().is_empty() {
            return Ok(());
        }
        composer.setString(&NSString::from_str(""));
        self.streaming.clear();
        self.controller.submit(text);
        self.refresh_chat();
        Ok(())
    }
    fn refresh_chat(&mut self) {
        self.chat_dirty = true;
    }
    fn paint_chat(&mut self) {
        if !self.chat_dirty {
            return;
        }
        self.chat_dirty = false;
        let history = self
            .fixture_history
            .clone()
            .unwrap_or_else(|| self.controller.history());
        let mut messages = history["messages"].as_array().cloned().unwrap_or_default();
        if !self.streaming.is_empty() {
            messages.push(json!({"role":"assistant","text":self.streaming,"streaming":true}));
        }
        let settings = self.controller.settings();
        render_chat(&mut self.main_chat, &messages, &settings, self.mtm);
        render_chat(&mut self.island_chat, &messages, &settings, self.mtm);
    }
    fn render_page(&mut self, page: Page) {
        unsafe {
            self.page = page;
            for tag in self.page_tags.drain(..) {
                self.actions.remove(&tag);
            }
            self.rendering_page = false;
            self.settings = None;
            self.setup_name = None;
            self.setup_language = None;
            self.setup_key = None;
            if let Some(scroll) = self.page_scroll.take() {
                scroll.removeFromSuperview();
            }
            self.main_chat.container.setHidden(page != Page::Chat);
            let title = match page {
                Page::Chat => "Doppiko",
                Page::History => self.t("History", "История"),
                Page::Settings => self.t("Settings", "Настройки"),
                Page::Addons => self.t("Add-ons", "Дополнения"),
                Page::Setup => self.t("Welcome to Doppiko", "Знакомьтесь: Doppiko"),
            };
            self.header.setStringValue(&NSString::from_str(title));
            if page == Page::Chat {
                self.refresh_chat();
                return;
            }
            let frame = self.main_chat.container.frame();
            let scroll = NSScrollView::initWithFrame(
                NSScrollView::alloc(self.mtm),
                rect(106., 30., frame.size.width - 60., frame.size.height - 110.),
            );
            scroll.setAutoresizingMask(
                NSAutoresizingMaskOptions::ViewWidthSizable
                    | NSAutoresizingMaskOptions::ViewHeightSizable,
            );
            scroll.setDrawsBackground(false);
            scroll.setHasVerticalScroller(true);
            scroll.setAutohidesScrollers(true);
            scroll.setBorderType(NSBorderType::NoBorder);
            let doc = flip(self.mtm, rect(0., 0., scroll.frame().size.width, 1100.));
            scroll.setDocumentView(Some(&doc));
            self.content.addSubview(&scroll);
            self.page_scroll = Some(scroll);
            self.rendering_page = true;
            match page {
                Page::History => self.build_history(&doc),
                Page::Settings => self.build_settings(&doc),
                Page::Setup => self.build_setup(&doc),
                Page::Addons => self.build_addons(&doc),
                _ => {}
            }
            self.rendering_page = false;
        }
    }
    fn popup(
        &mut self,
        parent: &NSView,
        items: &[&str],
        selected: usize,
        frame: NSRect,
        action: Option<Action>,
    ) -> Retained<NSPopUpButton> {
        unsafe {
            let p = NSPopUpButton::initWithFrame_pullsDown(
                NSPopUpButton::alloc(self.mtm),
                frame,
                false,
            );
            for item in items {
                p.addItemWithTitle(&NSString::from_str(item));
            }
            p.selectItemAtIndex(selected as isize);
            p.setFont(Some(&NSFont::systemFontOfSize(13.)));
            if let Some(action) = action {
                let tag = self.next_tag;
                self.next_tag += 1;
                self.actions.insert(tag, action);
                if self.rendering_page {
                    self.page_tags.push(tag);
                }
                p.setTag(tag);
                p.setTarget(Some(&*self.delegate));
                p.setAction(Some(sel!(activate:)));
            }
            parent.addSubview(&p);
            p
        }
    }
    fn toggle(&mut self, parent: &NSView, title: &str, value: bool, y: f64) -> Retained<NSButton> {
        unsafe {
            let b = self.button(
                parent,
                title,
                rect(0., y, 560., 29.),
                Action::SaveSettings,
                false,
            );
            b.setButtonType(NSButtonType::Switch);
            b.setState(if value { 1 } else { 0 });
            b.setAlignment(NSTextAlignment::Left);
            b.setBordered(false);
            b
        }
    }
    fn section(&self, doc: &NSView, title: &str, description: &str, y: f64) {
        unsafe {
            doc.addSubview(&label(self.mtm, title, 19., false, rect(0., y, 590., 28.)));
            doc.addSubview(&label(
                self.mtm,
                description,
                12.,
                true,
                rect(0., y + 32., 590., 35.),
            ));
        }
    }
    fn permission_rows(&mut self, doc: &NSView, y: f64) {
        unsafe {
            let permissions = if self.preview {
                json!({"microphone":false,"screen":false,"accessibility":false})
            } else {
                self.controller.permissions()
            };
            for (i, (kind, en, ru)) in [
                ("microphone", "Microphone", "Микрофон"),
                ("screen", "Screen Recording", "Запись экрана"),
                ("accessibility", "Accessibility", "Универсальный доступ"),
            ]
            .iter()
            .enumerate()
            {
                let top = y + i as f64 * 58.;
                doc.addSubview(&label(
                    self.mtm,
                    self.t(en, ru),
                    14.,
                    false,
                    rect(0., top, 270., 24.),
                ));
                let granted = permissions[*kind].as_bool().unwrap_or(false);
                let status = if granted {
                    self.t("Allowed", "Разрешено")
                } else if *kind == "microphone"
                    && !self.preview
                    && [1, 2].contains(&microphone_status())
                {
                    self.t("Denied · open Settings", "Запрещено · откройте Настройки")
                } else {
                    self.t("Permission needed", "Нужно разрешение")
                };
                doc.addSubview(&label(
                    self.mtm,
                    status,
                    11.,
                    true,
                    rect(0., top + 25., 330., 22.),
                ));
                self.button(
                    doc,
                    if granted {
                        self.t("Open Settings", "Настройки")
                    } else {
                        self.t("Allow…", "Разрешить…")
                    },
                    rect(390., top + 4., 145., 29.),
                    if granted {
                        Action::PermissionSettings(kind.to_string())
                    } else {
                        Action::Permission(kind.to_string())
                    },
                    false,
                );
            }
        }
    }
    fn build_settings(&mut self, doc: &NSView) {
        unsafe {
            let s = self.controller.settings();
            self.section(
                doc,
                self.t("Make it yours", "Настройте под себя"),
                self.t(
                    "Language, voice and the way you call Doppiko.",
                    "Язык, голос и удобный способ вызвать Doppiko.",
                ),
                0.,
            );
            doc.addSubview(&label(
                self.mtm,
                self.t("Your name", "Ваше имя"),
                12.,
                true,
                rect(0., 77., 240., 20.),
            ));
            let name = text_field(
                self.mtm,
                &s.display_name,
                self.t("Optional", "Необязательно"),
                rect(0., 101., 535., 34.),
            );
            doc.addSubview(&name);
            doc.addSubview(&label(
                self.mtm,
                self.t("Language", "Язык"),
                12.,
                true,
                rect(0., 157., 240., 20.),
            ));
            let language = self.popup(
                doc,
                &["English", "Русский"],
                usize::from(s.language == "ru"),
                rect(0., 182., 245., 30.),
                Some(Action::SaveSettings),
            );
            doc.addSubview(&label(
                self.mtm,
                self.t("Motion", "Движение"),
                12.,
                true,
                rect(280., 157., 240., 20.),
            ));
            let motion = self.popup(
                doc,
                &[
                    self.t("Calm", "Спокойно"),
                    self.t("Balanced", "Мягко"),
                    self.t("Fluid", "Плавно"),
                ],
                ["minimal", "balanced", "expressive"]
                    .iter()
                    .position(|v| *v == s.motion)
                    .unwrap_or(1),
                rect(280., 182., 255., 30.),
                Some(Action::SaveSettings),
            );
            doc.addSubview(&label(
                self.mtm,
                self.t("Voice", "Голос"),
                12.,
                true,
                rect(0., 235., 240., 20.),
            ));
            let voices = voice_names();
            let voice = self.popup(
                doc,
                &voices,
                voices
                    .iter()
                    .position(|v| v.eq_ignore_ascii_case(&s.voice))
                    .unwrap_or(3),
                rect(0., 260., 245., 30.),
                Some(Action::SaveSettings),
            );
            self.button(
                doc,
                self.t("Listen", "Послушать"),
                rect(280., 260., 128., 30.),
                Action::Preview,
                false,
            );
            doc.addSubview(&label(
                self.mtm,
                self.t("Hold to talk", "Удерживайте, чтобы говорить"),
                12.,
                true,
                rect(0., 313., 255., 20.),
            ));
            let chord = self.popup(
                doc,
                &[
                    "⌃ Control + ⌥ Option",
                    "⌃ Control + ⇧ Shift",
                    "⌥ Option + ⇧ Shift",
                ],
                ["controlOption", "controlShift", "optionShift"]
                    .iter()
                    .position(|v| *v == s.activation_chord)
                    .unwrap_or(0),
                rect(0., 338., 245., 30.),
                Some(Action::SaveSettings),
            );
            doc.addSubview(&label(
                self.mtm,
                self.t("Assistant model", "Модель помощника"),
                12.,
                true,
                rect(280., 313., 240., 20.),
            ));
            let model = self.popup(
                doc,
                &["GPT-5 nano", "GPT-6 Luna"],
                usize::from(s.assistant_model == "gpt-6-luna"),
                rect(280., 338., 255., 30.),
                Some(Action::SaveSettings),
            );
            self.section(
                doc,
                self.t("OpenAI connection", "Подключение OpenAI"),
                self.t(
                    "Your key stays in the macOS Keychain.",
                    "Ключ хранится в системной Связке ключей macOS.",
                ),
                400.,
            );
            doc.addSubview(&label(
                self.mtm,
                if self.key_configured {
                    self.t("API key is configured", "API key настроен")
                } else {
                    self.t("Add your API key", "Добавьте API key")
                },
                12.,
                true,
                rect(0., 473., 535., 22.),
            ));
            let key = NSSecureTextField::initWithFrame(
                NSSecureTextField::alloc(self.mtm),
                rect(0., 504., 370., 34.),
            );
            style_secure(&key);
            key.setPlaceholderString(Some(&NSString::from_str("sk-…")));
            doc.addSubview(&key);
            self.button(
                doc,
                self.t("Save key", "Сохранить ключ"),
                rect(390., 504., 145., 34.),
                Action::SaveKey,
                true,
            );
            if self.key_configured {
                self.button(
                    doc,
                    self.t("Remove key…", "Удалить ключ…"),
                    rect(390., 549., 145., 27.),
                    Action::DeleteKey,
                    false,
                );
            }
            self.section(
                doc,
                self.t("Your assistant", "Ваш помощник"),
                self.t(
                    "Wake-word detection runs locally. Requests use OpenAI.",
                    "Определение имени работает на Mac. Запросы обрабатывает OpenAI.",
                ),
                607.,
            );
            let wake = self.toggle(
                doc,
                self.t("Respond when I say Doppiko", "Откликаться на имя Doppiko"),
                s.wake_enabled,
                678.,
            );
            let sound = self.toggle(
                doc,
                self.t("Read answers aloud", "Озвучивать ответы"),
                s.sound_enabled,
                713.,
            );
            let screen = self.toggle(
                doc,
                self.t(
                    "Use the current screen when needed",
                    "Использовать экран, когда это нужно",
                ),
                s.screen_enabled,
                748.,
            );
            let computer = self.toggle(
                doc,
                self.t(
                    "Allow requested computer actions",
                    "Выполнять действия на компьютере по запросу",
                ),
                s.computer_enabled,
                783.,
            );
            let web = self.toggle(
                doc,
                self.t(
                    "Search the web for current information",
                    "Искать актуальную информацию в интернете",
                ),
                s.web_search_enabled,
                818.,
            );
            self.section(
                doc,
                self.t("Mac access", "Доступ к Mac"),
                self.t(
                    "Each permission can be changed in macOS Settings.",
                    "Каждое разрешение можно изменить в Настройках macOS.",
                ),
                889.,
            );
            self.permission_rows(doc, 964.);
            self.button(
                doc,
                self.t("Grant folder access…", "Доступ к папке…"),
                rect(0., 1150., 240., 32.),
                Action::FolderAccess,
                false,
            );
            self.section(
                doc,
                self.t("Spending guard", "Контроль расходов"),
                self.t(
                    "Local estimate; your actual API billing is shown by OpenAI.",
                    "Локальная оценка. Фактические списания указаны в OpenAI.",
                ),
                1224.,
            );
            let budget_value = self.controller.budget();
            let spent = budget_value["spent"].as_f64().unwrap_or(0.);
            doc.addSubview(&label(
                self.mtm,
                &format!(
                    "{} ${spent:.2}",
                    self.t("Estimated spent:", "Оценка расходов:")
                ),
                13.,
                true,
                rect(0., 1297., 360., 25.),
            ));
            let budget = text_field(
                self.mtm,
                &format!("{:.2}", s.total_limit_usd),
                "USD",
                rect(390., 1293., 145., 32.),
            );
            doc.addSubview(&budget);
            doc.addSubview(&label(
                self.mtm,
                self.t("Overall limit · $0–$10", "Общий лимит · $0–$10"),
                11.,
                true,
                rect(390., 1332., 160., 21.),
            ));
            self.button(
                doc,
                self.t("Save preferences", "Сохранить настройки"),
                rect(0., 1386., 240., 37.),
                Action::SaveSettings,
                true,
            );
            doc.setFrameSize(NSSize::new(doc.frame().size.width, 1465.));
            self.settings = Some(SettingsForm {
                name,
                language,
                motion,
                voice,
                chord,
                model,
                budget,
                wake,
                sound,
                screen,
                computer,
                web,
                key,
            });
        }
    }
    fn save_preferences(&mut self) -> Result<()> {
        let Some(form) = self.settings.as_ref() else {
            return Ok(());
        };
        let mut s = self.controller.settings();
        let old_language = s.language.clone();
        s.display_name = form.name.stringValue().to_string();
        s.language = if form.language.indexOfSelectedItem() == 1 {
            "ru"
        } else {
            "en"
        }
        .into();
        s.motion = ["minimal", "balanced", "expressive"]
            [form.motion.indexOfSelectedItem().clamp(0, 2) as usize]
            .into();
        s.activation_chord = ["controlOption", "controlShift", "optionShift"]
            [form.chord.indexOfSelectedItem().clamp(0, 2) as usize]
            .into();
        s.voice =
            voice_names()[form.voice.indexOfSelectedItem().clamp(0, 12) as usize].to_lowercase();
        s.assistant_model = if form.model.indexOfSelectedItem() == 1 {
            "gpt-6-luna"
        } else {
            "gpt-5-nano"
        }
        .into();
        let limit = form
            .budget
            .stringValue()
            .to_string()
            .replace(',', ".")
            .parse::<f64>()
            .map_err(|_| anyhow!("Enter a valid spending limit between$0 and$10"))?;
        ensure!(
            limit.is_finite() && (0.0..=10.).contains(&limit),
            "Spending limit must be between$0 and$10"
        );
        s.total_limit_usd = limit;
        s.wake_enabled = form.wake.state() == 1;
        s.sound_enabled = form.sound.state() == 1;
        s.screen_enabled = form.screen.state() == 1;
        s.computer_enabled = form.computer.state() == 1;
        s.web_search_enabled = form.web.state() == 1;
        self.controller.save_settings(s)?;
        self.status.setStringValue(&NSString::from_str(
            self.t("Preferences saved", "Настройки сохранены"),
        ));
        if old_language != self.controller.settings().language {
            self.render_page(Page::Settings);
        }
        Ok(())
    }
    fn build_history(&mut self, doc: &NSView) {
        unsafe {
            self.section(
                doc,
                self.t("Pick up where you left off", "Продолжайте с нужного места"),
                self.t(
                    "Each conversation keeps its own messages and exact edit history.",
                    "В каждом разговоре — свои сообщения и точная история правок.",
                ),
                0.,
            );
            self.button(
                doc,
                self.t("New conversation", "Новый разговор"),
                rect(0., 78., 220., 35.),
                Action::NewChat,
                true,
            );
            let mut y = 140.;
            for session in self
                .fixture_history
                .clone()
                .unwrap_or_else(|| self.controller.history())["sessions"]
                .as_array()
                .into_iter()
                .flatten()
            {
                let id = session["id"].as_str().unwrap_or("");
                let title = session["title"].as_str().unwrap_or("Conversation");
                self.button(
                    doc,
                    title,
                    rect(0., y, 440., 43.),
                    Action::Select(id.into()),
                    false,
                );
                let del = self.button(
                    doc,
                    "×",
                    rect(462., y + 6., 32., 31.),
                    Action::Delete(id.into()),
                    false,
                );
                del.setToolTip(Some(&NSString::from_str(
                    self.t("Delete conversation", "Удалить разговор"),
                )));
                y += 60.;
            }
            let tasks = self.controller.pending_tasks();
            if tasks.as_array().is_some_and(|a| !a.is_empty()) {
                y += 25.;
                self.section(
                    doc,
                    self.t("Unfinished tasks", "Незавершённые задачи"),
                    self.t(
                        "Review the saved objective before continuing.",
                        "Перед продолжением проверьте сохранённую цель.",
                    ),
                    y,
                );
                y += 80.;
                for task in tasks.as_array().into_iter().flatten() {
                    if let Some(id) = task["id"].as_str().or_else(|| task["task_id"].as_str()) {
                        let objective = task["objective"].as_str().unwrap_or("Continue task");
                        self.button(
                            doc,
                            objective,
                            rect(0., y, 530., 42.),
                            Action::Resume(id.into()),
                            false,
                        );
                        y += 58.;
                    }
                }
            }
            doc.setFrameSize(NSSize::new(doc.frame().size.width, y.max(400.)));
        }
    }
    fn build_setup(&mut self, doc: &NSView) {
        unsafe {
            let steps = [
                self.t("Make it yours", "Знакомство"),
                self.t("Connect OpenAI", "Подключение OpenAI"),
                self.t("Voice and shortcut", "Голос и сочетание"),
                self.t("Mac permissions", "Разрешения Mac"),
            ];
            let step = self.setup_step.min(3);
            doc.addSubview(&label(
                self.mtm,
                &format!("{}  {} / 4", self.t("SETUP", "НАСТРОЙКА"), step + 1),
                10.,
                true,
                rect(0., 0., 520., 25.),
            ));
            self.section(doc,steps[step],match step{0=>self.t("A practical helper, a short voice gesture away.","Практичный помощник — достаточно короткого голосового жеста."),1=>self.t("Use your existing API key. It stays in Keychain.","Используйте свой API key. Он останется в Связке ключей."),2=>self.t("Hold the shortcut, speak and point. Release to send.","Удерживайте сочетание, говорите и показывайте. Отпустите, чтобы отправить."),_=>self.t("Allow only what you want Doppiko to use.","Разрешите только тот доступ, который нужен Doppiko.")},44.);
            let settings = self.controller.settings();
            match step {
                0 => {
                    let language = self.popup(
                        doc,
                        &["English", "Русский"],
                        usize::from(settings.language == "ru"),
                        rect(0., 145., 300., 33.),
                        None,
                    );
                    let name = text_field(
                        self.mtm,
                        &settings.display_name,
                        self.t("Your name (optional)", "Ваше имя (необязательно)"),
                        rect(0., 204., 440., 37.),
                    );
                    doc.addSubview(&name);
                    self.setup_language = Some(language);
                    self.setup_name = Some(name);
                }
                1 => {
                    doc.addSubview(&label(
                        self.mtm,
                        if self.key_configured {
                            self.t("✓ API key is configured", "✓ API key настроен")
                        } else {
                            self.t("Paste your OpenAI API key", "Вставьте OpenAI API key")
                        },
                        14.,
                        false,
                        rect(0., 145., 535., 28.),
                    ));
                    let key = NSSecureTextField::initWithFrame(
                        NSSecureTextField::alloc(self.mtm),
                        rect(0., 193., 370., 37.),
                    );
                    style_secure(&key);
                    key.setPlaceholderString(Some(&NSString::from_str("sk-…")));
                    doc.addSubview(&key);
                    self.setup_key = Some(key);
                    self.button(
                        doc,
                        self.t("Save key", "Сохранить ключ"),
                        rect(390., 193., 145., 37.),
                        Action::SaveKey,
                        true,
                    );
                }
                2 => {
                    let voice = self.popup(
                        doc,
                        &voice_names(),
                        voice_names()
                            .iter()
                            .position(|v| v.eq_ignore_ascii_case(&settings.voice))
                            .unwrap_or(3),
                        rect(0., 145., 300., 33.),
                        None,
                    );
                    voice.setIdentifier(Some(&NSString::from_str("setup_voice")));
                    self.button(
                        doc,
                        self.t("Listen to voice", "Послушать голос"),
                        rect(330., 145., 180., 33.),
                        Action::Preview,
                        false,
                    );
                    self.popup(
                        doc,
                        &[
                            "⌃ Control + ⌥ Option",
                            "⌃ Control + ⇧ Shift",
                            "⌥ Option + ⇧ Shift",
                        ],
                        ["controlOption", "controlShift", "optionShift"]
                            .iter()
                            .position(|v| *v == settings.activation_chord)
                            .unwrap_or(0),
                        rect(0., 210., 440., 33.),
                        None,
                    )
                    .setIdentifier(Some(&NSString::from_str("setup_chord")));
                    self.popup(
                        doc,
                        &[
                            self.t("Calm motion", "Спокойное движение"),
                            self.t("Balanced motion", "Мягкое движение"),
                            self.t("Fluid motion", "Плавное движение"),
                        ],
                        ["minimal", "balanced", "expressive"]
                            .iter()
                            .position(|v| *v == settings.motion)
                            .unwrap_or(1),
                        rect(0., 275., 440., 33.),
                        None,
                    )
                    .setIdentifier(Some(&NSString::from_str("setup_motion")));
                }
                _ => {
                    self.permission_rows(doc, 145.);
                    doc.addSubview(&label(self.mtm,self.t("Microphone is needed for voice. Screen and Accessibility enable screen context and computer actions.","Микрофон нужен для голоса. Запись экрана и Универсальный доступ — для контекста экрана и действий."),12.,true,rect(0.,345.,535.,54.)));
                }
            }
            if step > 0 {
                self.button(
                    doc,
                    self.t("Back", "Назад"),
                    rect(0., 430., 105., 37.),
                    Action::SetupBack,
                    false,
                );
            }
            self.button(
                doc,
                if step == 3 {
                    self.t("Start Doppiko", "Начать")
                } else {
                    self.t("Continue", "Продолжить")
                },
                rect(355., 430., 180., 37.),
                Action::SetupNext,
                true,
            );
            doc.setFrameSize(NSSize::new(doc.frame().size.width, 520.));
        }
    }
    fn build_addons(&mut self, doc: &NSView) {
        unsafe {
            self.section(
                doc,
                self.t("Optional tools", "Дополнительные возможности"),
                self.t(
                    "Separate installs for specific tasks.",
                    "Отдельная установка для отдельных задач.",
                ),
                0.,
            );
            let state = self.controller.addon_state();
            let installed = state["installed"].as_bool().unwrap_or(false);
            let running = state["running"].as_bool().unwrap_or(false);
            doc.addSubview(&label(
                self.mtm,
                "Komek.AI",
                25.,
                false,
                rect(0., 100., 530., 40.),
            ));
            doc.addSubview(&label(
                self.mtm,
                self.t("Head control", "Управление головой"),
                14.,
                true,
                rect(0., 146., 530., 27.),
            ));
            doc.addSubview(&label(self.mtm,self.t("Move the cursor with your head. Face and landmarks are processed locally; camera and control start in Komek's own window.","Управляйте курсором головой. Лицо и точки обрабатываются на Mac. Камера и управление включаются в окне Komek."),13.,true,rect(0.,197.,530.,75.)));
            doc.addSubview(&label(
                self.mtm,
                if running {
                    self.t("Running", "Открыт")
                } else if installed {
                    self.t("Installed", "Установлен")
                } else {
                    self.t("Not installed", "Не установлен")
                },
                12.,
                true,
                rect(0., 292., 530., 25.),
            ));
            if installed {
                self.button(
                    doc,
                    self.t("Open Komek", "Открыть Komek"),
                    rect(0., 343., 170., 36.),
                    Action::Addon("open".into()),
                    true,
                );
                if running {
                    self.button(
                        doc,
                        self.t("Stop", "Остановить"),
                        rect(190., 343., 135., 36.),
                        Action::Addon("stop".into()),
                        false,
                    );
                }
                self.button(
                    doc,
                    self.t("Update package…", "Обновить пакет…"),
                    rect(0., 404., 210., 32.),
                    Action::Addon("install".into()),
                    false,
                );
                self.button(
                    doc,
                    self.t("Show in Finder", "Показать в Finder"),
                    rect(230., 404., 210., 32.),
                    Action::Addon("reveal".into()),
                    false,
                );
                self.button(
                    doc,
                    self.t("Remove…", "Удалить…"),
                    rect(0., 459., 150., 30.),
                    Action::Addon("remove".into()),
                    false,
                );
            } else {
                self.button(
                    doc,
                    self.t("Download", "Скачать"),
                    rect(0., 343., 170., 36.),
                    Action::Addon("download".into()),
                    true,
                );
                self.button(
                    doc,
                    self.t("Install package…", "Установить пакет…"),
                    rect(190., 343., 210., 36.),
                    Action::Addon("install".into()),
                    false,
                );
            }
            if let Some(status) = state["status"].as_str().or_else(|| state["error"].as_str()) {
                doc.addSubview(&label(
                    self.mtm,
                    status,
                    12.,
                    true,
                    rect(0., 525., 535., 75.),
                ));
            }
            doc.setFrameSize(NSSize::new(doc.frame().size.width, 640.));
        }
    }
    fn perform(&mut self, action: Action) -> Result<()> {
        unsafe {
            match action {
                Action::Page(page) => self.show_main(page),
                Action::NewChat => {
                    self.controller.stop();
                    self.controller.new_conversation()?;
                    self.streaming.clear();
                    self.show_main(Page::Chat);
                }
                Action::Select(id) => {
                    self.controller.select_conversation(&id)?;
                    self.streaming.clear();
                    self.show_main(Page::Chat);
                }
                Action::Delete(id) => {
                    if self.ask_local(
                        self.t("Delete this conversation?", "Удалить этот разговор?"),
                        self.t(
                            "Its saved messages will be removed.",
                            "Сохранённые сообщения этого разговора будут удалены.",
                        ),
                    ) {
                        self.controller.delete_conversation(&id)?;
                        self.render_page(Page::History);
                    }
                }
                Action::Resume(id) => {
                    self.controller.resume_task(&id);
                    self.show_main(Page::Chat);
                }
                Action::Send(island) => {
                    if self.controller.is_busy() {
                        self.controller.stop();
                    } else {
                        self.send(island)?;
                    }
                }
                Action::Mic => {
                    if self.controller.audio.is_recording() {
                        self.controller.stop_recording();
                    } else if self.controller.is_recording() {
                        self.controller.stop();
                    } else {
                        self.controller.start_recording();
                    }
                }
                Action::Latest(island) => scroll_latest(if island {
                    &self.island_chat
                } else {
                    &self.main_chat
                }),
                Action::SaveSettings => self.save_preferences()?,
                Action::SaveKey => {
                    let draft = self
                        .settings
                        .as_ref()
                        .map(|f| f.key.stringValue())
                        .or_else(|| self.setup_key.as_ref().map(|k| k.stringValue()))
                        .ok_or_else(|| anyhow!("No API key field"))?;
                    crate::credentials::save(&draft.to_string())?;
                    if let Some(f) = self.settings.as_ref() {
                        f.key.setStringValue(&NSString::from_str(""));
                    }
                    if let Some(f) = self.setup_key.as_ref() {
                        f.setStringValue(&NSString::from_str(""));
                    }
                    self.key_configured = true;
                    self.render_page(self.page);
                }
                Action::DeleteKey => {
                    if self.ask_local(
                        self.t("Remove the OpenAI API key?", "Удалить OpenAI API key?"),
                        self.t(
                            "Doppiko will need a key before sending another request.",
                            "Для следующего запроса Doppiko потребуется ключ.",
                        ),
                    ) {
                        self.controller.stop();
                        crate::credentials::delete()?;
                        self.key_configured = false;
                        self.render_page(self.page);
                    }
                }
                Action::Preview => {
                    self.save_setup_voice()?;
                    self.controller.preview_voice();
                }
                Action::Permission(kind) => {
                    if kind == "microphone" && [1, 2].contains(&microphone_status()) {
                        self.controller.open_permission_settings(&kind);
                    } else {
                        self.controller.request_permission(&kind);
                    }
                }
                Action::PermissionSettings(kind) => self.controller.open_permission_settings(&kind),
                Action::SetupBack => {
                    self.setup_step = self.setup_step.saturating_sub(1);
                    self.render_page(Page::Setup);
                }
                Action::SetupNext => {
                    let mut s = self.controller.settings();
                    if self.setup_step == 0 {
                        if let Some(n) = self.setup_name.as_ref() {
                            s.display_name = n.stringValue().to_string();
                        }
                        if let Some(l) = self.setup_language.as_ref() {
                            s.language = if l.indexOfSelectedItem() == 1 {
                                "ru"
                            } else {
                                "en"
                            }
                            .into();
                        }
                        self.controller.save_settings(s)?;
                    }
                    if self.setup_step == 1 {
                        ensure!(
                            self.key_configured,
                            "Save your OpenAI API key before continuing"
                        );
                    }
                    if self.setup_step == 2 {
                        self.save_setup_voice()?;
                    }
                    if self.setup_step >= 3 {
                        let mut s = self.controller.settings();
                        s.setup_completed = true;
                        self.controller.save_settings(s)?;
                        self.show_main(Page::Chat);
                    } else {
                        self.setup_step += 1;
                        self.render_page(Page::Setup);
                    }
                }
                Action::FolderAccess => {
                    let panel = NSOpenPanel::openPanel(self.mtm);
                    panel.setCanChooseFiles(false);
                    panel.setCanChooseDirectories(true);
                    panel.setAllowsMultipleSelection(false);
                    panel.setMessage(Some(&NSString::from_str(self.t("Choose the Desktop, Documents or Downloads folder to grant Doppiko access.","Выберите Рабочий стол, Документы или Загрузки, чтобы предоставить Doppiko доступ."))));
                    if panel.runModal() == 1 {
                        if let Some(url) = panel.URL() {
                            let _ = url.startAccessingSecurityScopedResource();
                            self.folders.push(url);
                            self.status.setStringValue(&NSString::from_str(
                                self.t("Folder access granted", "Доступ к папке предоставлен"),
                            ));
                        }
                    }
                }
                Action::Addon(action) => {
                    let path = if action == "install" {
                        let panel = NSOpenPanel::openPanel(self.mtm);
                        panel.setCanChooseFiles(true);
                        panel.setCanChooseDirectories(false);
                        panel.setAllowsMultipleSelection(false);
                        if panel.runModal() != 1 {
                            return Ok(());
                        }
                        Some(PathBuf::from(
                            panel
                                .URL()
                                .and_then(|u| u.path())
                                .ok_or_else(|| anyhow!("No package selected"))?
                                .to_string(),
                        ))
                    } else {
                        None
                    };
                    if action != "remove"
                        || self.ask_local(
                            self.t("Remove Komek.AI?", "Удалить Komek.AI?"),
                            self.t(
                                "The separate add-on will move to Trash.",
                                "Отдельное дополнение будет перемещено в Корзину.",
                            ),
                        )
                    {
                        self.controller.addon_action(&action, path);
                    }
                }
            }
            Ok(())
        }
    }
    fn save_setup_voice(&mut self) -> Result<()> {
        if self.page != Page::Setup || self.setup_step != 2 {
            return Ok(());
        }
        let mut s = self.controller.settings();
        if let Some(scroll) = self.page_scroll.as_ref() {
            if let Some(doc) = scroll.documentView() {
                for view in doc.subviews().to_vec() {
                    if let Some(popup) = view.downcast_ref::<NSPopUpButton>() {
                        let id = popup
                            .identifier()
                            .map(|s| s.to_string())
                            .unwrap_or_default();
                        let index = popup.indexOfSelectedItem().max(0) as usize;
                        match id.as_str() {
                            "setup_voice" => s.voice = voice_names()[index.min(12)].to_lowercase(),
                            "setup_chord" => {
                                s.activation_chord =
                                    ["controlOption", "controlShift", "optionShift"][index.min(2)]
                                        .into()
                            }
                            "setup_motion" => {
                                s.motion =
                                    ["minimal", "balanced", "expressive"][index.min(2)].into()
                            }
                            _ => {}
                        }
                    }
                }
            }
        }
        self.controller.save_settings(s)
    }
    fn ask_local(&self, title: &str, detail: &str) -> bool {
        let alert = NSAlert::new(self.mtm);
        alert.setMessageText(&NSString::from_str(title));
        alert.setInformativeText(&NSString::from_str(detail));
        alert.addButtonWithTitle(&NSString::from_str(self.t("Continue", "Продолжить")));
        alert.addButtonWithTitle(&NSString::from_str(self.t("Cancel", "Отмена")));
        alert.runModal() == 1000
    }
    fn tick(&mut self) {
        objc2::rc::autoreleasepool(|_| self.tick_frame());
    }
    fn drain_messages(&mut self) -> usize {
        let started = Instant::now();
        let mut consumed = 0;
        while consumed < 256 && started.elapsed() < Duration::from_millis(6) {
            let Ok(message) = self.rx.try_recv() else {
                break;
            };
            self.message(message);
            consumed += 1;
        }
        consumed
    }
    fn tick_frame(&mut self) {
        unsafe {
            crate::platform::tick_ui();
            self.drain_messages();
            if let Some(pending) = self.pending.as_ref() {
                if pending.cancel.is_cancelled() {
                    NSApplication::sharedApplication(self.mtm)
                        .endSheet_returnCode(&pending.alert.window(), 1001);
                }
            }
            if self
                .pending
                .as_ref()
                .is_some_and(|p| p.reply.lock().unwrap_or_else(|v| v.into_inner()).is_none())
            {
                self.pending = None;
            }
            if let Some(app) = NSWorkspace::sharedWorkspace().frontmostApplication() {
                if app.processIdentifier() != std::process::id() as i32 && !app.isTerminated() {
                    self.last_external_pid = Some(app.processIdentifier());
                }
            }
            if self.control_task.is_some()
                && !self.controller.is_busy()
                && !self.controller.is_recording()
            {
                self.control_task = None;
                self.expanded = false;
                self.tween = None;
                self.progress = 0.;
                self.island_chat.container.setHidden(true);
                self.surface.ivars().progress.set(0.);
                self.island.orderFrontRegardless();
            }
            let settings = self.controller.settings();
            let flags = crate::platform::physical_modifiers();
            let selected = match settings.activation_chord.as_str() {
                "controlShift" => (1 << 18) | (1 << 17),
                "optionShift" => (1 << 19) | (1 << 17),
                _ => (1 << 18) | (1 << 19),
            };
            if self.last_chord != settings.activation_chord {
                if self.ptt_started {
                    self.controller.stop_recording();
                    self.ptt_started = false;
                }
                self.chord_held = false;
                self.wait_release = flags & ((1 << 17) | (1 << 18) | (1 << 19) | (1 << 20)) != 0;
                self.last_chord = settings.activation_chord.clone();
            }
            let locked = crate::platform::session_locked();
            if locked {
                if self.ptt_started {
                    self.controller.stop_recording();
                    self.ptt_started = false;
                }
                self.chord_held = false;
                self.wait_release = true;
            }
            let held = flags & selected == selected && !locked;
            if self.wait_release {
                if flags & ((1 << 17) | (1 << 18) | (1 << 19) | (1 << 20)) == 0 {
                    self.wait_release = false;
                }
            } else if held && !self.chord_held {
                self.chord_held = true;
                if !settings.setup_completed {
                    self.show_main(Page::Setup);
                } else if self.pending.is_none() {
                    self.set_island_expanded(false);
                    self.ptt_started = true;
                    self.controller.start_recording();
                }
            } else if !held && self.chord_held {
                self.chord_held = false;
                if self.ptt_started {
                    self.ptt_started = false;
                    self.controller.stop_recording();
                }
            }
            self.controller.sample_gesture();
            if self.last_wake.elapsed() >= Duration::from_millis(500) {
                self.last_wake = Instant::now();
                self.controller.tick_wake();
            }
            let busy = self.controller.is_busy();
            let recording = self.controller.is_recording();
            let speaking = self.controller.is_speaking();
            let active = busy || recording || speaking;
            if self.was_active && !active {
                self.feedback_expiry = Some(Instant::now() + Duration::from_secs(12));
            }
            if active {
                self.feedback_expiry = None;
            }
            self.was_active = active;
            if self.feedback_expiry.is_some_and(|d| Instant::now() >= d) {
                let _ = crate::platform::handle_ui("platform_overlay", &json!({"action":"clear"}));
                self.feedback_expiry = None;
            }
            let caption = if recording {
                self.t("Listening", "Слушаю")
            } else if speaking {
                self.t("Speaking", "Отвечаю")
            } else if busy {
                if self.mode == "transcribing" {
                    self.t("Transcribing", "Распознаю")
                } else {
                    self.t("Working", "Выполняю")
                }
            } else {
                "Doppiko"
            };
            *self.surface.ivars().caption.borrow_mut() = caption.into();
            self.surface.ivars().level.set(if recording {
                self.controller.mic_level().max(self.wake_level)
            } else {
                0.
            });
            self.surface.setNeedsDisplay(true);
            self.island_status
                .setStringValue(&NSString::from_str(if self.transcript.is_empty() {
                    caption
                } else {
                    &self.transcript
                }));
            let mic_description = self
                .t(
                    if recording {
                        "Stop recording"
                    } else {
                        "Record a voice command"
                    },
                    if recording {
                        "Остановить запись"
                    } else {
                        "Записать голосовую команду"
                    },
                )
                .to_string();
            for chat in [&mut self.main_chat, &mut self.island_chat] {
                chat.send
                    .setTitle(&NSString::from_str(if busy { "■" } else { "↑" }));
                if recording != chat.recording_icon {
                    set_symbol(
                        &chat.mic,
                        if recording { "stop.fill" } else { "mic.fill" },
                        &mic_description,
                    );
                    chat.recording_icon = recording;
                }
                let b = chat.scroll.contentView().bounds();
                let latest = chat.document.frame().size.height - b.origin.y - b.size.height <= 44.;
                chat.latest.setHidden(latest);
            }
            if self.capture_depth == 0 && self.control_task.is_none() {
                let point = NSEvent::mouseLocation();
                let screen_frame = self.screen.frame();
                let anchor = activation_rect(
                    screen_frame,
                    self.screen.safeAreaInsets().top,
                    NSStatusBar::systemStatusBar().thickness(),
                );
                let inside =
                    contains_point(self.island.frame(), point) || contains_point(anchor, point);
                if inside {
                    self.leave_since = None;
                    if !self.expanded && settings.setup_completed {
                        self.set_island_expanded(true);
                    }
                } else if self.expanded
                    && NSEvent::pressedMouseButtons() == 0
                    && self.pending.is_none()
                {
                    let since = self.leave_since.get_or_insert_with(Instant::now);
                    if since.elapsed() > Duration::from_millis(140)
                        && !NSTextInputClient::hasMarkedText(&**self.island_chat.composer)
                    {
                        self.set_island_expanded(false);
                    }
                }
                if !self.expanded && self.tween.is_none() {
                    for screen in NSScreen::screens(self.mtm).to_vec() {
                        if contains_point(
                            activation_rect(
                                screen.frame(),
                                screen.safeAreaInsets().top,
                                NSStatusBar::systemStatusBar().thickness(),
                            ),
                            point,
                        ) && screen.frame() != self.screen.frame()
                        {
                            self.screen = screen;
                            break;
                        }
                    }
                }
                if let Some(tween) = self.tween.as_ref() {
                    let t = (tween.start.elapsed().as_secs_f64() / 0.26).min(1.);
                    let eased = t * t * (3. - 2. * t);
                    let frame = interpolate(tween.from, tween.to, eased);
                    self.progress =
                        tween.from_progress + (tween.to_progress - tween.from_progress) * eased;
                    self.island.setFrame_display(frame, true);
                    self.surface.ivars().progress.set(self.progress);
                    self.surface.setNeedsDisplay(true);
                    self.island_chat.container.setFrameOrigin(NSPoint::new(
                        (frame.size.width - 440.) / 2.,
                        frame.size.height - 350.,
                    ));
                    self.island_chat
                        .container
                        .setAlphaValue(((self.progress - 0.5) / 0.5).clamp(0., 1.));
                    self.island_chat.container.setHidden(self.progress < 0.85);
                    if t >= 1. {
                        self.tween = None;
                    }
                } else {
                    let target = island_frame(
                        self.screen.frame(),
                        self.screen.visibleFrame(),
                        self.screen.safeAreaInsets().top,
                        NSStatusBar::systemStatusBar().thickness(),
                        self.expanded,
                        active,
                    );
                    if target != self.island.frame() {
                        self.animate_island(target, if self.expanded { 1. } else { 0. });
                    }
                }
            }
            let current = self.main_chat.scroll.contentSize();
            if current != self.last_resize {
                self.last_resize = current;
                self.refresh_chat();
            }
            self.paint_chat();
        }
    }
    fn set_island_expanded(&mut self, expanded: bool) {
        if self.expanded == expanded {
            return;
        }
        self.expanded = expanded;
        self.leave_since = None;
        let active = self.controller.is_busy()
            || self.controller.is_recording()
            || self.controller.is_speaking();
        let target = island_frame(
            self.screen.frame(),
            self.screen.visibleFrame(),
            self.screen.safeAreaInsets().top,
            NSStatusBar::systemStatusBar().thickness(),
            expanded,
            active,
        );
        self.animate_island(target, if expanded { 1. } else { 0. });
        if expanded {
            self.refresh_chat();
        }
    }
    fn animate_island(&mut self, target: NSRect, to_progress: f64) {
        let reduced = self.controller.settings().motion == "minimal"
            || NSWorkspace::sharedWorkspace().accessibilityDisplayShouldReduceMotion();
        if reduced {
            self.island.setFrame_display(target, true);
            self.progress = to_progress;
            self.surface.ivars().progress.set(to_progress);
            self.island_chat.container.setHidden(to_progress < 0.85);
            self.island_chat.container.setAlphaValue(to_progress);
            self.island_chat.container.setFrameOrigin(NSPoint::new(
                (target.size.width - 440.) / 2.,
                target.size.height - 350.,
            ));
            self.tween = None;
        } else {
            self.tween = Some(Tween {
                from: self.island.frame(),
                to: target,
                start: Instant::now(),
                from_progress: self.progress,
                to_progress,
            });
        }
    }
    fn snapshot_views(&mut self, directory: &std::path::Path) -> Result<()> {
        self.paint_chat();
        crate::storage::private_directory(directory)?;
        let mut records = vec![snapshot_view(&self.content, directory, "chat-empty.png")?];
        let messages = json!([
            {"role":"user","text":"Help me make a clear plan for tomorrow."},
            {"role":"assistant","text":"Start with the one thing that matters most. Keep a quiet hour for it, then leave space for the rest.\n\n• 09:00 — focused work\n• 10:30 — messages and small tasks\n• 13:00 — a walk and a fresh start\n\nYou can adjust the plan as the day unfolds.","citations":[{"title":"Planning reference","url":"https://www.example.com/planning"}]},
            {"role":"user","text":"And save a little time for drawing."},
            {"role":"assistant","text":"A short sketching session fits well at 16:00. I’ll keep the next step small and visible."}
        ]);
        self.fixture_history = Some(
            json!({"active_id":"preview-1","messages":messages,"sessions":[{"id":"preview-1","title":"A clear plan for tomorrow"},{"id":"preview-2","title":"A drawing of the mountains"},{"id":"preview-3","title":"Notes for a new idea"}]}),
        );
        self.render_page(Page::Chat);
        self.main_chat
            .composer
            .setString(&NSString::from_str("Let’s make a little room for ideas…"));
        self.refresh_chat();
        self.paint_chat();
        for (name, page) in [
            ("chat", Page::Chat),
            ("history", Page::History),
            ("settings", Page::Settings),
            ("addons", Page::Addons),
        ] {
            self.render_page(page);
            records.push(snapshot_view(
                &self.content,
                directory,
                &format!("{name}.png"),
            )?);
            if let Some(scroll) = self.page_scroll.as_ref() {
                if let Some(document) = scroll.documentView() {
                    records.push(snapshot_view(
                        &document,
                        directory,
                        &format!("{name}-full.png"),
                    )?);
                    if name == "settings" {
                        let clip = scroll.contentView();
                        let bottom =
                            (document.bounds().size.height - clip.bounds().size.height).max(0.);
                        clip.scrollToPoint(NSPoint::new(0., bottom));
                        scroll.reflectScrolledClipView(&clip);
                        records.push(snapshot_view(
                            &self.content,
                            directory,
                            "settings-bottom.png",
                        )?);
                    }
                }
            }
        }
        for step in 0..4 {
            self.setup_step = step;
            self.render_page(Page::Setup);
            records.push(snapshot_view(
                &self.content,
                directory,
                &format!("onboarding-{}.png", step + 1),
            )?);
            if let Some(scroll) = self.page_scroll.as_ref() {
                if let Some(document) = scroll.documentView() {
                    records.push(snapshot_view(
                        &document,
                        directory,
                        &format!("onboarding-{}-full.png", step + 1),
                    )?);
                }
            }
        }
        self.render_page(Page::Chat);
        self.island_chat
            .composer
            .setString(&NSString::from_str("Ask anything…"));
        self.refresh_chat();
        self.paint_chat();
        let screen = self.screen.frame();
        let visible = self.screen.visibleFrame();
        let safe = self.screen.safeAreaInsets().top;
        let menu = NSStatusBar::systemStatusBar().thickness();
        let compact = island_frame(screen, visible, safe, menu, false, false);
        let expanded = island_frame(screen, visible, safe, menu, true, false);
        for (name, frame, progress, level, caption) in [
            ("island-closed", compact, 0., 0., "Doppiko"),
            (
                "island-listening",
                island_frame(screen, visible, safe, menu, false, true),
                0.,
                0.65,
                "Listening",
            ),
            ("island-expanded", expanded, 1., 0., "Doppiko"),
        ] {
            self.snapshot_island_frame(frame, progress, level, caption);
            records.push(snapshot_view(
                &self.surface,
                directory,
                &format!("{name}.png"),
            )?);
        }
        for (index, t) in [0.0_f64, 0.25, 0.5, 0.75, 1.0].into_iter().enumerate() {
            let eased = t * t * (3. - 2. * t);
            self.snapshot_island_frame(interpolate(compact, expanded, eased), eased, 0., "Doppiko");
            records.push(snapshot_view(
                &self.surface,
                directory,
                &format!("island-animation-{index}.png"),
            )?);
        }
        // The fixture scene exercises the same production canvas model and
        // renderer, including an inspect snapshot after its window is hidden.
        let canvas=crate::platform::handle_ui("platform_canvas",&json!({"action":"create","title":"Offline canvas proof","shapes":[{"type":"rect","x":90,"y":100,"width":300,"height":180,"fill":"#DDEEFF","stroke":"#225577","strokeWidth":3},{"type":"ellipse","x":430,"y":160,"width":180,"height":180,"fill":"#FFE8BB","stroke":"#996633","strokeWidth":3},{"type":"text","x":100,"y":400,"width":800,"height":80,"text":"A canvas stays verifiable when its window is hidden.","fontSize":26,"fill":"#223344"}]})).ok_or_else(||anyhow!("Canvas bridge unavailable"))??;
        for window in NSApplication::sharedApplication(self.mtm)
            .windows()
            .to_vec()
        {
            if window.title().to_string() == "Doppiko — Offline canvas proof" {
                if let Some(view) = window.contentView() {
                    records.push(snapshot_view(&view, directory, "canvas-window.png")?);
                }
                window.orderOut(None);
            }
        }
        let hidden = crate::platform::handle_ui("platform_canvas", &json!({"action":"inspect"}))
            .ok_or_else(|| anyhow!("Canvas inspect unavailable"))??;
        ensure!(
            hidden["revision"] == canvas["revision"]
                && hidden["image_data_url"] == canvas["image_data_url"],
            "Hidden canvas render changed"
        );
        ensure!(hidden["visible"] == false, "Offline canvas did not hide");
        if let Some(data) = canvas["image_data_url"]
            .as_str()
            .or_else(|| canvas["data_url"].as_str())
        {
            use base64::Engine;
            let bytes = base64::engine::general_purpose::STANDARD.decode(
                data.split_once(',')
                    .ok_or_else(|| anyhow!("Canvas data URL is invalid"))?
                    .1,
            )?;
            crate::storage::atomic_bytes(&directory.join("canvas-document.png"), &bytes)?;
            records.push(json!({"file":"canvas-document.png","surface":canvas["surface"],"revision":canvas["revision"],"shapeCount":canvas["shapeCount"]}));
        }
        crate::storage::atomic_json(
            &directory.join("manifest.json"),
            &json!({"version":1,"offline":true,"source":"owned_appkit_views_only","captures":records,"island_top_anchor":compact.origin.y+compact.size.height,"expanded_top_anchor":expanded.origin.y+expanded.size.height}),
        )?;
        println!("DOPPIKO_SNAPSHOT_COMPLETE {}", directory.display());
        Ok(())
    }
    fn snapshot_island_frame(&mut self, frame: NSRect, progress: f64, level: f64, caption: &str) {
        self.island.setFrame_display(frame, true);
        self.surface
            .setFrame(rect(0., 0., frame.size.width, frame.size.height));
        self.surface.ivars().progress.set(progress);
        self.surface.ivars().level.set(level);
        *self.surface.ivars().caption.borrow_mut() = caption.into();
        self.island_chat.container.setFrameOrigin(NSPoint::new(
            (frame.size.width - 440.) / 2.,
            frame.size.height - 350.,
        ));
        self.island_chat
            .container
            .setAlphaValue(((progress - 0.5) / 0.5).clamp(0., 1.));
        self.island_chat.container.setHidden(progress < 0.85);
        self.surface.setNeedsDisplay(true);
    }
    fn begin_control(
        &mut self,
        payload: &Value,
        cancel: &tokio_util::sync::CancellationToken,
    ) -> Result<Value> {
        ensure!(!cancel.is_cancelled(), "cancelled");
        ensure!(
            self.pending.is_none(),
            "Finish the pending confirmation before controlling another app"
        );
        let own = std::process::id() as i32;
        let task = payload["task_id"]
            .as_str()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| anyhow!("Control needs an explicit task identity"))?;
        let workspace = NSWorkspace::sharedWorkspace();
        let front = workspace.frontmostApplication();
        let current = front.as_ref().map(|a| a.processIdentifier());
        if let Some(pid) = current.filter(|p| *p != own) {
            self.last_external_pid = Some(pid);
        }
        let bundle = payload["targetBundleID"].as_str();
        let supplied = payload["target_pid"]
            .as_i64()
            .filter(|p| *p > 0 && *p <= i32::MAX as i64)
            .map(|p| p as i32);
        let matches = |pid: i32| -> Option<Retained<NSRunningApplication>> {
            if pid == own {
                return None;
            }
            let app = NSRunningApplication::runningApplicationWithProcessIdentifier(pid)?;
            if app.isTerminated() {
                return None;
            }
            if let Some(expected) = bundle {
                if app.bundleIdentifier().map(|b| b.to_string()).as_deref() != Some(expected) {
                    return None;
                }
            }
            Some(app)
        };
        let target = supplied
            .and_then(matches)
            .or_else(|| current.filter(|p| *p != own).and_then(matches))
            .or_else(|| self.last_external_pid.and_then(matches));
        if supplied.is_some() && target.as_ref().map(|a| a.processIdentifier()) != supplied {
            return Err(anyhow!(
                "The observed target application changed; inspect a fresh frame"
            ));
        }
        ensure!(
            target.is_some() || payload["allow_no_target"] == true,
            "No verified running target; select the requested app and inspect again"
        );
        let target_pid = target.as_ref().map(|a| a.processIdentifier());
        let policy = if payload["allow_no_target"] == true && payload["allow_handoff"] == false {
            crate::platform::FocusDisposition::Ready
        } else {
            target_pid
                .map(|pid| {
                    crate::platform::focus_disposition(
                        current,
                        pid,
                        own,
                        payload["explicit"] == true,
                        payload["allow_handoff"] == true && !self.handoff_tasks.contains(task),
                    )
                })
                .unwrap_or(crate::platform::FocusDisposition::Ready)
        };
        ensure!(!cancel.is_cancelled(), "cancelled");
        // Capture bookkeeping must not resurrect a chat above the target.
        self.control_task = Some(task.to_string());
        self.capture_main = false;
        self.capture_island = false;
        self.main.orderOut(None);
        self.island.orderOut(None);
        self.expanded = false;
        self.tween = None;
        self.progress = 0.;
        self.surface.ivars().progress.set(0.);
        self.island_chat.container.setHidden(true);
        let _ = crate::platform::handle_ui("platform_hide_canvas", &json!({}));
        if policy == crate::platform::FocusDisposition::Handoff {
            self.handoff_tasks.insert(task.to_string());
            ensure!(!cancel.is_cancelled(), "cancelled");
            if let Some(app) = target.as_ref() {
                #[allow(deprecated)]
                let activated = app.activateWithOptions(NSApplicationActivationOptions::empty());
                ensure!(
                    activated,
                    "The known target could not regain focus; return to it manually"
                );
            }
        }
        Ok(
            json!({"status":match policy{crate::platform::FocusDisposition::Ready=>"ready",crate::platform::FocusDisposition::Handoff=>"focus_handoff",crate::platform::FocusDisposition::Wait=>"waiting_for_focus"},"target_pid":target_pid,"targetBundleID":target.as_ref().and_then(|a|a.bundleIdentifier()).map(|b|b.to_string()),"input_dispatched":false}),
        )
    }
    fn message(&mut self, message: UiMessage) {
        if message.cancel.is_cancelled() {
            if let Some(reply) = message.reply {
                let _ = reply.send(Err("cancelled".into()));
            }
            return;
        }
        let UiMessage {
            kind,
            payload,
            reply,
            cancel,
        } = message;
        if kind == "control_begin" {
            let result = self.begin_control(&payload, &cancel);
            if let Some(reply) = reply {
                let _ = reply.send(result.map_err(|e| e.to_string()));
            }
            return;
        }
        if kind == "game_wait_for_focus" {
            if let Some(reply) = reply {
                let platform = self.controller.platform.clone();
                let pid = payload["target_pid"]
                    .as_i64()
                    .filter(|p| *p > 0 && *p <= i32::MAX as i64)
                    .map(|p| p as i32);
                let bundle = payload["targetBundleID"].as_str().map(str::to_string);
                self.controller.runtime().spawn(async move {
                    let result = async {
                        let pid = pid.ok_or_else(|| {
                            anyhow!("A known game process is required before waiting for focus")
                        })?;
                        if let Some(bundle) = bundle {
                            ensure!(
                                crate::platform::process_bundle(pid).as_deref() == Some(&bundle),
                                "The known game process changed"
                            );
                        }
                        platform.wait_for_game_focus(pid, &cancel).await
                    }
                    .await;
                    let _ = reply.send(result.map_err(|e| e.to_string()));
                });
            }
            return;
        }
        if kind.starts_with("platform_") {
            let result = crate::platform::handle_ui(&kind, &payload)
                .unwrap_or_else(|| Err(anyhow!("Unknown native UI operation")));
            if let Some(reply) = reply {
                let _ = reply.send(result.map_err(|e| e.to_string()));
            }
            return;
        }
        if kind == "capture_begin" {
            let own = std::process::id() as i32;
            let focused = NSWorkspace::sharedWorkspace()
                .frontmostApplication()
                .map(|a| a.processIdentifier());
            if let Some(pid) = focused.filter(|p| *p != own) {
                self.last_external_pid = Some(pid);
            }
            let owner = focused
                .filter(|p| *p != own)
                .or(self.last_external_pid)
                .filter(|pid| {
                    NSRunningApplication::runningApplicationWithProcessIdentifier(*pid)
                        .is_some_and(|app| !app.isTerminated())
                });
            self.capture_depth += 1;
            if self.capture_depth == 1 {
                self.capture_main = self.main.isVisible() && !self.main.isMiniaturized();
                self.capture_island = self.island.isVisible();
                if self.capture_main {
                    self.main.orderOut(None);
                }
                if self.capture_island {
                    self.island.orderOut(None);
                }
            }
            if let Some(reply) = reply {
                let _ = reply.send(Ok(json!({"hidden":true,"owner_pid":owner})));
            }
            return;
        }
        if kind == "capture_end" {
            self.capture_depth = self.capture_depth.saturating_sub(1);
            if self.capture_depth == 0 && payload["restore"] != false && self.control_task.is_none()
            {
                if self.capture_main {
                    self.main.orderFrontRegardless();
                }
                if self.capture_island {
                    self.island.orderFrontRegardless();
                }
            }
            if let Some(reply) = reply {
                let _ = reply.send(Ok(json!({"restored":true})));
            }
            return;
        }
        if kind == "confirm" {
            if let Some(reply) = reply {
                self.confirm(&payload, cancel, reply);
            }
            return;
        }
        if let Err(error) = self.controller.handle_event(&kind, &payload) {
            self.show_error(&error.to_string());
        }
        let current = self.controller.event_is_current(&payload);
        if !current {
            if let Some(reply) = reply {
                let _ = reply.send(Ok(json!({"ignored_presentation":true})));
            }
            return;
        }
        match kind.as_str() {
            "message" => {
                self.streaming.clear();
                self.transcript.clear();
                self.refresh_chat();
            }
            "delta" => {
                self.streaming = payload["text"].as_str().unwrap_or("").into();
                self.refresh_chat();
            }
            "transcript" | "transcript_delta" => {
                self.transcript = payload["text"].as_str().unwrap_or("").into();
                self.island_status
                    .setStringValue(&NSString::from_str(&self.transcript));
            }
            "status" => {
                if let Some(mode) = payload["mode"].as_str() {
                    self.mode = mode.into();
                }
                self.detail = payload["detail"]
                    .as_str()
                    .or_else(|| payload["text"].as_str())
                    .unwrap_or("")
                    .into();
                self.status.setTextColor(Some(&color(0.55)));
                self.status
                    .setStringValue(&NSString::from_str(&self.detail));
            }
            "error" | "wake_error" => self.show_error(
                payload["text"]
                    .as_str()
                    .unwrap_or("Could not complete the operation"),
            ),
            "level" => self.wake_level = payload["level"].as_f64().unwrap_or(0.),
            "history_changed" => {
                if self.page == Page::History {
                    self.render_page(Page::History);
                } else {
                    self.refresh_chat();
                }
            }
            "permission_changed" => {
                if matches!(self.page, Page::Settings | Page::Setup) {
                    self.render_page(self.page);
                }
            }
            "addon_state" | "addon_changed" => {
                if self.page == Page::Addons {
                    self.render_page(Page::Addons);
                }
            }
            "settings_changed" => {}
            _ => {}
        }
        if let Some(reply) = reply {
            let _ = reply.send(Ok(json!({"accepted":true})));
        }
    }
    fn confirm(
        &mut self,
        payload: &Value,
        cancel: tokio_util::sync::CancellationToken,
        reply: tokio::sync::oneshot::Sender<std::result::Result<Value, String>>,
    ) {
        if self.pending.is_some() {
            let _ = reply.send(Err("A confirmation is already open".into()));
            return;
        }
        self.show_main(Page::Chat);
        let alert = NSAlert::new(self.mtm);
        alert.setMessageText(&NSString::from_str(
            self.t("Allow this action?", "Разрешить действие?"),
        ));
        alert.setInformativeText(&NSString::from_str(
            payload["reason"].as_str().unwrap_or(""),
        ));
        alert.addButtonWithTitle(&NSString::from_str(self.t("Allow", "Разрешить")));
        alert.addButtonWithTitle(&NSString::from_str(self.t("Cancel", "Отмена")));
        let reply = Arc::new(Mutex::new(Some(reply)));
        let returned = reply.clone();
        let token = cancel.clone();
        let block = block2::RcBlock::new(move |response: isize| {
            if let Some(reply) = returned.lock().unwrap_or_else(|p| p.into_inner()).take() {
                let approved = response == 1000 && !token.is_cancelled();
                let _ = reply.send(Ok(
                    json!({"approved":approved,"discard_remaining_calls":!approved}),
                ));
            }
        });
        alert.beginSheetModalForWindow_completionHandler(&self.main, Some(&block));
        self.pending = Some(PendingConfirmation {
            alert,
            cancel,
            reply,
        });
    }
}

fn render_chat(chat: &mut Chat, messages: &[Value], settings: &Settings, mtm: MainThreadMarker) {
    unsafe {
        let width = chat.scroll.contentSize().width.max(100.);
        let signature = format!(
            "{width:.0}:{}:{}",
            settings.language,
            serde_json::to_string(messages).unwrap_or_default()
        );
        if chat.rendered == signature {
            return;
        }
        let resized = (chat.width - width).abs() > 0.5;
        chat.rendered = signature;
        chat.width = width;
        chat.paints = chat.paints.saturating_add(1);
        let clip = chat.scroll.contentView();
        let visible = clip.bounds();
        let follow =
            chat.document.frame().size.height - visible.origin.y - visible.size.height <= 44.;
        // Keep stable native text/layout objects. Removing every row on each
        // token leaves thousands of TextKit frame observers alive until the
        // enclosing event pool drains and can starve the final message.
        while chat.rows.len() > messages.len() {
            if let Some(row) = chat.rows.pop() {
                row.heading.removeFromSuperview();
                row.text.removeFromSuperview();
            }
        }
        let mut y = 12.;
        if messages.is_empty() {
            if chat.placeholder.is_empty() {
                chat.placeholder
                    .push(label(mtm, "", 25., false, rect(10., 50., width - 20., 42.)));
                chat.placeholder
                    .push(label(mtm, "", 12., true, rect(10., 103., width - 20., 48.)));
                for view in &chat.placeholder {
                    chat.document.addSubview(view);
                }
            }
            chat.placeholder[0].setStringValue(&NSString::from_str(
                settings.text("How can I help?", "Чем помочь?"),
            ));
            chat.placeholder[1].setStringValue(&NSString::from_str(settings.text(
                "Type below, or hold your voice shortcut and point.",
                "Напишите ниже или удерживайте сочетание и покажите курсором.",
            )));
            chat.placeholder[0].setFrame(rect(10., 50., width - 20., 42.));
            chat.placeholder[1].setFrame(rect(10., 103., width - 20., 48.));
            y = 170.;
        } else {
            for view in chat.placeholder.drain(..) {
                view.removeFromSuperview();
            }
        }
        for (index, message) in messages.iter().enumerate() {
            if index == chat.rows.len() {
                let heading = label(mtm, "", 10., true, rect(5., y, width - 10., 20.));
                let text = NSTextView::initWithFrame(
                    NSTextView::alloc(mtm),
                    rect(0., y + 25., width - 8., 100.),
                );
                text.setEditable(false);
                text.setSelectable(true);
                let link_attributes = objc2_foundation::NSDictionary::from_slices(
                    &[
                        NSForegroundColorAttributeName,
                        NSUnderlineStyleAttributeName,
                    ],
                    &[
                        &*color(0.82) as &AnyObject,
                        &*objc2_foundation::NSNumber::new_isize(1) as &AnyObject,
                    ],
                );
                text.setLinkTextAttributes(Some(&link_attributes));
                text.setDrawsBackground(false);
                text.setTextContainerInset(NSSize::new(4., 0.));
                text.setHorizontallyResizable(false);
                text.setVerticallyResizable(false);
                text.setAutoresizingMask(NSAutoresizingMaskOptions::ViewWidthSizable);
                chat.document.addSubview(&heading);
                chat.document.addSubview(&text);
                chat.rows.push(ChatRow {
                    signature: String::new(),
                    heading,
                    text,
                    height: 100.,
                });
                chat.created_rows = chat.created_rows.saturating_add(1);
            }
            let row = &mut chat.rows[index];
            let row_signature = format!(
                "{}:{}",
                settings.language,
                serde_json::to_string(message).unwrap_or_default()
            );
            let changed = row.signature != row_signature;
            if changed {
                let user = message["role"] == "user";
                row.heading.setStringValue(&NSString::from_str(if user {
                    settings.text("YOU", "ВЫ")
                } else {
                    "DOPPIKO"
                }));
                let mut full = message["text"].as_str().unwrap_or("").to_string();
                let mut links = vec![];
                for citation in message["citations"].as_array().into_iter().flatten() {
                    let url = citation["url"].as_str().unwrap_or("");
                    if !(url.starts_with("https://") || url.starts_with("http://")) {
                        continue;
                    }
                    let title = citation["title"]
                        .as_str()
                        .filter(|s| !s.is_empty())
                        .unwrap_or("Source");
                    full.push('\n');
                    let start = full.encode_utf16().count();
                    full.push_str(title);
                    links.push((start, title.encode_utf16().count(), url));
                }
                let attributed = NSMutableAttributedString::initWithString(
                    NSMutableAttributedString::alloc(),
                    &NSString::from_str(&full),
                );
                let range = NSRange::new(0, full.encode_utf16().count());
                attributed.addAttribute_value_range(
                    NSFontAttributeName,
                    &NSFont::systemFontOfSize(if user { 14. } else { 14.5 }),
                    range,
                );
                attributed.addAttribute_value_range(
                    NSForegroundColorAttributeName,
                    &color(if user { 0.85 } else { 0.96 }),
                    range,
                );
                for (start, len, url) in links {
                    attributed.addAttribute_value_range(
                        NSLinkAttributeName,
                        &NSString::from_str(url),
                        NSRange::new(start, len),
                    );
                }
                if let Some(storage) = row.text.textStorage() {
                    storage.setAttributedString(&attributed);
                }
                row.height = (full.lines().count().max(1) as f64 * 20.).max(24.);
                row.signature = row_signature;
            }
            let heading_frame = rect(5., y, width - 10., 20.);
            if row.heading.frame() != heading_frame {
                row.heading.setFrame(heading_frame);
            }
            y += 25.;
            if changed || resized {
                let frame = rect(0., y, width - 8., row.height);
                if row.text.frame() != frame {
                    row.text.setFrame(frame);
                }
                if let (Some(container), Some(layout)) =
                    (row.text.textContainer(), row.text.layoutManager())
                {
                    container.setContainerSize(NSSize::new(width - 16., f64::MAX));
                    container.setWidthTracksTextView(true);
                    layout.ensureLayoutForTextContainer(&container);
                    row.height = layout
                        .usedRectForTextContainer(&container)
                        .size
                        .height
                        .ceil()
                        + 8.;
                }
            }
            let frame = rect(0., y, width - 8., row.height);
            if row.text.frame() != frame {
                row.text.setFrame(frame);
            }
            y += row.height + 29.;
        }
        let frame = rect(0., 0., width, y.max(chat.scroll.contentSize().height));
        if chat.document.frame() != frame {
            chat.document.setFrame(frame);
        }
        if follow {
            scroll_latest(chat);
        } else {
            clip.scrollToPoint(visible.origin);
            chat.scroll.reflectScrolledClipView(&clip);
        }
    }
}
fn scroll_latest(chat: &Chat) {
    let clip = chat.scroll.contentView();
    let y = (chat.document.frame().size.height - clip.bounds().size.height).max(0.);
    clip.scrollToPoint(NSPoint::new(0., y));
    chat.scroll.reflectScrolledClipView(&clip);
    chat.latest.setHidden(true);
}
fn microphone_status() -> isize {
    unsafe {
        objc2_av_foundation::AVCaptureDevice::authorizationStatusForMediaType(
            objc2_av_foundation::AVMediaTypeAudio.expect("macOS audio media type"),
        )
        .0
    }
}
fn voice_names() -> [&'static str; 13] {
    [
        "Alloy", "Ash", "Ballad", "Coral", "Echo", "Fable", "Nova", "Onyx", "Sage", "Shimmer",
        "Verse", "Marin", "Cedar",
    ]
}

fn contains_point(r: NSRect, p: NSPoint) -> bool {
    p.x >= r.origin.x
        && p.y >= r.origin.y
        && p.x <= r.origin.x + r.size.width
        && p.y <= r.origin.y + r.size.height
}
fn interpolate(a: NSRect, b: NSRect, t: f64) -> NSRect {
    rect(
        a.origin.x + (b.origin.x - a.origin.x) * t,
        a.origin.y + (b.origin.y - a.origin.y) * t,
        a.size.width + (b.size.width - a.size.width) * t,
        a.size.height + (b.size.height - a.size.height) * t,
    )
}
fn island_frame(
    screen: NSRect,
    visible: NSRect,
    safe_top: f64,
    menu: f64,
    expanded: bool,
    busy: bool,
) -> NSRect {
    let top = screen.origin.y + screen.size.height - if safe_top > 0. { safe_top + 3. } else { 0. };
    let (w, h): (f64, f64) = if expanded {
        (440., 350.)
    } else if busy {
        (224., 44.)
    } else {
        (
            124.,
            if safe_top > 0. {
                24.
            } else {
                menu.clamp(18., 48.)
            },
        )
    };
    let w: f64 = w.min((screen.size.width - 24.).max(1.));
    let h: f64 = h.min(
        (visible.size.height - 24.)
            .min(top - screen.origin.y - 12.)
            .max(1.),
    );
    rect(
        screen.origin.x + (screen.size.width - w) / 2.,
        top - h,
        w,
        h,
    )
}
fn activation_rect(screen: NSRect, safe_top: f64, menu: f64) -> NSRect {
    let compact = island_frame(screen, screen, safe_top, menu, false, false);
    rect(
        compact.origin.x - 8.,
        compact.origin.y,
        compact.size.width + 16.,
        screen.origin.y + screen.size.height - compact.origin.y,
    )
}
fn placeholder_chat(m: MainThreadMarker) -> Chat {
    unsafe {
        let container = NSView::initWithFrame(NSView::alloc(m), rect(0., 0., 1., 1.));
        let scroll = NSScrollView::initWithFrame(NSScrollView::alloc(m), rect(0., 0., 1., 1.));
        let document = flip(m, rect(0., 0., 1., 1.));
        let partial = ComposerView::alloc(m).set_ivars(false);
        let composer = msg_send![super(partial),initWithFrame:rect(0.,0.,1.,1.)];
        let make =
            || NSButton::buttonWithTitle_target_action(&NSString::from_str(""), None, None, m);
        Chat {
            container,
            scroll,
            document,
            composer,
            send: make(),
            mic: make(),
            latest: make(),
            rendered: String::new(),
            rows: Vec::new(),
            placeholder: Vec::new(),
            paints: 0,
            created_rows: 0,
            recording_icon: false,
            width: 1.,
        }
    }
}
impl UiState {
    fn new(
        controller: Arc<AppController>,
        rx: Receiver<UiMessage>,
        delegate: Retained<Delegate>,
        mtm: MainThreadMarker,
        hotkey_launch: bool,
    ) -> Result<Self> {
        unsafe {
            let main = NSWindow::initWithContentRect_styleMask_backing_defer(
                NSWindow::alloc(mtm),
                rect(0., 0., 860., 640.),
                NSWindowStyleMask::Titled
                    | NSWindowStyleMask::Closable
                    | NSWindowStyleMask::Miniaturizable
                    | NSWindowStyleMask::Resizable
                    | NSWindowStyleMask::FullSizeContentView,
                NSBackingStoreType::Buffered,
                false,
            );
            main.setReleasedWhenClosed(false);
            main.setTitle(&NSString::from_str("Doppiko"));
            main.setTitlebarAppearsTransparent(true);
            main.setTitleVisibility(NSWindowTitleVisibility::Hidden);
            main.setContentMinSize(NSSize::new(700., 520.));
            main.setBackgroundColor(Some(&color(0.045)));
            main.setDelegate(Some(ProtocolObject::from_ref(&*delegate)));
            main.center();
            let content = NSView::initWithFrame(NSView::alloc(mtm), rect(0., 0., 860., 640.));
            background(&content, 0.045, 0.);
            content.setAutoresizingMask(
                NSAutoresizingMaskOptions::ViewWidthSizable
                    | NSAutoresizingMaskOptions::ViewHeightSizable,
            );
            main.setContentView(Some(&content));
            let header = label(mtm, "Doppiko", 25., false, rect(106., 559., 680., 41.));
            header.setAutoresizingMask(
                NSAutoresizingMaskOptions::ViewMinYMargin
                    | NSAutoresizingMaskOptions::ViewWidthSizable,
            );
            content.addSubview(&header);
            let status = label(mtm, "", 11., true, rect(108., 536., 680., 23.));
            status.setAutoresizingMask(
                NSAutoresizingMaskOptions::ViewMinYMargin
                    | NSAutoresizingMaskOptions::ViewWidthSizable,
            );
            status.setSelectable(true);
            content.addSubview(&status);
            let screen = NSScreen::mainScreen(mtm)
                .or_else(|| NSScreen::screens(mtm).firstObject())
                .ok_or_else(|| anyhow!("No macOS display is available"))?;
            let compact = island_frame(
                screen.frame(),
                screen.visibleFrame(),
                screen.safeAreaInsets().top,
                NSStatusBar::systemStatusBar().thickness(),
                false,
                false,
            );
            let partial = IslandPanel::alloc(mtm).set_ivars(());
            let island: Retained<IslandPanel> = msg_send![super(partial),initWithContentRect:compact styleMask:NSWindowStyleMask::Borderless|NSWindowStyleMask::NonactivatingPanel backing:NSBackingStoreType::Buffered defer:false];
            island.setReleasedWhenClosed(false);
            island.setOpaque(false);
            island.setBackgroundColor(Some(&NSColor::clearColor()));
            island.setHasShadow(false);
            island.setHidesOnDeactivate(false);
            island.setMovable(false);
            island.setLevel(26);
            island.setBecomesKeyOnlyIfNeeded(true);
            island.setCollectionBehavior(
                NSWindowCollectionBehavior::CanJoinAllSpaces
                    | NSWindowCollectionBehavior::FullScreenAuxiliary,
            );
            island.setAnimationBehavior(NSWindowAnimationBehavior::None);
            let partial = IslandSurface::alloc(mtm).set_ivars(IslandIvars::default());
            let surface: Retained<IslandSurface> = msg_send![super(partial),initWithFrame:rect(0.,0.,compact.size.width,compact.size.height)];
            surface.setAutoresizingMask(
                NSAutoresizingMaskOptions::ViewWidthSizable
                    | NSAutoresizingMaskOptions::ViewHeightSizable,
            );
            island.setContentView(Some(&surface));
            let island_status = label(mtm, "Doppiko", 14., false, rect(18., 307., 310., 27.));
            let key_configured = !std::env::args().any(|a| {
                a == "--preview"
                    || a == "--snapshot"
                    || a == "--native-check"
                    || a == "--native-fixture"
                    || a == "--stream-check"
            }) && crate::credentials::configured();
            let mut state = Self {
                controller,
                rx,
                delegate,
                mtm,
                main,
                content,
                page: Page::Chat,
                main_chat: placeholder_chat(mtm),
                island_chat: placeholder_chat(mtm),
                island,
                surface,
                expanded: false,
                progress: 0.,
                tween: None,
                screen,
                leave_since: None,
                actions: HashMap::new(),
                next_tag: 1,
                page_tags: vec![],
                rendering_page: false,
                settings: None,
                page_scroll: None,
                setup_step: 0,
                setup_name: None,
                setup_language: None,
                setup_key: None,
                key_configured,
                header,
                status,
                island_status,
                mode: "idle".into(),
                detail: String::new(),
                streaming: String::new(),
                chat_dirty: true,
                transcript: String::new(),
                capture_depth: 0,
                capture_main: false,
                capture_island: false,
                control_task: None,
                handoff_tasks: HashSet::new(),
                last_external_pid: NSWorkspace::sharedWorkspace()
                    .frontmostApplication()
                    .map(|a| a.processIdentifier())
                    .filter(|p| *p != std::process::id() as i32),
                pending: None,
                chord_held: false,
                ptt_started: false,
                preview: std::env::args().any(|a| {
                    a == "--preview"
                        || a == "--snapshot"
                        || a == "--native-check"
                        || a == "--stream-check"
                        || a == "--native-fixture"
                }),
                fixture_history: None,
                wait_release: true,
                last_chord: String::new(),
                last_wake: Instant::now(),
                folders: vec![],
                hotkey_launch,
                wake_level: 0.,
                was_active: false,
                feedback_expiry: None,
                last_resize: NSSize::new(0., 0.),
            };
            let sidebar = NSView::initWithFrame(NSView::alloc(mtm), rect(0., 0., 76., 640.));
            sidebar.setAutoresizingMask(NSAutoresizingMaskOptions::ViewHeightSizable);
            background(&sidebar, 0.062, 0.);
            state.content.addSubview(&sidebar);
            let mark = label(mtm, "↗", 32., false, rect(23., 552., 40., 45.));
            mark.setAutoresizingMask(NSAutoresizingMaskOptions::ViewMinYMargin);
            sidebar.addSubview(&mark);
            for (symbol, label_text, y, action) in [
                (
                    "square.and.pencil",
                    state.t("New chat", "Новый чат"),
                    482.,
                    Action::NewChat,
                ),
                (
                    "bubble.left",
                    state.t("Chat", "Чат"),
                    416.,
                    Action::Page(Page::Chat),
                ),
                (
                    "clock",
                    state.t("History", "История"),
                    359.,
                    Action::Page(Page::History),
                ),
                (
                    "square.stack.3d.up",
                    state.t("Add-ons", "Дополнения"),
                    302.,
                    Action::Page(Page::Addons),
                ),
                (
                    "slider.horizontal.3",
                    state.t("Settings", "Настройки"),
                    75.,
                    Action::Page(Page::Settings),
                ),
                (
                    "person.crop.circle",
                    state.t("Setup guide", "Настройка"),
                    20.,
                    Action::Page(Page::Setup),
                ),
            ] {
                let button = state.button(&sidebar, "", rect(17., y, 43., 42.), action, false);
                if y > 100. {
                    button.setAutoresizingMask(NSAutoresizingMaskOptions::ViewMinYMargin);
                }
                set_symbol(&button, symbol, label_text);
            }
            let chat = state.make_chat(NSSize::new(784., 640.), false);
            chat.container.setFrameOrigin(NSPoint::new(76., 0.));
            chat.container.setAutoresizingMask(
                NSAutoresizingMaskOptions::ViewWidthSizable
                    | NSAutoresizingMaskOptions::ViewHeightSizable,
            );
            state.content.addSubview(&chat.container);
            state.main_chat = chat;
            // Header/status remain above the transcript and never become part of
            // a screenshot's action-coordinate surface.
            state.header.removeFromSuperview();
            state.status.removeFromSuperview();
            state.content.addSubview(&state.header);
            state.content.addSubview(&state.status);
            let chat = state.make_chat(NSSize::new(440., 350.), true);
            chat.container.setHidden(true);
            chat.container.setAlphaValue(0.);
            chat.container.addSubview(&state.island_status);
            let container = chat.container.clone();
            state.button(
                &container,
                "↗",
                rect(384., 307., 36., 28.),
                Action::Page(Page::Chat),
                false,
            );
            state.surface.addSubview(&chat.container);
            state.island_chat = chat;
            state.install_menu();
            state.render_page(if state.controller.settings().setup_completed {
                Page::Chat
            } else {
                Page::Setup
            });
            Ok(state)
        }
    }
    fn install_menu(&mut self) {
        unsafe {
            let bar = NSMenu::new(self.mtm);
            let app_item = NSMenuItem::initWithTitle_action_keyEquivalent(
                NSMenuItem::alloc(self.mtm),
                &NSString::from_str("Doppiko"),
                None,
                &NSString::from_str(""),
            );
            let menu = NSMenu::new(self.mtm);
            for (title, key, action) in [
                (
                    self.t("New conversation", "Новый разговор"),
                    "n",
                    Action::NewChat,
                ),
                (
                    self.t("Settings…", "Настройки…"),
                    ",",
                    Action::Page(Page::Settings),
                ),
                (
                    self.t("Show Doppiko", "Показать Doppiko"),
                    "0",
                    Action::Page(Page::Chat),
                ),
            ] {
                let item = NSMenuItem::initWithTitle_action_keyEquivalent(
                    NSMenuItem::alloc(self.mtm),
                    &NSString::from_str(title),
                    Some(sel!(activate:)),
                    &NSString::from_str(key),
                );
                item.setTarget(Some(&*self.delegate));
                let tag = self.next_tag;
                self.next_tag += 1;
                item.setTag(tag);
                self.actions.insert(tag, action);
                menu.addItem(&item);
            }
            menu.addItem(&NSMenuItem::separatorItem(self.mtm));
            let hide = NSMenuItem::initWithTitle_action_keyEquivalent(
                NSMenuItem::alloc(self.mtm),
                &NSString::from_str(self.t("Hide Doppiko", "Скрыть Doppiko")),
                Some(sel!(hide:)),
                &NSString::from_str("h"),
            );
            menu.addItem(&hide);
            let quit = NSMenuItem::initWithTitle_action_keyEquivalent(
                NSMenuItem::alloc(self.mtm),
                &NSString::from_str(self.t("Quit Doppiko", "Завершить Doppiko")),
                Some(sel!(quit:)),
                &NSString::from_str("q"),
            );
            quit.setTarget(Some(&*self.delegate));
            menu.addItem(&quit);
            app_item.setSubmenu(Some(&menu));
            bar.addItem(&app_item);
            let edit_item = NSMenuItem::new(self.mtm);
            let edit = NSMenu::initWithTitle(
                NSMenu::alloc(self.mtm),
                &NSString::from_str(self.t("Edit", "Правка")),
            );
            for (title, selector, key) in [
                (self.t("Undo", "Отменить"), sel!(undo:), "z"),
                (self.t("Cut", "Вырезать"), sel!(cut:), "x"),
                (self.t("Copy", "Скопировать"), sel!(copy:), "c"),
                (self.t("Paste", "Вставить"), sel!(paste:), "v"),
                (self.t("Select All", "Выделить всё"), sel!(selectAll:), "a"),
            ] {
                edit.addItemWithTitle_action_keyEquivalent(
                    &NSString::from_str(title),
                    Some(selector),
                    &NSString::from_str(key),
                );
            }
            edit_item.setSubmenu(Some(&edit));
            bar.addItem(&edit_item);
            NSApplication::sharedApplication(self.mtm).setMainMenu(Some(&bar));
        }
    }
}
fn set_symbol(button: &NSButton, symbol: &str, description: &str) {
    let image = NSImage::imageWithSystemSymbolName_accessibilityDescription(
        &NSString::from_str(symbol),
        Some(&NSString::from_str(description)),
    );
    button.setImage(image.as_deref());
    button.setImagePosition(NSCellImagePosition::ImageOnly);
    button.setToolTip(Some(&NSString::from_str(description)));
    button.setAccessibilityLabel(Some(&NSString::from_str(description)));
}

pub(crate) fn snapshot_view(
    view: &NSView,
    directory: &std::path::Path,
    name: &str,
) -> Result<Value> {
    objc2::rc::autoreleasepool(|_| {
        view.layoutSubtreeIfNeeded();
        view.displayIfNeeded();
        let bounds = view.bounds();
        let bitmap = view
            .bitmapImageRepForCachingDisplayInRect(bounds)
            .ok_or_else(|| anyhow!("Could not allocate owned view snapshot: {name}"))?;
        let drawing =
            block2::RcBlock::new(|| view.cacheDisplayInRect_toBitmapImageRep(bounds, &bitmap));
        view.effectiveAppearance()
            .performAsCurrentDrawingAppearance(&drawing);
        let properties = objc2_foundation::NSDictionary::new();
        let data = unsafe {
            bitmap.representationUsingType_properties(NSBitmapImageFileType::PNG, &properties)
        }
        .ok_or_else(|| anyhow!("Could not encode owned view snapshot: {name}"))?;
        crate::storage::atomic_bytes(&directory.join(name), unsafe { data.as_bytes_unchecked() })?;
        Ok(
            json!({"file":name,"width":bitmap.pixelsWide(),"height":bitmap.pixelsHigh(),"points_width":bounds.size.width,"points_height":bounds.size.height}),
        )
    })
}

#[repr(C)]
struct CarbonEventType {
    class: u32,
    kind: u32,
}
#[repr(C)]
struct CarbonHotkeyId {
    signature: u32,
    id: u32,
}
#[link(name = "Carbon", kind = "framework")]
unsafe extern "C" {
    fn GetApplicationEventTarget() -> *mut std::ffi::c_void;
    fn InstallEventHandler(
        target: *mut std::ffi::c_void,
        handler: Option<
            unsafe extern "C" fn(
                *mut std::ffi::c_void,
                *mut std::ffi::c_void,
                *mut std::ffi::c_void,
            ) -> i32,
        >,
        count: u32,
        types: *const CarbonEventType,
        data: *mut std::ffi::c_void,
        reference: *mut *mut std::ffi::c_void,
    ) -> i32;
    fn RegisterEventHotKey(
        key: u32,
        modifiers: u32,
        id: CarbonHotkeyId,
        target: *mut std::ffi::c_void,
        options: u32,
        reference: *mut *mut std::ffi::c_void,
    ) -> i32;
    fn UnregisterEventHotKey(reference: *mut std::ffi::c_void) -> i32;
    fn RemoveEventHandler(reference: *mut std::ffi::c_void) -> i32;
}
struct OptionSpaceHotkey {
    key: *mut std::ffi::c_void,
    handler: *mut std::ffi::c_void,
}
impl OptionSpaceHotkey {
    fn install() -> Result<Self> {
        unsafe {
            unsafe extern "C" fn pressed(
                _: *mut std::ffi::c_void,
                _: *mut std::ffi::c_void,
                _: *mut std::ffi::c_void,
            ) -> i32 {
                with_ui(|ui| {
                    if !ui.controller.settings().setup_completed {
                        ui.show_main(Page::Setup);
                        return;
                    }
                    if ui.expanded {
                        ui.set_island_expanded(false);
                    } else {
                        ui.control_task = None;
                        ui.island.orderFrontRegardless();
                        ui.set_island_expanded(true);
                        ui.island.makeKeyAndOrderFront(None);
                        #[allow(deprecated)]
                        NSApplication::sharedApplication(ui.mtm).activateIgnoringOtherApps(true);
                        ui.island
                            .makeFirstResponder(Some(&*ui.island_chat.composer));
                    }
                });
                0
            }
            let mut result = Self {
                key: std::ptr::null_mut(),
                handler: std::ptr::null_mut(),
            };
            let target = GetApplicationEventTarget();
            ensure!(
                InstallEventHandler(
                    target,
                    Some(pressed),
                    1,
                    &CarbonEventType {
                        class: 0x6b657962,
                        kind: 5
                    },
                    std::ptr::null_mut(),
                    &mut result.handler
                ) == 0,
                "Could not install Option-Space handler"
            );
            ensure!(
                RegisterEventHotKey(
                    49,
                    1 << 11,
                    CarbonHotkeyId {
                        signature: 0x4450504b,
                        id: 1
                    },
                    target,
                    0,
                    &mut result.key
                ) == 0,
                "Option-Space is already registered by another app"
            );
            Ok(result)
        }
    }
}
impl Drop for OptionSpaceHotkey {
    fn drop(&mut self) {
        unsafe {
            if !self.key.is_null() {
                UnregisterEventHotKey(self.key);
            }
            if !self.handler.is_null() {
                RemoveEventHandler(self.handler);
            }
        }
    }
}

/// Only the opt-in native check uses this pump. It dispatches cancelled-aware
/// UI bridge messages without running recording, wake, hotkey or gesture ticks.
pub(crate) fn diagnostic_pump_messages() {
    objc2::rc::autoreleasepool(|_| {
        with_ui(|ui| {
            ui.drain_messages();
            ui.paint_chat();
        });
    });
}

/// Offline, explicit acceptance check using the production controller, channel,
/// batching and retained AppKit chat rows. No model/audio/desktop input runs.
pub(crate) fn diagnostic_stream_delivery(directory: &std::path::Path) -> Result<Value> {
    crate::storage::private_directory(directory)?;
    let controller = CONTROLLER
        .get()
        .ok_or_else(|| anyhow!("UI controller unavailable"))?;
    ensure!(
        !controller.settings().sound_enabled && !controller.settings().wake_enabled,
        "Stream check requires offline silent settings"
    );
    for index in 0..60 {
        controller.handle_event("message",&json!({"role":"assistant","text":format!("Owned history row {index}: Текст с пробелами 👋"),"citations":if index==59 {json!([{"title":"Fixture source","url":"https://example.com/fixture"}])}else{json!([])}}))?;
    }
    diagnostic_pump_messages();
    let (before_paints, before_rows, pointers, scroll_origin) = objc2::rc::autoreleasepool(|_| {
        with_ui(|ui| {
            ui.fixture_history = None;
            ui.streaming.clear();
            ui.render_page(Page::Chat);
            ui.paint_chat();
            let clip = ui.main_chat.scroll.contentView();
            clip.scrollToPoint(NSPoint::new(0., 0.));
            ui.main_chat.scroll.reflectScrolledClipView(&clip);
            (
                ui.main_chat.paints + ui.island_chat.paints,
                ui.main_chat.created_rows + ui.island_chat.created_rows,
                ui.main_chat
                    .rows
                    .iter()
                    .map(|row| Retained::as_ptr(&row.text) as usize)
                    .collect::<Vec<_>>(),
                clip.bounds().origin,
            )
        })
        .ok_or_else(|| anyhow!("UI state unavailable"))
    })?;
    let pulses = Arc::new(std::sync::atomic::AtomicU64::new(0));
    let heartbeat = pulses.clone();
    let block = block2::RcBlock::new(move |_: std::ptr::NonNull<NSTimer>| {
        heartbeat.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    });
    let timer = unsafe { NSTimer::timerWithTimeInterval_repeats_block(0.001, true, &block) };
    unsafe {
        NSRunLoop::mainRunLoop().addTimer_forMode(&timer, NSRunLoopCommonModes);
    }
    struct TimerGuard(Retained<NSTimer>);
    impl Drop for TimerGuard {
        fn drop(&mut self) {
            self.0.invalidate();
        }
    }
    let _timer = TimerGuard(timer);
    let started = Instant::now();
    for index in 0..250 {
        controller.diagnostic_emit(
            "delta",
            json!({"text":format!("{} {index}","Streaming native response. ".repeat(index/20+1))}),
        )?;
    }
    let final_text = "Owned stream final: complete, persisted, visible. Готово 👋";
    controller.diagnostic_emit("message",json!({"role":"assistant","text":final_text,"citations":[{"title":"Final source","url":"https://example.com/final"}]}))?;
    controller.diagnostic_emit(
        "status",
        json!({"mode":"idle","detail":"stream-check-final-delivered"}),
    )?;
    let mut pump_count = 0;
    loop {
        ensure!(
            started.elapsed() < Duration::from_secs(15),
            "Stream delivery exceeded its bounded responsiveness allowance"
        );
        diagnostic_pump_messages();
        pump_count += 1;
        let until = objc2_foundation::NSDate::dateWithTimeIntervalSinceNow(0.003);
        NSRunLoop::mainRunLoop().runUntilDate(&until);
        let delivered = with_ui(|ui| {
            ui.main_chat
                .composer
                .setString(&NSString::from_str("owned input remains responsive"));
            ui.detail == "stream-check-final-delivered"
        })
        .unwrap_or(false);
        if delivered && pulses.load(std::sync::atomic::Ordering::Relaxed) >= 2 {
            break;
        }
    }
    let history = controller.history();
    let messages = history["messages"]
        .as_array()
        .ok_or_else(|| anyhow!("Chat history missing"))?;
    ensure!(
        messages.len() == 61 && messages.last().is_some_and(|m| m["text"] == final_text),
        "Final assistant message was not persisted after the delta flood"
    );
    let (paints, created, rows, retained, scroll_preserved, input_ok, visible_final) =
        with_ui(|ui| {
            let retained = pointers.iter().enumerate().all(|(i, p)| {
                ui.main_chat
                    .rows
                    .get(i)
                    .is_some_and(|row| Retained::as_ptr(&row.text) as usize == *p)
            });
            (
                ui.main_chat.paints + ui.island_chat.paints - before_paints,
                ui.main_chat.created_rows + ui.island_chat.created_rows - before_rows,
                ui.main_chat.rows.len(),
                retained,
                ui.main_chat.scroll.contentView().bounds().origin == scroll_origin,
                ui.main_chat.composer.string().to_string() == "owned input remains responsive",
                ui.main_chat
                    .rows
                    .last()
                    .is_some_and(|row| row.text.string().to_string().contains(final_text))
                    && ui
                        .island_chat
                        .rows
                        .last()
                        .is_some_and(|row| row.text.string().to_string().contains(final_text)),
            )
        })
        .ok_or_else(|| anyhow!("UI state unavailable after stream"))?;
    ensure!(
        paints <= 32,
        "Delta flood caused {paints} transcript paints instead of frame-coalesced updates"
    );
    ensure!(
        created <= 4 && retained,
        "Streaming recreated stable historical text views"
    );
    ensure!(
        rows == 61 && scroll_preserved && input_ok && visible_final,
        "Stream lost text, scroll position, or owned input responsiveness"
    );
    let report = json!({"outcome":"passed","deltas":250,"history_rows_before":60,"history_rows_after":rows,"transcript_paints":paints,"new_native_rows":created,"stable_rows_retained":retained,"final_assistant_persisted":true,"both_views_show_final":visible_final,"scroll_preserved":scroll_preserved,"owned_input_responsive":input_ok,"timer_pulses":pulses.load(std::sync::atomic::Ordering::Relaxed),"queue_pumps":pump_count,"elapsed_ms":started.elapsed().as_millis(),"network_used":false,"microphone_used":false,"global_input_events_posted":false});
    crate::storage::atomic_json(&directory.join("stream-report.json"), &report)?;
    Ok(report)
}
pub(crate) fn diagnostic_observation_task()
-> Result<tokio::task::JoinHandle<Result<crate::types::Snapshot>>> {
    let controller = CONTROLLER
        .get()
        .ok_or_else(|| anyhow!("Native diagnostic controller is unavailable"))?;
    let platform = controller.platform.clone();
    let context = crate::types::ToolContext {
        task_id: "isolated-production-screen-qa".into(),
        conversation_id: None,
        original_request:
            "Verify the disposable native fixture through the production observation path".into(),
        snapshot: None,
        ui: crate::bridge::UiBridge::channel().0,
        cancel: tokio_util::sync::CancellationToken::new(),
    };
    Ok(controller
        .runtime()
        .spawn(async move { crate::types::ToolBackend::observe(&*platform, &context).await }))
}

pub(crate) fn diagnostic_option_space() -> Value {
    match OptionSpaceHotkey::install() {
        Ok(_hotkey) => {
            json!({"outcome":"passed","registered":true,"global_input_events_posted":false})
        }
        Err(error) => {
            json!({"outcome":"inconclusive","reason":error.to_string(),"global_input_events_posted":false})
        }
    }
}
pub(crate) fn diagnostic_handoff(pid: i32, marker: &str) -> Result<Value> {
    let own = std::process::id() as i32;
    ensure!(pid != own, "Diagnostic child must be separate");
    let bundle = crate::platform::process_bundle(pid)
        .ok_or_else(|| anyhow!("Packaged child bundle identity is unavailable"))?;
    let task = format!("diagnostic-{marker}");
    let show = || -> Result<()> {
        with_ui(|ui| {
            ui.last_external_pid = Some(pid);
            ui.show_main(Page::Chat);
        })
        .ok_or_else(|| anyhow!("UI state is unavailable"))?;
        // Multiple copies of this signed bundle are deliberately running for
        // QA. Activate the exact parent PID rather than implicit bundle focus.
        let current = NSRunningApplication::currentApplication();
        ensure!(
            current.processIdentifier() == own,
            "Diagnostic parent identity changed"
        );
        #[allow(deprecated)]
        current.activateWithOptions(NSApplicationActivationOptions::ActivateIgnoringOtherApps);
        Ok(())
    };
    let wait_own = || -> Result<()> {
        let mtm =
            MainThreadMarker::new().ok_or_else(|| anyhow!("QA focus must run on main thread"))?;
        let app = NSApplication::sharedApplication(mtm);
        let start = Instant::now();
        while NSWorkspace::sharedWorkspace()
            .frontmostApplication()
            .map(|a| a.processIdentifier())
            != Some(own)
        {
            ensure!(
                start.elapsed() < Duration::from_secs(1),
                "Owned QA chat did not receive focus"
            );
            unsafe {
                let until = objc2_foundation::NSDate::dateWithTimeIntervalSinceNow(0.02);
                if let Some(event) = app.nextEventMatchingMask_untilDate_inMode_dequeue(
                    NSEventMask::Any,
                    Some(&until),
                    objc2_foundation::NSDefaultRunLoopMode,
                    true,
                ) {
                    app.sendEvent(&event);
                }
            }
        }
        Ok(())
    };
    show()?;
    wait_own()?;
    let ownership = with_ui(|ui| -> Result<Value> {
        let (tx, mut rx) = tokio::sync::oneshot::channel();
        ui.message(UiMessage {
            kind: "capture_begin".into(),
            payload: json!({}),
            reply: Some(tx),
            cancel: tokio_util::sync::CancellationToken::new(),
        });
        let captured = rx
            .try_recv()
            .map_err(|e| anyhow!(e))?
            .map_err(anyhow::Error::msg)?;
        ui.message(UiMessage {
            kind: "capture_end".into(),
            payload: json!({"restore":true}),
            reply: None,
            cancel: tokio_util::sync::CancellationToken::new(),
        });
        Ok(captured)
    })
    .ok_or_else(|| anyhow!("UI state is unavailable"))??;
    ensure!(
        ownership["owner_pid"] == pid,
        "Capture forgot the exact underlying child process"
    );
    show()?;
    wait_own()?;
    let payload = json!({"task_id":task,"target_pid":pid,"targetBundleID":bundle,"explicit":true,"allow_handoff":true,"allow_no_target":false});
    let first =
        with_ui(|ui| ui.begin_control(&payload, &tokio_util::sync::CancellationToken::new()))
            .unwrap()?;
    ensure!(
        first["status"] == "focus_handoff" && first["input_dispatched"] == false,
        "First owned focus handoff was not deferred without input"
    );
    show()?;
    wait_own()?;
    let second =
        with_ui(|ui| ui.begin_control(&payload, &tokio_util::sync::CancellationToken::new()))
            .unwrap()?;
    ensure!(
        second["status"] == "waiting_for_focus",
        "The same task forced a second focus handoff"
    );
    let hidden = with_ui(|ui| {
        ui.message(UiMessage {
            kind: "capture_begin".into(),
            payload: json!({}),
            reply: None,
            cancel: tokio_util::sync::CancellationToken::new(),
        });
        ui.message(UiMessage {
            kind: "capture_end".into(),
            payload: json!({"restore":true}),
            reply: None,
            cancel: tokio_util::sync::CancellationToken::new(),
        });
        !ui.main.isVisible() && !ui.island.isVisible()
    })
    .unwrap_or(false);
    ensure!(hidden, "Capture restored Doppiko above the control target");
    Ok(
        json!({"outcome":"passed","underlying_owner_retained":true,"one_own_focus_handoff":true,"no_input_during_handoff":true,"repeat_handoff_waits":true,"capture_does_not_resurrect_chat":true}),
    )
}

pub fn run(
    controller: Arc<AppController>,
    rx: Receiver<UiMessage>,
    hotkey_launch: bool,
) -> Result<()> {
    let mtm =
        MainThreadMarker::new().ok_or_else(|| anyhow!("AppKit must start on the main thread"))?;
    let arguments = std::env::args().collect::<Vec<_>>();
    if arguments.iter().any(|a| a == "--native-fixture") {
        return crate::platform::native_diagnostic(&arguments, controller.runtime()).unwrap();
    }
    let _ = CONTROLLER.set(controller.clone());
    let app = NSApplication::sharedApplication(mtm);
    app.setActivationPolicy(NSApplicationActivationPolicy::Regular);
    unsafe {
        app.setAppearance(NSAppearance::appearanceNamed(NSAppearanceNameDarkAqua).as_deref());
    }
    if let Some(path) = NSBundle::mainBundle().pathForResource_ofType(
        Some(&NSString::from_str("AppIcon")),
        Some(&NSString::from_str("icns")),
    ) {
        if let Some(icon) = NSImage::initWithContentsOfFile(NSImage::alloc(), &path) {
            unsafe {
                app.setApplicationIconImage(Some(&icon));
            }
        }
    }
    let partial = Delegate::alloc(mtm).set_ivars(());
    let delegate: Retained<Delegate> = unsafe { msg_send![super(partial), init] };
    let state = UiState::new(controller.clone(), rx, delegate.clone(), mtm, hotkey_launch)?;
    UI.with(|slot| *slot.borrow_mut() = Some(state));
    app.setDelegate(Some(ProtocolObject::from_ref(&*delegate)));
    if let Some(index) = arguments.iter().position(|a| a == "--stream-check") {
        let directory = arguments
            .get(index + 1)
            .filter(|p| !p.starts_with("--"))
            .ok_or_else(|| anyhow!("--stream-check requires an output directory"))?;
        app.finishLaunching();
        let result = diagnostic_stream_delivery(std::path::Path::new(directory));
        controller.shutdown();
        UI.with(|slot| {
            slot.borrow_mut().take();
        });
        result?;
        println!(
            "DOPPIKO_STREAM_CHECK_COMPLETE {}",
            std::path::Path::new(directory)
                .join("stream-report.json")
                .display()
        );
        return Ok(());
    }
    if arguments.iter().any(|a| a == "--native-check") {
        let result = crate::platform::native_diagnostic(&arguments, controller.runtime()).unwrap();
        controller.shutdown();
        UI.with(|slot| {
            slot.borrow_mut().take();
        });
        return result;
    }
    let arguments = std::env::args().collect::<Vec<_>>();
    if let Some(index) = arguments.iter().position(|a| a == "--snapshot") {
        let directory = arguments
            .get(index + 1)
            .filter(|p| !p.starts_with("--"))
            .ok_or_else(|| anyhow!("--snapshot requires an output directory"))?;
        app.finishLaunching();
        let result = with_ui(|ui| ui.snapshot_views(std::path::Path::new(directory)))
            .ok_or_else(|| anyhow!("The interface did not initialize"))?;
        controller.shutdown();
        UI.with(|slot| {
            slot.borrow_mut().take();
        });
        return result;
    }
    let _option_space = match OptionSpaceHotkey::install() {
        Ok(key) => Some(key),
        Err(error) => {
            eprintln!("Doppiko Option-Space: {error}");
            None
        }
    };
    let timer = unsafe {
        NSTimer::timerWithTimeInterval_target_selector_userInfo_repeats(
            1. / 30.,
            &delegate,
            sel!(tick:),
            None,
            true,
        )
    };
    unsafe {
        NSRunLoop::mainRunLoop().addTimer_forMode(&timer, NSRunLoopCommonModes);
    }
    let global = block2::RcBlock::new(|event: std::ptr::NonNull<NSEvent>| unsafe {
        let event = event.as_ref();
        if event.keyCode() == 53 && !crate::platform::event_is_ours(event) {
            if let Some(c) = CONTROLLER.get() {
                c.stop();
            }
        }
    });
    let global_monitor =
        NSEvent::addGlobalMonitorForEventsMatchingMask_handler(NSEventMask::KeyDown, &global);
    let local = block2::RcBlock::new(|event: std::ptr::NonNull<NSEvent>| -> *mut NSEvent {
        unsafe {
            let e = event.as_ref();
            if e.keyCode() == 53 && !crate::platform::event_is_ours(e) {
                if let Some(c) = CONTROLLER.get() {
                    c.stop();
                }
            }
            event.as_ptr()
        }
    });
    let local_monitor = unsafe {
        NSEvent::addLocalMonitorForEventsMatchingMask_handler(NSEventMask::KeyDown, &local)
    };
    let _entered = controller.runtime().enter();
    app.run();
    timer.invalidate();
    for monitor in [global_monitor, local_monitor].into_iter().flatten() {
        unsafe { NSEvent::removeMonitor(&monitor) }
    }
    controller.shutdown();
    UI.with(|slot| {
        slot.borrow_mut().take();
    });
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn island_top_anchor_and_notch_are_stable() {
        let screen = rect(-1920., -100., 1920., 1080.);
        let visible = rect(-1920., -100., 1920., 1056.);
        let idle = island_frame(screen, visible, 0., 24., false, false);
        let expanded = island_frame(screen, visible, 0., 24., true, true);
        assert_eq!(
            idle.origin.y + idle.size.height,
            expanded.origin.y + expanded.size.height
        );
        assert_eq!(
            idle.origin.x + idle.size.width / 2.,
            expanded.origin.x + expanded.size.width / 2.
        );
        let notch = island_frame(screen, visible, 32., 24., false, false);
        assert_eq!(notch.origin.y + notch.size.height, 945.);
    }
    #[test]
    fn top_edge_is_in_activation_region() {
        let screen = rect(0., 0., 1440., 900.);
        let band = activation_rect(screen, 0., 24.);
        assert!(contains_point(band, NSPoint::new(720., 900.)));
        assert!(!contains_point(band, NSPoint::new(100., 900.)));
    }
}
