use std::ffi::{CString, c_void};
#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFStringCreateWithCString(
        allocator: *const c_void,
        text: *const libc::c_char,
        encoding: u32,
    ) -> *const c_void;
    fn CFRelease(value: *const c_void);
}
#[link(name = "IOKit", kind = "framework")]
unsafe extern "C" {
    fn IOPMAssertionCreateWithName(
        kind: *const c_void,
        level: u32,
        name: *const c_void,
        id: *mut u32,
    ) -> i32;
    fn IOPMAssertionRelease(id: u32) -> i32;
}

/// Temporary power assertion, never a change to the user's Energy settings.
pub struct WorkActivity(u32);
impl WorkActivity {
    pub fn begin() -> Option<Self> {
        unsafe {
            let kind = CString::new("PreventUserIdleDisplaySleep").ok()?;
            let name = CString::new("Doppiko is carrying out a user task").ok()?;
            let kind = CFStringCreateWithCString(std::ptr::null(), kind.as_ptr(), 0x08000100);
            let name = CFStringCreateWithCString(std::ptr::null(), name.as_ptr(), 0x08000100);
            if kind.is_null() || name.is_null() {
                if !kind.is_null() {
                    CFRelease(kind)
                }
                if !name.is_null() {
                    CFRelease(name)
                }
                return None;
            }
            let mut id = 0;
            let result = IOPMAssertionCreateWithName(kind, 255, name, &mut id);
            CFRelease(kind);
            CFRelease(name);
            (result == 0).then_some(Self(id))
        }
    }
}
impl Drop for WorkActivity {
    fn drop(&mut self) {
        unsafe {
            IOPMAssertionRelease(self.0);
        }
    }
}
