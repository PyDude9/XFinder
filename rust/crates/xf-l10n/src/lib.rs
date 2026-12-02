#![forbid(unsafe_code)]

//! Zero-allocation, read-only localization table compiled directly into `__TEXT,__const`.
//!
//! Replaces runtime `JSONDecoder` + heap `[String: String]` dictionaries in XFinder,
//! saving ~15,000 heap string allocations (`Malloc Small`) and startup parse latency
//! while keeping `XFinder/Resources/L10n.strings.json` as the single source of truth.

include!(concat!(env!("OUT_DIR"), "/l10n_table.rs"));

/// Looks up the English translation for a Vietnamese UTF-8 key slice in `O(log N)` time
/// (`<= 13` comparisons) with zero heap allocations.
///
/// Mirrors `L10n.t(_:)` / `L10nStore` semantics identically:
/// 1. Checks `FRAGMENTS` first, then `SENTENCES`.
/// 2. Entries marked `"swap": true` return `Some("")`.
/// 3. Unknown keys return `None` (caller falls back to original Vietnamese key).
#[inline]
pub fn lookup_english_bytes(vi_utf8: &[u8]) -> Option<&'static str> {
    if let Ok(idx) = FRAGMENTS.binary_search_by_key(&vi_utf8, |&(k, _)| k.as_bytes()) {
        return Some(FRAGMENTS[idx].1);
    }
    if let Ok(idx) = SENTENCES.binary_search_by_key(&vi_utf8, |&(k, _)| k.as_bytes()) {
        return Some(SENTENCES[idx].1);
    }
    None
}

#[inline]
pub fn lookup_english(vi: &str) -> Option<&'static str> {
    lookup_english_bytes(vi.as_bytes())
}

#[inline]
pub const fn total_entry_count() -> usize {
    FRAGMENTS.len() + SENTENCES.len()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tables_are_populated_and_strictly_sorted() {
        assert!(
            total_entry_count() >= 4900,
            "Expected >= 4900 L10n entries, got {}",
            total_entry_count()
        );
        for pair in FRAGMENTS.windows(2) {
            assert!(pair[0].0.as_bytes() < pair[1].0.as_bytes());
        }
        for pair in SENTENCES.windows(2) {
            assert!(pair[0].0.as_bytes() < pair[1].0.as_bytes());
        }
    }

    #[test]
    fn lookup_known_sentences_fragments_and_fallback() {
        // Known sentence from XFinder
        assert_eq!(lookup_english("Làm mới"), Some("Refresh"));
        assert_eq!(lookup_english("1 năm qua"), Some("Past Year"));
        // Known fragment with intentional leading/trailing whitespace
        assert_eq!(lookup_english(" · 7 ngày: "), Some(" · 7 days: "));
        // Unknown key returns None so Swift falls back to original Vietnamese string
        assert_eq!(lookup_english("__khong_ton_tai__"), None);
    }
}
