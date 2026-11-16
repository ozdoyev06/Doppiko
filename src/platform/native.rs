//! Public macOS C APIs. Every create/copy reference is released locally;
//! only Rust-owned bytes, strings and geometry leave these functions.
#![allow(non_snake_case)]
use crate::{
    canvas::{Document, HEIGHT, Shape, WIDTH},
    types::{Point, Rect},
};
use anyhow::{Result, bail, ensure};
use serde_json::{Value, json};
use std::{
    ffi::{CString, c_char, c_void},
    ptr,
    time::Instant,
};

pub type CF = *const c_void;
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct P {
    pub x: f64,
    pub y: f64,
}
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct S {
    pub width: f64,
    pub height: f64,
}
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct R {
    pub origin: P,
    pub size: S,
}
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Range {
    pub location: isize,
    pub length: isize,
}
impl From<Point> for P {
    fn from(p: Point) -> Self {
        Self { x: p.x, y: p.y }
    }
}
impl From<P> for Point {
    fn from(p: P) -> Self {
        Self { x: p.x, y: p.y }
    }
}
impl From<Rect> for R {
    fn from(r: Rect) -> Self {
        Self {
            origin: P { x: r.x, y: r.y },
            size: S {
                width: r.width,
                height: r.height,
            },
        }
    }
}
impl From<R> for Rect {
    fn from(r: R) -> Self {
        Self {
            x: r.origin.x,
            y: r.origin.y,
            width: r.size.width,
            height: r.size.height,
        }
    }
}
pub struct Owned(pub CF);
impl Owned {
    pub fn new(p: CF, what: &str) -> Result<Self> {
        ensure!(!p.is_null(), "Unable to create {what}");
        Ok(Self(p))
    }
}
impl Drop for Owned {
    fn drop(&mut self) {
        unsafe {
            if !self.0.is_null() {
                CFRelease(self.0)
            }
        }
    }
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    pub fn CFRelease(p: CF);
    pub fn CFRetain(p: CF) -> CF;
    fn CFGetTypeID(p: CF) -> usize;
    fn CFHash(p: CF) -> usize;
    fn CFEqual(a: CF, b: CF) -> bool;
    fn CFStringGetTypeID() -> usize;
    fn CFBooleanGetTypeID() -> usize;
    fn CFNumberGetTypeID() -> usize;
    fn CFStringCreateWithCString(allocator: CF, text: *const c_char, encoding: u32) -> CF;
    fn CFStringGetLength(s: CF) -> isize;
    fn CFStringGetMaximumSizeForEncoding(length: isize, encoding: u32) -> isize;
    fn CFStringGetCString(s: CF, buffer: *mut c_char, size: isize, encoding: u32) -> bool;
    fn CFBooleanGetValue(value: CF) -> bool;
    fn CFNumberGetValue(value: CF, kind: isize, out: *mut c_void) -> bool;
    fn CFNumberCreate(allocator: CF, kind: isize, value: *const c_void) -> CF;
    fn CFDictionaryGetValue(dictionary: CF, key: CF) -> CF;
    fn CFDictionaryCreate(
        allocator: CF,
        keys: *const CF,
        values: *const CF,
        count: isize,
        key_callbacks: CF,
        value_callbacks: CF,
    ) -> CF;
    fn CFArrayGetTypeID() -> usize;
    fn CFArrayGetCount(array: CF) -> isize;
    fn CFArrayGetValueAtIndex(array: CF, index: isize) -> CF;
    fn CFDataCreateMutable(allocator: CF, capacity: isize) -> CF;
    fn CFDataGetLength(data: CF) -> isize;
    fn CFDataGetBytePtr(data: CF) -> *const u8;
    static kCFBooleanTrue: CF;
}
#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    pub fn CGPreflightScreenCaptureAccess() -> bool;
    pub fn CGRequestScreenCaptureAccess() -> bool;
    pub fn CGPreflightPostEventAccess() -> bool;
    pub fn CGMainDisplayID() -> u32;
    pub fn CGDisplayBounds(display: u32) -> R;
    fn CGDisplayIsAsleep(display: u32) -> u32;
    fn CGGetActiveDisplayList(max: u32, displays: *mut u32, count: *mut u32) -> i32;
    fn CGGetDisplaysWithPoint(point: P, max: u32, displays: *mut u32, count: *mut u32) -> i32;
    fn CGDisplayCreateImage(display: u32) -> CF;
    fn CGImageGetWidth(image: CF) -> usize;
    fn CGImageGetHeight(image: CF) -> usize;
    fn CGImageCreateWithImageInRect(image: CF, rect: R) -> CF;
    fn CGColorSpaceCreateWithName(name: CF) -> CF;
    fn CGColorCreate(space: CF, components: *const f64) -> CF;
    fn CGPathCreateWithRect(rect: R, transform: CF) -> CF;
    static kCGColorSpaceSRGB: CF;
    fn CGBitmapContextCreate(
        data: *mut c_void,
        width: usize,
        height: usize,
        bits: usize,
        stride: usize,
        color: CF,
        info: u32,
    ) -> CF;
    fn CGBitmapContextCreateImage(context: CF) -> CF;
    pub fn CGContextRelease(context: CF);
    pub fn CGContextSaveGState(context: CF);
    pub fn CGContextRestoreGState(context: CF);
    pub fn CGContextTranslateCTM(context: CF, x: f64, y: f64);
    pub fn CGContextScaleCTM(context: CF, x: f64, y: f64);
    pub fn CGContextSetRGBFillColor(context: CF, r: f64, g: f64, b: f64, a: f64);
    pub fn CGContextSetRGBStrokeColor(context: CF, r: f64, g: f64, b: f64, a: f64);
    pub fn CGContextFillRect(context: CF, rect: R);
    pub fn CGContextClipToRect(context: CF, rect: R);
    pub fn CGContextSetLineWidth(context: CF, width: f64);
    pub fn CGContextSetLineCap(context: CF, cap: i32);
    pub fn CGContextSetLineJoin(context: CF, join: i32);
    pub fn CGContextBeginPath(context: CF);
    pub fn CGContextMoveToPoint(context: CF, x: f64, y: f64);
    pub fn CGContextAddLineToPoint(context: CF, x: f64, y: f64);
    pub fn CGContextClosePath(context: CF);
    pub fn CGContextAddRect(context: CF, rect: R);
    pub fn CGContextAddEllipseInRect(context: CF, rect: R);
    pub fn CGContextDrawPath(context: CF, mode: i32);
    pub fn CGContextSetTextPosition(context: CF, x: f64, y: f64);
    fn CGContextDrawImage(context: CF, rect: R, image: CF);
    fn CGContextSetInterpolationQuality(context: CF, quality: i32);
    fn CGSessionCopyCurrentDictionary() -> CF;
    pub fn CGEventCreate(source: CF) -> CF;
    pub fn CGEventGetLocation(event: CF) -> P;
    fn CGEventCreateMouseEvent(source: CF, kind: u32, point: P, button: u32) -> CF;
    fn CGEventCreateKeyboardEvent(source: CF, key: u16, down: bool) -> CF;
    fn CGEventCreateScrollWheelEvent2(
        source: CF,
        units: u32,
        wheels: u32,
        y: i32,
        x: i32,
        z: i32,
    ) -> CF;
    pub fn CGEventSetIntegerValueField(event: CF, field: u32, value: i64);
    pub fn CGEventGetIntegerValueField(event: CF, field: u32) -> i64;
    pub fn CGEventSetFlags(event: CF, flags: u64);
    fn CGEventKeyboardSetUnicodeString(event: CF, len: usize, string: *const u16);
    pub fn CGEventPost(tap: u32, event: CF);
    pub fn CGEventPostToPid(pid: i32, event: CF);
    pub fn CGEventSourceKeyState(state: i32, key: u16) -> bool;
    pub fn CGEventSourceButtonState(state: i32, button: u32) -> bool;
    pub fn CGEventSourceFlagsState(state: i32) -> u64;
    fn CGWindowListCopyWindowInfo(options: u32, relative: u32) -> CF;
    fn CGWindowListCreateImage(rect: R, options: u32, window: u32, image_options: u32) -> CF;
    fn CGRectMakeWithDictionaryRepresentation(dictionary: CF, rect: *mut R) -> bool;
    static kCGWindowOwnerPID: CF;
    static kCGWindowNumber: CF;
    static kCGWindowBounds: CF;
    static kCGWindowAlpha: CF;
    static kCGWindowLayer: CF;
}
#[link(name = "ImageIO", kind = "framework")]
unsafe extern "C" {
    fn CGImageDestinationCreateWithData(data: CF, kind: CF, count: usize, options: CF) -> CF;
    fn CGImageDestinationAddImage(destination: CF, image: CF, properties: CF);
    fn CGImageDestinationFinalize(destination: CF) -> bool;
}
#[link(name = "CoreText", kind = "framework")]
unsafe extern "C" {
    fn CTFontCreateWithName(name: CF, size: f64, matrix: CF) -> CF;
    fn CTLineCreateWithAttributedString(string: CF) -> CF;
    fn CTLineDraw(line: CF, context: CF);
    fn CTFramesetterCreateWithAttributedString(string: CF) -> CF;
    fn CTFramesetterCreateFrame(framesetter: CF, range: Range, path: CF, attributes: CF) -> CF;
    fn CTFrameDraw(frame: CF, context: CF);
    static kCTFontAttributeName: CF;
    static kCTForegroundColorFromContextAttributeName: CF;
    static kCTStrokeWidthAttributeName: CF;
    static kCTStrokeColorAttributeName: CF;
}
#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFAttributedStringCreate(allocator: CF, string: CF, attributes: CF) -> CF;
}
#[link(name = "ApplicationServices", kind = "framework")]
unsafe extern "C" {
    pub fn AXIsProcessTrusted() -> bool;
    fn AXIsProcessTrustedWithOptions(options: CF) -> bool;
    static kAXTrustedCheckOptionPrompt: CF;
    fn AXUIElementCreateSystemWide() -> CF;
    fn AXUIElementCreateApplication(pid: i32) -> CF;
    fn AXUIElementCopyAttributeValue(element: CF, attribute: CF, out: *mut CF) -> i32;
    fn AXUIElementSetAttributeValue(element: CF, attribute: CF, value: CF) -> i32;
    fn AXUIElementCopyActionNames(element: CF, out: *mut CF) -> i32;
    fn AXUIElementPerformAction(element: CF, action: CF) -> i32;
    fn AXUIElementCopyElementAtPosition(element: CF, x: f32, y: f32, out: *mut CF) -> i32;
    fn AXUIElementSetMessagingTimeout(element: CF, timeout: f32) -> i32;
    fn AXUIElementGetPid(element: CF, out: *mut i32) -> i32;
    fn AXUIElementIsAttributeSettable(element: CF, key: CF, out: *mut u8) -> i32;
    fn AXValueGetValue(value: CF, kind: u32, out: *mut c_void) -> bool;
}

pub fn string(s: &str) -> Result<Owned> {
    let s = CString::new(s)?;
    Owned::new(
        unsafe { CFStringCreateWithCString(ptr::null(), s.as_ptr(), 0x08000100) },
        "CFString",
    )
}
pub fn text(value: CF) -> Option<String> {
    unsafe {
        if value.is_null() || CFGetTypeID(value) != CFStringGetTypeID() {
            return None;
        }
        let size = CFStringGetMaximumSizeForEncoding(CFStringGetLength(value), 0x08000100)
            .min(1_000_000)
            + 1;
        if size <= 0 {
            return None;
        }
        let mut bytes = vec![0u8; size as usize];
        if !CFStringGetCString(value, bytes.as_mut_ptr().cast(), size, 0x08000100) {
            return None;
        }
        let len = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
        Some(String::from_utf8_lossy(&bytes[..len]).into_owned())
    }
}
fn integer(value: CF) -> Option<i64> {
    unsafe {
        if value.is_null() {
            return None;
        }
        if CFGetTypeID(value) == CFBooleanGetTypeID() {
            return Some(CFBooleanGetValue(value) as i64);
        }
        if CFGetTypeID(value) != CFNumberGetTypeID() {
            return None;
        }
        let mut n = 0i64;
        CFNumberGetValue(value, 4, (&mut n as *mut i64).cast()).then_some(n)
    }
}
fn double(value: CF) -> Option<f64> {
    unsafe {
        if value.is_null() || CFGetTypeID(value) != CFNumberGetTypeID() {
            return None;
        }
        let mut n = 0.;
        CFNumberGetValue(value, 13, (&mut n as *mut f64).cast()).then_some(n)
    }
}
fn dictionary(pairs: &[(CF, CF)]) -> Result<Owned> {
    let keys: Vec<_> = pairs.iter().map(|p| p.0).collect();
    let vals: Vec<_> = pairs.iter().map(|p| p.1).collect();
    Owned::new(
        unsafe {
            CFDictionaryCreate(
                ptr::null(),
                keys.as_ptr(),
                vals.as_ptr(),
                pairs.len() as isize,
                ptr::null(),
                ptr::null(),
            )
        },
        "dictionary",
    )
}
pub fn locked() -> bool {
    unsafe {
        let Ok(d) = Owned::new(CGSessionCopyCurrentDictionary(), "session") else {
            return true;
        };
        let Ok(key) = string("CGSSessionScreenIsLocked") else {
            return true;
        };
        integer(CFDictionaryGetValue(d.0, key.0)) == Some(1)
    }
}
pub fn request_accessibility() -> bool {
    unsafe {
        dictionary(&[(kAXTrustedCheckOptionPrompt, kCFBooleanTrue)])
            .map(|d| AXIsProcessTrustedWithOptions(d.0))
            .unwrap_or(false)
    }
}
pub fn pointer() -> Point {
    unsafe {
        Owned::new(CGEventCreate(ptr::null()), "pointer event")
            .map(|e| CGEventGetLocation(e.0).into())
            .unwrap_or_default()
    }
}
pub fn displays() -> Vec<Rect> {
    unsafe {
        let mut ids = [0u32; 32];
        let mut n = 0;
        CGGetActiveDisplayList(32, ids.as_mut_ptr(), &mut n);
        ids[..n.min(32) as usize]
            .iter()
            .map(|&id| CGDisplayBounds(id).into())
            .collect()
    }
}
pub fn main_height() -> f64 {
    unsafe { CGDisplayBounds(CGMainDisplayID()).size.height }
}
pub fn display_at(point: Point) -> (u32, Rect) {
    unsafe {
        let mut id = CGMainDisplayID();
        let mut n = 0;
        CGGetDisplaysWithPoint(point.into(), 1, &mut id, &mut n);
        (id, CGDisplayBounds(id).into())
    }
}

struct Bitmap(CF);
impl Drop for Bitmap {
    fn drop(&mut self) {
        unsafe { CGContextRelease(self.0) }
    }
}
fn bitmap(width: u32, height: u32) -> Result<Bitmap> {
    unsafe {
        let color = Owned::new(
            CGColorSpaceCreateWithName(kCGColorSpaceSRGB),
            "sRGB color space",
        )?;
        let p = CGBitmapContextCreate(
            ptr::null_mut(),
            width as usize,
            height as usize,
            8,
            width as usize * 4,
            color.0,
            1,
        );
        ensure!(!p.is_null(), "Unable to allocate image bitmap");
        Ok(Bitmap(p))
    }
}
fn encode(image: CF, png: bool) -> Result<Vec<u8>> {
    unsafe {
        let data = Owned::new(CFDataCreateMutable(ptr::null(), 0), "image bytes")?;
        let kind = string(if png { "public.png" } else { "public.jpeg" })?;
        let dest = Owned::new(
            CGImageDestinationCreateWithData(data.0, kind.0, 1, ptr::null()),
            "image encoder",
        )?;
        let key = string("kCGImageDestinationLossyCompressionQuality")?;
        let quality = 0.68f64;
        let value = Owned::new(
            CFNumberCreate(ptr::null(), 13, (&quality as *const f64).cast()),
            "quality",
        )?;
        let options = dictionary(&[(key.0, value.0)])?;
        CGImageDestinationAddImage(dest.0, image, if png { ptr::null() } else { options.0 });
        ensure!(CGImageDestinationFinalize(dest.0), "Image encoding failed");
        Ok(
            std::slice::from_raw_parts(CFDataGetBytePtr(data.0), CFDataGetLength(data.0) as usize)
                .to_vec(),
        )
    }
}
pub struct Capture {
    pub bytes: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub bounds: Rect,
    pub cursor: Point,
    pub crops: Vec<Vec<u8>>,
}
pub fn capture(regions: &[Rect]) -> Result<Capture> {
    unsafe {
        ensure!(
            CGPreflightScreenCaptureAccess(),
            "Allow Screen Recording for Doppiko in macOS Settings"
        );
        ensure!(!locked(), "Mac is locked; no screenshot was captured");
        let cursor = pointer();
        let (id, bounds) = display_at(cursor);
        ensure!(CGDisplayIsAsleep(id) == 0, "Mac display is asleep");
        let original = Owned::new(CGDisplayCreateImage(id), "screen image")?;
        let ow = CGImageGetWidth(original.0) as f64;
        let oh = CGImageGetHeight(original.0) as f64;
        let factor = (1280. / ow.max(oh)).min(1.);
        let width = (ow * factor).round().max(1.) as u32;
        let height = (oh * factor).round().max(1.) as u32;
        let context = bitmap(width, height)?;
        CGContextSetInterpolationQuality(context.0, 3);
        CGContextDrawImage(
            context.0,
            Rect {
                x: 0.,
                y: 0.,
                width: width as f64,
                height: height as f64,
            }
            .into(),
            original.0,
        );
        let image = Owned::new(CGBitmapContextCreateImage(context.0), "scaled screenshot")?;
        let mut crops = vec![];
        for region in regions.iter().take(2) {
            let pad = 30.;
            let x = (region.x - pad - bounds.x).max(0.);
            let y = (region.y - pad - bounds.y).max(0.);
            let w = (region.width + pad * 2.).max(100.).min(bounds.width - x);
            let h = (region.height + pad * 2.).max(100.).min(bounds.height - y);
            if w <= 0. || h <= 0. {
                continue;
            }
            let crop = Owned::new(
                CGImageCreateWithImageInRect(
                    original.0,
                    Rect {
                        x: x / bounds.width * ow,
                        y: y / bounds.height * oh,
                        width: w / bounds.width * ow,
                        height: h / bounds.height * oh,
                    }
                    .into(),
                ),
                "gesture crop",
            )?;
            let scale = (768. / (w / bounds.width * ow).max(h / bounds.height * oh)).min(1.);
            let cw = (w / bounds.width * ow * scale).round().max(1.) as u32;
            let ch = (h / bounds.height * oh * scale).round().max(1.) as u32;
            let ctx = bitmap(cw, ch)?;
            CGContextSetInterpolationQuality(ctx.0, 3);
            CGContextDrawImage(
                ctx.0,
                Rect {
                    x: 0.,
                    y: 0.,
                    width: cw as f64,
                    height: ch as f64,
                }
                .into(),
                crop.0,
            );
            let img = Owned::new(CGBitmapContextCreateImage(ctx.0), "gesture crop image")?;
            crops.push(encode(img.0, false)?);
        }
        Ok(Capture {
            bytes: encode(image.0, false)?,
            width,
            height,
            bounds,
            cursor,
            crops,
        })
    }
}

pub fn render_canvas(doc: &Document) -> Result<Vec<u8>> {
    unsafe {
        let context = bitmap(WIDTH, HEIGHT)?;
        let c = context.0;
        CGContextTranslateCTM(c, 0., HEIGHT as f64);
        CGContextScaleCTM(c, 1., -1.);
        CGContextSetRGBFillColor(c, 1., 1., 1., 1.);
        CGContextFillRect(
            c,
            Rect {
                x: 0.,
                y: 0.,
                width: WIDTH as f64,
                height: HEIGHT as f64,
            }
            .into(),
        );
        for shape in &doc.shapes {
            draw_shape(c, shape)?;
        }
        let image = Owned::new(CGBitmapContextCreateImage(c), "canvas image")?;
        encode(image.0, true)
    }
}
unsafe fn draw_shape(c: CF, s: &Shape) -> Result<()> {
    unsafe {
        CGContextSaveGState(c);
        CGContextClipToRect(
            c,
            Rect {
                x: 0.,
                y: 0.,
                width: WIDTH as f64,
                height: HEIGHT as f64,
            }
            .into(),
        );
        let fill = s.fill.unwrap_or([0., 0., 0.]);
        let stroke = s.stroke.unwrap_or([0., 0., 0.]);
        CGContextSetRGBFillColor(
            c,
            fill[0],
            fill[1],
            fill[2],
            if s.fill.is_some() { 1. } else { 0. },
        );
        CGContextSetRGBStrokeColor(c, stroke[0], stroke[1], stroke[2], 1.);
        CGContextSetLineWidth(c, s.stroke_width);
        CGContextSetLineCap(c, 1);
        CGContextSetLineJoin(c, 1);
        if s.kind == "text" {
            let font_name = string(".AppleSystemUIFont")?;
            let font = Owned::new(
                CTFontCreateWithName(font_name.0, s.font_size, ptr::null()),
                "canvas font",
            )?;
            let mut attributes = vec![
                (kCTFontAttributeName, font.0),
                (kCTForegroundColorFromContextAttributeName, kCFBooleanTrue),
            ];
            let mut retained = vec![];
            if s.stroke.is_some() {
                let amount =
                    s.stroke_width / s.font_size * 100. * if s.fill.is_some() { -1. } else { 1. };
                let width = Owned::new(
                    CFNumberCreate(ptr::null(), 13, (&amount as *const f64).cast()),
                    "text stroke width",
                )?;
                let space = Owned::new(
                    CGColorSpaceCreateWithName(kCGColorSpaceSRGB),
                    "text color space",
                )?;
                let components = [stroke[0], stroke[1], stroke[2], 1.];
                let color = Owned::new(
                    CGColorCreate(space.0, components.as_ptr()),
                    "text stroke color",
                )?;
                attributes.push((kCTStrokeWidthAttributeName, width.0));
                attributes.push((kCTStrokeColorAttributeName, color.0));
                retained.extend([width, space, color]);
            }
            let attrs = dictionary(&attributes)?;
            draw_text_frame(c, &s.text, s.x, s.y, s.width, s.height, attrs.0)?;
        } else {
            CGContextBeginPath(c);
            let r = Rect {
                x: s.x,
                y: s.y,
                width: s.width,
                height: s.height,
            }
            .into();
            match s.kind.as_str() {
                "rect" => CGContextAddRect(c, r),
                "ellipse" => CGContextAddEllipseInRect(c, r),
                _ => {
                    if let Some(p) = s.points.first() {
                        CGContextMoveToPoint(c, p.x, p.y);
                        for p in s.points.iter().skip(1) {
                            CGContextAddLineToPoint(c, p.x, p.y)
                        }
                        if s.closed {
                            CGContextClosePath(c)
                        }
                    }
                }
            }
            CGContextDrawPath(
                c,
                match (s.fill.is_some(), s.stroke.is_some()) {
                    (true, true) => 3,
                    (true, false) => 0,
                    _ => 2,
                },
            );
        }
        CGContextRestoreGState(c);
        Ok(())
    }
}

unsafe fn draw_text_frame(
    c: CF,
    text: &str,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    attributes: CF,
) -> Result<()> {
    unsafe {
        let text = string(text)?;
        let attributed = Owned::new(
            CFAttributedStringCreate(ptr::null(), text.0, attributes),
            "native text",
        )?;
        let setter = Owned::new(
            CTFramesetterCreateWithAttributedString(attributed.0),
            "text framesetter",
        )?;
        let path = Owned::new(
            CGPathCreateWithRect(
                Rect {
                    x: 0.,
                    y: 0.,
                    width,
                    height,
                }
                .into(),
                ptr::null(),
            ),
            "text bounds",
        )?;
        let frame = Owned::new(
            CTFramesetterCreateFrame(
                setter.0,
                Range {
                    location: 0,
                    length: 0,
                },
                path.0,
                ptr::null(),
            ),
            "text frame",
        )?;
        CGContextSaveGState(c);
        CGContextTranslateCTM(c, x, y + height);
        CGContextScaleCTM(c, 1., -1.);
        CTFrameDraw(frame.0, c);
        CGContextRestoreGState(c);
        Ok(())
    }
}
pub unsafe fn draw_caption(c: CF, text: &str, x: f64, y: f64) -> Result<()> {
    unsafe {
        let width = (text.chars().count() as f64 * 7.5).clamp(80., 300.);
        let height = if width >= 300. { 48. } else { 28. };
        CGContextSetRGBFillColor(c, 0.08, 0.08, 0.09, 0.94);
        CGContextFillRect(
            c,
            Rect {
                x,
                y: y - 5.,
                width: width + 20.,
                height: height + 10.,
            }
            .into(),
        );
        CGContextSetRGBFillColor(c, 1., 1., 1., 1.);
        let name = string(".AppleSystemUIFont")?;
        let font = Owned::new(
            CTFontCreateWithName(name.0, 14., ptr::null()),
            "caption font",
        )?;
        let attrs = dictionary(&[
            (kCTFontAttributeName, font.0),
            (kCTForegroundColorFromContextAttributeName, kCFBooleanTrue),
        ])?;
        draw_text_frame(c, text, x + 10., y, width, height, attrs.0)
    }
}

pub const EVENT_TAG: i64 = 0x444f5050494b4f;
fn tag(event: CF) {
    unsafe { CGEventSetIntegerValueField(event, 42, EVENT_TAG) }
}
pub fn post_mouse(kind: u32, point: Point, button: u32, count: i64) -> Result<()> {
    unsafe {
        let e = Owned::new(
            CGEventCreateMouseEvent(ptr::null(), kind, point.into(), button),
            "mouse event",
        )?;
        tag(e.0);
        CGEventSetIntegerValueField(e.0, 1, count);
        CGEventPost(0, e.0);
        Ok(())
    }
}
pub fn post_key(code: u16, down: bool, flags: u64, pid: Option<i32>) -> Result<()> {
    unsafe {
        let e = Owned::new(
            CGEventCreateKeyboardEvent(ptr::null(), code, down),
            "keyboard event",
        )?;
        tag(e.0);
        CGEventSetFlags(e.0, flags);
        if let Some(pid) = pid {
            CGEventPostToPid(pid, e.0)
        } else {
            CGEventPost(0, e.0)
        }
        Ok(())
    }
}
pub fn post_text(text: &str) -> Result<()> {
    unsafe {
        let units: Vec<u16> = text.encode_utf16().collect();
        for down in [true, false] {
            let e = Owned::new(
                CGEventCreateKeyboardEvent(ptr::null(), 0, down),
                "text event",
            )?;
            tag(e.0);
            CGEventSetFlags(e.0, 0);
            CGEventKeyboardSetUnicodeString(e.0, units.len(), units.as_ptr());
            CGEventPost(0, e.0)
        }
        Ok(())
    }
}
pub fn scroll(dx: i32, dy: i32) -> Result<()> {
    unsafe {
        let e = Owned::new(
            CGEventCreateScrollWheelEvent2(ptr::null(), 0, 2, -dy, -dx, 0),
            "scroll event",
        )?;
        tag(e.0);
        CGEventPost(0, e.0);
        Ok(())
    }
}
pub fn physical_keys() -> Vec<u16> {
    (0..128)
        .filter(|&code| unsafe { CGEventSourceKeyState(1, code) })
        .collect()
}
pub fn physical_buttons() -> bool {
    (0..3).any(|b| unsafe { CGEventSourceButtonState(1, b) })
}

fn ax_get(element: CF, key: &str) -> Option<Owned> {
    let key = string(key).ok()?;
    let mut out = ptr::null();
    let status = unsafe { AXUIElementCopyAttributeValue(element, key.0, &mut out) };
    if status == 0 && !out.is_null() {
        Some(Owned(out))
    } else {
        None
    }
}
// Unsupported/no-value are normal optional attributes. Timeouts and permission
// failures must not be mistaken for an unprotected target.
fn ax_optional(element: CF, key: &str) -> Result<Option<Owned>> {
    let key = string(key)?;
    let mut out = ptr::null();
    let status = unsafe { AXUIElementCopyAttributeValue(element, key.0, &mut out) };
    if status == 0 {
        return Ok((!out.is_null()).then(|| Owned(out)));
    }
    if !out.is_null() {
        unsafe { CFRelease(out) }
    }
    ensure!(
        status == -25205 || status == -25212,
        "Native target could not be verified"
    );
    Ok(None)
}
fn ax_string(element: CF, key: &str) -> Option<String> {
    ax_get(element, key).and_then(|v| text(v.0))
}
fn ax_bool(element: CF, key: &str) -> Option<bool> {
    ax_get(element, key)
        .and_then(|v| integer(v.0))
        .map(|n| n != 0)
}
fn ax_pid(element: CF) -> i32 {
    let mut pid = 0;
    unsafe { AXUIElementGetPid(element, &mut pid) };
    pid
}
fn ax_actions(element: CF) -> Vec<String> {
    unsafe {
        let mut out = ptr::null();
        if AXUIElementCopyActionNames(element, &mut out) != 0 || out.is_null() {
            return vec![];
        }
        let array = Owned(out);
        if CFGetTypeID(array.0) != CFArrayGetTypeID() {
            return vec![];
        }
        (0..CFArrayGetCount(array.0).min(64))
            .filter_map(|i| text(CFArrayGetValueAtIndex(array.0, i)))
            .collect()
    }
}
fn ax_rect(element: CF) -> Rect {
    unsafe {
        let mut p = P::default();
        let mut s = S::default();
        if let Some(v) = ax_get(element, "AXPosition") {
            AXValueGetValue(v.0, 1, (&mut p as *mut P).cast());
        }
        if let Some(v) = ax_get(element, "AXSize") {
            AXValueGetValue(v.0, 2, (&mut s as *mut S).cast());
        }
        R { origin: p, size: s }.into()
    }
}
fn ax_safe(element: CF) -> bool {
    unsafe {
        let mut current = Some(Owned(CFRetain(element)));
        for _ in 0..12 {
            let Some(node) = current else { return false };
            let _ = AXUIElementSetMessagingTimeout(node.0, 0.04);
            let Some(role) = ax_string(node.0, "AXRole").filter(|s| !s.is_empty()) else {
                return false;
            };
            let sub = match ax_optional(node.0, "AXSubrole") {
                Ok(Some(v)) => match text(v.0) {
                    Some(s) => s,
                    None => return false,
                },
                Ok(None) => String::new(),
                Err(_) => return false,
            };
            let protected = match ax_optional(node.0, "AXContainsProtectedContent") {
                Ok(Some(v)) => match integer(v.0) {
                    Some(n) => n != 0,
                    None => return false,
                },
                Ok(None) => false,
                Err(_) => return false,
            };
            if role == "AXSecureTextField" || sub.to_lowercase().contains("secure") || protected {
                return false;
            }
            if role == "AXWindow" || role == "AXApplication" {
                return true;
            }
            current = ax_get(node.0, "AXParent");
        }
        false
    }
}
pub fn frontmost_pid() -> Option<i32> {
    // NSWorkspace/NSRunningApplication are documented thread-safe information
    // APIs. Keep their references local; windows/views never leave main thread.
    objc2::rc::autoreleasepool(|_| {
        objc2_app_kit::NSWorkspace::sharedWorkspace()
            .frontmostApplication()
            .map(|a| a.processIdentifier())
    })
}
pub fn process_bundle(pid: i32) -> Option<String> {
    if pid <= 0 {
        return None;
    }
    let (bundle, _) = app_identity(pid);
    (!bundle.is_empty()).then_some(bundle)
}
fn app_identity(pid: i32) -> (String, String) {
    objc2::rc::autoreleasepool(|_| {
        let app = objc2_app_kit::NSRunningApplication::runningApplicationWithProcessIdentifier(pid);
        let bundle = app
            .as_ref()
            .and_then(|a| a.bundleIdentifier())
            .map(|s| s.to_string())
            .unwrap_or_default();
        let name = app
            .and_then(|a| a.localizedName())
            .map(|s| s.to_string())
            .unwrap_or_default();
        (bundle, name)
    })
}
pub fn credential_label(value: &str) -> bool {
    let s = value.to_lowercase();
    [
        "password",
        "passcode",
        "api key",
        "apikey",
        "access token",
        "secret key",
        "private key",
        "credit card",
        "пароль",
        "токен",
        "секретный ключ",
    ]
    .iter()
    .any(|word| s.contains(word))
}
pub fn contains_secret(value: &str) -> bool {
    value.contains("-----BEGIN ") && value.contains("PRIVATE KEY-----")
        || value
            .split_whitespace()
            .collect::<Vec<_>>()
            .windows(2)
            .any(|pair| pair[0].eq_ignore_ascii_case("Bearer") && pair[1].len() > 16)
        || value.split_whitespace().any(|token| {
            (token.starts_with("sk-") && token.len() > 20)
                || (token.starts_with("Bearer") && token.len() > 24)
        })
}
pub fn focused_text() -> Result<Value> {
    unsafe {
        ensure!(AXIsProcessTrusted(), "Allow Accessibility for Doppiko");
        let system = Owned::new(AXUIElementCreateSystemWide(), "AX system")?;
        AXUIElementSetMessagingTimeout(system.0, 0.06);
        let element = ax_get(system.0, "AXFocusedUIElement")
            .ok_or_else(|| anyhow::anyhow!("No readable focused field"))?;
        AXUIElementSetMessagingTimeout(element.0, 0.06);
        ensure!(
            ax_safe(element.0),
            "Protected or unverifiable fields are excluded"
        );
        let pid = ax_pid(element.0);
        ensure!(
            pid != std::process::id() as i32,
            "Doppiko's own settings and credential fields are excluded"
        );
        let identifier = ax_string(element.0, "AXIdentifier").unwrap_or_default();
        let label = ax_string(element.0, "AXDescription")
            .or_else(|| ax_string(element.0, "AXTitle"))
            .unwrap_or_default();
        ensure!(
            !credential_label(&identifier) && !credential_label(&label),
            "Credential fields are excluded"
        );
        let role = ax_string(element.0, "AXRole").unwrap_or_default();
        ensure!(
            ["AXTextField", "AXTextArea", "AXComboBox"].contains(&role.as_str()),
            "Focused control is not an editable field"
        );
        let value = ax_string(element.0, "AXValue")
            .ok_or_else(|| anyhow::anyhow!("Focused field does not expose complete text"))?;
        ensure!(!contains_secret(&value), "Credential content is excluded");
        ensure!(
            value.len() <= 96_000,
            "Field is too large for an exact automatic checkpoint; no edit was sent"
        );
        let window = ax_get(element.0, "AXWindow");
        let window_title = window
            .as_ref()
            .and_then(|w| ax_string(w.0, "AXTitle"))
            .unwrap_or_default();
        let mut range = Range::default();
        let has_range = ax_get(element.0, "AXSelectedTextRange")
            .map(|v| AXValueGetValue(v.0, 4, (&mut range as *mut Range).cast()))
            .unwrap_or(false);
        let still = ax_get(system.0, "AXFocusedUIElement")
            .ok_or_else(|| anyhow::anyhow!("Focus changed while observing field"))?;
        ensure!(
            frontmost_pid() == Some(pid) && CFEqual(element.0, still.0),
            "Focus changed while observing field"
        );
        let (bundle, name) = app_identity(pid);
        Ok(
            json!({"pid":pid,"role":role,"identifier":identifier,"label":label,"ax_runtime_id":CFHash(element.0),"bundle_id":bundle,"app_name":name,"window_title":window_title,
        "bounds":ax_rect(element.0),"value":value,"complete":true,"selected_text":ax_string(element.0,"AXSelectedText"),
        "selection":if has_range{json!({"location":range.location,"length":range.length})}else{Value::Null}}),
        )
    }
}
pub fn same_field(a: &Value, b: &Value) -> bool {
    if a["legacy"] == true {
        if a["bundle_id"] != b["bundle_id"]
            || a["role"] != b["role"]
            || a["window_title"] != b["window_title"]
        {
            return false;
        }
        let id = a["identifier"].as_str().unwrap_or("");
        if id.is_empty() {
            return false;
        }
        if id.starts_with("ax-runtime:") {
            return id
                == format!(
                    "ax-runtime:{}:{}",
                    b["pid"].as_i64().unwrap_or(0),
                    b["ax_runtime_id"].as_u64().unwrap_or(0)
                );
        }
        return a["identifier"] == b["identifier"];
    }
    a["pid"] == b["pid"]
        && a["role"] == b["role"]
        && a["window_title"] == b["window_title"]
        && if a["identifier"].as_str().is_some_and(|s| !s.is_empty()) {
            a["identifier"] == b["identifier"]
        } else {
            a["ax_runtime_id"] == b["ax_runtime_id"] && !a["ax_runtime_id"].is_null()
        }
}
pub fn restore_focused(
    before: &Value,
    expected_after: &str,
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<Value> {
    unsafe {
        let current = focused_text()?;
        ensure!(
            same_field(before, &current),
            "Focus changed; select the original field before restoring"
        );
        let original = before["value"]
            .as_str()
            .ok_or_else(|| anyhow::anyhow!("Checkpoint has no exact text"))?;
        if current["value"].as_str() == Some(original) {
            return Ok(json!({"restored":true,"already_restored":true}));
        }
        ensure!(
            current["value"].as_str() == Some(expected_after),
            "This field has newer edits. Ask which version to keep; restoration was not performed"
        );
        let sys = Owned::new(AXUIElementCreateSystemWide(), "AX system")?;
        AXUIElementSetMessagingTimeout(sys.0, 0.06);
        let element = ax_get(sys.0, "AXFocusedUIElement")
            .ok_or_else(|| anyhow::anyhow!("Focused field disappeared"))?;
        ensure!(ax_safe(element.0), "Protected field excluded");
        ensure!(
            current["ax_runtime_id"].as_u64() == Some(CFHash(element.0) as u64),
            "Focus changed before restoration"
        );
        ensure!(
            ax_string(element.0, "AXValue").as_deref() == Some(expected_after),
            "The field changed after inspection; no restoration was sent"
        );
        let key = string("AXValue")?;
        let value = string(original)?;
        let mut settable = 0;
        ensure!(
            AXUIElementIsAttributeSettable(element.0, key.0, &mut settable) == 0 && settable != 0,
            "Field does not support exact native restoration"
        );
        ensure!(!cancel.is_cancelled(), "cancelled");
        ensure!(
            AXUIElementSetAttributeValue(element.0, key.0, value.0) == 0,
            "Native restoration did not confirm success; inspect before retrying"
        );
        let after = focused_text()?;
        ensure!(
            same_field(before, &after) && after["value"].as_str() == Some(original),
            "Restoration was attempted but exact result was not verified"
        );
        Ok(json!({"restored":true,"verified":true}))
    }
}
pub fn inspect_ui() -> Result<Value> {
    unsafe {
        ensure!(
            AXIsProcessTrusted(),
            "Allow Accessibility for native UI inspection"
        );
        let pid = frontmost_pid().ok_or_else(|| anyhow::anyhow!("No foreground application"))?;
        let app = Owned::new(AXUIElementCreateApplication(pid), "AX application")?;
        AXUIElementSetMessagingTimeout(app.0, 0.05);
        let root = ax_get(app.0, "AXFocusedWindow").unwrap_or(app);
        let started = Instant::now();
        let mut queue = vec![(root, 0)];
        let mut controls = vec![];
        let mut visited = 0;
        while let Some((node, depth)) = queue.pop() {
            if visited >= 240 || started.elapsed().as_millis() > 600 {
                break;
            }
            visited += 1;
            AXUIElementSetMessagingTimeout(node.0, 0.025);
            if !ax_safe(node.0) {
                continue;
            }
            let role = ax_string(node.0, "AXRole").unwrap_or_default();
            let label = ax_string(node.0, "AXTitle")
                .or_else(|| ax_string(node.0, "AXDescription"))
                .unwrap_or_default();
            let identifier = ax_string(node.0, "AXIdentifier").unwrap_or_default();
            if credential_label(&label) || credential_label(&identifier) {
                continue;
            }
            let value = ax_string(node.0, "AXValue").unwrap_or_default();
            if contains_secret(&value) {
                continue;
            }
            let actions = ax_actions(node.0);
            if !label.is_empty() || !value.is_empty() || !actions.is_empty() {
                controls.push(json!({"role":role,"label":label.chars().take(240).collect::<String>(),"value":value.chars().take(1200).collect::<String>(),"identifier":ax_string(node.0,"AXIdentifier"),"enabled":ax_bool(node.0,"AXEnabled").unwrap_or(true),"actions":actions,"bounds":ax_rect(node.0)}))
            }
            if depth < 6 {
                if let Some(children) = ax_get(node.0, "AXChildren") {
                    if CFGetTypeID(children.0) != CFArrayGetTypeID() {
                        continue;
                    }
                    for i in (0..CFArrayGetCount(children.0).min(80)).rev() {
                        let p = CFArrayGetValueAtIndex(children.0, i);
                        if !p.is_null() {
                            queue.push((Owned(CFRetain(p)), depth + 1))
                        }
                    }
                }
            }
        }
        Ok(
            json!({"pid":pid,"coordinate_system":"global_display_points","controls":controls,"truncated":!queue.is_empty(),"protected_content":"excluded"}),
        )
    }
}
pub fn independent_click(
    point: Point,
    right: bool,
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<Value> {
    unsafe {
        let deadline = Instant::now() + std::time::Duration::from_millis(650);
        let system = Owned::new(AXUIElementCreateSystemWide(), "AX system")?;
        AXUIElementSetMessagingTimeout(system.0, 0.06);
        let mut p = ptr::null();
        ensure!(
            AXUIElementCopyElementAtPosition(system.0, point.x as f32, point.y as f32, &mut p) == 0
                && !p.is_null(),
            "No accessible target at this point"
        );
        let mut node = Some(Owned(p));
        for _ in 0..8 {
            let Some(element) = node else { break };
            AXUIElementSetMessagingTimeout(element.0, 0.06);
            ensure!(
                ax_safe(element.0),
                "Protected or unverifiable target excluded"
            );
            ensure!(
                ax_bool(element.0, "AXEnabled") != Some(false),
                "Target is disabled"
            );
            let role = ax_string(element.0, "AXRole").unwrap_or_default();
            let actions = ax_actions(element.0);
            let action = if right { "AXShowMenu" } else { "AXPress" };
            let allowed = [
                "AXButton",
                "AXCheckBox",
                "AXRadioButton",
                "AXMenuItem",
                "AXLink",
                "AXPopUpButton",
                "AXDisclosureTriangle",
                "AXMenuButton",
                "AXTab",
            ];
            if (right || allowed.contains(&role.as_str())) && actions.iter().any(|a| a == action) {
                let action = string(action)?;
                ensure!(!cancel.is_cancelled(), "cancelled");
                let remaining = deadline
                    .saturating_duration_since(Instant::now())
                    .as_secs_f32();
                ensure!(
                    remaining > 0.,
                    "Native action deadline expired before dispatch"
                );
                AXUIElementSetMessagingTimeout(element.0, remaining);
                ensure!(
                    AXUIElementPerformAction(element.0, action.0) == 0,
                    "Accessibility action may be partially applied; inspect before retrying"
                );
                return Ok(
                    json!({"dispatched":true,"pid":ax_pid(element.0),"method":"accessibility","verified":false}),
                );
            }
            if !right && ["AXTextField", "AXTextArea", "AXComboBox"].contains(&role.as_str()) {
                let focus = string("AXFocused")?;
                let mut settable = 0;
                if AXUIElementIsAttributeSettable(element.0, focus.0, &mut settable) == 0
                    && settable != 0
                {
                    ensure!(!cancel.is_cancelled(), "cancelled");
                    let remaining = deadline
                        .saturating_duration_since(Instant::now())
                        .as_secs_f32();
                    ensure!(
                        remaining > 0.,
                        "Native focus deadline expired before dispatch"
                    );
                    AXUIElementSetMessagingTimeout(element.0, remaining);
                    ensure!(
                        AXUIElementSetAttributeValue(element.0, focus.0, kCFBooleanTrue) == 0,
                        "Native focus was not confirmed"
                    );
                    return Ok(
                        json!({"focused":true,"pid":ax_pid(element.0),"caret_positioned":false}),
                    );
                }
            }
            if role == "AXWindow" || role == "AXApplication" {
                break;
            }
            node = ax_get(element.0, "AXParent");
        }
        Ok(json!({"supported":false,"message":"No safe Accessibility click action is exposed"}))
    }
}
pub fn validate_hit(point: Point, expected_pid: Option<i32>) -> Result<()> {
    unsafe {
        let system = Owned::new(AXUIElementCreateSystemWide(), "AX system")?;
        AXUIElementSetMessagingTimeout(system.0, 0.06);
        let mut p = ptr::null();
        ensure!(
            AXUIElementCopyElementAtPosition(system.0, point.x as f32, point.y as f32, &mut p) == 0
                && !p.is_null(),
            "Cannot verify the native target; no click was sent"
        );
        let target = Owned(p);
        AXUIElementSetMessagingTimeout(target.0, 0.06);
        ensure!(
            ax_safe(target.0),
            "Protected or unverifiable target excluded"
        );
        ensure!(
            ax_bool(target.0, "AXEnabled") != Some(false),
            "The target control is disabled"
        );
        if let Some(pid) = expected_pid {
            ensure!(
                ax_pid(target.0) == pid,
                "Target application changed or is covered by another app"
            );
        }
        Ok(())
    }
}
pub fn independent_scroll(
    point: Point,
    dx: i32,
    dy: i32,
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<Value> {
    unsafe {
        validate_hit(point, None)?;
        let system = Owned::new(AXUIElementCreateSystemWide(), "AX system")?;
        AXUIElementSetMessagingTimeout(system.0, 0.06);
        let mut hit = ptr::null();
        ensure!(
            AXUIElementCopyElementAtPosition(system.0, point.x as f32, point.y as f32, &mut hit)
                == 0
                && !hit.is_null(),
            "No accessible scroll region"
        );
        let hit = Owned(hit);
        let mut operations = vec![];
        for (attribute, delta) in [("AXHorizontalScrollBar", dx), ("AXVerticalScrollBar", dy)] {
            if delta == 0 {
                continue;
            }
            let mut node = Some(Owned(CFRetain(hit.0)));
            let mut operation = None;
            for _ in 0..10 {
                let Some(element) = node else { break };
                AXUIElementSetMessagingTimeout(element.0, 0.04);
                ensure!(ax_safe(element.0), "Protected scroll region excluded");
                if let Some(bar) = ax_get(element.0, attribute) {
                    AXUIElementSetMessagingTimeout(bar.0, 0.04);
                    let key = string("AXValue")?;
                    let mut settable = 0;
                    if AXUIElementIsAttributeSettable(bar.0, key.0, &mut settable) == 0
                        && settable != 0
                    {
                        let current = ax_get(bar.0, "AXValue").and_then(|v| double(v.0));
                        let min = ax_get(bar.0, "AXMinValue").and_then(|v| double(v.0));
                        let max = ax_get(bar.0, "AXMaxValue").and_then(|v| double(v.0));
                        if let (Some(current), Some(min), Some(max)) = (current, min, max) {
                            if current.is_finite()
                                && min.is_finite()
                                && max.is_finite()
                                && max > min
                            {
                                let next = (current
                                    + (max - min)
                                        * (delta.unsigned_abs() as f64 / 2000.).clamp(0.025, 0.4)
                                        * delta.signum() as f64)
                                    .clamp(min, max);
                                operation = Some((bar, next));
                                break;
                            }
                        }
                    }
                }
                node = ax_get(element.0, "AXParent");
            }
            operations.push(operation.ok_or_else(|| {
                anyhow::anyhow!(
                    "This region does not expose an adjustable native scrollbar; no scroll was sent"
                )
            })?);
        }
        // Resolve both axes before applying either. Never silently fall back to
        // moving the user's physical pointer from independent mode.
        for (index, (bar, next)) in operations.iter().enumerate() {
            ensure!(!cancel.is_cancelled(), "cancelled");
            let key = string("AXValue")?;
            let value = Owned::new(
                CFNumberCreate(ptr::null(), 13, (next as *const f64).cast()),
                "scroll value",
            )?;
            ensure!(
                AXUIElementSetAttributeValue(bar.0, key.0, value.0) == 0,
                "Native scroll failed after{index} axes; inspect before repeating"
            );
        }
        Ok(
            json!({"scroll_dispatched":true,"method":"accessibility_scrollbar","amount":"proportional","verified":false}),
        )
    }
}
pub fn window_at(point: Point) -> Option<Value> {
    unsafe {
        let list = Owned::new(CGWindowListCopyWindowInfo(1, 0), "window list").ok()?;
        for i in 0..CFArrayGetCount(list.0).min(500) {
            let w = CFArrayGetValueAtIndex(list.0, i);
            let pid = integer(CFDictionaryGetValue(w, kCGWindowOwnerPID))? as i32;
            if pid == std::process::id() as i32
                || integer(CFDictionaryGetValue(w, kCGWindowLayer)).unwrap_or(0) != 0
                || double(CFDictionaryGetValue(w, kCGWindowAlpha)).unwrap_or(1.) <= 0.01
            {
                continue;
            }
            let mut r = R::default();
            if !CGRectMakeWithDictionaryRepresentation(
                CFDictionaryGetValue(w, kCGWindowBounds),
                &mut r,
            ) {
                continue;
            }
            let rect: Rect = r.into();
            if point.x >= rect.x
                && point.y >= rect.y
                && point.x < rect.x + rect.width
                && point.y < rect.y + rect.height
            {
                return Some(
                    json!({"pid":pid,"window_id":integer(CFDictionaryGetValue(w,kCGWindowNumber)),"bounds":rect}),
                );
            }
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn native_document_renderer_outputs_exact_canvas_dimensions_without_window() {
        let mut document = Document::default();
        document.apply(&json!({"action":"create","shapes":[{"type":"rect","x":40,"y":50,"width":240,"height":160,"fill":"#FF3300"},{"type":"text","x":50,"y":300,"text":"Native window-independent proof","fontSize":26}]})).unwrap();
        let rendered = render_canvas(&document).unwrap();
        assert_eq!(&rendered[..8], b"\x89PNG\r\n\x1a\n");
        assert_eq!(
            u32::from_be_bytes(rendered[16..20].try_into().unwrap()),
            1000
        );
        assert_eq!(
            u32::from_be_bytes(rendered[20..24].try_into().unwrap()),
            700
        );
        document.apply(&json!({"action":"clear"})).unwrap();
        assert_ne!(rendered, render_canvas(&document).unwrap());
    }
    #[test]
    fn plaintext_credentials_are_excluded_from_native_inspection() {
        assert!(contains_secret(
            "Authorization: Bearer abcdefghijklmnopqrstuvwxyz"
        ));
        assert!(contains_secret("sk-proj-abcdefghijklmnopqrstuvwxyz"));
        assert!(contains_secret("-----BEGIN RSA PRIVATE KEY-----"));
        assert!(!contains_secret("A clear plan for tomorrow"));
        assert!(credential_label("Account Password"));
    }
}

pub(crate) fn fixture_window_png(window: u32, pid: i32) -> Result<Vec<u8>> {
    unsafe {
        let info = Owned::new(
            CGWindowListCopyWindowInfo(1 << 3, window),
            "fixture window metadata",
        )?;
        ensure!(
            CFArrayGetCount(info.0) == 1,
            "Owned fixture window is unavailable"
        );
        let item = CFArrayGetValueAtIndex(info.0, 0);
        ensure!(
            integer(CFDictionaryGetValue(item, kCGWindowOwnerPID)) == Some(pid as i64),
            "Fixture window ownership changed"
        );
        ensure!(
            CGPreflightScreenCaptureAccess(),
            "Screen Recording is not granted; no permission prompt was shown"
        );
        let image = Owned::new(
            CGWindowListCreateImage(
                R {
                    origin: P {
                        x: f64::INFINITY,
                        y: f64::INFINITY,
                    },
                    size: S::default(),
                },
                1 << 3,
                window,
                1,
            ),
            "owned-window image",
        )?;
        encode(image.0, true)
    }
}

/// A CoreGraphics event is retained solely by this release worker. No AppKit
/// object crosses threads; release stays bound to the original process even if
/// the UI is blocked, focus changes, or the request is cancelled.
pub fn post_application_pair(down: CF, up: CF, pid: i32) -> Result<()> {
    struct ReleaseEvent(CF);
    unsafe impl Send for ReleaseEvent {}
    impl ReleaseEvent {
        fn post(&self, pid: i32) {
            unsafe { CGEventPostToPid(pid, self.0) }
        }
    }
    impl Drop for ReleaseEvent {
        fn drop(&mut self) {
            unsafe { CFRelease(self.0) }
        }
    }
    ensure!(
        frontmost_pid() == Some(pid) && !locked() && !physical_buttons(),
        "Application input ownership changed before dispatch"
    );
    let release = ReleaseEvent(unsafe { CFRetain(up) });
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::Builder::new()
        .name("doppiko-application-release".into())
        .spawn(move || {
            if rx.recv().is_ok() {
                std::thread::sleep(std::time::Duration::from_millis(40));
                release.post(pid);
            }
        })?;
    unsafe { CGEventPostToPid(pid, down) };
    let _ = tx.send(());
    Ok(())
}
