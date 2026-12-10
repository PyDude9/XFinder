//! Zero-dependency Proto3 wire codec and exact MIT `.proto` message definitions for Ferret v1.
//!
//! Every field tag and enum value matches `upstream_mit_and_docs/proto/ferret/**/*.proto`.

use std::string::String;
use std::vec::Vec;

// ============================================================================
// Low-level Proto3 Wire Codec
// ============================================================================

pub const WIRE_VARINT: u8 = 0;
pub const WIRE_FIXED64: u8 = 1;
pub const WIRE_BYTES: u8 = 2;
pub const WIRE_FIXED32: u8 = 5;

#[derive(Default, Clone)]
pub struct ProtoWriter {
    buf: Vec<u8>,
}

impl ProtoWriter {
    pub fn new() -> Self {
        Self { buf: Vec::new() }
    }

    pub fn with_capacity(cap: usize) -> Self {
        Self {
            buf: Vec::with_capacity(cap),
        }
    }

    pub fn into_vec(self) -> Vec<u8> {
        self.buf
    }

    #[inline]
    pub fn write_raw_varint(&mut self, mut val: u64) {
        while val >= 0x80 {
            self.buf.push(((val as u8) & 0x7f) | 0x80);
            val >>= 7;
        }
        self.buf.push(val as u8);
    }

    #[inline]
    pub fn write_tag(&mut self, field_number: u32, wire_type: u8) {
        self.write_raw_varint(((field_number as u64) << 3) | (wire_type as u64));
    }

    pub fn write_uint64(&mut self, field: u32, val: u64) {
        if val != 0 {
            self.write_tag(field, WIRE_VARINT);
            self.write_raw_varint(val);
        }
    }

    pub fn write_uint32(&mut self, field: u32, val: u32) {
        if val != 0 {
            self.write_tag(field, WIRE_VARINT);
            self.write_raw_varint(val as u64);
        }
    }

    pub fn write_int64(&mut self, field: u32, val: i64) {
        if val != 0 {
            self.write_tag(field, WIRE_VARINT);
            self.write_raw_varint(val as u64);
        }
    }

    pub fn write_int32(&mut self, field: u32, val: i32) {
        if val != 0 {
            self.write_tag(field, WIRE_VARINT);
            // Negative int32 in proto3 varint is sign-extended to 10-byte u64!
            self.write_raw_varint((val as i64) as u64);
        }
    }

    pub fn write_sint32(&mut self, field: u32, val: i32) {
        if val != 0 {
            let zigzag = ((val << 1) ^ (val >> 31)) as u32;
            self.write_tag(field, WIRE_VARINT);
            self.write_raw_varint(zigzag as u64);
        }
    }

    pub fn write_sint32_always(&mut self, field: u32, val: i32) {
        let zigzag = ((val << 1) ^ (val >> 31)) as u32;
        self.write_tag(field, WIRE_VARINT);
        self.write_raw_varint(zigzag as u64);
    }

    pub fn write_bool(&mut self, field: u32, val: bool) {
        if val {
            self.write_tag(field, WIRE_VARINT);
            self.buf.push(1);
        }
    }

    pub fn write_float(&mut self, field: u32, val: f32) {
        if val.to_bits() != 0 {
            self.write_tag(field, WIRE_FIXED32);
            self.buf.extend_from_slice(&val.to_le_bytes());
        }
    }

    pub fn write_bytes(&mut self, field: u32, val: &[u8]) {
        if !val.is_empty() {
            self.write_tag(field, WIRE_BYTES);
            self.write_raw_varint(val.len() as u64);
            self.buf.extend_from_slice(val);
        }
    }

    pub fn write_message(&mut self, field: u32, encoded_msg: &[u8]) {
        // Always write sub-message tag when Some(...) even if encoded_msg is empty (e.g. GetRingInfo {})
        self.write_tag(field, WIRE_BYTES);
        self.write_raw_varint(encoded_msg.len() as u64);
        self.buf.extend_from_slice(encoded_msg);
    }

    pub fn write_string(&mut self, field: u32, val: &str) {
        self.write_bytes(field, val.as_bytes());
    }

    pub fn write_repeated_string(&mut self, field: u32, items: &[String]) {
        for s in items {
            self.write_tag(field, WIRE_BYTES);
            self.write_raw_varint(s.len() as u64);
            self.buf.extend_from_slice(s.as_bytes());
        }
    }
}

pub struct ProtoReader<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> ProtoReader<'a> {
    pub const fn new(data: &'a [u8]) -> Self {
        Self { data, pos: 0 }
    }

    pub fn is_eof(&self) -> bool {
        self.pos >= self.data.len()
    }

    pub fn read_raw_varint(&mut self) -> Result<u64, &'static str> {
        let mut result: u64 = 0;
        let mut shift = 0;
        while shift < 64 {
            if self.pos >= self.data.len() {
                return Err("truncated varint");
            }
            let b = self.data[self.pos];
            self.pos += 1;
            result |= ((b & 0x7f) as u64) << shift;
            if (b & 0x80) == 0 {
                return Ok(result);
            }
            shift += 7;
        }
        Err("varint overflow (> 10 bytes)")
    }

    pub fn read_tag(&mut self) -> Result<Option<(u32, u8)>, &'static str> {
        if self.is_eof() {
            return Ok(None);
        }
        let raw = self.read_raw_varint()?;
        let field = (raw >> 3) as u32;
        if field == 0 {
            return Err("invalid protobuf field number 0");
        }
        let wire = (raw & 0x07) as u8;
        Ok(Some((field, wire)))
    }

    pub fn read_bytes(&mut self) -> Result<&'a [u8], &'static str> {
        let len = self.read_raw_varint()? as usize;
        let end = self.pos.checked_add(len).ok_or("length overflow")?;
        if end > self.data.len() {
            return Err("truncated length-delimited field");
        }
        let slice = &self.data[self.pos..end];
        self.pos = end;
        Ok(slice)
    }

    pub fn read_string(&mut self) -> Result<String, &'static str> {
        let bytes = self.read_bytes()?;
        core::str::from_utf8(bytes)
            .map(String::from)
            .map_err(|_| "invalid UTF-8 in protobuf string")
    }

    pub fn read_fixed32(&mut self) -> Result<u32, &'static str> {
        let end = self.pos.checked_add(4).ok_or("fixed32 overflow")?;
        if end > self.data.len() {
            return Err("truncated fixed32");
        }
        let v = u32::from_le_bytes([
            self.data[self.pos],
            self.data[self.pos + 1],
            self.data[self.pos + 2],
            self.data[self.pos + 3],
        ]);
        self.pos = end;
        Ok(v)
    }

    pub fn read_sint32(&mut self) -> Result<i32, &'static str> {
        let raw = self.read_raw_varint()? as u32;
        Ok(((raw >> 1) as i32) ^ -((raw & 1) as i32))
    }

    pub fn skip(&mut self, wire_type: u8) -> Result<(), &'static str> {
        match wire_type {
            WIRE_VARINT => {
                let _ = self.read_raw_varint()?;
                Ok(())
            }
            WIRE_FIXED64 => {
                let end = self.pos.checked_add(8).ok_or("fixed64 overflow")?;
                if end > self.data.len() {
                    return Err("truncated fixed64");
                }
                self.pos = end;
                Ok(())
            }
            WIRE_BYTES => {
                let _ = self.read_bytes()?;
                Ok(())
            }
            WIRE_FIXED32 => {
                let _ = self.read_fixed32()?;
                Ok(())
            }
            _ => Err("unsupported protobuf wire type"),
        }
    }
}

// ============================================================================
// ferret.v1 Core Messages (device, discovery, envelope, pairing, session, wake)
// ============================================================================

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
#[repr(u32)]
pub enum Platform {
    #[default]
    Unspecified = 0,
    Android = 1,
    Ios = 2,
    Macos = 3,
    Linux = 4,
    Windows = 5,
    Browser = 6,
    Cli = 7,
}

impl Platform {
    pub const fn from_u32(v: u32) -> Self {
        match v {
            1 => Self::Android,
            2 => Self::Ios,
            3 => Self::Macos,
            4 => Self::Linux,
            5 => Self::Windows,
            6 => Self::Browser,
            7 => Self::Cli,
            _ => Self::Unspecified,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
#[repr(u32)]
pub enum FormFactor {
    #[default]
    Unspecified = 0,
    Phone = 1,
    Tablet = 2,
    Laptop = 3,
    Desktop = 4,
    Server = 5,
}

impl FormFactor {
    pub const fn from_u32(v: u32) -> Self {
        match v {
            1 => Self::Phone,
            2 => Self::Tablet,
            3 => Self::Laptop,
            4 => Self::Desktop,
            5 => Self::Server,
            _ => Self::Unspecified,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct DeviceInfo {
    pub id: String,
    pub name: String,
    pub platform: Platform,
    pub form_factor: FormFactor,
    pub model: String,
    pub app_version: String,
    pub protocol_version: u32,
    pub oldest_protocol_version: u32,
}

impl DeviceInfo {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_string(1, &self.id);
        w.write_string(2, &self.name);
        w.write_uint32(3, self.platform as u32);
        w.write_uint32(4, self.form_factor as u32);
        w.write_string(5, &self.model);
        w.write_string(6, &self.app_version);
        w.write_uint32(7, self.protocol_version);
        w.write_uint32(8, self.oldest_protocol_version);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.id = r.read_string()?,
                (2, WIRE_BYTES) => m.name = r.read_string()?,
                (3, WIRE_VARINT) => m.platform = Platform::from_u32(r.read_raw_varint()? as u32),
                (4, WIRE_VARINT) => m.form_factor = FormFactor::from_u32(r.read_raw_varint()? as u32),
                (5, WIRE_BYTES) => m.model = r.read_string()?,
                (6, WIRE_BYTES) => m.app_version = r.read_string()?,
                (7, WIRE_VARINT) => m.protocol_version = r.read_raw_varint()? as u32,
                (8, WIRE_VARINT) => m.oldest_protocol_version = r.read_raw_varint()? as u32,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct FeatureSupport {
    pub id: String,
    pub version: u32,
    pub flags: Vec<String>,
}

impl FeatureSupport {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_string(1, &self.id);
        w.write_uint32(2, self.version);
        w.write_repeated_string(3, &self.flags);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.id = r.read_string()?,
                (2, WIRE_VARINT) => m.version = r.read_raw_varint()? as u32,
                (3, WIRE_BYTES) => m.flags.push(r.read_string()?),
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct Announce {
    pub protocol_version: u32,
    pub device_id: String,
    pub name: String,
    pub platform: Platform,
    pub form_factor: FormFactor,
    pub port: u32,
    pub reply: bool,
}

impl Announce {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_uint32(1, self.protocol_version);
        w.write_string(2, &self.device_id);
        w.write_string(3, &self.name);
        w.write_uint32(4, self.platform as u32);
        w.write_uint32(5, self.form_factor as u32);
        w.write_uint32(6, self.port);
        w.write_bool(7, self.reply);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_VARINT) => m.protocol_version = r.read_raw_varint()? as u32,
                (2, WIRE_BYTES) => m.device_id = r.read_string()?,
                (3, WIRE_BYTES) => m.name = r.read_string()?,
                (4, WIRE_VARINT) => m.platform = Platform::from_u32(r.read_raw_varint()? as u32),
                (5, WIRE_VARINT) => m.form_factor = FormFactor::from_u32(r.read_raw_varint()? as u32),
                (6, WIRE_VARINT) => m.port = r.read_raw_varint()? as u32,
                (7, WIRE_VARINT) => m.reply = r.read_raw_varint()? != 0,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct EnvelopeError {
    pub code: u32,
    pub message: String,
}

impl EnvelopeError {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_uint32(1, self.code);
        w.write_string(2, &self.message);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_VARINT) => m.code = r.read_raw_varint()? as u32,
                (2, WIRE_BYTES) => m.message = r.read_string()?,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct Envelope {
    pub id: u64,
    pub reply_to: u64,
    pub feature: String,
    pub msg_type: String,
    pub payload: Vec<u8>,
    pub error: Option<EnvelopeError>,
    pub expects_reply: bool,
}

impl Envelope {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::with_capacity(32 + self.payload.len());
        w.write_uint64(1, self.id);
        w.write_uint64(2, self.reply_to);
        w.write_string(3, &self.feature);
        w.write_string(4, &self.msg_type);
        w.write_bytes(5, &self.payload);
        if let Some(err) = &self.error {
            w.write_message(6, &err.encode());
        }
        w.write_bool(7, self.expects_reply);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_VARINT) => m.id = r.read_raw_varint()?,
                (2, WIRE_VARINT) => m.reply_to = r.read_raw_varint()?,
                (3, WIRE_BYTES) => m.feature = r.read_string()?,
                (4, WIRE_BYTES) => m.msg_type = r.read_string()?,
                (5, WIRE_BYTES) => m.payload = r.read_bytes()?.to_vec(),
                (6, WIRE_BYTES) => m.error = Some(EnvelopeError::decode(r.read_bytes()?)?),
                (7, WIRE_VARINT) => m.expects_reply = r.read_raw_varint()? != 0,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct PairingOffer {
    pub protocol_version: u32,
    pub device_id: String,
    pub name: String,
    pub platform: Platform,
    pub hosts: Vec<String>,
    pub port: u32,
    pub static_public_key: Vec<u8>,
    pub secret: Vec<u8>,
    pub expires_at_ms: u64,
    pub oldest_protocol_version: u32,
}

impl PairingOffer {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_uint32(1, self.protocol_version);
        w.write_string(2, &self.device_id);
        w.write_string(3, &self.name);
        w.write_uint32(4, self.platform as u32);
        w.write_repeated_string(5, &self.hosts);
        w.write_uint32(6, self.port);
        w.write_bytes(7, &self.static_public_key);
        w.write_bytes(8, &self.secret);
        w.write_uint64(9, self.expires_at_ms);
        w.write_uint32(10, self.oldest_protocol_version);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_VARINT) => m.protocol_version = r.read_raw_varint()? as u32,
                (2, WIRE_BYTES) => m.device_id = r.read_string()?,
                (3, WIRE_BYTES) => m.name = r.read_string()?,
                (4, WIRE_VARINT) => m.platform = Platform::from_u32(r.read_raw_varint()? as u32),
                (5, WIRE_BYTES) => m.hosts.push(r.read_string()?),
                (6, WIRE_VARINT) => m.port = r.read_raw_varint()? as u32,
                (7, WIRE_BYTES) => m.static_public_key = r.read_bytes()?.to_vec(),
                (8, WIRE_BYTES) => m.secret = r.read_bytes()?.to_vec(),
                (9, WIRE_VARINT) => m.expires_at_ms = r.read_raw_varint()?,
                (10, WIRE_VARINT) => m.oldest_protocol_version = r.read_raw_varint()? as u32,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }

    pub fn to_pair_uri(&self) -> String {
        format!(
            "ferret://pair?o={}",
            crate::crypto::base64url_encode(&self.encode())
        )
    }

    pub fn from_pair_uri(uri: &str) -> Result<Self, &'static str> {
        let trimmed = uri.trim();
        let raw_o = if let Some(rest) = trimmed.strip_prefix("ferret://pair?o=") {
            rest.split('&').next().unwrap_or(rest)
        } else if !trimmed.contains("://") {
            trimmed
        } else {
            return Err("not a ferret://pair?o= URI");
        };
        let bytes = crate::crypto::base64url_decode(raw_o)?;
        Self::decode(&bytes)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct PairingRequest {
    pub device: Option<DeviceInfo>,
    pub proof: Vec<u8>,
    pub commitment: Vec<u8>,
    pub also_devices: Vec<String>,
}

impl PairingRequest {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        if let Some(d) = &self.device {
            w.write_message(1, &d.encode());
        }
        w.write_bytes(2, &self.proof);
        w.write_bytes(3, &self.commitment);
        w.write_repeated_string(4, &self.also_devices);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.device = Some(DeviceInfo::decode(r.read_bytes()?)?),
                (2, WIRE_BYTES) => m.proof = r.read_bytes()?.to_vec(),
                (3, WIRE_BYTES) => m.commitment = r.read_bytes()?.to_vec(),
                (4, WIRE_BYTES) => m.also_devices.push(r.read_string()?),
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct PairingChallenge {
    pub nonce: Vec<u8>,
}

impl PairingChallenge {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_bytes(1, &self.nonce);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.nonce = r.read_bytes()?.to_vec(),
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct PairingReveal {
    pub nonce: Vec<u8>,
}

impl PairingReveal {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_bytes(1, &self.nonce);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.nonce = r.read_bytes()?.to_vec(),
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct PairingConfirm {
    pub accepted: bool,
}

impl PairingConfirm {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_bool(1, self.accepted);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_VARINT) => m.accepted = r.read_raw_varint()? != 0,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct PairingResponse {
    pub result: u32, // 1=ACCEPTED, 2=REJECTED, 3=EXPIRED, 4=BAD_PROOF, 5=TIMED_OUT
    pub device: Option<DeviceInfo>,
    pub proof: Vec<u8>,
}

impl PairingResponse {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_uint32(1, self.result);
        if let Some(d) = &self.device {
            w.write_message(2, &d.encode());
        }
        w.write_bytes(3, &self.proof);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_VARINT) => m.result = r.read_raw_varint()? as u32,
                (2, WIRE_BYTES) => m.device = Some(DeviceInfo::decode(r.read_bytes()?)?),
                (3, WIRE_BYTES) => m.proof = r.read_bytes()?.to_vec(),
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct IntroducedDevice {
    pub id: String,
    pub name: String,
    pub platform: Platform,
    pub form_factor: FormFactor,
    pub static_public_key: Vec<u8>,
    pub host: String,
    pub port: u32,
    pub paired_at_ms: u64,
}

impl IntroducedDevice {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_string(1, &self.id);
        w.write_string(2, &self.name);
        w.write_uint32(3, self.platform as u32);
        w.write_uint32(4, self.form_factor as u32);
        w.write_bytes(5, &self.static_public_key);
        w.write_string(6, &self.host);
        w.write_uint32(7, self.port);
        w.write_uint64(8, self.paired_at_ms);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.id = r.read_string()?,
                (2, WIRE_BYTES) => m.name = r.read_string()?,
                (3, WIRE_VARINT) => m.platform = Platform::from_u32(r.read_raw_varint()? as u32),
                (4, WIRE_VARINT) => m.form_factor = FormFactor::from_u32(r.read_raw_varint()? as u32),
                (5, WIRE_BYTES) => m.static_public_key = r.read_bytes()?.to_vec(),
                (6, WIRE_BYTES) => m.host = r.read_string()?,
                (7, WIRE_VARINT) => m.port = r.read_raw_varint()? as u32,
                (8, WIRE_VARINT) => m.paired_at_ms = r.read_raw_varint()?,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct ForgottenDevice {
    pub id: String,
    pub forgotten_at_ms: u64,
}

impl ForgottenDevice {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_string(1, &self.id);
        w.write_uint64(2, self.forgotten_at_ms);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.id = r.read_string()?,
                (2, WIRE_VARINT) => m.forgotten_at_ms = r.read_raw_varint()?,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct Introduce {
    pub devices: Vec<IntroducedDevice>,
    pub forgotten: Vec<ForgottenDevice>,
}

impl Introduce {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        for d in &self.devices {
            w.write_message(1, &d.encode());
        }
        for f in &self.forgotten {
            w.write_message(2, &f.encode());
        }
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.devices.push(IntroducedDevice::decode(r.read_bytes()?)?),
                (2, WIRE_BYTES) => m.forgotten.push(ForgottenDevice::decode(r.read_bytes()?)?),
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct Hello {
    pub device: Option<DeviceInfo>,
    pub features: Vec<FeatureSupport>,
    pub listen_port: u32,
    pub vpn_addresses: Vec<String>,
    pub wants_vpn_addresses: bool,
}

impl Hello {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        if let Some(d) = &self.device {
            w.write_message(1, &d.encode());
        }
        for fs in &self.features {
            w.write_message(2, &fs.encode());
        }
        w.write_uint32(3, self.listen_port);
        w.write_repeated_string(4, &self.vpn_addresses);
        w.write_bool(5, self.wants_vpn_addresses);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.device = Some(DeviceInfo::decode(r.read_bytes()?)?),
                (2, WIRE_BYTES) => m.features.push(FeatureSupport::decode(r.read_bytes()?)?),
                (3, WIRE_VARINT) => m.listen_port = r.read_raw_varint()? as u32,
                (4, WIRE_BYTES) => m.vpn_addresses.push(r.read_string()?),
                (5, WIRE_VARINT) => m.wants_vpn_addresses = r.read_raw_varint()? != 0,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct Ping {
    pub sent_at_ms: u64,
}

impl Ping {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_uint64(1, self.sent_at_ms);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_VARINT) => m.sent_at_ms = r.read_raw_varint()?,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct Pong {
    pub ping_sent_at_ms: u64,
}

impl Pong {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_uint64(1, self.ping_sent_at_ms);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_VARINT) => m.ping_sent_at_ms = r.read_raw_varint()?,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct Presence {
    pub user_active: bool,
    pub screen_on: bool,
    pub battery_percent: i32,
    pub charging: bool,
    pub away: bool,
}

impl Presence {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_bool(1, self.user_active);
        w.write_bool(2, self.screen_on);
        w.write_int32(3, self.battery_percent);
        w.write_bool(4, self.charging);
        w.write_bool(5, self.away);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_VARINT) => m.user_active = r.read_raw_varint()? != 0,
                (2, WIRE_VARINT) => m.screen_on = r.read_raw_varint()? != 0,
                (3, WIRE_VARINT) => m.battery_percent = r.read_raw_varint()? as i32,
                (4, WIRE_VARINT) => m.charging = r.read_raw_varint()? != 0,
                (5, WIRE_VARINT) => m.away = r.read_raw_varint()? != 0,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct Goodbye {
    pub reason: u32, // 1=SHUTDOWN, 2=UNPAIRED, 3=DUPLICATE
}

impl Goodbye {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_uint32(1, self.reason);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_VARINT) => m.reason = r.read_raw_varint()? as u32,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

// ============================================================================
// Feature Payloads: Clipboard, Drop, Find, Wake, Handoff, Media, Notifications, Calls, Actions
// ============================================================================

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct ClipItem {
    pub id: String,
    pub kind: u32, // 1=TEXT, 2=IMAGE, 3=URL
    pub text: String,
    pub image: Vec<u8>,
    pub image_mime: String,
    pub created_at_ms: i64,
    pub source_device_id: String,
    pub sensitive: bool,
    pub content_hash: Vec<u8>,
}

impl ClipItem {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_string(1, &self.id);
        w.write_uint32(2, self.kind);
        w.write_string(3, &self.text);
        w.write_bytes(4, &self.image);
        w.write_string(5, &self.image_mime);
        w.write_int64(6, self.created_at_ms);
        w.write_string(7, &self.source_device_id);
        w.write_bool(8, self.sensitive);
        w.write_bytes(9, &self.content_hash);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.id = r.read_string()?,
                (2, WIRE_VARINT) => m.kind = r.read_raw_varint()? as u32,
                (3, WIRE_BYTES) => m.text = r.read_string()?,
                (4, WIRE_BYTES) => m.image = r.read_bytes()?.to_vec(),
                (5, WIRE_BYTES) => m.image_mime = r.read_string()?,
                (6, WIRE_VARINT) => m.created_at_ms = r.read_raw_varint()? as i64,
                (7, WIRE_BYTES) => m.source_device_id = r.read_string()?,
                (8, WIRE_VARINT) => m.sensitive = r.read_raw_varint()? != 0,
                (9, WIRE_BYTES) => m.content_hash = r.read_bytes()?.to_vec(),
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct ClipPush {
    pub item: Option<ClipItem>,
    pub expires_in_ms: i64,
}

impl ClipPush {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        if let Some(item) = &self.item {
            w.write_message(1, &item.encode());
        }
        w.write_int64(2, self.expires_in_ms);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.item = Some(ClipItem::decode(r.read_bytes()?)?),
                (2, WIRE_VARINT) => m.expires_in_ms = r.read_raw_varint()? as i64,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct DropFileInfo {
    pub name: String,
    pub size: u64,
    pub mime: String,
    pub sha256: Vec<u8>,
    pub folder: String,
    pub modified_ms: i64,
}

impl DropFileInfo {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_string(1, &self.name);
        w.write_uint64(2, self.size);
        w.write_string(3, &self.mime);
        w.write_bytes(4, &self.sha256);
        w.write_string(5, &self.folder);
        w.write_int64(6, self.modified_ms);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.name = r.read_string()?,
                (2, WIRE_VARINT) => m.size = r.read_raw_varint()?,
                (3, WIRE_BYTES) => m.mime = r.read_string()?,
                (4, WIRE_BYTES) => m.sha256 = r.read_bytes()?.to_vec(),
                (5, WIRE_BYTES) => m.folder = r.read_string()?,
                (6, WIRE_VARINT) => m.modified_ms = r.read_raw_varint()? as i64,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct TransferOffer {
    pub transfer_id: String,
    pub files: Vec<DropFileInfo>,
    pub text: String,
    pub chunk_size: u32,
}

impl TransferOffer {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_string(1, &self.transfer_id);
        for f in &self.files {
            w.write_message(2, &f.encode());
        }
        w.write_string(3, &self.text);
        w.write_uint32(4, self.chunk_size);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.transfer_id = r.read_string()?,
                (2, WIRE_BYTES) => m.files.push(DropFileInfo::decode(r.read_bytes()?)?),
                (3, WIRE_BYTES) => m.text = r.read_string()?,
                (4, WIRE_VARINT) => m.chunk_size = r.read_raw_varint()? as u32,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct TransferAnswer {
    pub transfer_id: String,
    pub accepted: bool,
    pub reason: u32,
    pub file_index: u32,
    pub offset: u64,
}

impl TransferAnswer {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_string(1, &self.transfer_id);
        w.write_bool(2, self.accepted);
        w.write_uint32(3, self.reason);
        w.write_uint32(4, self.file_index);
        w.write_uint64(5, self.offset);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.transfer_id = r.read_string()?,
                (2, WIRE_VARINT) => m.accepted = r.read_raw_varint()? != 0,
                (3, WIRE_VARINT) => m.reason = r.read_raw_varint()? as u32,
                (4, WIRE_VARINT) => m.file_index = r.read_raw_varint()? as u32,
                (5, WIRE_VARINT) => m.offset = r.read_raw_varint()?,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct DropChunk {
    pub transfer_id: String,
    pub file_index: u32,
    pub offset: u64,
    pub data: Vec<u8>,
}

impl DropChunk {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::with_capacity(32 + self.data.len());
        w.write_string(1, &self.transfer_id);
        w.write_uint32(2, self.file_index);
        w.write_uint64(3, self.offset);
        w.write_bytes(4, &self.data);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.transfer_id = r.read_string()?,
                (2, WIRE_VARINT) => m.file_index = r.read_raw_varint()? as u32,
                (3, WIRE_VARINT) => m.offset = r.read_raw_varint()?,
                (4, WIRE_BYTES) => m.data = r.read_bytes()?.to_vec(),
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct ChunkReceived {
    pub transfer_id: String,
    pub file_index: u32,
    pub offset: u64,
}

impl ChunkReceived {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_string(1, &self.transfer_id);
        w.write_uint32(2, self.file_index);
        w.write_uint64(3, self.offset);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.transfer_id = r.read_string()?,
                (2, WIRE_VARINT) => m.file_index = r.read_raw_varint()? as u32,
                (3, WIRE_VARINT) => m.offset = r.read_raw_varint()?,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct FileComplete {
    pub transfer_id: String,
    pub file_index: u32,
    pub sha256: Vec<u8>,
}

impl FileComplete {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_string(1, &self.transfer_id);
        w.write_uint32(2, self.file_index);
        w.write_bytes(3, &self.sha256);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.transfer_id = r.read_string()?,
                (2, WIRE_VARINT) => m.file_index = r.read_raw_varint()? as u32,
                (3, WIRE_BYTES) => m.sha256 = r.read_bytes()?.to_vec(),
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct FileVerified {
    pub transfer_id: String,
    pub file_index: u32,
    pub ok: bool,
    pub reason: u32,
}

impl FileVerified {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_string(1, &self.transfer_id);
        w.write_uint32(2, self.file_index);
        w.write_bool(3, self.ok);
        w.write_uint32(4, self.reason);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.transfer_id = r.read_string()?,
                (2, WIRE_VARINT) => m.file_index = r.read_raw_varint()? as u32,
                (3, WIRE_VARINT) => m.ok = r.read_raw_varint()? != 0,
                (4, WIRE_VARINT) => m.reason = r.read_raw_varint()? as u32,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct TransferComplete {
    pub transfer_id: String,
}

impl TransferComplete {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_string(1, &self.transfer_id);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.transfer_id = r.read_string()?,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct RingRequest {
    pub duration_seconds: u32,
    pub override_silent: bool,
}

impl RingRequest {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_uint32(1, self.duration_seconds);
        w.write_bool(2, self.override_silent);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_VARINT) => m.duration_seconds = r.read_raw_varint()? as u32,
                (2, WIRE_VARINT) => m.override_silent = r.read_raw_varint()? != 0,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct RingStatus {
    pub state: u32,  // 1=RINGING, 2=STOPPED
    pub reason: u32, // 1=FOUND, 2=TIMEOUT, 3=STOPPED_REMOTELY, 4=FAILED
    pub remaining_ms: u32,
    pub muted: bool,
}

impl RingStatus {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_uint32(1, self.state);
        w.write_uint32(2, self.reason);
        w.write_uint32(3, self.remaining_ms);
        w.write_bool(4, self.muted);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_VARINT) => m.state = r.read_raw_varint()? as u32,
                (2, WIRE_VARINT) => m.reason = r.read_raw_varint()? as u32,
                (3, WIRE_VARINT) => m.remaining_ms = r.read_raw_varint()? as u32,
                (4, WIRE_VARINT) => m.muted = r.read_raw_varint()? != 0,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct HandoffActivity {
    pub id: String,
    pub kind: u32, // 1=WEB, 2=APP, 3=GEO, 4=TEXT
    pub title: String,
    pub uri: String,
    pub fallback_web_uri: String,
    pub text: String,
    pub created_at_ms: u64,
    pub expires_at_ms: u64,
    pub source_device_id: String,
    pub source_app_name: String,
}

impl HandoffActivity {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_string(1, &self.id);
        w.write_uint32(2, self.kind);
        w.write_string(3, &self.title);
        w.write_string(4, &self.uri);
        w.write_string(7, &self.fallback_web_uri);
        w.write_string(8, &self.text);
        w.write_uint64(11, self.created_at_ms);
        w.write_uint64(12, self.expires_at_ms);
        w.write_string(13, &self.source_device_id);
        w.write_string(14, &self.source_app_name);
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.id = r.read_string()?,
                (2, WIRE_VARINT) => m.kind = r.read_raw_varint()? as u32,
                (3, WIRE_BYTES) => m.title = r.read_string()?,
                (4, WIRE_BYTES) => m.uri = r.read_string()?,
                (7, WIRE_BYTES) => m.fallback_web_uri = r.read_string()?,
                (8, WIRE_BYTES) => m.text = r.read_string()?,
                (11, WIRE_VARINT) => m.created_at_ms = r.read_raw_varint()?,
                (12, WIRE_VARINT) => m.expires_at_ms = r.read_raw_varint()?,
                (13, WIRE_BYTES) => m.source_device_id = r.read_string()?,
                (14, WIRE_BYTES) => m.source_app_name = r.read_string()?,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }

    pub fn encode_continue_request(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_message(1, &self.encode());
        w.into_vec()
    }

    pub fn decode_wrapped(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        while let Some((f, wt)) = r.read_tag()? {
            if f == 1 && wt == WIRE_BYTES {
                return Self::decode(r.read_bytes()?);
            }
            r.skip(wt)?;
        }
        Err("missing inner Activity in PublishActivity/ContinueActivity")
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct NotificationItem {
    pub key: String,
    pub app_package: String,
    pub app_name: String,
    pub title: String,
    pub text: String,
    pub posted_at_ms: i64,
    pub is_conversation: bool,
    pub text_hidden: bool,
}

impl NotificationItem {
    pub fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut m = Self::default();
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => m.key = r.read_string()?,
                (2, WIRE_BYTES) => m.app_package = r.read_string()?,
                (3, WIRE_BYTES) => m.app_name = r.read_string()?,
                (4, WIRE_BYTES) => m.title = r.read_string()?,
                (5, WIRE_BYTES) => m.text = r.read_string()?,
                (6, WIRE_VARINT) => m.posted_at_ms = r.read_raw_varint()? as i64,
                (8, WIRE_VARINT) => m.is_conversation = r.read_raw_varint()? != 0,
                (10, WIRE_VARINT) => m.text_hidden = r.read_raw_varint()? != 0,
                _ => r.skip(wt)?,
            }
        }
        Ok(m)
    }

    pub fn decode_posted(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut r = ProtoReader::new(bytes);
        while let Some((f, wt)) = r.read_tag()? {
            if f == 1 && wt == WIRE_BYTES {
                return Self::decode(r.read_bytes()?);
            }
            r.skip(wt)?;
        }
        Err("missing NotificationItem in NotificationPosted")
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct CallInfo {
    pub id: String,
    pub number: String,
    pub contact_name: String,
    pub direction: u32, // 1=INCOMING, 2=OUTGOING
    pub state: u32,     // 1=RINGING, 2=DIALING, 3=ACTIVE, 4=HELD, 5=ENDED
    pub started_at_ms: i64,
    pub connected_at_ms: i64,
    pub outcome: u32,
}

impl CallInfo {
    pub fn decode_update(bytes: &[u8]) -> Result<(Self, i64), &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut call = Self::default();
        let mut sent_at_ms: i64 = 0;
        while let Some((f, wt)) = r.read_tag()? {
            match (f, wt) {
                (1, WIRE_BYTES) => {
                    let mut cr = ProtoReader::new(r.read_bytes()?);
                    while let Some((cf, cwt)) = cr.read_tag()? {
                        match (cf, cwt) {
                            (1, WIRE_BYTES) => call.id = cr.read_string()?,
                            (2, WIRE_BYTES) => call.number = cr.read_string()?,
                            (3, WIRE_BYTES) => call.contact_name = cr.read_string()?,
                            (5, WIRE_VARINT) => call.direction = cr.read_raw_varint()? as u32,
                            (6, WIRE_VARINT) => call.state = cr.read_raw_varint()? as u32,
                            (7, WIRE_VARINT) => call.started_at_ms = cr.read_raw_varint()? as i64,
                            (8, WIRE_VARINT) => call.connected_at_ms = cr.read_raw_varint()? as i64,
                            (9, WIRE_VARINT) => call.outcome = cr.read_raw_varint()? as u32,
                            _ => cr.skip(cwt)?,
                        }
                    }
                }
                (2, WIRE_VARINT) => sent_at_ms = r.read_raw_varint()? as i64,
                _ => r.skip(wt)?,
            }
        }
        Ok((call, sent_at_ms))
    }

    pub fn encode_command(action: u32, call_id: &str, number: &str) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_uint32(1, action);
        w.write_string(2, call_id);
        w.write_string(3, number);
        w.into_vec()
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct ComputerAction {
    pub id: String,
    pub kind: u32, // 1=SLEEP, 2=RESTART, 3=SHUT_DOWN, 4=MUTE, 5=VOL_UP, 6=VOL_DOWN, 7=CUSTOM, 8=LOCK
    pub title: String,
    pub confirm: bool,
}

impl ComputerAction {
    pub fn encode_list(actions: &[Self]) -> Vec<u8> {
        let mut outer = ProtoWriter::new();
        for a in actions {
            let mut w = ProtoWriter::new();
            w.write_string(1, &a.id);
            w.write_uint32(2, a.kind);
            w.write_string(3, &a.title);
            w.write_bool(4, a.confirm);
            outer.write_message(1, &w.into_vec());
        }
        outer.into_vec()
    }

    pub fn decode_run_action(bytes: &[u8]) -> Result<String, &'static str> {
        let mut r = ProtoReader::new(bytes);
        let mut id = String::new();
        while let Some((f, wt)) = r.read_tag()? {
            if f == 1 && wt == WIRE_BYTES {
                id = r.read_string()?;
            } else {
                r.skip(wt)?;
            }
        }
        Ok(id)
    }

    pub fn encode_run_reply(result: u32, exit_code: Option<i32>) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_uint32(1, result);
        if let Some(code) = exit_code {
            w.write_sint32_always(2, code);
        }
        w.into_vec()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn proto_roundtrip_envelope_hello_and_pairing_offer() {
        let offer = PairingOffer {
            protocol_version: 1,
            device_id: String::from("aleqetvlb6nkhnge"),
            name: String::from("MacBook Pro"),
            platform: Platform::Macos,
            hosts: vec![String::from("192.168.1.20"), String::from("100.90.1.5")],
            port: 47640,
            static_public_key: vec![0x22; 32],
            secret: vec![0xab; 16],
            expires_at_ms: 1_796_200_000_000,
            oldest_protocol_version: 1,
        };
        let uri = offer.to_pair_uri();
        assert!(uri.starts_with("ferret://pair?o="));
        let parsed = PairingOffer::from_pair_uri(&uri).unwrap();
        assert_eq!(parsed, offer);

        let hello = Hello {
            device: Some(DeviceInfo {
                id: String::from("aleqetvlb6nkhnge"),
                name: String::from("MacBook Pro"),
                platform: Platform::Macos,
                form_factor: FormFactor::Laptop,
                model: String::from("Mac15,6"),
                app_version: String::from("1.4.0"),
                protocol_version: 1,
                oldest_protocol_version: 1,
            }),
            features: vec![FeatureSupport {
                id: String::from("drop"),
                version: 1,
                flags: vec![
                    String::from("send"),
                    String::from("receive"),
                    String::from("folders"),
                ],
            }],
            listen_port: 47640,
            vpn_addresses: vec![],
            wants_vpn_addresses: false,
        };
        let env = Envelope {
            id: 42,
            reply_to: 0,
            feature: String::from("session"),
            msg_type: String::from("ferret.v1.Hello"),
            payload: hello.encode(),
            error: None,
            expects_reply: false,
        };
        let decoded_env = Envelope::decode(&env.encode()).unwrap();
        assert_eq!(decoded_env, env);
        let decoded_hello = Hello::decode(&decoded_env.payload).unwrap();
        assert_eq!(decoded_hello, hello);
    }

    #[test]
    fn proto_negative_int32_presence_battery_unknown() {
        let p = Presence {
            user_active: true,
            screen_on: true,
            battery_percent: -1,
            charging: false,
            away: false,
        };
        let dec = Presence::decode(&p.encode()).unwrap();
        assert_eq!(dec.battery_percent, -1);
        assert!(dec.user_active);
    }
}
