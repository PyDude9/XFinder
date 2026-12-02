//! Pure-Rust cryptographic primitives and encodings for Ferret v1 (`#![forbid(unsafe_code)]`).
//!
//! Zero external crate dependencies:
//! - FIPS 180-4 SHA-256 & RFC 2104 HMAC-SHA256
//! - RFC 7748 X25519 scalar multiplication over GF(2^255 - 19)
//! - RFC 8439 ChaCha20-Poly1305 AEAD
//! - RFC 4648 unpadded lowercase Base32 (`device_id`) and unpadded Base64url (`ferret://pair?o=`)

use std::string::String;
use std::vec::Vec;

/// Constant-time byte slice equality check.
#[inline]
pub fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff: u8 = 0;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

// ============================================================================
// FIPS 180-4 SHA-256 & RFC 2104 HMAC-SHA256
// ============================================================================

const SHA256_K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

#[derive(Clone)]
pub struct Sha256 {
    state: [u32; 8],
    buf: [u8; 64],
    buf_len: usize,
    total_len: u64,
}

impl Default for Sha256 {
    fn default() -> Self {
        Self::new()
    }
}

impl Sha256 {
    pub const fn new() -> Self {
        Self {
            state: [
                0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
            ],
            buf: [0u8; 64],
            buf_len: 0,
            total_len: 0,
        }
    }

    pub fn update(&mut self, mut data: &[u8]) {
        self.total_len = self.total_len.wrapping_add(data.len() as u64);
        if self.buf_len > 0 {
            let take = core::cmp::min(64 - self.buf_len, data.len());
            self.buf[self.buf_len..self.buf_len + take].copy_from_slice(&data[..take]);
            self.buf_len += take;
            data = &data[take..];
            if self.buf_len == 64 {
                let block = self.buf;
                self.compress(&block);
                self.buf_len = 0;
            }
        }
        while data.len() >= 64 {
            let mut block = [0u8; 64];
            block.copy_from_slice(&data[..64]);
            self.compress(&block);
            data = &data[64..];
        }
        if !data.is_empty() {
            self.buf[..data.len()].copy_from_slice(data);
            self.buf_len = data.len();
        }
    }

    pub fn finalize(mut self) -> [u8; 32] {
        let bit_len = self.total_len.wrapping_mul(8);
        self.buf[self.buf_len] = 0x80;
        self.buf_len += 1;
        if self.buf_len > 56 {
            for b in &mut self.buf[self.buf_len..64] {
                *b = 0;
            }
            let block = self.buf;
            self.compress(&block);
            self.buf_len = 0;
        }
        for b in &mut self.buf[self.buf_len..56] {
            *b = 0;
        }
        self.buf[56..64].copy_from_slice(&bit_len.to_be_bytes());
        let block = self.buf;
        self.compress(&block);

        let mut out = [0u8; 32];
        for (i, &word) in self.state.iter().enumerate() {
            out[i * 4..i * 4 + 4].copy_from_slice(&word.to_be_bytes());
        }
        out
    }

    fn compress(&mut self, block: &[u8; 64]) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                block[i * 4],
                block[i * 4 + 1],
                block[i * 4 + 2],
                block[i * 4 + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let mut a = self.state[0];
        let mut b = self.state[1];
        let mut c = self.state[2];
        let mut d = self.state[3];
        let mut e = self.state[4];
        let mut f = self.state[5];
        let mut g = self.state[6];
        let mut h = self.state[7];

        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = h
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(SHA256_K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            h = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }

        self.state[0] = self.state[0].wrapping_add(a);
        self.state[1] = self.state[1].wrapping_add(b);
        self.state[2] = self.state[2].wrapping_add(c);
        self.state[3] = self.state[3].wrapping_add(d);
        self.state[4] = self.state[4].wrapping_add(e);
        self.state[5] = self.state[5].wrapping_add(f);
        self.state[6] = self.state[6].wrapping_add(g);
        self.state[7] = self.state[7].wrapping_add(h);
    }
}

pub fn sha256(data: &[u8]) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(data);
    h.finalize()
}

pub fn hmac_sha256(key: &[u8], data: &[u8]) -> [u8; 32] {
    let mut k_block = [0u8; 64];
    if key.len() > 64 {
        let hashed = sha256(key);
        k_block[..32].copy_from_slice(&hashed);
    } else {
        k_block[..key.len()].copy_from_slice(key);
    }

    let mut ipad = [0x36u8; 64];
    let mut opad = [0x5cu8; 64];
    for i in 0..64 {
        ipad[i] ^= k_block[i];
        opad[i] ^= k_block[i];
    }

    let mut inner = Sha256::new();
    inner.update(&ipad);
    inner.update(data);
    let inner_digest = inner.finalize();

    let mut outer = Sha256::new();
    outer.update(&opad);
    outer.update(&inner_digest);
    outer.finalize()
}

pub fn hkdf_sha256_2(chaining_key: &[u8; 32], input_key_material: &[u8]) -> ([u8; 32], [u8; 32]) {
    let temp_key = hmac_sha256(chaining_key, input_key_material);
    let out1 = hmac_sha256(&temp_key, &[0x01]);
    let mut in2 = [0u8; 33];
    in2[..32].copy_from_slice(&out1);
    in2[32] = 0x02;
    let out2 = hmac_sha256(&temp_key, &in2);
    (out1, out2)
}

// ============================================================================
// RFC 7748 X25519 (GF(2^255 - 19) Montgomery Ladder, 16-bit limbs in i64)
// ============================================================================

type Fe = [i64; 16];

#[inline]
fn fe_zero() -> Fe {
    [0i64; 16]
}

#[inline]
fn fe_one() -> Fe {
    let mut out = [0i64; 16];
    out[0] = 1;
    out
}

fn fe_from_bytes(b: &[u8; 32]) -> Fe {
    let mut out = [0i64; 16];
    for i in 0..16 {
        out[i] = (b[2 * i] as i64) | ((b[2 * i + 1] as i64) << 8);
    }
    out[15] &= 0x7fff;
    out
}

fn fe_carry(a: &mut Fe) {
    for i in 0..16 {
        let carry = a[i] >> 16;
        a[i] -= carry << 16;
        if i < 15 {
            a[i + 1] += carry;
        } else {
            a[0] += 38 * carry;
        }
    }
}

fn fe_add(a: &Fe, b: &Fe) -> Fe {
    let mut out = [0i64; 16];
    for i in 0..16 {
        out[i] = a[i] + b[i];
    }
    out
}

fn fe_sub(a: &Fe, b: &Fe) -> Fe {
    let mut out = [0i64; 16];
    for i in 0..16 {
        out[i] = a[i] - b[i];
    }
    out
}

fn fe_mul(a: &Fe, b: &Fe) -> Fe {
    let mut t = [0i64; 31];
    for i in 0..16 {
        for j in 0..16 {
            t[i + j] += a[i] * b[j];
        }
    }
    for i in 0..15 {
        t[i] += 38 * t[i + 16];
    }
    let mut out = [0i64; 16];
    out.copy_from_slice(&t[..16]);
    fe_carry(&mut out);
    fe_carry(&mut out);
    out
}

fn fe_sq(a: &Fe) -> Fe {
    fe_mul(a, a)
}

fn fe_inv(a: &Fe) -> Fe {
    let mut c = *a;
    for i in (0..=253).rev() {
        c = fe_sq(&c);
        if i != 2 && i != 4 {
            c = fe_mul(&c, a);
        }
    }
    c
}

fn fe_cswap(p: &mut Fe, q: &mut Fe, bit: i64) {
    let mask = !(bit - 1);
    for i in 0..16 {
        let t = mask & (p[i] ^ q[i]);
        p[i] ^= t;
        q[i] ^= t;
    }
}

fn fe_to_bytes(n: &Fe) -> [u8; 32] {
    let mut t = *n;
    fe_carry(&mut t);
    fe_carry(&mut t);
    fe_carry(&mut t);

    let mut m = [0i64; 16];
    for _ in 0..2 {
        m[0] = t[0] - 0xffed;
        for i in 1..15 {
            m[i] = t[i] - 0xffff - ((m[i - 1] >> 16) & 1);
            m[i - 1] &= 0xffff;
        }
        m[15] = t[15] - 0x7fff - ((m[14] >> 16) & 1);
        let b = (m[15] >> 16) & 1;
        m[14] &= 0xffff;
        fe_cswap(&mut t, &mut m, 1 - b);
    }

    let mut out = [0u8; 32];
    for i in 0..16 {
        out[2 * i] = (t[i] & 0xff) as u8;
        out[2 * i + 1] = ((t[i] >> 8) & 0xff) as u8;
    }
    out
}

/// RFC 7748 X25519 scalar multiplication.
pub fn x25519(scalar: &[u8; 32], point: &[u8; 32]) -> [u8; 32] {
    let mut k = *scalar;
    k[0] &= 248;
    k[31] = (k[31] & 127) | 64;

    let x = fe_from_bytes(point);
    let mut a = fe_one();
    let mut b = x;
    let mut c = fe_zero();
    let mut d = fe_one();

    let mut a24 = fe_zero();
    a24[0] = 0xdb41;
    a24[1] = 1; // 121665 = 0x1db41

    for i in (0..255).rev() {
        let r = ((k[i >> 3] >> (i & 7)) & 1) as i64;
        fe_cswap(&mut a, &mut b, r);
        fe_cswap(&mut c, &mut d, r);

        let e = fe_add(&a, &c);
        let a_minus_c = fe_sub(&a, &c);
        let c_plus_d = fe_add(&b, &d);
        let b_minus_d = fe_sub(&b, &d);

        let d_sq = fe_sq(&e);
        let f_sq = fe_sq(&a_minus_c);
        let cb = fe_mul(&c_plus_d, &a_minus_c);
        let da = fe_mul(&b_minus_d, &e);

        let da_plus_cb = fe_add(&da, &cb);
        let da_minus_cb = fe_sub(&da, &cb);

        b = fe_sq(&da_plus_cb);
        let diff_sq = fe_sq(&da_minus_cb);
        d = fe_mul(&x, &diff_sq);

        a = fe_mul(&d_sq, &f_sq);
        let g = fe_sub(&d_sq, &f_sq);
        let a24_g = fe_mul(&a24, &g);
        let sum = fe_add(&d_sq, &a24_g);
        c = fe_mul(&g, &sum);

        fe_cswap(&mut a, &mut b, r);
        fe_cswap(&mut c, &mut d, r);
    }

    let inv_c = fe_inv(&c);
    let res = fe_mul(&a, &inv_c);
    fe_to_bytes(&res)
}

/// Derives the X25519 public key for `secret_scalar` using basepoint `9`.
pub fn x25519_public_key(secret_scalar: &[u8; 32]) -> [u8; 32] {
    let mut basepoint = [0u8; 32];
    basepoint[0] = 9;
    x25519(secret_scalar, &basepoint)
}

// ============================================================================
// RFC 8439 ChaCha20-Poly1305 AEAD
// ============================================================================

#[inline]
fn quarter_round(s: &mut [u32; 16], a: usize, b: usize, c: usize, d: usize) {
    s[a] = s[a].wrapping_add(s[b]);
    s[d] ^= s[a];
    s[d] = s[d].rotate_left(16);

    s[c] = s[c].wrapping_add(s[d]);
    s[b] ^= s[c];
    s[b] = s[b].rotate_left(12);

    s[a] = s[a].wrapping_add(s[b]);
    s[d] ^= s[a];
    s[d] = s[d].rotate_left(8);

    s[c] = s[c].wrapping_add(s[d]);
    s[b] ^= s[c];
    s[b] = s[b].rotate_left(7);
}

fn chacha20_block(key: &[u8; 32], counter: u32, nonce: &[u8; 12]) -> [u8; 64] {
    let mut state = [0u32; 16];
    state[0] = 0x61707865;
    state[1] = 0x3320646e;
    state[2] = 0x79622d32;
    state[3] = 0x6b206574;
    for i in 0..8 {
        state[4 + i] = u32::from_le_bytes([
            key[4 * i],
            key[4 * i + 1],
            key[4 * i + 2],
            key[4 * i + 3],
        ]);
    }
    state[12] = counter;
    for i in 0..3 {
        state[13 + i] = u32::from_le_bytes([
            nonce[4 * i],
            nonce[4 * i + 1],
            nonce[4 * i + 2],
            nonce[4 * i + 3],
        ]);
    }

    let mut working = state;
    for _ in 0..10 {
        quarter_round(&mut working, 0, 4, 8, 12);
        quarter_round(&mut working, 1, 5, 9, 13);
        quarter_round(&mut working, 2, 6, 10, 14);
        quarter_round(&mut working, 3, 7, 11, 15);
        quarter_round(&mut working, 0, 5, 10, 15);
        quarter_round(&mut working, 1, 6, 11, 12);
        quarter_round(&mut working, 2, 7, 8, 13);
        quarter_round(&mut working, 3, 4, 9, 14);
    }

    let mut out = [0u8; 64];
    for i in 0..16 {
        let word = working[i].wrapping_add(state[i]);
        out[4 * i..4 * i + 4].copy_from_slice(&word.to_le_bytes());
    }
    out
}

fn chacha20_xor(key: &[u8; 32], initial_counter: u32, nonce: &[u8; 12], data: &mut [u8]) {
    let mut counter = initial_counter;
    for chunk in data.chunks_mut(64) {
        let stream = chacha20_block(key, counter, nonce);
        counter = counter.wrapping_add(1);
        for (b, &k) in chunk.iter_mut().zip(stream.iter()) {
            *b ^= k;
        }
    }
}

/// Poly1305 one-time authenticator using 26-bit limbs over GF(2^130 - 5).
fn poly1305_mac(otk: &[u8; 32], aad: &[u8], ciphertext: &[u8]) -> [u8; 16] {
    let r0 = (u32::from_le_bytes([otk[0], otk[1], otk[2], otk[3]])) & 0x3ffffff;
    let r1 = (u32::from_le_bytes([otk[3], otk[4], otk[5], otk[6]]) >> 2) & 0x3ffff03;
    let r2 = (u32::from_le_bytes([otk[6], otk[7], otk[8], otk[9]]) >> 4) & 0x3ffc0ff;
    let r3 = (u32::from_le_bytes([otk[9], otk[10], otk[11], otk[12]]) >> 6) & 0x3f03fff;
    let r4 = (u32::from_le_bytes([otk[12], otk[13], otk[14], otk[15]]) >> 8) & 0x00fffff;

    let s1 = r1 * 5;
    let s2 = r2 * 5;
    let s3 = r3 * 5;
    let s4 = r4 * 5;

    let mut h0: u32 = 0;
    let mut h1: u32 = 0;
    let mut h2: u32 = 0;
    let mut h3: u32 = 0;
    let mut h4: u32 = 0;

    let mut process_block = |block: &[u8; 16], hibit: u32| {
        h0 += (u32::from_le_bytes([block[0], block[1], block[2], block[3]])) & 0x3ffffff;
        h1 += (u32::from_le_bytes([block[3], block[4], block[5], block[6]]) >> 2) & 0x3ffffff;
        h2 += (u32::from_le_bytes([block[6], block[7], block[8], block[9]]) >> 4) & 0x3ffffff;
        h3 += (u32::from_le_bytes([block[9], block[10], block[11], block[12]]) >> 6) & 0x3ffffff;
        h4 += (u32::from_le_bytes([block[12], block[13], block[14], block[15]]) >> 8) | hibit;

        let d0 = (h0 as u64) * (r0 as u64)
            + (h1 as u64) * (s4 as u64)
            + (h2 as u64) * (s3 as u64)
            + (h3 as u64) * (s2 as u64)
            + (h4 as u64) * (s1 as u64);
        let mut d1 = (h0 as u64) * (r1 as u64)
            + (h1 as u64) * (r0 as u64)
            + (h2 as u64) * (s4 as u64)
            + (h3 as u64) * (s3 as u64)
            + (h4 as u64) * (s2 as u64);
        let mut d2 = (h0 as u64) * (r2 as u64)
            + (h1 as u64) * (r1 as u64)
            + (h2 as u64) * (r0 as u64)
            + (h3 as u64) * (s4 as u64)
            + (h4 as u64) * (s3 as u64);
        let mut d3 = (h0 as u64) * (r3 as u64)
            + (h1 as u64) * (r2 as u64)
            + (h2 as u64) * (r1 as u64)
            + (h3 as u64) * (r0 as u64)
            + (h4 as u64) * (s4 as u64);
        let mut d4 = (h0 as u64) * (r4 as u64)
            + (h1 as u64) * (r3 as u64)
            + (h2 as u64) * (r2 as u64)
            + (h3 as u64) * (r1 as u64)
            + (h4 as u64) * (r0 as u64);

        let mut c: u32;
        c = (d0 >> 26) as u32;
        h0 = (d0 as u32) & 0x3ffffff;
        d1 += c as u64;
        c = (d1 >> 26) as u32;
        h1 = (d1 as u32) & 0x3ffffff;
        d2 += c as u64;
        c = (d2 >> 26) as u32;
        h2 = (d2 as u32) & 0x3ffffff;
        d3 += c as u64;
        c = (d3 >> 26) as u32;
        h3 = (d3 as u32) & 0x3ffffff;
        d4 += c as u64;
        c = (d4 >> 26) as u32;
        h4 = (d4 as u32) & 0x3ffffff;
        h0 += c * 5;
        c = h0 >> 26;
        h0 &= 0x3ffffff;
        h1 += c;
    };

    let mut feed_padded = |slice: &[u8]| {
        for chunk in slice.chunks(16) {
            let mut blk = [0u8; 16];
            blk[..chunk.len()].copy_from_slice(chunk);
            process_block(&blk, 1 << 24);
        }
    };

    feed_padded(aad);
    feed_padded(ciphertext);

    let mut lengths = [0u8; 16];
    lengths[..8].copy_from_slice(&(aad.len() as u64).to_le_bytes());
    lengths[8..16].copy_from_slice(&(ciphertext.len() as u64).to_le_bytes());
    process_block(&lengths, 1 << 24);

    // Final modular reduction modulo 2^130 - 5
    let mut c: u32;
    c = h1 >> 26;
    h1 &= 0x3ffffff;
    h2 += c;
    c = h2 >> 26;
    h2 &= 0x3ffffff;
    h3 += c;
    c = h3 >> 26;
    h3 &= 0x3ffffff;
    h4 += c;
    c = h4 >> 26;
    h4 &= 0x3ffffff;
    h0 += c * 5;
    c = h0 >> 26;
    h0 &= 0x3ffffff;
    h1 += c;

    let mut g0 = h0.wrapping_add(5);
    c = g0 >> 26;
    g0 &= 0x3ffffff;
    let mut g1 = h1.wrapping_add(c);
    c = g1 >> 26;
    g1 &= 0x3ffffff;
    let mut g2 = h2.wrapping_add(c);
    c = g2 >> 26;
    g2 &= 0x3ffffff;
    let mut g3 = h3.wrapping_add(c);
    c = g3 >> 26;
    g3 &= 0x3ffffff;
    let mut g4 = h4.wrapping_add(c).wrapping_sub(1 << 26);

    let mask = (g4 >> 31).wrapping_sub(1);
    g0 &= mask;
    g1 &= mask;
    g2 &= mask;
    g3 &= mask;
    g4 &= mask;
    let nmask = !mask;
    h0 = (h0 & nmask) | g0;
    h1 = (h1 & nmask) | g1;
    h2 = (h2 & nmask) | g2;
    h3 = (h3 & nmask) | g3;
    h4 = (h4 & nmask) | g4;

    let w0 = (h0 | (h1 << 26)) as u64;
    let w1 = ((h1 >> 6) | (h2 << 20)) as u64;
    let w2 = ((h2 >> 12) | (h3 << 14)) as u64;
    let w3 = ((h3 >> 18) | (h4 << 8)) as u64;

    let pad0 = u32::from_le_bytes([otk[16], otk[17], otk[18], otk[19]]) as u64;
    let pad1 = u32::from_le_bytes([otk[20], otk[21], otk[22], otk[23]]) as u64;
    let pad2 = u32::from_le_bytes([otk[24], otk[25], otk[26], otk[27]]) as u64;
    let pad3 = u32::from_le_bytes([otk[28], otk[29], otk[30], otk[31]]) as u64;

    let f0 = w0 + pad0;
    let f1 = w1 + pad1 + (f0 >> 32);
    let f2 = w2 + pad2 + (f1 >> 32);
    let f3 = w3 + pad3 + (f2 >> 32);

    let mut tag = [0u8; 16];
    tag[0..4].copy_from_slice(&(f0 as u32).to_le_bytes());
    tag[4..8].copy_from_slice(&(f1 as u32).to_le_bytes());
    tag[8..12].copy_from_slice(&(f2 as u32).to_le_bytes());
    tag[12..16].copy_from_slice(&(f3 as u32).to_le_bytes());
    tag
}

/// Encrypts `plaintext` with RFC 8439 ChaCha20-Poly1305, returning `ciphertext || 16B tag`.
pub fn chacha20_poly1305_encrypt(
    key: &[u8; 32],
    nonce: &[u8; 12],
    aad: &[u8],
    plaintext: &[u8],
) -> Vec<u8> {
    let block0 = chacha20_block(key, 0, nonce);
    let mut otk = [0u8; 32];
    otk.copy_from_slice(&block0[..32]);

    let mut out = Vec::with_capacity(plaintext.len() + 16);
    out.extend_from_slice(plaintext);
    chacha20_xor(key, 1, nonce, &mut out);

    let tag = poly1305_mac(&otk, aad, &out);
    out.extend_from_slice(&tag);
    out
}

/// Decrypts `ciphertext_and_tag` with RFC 8439 ChaCha20-Poly1305 in constant time.
pub fn chacha20_poly1305_decrypt(
    key: &[u8; 32],
    nonce: &[u8; 12],
    aad: &[u8],
    ciphertext_and_tag: &[u8],
) -> Result<Vec<u8>, &'static str> {
    if ciphertext_and_tag.len() < 16 {
        return Err("ciphertext shorter than 16-byte Poly1305 tag");
    }
    let ct_len = ciphertext_and_tag.len() - 16;
    let ct = &ciphertext_and_tag[..ct_len];
    let tag = &ciphertext_and_tag[ct_len..];

    let block0 = chacha20_block(key, 0, nonce);
    let mut otk = [0u8; 32];
    otk.copy_from_slice(&block0[..32]);

    let expected_tag = poly1305_mac(&otk, aad, ct);
    if !ct_eq(tag, &expected_tag) {
        return Err("Poly1305 authentication tag mismatch");
    }

    let mut pt = ct.to_vec();
    chacha20_xor(key, 1, nonce, &mut pt);
    Ok(pt)
}

// ============================================================================
// Ferret Device ID (Base32 lowercase unpadded) & Base64url (Pairing Offer)
// ============================================================================

const BASE32_LOWER: &[u8; 32] = b"abcdefghijklmnopqrstuvwxyz234567";

/// Derives the 16-char Ferret `device_id`: `Base32LowerUnpadded(SHA256(static_pubkey_32B)[0..10])`.
pub fn device_id_from_public_key(public_key: &[u8; 32]) -> String {
    let digest = sha256(public_key);
    let first10 = &digest[..10]; // 80 bits = exact 16 * 5-bit Base32 symbols
    let mut bits: u128 = 0;
    for &b in first10 {
        bits = (bits << 8) | (b as u128);
    }
    let mut out = [0u8; 16];
    for i in 0..16 {
        let shift = (15 - i) * 5;
        let idx = ((bits >> shift) & 0x1f) as usize;
        out[i] = BASE32_LOWER[idx];
    }
    String::from_utf8(out.to_vec()).unwrap_or_default()
}

/// Validates a 16-character `[a-z2-7]{16}` Ferret `device_id`.
pub fn is_valid_device_id(id: &str) -> bool {
    id.len() == 16
        && id
            .bytes()
            .all(|b| b.is_ascii_lowercase() || (b'2'..=b'7').contains(&b))
}

/// Formats `aleqetvlb6nkhnge` as `aleq-etvl-b6nk-hnge`.
pub fn format_device_id_grouped(id: &str) -> String {
    if id.len() != 16 {
        return String::from(id);
    }
    format!(
        "{}-{}-{}-{}",
        &id[0..4],
        &id[4..8],
        &id[8..12],
        &id[12..16]
    )
}

/// Short uppercase disambiguator suffix `(HNGE)` for duplicate device names (`"Pixel 8 (HNGE)"`).
pub fn short_disambiguator(id: &str) -> String {
    if id.len() < 4 {
        return id.to_ascii_uppercase();
    }
    id[id.len() - 4..].to_ascii_uppercase()
}

const B64URL: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

/// Unpadded RFC 4648 §5 `base64url` encoding (`ferret://pair?o=<offer>`).
pub fn base64url_encode(data: &[u8]) -> String {
    let mut out = Vec::with_capacity((data.len() * 4).div_ceil(3));
    let mut chunks = data.chunks_exact(3);
    for c in &mut chunks {
        let n = ((c[0] as u32) << 16) | ((c[1] as u32) << 8) | (c[2] as u32);
        out.push(B64URL[((n >> 18) & 63) as usize]);
        out.push(B64URL[((n >> 12) & 63) as usize]);
        out.push(B64URL[((n >> 6) & 63) as usize]);
        out.push(B64URL[(n & 63) as usize]);
    }
    let rem = chunks.remainder();
    if rem.len() == 1 {
        let n = (rem[0] as u32) << 16;
        out.push(B64URL[((n >> 18) & 63) as usize]);
        out.push(B64URL[((n >> 12) & 63) as usize]);
    } else if rem.len() == 2 {
        let n = ((rem[0] as u32) << 16) | ((rem[1] as u32) << 8);
        out.push(B64URL[((n >> 18) & 63) as usize]);
        out.push(B64URL[((n >> 12) & 63) as usize]);
        out.push(B64URL[((n >> 6) & 63) as usize]);
    }
    String::from_utf8(out).unwrap_or_default()
}

/// Decodes unpadded (or `=`-padded) `base64url`.
pub fn base64url_decode(s: &str) -> Result<Vec<u8>, &'static str> {
    let trimmed = s.trim().trim_end_matches('=');
    if trimmed.len() % 4 == 1 {
        return Err("invalid base64url length");
    }
    let map_byte = |b: u8| -> Result<u32, &'static str> {
        match b {
            b'A'..=b'Z' => Ok((b - b'A') as u32),
            b'a'..=b'z' => Ok((b - b'a' + 26) as u32),
            b'0'..=b'9' => Ok((b - b'0' + 52) as u32),
            b'-' | b'+' => Ok(62),
            b'_' | b'/' => Ok(63),
            _ => Err("invalid base64url character"),
        }
    };

    let bytes = trimmed.as_bytes();
    let mut out = Vec::with_capacity(bytes.len() * 3 / 4);
    let mut chunks = bytes.chunks_exact(4);
    for c in &mut chunks {
        let n = (map_byte(c[0])? << 18)
            | (map_byte(c[1])? << 12)
            | (map_byte(c[2])? << 6)
            | map_byte(c[3])?;
        out.push(((n >> 16) & 0xff) as u8);
        out.push(((n >> 8) & 0xff) as u8);
        out.push((n & 0xff) as u8);
    }
    let rem = chunks.remainder();
    if rem.len() == 2 {
        let n = (map_byte(rem[0])? << 18) | (map_byte(rem[1])? << 12);
        out.push(((n >> 16) & 0xff) as u8);
    } else if rem.len() == 3 {
        let n = (map_byte(rem[0])? << 18) | (map_byte(rem[1])? << 12) | (map_byte(rem[2])? << 6);
        out.push(((n >> 16) & 0xff) as u8);
        out.push(((n >> 8) & 0xff) as u8);
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex_decode(s: &str) -> Vec<u8> {
        let bytes = s.as_bytes();
        let mut out = Vec::with_capacity(bytes.len() / 2);
        for chunk in bytes.chunks_exact(2) {
            let hi = (chunk[0] as char).to_digit(16).unwrap() as u8;
            let lo = (chunk[1] as char).to_digit(16).unwrap() as u8;
            out.push((hi << 4) | lo);
        }
        out
    }

    #[test]
    fn clean_room_device_id_vector_matches_exact() {
        let pub_hex = "222bd01c274050f05d188382b9ead47d24407794515af5be557cd17baa97873c";
        let pk: [u8; 32] = hex_decode(pub_hex).try_into().unwrap();
        let id = device_id_from_public_key(&pk);
        assert_eq!(id, "aleqetvlb6nkhnge");
        assert!(is_valid_device_id(&id));
        assert_eq!(format_device_id_grouped(&id), "aleq-etvl-b6nk-hnge");
        assert_eq!(short_disambiguator(&id), "HNGE");
    }

    #[test]
    fn rfc7748_x25519_official_vector() {
        let alice_priv: [u8; 32] =
            hex_decode("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
                .try_into()
                .unwrap();
        let alice_pub_expected: [u8; 32] =
            hex_decode("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")
                .try_into()
                .unwrap();
        let bob_priv: [u8; 32] =
            hex_decode("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
                .try_into()
                .unwrap();
        let bob_pub_expected: [u8; 32] =
            hex_decode("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f")
                .try_into()
                .unwrap();
        let shared_expected: [u8; 32] =
            hex_decode("4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742")
                .try_into()
                .unwrap();

        assert_eq!(x25519_public_key(&alice_priv), alice_pub_expected);
        assert_eq!(x25519_public_key(&bob_priv), bob_pub_expected);
        assert_eq!(x25519(&alice_priv, &bob_pub_expected), shared_expected);
        assert_eq!(x25519(&bob_priv, &alice_pub_expected), shared_expected);
    }

    #[test]
    fn rfc8439_chacha20_poly1305_official_vector() {
        let key: [u8; 32] =
            hex_decode("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f")
                .try_into()
                .unwrap();
        let nonce: [u8; 12] = hex_decode("070000004041424344454647").try_into().unwrap();
        let aad = hex_decode("50515253c0c1c2c3c4c5c6c7");
        let plaintext = b"Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.";

        let ct = chacha20_poly1305_encrypt(&key, &nonce, &aad, plaintext);
        let expected_tag = hex_decode("1ae10b594f09e26a7e902ecbd0600691");
        assert_eq!(&ct[ct.len() - 16..], expected_tag.as_slice());

        let opened = chacha20_poly1305_decrypt(&key, &nonce, &aad, &ct).unwrap();
        assert_eq!(opened.as_slice(), plaintext.as_slice());

        let mut tampered = ct.clone();
        tampered[0] ^= 0x01;
        assert!(chacha20_poly1305_decrypt(&key, &nonce, &aad, &tampered).is_err());
    }

    #[test]
    fn base64url_roundtrip_all_remainders() {
        for len in 0..=32 {
            let data: Vec<u8> = (0..len).map(|i| (i * 37 + 11) as u8).collect();
            let enc = base64url_encode(&data);
            assert!(!enc.contains('='));
            assert!(!enc.contains('+'));
            assert!(!enc.contains('/'));
            let dec = base64url_decode(&enc).unwrap();
            assert_eq!(dec, data);
        }
    }
}
