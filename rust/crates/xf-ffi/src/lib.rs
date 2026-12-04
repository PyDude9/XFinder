//! Thin C-ABI boundary (`libxfinder_core.a`) exposing XFinder's pure Rust crates to Swift.
//!
//! All pointer handling is isolated to this single crate; every domain crate underneath
//! (`xf-core-types`, `xf-l10n`, `xf-devicehub`) enforces `#![forbid(unsafe_code)]`.

use core::ffi::c_char;
use core::ptr;
use core::slice;
use std::collections::VecDeque;
use std::string::String;
use std::vec::Vec;

use xf_devicehub::crypto::{
    device_id_from_public_key, sha256, x25519_public_key,
};
use xf_devicehub::features::{
    anonymize_ipv4, build_wol_magic_packet, decode_udp_announce, encode_udp_announce,
    extract_otp_code, is_corporate_vpn_hijacking_lan, is_safe_handoff_uri, parse_mac_address,
    sanitize_drop_relative_path,
};
use xf_devicehub::noise::{
    compute_sas_six_digits, frame_tcp_record, offer_requester_proof, offer_responder_proof,
    verify_offer_requester_proof, verify_offer_responder_proof, verify_sas_commitment,
    EnvelopeStreamReassembler, HandshakeRole, NoiseHandshake, NoiseTransport,
};
use xf_agents::{
    parse_antigravity_step, parse_claude_line, parse_codex_limits, parse_codex_tokens,
    parse_iso8601_epoch_ms,
};
use xf_archive::{
    locate_zip_central_directory, parse_zip_central_directory, resolve_zip64_eocd, ArchiveError,
};
use xf_devicehub::proto::{Announce, FormFactor, PairingOffer, Platform};
use xf_fs_index::{
    cheap_match_folded, fold_vietnamese, fuzzy_score_folded, match_folded, natural_compare,
    SoANameArena,
};
use xf_state::{
    classify_text, clean_tracking_url, eval_safe_arithmetic, looks_like_credit_card,
    matches_clipboard_query, MathError,
};
use xf_storage_scan::{squarify_rects, StorageSession};
use xf_sync_diff::{should_run_daily, validate_sync_pair};

static VERSION_CSTR: &[u8] = concat!("0.5.0", "\0").as_bytes();

/// Owned Rust byte buffer returned across FFI; free with `xf_buf_free`.
#[repr(C)]
pub struct XfByteBuf {
    pub ptr: *mut u8,
    pub len: usize,
    pub cap: usize,
}

impl XfByteBuf {
    pub const fn empty() -> Self {
        Self {
            ptr: ptr::null_mut(),
            len: 0,
            cap: 0,
        }
    }

    pub fn from_vec(mut v: Vec<u8>) -> Self {
        let len = v.len();
        let cap = v.capacity();
        let ptr = v.as_mut_ptr();
        core::mem::forget(v);
        Self { ptr, len, cap }
    }
}

/// Frees a Rust-allocated `XfByteBuf`. Safe to call on an empty/zeroed buffer.
#[no_mangle]
pub unsafe extern "C" fn xf_buf_free(buf: XfByteBuf) {
    if !buf.ptr.is_null() && buf.cap > 0 {
        unsafe {
            let _ = Vec::from_raw_parts(buf.ptr, buf.len, buf.cap);
        }
    }
}

unsafe fn read_slice<'a>(ptr: *const u8, len: usize) -> Option<&'a [u8]> {
    if len == 0 {
        Some(&[])
    } else if ptr.is_null() {
        None
    } else {
        Some(unsafe { slice::from_raw_parts(ptr, len) })
    }
}

unsafe fn read_str<'a>(ptr: *const u8, len: usize) -> Option<&'a str> {
    let bytes = unsafe { read_slice(ptr, len) }?;
    core::str::from_utf8(bytes).ok()
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 4);
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = Vec::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize]);
        out.push(HEX[(b & 0x0f) as usize]);
    }
    String::from_utf8(out).unwrap_or_default()
}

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
    let Some(key) = (unsafe { read_slice(vi_ptr, vi_len) }) else {
        return false;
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

// ============================================================================
// DeviceHub: Identity, SAS, and Offer Proofs
// ============================================================================

#[no_mangle]
pub unsafe extern "C" fn xf_dh_x25519_pubkey(
    secret_32: *const u8,
    out_pub_32: *mut u8,
) -> bool {
    if secret_32.is_null() || out_pub_32.is_null() {
        return false;
    }
    let Ok(sk): Result<[u8; 32], _> = (unsafe { slice::from_raw_parts(secret_32, 32) }).try_into() else {
        return false;
    };
    let pk = x25519_public_key(&sk);
    unsafe {
        ptr::copy_nonoverlapping(pk.as_ptr(), out_pub_32, 32);
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_dh_device_id(
    pubkey_32: *const u8,
    out_ascii_16: *mut u8,
) -> bool {
    if pubkey_32.is_null() || out_ascii_16.is_null() {
        return false;
    }
    let Ok(pk): Result<[u8; 32], _> = (unsafe { slice::from_raw_parts(pubkey_32, 32) }).try_into() else {
        return false;
    };
    let id = device_id_from_public_key(&pk);
    if id.len() != 16 {
        return false;
    }
    unsafe {
        ptr::copy_nonoverlapping(id.as_ptr(), out_ascii_16, 16);
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_dh_sha256(
    data_ptr: *const u8,
    data_len: usize,
    out_32: *mut u8,
) -> bool {
    if out_32.is_null() {
        return false;
    }
    let Some(data) = (unsafe { read_slice(data_ptr, data_len) }) else {
        return false;
    };
    let digest = sha256(data);
    unsafe {
        ptr::copy_nonoverlapping(digest.as_ptr(), out_32, 32);
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_dh_sas_six_digits(
    handshake_hash_32: *const u8,
    req_nonce_16: *const u8,
    ans_nonce_16: *const u8,
    out_ascii_6: *mut u8,
) -> bool {
    if handshake_hash_32.is_null() || req_nonce_16.is_null() || ans_nonce_16.is_null() || out_ascii_6.is_null() {
        return false;
    }
    let h: [u8; 32] = unsafe { slice::from_raw_parts(handshake_hash_32, 32) }.try_into().unwrap();
    let rn: [u8; 16] = unsafe { slice::from_raw_parts(req_nonce_16, 16) }.try_into().unwrap();
    let an: [u8; 16] = unsafe { slice::from_raw_parts(ans_nonce_16, 16) }.try_into().unwrap();
    let code = compute_sas_six_digits(&h, &rn, &an);
    unsafe {
        ptr::copy_nonoverlapping(code.as_ptr(), out_ascii_6, 6);
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_dh_verify_sas_commitment(
    revealed_ptr: *const u8,
    revealed_len: usize,
    commit_ptr: *const u8,
    commit_len: usize,
) -> bool {
    let Some(rev) = (unsafe { read_slice(revealed_ptr, revealed_len) }) else { return false; };
    let Some(com) = (unsafe { read_slice(commit_ptr, commit_len) }) else { return false; };
    verify_sas_commitment(rev, com)
}

#[no_mangle]
pub unsafe extern "C" fn xf_dh_offer_proof(
    secret_16: *const u8,
    handshake_hash_32: *const u8,
    is_response: bool,
    out_mac_32: *mut u8,
) -> bool {
    if secret_16.is_null() || handshake_hash_32.is_null() || out_mac_32.is_null() {
        return false;
    }
    let sec = unsafe { slice::from_raw_parts(secret_16, 16) };
    let h: [u8; 32] = unsafe { slice::from_raw_parts(handshake_hash_32, 32) }.try_into().unwrap();
    let mac = if is_response {
        offer_responder_proof(sec, &h)
    } else {
        offer_requester_proof(sec, &h)
    };
    unsafe {
        ptr::copy_nonoverlapping(mac.as_ptr(), out_mac_32, 32);
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_dh_verify_offer_proof(
    secret_16: *const u8,
    handshake_hash_32: *const u8,
    is_response: bool,
    proof_ptr: *const u8,
    proof_len: usize,
) -> bool {
    if secret_16.is_null() || handshake_hash_32.is_null() {
        return false;
    }
    let Some(proof) = (unsafe { read_slice(proof_ptr, proof_len) }) else { return false; };
    let sec = unsafe { slice::from_raw_parts(secret_16, 16) };
    let h: [u8; 32] = unsafe { slice::from_raw_parts(handshake_hash_32, 32) }.try_into().unwrap();
    if is_response {
        verify_offer_responder_proof(sec, &h, proof)
    } else {
        verify_offer_requester_proof(sec, &h, proof)
    }
}

// ============================================================================
// DeviceHub: Opaque Stateful Noise XX Session + Stream Reassembler
// ============================================================================

enum NoisePhase {
    Handshake(Option<NoiseHandshake>),
    Transport(NoiseTransport),
    Failed,
}

pub struct XfNoiseSession {
    phase: NoisePhase,
    reassembler: EnvelopeStreamReassembler,
    ready_envelopes: VecDeque<Vec<u8>>,
}

#[no_mangle]
pub unsafe extern "C" fn xf_noise_new(
    is_initiator: bool,
    static_priv_32: *const u8,
    ephemeral_priv_32: *const u8,
) -> *mut XfNoiseSession {
    if static_priv_32.is_null() || ephemeral_priv_32.is_null() {
        return ptr::null_mut();
    }
    let s_priv: [u8; 32] = unsafe { slice::from_raw_parts(static_priv_32, 32) }.try_into().unwrap();
    let e_priv: [u8; 32] = unsafe { slice::from_raw_parts(ephemeral_priv_32, 32) }.try_into().unwrap();
    let role = if is_initiator {
        HandshakeRole::Initiator
    } else {
        HandshakeRole::Responder
    };
    let hs = NoiseHandshake::new(role, s_priv, e_priv);
    Box::into_raw(Box::new(XfNoiseSession {
        phase: NoisePhase::Handshake(Some(hs)),
        reassembler: EnvelopeStreamReassembler::new(),
        ready_envelopes: VecDeque::new(),
    }))
}

#[no_mangle]
pub unsafe extern "C" fn xf_noise_free(session: *mut XfNoiseSession) {
    if !session.is_null() {
        unsafe {
            let _ = Box::from_raw(session);
        }
    }
}

/// Writes the next Noise XX handshake step and returns a `uint16_be`-prefixed TCP frame.
#[no_mangle]
pub unsafe extern "C" fn xf_noise_write_handshake(
    session: *mut XfNoiseSession,
    out_frame: *mut XfByteBuf,
) -> bool {
    if session.is_null() || out_frame.is_null() {
        return false;
    }
    let s = unsafe { &mut *session };
    let NoisePhase::Handshake(hs_opt) = &mut s.phase else {
        return false;
    };
    let Some(hs) = hs_opt.as_mut() else {
        return false;
    };
    let Ok(raw_msg) = hs.write_message(&[]) else {
        s.phase = NoisePhase::Failed;
        return false;
    };
    let Ok(framed) = frame_tcp_record(&raw_msg) else {
        s.phase = NoisePhase::Failed;
        return false;
    };
    if hs.is_complete() {
        if let Some(done_hs) = hs_opt.take() {
            match done_hs.into_transport() {
                Ok(tp) => s.phase = NoisePhase::Transport(tp),
                Err(_) => {
                    s.phase = NoisePhase::Failed;
                    return false;
                }
            }
        }
    }
    unsafe {
        *out_frame = XfByteBuf::from_vec(framed);
    }
    true
}

/// Reads an incoming Noise XX handshake record body (after stripping the 2-byte `uint16_be` TCP header).
#[no_mangle]
pub unsafe extern "C" fn xf_noise_read_handshake(
    session: *mut XfNoiseSession,
    record_ptr: *const u8,
    record_len: usize,
) -> bool {
    if session.is_null() {
        return false;
    }
    let Some(record) = (unsafe { read_slice(record_ptr, record_len) }) else {
        return false;
    };
    let s = unsafe { &mut *session };
    let NoisePhase::Handshake(hs_opt) = &mut s.phase else {
        return false;
    };
    let Some(hs) = hs_opt.as_mut() else {
        return false;
    };
    if hs.read_message(record).is_err() {
        s.phase = NoisePhase::Failed;
        return false;
    }
    if hs.is_complete() {
        if let Some(done_hs) = hs_opt.take() {
            match done_hs.into_transport() {
                Ok(tp) => s.phase = NoisePhase::Transport(tp),
                Err(_) => {
                    s.phase = NoisePhase::Failed;
                    return false;
                }
            }
        }
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_noise_is_transport(session: *const XfNoiseSession) -> bool {
    if session.is_null() {
        return false;
    }
    matches!(unsafe { &(*session).phase }, NoisePhase::Transport(_))
}

#[no_mangle]
pub unsafe extern "C" fn xf_noise_remote_pubkey(
    session: *const XfNoiseSession,
    out_pub_32: *mut u8,
) -> bool {
    if session.is_null() || out_pub_32.is_null() {
        return false;
    }
    let NoisePhase::Transport(tp) = (unsafe { &(*session).phase }) else {
        return false;
    };
    unsafe {
        ptr::copy_nonoverlapping(tp.remote_static_public_key.as_ptr(), out_pub_32, 32);
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_noise_handshake_hash(
    session: *const XfNoiseSession,
    out_hash_32: *mut u8,
) -> bool {
    if session.is_null() || out_hash_32.is_null() {
        return false;
    }
    let NoisePhase::Transport(tp) = (unsafe { &(*session).phase }) else {
        return false;
    };
    unsafe {
        ptr::copy_nonoverlapping(tp.handshake_hash.as_ptr(), out_hash_32, 32);
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_noise_seal_envelope(
    session: *mut XfNoiseSession,
    env_ptr: *const u8,
    env_len: usize,
    paired: bool,
    out_tcp_bytes: *mut XfByteBuf,
) -> bool {
    if session.is_null() || out_tcp_bytes.is_null() {
        return false;
    }
    let Some(env_bytes) = (unsafe { read_slice(env_ptr, env_len) }) else {
        return false;
    };
    let s = unsafe { &mut *session };
    let NoisePhase::Transport(tp) = &mut s.phase else {
        return false;
    };
    match tp.seal_envelope(env_bytes, paired) {
        Ok(framed) => {
            unsafe {
                *out_tcp_bytes = XfByteBuf::from_vec(framed);
            }
            true
        }
        Err(_) => {
            s.phase = NoisePhase::Failed;
            false
        }
    }
}

/// Decrypts one post-handshake TCP Noise record body (`record_ptr`/`record_len`, without the 2B header)
/// and feeds it into the stream reassembler. Pop complete `Envelope` payloads with `xf_noise_pop_envelope`.
#[no_mangle]
pub unsafe extern "C" fn xf_noise_feed_transport_record(
    session: *mut XfNoiseSession,
    record_ptr: *const u8,
    record_len: usize,
    paired: bool,
) -> bool {
    if session.is_null() {
        return false;
    }
    let Some(record) = (unsafe { read_slice(record_ptr, record_len) }) else {
        return false;
    };
    let s = unsafe { &mut *session };
    let NoisePhase::Transport(tp) = &mut s.phase else {
        return false;
    };
    let Ok(pt) = tp.decrypt_record(record) else {
        s.phase = NoisePhase::Failed;
        return false;
    };
    match s.reassembler.push_plaintext(&pt, paired) {
        Ok(envelopes) => {
            for env in envelopes {
                s.ready_envelopes.push_back(env);
            }
            true
        }
        Err(_) => {
            s.phase = NoisePhase::Failed;
            false
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn xf_noise_pop_envelope(
    session: *mut XfNoiseSession,
    out_env: *mut XfByteBuf,
) -> bool {
    if session.is_null() || out_env.is_null() {
        return false;
    }
    let s = unsafe { &mut *session };
    match s.ready_envelopes.pop_front() {
        Some(env) => {
            unsafe {
                *out_env = XfByteBuf::from_vec(env);
            }
            true
        }
        None => false,
    }
}

// ============================================================================
// DeviceHub: Discovery, Pairing URI, Drop Sanitizer, WoL, OTP, Handoff, Doctor
// ============================================================================

#[no_mangle]
pub unsafe extern "C" fn xf_dh_encode_udp_announce(
    id_ptr: *const u8,
    id_len: usize,
    name_ptr: *const u8,
    name_len: usize,
    platform: u32,
    form_factor: u32,
    port: u32,
    is_reply: bool,
    out_pkt: *mut XfByteBuf,
) -> bool {
    if out_pkt.is_null() {
        return false;
    }
    let Some(id) = (unsafe { read_str(id_ptr, id_len) }) else { return false; };
    let Some(name) = (unsafe { read_str(name_ptr, name_len) }) else { return false; };
    let ann = Announce {
        protocol_version: 1,
        device_id: String::from(id),
        name: String::from(name),
        platform: Platform::from_u32(platform),
        form_factor: FormFactor::from_u32(form_factor),
        port,
        reply: is_reply,
    };
    unsafe {
        *out_pkt = XfByteBuf::from_vec(encode_udp_announce(&ann));
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_dh_decode_udp_announce_json(
    pkt_ptr: *const u8,
    pkt_len: usize,
    out_json: *mut XfByteBuf,
) -> bool {
    if out_json.is_null() {
        return false;
    }
    let Some(pkt) = (unsafe { read_slice(pkt_ptr, pkt_len) }) else { return false; };
    let Ok(ann) = decode_udp_announce(pkt) else { return false; };
    let json = format!(
        "{{\"protocolVersion\":{},\"deviceId\":\"{}\",\"name\":\"{}\",\"platform\":{},\"formFactor\":{},\"port\":{},\"reply\":{}}}",
        ann.protocol_version,
        json_escape(&ann.device_id),
        json_escape(&ann.name),
        ann.platform as u32,
        ann.form_factor as u32,
        ann.port,
        if ann.reply { "true" } else { "false" }
    );
    unsafe {
        *out_json = XfByteBuf::from_vec(json.into_bytes());
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_dh_make_pair_uri(
    id_ptr: *const u8,
    id_len: usize,
    name_ptr: *const u8,
    name_len: usize,
    host_ptr: *const u8,
    host_len: usize,
    port: u32,
    pubkey_32: *const u8,
    secret_16: *const u8,
    expires_at_ms: u64,
    out_uri: *mut XfByteBuf,
) -> bool {
    if pubkey_32.is_null() || secret_16.is_null() || out_uri.is_null() {
        return false;
    }
    let Some(id) = (unsafe { read_str(id_ptr, id_len) }) else { return false; };
    let Some(name) = (unsafe { read_str(name_ptr, name_len) }) else { return false; };
    let Some(host) = (unsafe { read_str(host_ptr, host_len) }) else { return false; };
    let pk = unsafe { slice::from_raw_parts(pubkey_32, 32) }.to_vec();
    let sec = unsafe { slice::from_raw_parts(secret_16, 16) }.to_vec();
    let hosts = if host.is_empty() {
        Vec::new()
    } else {
        host.split(',')
            .map(|h| String::from(h.trim()))
            .filter(|h| !h.is_empty())
            .collect()
    };
    let offer = PairingOffer {
        protocol_version: 1,
        device_id: String::from(id),
        name: String::from(name),
        platform: Platform::Macos,
        hosts,
        port,
        static_public_key: pk,
        secret: sec,
        expires_at_ms,
        oldest_protocol_version: 1,
    };
    unsafe {
        *out_uri = XfByteBuf::from_vec(offer.to_pair_uri().into_bytes());
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_dh_parse_pair_uri_json(
    uri_ptr: *const u8,
    uri_len: usize,
    out_json: *mut XfByteBuf,
) -> bool {
    if out_json.is_null() {
        return false;
    }
    let Some(uri) = (unsafe { read_str(uri_ptr, uri_len) }) else { return false; };
    let Ok(offer) = PairingOffer::from_pair_uri(uri) else { return false; };
    if offer.static_public_key.len() != 32 || offer.secret.len() != 16 {
        return false;
    }
    let hosts_json: Vec<String> = offer
        .hosts
        .iter()
        .map(|h| format!("\"{}\"", json_escape(h)))
        .collect();
    let json = format!(
        "{{\"protocolVersion\":{},\"deviceId\":\"{}\",\"name\":\"{}\",\"platform\":{},\"hosts\":[{}],\"port\":{},\"staticPublicKeyHex\":\"{}\",\"secretHex\":\"{}\",\"expiresAtMs\":{}}}",
        offer.protocol_version,
        json_escape(&offer.device_id),
        json_escape(&offer.name),
        offer.platform as u32,
        hosts_json.join(","),
        offer.port,
        hex_encode(&offer.static_public_key),
        hex_encode(&offer.secret),
        offer.expires_at_ms
    );
    unsafe {
        *out_json = XfByteBuf::from_vec(json.into_bytes());
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_dh_sanitize_drop_path(
    folder_ptr: *const u8,
    folder_len: usize,
    name_ptr: *const u8,
    name_len: usize,
    out_rel_path: *mut XfByteBuf,
) -> bool {
    if out_rel_path.is_null() {
        return false;
    }
    let Some(folder) = (unsafe { read_str(folder_ptr, folder_len) }) else { return false; };
    let Some(name) = (unsafe { read_str(name_ptr, name_len) }) else { return false; };
    let Ok((mut parts, clean_name)) = sanitize_drop_relative_path(folder, name) else {
        return false;
    };
    parts.push(clean_name);
    let joined = parts.join("/");
    unsafe {
        *out_rel_path = XfByteBuf::from_vec(joined.into_bytes());
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_dh_wol_magic_packet(
    mac_ptr: *const u8,
    mac_len: usize,
    out_102: *mut u8,
) -> bool {
    if out_102.is_null() {
        return false;
    }
    let Some(mac_str) = (unsafe { read_str(mac_ptr, mac_len) }) else { return false; };
    let Ok(mac) = parse_mac_address(mac_str) else { return false; };
    let pkt = build_wol_magic_packet(&mac);
    unsafe {
        ptr::copy_nonoverlapping(pkt.as_ptr(), out_102, 102);
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_dh_is_safe_handoff_uri(
    uri_ptr: *const u8,
    uri_len: usize,
) -> bool {
    let Some(uri) = (unsafe { read_str(uri_ptr, uri_len) }) else { return false; };
    is_safe_handoff_uri(uri)
}

#[no_mangle]
pub unsafe extern "C" fn xf_dh_extract_otp(
    title_ptr: *const u8,
    title_len: usize,
    body_ptr: *const u8,
    body_len: usize,
    out_code: *mut XfByteBuf,
) -> bool {
    if out_code.is_null() {
        return false;
    }
    let Some(title) = (unsafe { read_str(title_ptr, title_len) }) else { return false; };
    let Some(body) = (unsafe { read_str(body_ptr, body_len) }) else { return false; };
    match extract_otp_code(title, body) {
        Some(code) => {
            unsafe {
                *out_code = XfByteBuf::from_vec(code.into_bytes());
            }
            true
        }
        None => false,
    }
}

#[no_mangle]
pub unsafe extern "C" fn xf_dh_is_vpn_hijacking_lan(
    ip_ptr: *const u8,
    ip_len: usize,
    iface_ptr: *const u8,
    iface_len: usize,
) -> bool {
    let Some(ip) = (unsafe { read_str(ip_ptr, ip_len) }) else { return false; };
    let Some(iface) = (unsafe { read_str(iface_ptr, iface_len) }) else { return false; };
    is_corporate_vpn_hijacking_lan(ip, iface)
}

#[no_mangle]
pub unsafe extern "C" fn xf_dh_anonymize_ipv4(
    ip_ptr: *const u8,
    ip_len: usize,
    out_ip: *mut XfByteBuf,
) -> bool {
    if out_ip.is_null() {
        return false;
    }
    let Some(ip) = (unsafe { read_str(ip_ptr, ip_len) }) else { return false; };
    let anon = anonymize_ipv4(ip);
    unsafe {
        *out_ip = XfByteBuf::from_vec(anon.into_bytes());
    }
    true
}

// ============================================================================
// File Browser SoA Index & Matcher (`xf-fs-index`)
// ============================================================================

pub struct XfFsArena {
    inner: SoANameArena,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct XfFsRankedHit {
    pub id: u32,
    pub tier: u8,
    pub score: i32,
}

#[no_mangle]
pub unsafe extern "C" fn xf_fs_fold_utf8(
    in_ptr: *const u8,
    in_len: usize,
    out_folded: *mut XfByteBuf,
) -> bool {
    if out_folded.is_null() {
        return false;
    }
    let Some(s) = (unsafe { read_str(in_ptr, in_len) }) else {
        return false;
    };
    unsafe {
        *out_folded = XfByteBuf::from_vec(fold_vietnamese(s));
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_fs_natural_compare(
    a_ptr: *const u8,
    a_len: usize,
    b_ptr: *const u8,
    b_len: usize,
) -> i32 {
    let a = unsafe { read_slice(a_ptr, a_len) }.unwrap_or(&[]);
    let b = unsafe { read_slice(b_ptr, b_len) }.unwrap_or(&[]);
    match natural_compare(a, b) {
        core::cmp::Ordering::Less => -1,
        core::cmp::Ordering::Equal => 0,
        core::cmp::Ordering::Greater => 1,
    }
}

#[no_mangle]
pub unsafe extern "C" fn xf_fs_match_folded(
    query_ptr: *const u8,
    query_len: usize,
    name_ptr: *const u8,
    name_len: usize,
    out_tier: *mut u8,
    out_score: *mut i32,
) -> bool {
    if out_tier.is_null() || out_score.is_null() {
        return false;
    }
    let Some(q) = (unsafe { read_slice(query_ptr, query_len) }) else {
        return false;
    };
    let Some(n) = (unsafe { read_slice(name_ptr, name_len) }) else {
        return false;
    };
    let Some(m) = match_folded(q, n) else {
        return false;
    };
    unsafe {
        *out_tier = m.tier as u8;
        *out_score = m.score;
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_fs_cheap_match_folded(
    query_ptr: *const u8,
    query_len: usize,
    name_ptr: *const u8,
    name_len: usize,
    out_tier: *mut u8,
    out_score: *mut i32,
) -> bool {
    if out_tier.is_null() || out_score.is_null() {
        return false;
    }
    let Some(q) = (unsafe { read_slice(query_ptr, query_len) }) else {
        return false;
    };
    let Some(n) = (unsafe { read_slice(name_ptr, name_len) }) else {
        return false;
    };
    let Some(m) = cheap_match_folded(q, n) else {
        return false;
    };
    unsafe {
        *out_tier = m.tier as u8;
        *out_score = m.score;
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_fs_fuzzy_score_folded(
    query_ptr: *const u8,
    query_len: usize,
    name_ptr: *const u8,
    name_len: usize,
    out_score: *mut i32,
) -> bool {
    if out_score.is_null() {
        return false;
    }
    let Some(q) = (unsafe { read_slice(query_ptr, query_len) }) else {
        return false;
    };
    let Some(n) = (unsafe { read_slice(name_ptr, name_len) }) else {
        return false;
    };
    let Some(score) = fuzzy_score_folded(q, n) else {
        return false;
    };
    unsafe {
        *out_score = score;
    }
    true
}

#[no_mangle]
pub extern "C" fn xf_fs_arena_new(capacity: usize, avg_name_bytes: usize) -> *mut XfFsArena {
    Box::into_raw(Box::new(XfFsArena {
        inner: SoANameArena::with_capacity(capacity, avg_name_bytes),
    }))
}

#[no_mangle]
pub unsafe extern "C" fn xf_fs_arena_free(arena: *mut XfFsArena) {
    if !arena.is_null() {
        unsafe {
            let _ = Box::from_raw(arena);
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn xf_fs_arena_clear(arena: *mut XfFsArena) {
    if !arena.is_null() {
        unsafe {
            (*arena).inner.clear();
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn xf_fs_arena_push_raw(
    arena: *mut XfFsArena,
    id: u32,
    name_ptr: *const u8,
    name_len: usize,
) {
    if arena.is_null() {
        return;
    }
    if let Some(s) = unsafe { read_str(name_ptr, name_len) } {
        unsafe {
            (*arena).inner.push_raw(id, s);
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn xf_fs_arena_rank(
    arena: *const XfFsArena,
    query_folded_ptr: *const u8,
    query_folded_len: usize,
    limit: usize,
    fuzzy_budget: usize,
    out_hits_ptr: *mut XfFsRankedHit,
    out_hits_cap: usize,
    out_tier_ended: *mut bool,
) -> usize {
    if arena.is_null() || out_tier_ended.is_null() {
        return 0;
    }
    let Some(q) = (unsafe { read_slice(query_folded_ptr, query_folded_len) }) else {
        unsafe { *out_tier_ended = false };
        return 0;
    };
    let effective_limit = limit.min(out_hits_cap);
    let (hits, ended) = unsafe { (*arena).inner.rank(q, effective_limit, fuzzy_budget) };
    unsafe {
        *out_tier_ended = ended;
    }
    if hits.is_empty() || out_hits_ptr.is_null() {
        return 0;
    }
    let n = hits.len().min(out_hits_cap);
    for (i, h) in hits.into_iter().take(n).enumerate() {
        unsafe {
            *out_hits_ptr.add(i) = XfFsRankedHit {
                id: h.id,
                tier: h.tier as u8,
                score: h.score,
            };
        }
    }
    n
}

// ============================================================================
// Clipboard & State Engine (`xf-state`)
// ============================================================================

#[no_mangle]
pub unsafe extern "C" fn xf_clip_looks_like_credit_card(
    text_ptr: *const u8,
    text_len: usize,
) -> bool {
    let Some(s) = (unsafe { read_str(text_ptr, text_len) }) else {
        return false;
    };
    looks_like_credit_card(s)
}

#[no_mangle]
pub unsafe extern "C" fn xf_clip_classify_text(text_ptr: *const u8, text_len: usize) -> u8 {
    let Some(s) = (unsafe { read_str(text_ptr, text_len) }) else {
        return 0;
    };
    classify_text(s) as u8
}

#[no_mangle]
pub unsafe extern "C" fn xf_clip_matches_query(
    query_ptr: *const u8,
    query_len: usize,
    snippet_ptr: *const u8,
    snippet_len: usize,
    ocr_ptr: *const u8,
    ocr_len: usize,
    title_ptr: *const u8,
    title_len: usize,
) -> bool {
    let Some(q) = (unsafe { read_str(query_ptr, query_len) }) else {
        return true;
    };
    let snippet = unsafe { read_str(snippet_ptr, snippet_len) }.unwrap_or("");
    let ocr = unsafe { read_str(ocr_ptr, ocr_len) }.unwrap_or("");
    let title = unsafe { read_str(title_ptr, title_len) }.unwrap_or("");
    matches_clipboard_query(q, snippet, ocr, title)
}

#[no_mangle]
pub unsafe extern "C" fn xf_url_clean(
    url_ptr: *const u8,
    url_len: usize,
    out_cleaned: *mut XfByteBuf,
    out_removed_nl: *mut XfByteBuf,
    out_host: *mut XfByteBuf,
) -> bool {
    if out_cleaned.is_null() || out_removed_nl.is_null() || out_host.is_null() {
        return false;
    }
    let Some(raw) = (unsafe { read_str(url_ptr, url_len) }) else {
        return false;
    };
    let Some(res) = clean_tracking_url(raw) else {
        return false;
    };
    let joined_removed = res.removed.join("\n");
    unsafe {
        *out_cleaned = XfByteBuf::from_vec(res.cleaned.into_bytes());
        *out_removed_nl = XfByteBuf::from_vec(joined_removed.into_bytes());
        *out_host = XfByteBuf::from_vec(res.host.into_bytes());
    }
    true
}

// ============================================================================
// Archive Central Directory Engine (`xf-archive`)
// ============================================================================

#[no_mangle]
pub unsafe extern "C" fn xf_archive_locate_zip_cd(
    tail_ptr: *const u8,
    tail_len: usize,
    file_size: u64,
    out_cd_offset: *mut u64,
    out_cd_size: *mut u64,
    out_zip64_eocd_offset: *mut u64,
) -> u8 {
    if out_cd_offset.is_null() || out_cd_size.is_null() || out_zip64_eocd_offset.is_null() {
        return 2;
    }
    let Some(tail) = (unsafe { read_slice(tail_ptr, tail_len) }) else {
        return 2;
    };
    match locate_zip_central_directory(tail, file_size) {
        Ok(win) => {
            if let Some(z64_off) = win.needs_zip64_eocd_at {
                unsafe {
                    *out_zip64_eocd_offset = z64_off;
                }
                1
            } else {
                unsafe {
                    *out_cd_offset = win.cd_offset;
                    *out_cd_size = win.cd_size;
                    *out_zip64_eocd_offset = 0;
                }
                0
            }
        }
        Err(_) => 2,
    }
}

#[no_mangle]
pub unsafe extern "C" fn xf_archive_resolve_zip64_eocd(
    rec56_ptr: *const u8,
    rec56_len: usize,
    file_size: u64,
    out_cd_offset: *mut u64,
    out_cd_size: *mut u64,
) -> bool {
    if out_cd_offset.is_null() || out_cd_size.is_null() {
        return false;
    }
    let Some(rec) = (unsafe { read_slice(rec56_ptr, rec56_len) }) else {
        return false;
    };
    let Ok(win) = resolve_zip64_eocd(rec, file_size) else {
        return false;
    };
    unsafe {
        *out_cd_offset = win.cd_offset;
        *out_cd_size = win.cd_size;
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_archive_parse_zip_cd(
    cd_ptr: *const u8,
    cd_len: usize,
    max_entries: usize,
    out_buf: *mut XfByteBuf,
    out_count: *mut usize,
) -> u8 {
    if out_buf.is_null() || out_count.is_null() {
        return 4;
    }
    let Some(cd) = (unsafe { read_slice(cd_ptr, cd_len) }) else {
        return 4;
    };
    match parse_zip_central_directory(cd, max_entries) {
        Ok((items, saw_symlink)) => {
            if saw_symlink {
                return 1;
            }
            let count = items.len();
            let mut packed = Vec::with_capacity(4 + count * 48);
            packed.extend_from_slice(&(count as u32).to_le_bytes());
            for item in items {
                packed.push(item.kind as u8);
                match item.mtime_sec {
                    Some(ts) => {
                        packed.push(1);
                        packed.extend_from_slice(&ts.to_le_bytes());
                    }
                    None => {
                        packed.push(0);
                        packed.extend_from_slice(&0i64.to_le_bytes());
                    }
                }
                packed.extend_from_slice(&item.size.to_le_bytes());
                let pbytes = item.raw_path.as_bytes();
                packed.extend_from_slice(&(pbytes.len() as u32).to_le_bytes());
                packed.extend_from_slice(pbytes);
            }
            unsafe {
                *out_count = count;
                *out_buf = XfByteBuf::from_vec(packed);
            }
            0
        }
        Err(ArchiveError::Encrypted(name)) => {
            unsafe {
                *out_count = 0;
                *out_buf = XfByteBuf::from_vec(name.into_bytes());
            }
            2
        }
        Err(ArchiveError::TooManyEntries { count, .. }) => {
            unsafe {
                *out_count = count;
                *out_buf = XfByteBuf::empty();
            }
            3
        }
        Err(_) => 4,
    }
}

// ============================================================================
// AI Agent JSONL & Timestamp Scanner (`xf-agents`)
// ============================================================================

#[no_mangle]
pub unsafe extern "C" fn xf_agent_parse_iso8601_ms(
    ts_ptr: *const u8,
    ts_len: usize,
    out_epoch_ms: *mut i64,
) -> bool {
    if out_epoch_ms.is_null() {
        return false;
    }
    let Some(s) = (unsafe { read_str(ts_ptr, ts_len) }) else {
        return false;
    };
    let Some(ms) = parse_iso8601_epoch_ms(s) else {
        return false;
    };
    unsafe {
        *out_epoch_ms = ms;
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_agent_parse_claude_line(
    line_ptr: *const u8,
    line_len: usize,
    out_key: *mut XfByteBuf,
    out_epoch_ms: *mut i64,
    out_input: *mut i64,
    out_output: *mut i64,
    out_cache_read: *mut i64,
    out_cache_create: *mut i64,
) -> bool {
    if out_key.is_null()
        || out_epoch_ms.is_null()
        || out_input.is_null()
        || out_output.is_null()
        || out_cache_read.is_null()
        || out_cache_create.is_null()
    {
        return false;
    }
    let Some(line) = (unsafe { read_slice(line_ptr, line_len) }) else {
        return false;
    };
    let Some(row) = parse_claude_line(line) else {
        return false;
    };
    unsafe {
        *out_key = XfByteBuf::from_vec(row.key.into_bytes());
        *out_epoch_ms = row.epoch_ms;
        *out_input = row.input;
        *out_output = row.output;
        *out_cache_read = row.cache_read;
        *out_cache_create = row.cache_create;
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_agent_parse_antigravity_step(
    line_ptr: *const u8,
    line_len: usize,
    conv_ptr: *const u8,
    conv_len: usize,
    out_key: *mut XfByteBuf,
    out_epoch_ms: *mut i64,
    out_input: *mut i64,
    out_output: *mut i64,
    out_cache_read: *mut i64,
) -> bool {
    if out_key.is_null()
        || out_epoch_ms.is_null()
        || out_input.is_null()
        || out_output.is_null()
        || out_cache_read.is_null()
    {
        return false;
    }
    let Some(line) = (unsafe { read_slice(line_ptr, line_len) }) else {
        return false;
    };
    let Some(conv) = (unsafe { read_str(conv_ptr, conv_len) }) else {
        return false;
    };
    let Some(row) = parse_antigravity_step(line, conv) else {
        return false;
    };
    unsafe {
        *out_key = XfByteBuf::from_vec(row.key.into_bytes());
        *out_epoch_ms = row.epoch_ms;
        *out_input = row.input;
        *out_output = row.output;
        *out_cache_read = row.cache_read;
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_agent_parse_codex_tokens(
    line_ptr: *const u8,
    line_len: usize,
    out_epoch_ms: *mut i64,
    out_fresh_input: *mut i64,
    out_output: *mut i64,
) -> bool {
    if out_epoch_ms.is_null() || out_fresh_input.is_null() || out_output.is_null() {
        return false;
    }
    let Some(line) = (unsafe { read_slice(line_ptr, line_len) }) else {
        return false;
    };
    let Some(row) = parse_codex_tokens(line) else {
        return false;
    };
    unsafe {
        *out_epoch_ms = row.epoch_ms;
        *out_fresh_input = row.fresh_input;
        *out_output = row.output;
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_agent_parse_codex_limits(
    line_ptr: *const u8,
    line_len: usize,
    out_observed_ms: *mut i64,
    out_has_primary: *mut bool,
    out_p_used: *mut f64,
    out_p_mins: *mut i64,
    out_p_reset: *mut f64,
    out_has_secondary: *mut bool,
    out_s_used: *mut f64,
    out_s_mins: *mut i64,
    out_s_reset: *mut f64,
    out_plan: *mut XfByteBuf,
) -> bool {
    if out_observed_ms.is_null()
        || out_has_primary.is_null()
        || out_p_used.is_null()
        || out_p_mins.is_null()
        || out_p_reset.is_null()
        || out_has_secondary.is_null()
        || out_s_used.is_null()
        || out_s_mins.is_null()
        || out_s_reset.is_null()
        || out_plan.is_null()
    {
        return false;
    }
    let Some(line) = (unsafe { read_slice(line_ptr, line_len) }) else {
        return false;
    };
    let Some(row) = parse_codex_limits(line) else {
        return false;
    };
    unsafe {
        *out_observed_ms = row.observed_ms;
        if let Some(p) = row.primary {
            *out_has_primary = true;
            *out_p_used = p.used_percent;
            *out_p_mins = p.window_minutes;
            *out_p_reset = p.resets_at_sec;
        } else {
            *out_has_primary = false;
            *out_p_used = 0.0;
            *out_p_mins = 0;
            *out_p_reset = 0.0;
        }
        if let Some(s) = row.secondary {
            *out_has_secondary = true;
            *out_s_used = s.used_percent;
            *out_s_mins = s.window_minutes;
            *out_s_reset = s.resets_at_sec;
        } else {
            *out_has_secondary = false;
            *out_s_used = 0.0;
            *out_s_mins = 0;
            *out_s_reset = 0.0;
        }
        *out_plan = match row.plan {
            Some(pl) => XfByteBuf::from_vec(pl.into_bytes()),
            None => XfByteBuf::empty(),
        };
    }
    true
}

// ============================================================================
// Safe Arithmetic (`xf-state`)
// ============================================================================

#[no_mangle]
pub unsafe extern "C" fn xf_math_eval(
    expr_ptr: *const u8,
    expr_len: usize,
    out_value: *mut f64,
    out_err_scalar: *mut u32,
) -> u8 {
    if out_value.is_null() || out_err_scalar.is_null() {
        return 5;
    }
    let Some(s) = (unsafe { read_str(expr_ptr, expr_len) }) else {
        return 5;
    };
    match eval_safe_arithmetic(s) {
        Ok(v) => {
            unsafe {
                *out_value = v;
                *out_err_scalar = 0;
            }
            0
        }
        Err(e) => {
            let (code, ch) = match e {
                MathError::Empty => (1, 0),
                MathError::TooLong => (2, 0),
                MathError::TooDeep => (3, 0),
                MathError::Unexpected(c) => (4, c as u32),
                MathError::UnexpectedEnd => (5, 0),
                MathError::DivisionByZero => (6, 0),
                MathError::NotFinite => (7, 0),
            };
            unsafe {
                *out_value = 0.0;
                *out_err_scalar = ch;
            }
            code
        }
    }
}

// ============================================================================
// FolderSync Validator & Schedule (`xf-sync-diff`)
// ============================================================================

#[no_mangle]
pub unsafe extern "C" fn xf_sync_validate_pair(
    src_ptr: *const u8,
    src_len: usize,
    dst_ptr: *const u8,
    dst_len: usize,
) -> u8 {
    let Some(src) = (unsafe { read_str(src_ptr, src_len) }) else {
        return 1;
    };
    let Some(dst) = (unsafe { read_str(dst_ptr, dst_len) }) else {
        return 1;
    };
    validate_sync_pair(src, dst) as u8
}

#[no_mangle]
pub extern "C" fn xf_sync_should_run_daily(
    daily_enabled: bool,
    target_hour: i32,
    current_hour: i32,
    current_day_key: i32,
    last_run_day_key: i32,
) -> bool {
    should_run_daily(
        daily_enabled,
        target_hour,
        current_hour,
        current_day_key,
        last_run_day_key,
    )
}

// ============================================================================
// Storage Tree & Squarified Treemap Engine (`xf-storage-scan`)
// ============================================================================

pub struct XfStorageSession {
    inner: StorageSession,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct XfTreemapRect {
    pub index: usize,
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

#[no_mangle]
pub unsafe extern "C" fn xf_storage_session_new(
    root_name_ptr: *const u8,
    root_name_len: usize,
    node_limit: usize,
    largest_limit: usize,
) -> *mut XfStorageSession {
    let root_name = unsafe { read_str(root_name_ptr, root_name_len) }.unwrap_or("root");
    Box::into_raw(Box::new(XfStorageSession {
        inner: StorageSession::new(root_name, node_limit, largest_limit),
    }))
}

#[no_mangle]
pub unsafe extern "C" fn xf_storage_session_free(session: *mut XfStorageSession) {
    if !session.is_null() {
        unsafe {
            let _ = Box::from_raw(session);
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn xf_storage_session_visit_only(session: *mut XfStorageSession) {
    if !session.is_null() {
        unsafe {
            (*session).inner.visit_entry_only();
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn xf_storage_session_mark_skipped_current(session: *mut XfStorageSession) {
    if !session.is_null() {
        unsafe {
            (*session).inner.mark_skipped_current_entry();
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn xf_storage_session_skip_with_tree(session: *mut XfStorageSession) {
    if !session.is_null() {
        unsafe {
            (*session).inner.skip_entry_with_tree();
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn xf_storage_session_add_dir(
    session: *mut XfStorageSession,
    rel_path_ptr: *const u8,
    rel_path_len: usize,
    skipped: bool,
) {
    if session.is_null() {
        return;
    }
    if let Some(rel) = unsafe { read_str(rel_path_ptr, rel_path_len) } {
        unsafe {
            (*session).inner.add_directory(rel, skipped);
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn xf_storage_session_add_file(
    session: *mut XfStorageSession,
    name_ptr: *const u8,
    name_len: usize,
    rel_path_ptr: *const u8,
    rel_path_len: usize,
    logical_size: i64,
    has_hard_link: bool,
    dev: u64,
    ino: u64,
) {
    if session.is_null() {
        return;
    }
    let Some(name) = (unsafe { read_str(name_ptr, name_len) }) else {
        return;
    };
    let Some(rel) = (unsafe { read_str(rel_path_ptr, rel_path_len) }) else {
        return;
    };
    let hl = if has_hard_link {
        Some((dev, ino))
    } else {
        None
    };
    unsafe {
        (*session).inner.add_file(name, rel, logical_size, hl);
    }
}

#[no_mangle]
pub unsafe extern "C" fn xf_storage_session_counters(
    session: *const XfStorageSession,
    out_visited: *mut usize,
    out_files: *mut usize,
    out_skipped: *mut usize,
) {
    if session.is_null() || out_visited.is_null() || out_files.is_null() || out_skipped.is_null() {
        return;
    }
    unsafe {
        let s = &(*session).inner;
        *out_visited = s.visited_entries();
        *out_files = s.file_count();
        *out_skipped = s.skipped_count();
    }
}

#[no_mangle]
pub unsafe extern "C" fn xf_storage_session_finish(
    session: *mut XfStorageSession,
    out_packed: *mut XfByteBuf,
) -> bool {
    if session.is_null() || out_packed.is_null() {
        return false;
    }
    let snap = unsafe { (*session).inner.finish() };
    let mut buf = Vec::with_capacity(64 + snap.nodes.len() * 48);
    buf.extend_from_slice(&(snap.visited_entries as u64).to_le_bytes());
    buf.extend_from_slice(&(snap.file_count as u64).to_le_bytes());
    buf.extend_from_slice(&(snap.skipped_count as u64).to_le_bytes());
    buf.extend_from_slice(&snap.logical_bytes.to_le_bytes());
    buf.push(u8::from(snap.did_overflow));
    buf.push(u8::from(snap.simplified));
    buf.extend_from_slice(&(snap.largest_files.len() as u32).to_le_bytes());
    buf.extend_from_slice(&(snap.nodes.len() as u32).to_le_bytes());

    for f in &snap.largest_files {
        buf.extend_from_slice(&f.logical_size.to_le_bytes());
        let nb = f.name.as_bytes();
        let pb = f.relative_path.as_bytes();
        buf.extend_from_slice(&(nb.len() as u32).to_le_bytes());
        buf.extend_from_slice(nb);
        buf.extend_from_slice(&(pb.len() as u32).to_le_bytes());
        buf.extend_from_slice(pb);
    }

    for n in &snap.nodes {
        let parent_i64 = n.parent.map_or(-1i64, |p| p as i64);
        buf.extend_from_slice(&parent_i64.to_le_bytes());
        let mut flags = 0u8;
        if n.is_directory {
            flags |= 1;
        }
        if n.is_aggregate {
            flags |= 2;
        }
        if n.skipped {
            flags |= 4;
        }
        buf.push(flags);
        buf.extend_from_slice(&n.bytes.to_le_bytes());
        buf.extend_from_slice(&(n.file_count as u64).to_le_bytes());
        let nb = n.name.as_bytes();
        let pb = n.path.as_bytes();
        buf.extend_from_slice(&(nb.len() as u32).to_le_bytes());
        buf.extend_from_slice(nb);
        buf.extend_from_slice(&(pb.len() as u32).to_le_bytes());
        buf.extend_from_slice(pb);
        buf.extend_from_slice(&(n.children.len() as u32).to_le_bytes());
        for &cid in &n.children {
            buf.extend_from_slice(&(cid as u32).to_le_bytes());
        }
    }

    unsafe {
        *out_packed = XfByteBuf::from_vec(buf);
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn xf_storage_squarify(
    weights_ptr: *const u64,
    weights_len: usize,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    out_rects_ptr: *mut XfTreemapRect,
    out_rects_cap: usize,
) -> usize {
    if weights_ptr.is_null() || weights_len == 0 || out_rects_ptr.is_null() || out_rects_cap == 0 {
        return 0;
    }
    let weights = unsafe { slice::from_raw_parts(weights_ptr, weights_len) };
    let rects = squarify_rects(weights, x, y, w, h);
    let n = rects.len().min(out_rects_cap);
    for (i, r) in rects.into_iter().take(n).enumerate() {
        unsafe {
            *out_rects_ptr.add(i) = XfTreemapRect {
                index: r.index,
                x: r.x,
                y: r.y,
                w: r.w,
                h: r.h,
            };
        }
    }
    n
}

#[cfg(test)]
mod tests {
    use super::*;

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
    }

    #[test]
    fn ffi_noise_session_full_multi_frame_envelope_roundtrip() {
        let s_i = [0x01u8; 32];
        let e_i = [0x02u8; 32];
        let s_r = [0x03u8; 32];
        let e_r = [0x04u8; 32];

        unsafe {
            let init = xf_noise_new(true, s_i.as_ptr(), e_i.as_ptr());
            let resp = xf_noise_new(false, s_r.as_ptr(), e_r.as_ptr());

            let mut f1 = XfByteBuf::empty();
            assert!(xf_noise_write_handshake(init, &mut f1));
            let f1_slice = slice::from_raw_parts(f1.ptr, f1.len);
            assert!(xf_noise_read_handshake(resp, f1_slice[2..].as_ptr(), f1.len - 2));
            xf_buf_free(f1);

            let mut f2 = XfByteBuf::empty();
            assert!(xf_noise_write_handshake(resp, &mut f2));
            let f2_slice = slice::from_raw_parts(f2.ptr, f2.len);
            assert!(xf_noise_read_handshake(init, f2_slice[2..].as_ptr(), f2.len - 2));
            xf_buf_free(f2);

            let mut f3 = XfByteBuf::empty();
            assert!(xf_noise_write_handshake(init, &mut f3));
            let f3_slice = slice::from_raw_parts(f3.ptr, f3.len);
            assert!(xf_noise_read_handshake(resp, f3_slice[2..].as_ptr(), f3.len - 2));
            xf_buf_free(f3);

            assert!(xf_noise_is_transport(init));
            assert!(xf_noise_is_transport(resp));

            // Test multi-frame 150 KiB envelope (> 2 Noise 65KB frames)
            let big_env = vec![0x7au8; 150_000];
            let mut sealed = XfByteBuf::empty();
            assert!(xf_noise_seal_envelope(init, big_env.as_ptr(), big_env.len(), true, &mut sealed));
            let tcp_bytes = slice::from_raw_parts(sealed.ptr, sealed.len);

            let mut offset = 0usize;
            while offset < tcp_bytes.len() {
                let rec_len = u16::from_be_bytes([tcp_bytes[offset], tcp_bytes[offset + 1]]) as usize;
                offset += 2;
                assert!(xf_noise_feed_transport_record(resp, tcp_bytes[offset..].as_ptr(), rec_len, true));
                offset += rec_len;
            }
            xf_buf_free(sealed);

            let mut popped = XfByteBuf::empty();
            assert!(xf_noise_pop_envelope(resp, &mut popped));
            let popped_slice = slice::from_raw_parts(popped.ptr, popped.len);
            assert_eq!(popped_slice, big_env.as_slice());
            xf_buf_free(popped);

            xf_noise_free(init);
            xf_noise_free(resp);
        }
    }

    #[test]
    fn ffi_fs_index_and_clip_state_roundtrip() {
        unsafe {
            let vi = "Báo cáo Đề án 2026.pdf";
            let mut folded = XfByteBuf::empty();
            assert!(xf_fs_fold_utf8(vi.as_ptr(), vi.len(), &mut folded));
            let folded_slice = slice::from_raw_parts(folded.ptr, folded.len);
            assert_eq!(folded_slice, b"bao cao de an 2026.pdf");

            let mut tier = 99u8;
            let mut score = 0i32;
            let q = b"de an";
            assert!(xf_fs_match_folded(
                q.as_ptr(),
                q.len(),
                folded_slice.as_ptr(),
                folded_slice.len(),
                &mut tier,
                &mut score
            ));
            assert_eq!(tier, 2); // WordPrefix
            xf_buf_free(folded);

            let arena = xf_fs_arena_new(4, 24);
            let n1 = "file10.txt";
            let n2 = "file2.txt";
            xf_fs_arena_push_raw(arena, 100, n1.as_ptr(), n1.len());
            xf_fs_arena_push_raw(arena, 200, n2.as_ptr(), n2.len());
            let mut hits = [XfFsRankedHit {
                id: 0,
                tier: 0,
                score: 0,
            }; 4];
            let mut ended = false;
            let count = xf_fs_arena_rank(
                arena,
                b"file".as_ptr(),
                4,
                4,
                4,
                hits.as_mut_ptr(),
                hits.len(),
                &mut ended,
            );
            assert_eq!(count, 2);
            assert_eq!(hits[0].id, 200); // file2 < file10 by natural_compare!
            assert_eq!(hits[1].id, 100);
            xf_fs_arena_free(arena);

            let card = "4532 0151 1283 0366";
            assert!(xf_clip_looks_like_credit_card(card.as_ptr(), card.len()));

            let cq = "hop dong";
            let cs = "Phụ lục Hợp đồng";
            assert!(xf_clip_matches_query(
                cq.as_ptr(),
                cq.len(),
                cs.as_ptr(),
                cs.len(),
                ptr::null(),
                0,
                ptr::null(),
                0
            ));
        }
    }

    #[test]
    fn ffi_url_clean_and_agent_scanner_roundtrip() {
        unsafe {
            let dirty = "https://youtu.be/dQw4w9WgXcQ?t=90&si=AbCdEf";
            let mut c = XfByteBuf::empty();
            let mut r = XfByteBuf::empty();
            let mut h = XfByteBuf::empty();
            assert!(xf_url_clean(dirty.as_ptr(), dirty.len(), &mut c, &mut r, &mut h));
            assert_eq!(
                slice::from_raw_parts(c.ptr, c.len),
                b"https://youtu.be/dQw4w9WgXcQ?t=90"
            );
            assert_eq!(slice::from_raw_parts(r.ptr, r.len), b"si");
            assert_eq!(slice::from_raw_parts(h.ptr, h.len), b"youtu.be");
            xf_buf_free(c);
            xf_buf_free(r);
            xf_buf_free(h);

            let claude = br#"{"type":"assistant","requestId":"req9","timestamp":"2026-10-13T09:00:01.000Z","message":{"id":"msg7","usage":{"input_tokens":12,"cache_creation_input_tokens":5,"cache_read_input_tokens":80,"output_tokens":44}}}"#;
            let mut key = XfByteBuf::empty();
            let (mut ms, mut inp, mut out, mut cr, mut cc) = (0, 0, 0, 0, 0);
            assert!(xf_agent_parse_claude_line(
                claude.as_ptr(),
                claude.len(),
                &mut key,
                &mut ms,
                &mut inp,
                &mut out,
                &mut cr,
                &mut cc
            ));
            assert_eq!(slice::from_raw_parts(key.ptr, key.len), b"msg7|req9");
            assert_eq!(inp, 12);
            assert_eq!(cc, 5);
            assert_eq!(out, 44);
            xf_buf_free(key);
        }
    }

    #[test]
    fn ffi_math_sync_and_storage_session_roundtrip() {
        unsafe {
            let expr = "2^3^2 + 10";
            let mut val = 0.0;
            let mut esc = 0u32;
            assert_eq!(xf_math_eval(expr.as_ptr(), expr.len(), &mut val, &mut esc), 0);
            assert_eq!(val, 522.0);

            let s = "/Users/me/Docs/Sub";
            let d = "/Users/me/Docs";
            assert_eq!(xf_sync_validate_pair(s.as_ptr(), s.len(), d.as_ptr(), d.len()), 4); // SourceInsideDest

            let sess = xf_storage_session_new(b"root".as_ptr(), 4, 100_000, 50);
            xf_storage_session_add_dir(sess, b"sub".as_ptr(), 3, false);
            xf_storage_session_add_file(sess, b"a.bin".as_ptr(), 5, b"sub/a.bin".as_ptr(), 9, 4096, false, 0, 0);
            let (mut vis, mut files, mut skip) = (0, 0, 0);
            xf_storage_session_counters(sess, &mut vis, &mut files, &mut skip);
            assert_eq!(files, 1);
            let mut packed = XfByteBuf::empty();
            assert!(xf_storage_session_finish(sess, &mut packed));
            assert!(packed.len > 42);
            xf_buf_free(packed);
            xf_storage_session_free(sess);
        }
    }
}
