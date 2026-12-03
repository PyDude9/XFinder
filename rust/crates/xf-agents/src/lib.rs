#![forbid(unsafe_code)]
//! Zero-DOM AI Agent transcript & quota JSONL scanner (`xf-agents`).
//!
//! Replaces per-line `ISO8601DateFormatter()` + `JSONSerialization.jsonObject` heap allocations
//! across Claude Code (`~/.claude/projects/*/*.jsonl`), Codex (`~/.codex/sessions/**/*.jsonl`),
//! and Antigravity (`PLANNER_RESPONSE` steps) with a streaming UTF-8 cursor that skips 100 KB+
//! message/thinking payloads in-place with zero heap allocations.

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ClaudeLineRow {
    pub key: String,
    pub epoch_ms: i64,
    pub input: i64,
    pub output: i64,
    pub cache_read: i64,
    pub cache_create: i64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CodexTokenRow {
    pub epoch_ms: i64,
    pub fresh_input: i64,
    pub output: i64,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct CodexWindowRow {
    pub used_percent: f64,
    pub window_minutes: i64,
    pub resets_at_sec: f64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct CodexLimitsRow {
    pub observed_ms: i64,
    pub primary: Option<CodexWindowRow>,
    pub secondary: Option<CodexWindowRow>,
    pub plan: Option<String>,
}

// ============================================================================
// Zero-allocation RFC 3339 / ISO-8601 Timestamp Parser
// ============================================================================

#[inline]
const fn is_leap(y: i32) -> bool {
    (y % 4 == 0 && y % 100 != 0) || (y % 400 == 0)
}

#[inline]
const fn days_in_month(y: i32, m: u32) -> u32 {
    match m {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if is_leap(y) {
                29
            } else {
                28
            }
        }
        _ => 0,
    }
}

fn days_from_civil(y: i32, m: u32, d: u32) -> i64 {
    let y = (y as i64) - if m <= 2 { 1 } else { 0 };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = (y - era * 400) as u64;
    let m_adj = if m > 2 { m - 3 } else { m + 9 } as u64;
    let doy = (153 * m_adj + 2) / 5 + (d as u64) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + (doe as i64) - 719_468
}

#[inline]
fn parse_digits(b: &[u8]) -> Option<u32> {
    if b.is_empty() {
        return None;
    }
    let mut acc = 0u32;
    for &ch in b {
        if !ch.is_ascii_digit() {
            return None;
        }
        acc = acc.checked_mul(10)?.checked_add((ch - b'0') as u32)?;
    }
    Some(acc)
}

/// Parses an ISO-8601 / RFC 3339 timestamp (`YYYY-MM-DDTHH:MM:SS[.fff...][Z|±HH:MM|±HHMM]`)
/// into Unix epoch milliseconds with zero heap allocations.
pub fn parse_iso8601_epoch_ms(raw: &str) -> Option<i64> {
    let b = raw.trim().as_bytes();
    if b.len() < 20 {
        return None;
    }
    if b[4] != b'-' || b[7] != b'-' || (b[10] != b'T' && b[10] != b't' && b[10] != b' ') {
        return None;
    }
    if b[13] != b':' || b[16] != b':' {
        return None;
    }
    let year = parse_digits(&b[0..4])? as i32;
    let month = parse_digits(&b[5..7])?;
    let day = parse_digits(&b[8..10])?;
    if !(1..=12).contains(&month) || day < 1 || day > days_in_month(year, month) {
        return None;
    }
    let hour = parse_digits(&b[11..13])? as i64;
    let min = parse_digits(&b[14..16])? as i64;
    let sec = parse_digits(&b[17..19])? as i64;
    if hour > 23 || min > 59 || sec > 60 {
        return None;
    }

    let mut pos = 19usize;
    let mut millis = 0i64;
    if pos < b.len() && (b[pos] == b'.' || b[pos] == b',') {
        pos += 1;
        let frac_start = pos;
        while pos < b.len() && b[pos].is_ascii_digit() {
            pos += 1;
        }
        let frac_len = pos - frac_start;
        if frac_len == 0 {
            return None;
        }
        let mut scale = 100i64;
        for &d in b[frac_start..pos].iter().take(3) {
            millis += ((d - b'0') as i64) * scale;
            scale /= 10;
        }
    }

    let tz = &b[pos..];
    let offset_sec: i64 = if tz == b"Z" || tz == b"z" {
        0
    } else if tz.len() >= 3 && (tz[0] == b'+' || tz[0] == b'-') {
        let sign: i64 = if tz[0] == b'-' { -1 } else { 1 };
        let (tz_h, tz_m) = if tz.len() == 6 && tz[3] == b':' {
            (parse_digits(&tz[1..3])? as i64, parse_digits(&tz[4..6])? as i64)
        } else if tz.len() == 5 {
            (parse_digits(&tz[1..3])? as i64, parse_digits(&tz[3..5])? as i64)
        } else if tz.len() == 3 {
            (parse_digits(&tz[1..3])? as i64, 0)
        } else {
            return None;
        };
        if tz_h > 23 || tz_m > 59 {
            return None;
        }
        sign * (tz_h * 3_600 + tz_m * 60)
    } else {
        return None;
    };

    let days = days_from_civil(year, month, day);
    let total_sec = days * 86_400 + hour * 3_600 + min * 60 + sec - offset_sec;
    Some(total_sec * 1_000 + millis)
}

// ============================================================================
// Zero-DOM Streaming JSON Cursor (RFC 8259, depth-bounded, zero heap on skip)
// ============================================================================

#[inline]
fn contains_subslice(haystack: &[u8], needle: &[u8]) -> bool {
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

struct JsonCursor<'a> {
    b: &'a [u8],
    pos: usize,
}

impl<'a> JsonCursor<'a> {
    #[inline]
    fn new(b: &'a [u8]) -> Self {
        Self { b, pos: 0 }
    }

    #[inline]
    fn skip_ws(&mut self) {
        while self.pos < self.b.len() {
            match self.b[self.pos] {
                b' ' | b'\t' | b'\r' | b'\n' => self.pos += 1,
                _ => break,
            }
        }
    }

    #[inline]
    fn peek(&mut self) -> Option<u8> {
        self.skip_ws();
        self.b.get(self.pos).copied()
    }

    /// Reads a JSON string and returns `(raw_inner_bytes, had_escapes)`. Zero heap allocation!
    fn read_raw_string(&mut self) -> Option<(&'a [u8], bool)> {
        self.skip_ws();
        if self.b.get(self.pos) != Some(&b'"') {
            return None;
        }
        self.pos += 1;
        let start = self.pos;
        let mut escaped = false;
        while self.pos < self.b.len() {
            let c = self.b[self.pos];
            if c == b'"' {
                let slice = &self.b[start..self.pos];
                self.pos += 1;
                return Some((slice, escaped));
            }
            if c == b'\\' {
                escaped = true;
                self.pos += 1;
                if self.pos >= self.b.len() {
                    return None;
                }
            }
            self.pos += 1;
        }
        None
    }

    fn read_small_string(&mut self) -> Option<String> {
        let (raw, escaped) = self.read_raw_string()?;
        if !escaped {
            return core::str::from_utf8(raw).ok().map(String::from);
        }
        let s = core::str::from_utf8(raw).ok()?;
        let mut out = String::with_capacity(s.len());
        let mut chars = s.chars();
        while let Some(c) = chars.next() {
            if c != '\\' {
                out.push(c);
                continue;
            }
            match chars.next()? {
                '"' => out.push('"'),
                '\\' => out.push('\\'),
                '/' => out.push('/'),
                'b' => out.push('\u{0008}'),
                'f' => out.push('\u{000C}'),
                'n' => out.push('\n'),
                'r' => out.push('\r'),
                't' => out.push('\t'),
                'u' => {
                    let mut hex = 0u32;
                    for _ in 0..4 {
                        hex = (hex << 4) | chars.next()?.to_digit(16)?;
                    }
                    if let Some(ch) = char::from_u32(hex) {
                        out.push(ch);
                    }
                }
                _ => return None,
            }
        }
        Some(out)
    }

    fn read_number_slice(&mut self) -> Option<&'a str> {
        self.skip_ws();
        let start = self.pos;
        while self.pos < self.b.len() {
            let c = self.b[self.pos];
            if c.is_ascii_digit() || matches!(c, b'-' | b'+' | b'.' | b'e' | b'E') {
                self.pos += 1;
            } else {
                break;
            }
        }
        if self.pos == start {
            return None;
        }
        core::str::from_utf8(&self.b[start..self.pos]).ok()
    }

    fn read_i64(&mut self) -> Option<i64> {
        let s = self.read_number_slice()?;
        if let Ok(v) = s.parse::<i64>() {
            Some(v)
        } else {
            s.parse::<f64>().ok().map(|f| f as i64)
        }
    }

    fn read_f64(&mut self) -> Option<f64> {
        let s = self.read_number_slice()?;
        s.parse::<f64>().ok()
    }

    /// Skips an arbitrary JSON value in-place with zero heap allocations (depth <= 32).
    fn skip_value(&mut self, depth: usize) -> bool {
        if depth > 32 {
            return false;
        }
        let Some(c) = self.peek() else {
            return false;
        };
        match c {
            b'"' => self.read_raw_string().is_some(),
            b'{' => {
                self.pos += 1;
                if self.peek() == Some(b'}') {
                    self.pos += 1;
                    return true;
                }
                loop {
                    if self.read_raw_string().is_none() {
                        return false;
                    }
                    if self.peek() != Some(b':') {
                        return false;
                    }
                    self.pos += 1;
                    if !self.skip_value(depth + 1) {
                        return false;
                    }
                    match self.peek() {
                        Some(b',') => self.pos += 1,
                        Some(b'}') => {
                            self.pos += 1;
                            return true;
                        }
                        _ => return false,
                    }
                }
            }
            b'[' => {
                self.pos += 1;
                if self.peek() == Some(b']') {
                    self.pos += 1;
                    return true;
                }
                loop {
                    if !self.skip_value(depth + 1) {
                        return false;
                    }
                    match self.peek() {
                        Some(b',') => self.pos += 1,
                        Some(b']') => {
                            self.pos += 1;
                            return true;
                        }
                        _ => return false,
                    }
                }
            }
            b't' => {
                if self.b.get(self.pos..self.pos + 4) == Some(b"true") {
                    self.pos += 4;
                    true
                } else {
                    false
                }
            }
            b'f' => {
                if self.b.get(self.pos..self.pos + 5) == Some(b"false") {
                    self.pos += 5;
                    true
                } else {
                    false
                }
            }
            b'n' => {
                if self.b.get(self.pos..self.pos + 4) == Some(b"null") {
                    self.pos += 4;
                    true
                } else {
                    false
                }
            }
            b'-' | b'0'..=b'9' => self.read_number_slice().is_some(),
            _ => false,
        }
    }

    fn walk_object<F>(&mut self, mut on_field: F) -> bool
    where
        F: FnMut(&[u8], &mut JsonCursor<'a>) -> bool,
    {
        if self.peek() != Some(b'{') {
            return false;
        }
        self.pos += 1;
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return true;
        }
        loop {
            let Some((key_bytes, _)) = self.read_raw_string() else {
                return false;
            };
            if self.peek() != Some(b':') {
                return false;
            }
            self.pos += 1;
            if !on_field(key_bytes, self) {
                return false;
            }
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b'}') => {
                    self.pos += 1;
                    return true;
                }
                _ => return false,
            }
        }
    }
}

// ============================================================================
// Claude Code, Antigravity & Codex Parsers
// ============================================================================

pub fn parse_claude_line(line: &[u8]) -> Option<ClaudeLineRow> {
    if !contains_subslice(line, b"\"usage\"") || !contains_subslice(line, b"\"assistant\"") {
        return None;
    }
    let mut cur = JsonCursor::new(line);
    let mut is_assistant = false;
    let mut req_id = String::new();
    let mut timestamp_ms: Option<i64> = None;
    let mut msg_id: Option<String> = None;
    let mut has_usage = false;
    let mut input = 0i64;
    let mut output = 0i64;
    let mut cache_read = 0i64;
    let mut cache_create = 0i64;

    let ok = cur.walk_object(|key, c| match key {
        b"type" => {
            if let Some((v, _)) = c.read_raw_string() {
                is_assistant = v == b"assistant";
                true
            } else {
                c.skip_value(1)
            }
        }
        b"requestId" => {
            if c.peek() == Some(b'"') {
                if let Some(s) = c.read_small_string() {
                    req_id = s;
                    true
                } else {
                    false
                }
            } else {
                c.skip_value(1)
            }
        }
        b"timestamp" => {
            if c.peek() == Some(b'"') {
                if let Some((raw, false)) = c.read_raw_string() {
                    if let Ok(s) = core::str::from_utf8(raw) {
                        timestamp_ms = parse_iso8601_epoch_ms(s);
                    }
                    true
                } else {
                    false
                }
            } else {
                c.skip_value(1)
            }
        }
        b"message" if c.peek() == Some(b'{') => c.walk_object(|mkey, mc| match mkey {
            b"id" if mc.peek() == Some(b'"') => {
                msg_id = mc.read_small_string();
                msg_id.is_some()
            }
            b"usage" if mc.peek() == Some(b'{') => {
                has_usage = true;
                mc.walk_object(|ukey, uc| match ukey {
                    b"input_tokens" => {
                        input = uc.read_i64().unwrap_or(0);
                        true
                    }
                    b"output_tokens" => {
                        output = uc.read_i64().unwrap_or(0);
                        true
                    }
                    b"cache_read_input_tokens" => {
                        cache_read = uc.read_i64().unwrap_or(0);
                        true
                    }
                    b"cache_creation_input_tokens" => {
                        cache_create = uc.read_i64().unwrap_or(0);
                        true
                    }
                    _ => uc.skip_value(3),
                })
            }
            // Skips 100 KB+ "content" / "thinking" arrays with ZERO heap allocations!
            _ => mc.skip_value(2),
        }),
        _ => c.skip_value(1),
    });

    if !ok || !is_assistant || !has_usage {
        return None;
    }
    let id = msg_id?;
    let epoch_ms = timestamp_ms?;
    Some(ClaudeLineRow {
        key: format!("{id}|{req_id}"),
        epoch_ms,
        input,
        output,
        cache_read,
        cache_create,
    })
}

#[inline]
fn valid_usage_count(v: Option<i64>) -> Option<i64> {
    let n = v?;
    if (0..=100_000_000).contains(&n) {
        Some(n)
    } else {
        None
    }
}

pub fn parse_antigravity_step(line: &[u8], conversation: &str) -> Option<ClaudeLineRow> {
    if !contains_subslice(line, b"\"PLANNER_RESPONSE\"") {
        return None;
    }
    let mut cur = JsonCursor::new(line);
    let mut is_planner = false;
    let mut is_done = false;
    let mut step_index: Option<i64> = None;
    let mut created_ms: Option<i64> = None;
    let mut input: Option<i64> = None;
    let mut output: Option<i64> = None;
    let mut cache_read: i64 = 0;

    let ok = cur.walk_object(|key, c| match key {
        b"type" => {
            if let Some((v, _)) = c.read_raw_string() {
                is_planner = v == b"PLANNER_RESPONSE";
                true
            } else {
                c.skip_value(1)
            }
        }
        b"status" => {
            if let Some((v, _)) = c.read_raw_string() {
                is_done = v == b"DONE";
                true
            } else {
                c.skip_value(1)
            }
        }
        b"step_index" => {
            step_index = valid_usage_count(c.read_i64());
            step_index.is_some()
        }
        b"created_at" => {
            if let Some((raw, false)) = c.read_raw_string() {
                if let Ok(s) = core::str::from_utf8(raw) {
                    created_ms = parse_iso8601_epoch_ms(s);
                }
                true
            } else {
                c.skip_value(1)
            }
        }
        b"input_tokens" => {
            input = valid_usage_count(c.read_i64());
            input.is_some()
        }
        b"output_tokens" => {
            output = valid_usage_count(c.read_i64());
            output.is_some()
        }
        b"cache_read_tokens" => {
            if c.peek().is_some_and(|b| b.is_ascii_digit() || b == b'-') {
                cache_read = valid_usage_count(c.read_i64()).unwrap_or(0);
                true
            } else {
                c.skip_value(1)
            }
        }
        _ => c.skip_value(1),
    });

    if !ok || !is_planner || !is_done {
        return None;
    }
    let idx = step_index?;
    let epoch_ms = created_ms?;
    let inp = input?;
    let out = output?;
    Some(ClaudeLineRow {
        key: format!("{conversation}|{idx}"),
        epoch_ms,
        input: inp,
        output: out,
        cache_read,
        cache_create: 0,
    })
}

pub fn parse_codex_tokens(line: &[u8]) -> Option<CodexTokenRow> {
    if !contains_subslice(line, b"\"token_count\"") {
        return None;
    }
    let mut cur = JsonCursor::new(line);
    let mut timestamp_ms: Option<i64> = None;
    let mut is_token_count = false;
    let mut has_total = false;
    let mut input = 0i64;
    let mut cached = 0i64;
    let mut cache_write = 0i64;
    let mut output = 0i64;

    let ok = cur.walk_object(|key, c| match key {
        b"timestamp" if c.peek() == Some(b'"') => {
            if let Some((raw, false)) = c.read_raw_string() {
                if let Ok(s) = core::str::from_utf8(raw) {
                    timestamp_ms = parse_iso8601_epoch_ms(s);
                }
                true
            } else {
                false
            }
        }
        b"payload" if c.peek() == Some(b'{') => c.walk_object(|pkey, pc| match pkey {
            b"type" => {
                if let Some((v, _)) = pc.read_raw_string() {
                    is_token_count = v == b"token_count";
                    true
                } else {
                    pc.skip_value(2)
                }
            }
            b"info" if pc.peek() == Some(b'{') => pc.walk_object(|ikey, ic| match ikey {
                b"total_token_usage" if ic.peek() == Some(b'{') => {
                    has_total = true;
                    ic.walk_object(|tkey, tc| match tkey {
                        b"input_tokens" => {
                            input = tc.read_i64().unwrap_or(0);
                            true
                        }
                        b"cached_input_tokens" => {
                            cached = tc.read_i64().unwrap_or(0);
                            true
                        }
                        b"cache_write_input_tokens" => {
                            cache_write = tc.read_i64().unwrap_or(0);
                            true
                        }
                        b"output_tokens" => {
                            output = tc.read_i64().unwrap_or(0);
                            true
                        }
                        _ => tc.skip_value(4),
                    })
                }
                _ => ic.skip_value(3),
            }),
            _ => pc.skip_value(2),
        }),
        _ => c.skip_value(1),
    });

    if !ok || !is_token_count || !has_total {
        return None;
    }
    let epoch_ms = timestamp_ms?;
    let fresh_input = (input - cached).max(0) + cache_write;
    Some(CodexTokenRow {
        epoch_ms,
        fresh_input,
        output,
    })
}

fn parse_codex_window_obj(c: &mut JsonCursor<'_>) -> Option<CodexWindowRow> {
    if c.peek() != Some(b'{') {
        let _ = c.skip_value(3);
        return None;
    }
    let mut used: Option<f64> = None;
    let mut mins: Option<i64> = None;
    let mut reset: Option<f64> = None;
    let ok = c.walk_object(|k, wc| match k {
        b"used_percent" => {
            used = wc.read_f64();
            used.is_some()
        }
        b"window_minutes" => {
            mins = wc.read_i64();
            mins.is_some()
        }
        b"resets_at" => {
            reset = wc.read_f64();
            reset.is_some()
        }
        _ => wc.skip_value(4),
    });
    if !ok {
        return None;
    }
    Some(CodexWindowRow {
        used_percent: used?.clamp(0.0, 100.0),
        window_minutes: mins?,
        resets_at_sec: reset?,
    })
}

fn search_rate_limits_in_value(
    c: &mut JsonCursor<'_>,
    depth: usize,
    out_primary: &mut Option<CodexWindowRow>,
    out_secondary: &mut Option<CodexWindowRow>,
    out_plan: &mut Option<String>,
    found_rl: &mut bool,
) -> bool {
    if depth > 24 {
        return false;
    }
    match c.peek() {
        Some(b'{') => c.walk_object(|k, sub| {
            if !*found_rl && k == b"rate_limits" && sub.peek() == Some(b'{') {
                *found_rl = true;
                return sub.walk_object(|rk, rc| match rk {
                    b"primary" => {
                        *out_primary = parse_codex_window_obj(rc);
                        true
                    }
                    b"secondary" => {
                        *out_secondary = parse_codex_window_obj(rc);
                        true
                    }
                    b"plan_type" => {
                        if rc.peek() == Some(b'"') {
                            *out_plan = rc.read_small_string();
                            out_plan.is_some()
                        } else {
                            rc.skip_value(depth + 2)
                        }
                    }
                    _ => rc.skip_value(depth + 2),
                });
            }
            search_rate_limits_in_value(sub, depth + 1, out_primary, out_secondary, out_plan, found_rl)
        }),
        Some(b'[') => {
            c.pos += 1;
            if c.peek() == Some(b']') {
                c.pos += 1;
                return true;
            }
            loop {
                if !search_rate_limits_in_value(
                    c,
                    depth + 1,
                    out_primary,
                    out_secondary,
                    out_plan,
                    found_rl,
                ) {
                    return false;
                }
                match c.peek() {
                    Some(b',') => c.pos += 1,
                    Some(b']') => {
                        c.pos += 1;
                        return true;
                    }
                    _ => return false,
                }
            }
        }
        _ => c.skip_value(depth + 1),
    }
}

pub fn parse_codex_limits(line: &[u8]) -> Option<CodexLimitsRow> {
    if !contains_subslice(line, b"rate_limits") {
        return None;
    }
    let mut cur = JsonCursor::new(line);
    let mut timestamp_ms: Option<i64> = None;
    let mut primary: Option<CodexWindowRow> = None;
    let mut secondary: Option<CodexWindowRow> = None;
    let mut plan: Option<String> = None;
    let mut found_rl = false;

    let ok = cur.walk_object(|key, c| {
        if key == b"timestamp" && c.peek() == Some(b'"') {
            if let Some((raw, false)) = c.read_raw_string() {
                if let Ok(s) = core::str::from_utf8(raw) {
                    timestamp_ms = parse_iso8601_epoch_ms(s);
                }
                return true;
            }
            return false;
        }
        if !found_rl && key == b"rate_limits" && c.peek() == Some(b'{') {
            found_rl = true;
            return c.walk_object(|rk, rc| match rk {
                b"primary" => {
                    primary = parse_codex_window_obj(rc);
                    true
                }
                b"secondary" => {
                    secondary = parse_codex_window_obj(rc);
                    true
                }
                b"plan_type" => {
                    if rc.peek() == Some(b'"') {
                        plan = rc.read_small_string();
                        plan.is_some()
                    } else {
                        rc.skip_value(2)
                    }
                }
                _ => rc.skip_value(2),
            });
        }
        search_rate_limits_in_value(c, 1, &mut primary, &mut secondary, &mut plan, &mut found_rl)
    });

    if !ok || !found_rl || (primary.is_none() && secondary.is_none()) {
        return None;
    }
    // Matches Swift `distantPast` sentinel (`-62_135_769_600_000` ms) when top-level timestamp is absent.
    let observed_ms = timestamp_ms.unwrap_or(-62_135_769_600_000);
    Some(CodexLimitsRow {
        observed_ms,
        primary,
        secondary,
        plan,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn iso8601_parser_handles_utc_fractional_and_offsets() {
        assert_eq!(parse_iso8601_epoch_ms("1970-01-01T00:00:00Z"), Some(0));
        assert_eq!(
            parse_iso8601_epoch_ms("2026-10-13T09:00:01.500Z"),
            Some(1_791_882_001_500)
        );
        assert_eq!(
            parse_iso8601_epoch_ms("2026-10-13T16:00:01.5+07:00"),
            Some(1_791_882_001_500)
        );
        assert_eq!(parse_iso8601_epoch_ms("2026-02-29T00:00:00Z"), None); // 2026 not leap
    }

    #[test]
    fn parses_claude_antigravity_and_codex_jsonl_without_dom() {
        let claude = br#"{"type":"assistant","requestId":"r1","timestamp":"2026-10-13T09:00:01.000Z","message":{"id":"m1","content":[{"type":"text","text":"escaped \"quote\" inside huge block"}],"usage":{"input_tokens":2,"cache_creation_input_tokens":50,"cache_read_input_tokens":100,"output_tokens":969}}}"#;
        let row = parse_claude_line(claude).unwrap();
        assert_eq!(row.key, "m1|r1");
        assert_eq!(row.input, 2);
        assert_eq!(row.cache_create, 50);
        assert_eq!(row.cache_read, 100);
        assert_eq!(row.output, 969);

        let ag = br#"{"type":"PLANNER_RESPONSE","status":"DONE","step_index":17,"created_at":"2026-11-27T00:00:00Z","input_tokens":420,"output_tokens":30,"cache_read_tokens":1200}"#;
        let ag_row = parse_antigravity_step(ag, "abc").unwrap();
        assert_eq!(ag_row.key, "abc|17");
        assert_eq!(ag_row.input, 420);
        assert_eq!(ag_row.output, 30);

        let codex_tok = br#"{"timestamp":"2026-09-23T09:33:09.422Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":19035,"cached_input_tokens":3968,"cache_write_input_tokens":0,"output_tokens":132}}}}"#;
        let ct = parse_codex_tokens(codex_tok).unwrap();
        assert_eq!(ct.fresh_input, 19035 - 3968);
        assert_eq!(ct.output, 132);

        let codex_lim = br#"{"timestamp":"2026-09-17T10:55:31.546Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":10.0,"window_minutes":300,"resets_at":1789660056},"secondary":null,"plan_type":"plus"}}}"#;
        let cl = parse_codex_limits(codex_lim).unwrap();
        assert_eq!(cl.primary.unwrap().window_minutes, 300);
        assert!(cl.secondary.is_none());
        assert_eq!(cl.plan.as_deref(), Some("plus"));
    }
}
