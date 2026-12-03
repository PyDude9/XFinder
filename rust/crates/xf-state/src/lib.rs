#![forbid(unsafe_code)]
//! Pure-Rust application state & Clipboard engine (`xf-state`):
//! - Zero-allocation Luhn credit-card secret detector
//! - Content-type classifier (`Text`, `Code`, `Link`, `Color`, `Markdown`)
//! - Vietnamese diacritic-insensitive multi-word Clipboard query matcher
//! - Sliding-window content deduplicator

use xf_fs_index::fold_vietnamese_into;

#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ClipContentKind {
    Text = 0,
    Code = 1,
    Link = 2,
    Color = 3,
    Markdown = 4,
}

/// Detects 13–19 digit payment card numbers passing Luhn check (allows spaces and `-` only)
/// with zero heap allocations.
pub fn looks_like_credit_card(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.len() < 13 || trimmed.len() > 32 {
        return false;
    }
    let mut digits = [0u8; 19];
    let mut count = 0usize;
    for ch in trimmed.chars() {
        if ch.is_ascii_digit() {
            if count >= 19 {
                return false;
            }
            digits[count] = (ch as u8) - b'0';
            count += 1;
        } else if ch.is_whitespace() || ch == '-' {
            continue;
        } else {
            return false;
        }
    }
    if !(13..=19).contains(&count) {
        return false;
    }
    let mut sum: u32 = 0;
    for (rev_idx, &d) in digits[..count].iter().rev().enumerate() {
        if rev_idx % 2 == 1 {
            let doubled = (d as u32) * 2;
            sum += if doubled > 9 { doubled - 9 } else { doubled };
        } else {
            sum += d as u32;
        }
    }
    sum.is_multiple_of(10)
}

fn is_hex_color(t: &str) -> bool {
    let Some(hex) = t.strip_prefix('#') else {
        return false;
    };
    matches!(hex.len(), 3 | 4 | 6 | 8) && hex.bytes().all(|b| b.is_ascii_hexdigit())
}

fn is_css_func_color(t: &str) -> bool {
    if t.len() > 64 || !t.ends_with(')') {
        return false;
    }
    let Some(open) = t.find('(') else {
        return false;
    };
    let head = &t[..open];
    let inner = t[open + 1..t.len() - 1].trim();
    if inner.is_empty() {
        return false;
    }
    let is_rgb = head.eq_ignore_ascii_case("rgb") || head.eq_ignore_ascii_case("rgba");
    let is_hsl = head.eq_ignore_ascii_case("hsl") || head.eq_ignore_ascii_case("hsla");
    if !is_rgb && !is_hsl {
        return false;
    }
    inner.bytes().all(|b| {
        b.is_ascii_digit()
            || matches!(b, b',' | b'.' | b'%' | b' ' | b'/' | b'+' | b'-')
            || (is_hsl && matches!(b.to_ascii_lowercase(), b'd' | b'e' | b'g'))
    })
}

fn is_http_url(t: &str) -> bool {
    if t.len() >= 2000 || t.chars().any(char::is_whitespace) {
        return false;
    }
    let rest = if t.len() > 8 && t[..8].eq_ignore_ascii_case("https://") {
        &t[8..]
    } else if t.len() > 7 && t[..7].eq_ignore_ascii_case("http://") {
        &t[7..]
    } else {
        return false;
    };
    let host_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let host = &rest[..host_end];
    !host.is_empty() && !host.starts_with('/')
}

fn looks_like_markdown(t: &str) -> bool {
    let mut score = 0u32;
    for raw_line in t.split('\n').take(20) {
        let s = raw_line.trim_matches(|c: char| c == ' ' || c == '\t' || c == '\r');
        if s.starts_with('#') {
            score += 2;
        }
        if s.starts_with("- ") || s.starts_with("* ") || s.starts_with("> ") {
            score += 1;
        }
        if s.contains('|') {
            score += 1;
        }
        if s.contains("```") {
            score += 2;
        }
        if s.contains("**") {
            score += 1;
        }
        if s.contains("](") {
            score += 1;
        }
        if score >= 2 {
            return true;
        }
    }
    false
}

fn looks_like_code(t: &str) -> bool {
    if t.chars().count() <= 8 || (!t.contains('\n') && !t.contains(';')) {
        return false;
    }
    const MARKERS: [&str; 18] = [
        "func ",
        "class ",
        "struct ",
        "import ",
        "let ",
        "var ",
        "def ",
        "return ",
        "{",
        "}",
        "=>",
        "func(",
        "#include",
        "public ",
        "private ",
        "func\t",
        "if let ",
        "guard let ",
    ];
    let hits = MARKERS.iter().filter(|&&m| t.contains(m)).count();
    if hits >= 2 {
        return true;
    }
    hits == 1 && (t.contains('{') || t.contains(';'))
}

/// Classifies copied text into `Color`, `Link`, `Markdown`, `Code`, or `Text`.
pub fn classify_text(raw: &str) -> ClipContentKind {
    let t = raw.trim();
    if t.is_empty() {
        return ClipContentKind::Text;
    }
    if is_hex_color(t) || is_css_func_color(t) {
        return ClipContentKind::Color;
    }
    if is_http_url(t) {
        return ClipContentKind::Link;
    }
    if looks_like_markdown(t) {
        return ClipContentKind::Markdown;
    }
    if looks_like_code(t) {
        return ClipContentKind::Code;
    }
    ClipContentKind::Text
}

#[inline]
fn contains_bytes(haystack: &[u8], needle: &[u8]) -> bool {
    if needle.is_empty() {
        return true;
    }
    if haystack.len() < needle.len() {
        return false;
    }
    let first = needle[0];
    let limit = haystack.len() - needle.len();
    let mut i = 0usize;
    while i <= limit {
        if haystack[i] == first && &haystack[i..i + needle.len()] == needle {
            return true;
        }
        i += 1;
    }
    false
}

/// Vietnamese diacritic- and case-insensitive multi-word matcher across a clip's
/// `snippet`, `ocr_text`, and `custom_title`. Every whitespace-separated query word must
/// match at least one of the three fields.
pub fn matches_clipboard_query(query: &str, snippet: &str, ocr_text: &str, custom_title: &str) -> bool {
    let mut q_folded = Vec::with_capacity(query.len());
    fold_vietnamese_into(query, &mut q_folded);

    let words: Vec<&[u8]> = q_folded
        .split(|b| b.is_ascii_whitespace())
        .filter(|w| !w.is_empty())
        .collect();
    if words.is_empty() {
        return true;
    }

    let mut f_snippet = Vec::new();
    let mut f_ocr = Vec::new();
    let mut f_title = Vec::new();
    if !snippet.is_empty() {
        fold_vietnamese_into(snippet, &mut f_snippet);
    }
    if !ocr_text.is_empty() {
        fold_vietnamese_into(ocr_text, &mut f_ocr);
    }
    if !custom_title.is_empty() {
        fold_vietnamese_into(custom_title, &mut f_title);
    }

    for word in words {
        let hit = contains_bytes(&f_snippet, word)
            || contains_bytes(&f_ocr, word)
            || contains_bytes(&f_title, word);
        if !hit {
            return false;
        }
    }
    true
}

/// Sliding-window deduplicator using dual 64-bit FNV-1a/Fx-style digests + byte length.
pub struct RecentClipDeduplicator {
    entries: Vec<(u64, u64, usize, u64)>,
    ttl_ms: u64,
}

impl RecentClipDeduplicator {
    pub fn new(ttl_ms: u64) -> Self {
        Self {
            entries: Vec::with_capacity(16),
            ttl_ms,
        }
    }

    fn fingerprint(bytes: &[u8]) -> (u64, u64, usize) {
        let mut h1: u64 = 0xcbf2_9ce4_8422_2325;
        let mut h2: u64 = 0x8422_2325_cbf2_9ce4;
        for (i, &b) in bytes.iter().enumerate() {
            h1 ^= b as u64;
            h1 = h1.wrapping_mul(0x0100_0000_01b3);
            h2 = h2.wrapping_add((b as u64).wrapping_mul((i as u64) | 1));
            h2 = h2.rotate_left(5) ^ 0x9e37_79b9_7f4a_7c15;
        }
        (h1, h2, bytes.len())
    }

    /// Returns `true` if `content` was already seen within `ttl_ms`; otherwise records it and returns `false`.
    pub fn check_and_record(&mut self, content: &[u8], now_ms: u64) -> bool {
        let ttl = self.ttl_ms;
        self.entries.retain(|&(_, _, _, ts)| now_ms.saturating_sub(ts) <= ttl);
        let (h1, h2, len) = Self::fingerprint(content);
        if self
            .entries
            .iter()
            .any(|&(eh1, eh2, elen, _)| eh1 == h1 && eh2 == h2 && elen == len)
        {
            return true;
        }
        self.entries.push((h1, h2, len, now_ms));
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn credit_card_luhn_matches_privacy_suite() {
        assert!(looks_like_credit_card("4532 0151 1283 0366"));
        assert!(looks_like_credit_card("4532-0151-1283-0366"));
        assert!(looks_like_credit_card("4532015112830366"));
        assert!(!looks_like_credit_card("0912345678"));
        assert!(!looks_like_credit_card("4532 0151 1283 0367"));
        assert!(!looks_like_credit_card("Invoice #12345678901234"));
    }

    #[test]
    fn classifier_distinguishes_color_link_markdown_code_and_prose() {
        assert_eq!(classify_text("  #1F6FEB "), ClipContentKind::Color);
        assert_eq!(classify_text("#fff"), ClipContentKind::Color);
        assert_eq!(classify_text("rgb(255, 120, 0)"), ClipContentKind::Color);
        assert_ne!(classify_text("#swift"), ClipContentKind::Color);

        assert_eq!(classify_text("https://example.com/a?b=c"), ClipContentKind::Link);
        assert_ne!(classify_text("file:///etc/passwd"), ClipContentKind::Link);
        assert_ne!(classify_text("javascript:alert(1)"), ClipContentKind::Link);

        assert_eq!(
            classify_text("# Heading\n- bullet one\n- bullet two"),
            ClipContentKind::Markdown
        );
        assert_eq!(
            classify_text("func hello() {\n    return 1\n}"),
            ClipContentKind::Code
        );
        assert_eq!(classify_text("I wrote { and then went home"), ClipContentKind::Text);
        assert_eq!(classify_text("a;b"), ClipContentKind::Text);
    }

    #[test]
    fn vietnamese_clipboard_query_matches_diacritics_and_multi_field() {
        assert!(matches_clipboard_query(
            "bao cao hop dong",
            "Báo cáo tài chính Q4",
            "Phụ lục Hợp đồng số 12",
            ""
        ));
        assert!(matches_clipboard_query("duong dan", "", "", "Đường dẫn API"));
        assert!(!matches_clipboard_query("khong ton tai", "Báo cáo", "", ""));
    }

    #[test]
    fn sliding_dedup_window_expires_cleanly() {
        let mut d = RecentClipDeduplicator::new(10_000);
        assert!(!d.check_and_record(b"hello", 1_000));
        assert!(d.check_and_record(b"hello", 5_000));
        assert!(!d.check_and_record(b"hello", 12_000));
    }
}
