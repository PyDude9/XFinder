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

// ============================================================================
// Conservative Tracking URL Cleaner (`URLCleaner` parity)
// ============================================================================

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CleanedUrl {
    pub cleaned: String,
    pub removed: Vec<String>,
    pub host: String,
}

const GLOBAL_TRACKING_NAMES: [&str; 22] = [
    "fbclid",
    "gclid",
    "gclsrc",
    "dclid",
    "gbraid",
    "wbraid",
    "msclkid",
    "yclid",
    "twclid",
    "ttclid",
    "mc_eid",
    "mc_cid",
    "igshid",
    "igsh",
    "_hsenc",
    "_hsmi",
    "mkt_tok",
    "vero_id",
    "oly_enc_id",
    "oly_anon_id",
    "ck_subscriber_id",
    "_openstat",
];

const GLOBAL_TRACKING_PREFIXES: [&str; 4] = ["utm_", "pk_", "mtm_", "hsa_"];

fn host_matches(host: &str, domain: &str) -> bool {
    if host == domain {
        return true;
    }
    host.len() > domain.len()
        && host.ends_with(domain)
        && host.as_bytes()[host.len() - domain.len() - 1] == b'.'
}

pub fn is_tracking_param(name: &str, host: &str) -> bool {
    let n = name.to_lowercase();
    if GLOBAL_TRACKING_NAMES.contains(&n.as_str()) {
        return true;
    }
    if GLOBAL_TRACKING_PREFIXES.iter().any(|p| n.starts_with(p)) {
        return true;
    }
    if n == "si"
        && (host_matches(host, "youtube.com")
            || host_matches(host, "youtu.be")
            || host_matches(host, "open.spotify.com"))
    {
        return true;
    }
    if (n == "feature" || n == "pp")
        && (host_matches(host, "youtube.com") || host_matches(host, "youtu.be"))
    {
        return true;
    }
    if matches!(n.as_str(), "s" | "t" | "ref_src" | "ref_url")
        && (host_matches(host, "x.com") || host_matches(host, "twitter.com"))
    {
        return true;
    }
    if n == "mibextid"
        && (host_matches(host, "facebook.com") || host_matches(host, "instagram.com"))
    {
        return true;
    }
    false
}

/// Extracts lower-cased host from `scheme://[user@]host[:port]/...` matching `URLCleaner.host(ofAbsoluteURL:)`.
pub fn extract_url_host(url: &str) -> Option<String> {
    let scheme_end = url.find("://")?;
    let mut authority = &url[scheme_end + 3..];
    if let Some(slash) = authority.find('/') {
        authority = &authority[..slash];
    }
    if let Some(at) = authority.rfind('@') {
        authority = &authority[at + 1..];
    }
    let host_slice = if authority.starts_with('[') {
        if let Some(close) = authority.find(']') {
            &authority[..=close]
        } else {
            authority
        }
    } else if let Some(colon) = authority.find(':') {
        &authority[..colon]
    } else {
        authority
    };
    let h = host_slice.to_lowercase();
    if h.is_empty() {
        None
    } else {
        Some(h)
    }
}

fn percent_decode_lossy(raw: &str) -> String {
    if !raw.contains('%') {
        return String::from(raw);
    }
    let b = raw.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0usize;
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() {
            let hi = (b[i + 1] as char).to_digit(16);
            let lo = (b[i + 2] as char).to_digit(16);
            if let (Some(h), Some(l)) = (hi, lo) {
                out.push(((h << 4) | l) as u8);
                i += 3;
                continue;
            }
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_else(|_| String::from(raw))
}

/// Conservatively cleans tracking query parameters from a single `http(s)` URL.
/// Returns `None` if nothing was removed or if `input` is not a bare `http(s)` link.
pub fn clean_tracking_url(input: &str) -> Option<CleanedUrl> {
    let trimmed = input.trim();
    if trimmed.is_empty() || trimmed.chars().any(char::is_whitespace) {
        return None;
    }
    let is_http = (trimmed.len() > 8 && trimmed[..8].eq_ignore_ascii_case("https://"))
        || (trimmed.len() > 7 && trimmed[..7].eq_ignore_ascii_case("http://"));
    if !is_http {
        return None;
    }

    let (before_frag, fragment) = match trimmed.find('#') {
        Some(hash) => (&trimmed[..hash], &trimmed[hash..]),
        None => (trimmed, ""),
    };
    let q_idx = before_frag.find('?')?;
    let base = &before_frag[..q_idx];
    let query = &before_frag[q_idx + 1..];
    let host = extract_url_host(base)?;

    let mut kept: Vec<&str> = Vec::new();
    let mut removed: Vec<String> = Vec::new();
    for part in query.split('&').filter(|p| !p.is_empty()) {
        let raw_name = part.split('=').next().unwrap_or(part);
        let decoded_name = percent_decode_lossy(raw_name);
        if is_tracking_param(&decoded_name, &host) {
            removed.push(decoded_name.to_lowercase());
        } else {
            kept.push(part);
        }
    }
    if removed.is_empty() {
        return None;
    }
    let mut cleaned = String::with_capacity(trimmed.len());
    cleaned.push_str(base);
    if !kept.is_empty() {
        cleaned.push('?');
        for (i, k) in kept.iter().enumerate() {
            if i > 0 {
                cleaned.push('&');
            }
            cleaned.push_str(k);
        }
    }
    cleaned.push_str(fragment);
    Some(CleanedUrl {
        cleaned,
        removed,
        host,
    })
}

// ============================================================================
// Safe Recursive-Descent Arithmetic Evaluator (`SafeArithmetic` parity)
// ============================================================================

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MathError {
    Empty,
    TooLong,
    TooDeep,
    Unexpected(char),
    UnexpectedEnd,
    DivisionByZero,
    NotFinite,
}

pub const MATH_MAX_LENGTH: usize = 256;
pub const MATH_MAX_DEPTH: usize = 64;

struct MathParser<'a> {
    chars: &'a [char],
    i: usize,
}

impl<'a> MathParser<'a> {
    #[inline]
    fn peek(&self) -> Option<char> {
        self.chars.get(self.i).copied()
    }

    #[inline]
    fn skip_spaces(&mut self) {
        while let Some(c) = self.peek() {
            if c == ' ' || c == '\t' {
                self.i += 1;
            } else {
                break;
            }
        }
    }

    fn expression(&mut self, depth: usize) -> Result<f64, MathError> {
        let mut v = self.term(depth)?;
        loop {
            self.skip_spaces();
            let Some(c) = self.peek() else {
                return Ok(v);
            };
            if c != '+' && c != '-' {
                return Ok(v);
            }
            self.i += 1;
            let r = self.term(depth)?;
            v = if c == '+' { v + r } else { v - r };
        }
    }

    fn term(&mut self, depth: usize) -> Result<f64, MathError> {
        let mut v = self.unary(depth)?;
        loop {
            self.skip_spaces();
            let Some(c) = self.peek() else {
                return Ok(v);
            };
            if !matches!(c, '*' | '/' | '×' | '÷') {
                return Ok(v);
            }
            if c == '*' && self.chars.get(self.i + 1) == Some(&'*') {
                return Ok(v);
            }
            self.i += 1;
            let r = self.unary(depth)?;
            if c == '/' || c == '÷' {
                if r == 0.0 {
                    return Err(MathError::DivisionByZero);
                }
                v /= r;
            } else {
                v *= r;
            }
        }
    }

    fn unary(&mut self, depth: usize) -> Result<f64, MathError> {
        if depth >= MATH_MAX_DEPTH {
            return Err(MathError::TooDeep);
        }
        self.skip_spaces();
        if let Some(c) = self.peek() {
            if c == '+' || c == '-' {
                self.i += 1;
                let v = self.unary(depth + 1)?;
                return Ok(if c == '-' { -v } else { v });
            }
        }
        self.power(depth)
    }

    fn power(&mut self, depth: usize) -> Result<f64, MathError> {
        let base = self.primary(depth)?;
        self.skip_spaces();
        if self.peek() == Some('^') {
            self.i += 1;
        } else if self.peek() == Some('*') && self.chars.get(self.i + 1) == Some(&'*') {
            self.i += 2;
        } else {
            return Ok(base);
        }
        let exp = self.unary(depth + 1)?;
        let v = base.powf(exp);
        if !v.is_finite() {
            return Err(MathError::NotFinite);
        }
        Ok(v)
    }

    fn primary(&mut self, depth: usize) -> Result<f64, MathError> {
        self.skip_spaces();
        let Some(c) = self.peek() else {
            return Err(MathError::UnexpectedEnd);
        };
        if c == '(' {
            self.i += 1;
            let v = self.expression(depth + 1)?;
            self.skip_spaces();
            if self.peek() != Some(')') {
                return match self.peek() {
                    Some(d) => Err(MathError::Unexpected(d)),
                    None => Err(MathError::UnexpectedEnd),
                };
            }
            self.i += 1;
            return Ok(v);
        }
        self.number()
    }

    fn number(&mut self) -> Result<f64, MathError> {
        let start = self.i;
        let mut saw_digit = false;
        let mut saw_dot = false;
        while let Some(c) = self.peek() {
            if c.is_ascii_digit() {
                saw_digit = true;
                self.i += 1;
            } else if c == '.' && !saw_dot {
                saw_dot = true;
                self.i += 1;
            } else {
                break;
            }
        }
        if !saw_digit {
            return match self.peek() {
                Some(d) => Err(MathError::Unexpected(d)),
                None => Err(MathError::UnexpectedEnd),
            };
        }
        let s: String = self.chars[start..self.i].iter().collect();
        match s.parse::<f64>() {
            Ok(v) => Ok(v),
            Err(_) => match self.peek() {
                Some(d) => Err(MathError::Unexpected(d)),
                None => Err(MathError::UnexpectedEnd),
            },
        }
    }
}

pub fn eval_safe_arithmetic(input: &str) -> Result<f64, MathError> {
    let trimmed = input.trim();
    if trimmed.is_empty() {
        return Err(MathError::Empty);
    }
    let chars: Vec<char> = trimmed.chars().collect();
    if chars.len() > MATH_MAX_LENGTH {
        return Err(MathError::TooLong);
    }
    let mut p = MathParser { chars: &chars, i: 0 };
    let v = p.expression(0)?;
    p.skip_spaces();
    if let Some(c) = p.peek() {
        return Err(MathError::Unexpected(c));
    }
    if !v.is_finite() {
        return Err(MathError::NotFinite);
    }
    Ok(if v == 0.0 { 0.0 } else { v })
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

    #[test]
    fn url_cleaner_matches_conservative_host_scoped_contract() {
        let yt = clean_tracking_url("https://youtu.be/dQw4w9WgXcQ?t=90&si=AbCdEf").unwrap();
        assert_eq!(yt.cleaned, "https://youtu.be/dQw4w9WgXcQ?t=90");
        assert_eq!(yt.removed, vec!["si"]);

        let x = clean_tracking_url("https://x.com/user/status/1?s=20&t=Zz").unwrap();
        assert_eq!(x.cleaned, "https://x.com/user/status/1");

        assert!(clean_tracking_url("https://example.com/?s=search&t=1&si=2").is_none());
        assert!(clean_tracking_url("https://app.example.com/#/inbox?utm_source=x").is_none());

        let pct = clean_tracking_url("https://example.com/s?q=a%20b%26c&utm%5Fsource=z#top").unwrap();
        assert_eq!(pct.cleaned, "https://example.com/s?q=a%20b%26c#top");
    }

    #[test]
    fn safe_arithmetic_matches_precedence_power_and_error_cases() {
        assert_eq!(eval_safe_arithmetic("2 + 3 * 4"), Ok(14.0));
        assert_eq!(eval_safe_arithmetic("2^3^2"), Ok(512.0));
        assert_eq!(eval_safe_arithmetic("-2^2"), Ok(-4.0));
        assert_eq!(eval_safe_arithmetic("3 × 4 ÷ 2"), Ok(6.0));
        assert_eq!(eval_safe_arithmetic("1/0"), Err(MathError::DivisionByZero));
        assert_eq!(eval_safe_arithmetic("1..2"), Err(MathError::Unexpected('.')));
        assert_eq!(eval_safe_arithmetic("1+"), Err(MathError::UnexpectedEnd));
        let zero = eval_safe_arithmetic("0 * -1").unwrap();
        assert!(zero.is_sign_positive());
    }
}
