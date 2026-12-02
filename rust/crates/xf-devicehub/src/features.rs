//! Standout Ferret feature engines in pure safe Rust (`#![forbid(unsafe_code)]`):
//! - Discovery (`"FRT\x01"` UDP packet codec, Bonjour TXT, Quiet Network salted hash)
//! - Clipboard (`content_hash`, 15s echo-suppression ring, 2-min Offline Grace Slot, URL classifier)
//! - Drop (`sanitize_relative_path` against `..`, `\`, Bidi overrides, Windows reserved names; non-overwriting names)
//! - Wake-on-LAN (102-byte Magic Packet)
//! - Handoff Safe-URI validator (blocks `javascript:`, `file://`, `data:`)
//! - Notification Anti-Flood (`3/app/min`, `6/device/min`) + OTP detector & code extractor
//! - Media clock-skew-free position extrapolator
//! - Connection Doctor diagnostics + IP anonymizer (`192.168.x.x`)

use crate::crypto::sha256;
use crate::proto::{Announce, FormFactor, Platform};
use std::collections::BTreeMap;
use std::string::String;
use std::vec::Vec;

pub const UDP_ANNOUNCE_MAGIC: [u8; 4] = [0x46, 0x52, 0x54, 0x01]; // "FRT\x01"
pub const DEFAULT_TCP_PORT: u16 = 47640;
pub const DEFAULT_UDP_PORT: u16 = 47641;
pub const MULTICAST_IPV4: &str = "239.255.70.84";

// ============================================================================
// Discovery: UDP "FRT\x01" + Bonjour TXT + Quiet Network Fingerprint
// ============================================================================

/// Encodes `Announce` with the mandatory 4-byte `"FRT\x01"` UDP header.
pub fn encode_udp_announce(announce: &Announce) -> Vec<u8> {
    let body = announce.encode();
    let mut pkt = Vec::with_capacity(4 + body.len());
    pkt.extend_from_slice(&UDP_ANNOUNCE_MAGIC);
    pkt.extend_from_slice(&body);
    pkt
}

/// Decodes a UDP datagram starting with `"FRT\x01"` into an `Announce`.
pub fn decode_udp_announce(datagram: &[u8]) -> Result<Announce, &'static str> {
    if datagram.len() < 4 || datagram[..4] != UDP_ANNOUNCE_MAGIC {
        return Err("missing FRT\\x01 magic prefix");
    }
    Announce::decode(&datagram[4..])
}

/// Formats the 5 Bonjour `_ferret._tcp` TXT key-value pairs (`v`, `id`, `n`, `p`, `f`).
pub fn bonjour_txt_pairs(
    device_id: &str,
    name: &str,
    platform: Platform,
    form_factor: FormFactor,
) -> Vec<(String, String)> {
    vec![
        (String::from("v"), String::from("1")),
        (String::from("id"), String::from(device_id)),
        (String::from("n"), String::from(name)),
        (String::from("p"), format!("{}", platform as u32)),
        (String::from("f"), format!("{}", form_factor as u32)),
    ]
}

/// Computes a privacy-preserving Quiet Network fingerprint (`SHA256(salt || subnet_cidr || gateway_id)`).
pub fn quiet_network_fingerprint(salt: &[u8; 16], subnet_cidr: &str, gateway_id: &str) -> [u8; 32] {
    let mut buf = Vec::with_capacity(16 + subnet_cidr.len() + 1 + gateway_id.len());
    buf.extend_from_slice(salt);
    buf.extend_from_slice(subnet_cidr.as_bytes());
    buf.push(b'|');
    buf.extend_from_slice(gateway_id.as_bytes());
    sha256(&buf)
}

// ============================================================================
// Clipboard Engine: Content Hash, Echo Suppression (15s), 2-Min Offline Grace
// ============================================================================

/// Computes `SHA256([kind_byte] || payload)` for `ClipItem.content_hash`.
pub fn clip_content_hash(kind: u32, payload: &[u8]) -> [u8; 32] {
    let mut h = crate::crypto::Sha256::new();
    h.update(&[kind as u8]);
    h.update(payload);
    h.finalize()
}

/// Classifies plain text as `3` (`CLIP_KIND_URL`) if it is a single valid `http://` or `https://` URL, else `1` (`CLIP_KIND_TEXT`).
pub fn classify_clip_text(text: &str) -> u32 {
    let trimmed = text.trim();
    if trimmed.is_empty() || trimmed.chars().any(|c| c.is_whitespace()) {
        return 1;
    }
    let lower = trimmed.to_ascii_lowercase();
    if (lower.starts_with("https://") || lower.starts_with("http://")) && trimmed.len() > 8 {
        3
    } else {
        1
    }
}

pub struct ClipboardSyncEngine {
    recent_inbound: Vec<([u8; 32], u64)>,
    grace_slot: Option<(Vec<u8>, u64)>,
}

impl Default for ClipboardSyncEngine {
    fn default() -> Self {
        Self::new()
    }
}

impl ClipboardSyncEngine {
    pub const ECHO_TTL_MS: u64 = 15_000;
    pub const OFFLINE_GRACE_MS: u64 = 120_000;

    pub const fn new() -> Self {
        Self {
            recent_inbound: Vec::new(),
            grace_slot: None,
        }
    }

    pub fn record_inbound(&mut self, hash: [u8; 32], now_ms: u64) {
        let cutoff = now_ms.saturating_sub(Self::ECHO_TTL_MS);
        self.recent_inbound.retain(|&(_, ts)| ts >= cutoff);
        self.recent_inbound.push((hash, now_ms));
    }

    /// Returns `true` if a local pasteboard change matches a recently written remote clip (prevents ping-pong loop).
    pub fn should_suppress_outbound(&mut self, hash: &[u8; 32], now_ms: u64) -> bool {
        let cutoff = now_ms.saturating_sub(Self::ECHO_TTL_MS);
        self.recent_inbound.retain(|&(_, ts)| ts >= cutoff);
        self.recent_inbound.iter().any(|(h, _)| h == hash)
    }

    /// Stores the latest outbound serialized `ClipPush` when no peers are online so reconnecting within 2 minutes delivers it.
    pub fn store_offline_grace(&mut self, encoded_push: Vec<u8>, copied_at_ms: u64) {
        self.grace_slot = Some((encoded_push, copied_at_ms));
    }

    pub fn take_valid_offline_grace(&mut self, now_ms: u64) -> Option<Vec<u8>> {
        let (payload, ts) = self.grace_slot.take()?;
        if now_ms.saturating_sub(ts) <= Self::OFFLINE_GRACE_MS {
            Some(payload)
        } else {
            None
        }
    }
}

// ============================================================================
// Drop File Sanitizer & Non-Overwriting Name Resolver
// ============================================================================

fn is_bidi_or_control(ch: char) -> bool {
    let u = ch as u32;
    u < 0x20
        || u == 0x7f
        || (0x202a..=0x202e).contains(&u)
        || (0x2066..=0x2069).contains(&u)
        || u == 0x200e
        || u == 0x200f
}

fn is_windows_reserved_stem(component: &str) -> bool {
    let stem = component.split('.').next().unwrap_or(component);
    let up = stem.to_ascii_uppercase();
    matches!(
        up.as_str(),
        "CON"
            | "PRN"
            | "AUX"
            | "NUL"
            | "COM1"
            | "COM2"
            | "COM3"
            | "COM4"
            | "COM5"
            | "COM6"
            | "COM7"
            | "COM8"
            | "COM9"
            | "LPT1"
            | "LPT2"
            | "LPT3"
            | "LPT4"
            | "LPT5"
            | "LPT6"
            | "LPT7"
            | "LPT8"
            | "LPT9"
    )
}

fn validate_path_component(part: &str) -> Result<String, &'static str> {
    let trimmed = part.trim().trim_end_matches('.');
    if trimmed.is_empty() || trimmed == "." || trimmed == ".." {
        return Err("invalid empty or dot path component");
    }
    if trimmed.contains('/') || trimmed.contains('\\') || trimmed.contains(':') {
        return Err("path separator or drive colon in component");
    }
    if trimmed.chars().any(is_bidi_or_control) {
        return Err("control or Unicode Bidi override character in filename");
    }
    if is_windows_reserved_stem(trimmed) {
        return Err("reserved device filename");
    }
    if trimmed.len() > 240 {
        return Err("filename component exceeds 240 bytes");
    }
    Ok(String::from(trimmed))
}

/// Validates `FileInfo.folder` and `FileInfo.name` so nothing can ever escape `~/Downloads/XFinder`.
/// Returns `(cleaned_folder_parts, cleaned_filename)`.
pub fn sanitize_drop_relative_path(
    folder: &str,
    filename: &str,
) -> Result<(Vec<String>, String), &'static str> {
    let clean_name = validate_path_component(filename)?;
    if folder.is_empty() {
        return Ok((Vec::new(), clean_name));
    }
    if folder.starts_with('/') || folder.contains('\\') {
        return Err("folder path must be relative with forward slashes");
    }
    let mut parts = Vec::new();
    for raw in folder.split('/') {
        if raw.is_empty() {
            return Err("empty segment in relative folder path");
        }
        parts.push(validate_path_component(raw)?);
        if parts.len() > 32 {
            return Err("folder nesting exceeds 32 levels");
        }
    }
    Ok((parts, clean_name))
}

/// Generates a non-overwriting candidate name (`report (1).pdf`, `Archive (2).tar.gz`).
pub fn unique_non_overwriting_name<F>(original_name: &str, mut exists: F) -> String
where
    F: FnMut(&str) -> bool,
{
    if !exists(original_name) {
        return String::from(original_name);
    }
    let (stem, ext) = split_compound_extension(original_name);
    for n in 1..=9999 {
        let candidate = if ext.is_empty() {
            format!("{} ({})", stem, n)
        } else {
            format!("{} ({}).{}", stem, n, ext)
        };
        if !exists(&candidate) {
            return candidate;
        }
    }
    format!("{}-{}", original_name, 10_000)
}

fn split_compound_extension(name: &str) -> (&str, &str) {
    let lower = name.to_ascii_lowercase();
    for compound in [".tar.gz", ".tar.xz", ".tar.bz2", ".tar.zst"] {
        if lower.ends_with(compound) && name.len() > compound.len() {
            let split_at = name.len() - compound.len();
            return (&name[..split_at], &name[split_at + 1..]);
        }
    }
    if let Some(dot) = name.rfind('.') {
        if dot > 0 && dot + 1 < name.len() {
            return (&name[..dot], &name[dot + 1..]);
        }
    }
    (name, "")
}

// ============================================================================
// Standout Ferret Utilities: Wake-on-LAN, Handoff Guard, OTP & Anti-Flood, Media, Doctor
// ============================================================================

/// Builds a 102-byte IEEE 802.3 Wake-on-LAN Magic Packet (`6 * 0xFF` + `16 * MAC`).
pub fn build_wol_magic_packet(mac: &[u8; 6]) -> [u8; 102] {
    let mut pkt = [0xffu8; 102];
    for i in 0..16 {
        let start = 6 + i * 6;
        pkt[start..start + 6].copy_from_slice(mac);
    }
    pkt
}

/// Parses `"AA:BB:CC:DD:EE:FF"` or `"AA-BB-CC-DD-EE-FF"` into `[u8; 6]`.
pub fn parse_mac_address(s: &str) -> Result<[u8; 6], &'static str> {
    let parts: Vec<&str> = s.trim().split([':', '-']).collect();
    if parts.len() != 6 {
        return Err("MAC address must have 6 hex octets");
    }
    let mut mac = [0u8; 6];
    for (i, part) in parts.iter().enumerate() {
        if part.len() != 2 {
            return Err("MAC octet must be 2 hex digits");
        }
        mac[i] = u8::from_str_radix(part, 16).map_err(|_| "invalid hex in MAC address")?;
    }
    if mac == [0u8; 6] || mac == [0xffu8; 6] {
        return Err("broadcast or zero MAC address is invalid for Wake-on-LAN");
    }
    Ok(mac)
}

/// Strict URI scheme validator for `Handoff` (`http`, `https`, `mailto`, `geo` only).
/// Blocks `javascript:`, `data:`, `file://`, `vbscript:`, and arbitrary OS settings schemes.
pub fn is_safe_handoff_uri(uri: &str) -> bool {
    let trimmed = uri.trim();
    if trimmed.is_empty() || trimmed.len() > 4096 || trimmed.chars().any(is_bidi_or_control) {
        return false;
    }
    let lower = trimmed.to_ascii_lowercase();
    lower.starts_with("https://")
        || lower.starts_with("http://")
        || lower.starts_with("mailto:")
        || lower.starts_with("geo:")
}

/// Extracts a 4–8 digit OTP / 2FA verification code when surrounding keywords indicate a one-time code.
pub fn extract_otp_code(title: &str, body: &str) -> Option<String> {
    let combined = format!("{} {}", title, body);
    let lower = combined.to_lowercase();
    let otp_keywords = [
        "otp",
        "verification",
        "verify",
        "security code",
        "login code",
        "sign-in code",
        "passcode",
        "2fa",
        "one-time",
        "mã xác thực",
        "mã xác minh",
        "mã otp",
        "mã đăng nhập",
        "ma xac thuc",
        "ma otp",
    ];
    if !otp_keywords.iter().any(|kw| lower.contains(kw)) {
        return None;
    }

    // Tokenize non-alphanumeric boundaries and find the best 4..=8 ASCII digit token
    let mut best: Option<&str> = None;
    for raw_tok in combined.split(|c: char| !c.is_ascii_alphanumeric() && c != '$' && c != ':') {
        if raw_tok.starts_with('$') || raw_tok.contains(':') {
            continue;
        }
        if (4..=8).contains(&raw_tok.len()) && raw_tok.bytes().all(|b| b.is_ascii_digit()) {
            // Skip plain 4-digit calendar years (2020..2035) unless 6+ digits
            if raw_tok.len() == 4 {
                if let Ok(yr) = raw_tok.parse::<u16>() {
                    if (2020..=2035).contains(&yr) {
                        continue;
                    }
                }
            }
            // Prefer 6-digit codes immediately
            if raw_tok.len() == 6 {
                return Some(String::from(raw_tok));
            }
            if best.is_none() {
                best = Some(raw_tok);
            }
        }
    }
    best.map(String::from)
}

/// Anti-flood limiter for mirrored phone notifications (`3/app/min`, `6/device/min`).
#[derive(Default)]
pub struct NotificationRateLimiter {
    per_app_ms: BTreeMap<String, Vec<u64>>,
    device_ms: Vec<u64>,
}

impl NotificationRateLimiter {
    pub const MAX_PER_APP_PER_MIN: usize = 3;
    pub const MAX_PER_DEVICE_PER_MIN: usize = 6;

    pub const fn new() -> Self {
        Self {
            per_app_ms: BTreeMap::new(),
            device_ms: Vec::new(),
        }
    }

    pub fn should_present_banner(&mut self, app_package: &str, now_ms: u64) -> bool {
        let cutoff = now_ms.saturating_sub(60_000);
        self.device_ms.retain(|&ts| ts >= cutoff);
        if self.device_ms.len() >= Self::MAX_PER_DEVICE_PER_MIN {
            return false;
        }
        let app_vec = self.per_app_ms.entry(String::from(app_package)).or_default();
        app_vec.retain(|&ts| ts >= cutoff);
        if app_vec.len() >= Self::MAX_PER_APP_PER_MIN {
            return false;
        }
        app_vec.push(now_ms);
        self.device_ms.push(now_ms);
        true
    }
}

/// Extrapolates `MediaPlayer` playback position on the receiver's monotonic/wall clock without clock-skew jumps.
pub fn extrapolate_media_position_ms(
    position_ms: u64,
    position_at_ms: u64,
    sender_sent_at_ms: u64,
    received_at_ms: u64,
    now_ms: u64,
    playback_rate: f32,
    is_playing: bool,
    duration_ms: u64,
) -> u64 {
    if !is_playing {
        return if duration_ms > 0 {
            core::cmp::min(position_ms, duration_ms)
        } else {
            position_ms
        };
    }
    let sender_age = sender_sent_at_ms.saturating_sub(position_at_ms);
    let local_age = now_ms.saturating_sub(received_at_ms);
    let total_elapsed = sender_age.saturating_add(local_age);
    let rate = if playback_rate <= 0.0 {
        1.0_f64
    } else {
        playback_rate as f64
    };
    let advanced = position_ms.saturating_add(((total_elapsed as f64) * rate) as u64);
    if duration_ms > 0 {
        core::cmp::min(advanced, duration_ms)
    } else {
        advanced
    }
}

/// Checks if an IPv4 string belongs to a local LAN or personal mesh VPN (`10/8`, `172.16/12`, `192.168/16`, `169.254/16`, `100.64/10`).
pub fn is_private_or_mesh_ipv4(ip: &str) -> bool {
    let octets: Vec<u8> = ip
        .trim()
        .split('.')
        .filter_map(|p| p.parse::<u8>().ok())
        .collect();
    if octets.len() != 4 {
        return false;
    }
    match (octets[0], octets[1]) {
        (10, _) => true,
        (172, 16..=31) => true,
        (192, 168) => true,
        (169, 254) => true,
        (100, 64..=127) => true, // Tailscale / CGNAT mesh
        (127, _) => true,
        _ => false,
    }
}

/// Anonymizes IPv4 addresses (`192.168.1.42` -> `192.168.x.x`) in Connection Doctor reports.
pub fn anonymize_ipv4(ip: &str) -> String {
    let parts: Vec<&str> = ip.trim().split('.').collect();
    if parts.len() == 4 && parts.iter().all(|p| p.parse::<u8>().is_ok()) {
        format!("{}.{}.x.x", parts[0], parts[1])
    } else {
        String::from("x.x.x.x")
    }
}

/// Diagnoses corporate VPN tunnel hijack when `route -n get <lan_ip>` resolves to `utun*` while target IP is RFC1918 LAN.
pub fn is_corporate_vpn_hijacking_lan(target_ip: &str, route_interface: &str) -> bool {
    let octets: Vec<u8> = target_ip
        .trim()
        .split('.')
        .filter_map(|p| p.parse::<u8>().ok())
        .collect();
    if octets.len() != 4 {
        return false;
    }
    let is_rfc1918 = matches!(
        (octets[0], octets[1]),
        (10, _) | (172, 16..=31) | (192, 168)
    );
    is_rfc1918 && route_interface.trim().starts_with("utun")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn udp_announce_requires_frt01_magic() {
        let ann = Announce {
            protocol_version: 1,
            device_id: String::from("aleqetvlb6nkhnge"),
            name: String::from("MacBook"),
            platform: Platform::Macos,
            form_factor: FormFactor::Laptop,
            port: 47640,
            reply: false,
        };
        let pkt = encode_udp_announce(&ann);
        assert_eq!(&pkt[..4], b"FRT\x01");
        assert_eq!(decode_udp_announce(&pkt).unwrap(), ann);
        assert!(decode_udp_announce(&pkt[1..]).is_err());
    }

    #[test]
    fn drop_path_sanitizer_blocks_traversal_bidi_and_reserved_names() {
        assert!(sanitize_drop_relative_path("", "../etc/passwd").is_err());
        assert!(sanitize_drop_relative_path("Photos/../../Library", "a.jpg").is_err());
        assert!(sanitize_drop_relative_path("/abs/path", "a.jpg").is_err());
        assert!(sanitize_drop_relative_path("", "invoice\u{202E}fdp.exe").is_err()); // RLO Trojan spoof
        assert!(sanitize_drop_relative_path("", "CON.txt").is_err());
        assert!(sanitize_drop_relative_path("", "aux").is_err());

        let (folders, file) = sanitize_drop_relative_path("Photos/2026", "IMG_001.HEIC").unwrap();
        assert_eq!(folders, vec!["Photos", "2026"]);
        assert_eq!(file, "IMG_001.HEIC");

        let resolved = unique_non_overwriting_name("backup.tar.gz", |cand| {
            cand == "backup.tar.gz" || cand == "backup (1).tar.gz"
        });
        assert_eq!(resolved, "backup (2).tar.gz");
    }

    #[test]
    fn wol_handoff_otp_media_and_vpn_doctor() {
        let mac = parse_mac_address("AA:BB:CC:11:22:33").unwrap();
        let pkt = build_wol_magic_packet(&mac);
        assert_eq!(pkt.len(), 102);
        assert_eq!(&pkt[0..6], &[0xff; 6]);
        assert_eq!(&pkt[6..12], &mac);
        assert_eq!(&pkt[96..102], &mac);

        assert!(is_safe_handoff_uri("https://news.ycombinator.com/item?id=1"));
        assert!(!is_safe_handoff_uri("javascript:alert(1)"));
        assert!(!is_safe_handoff_uri("file:///Users/wolong/.ssh/id_ed25519"));
        assert!(!is_safe_handoff_uri("data:text/html,<script>"));

        assert_eq!(
            extract_otp_code("Vietcombank", "Mã OTP xác thực giao dịch năm 2026 của quý khách là 482910."),
            Some(String::from("482910"))
        );
        assert_eq!(extract_otp_code("Calendar", "Meeting at 1400 in room 2026"), None);

        let pos = extrapolate_media_position_ms(10_000, 50_000, 51_000, 1_000, 4_000, 1.0, true, 60_000);
        assert_eq!(pos, 14_000);

        assert!(is_corporate_vpn_hijacking_lan("192.168.1.25", "utun4"));
        assert!(!is_corporate_vpn_hijacking_lan("100.80.1.5", "utun4"));
        assert_eq!(anonymize_ipv4("192.168.1.42"), "192.168.x.x");
    }
}
