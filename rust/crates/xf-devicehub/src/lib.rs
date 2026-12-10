#![forbid(unsafe_code)]
//! `xf-devicehub` — Clean-room, zero-dependency Rust engine for Ferret v1 device connectivity.
//!
//! Owns all wire cryptography (`Noise_XX_25519_ChaChaPoly_SHA256`, `X25519`, `SHA-256`, `HMAC`),
//! Proto3 message codecs (`ferret.v1.*`, `clipboard`, `drop`, `find`, `wake`, `handoff`, `media`,
//! `notifications`, `calls`, `actions`), security sanitizers, rate-limiters, and standout utilities.

pub mod crypto;
pub mod features;
pub mod noise;
pub mod proto;
