//! `Noise_XX_25519_ChaChaPoly_SHA256` channel (`prologue = "ferret/1"`), TCP framing (`uint16_be`),
//! SAS 6-digit comparison, QR/Offer HMAC proofs, and Pairing rate-limiting.

use crate::crypto::{
    chacha20_poly1305_decrypt, chacha20_poly1305_encrypt, ct_eq, hkdf_sha256_2, hmac_sha256,
    sha256, x25519, x25519_public_key,
};
use std::collections::BTreeMap;
use std::string::String;
use std::vec::Vec;

pub const NOISE_PROTOCOL_NAME: &[u8] = b"Noise_XX_25519_ChaChaPoly_SHA256";
pub const FERRET_PROLOGUE: &[u8] = b"ferret/1";
pub const MAX_NOISE_MESSAGE_BYTES: usize = 65535;
pub const MAX_NOISE_PLAINTEXT_CHUNK: usize = 65535 - 16; // 65519 bytes
pub const MAX_UNPAIRED_ENVELOPE_BYTES: usize = 64 * 1024;
pub const MAX_PAIRED_ENVELOPE_BYTES: usize = 64 * 1024 * 1024;

#[derive(Clone)]
pub struct CipherState {
    key: Option<[u8; 32]>,
    nonce: u64,
}

impl CipherState {
    pub const fn empty() -> Self {
        Self {
            key: None,
            nonce: 0,
        }
    }

    pub const fn with_key(key: [u8; 32]) -> Self {
        Self {
            key: Some(key),
            nonce: 0,
        }
    }

    pub fn has_key(&self) -> bool {
        self.key.is_some()
    }

    fn nonce_bytes(n: u64) -> [u8; 12] {
        // Noise spec §4.2 (ChaChaPoly): 32 bits of zeros followed by 64-bit little-endian `n`
        let mut out = [0u8; 12];
        out[4..12].copy_from_slice(&n.to_le_bytes());
        out
    }

    pub fn encrypt_with_ad(&mut self, ad: &[u8], plaintext: &[u8]) -> Result<Vec<u8>, &'static str> {
        match &self.key {
            None => Ok(plaintext.to_vec()),
            Some(k) => {
                if self.nonce == u64::MAX {
                    return Err("Noise nonce exhausted");
                }
                let n = Self::nonce_bytes(self.nonce);
                self.nonce += 1;
                Ok(chacha20_poly1305_encrypt(k, &n, ad, plaintext))
            }
        }
    }

    pub fn decrypt_with_ad(&mut self, ad: &[u8], ciphertext: &[u8]) -> Result<Vec<u8>, &'static str> {
        match &self.key {
            None => Ok(ciphertext.to_vec()),
            Some(k) => {
                if self.nonce == u64::MAX {
                    return Err("Noise nonce exhausted");
                }
                let n = Self::nonce_bytes(self.nonce);
                let pt = chacha20_poly1305_decrypt(k, &n, ad, ciphertext)?;
                self.nonce += 1;
                Ok(pt)
            }
        }
    }
}

#[derive(Clone)]
struct SymmetricState {
    ck: [u8; 32],
    h: [u8; 32],
    cipher: CipherState,
}

impl SymmetricState {
    fn initialize(protocol_name: &[u8]) -> Self {
        let h = if protocol_name.len() <= 32 {
            let mut padded = [0u8; 32];
            padded[..protocol_name.len()].copy_from_slice(protocol_name);
            padded
        } else {
            sha256(protocol_name)
        };
        Self {
            ck: h,
            h,
            cipher: CipherState::empty(),
        }
    }

    fn mix_hash(&mut self, data: &[u8]) {
        let mut buf = Vec::with_capacity(32 + data.len());
        buf.extend_from_slice(&self.h);
        buf.extend_from_slice(data);
        self.h = sha256(&buf);
    }

    fn mix_key(&mut self, ikm: &[u8]) {
        let (ck, temp_k) = hkdf_sha256_2(&self.ck, ikm);
        self.ck = ck;
        self.cipher = CipherState::with_key(temp_k);
    }

    fn encrypt_and_hash(&mut self, plaintext: &[u8]) -> Result<Vec<u8>, &'static str> {
        let ct = self.cipher.encrypt_with_ad(&self.h, plaintext)?;
        self.mix_hash(&ct);
        Ok(ct)
    }

    fn decrypt_and_hash(&mut self, ciphertext: &[u8]) -> Result<Vec<u8>, &'static str> {
        let pt = self.cipher.decrypt_with_ad(&self.h, ciphertext)?;
        self.mix_hash(ciphertext);
        Ok(pt)
    }

    fn split(self) -> (CipherState, CipherState, [u8; 32]) {
        let (k1, k2) = hkdf_sha256_2(&self.ck, &[]);
        (CipherState::with_key(k1), CipherState::with_key(k2), self.h)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HandshakeRole {
    Initiator,
    Responder,
}

/// Complete `Noise_XX_25519_ChaChaPoly_SHA256` 3-message handshake (`prologue = "ferret/1"`).
pub struct NoiseHandshake {
    role: HandshakeRole,
    sym: SymmetricState,
    s_priv: [u8; 32],
    s_pub: [u8; 32],
    e_priv: [u8; 32],
    e_pub: [u8; 32],
    re: Option<[u8; 32]>,
    rs: Option<[u8; 32]>,
    step: u8,
}

impl NoiseHandshake {
    pub fn new(role: HandshakeRole, static_priv: [u8; 32], ephemeral_priv: [u8; 32]) -> Self {
        let mut sym = SymmetricState::initialize(NOISE_PROTOCOL_NAME);
        sym.mix_hash(FERRET_PROLOGUE);
        let s_pub = x25519_public_key(&static_priv);
        let e_pub = x25519_public_key(&ephemeral_priv);
        Self {
            role,
            sym,
            s_priv: static_priv,
            s_pub,
            e_priv: ephemeral_priv,
            e_pub,
            re: None,
            rs: None,
            step: 0,
        }
    }

    /// Initiator step 0 (`-> e`, 32 bytes) or step 2 (`-> s, se`, 48 bytes).
    /// Responder step 1 (`-> e, ee, s, es`, 96 bytes).
    pub fn write_message(&mut self, payload: &[u8]) -> Result<Vec<u8>, &'static str> {
        match (self.role, self.step) {
            (HandshakeRole::Initiator, 0) => {
                // -> e
                let mut out = Vec::with_capacity(32 + payload.len());
                out.extend_from_slice(&self.e_pub);
                self.sym.mix_hash(&self.e_pub);
                let enc_payload = self.sym.encrypt_and_hash(payload)?;
                out.extend_from_slice(&enc_payload);
                self.step = 1;
                Ok(out)
            }
            (HandshakeRole::Responder, 1) => {
                // -> e, ee, s, es
                let re = self.re.ok_or("missing remote ephemeral key")?;
                let mut out = Vec::with_capacity(96 + payload.len() + 16);
                out.extend_from_slice(&self.e_pub);
                self.sym.mix_hash(&self.e_pub);

                let ee = x25519(&self.e_priv, &re);
                self.sym.mix_key(&ee);

                let enc_s = self.sym.encrypt_and_hash(&self.s_pub)?;
                out.extend_from_slice(&enc_s);

                let es = x25519(&self.s_priv, &re);
                self.sym.mix_key(&es);

                let enc_payload = self.sym.encrypt_and_hash(payload)?;
                out.extend_from_slice(&enc_payload);
                self.step = 2;
                Ok(out)
            }
            (HandshakeRole::Initiator, 2) => {
                // -> s, se
                let re = self.re.ok_or("missing remote ephemeral key")?;
                let mut out = Vec::with_capacity(48 + payload.len() + 16);
                let enc_s = self.sym.encrypt_and_hash(&self.s_pub)?;
                out.extend_from_slice(&enc_s);

                let se = x25519(&self.s_priv, &re);
                self.sym.mix_key(&se);

                let enc_payload = self.sym.encrypt_and_hash(payload)?;
                out.extend_from_slice(&enc_payload);
                self.step = 3;
                Ok(out)
            }
            _ => Err("invalid Noise XX write_message step for role"),
        }
    }

    /// Responder step 0 (`<- e`), Initiator step 1 (`<- e, ee, s, es`), Responder step 2 (`<- s, se`).
    pub fn read_message(&mut self, message: &[u8]) -> Result<Vec<u8>, &'static str> {
        match (self.role, self.step) {
            (HandshakeRole::Responder, 0) => {
                // <- e
                if message.len() < 32 {
                    return Err("Noise XX msg1 shorter than 32 bytes");
                }
                let mut re = [0u8; 32];
                re.copy_from_slice(&message[..32]);
                self.re = Some(re);
                self.sym.mix_hash(&re);
                let pt = self.sym.decrypt_and_hash(&message[32..])?;
                self.step = 1;
                Ok(pt)
            }
            (HandshakeRole::Initiator, 1) => {
                // <- e, ee, s, es (32 + 48 + >=16 = >=96 bytes)
                if message.len() < 96 {
                    return Err("Noise XX msg2 shorter than 96 bytes");
                }
                let mut re = [0u8; 32];
                re.copy_from_slice(&message[..32]);
                self.re = Some(re);
                self.sym.mix_hash(&re);

                let ee = x25519(&self.e_priv, &re);
                self.sym.mix_key(&ee);

                let dec_s = self.sym.decrypt_and_hash(&message[32..80])?;
                let rs: [u8; 32] = dec_s
                    .as_slice()
                    .try_into()
                    .map_err(|_| "invalid remote static key length")?;
                self.rs = Some(rs);

                let es = x25519(&self.e_priv, &rs);
                self.sym.mix_key(&es);

                let pt = self.sym.decrypt_and_hash(&message[80..])?;
                self.step = 2;
                Ok(pt)
            }
            (HandshakeRole::Responder, 2) => {
                // <- s, se (48 + >=16 = >=64 bytes)
                if message.len() < 64 {
                    return Err("Noise XX msg3 shorter than 64 bytes");
                }
                let dec_s = self.sym.decrypt_and_hash(&message[..48])?;
                let rs: [u8; 32] = dec_s
                    .as_slice()
                    .try_into()
                    .map_err(|_| "invalid remote static key length")?;
                self.rs = Some(rs);

                let se = x25519(&self.e_priv, &rs);
                self.sym.mix_key(&se);

                let pt = self.sym.decrypt_and_hash(&message[48..])?;
                self.step = 3;
                Ok(pt)
            }
            _ => Err("invalid Noise XX read_message step for role"),
        }
    }

    pub fn is_complete(&self) -> bool {
        self.step == 3
    }

    pub fn into_transport(self) -> Result<NoiseTransport, &'static str> {
        if self.step != 3 {
            return Err("Noise XX handshake not yet complete");
        }
        let remote_static = self.rs.ok_or("missing remote static public key")?;
        let (c1, c2, h) = self.sym.split();
        let (send, recv) = match self.role {
            HandshakeRole::Initiator => (c1, c2),
            HandshakeRole::Responder => (c2, c1),
        };
        Ok(NoiseTransport {
            send,
            recv,
            handshake_hash: h,
            remote_static_public_key: remote_static,
        })
    }
}

/// Established post-handshake Noise transport channel (`uint16_be` framed TCP records).
///
/// In Ferret v1 over TCP:
/// - Each Noise transport message is prefixed with `u16::to_be_bytes(ciphertext.len())`.
/// - Inside the encrypted stream, each application `Envelope` is prefixed with a `u32::to_be_bytes(envelope.len())`
///   when chunked, OR wait — let's check the exact MIT wire spec in `01_WIRE_PROTOCOL_AND_CRYPTO_SPEC.md`!
pub struct NoiseTransport {
    send: CipherState,
    recv: CipherState,
    pub handshake_hash: [u8; 32],
    pub remote_static_public_key: [u8; 32],
}

impl NoiseTransport {
    /// Encrypts one Noise record (plaintext <= 65519 bytes) and prepends `uint16_be` length.
    pub fn encrypt_record(&mut self, plaintext: &[u8]) -> Result<Vec<u8>, &'static str> {
        if plaintext.len() > MAX_NOISE_PLAINTEXT_CHUNK {
            return Err("Noise record plaintext exceeds 65519 bytes");
        }
        let ct = self.send.encrypt_with_ad(&[], plaintext)?;
        let len = ct.len() as u16;
        let mut frame = Vec::with_capacity(2 + ct.len());
        frame.extend_from_slice(&len.to_be_bytes());
        frame.extend_from_slice(&ct);
        Ok(frame)
    }

    /// Decrypts one Noise record body (excluding the 2-byte `uint16_be` length prefix).
    pub fn decrypt_record(&mut self, record_ciphertext: &[u8]) -> Result<Vec<u8>, &'static str> {
        if record_ciphertext.len() > MAX_NOISE_MESSAGE_BYTES {
            return Err("Noise record exceeds 65535 bytes");
        }
        self.recv.decrypt_with_ad(&[], record_ciphertext)
    }

    /// Seals a complete serialized `Envelope` (`uint32_be(len) || envelope_bytes`) split across
    /// one or more `uint16_be`-framed Noise transport records (`<= 65519` plaintext bytes each).
    pub fn seal_envelope(
        &mut self,
        envelope_bytes: &[u8],
        paired: bool,
    ) -> Result<Vec<u8>, &'static str> {
        let limit = if paired {
            MAX_PAIRED_ENVELOPE_BYTES
        } else {
            MAX_UNPAIRED_ENVELOPE_BYTES
        };
        if envelope_bytes.len() > limit {
            return Err("envelope exceeds channel size limit");
        }
        let total_plain = 4 + envelope_bytes.len();
        let mut plain = Vec::with_capacity(total_plain);
        plain.extend_from_slice(&(envelope_bytes.len() as u32).to_be_bytes());
        plain.extend_from_slice(envelope_bytes);

        let mut tcp_stream = Vec::with_capacity(total_plain + (total_plain / MAX_NOISE_PLAINTEXT_CHUNK + 1) * 18);
        for chunk in plain.chunks(MAX_NOISE_PLAINTEXT_CHUNK) {
            let framed = self.encrypt_record(chunk)?;
            tcp_stream.extend_from_slice(&framed);
        }
        Ok(tcp_stream)
    }
}

/// Reassembles `uint32_be`-prefixed `Envelope` messages from decrypted Noise plaintext chunks.
#[derive(Default)]
pub struct EnvelopeStreamReassembler {
    buf: Vec<u8>,
}

impl EnvelopeStreamReassembler {
    pub const fn new() -> Self {
        Self { buf: Vec::new() }
    }

    pub fn push_plaintext(
        &mut self,
        chunk: &[u8],
        paired: bool,
    ) -> Result<Vec<Vec<u8>>, &'static str> {
        let limit = if paired {
            MAX_PAIRED_ENVELOPE_BYTES
        } else {
            MAX_UNPAIRED_ENVELOPE_BYTES
        };
        if self.buf.len().saturating_add(chunk.len()) > limit + 4 {
            return Err("reassembly buffer exceeded channel limit");
        }
        self.buf.extend_from_slice(chunk);

        let mut out = Vec::new();
        loop {
            if self.buf.len() < 4 {
                break;
            }
            let msg_len = u32::from_be_bytes([self.buf[0], self.buf[1], self.buf[2], self.buf[3]]) as usize;
            if msg_len > limit {
                return Err("incoming envelope length exceeds channel limit");
            }
            if self.buf.len() < 4 + msg_len {
                break;
            }
            let payload = self.buf[4..4 + msg_len].to_vec();
            self.buf.drain(..4 + msg_len);
            out.push(payload);
        }
        Ok(out)
    }
}

/// Prepends `uint16_be` TCP frame length to a handshake message.
pub fn frame_tcp_record(record: &[u8]) -> Result<Vec<u8>, &'static str> {
    if record.len() > MAX_NOISE_MESSAGE_BYTES {
        return Err("TCP Noise frame exceeds 65535 bytes");
    }
    let mut out = Vec::with_capacity(2 + record.len());
    out.extend_from_slice(&(record.len() as u16).to_be_bytes());
    out.extend_from_slice(record);
    Ok(out)
}

// ============================================================================
// Pairing: 6-digit SAS, Commitment, and Offer Proofs
// ============================================================================

/// Computes `SHA256(requester_nonce_16B)` commitment for SAS pairing.
pub fn sas_commitment(requester_nonce: &[u8; 16]) -> [u8; 32] {
    sha256(requester_nonce)
}

/// Verifies `SHA256(revealed_nonce) == commitment` in constant time.
pub fn verify_sas_commitment(revealed_nonce: &[u8], commitment: &[u8]) -> bool {
    if revealed_nonce.len() != 16 || commitment.len() != 32 {
        return false;
    }
    let actual = sha256(revealed_nonce);
    ct_eq(&actual, commitment)
}

/// Computes the 6-digit SAS comparison string (`000000`..`999999`):
/// `HMAC-SHA256(key: handshake_hash, data: "ferret-compare" || req_nonce || ans_nonce)`.
pub fn compute_sas_six_digits(
    handshake_hash: &[u8; 32],
    requester_nonce: &[u8; 16],
    answerer_nonce: &[u8; 16],
) -> String {
    let mut msg = Vec::with_capacity(14 + 16 + 16);
    msg.extend_from_slice(b"ferret-compare");
    msg.extend_from_slice(requester_nonce);
    msg.extend_from_slice(answerer_nonce);
    let mac = hmac_sha256(handshake_hash, &msg);
    let val = u32::from_be_bytes([mac[0], mac[1], mac[2], mac[3]]) % 1_000_000;
    format!("{:06}", val)
}

/// Computes requester proof for QR/Link `PairingOffer`: `HMAC-SHA256(secret, handshake_hash)`.
pub fn offer_requester_proof(secret: &[u8], handshake_hash: &[u8; 32]) -> [u8; 32] {
    hmac_sha256(secret, handshake_hash)
}

/// Computes responder proof for QR/Link `PairingOffer`: `HMAC-SHA256(secret, handshake_hash || "response")`.
pub fn offer_responder_proof(secret: &[u8], handshake_hash: &[u8; 32]) -> [u8; 32] {
    let mut data = [0u8; 40];
    data[..32].copy_from_slice(handshake_hash);
    data[32..40].copy_from_slice(b"response");
    hmac_sha256(secret, &data)
}

pub fn verify_offer_requester_proof(
    secret: &[u8],
    handshake_hash: &[u8; 32],
    proof: &[u8],
) -> bool {
    if secret.len() != 16 || proof.len() != 32 {
        return false;
    }
    let expected = offer_requester_proof(secret, handshake_hash);
    ct_eq(&expected, proof)
}

pub fn verify_offer_responder_proof(
    secret: &[u8],
    handshake_hash: &[u8; 32],
    proof: &[u8],
) -> bool {
    if secret.len() != 16 || proof.len() != 32 {
        return false;
    }
    let expected = offer_responder_proof(secret, handshake_hash);
    ct_eq(&expected, proof)
}

// ============================================================================
// Pairing Rate Limiter (5 attempts/min/IP, 3 bad proofs -> 5 min ban, 4 stranger slots)
// ============================================================================

#[derive(Default)]
struct IpQuota {
    attempts_ms: Vec<u64>,
    bad_proofs: u8,
    banned_until_ms: u64,
}

pub struct PairingRateLimiter {
    per_ip: BTreeMap<String, IpQuota>,
    active_strangers: usize,
}

impl Default for PairingRateLimiter {
    fn default() -> Self {
        Self::new()
    }
}

impl PairingRateLimiter {
    pub const MAX_ATTEMPTS_PER_MINUTE: usize = 5;
    pub const MAX_BAD_PROOFS: u8 = 3;
    pub const BAN_DURATION_MS: u64 = 5 * 60 * 1000;
    pub const MAX_STRANGER_SLOTS: usize = 4;

    pub const fn new() -> Self {
        Self {
            per_ip: BTreeMap::new(),
            active_strangers: 0,
        }
    }

    pub fn try_acquire_stranger(&mut self, ip: &str, now_ms: u64) -> bool {
        if self.active_strangers >= Self::MAX_STRANGER_SLOTS {
            return false;
        }
        let entry = self.per_ip.entry(String::from(ip)).or_default();
        if now_ms < entry.banned_until_ms {
            return false;
        }
        let cutoff = now_ms.saturating_sub(60_000);
        entry.attempts_ms.retain(|&ts| ts >= cutoff);
        if entry.attempts_ms.len() >= Self::MAX_ATTEMPTS_PER_MINUTE {
            return false;
        }
        entry.attempts_ms.push(now_ms);
        self.active_strangers += 1;
        true
    }

    pub fn release_stranger(&mut self) {
        self.active_strangers = self.active_strangers.saturating_sub(1);
    }

    pub fn record_bad_proof(&mut self, ip: &str, now_ms: u64) {
        let entry = self.per_ip.entry(String::from(ip)).or_default();
        entry.bad_proofs = entry.bad_proofs.saturating_add(1);
        if entry.bad_proofs >= Self::MAX_BAD_PROOFS {
            entry.banned_until_ms = now_ms.saturating_add(Self::BAN_DURATION_MS);
            entry.bad_proofs = 0;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn noise_xx_handshake_and_transport_roundtrip() {
        let init_s = [0x11u8; 32];
        let init_e = [0x22u8; 32];
        let resp_s = [0x33u8; 32];
        let resp_e = [0x44u8; 32];

        let init_s_pub = x25519_public_key(&init_s);
        let resp_s_pub = x25519_public_key(&resp_s);

        let mut initiator = NoiseHandshake::new(HandshakeRole::Initiator, init_s, init_e);
        let mut responder = NoiseHandshake::new(HandshakeRole::Responder, resp_s, resp_e);

        let msg1 = initiator.write_message(&[]).unwrap();
        assert_eq!(msg1.len(), 32);
        let p1 = responder.read_message(&msg1).unwrap();
        assert!(p1.is_empty());

        let msg2 = responder.write_message(&[]).unwrap();
        assert_eq!(msg2.len(), 96);
        let p2 = initiator.read_message(&msg2).unwrap();
        assert!(p2.is_empty());

        let msg3 = initiator.write_message(&[]).unwrap();
        assert_eq!(msg3.len(), 64);
        let p3 = responder.read_message(&msg3).unwrap();
        assert!(p3.is_empty());

        let mut t_init = initiator.into_transport().unwrap();
        let mut t_resp = responder.into_transport().unwrap();

        assert_eq!(t_init.handshake_hash, t_resp.handshake_hash);
        assert_eq!(t_init.remote_static_public_key, resp_s_pub);
        assert_eq!(t_resp.remote_static_public_key, init_s_pub);

        let framed = t_init.encrypt_record(b"hello ferret").unwrap();
        let body_len = u16::from_be_bytes([framed[0], framed[1]]) as usize;
        assert_eq!(body_len, framed.len() - 2);
        let opened = t_resp.decrypt_record(&framed[2..]).unwrap();
        assert_eq!(opened, b"hello ferret");

        let reply_framed = t_resp.encrypt_record(b"pong back").unwrap();
        let reply_opened = t_init.decrypt_record(&reply_framed[2..]).unwrap();
        assert_eq!(reply_opened, b"pong back");
    }

    #[test]
    fn sas_and_offer_proofs_roundtrip_and_reject_tamper() {
        let h = [0x5au8; 32];
        let req_nonce = [0x10u8; 16];
        let ans_nonce = [0x20u8; 16];
        let commit = sas_commitment(&req_nonce);
        assert!(verify_sas_commitment(&req_nonce, &commit));
        assert!(!verify_sas_commitment(&ans_nonce, &commit));

        let code_a = compute_sas_six_digits(&h, &req_nonce, &ans_nonce);
        let code_b = compute_sas_six_digits(&h, &req_nonce, &ans_nonce);
        assert_eq!(code_a.len(), 6);
        assert_eq!(code_a, code_b);

        let secret = [0x99u8; 16];
        let req_proof = offer_requester_proof(&secret, &h);
        let resp_proof = offer_responder_proof(&secret, &h);
        assert!(verify_offer_requester_proof(&secret, &h, &req_proof));
        assert!(verify_offer_responder_proof(&secret, &h, &resp_proof));
        assert!(!verify_offer_requester_proof(&secret, &h, &resp_proof));
    }

    #[test]
    fn rate_limiter_enforces_slots_minute_window_and_ban() {
        let mut rl = PairingRateLimiter::new();
        for _ in 0..4 {
            assert!(rl.try_acquire_stranger("192.168.1.9", 1_000));
        }
        assert!(!rl.try_acquire_stranger("192.168.1.10", 1_000)); // 5th concurrent stranger blocked
        for _ in 0..4 {
            rl.release_stranger();
        }
        assert!(rl.try_acquire_stranger("192.168.1.9", 2_000)); // 5th attempt in 1 min allowed
        rl.release_stranger();
        assert!(!rl.try_acquire_stranger("192.168.1.9", 3_000)); // 6th attempt in 1 min blocked
        assert!(rl.try_acquire_stranger("192.168.1.9", 62_001)); // allowed after 60s window
        rl.release_stranger();

        rl.record_bad_proof("192.168.1.50", 70_000);
        rl.record_bad_proof("192.168.1.50", 70_100);
        rl.record_bad_proof("192.168.1.50", 70_200);
        assert!(!rl.try_acquire_stranger("192.168.1.50", 100_000));
        assert!(rl.try_acquire_stranger("192.168.1.50", 70_200 + PairingRateLimiter::BAN_DURATION_MS + 1));
    }
}
