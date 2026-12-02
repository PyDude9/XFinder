//! Thin C-ABI boundary (`libxfinder_core.a`) exposing XFinder's pure Rust crates to Swift.
//!
//! All pointer handling is isolated to this single crate; every domain crate underneath
//! (`xf-core-types`, `xf-l10n`, and upcoming `xf-devicehub`, `xf-archive`, `xf-fs-index`,
//! `xf-state`) enforces `#![forbid(unsafe_code)]`.

use core::ffi::c_char;
use core::slice;

static VERSION_CSTR: &[u8] = concat!("0.1.0", "\0").as_bytes();

/// Returns a static NUL-terminated version string for `libxfinder_core`.
#[no_mangle]
pub extern "C" fn xf_core_version() -> *const c_char {
    let _ = xf_core_types::CORE_VERSION;
    VERSION_CSTR.as_ptr().cast::<c_char>()
}

/// Returns the total number of compiled localization entries in `__TEXT,__const`.
#[no_mangle]
pub extern "C" fn xf_l10n_entry_count() -> usize {
    xf_l10n::total_entry_count()
}

/// Zero-allocation English lookup for a UTF-8 Vietnamese key slice.
///
/// - Returns `true` if found, writing a static UTF-8 pointer (`'static` lifetime in `.rodata`)
///   and byte length into `out_ptr` and `out_len` (may be length `0` for `"swap": true` entries).
/// - Returns `false` if not found (caller keeps the original Vietnamese key).
///
/// # Safety
/// - `vi_ptr` must be valid for reads of `vi_len` bytes when `vi_len > 0`.
/// - `out_ptr` and `out_len` must be valid, non-null writable pointers.
#[no_mangle]
pub unsafe extern "C" fn xf_l10n_lookup_en(
    vi_ptr: *const u8,
    vi_len: usize,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> bool {
    if out_ptr.is_null() || out_len.is_null() {
        return false;
    }
    let key: &[u8] = if vi_len == 0 {
        &[]
    } else {
        if vi_ptr.is_null() {
            return false;
        }
        unsafe { slice::from_raw_parts(vi_ptr, vi_len) }
    };

    match xf_l10n::lookup_english_bytes(key) {
        Some(en) => {
            unsafe {
                *out_ptr = en.as_ptr();
                *out_len = en.len();
            }
            true
        }
        None => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use core::ptr;

    #[test]
    fn ffi_lookup_roundtrip_and_null_guards() {
        assert!(xf_l10n_entry_count() >= 4900);
        let key = "Làm mới";
        let mut out_ptr: *const u8 = ptr::null();
        let mut out_len: usize = 0;

        let found = unsafe {
            xf_l10n_lookup_en(key.as_ptr(), key.len(), &mut out_ptr, &mut out_len)
        };
        assert!(found);
        let en = unsafe { core::str::from_utf8_unchecked(slice::from_raw_parts(out_ptr, out_len)) };
        assert_eq!(en, "Refresh");

        let null_safe = unsafe { xf_l10n_lookup_en(ptr::null(), 5, &mut out_ptr, &mut out_len) };
        assert!(!null_safe);
    }
}
