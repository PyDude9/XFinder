#![forbid(unsafe_code)]

//! Shared domain types and error contracts across XFinder's pure Rust crates.
//!
//! Architecture rule: Domain crates (`xf-core-types`, `xf-l10n`, and future
//! `xf-devicehub`, `xf-archive`, `xf-fs-index`, `xf-state`) forbid `unsafe_code`
//! and never depend on AppKit, Swift, or FFI pointers. That guarantees the exact
//! same crates link unchanged into `xf-ffi` today or into a pure-Rust UI shell tomorrow.

use core::fmt;

pub const CORE_VERSION: &str = "0.1.0";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum XfError {
    InvalidUtf8,
    InvalidInput(&'static str),
    NotFound,
    Io(String),
}

impl fmt::Display for XfError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidUtf8 => write!(f, "invalid UTF-8 input"),
            Self::InvalidInput(msg) => write!(f, "invalid input: {msg}"),
            Self::NotFound => write!(f, "item not found"),
            Self::Io(msg) => write!(f, "I/O error: {msg}"),
        }
    }
}

impl std::error::Error for XfError {}

pub type XfResult<T> = Result<T, XfError>;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn version_is_non_empty() {
        assert!(!CORE_VERSION.is_empty());
        assert_eq!(XfError::NotFound.to_string(), "item not found");
    }
}
