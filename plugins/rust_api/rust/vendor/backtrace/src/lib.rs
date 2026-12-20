//! Empty stand-in for the `backtrace` crate. The real crate calls
//! `libc::_dyld_*` functions that current libc no longer exposes on iOS, so
//! it does not compile for aarch64-apple-ios. allo-isolate only formats a
//! backtrace into panic messages; an empty one keeps that path working.

use std::fmt;
use std::path::Path;

#[derive(Clone, Default)]
pub struct Backtrace {
    frames: Vec<BacktraceFrame>,
}

impl Backtrace {
    pub fn new() -> Backtrace {
        Backtrace::default()
    }

    pub fn new_unresolved() -> Backtrace {
        Backtrace::default()
    }

    pub fn force_capture() -> Backtrace {
        Backtrace::default()
    }

    pub fn frames(&self) -> &[BacktraceFrame] {
        &self.frames
    }

    pub fn resolve(&mut self) {}

    pub fn resolve_frame(&mut self, _frame_index: usize) {}
}

impl fmt::Debug for Backtrace {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "stack backtrace:\n   (unavailable on this platform)")
    }
}

#[derive(Clone, Default)]
pub struct BacktraceFrame {
    symbols: Vec<BacktraceSymbol>,
}

impl BacktraceFrame {
    pub fn ip(&self) -> *mut std::ffi::c_void {
        std::ptr::null_mut()
    }

    pub fn sp(&self) -> *mut std::ffi::c_void {
        std::ptr::null_mut()
    }

    pub fn module_base_address(&self) -> Option<*mut std::ffi::c_void> {
        None
    }

    pub fn symbols(&self) -> &[BacktraceSymbol] {
        &self.symbols
    }
}

#[derive(Clone, Default)]
pub struct BacktraceSymbol {
    name: Option<SymbolName>,
}

impl BacktraceSymbol {
    pub fn name(&self) -> Option<&SymbolName> {
        self.name.as_ref()
    }

    pub fn addr(&self) -> Option<*mut std::ffi::c_void> {
        None
    }

    pub fn filename(&self) -> Option<&Path> {
        None
    }

    pub fn lineno(&self) -> Option<u32> {
        None
    }

    pub fn colno(&self) -> Option<u32> {
        None
    }
}

#[derive(Clone, Default)]
pub struct SymbolName(String);

impl SymbolName {
    pub fn as_str(&self) -> Option<&str> {
        Some(&self.0)
    }
}

impl fmt::Display for SymbolName {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.0)
    }
}

impl fmt::Debug for SymbolName {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.0)
    }
}
