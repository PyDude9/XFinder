use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::io::{BufWriter, Write};
use std::path::PathBuf;

/// Minimal, strict RFC 8259 JSON parser (zero external crate dependencies, offline-safe, < 50ms build)
/// tailored to compile `XFinder/Resources/L10n.strings.json` into `.rodata` (`__TEXT,__const`) sorted tables.
struct JsonParser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

#[derive(Debug)]
enum JsonVal {
    Null,
    Bool(bool),
    Number,
    Str(String),
    Array,
    Object(Vec<(String, JsonVal)>),
}

impl<'a> JsonParser<'a> {
    fn new(src: &'a str) -> Self {
        Self {
            bytes: src.as_bytes(),
            pos: 0,
        }
    }

    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len() {
            match self.bytes[self.pos] {
                b' ' | b'\t' | b'\r' | b'\n' => self.pos += 1,
                _ => break,
            }
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn next_byte(&mut self) -> u8 {
        let b = self.bytes[self.pos];
        self.pos += 1;
        b
    }

    fn expect(&mut self, expected: u8) {
        self.skip_ws();
        let actual = self.next_byte();
        assert_eq!(
            actual, expected,
            "JSON syntax error at byte {}: expected '{}', got '{}'",
            self.pos, expected as char, actual as char
        );
    }

    fn parse_hex4(&mut self) -> u16 {
        assert!(self.pos + 4 <= self.bytes.len(), "Truncated \\u escape");
        let slice = std::str::from_utf8(&self.bytes[self.pos..self.pos + 4]).expect("ASCII hex");
        self.pos += 4;
        u16::from_str_radix(slice, 16).expect("Invalid \\u hex")
    }

    fn parse_string(&mut self) -> String {
        self.expect(b'"');
        let mut out = Vec::<u8>::with_capacity(64);
        while self.pos < self.bytes.len() {
            let b = self.next_byte();
            match b {
                b'"' => return String::from_utf8(out).expect("Valid UTF-8 JSON string"),
                b'\\' => {
                    let esc = self.next_byte();
                    match esc {
                        b'"' => out.push(b'"'),
                        b'\\' => out.push(b'\\'),
                        b'/' => out.push(b'/'),
                        b'b' => out.push(0x08),
                        b'f' => out.push(0x0C),
                        b'n' => out.push(b'\n'),
                        b'r' => out.push(b'\r'),
                        b't' => out.push(b'\t'),
                        b'u' => {
                            let u1 = self.parse_hex4();
                            let code = if (0xD800..=0xDBFF).contains(&u1) {
                                assert_eq!(self.next_byte(), b'\\');
                                assert_eq!(self.next_byte(), b'u');
                                let u2 = self.parse_hex4();
                                assert!((0xDC00..=0xDFFF).contains(&u2), "Invalid low surrogate");
                                0x10000 + (((u1 as u32 - 0xD800) << 10) | (u2 as u32 - 0xDC00))
                            } else {
                                u1 as u32
                            };
                            let ch = char::from_u32(code).expect("Valid Unicode scalar");
                            let mut buf = [0u8; 4];
                            out.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
                        }
                        other => panic!("Invalid escape \\{}", other as char),
                    }
                }
                plain => out.push(plain),
            }
        }
        panic!("Unterminated JSON string");
    }

    fn parse_value(&mut self) -> JsonVal {
        self.skip_ws();
        match self.peek().expect("Unexpected EOF") {
            b'"' => JsonVal::Str(self.parse_string()),
            b'{' => {
                self.next_byte();
                let mut pairs = Vec::new();
                self.skip_ws();
                if self.peek() == Some(b'}') {
                    self.next_byte();
                    return JsonVal::Object(pairs);
                }
                loop {
                    let key = self.parse_string();
                    self.expect(b':');
                    let val = self.parse_value();
                    pairs.push((key, val));
                    self.skip_ws();
                    match self.next_byte() {
                        b',' => continue,
                        b'}' => break,
                        other => panic!("Expected ',' or '}}', got '{}'", other as char),
                    }
                }
                JsonVal::Object(pairs)
            }
            b'[' => {
                self.next_byte();
                self.skip_ws();
                if self.peek() == Some(b']') {
                    self.next_byte();
                    return JsonVal::Array;
                }
                loop {
                    let _ = self.parse_value();
                    self.skip_ws();
                    match self.next_byte() {
                        b',' => continue,
                        b']' => break,
                        other => panic!("Expected ',' or ']', got '{}'", other as char),
                    }
                }
                JsonVal::Array
            }
            b't' => {
                assert_eq!(&self.bytes[self.pos..self.pos + 4], b"true");
                self.pos += 4;
                JsonVal::Bool(true)
            }
            b'f' => {
                assert_eq!(&self.bytes[self.pos..self.pos + 5], b"false");
                self.pos += 5;
                JsonVal::Bool(false)
            }
            b'n' => {
                assert_eq!(&self.bytes[self.pos..self.pos + 4], b"null");
                self.pos += 4;
                JsonVal::Null
            }
            b'-' | b'0'..=b'9' => {
                while let Some(c) = self.peek() {
                    if matches!(c, b'-' | b'+' | b'.' | b'e' | b'E' | b'0'..=b'9') {
                        self.pos += 1;
                    } else {
                        break;
                    }
                }
                JsonVal::Number
            }
            other => panic!("Unexpected byte '{}' at {}", other as char, self.pos),
        }
    }
}

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let json_path = manifest_dir.join("../../../XFinder/Resources/L10n.strings.json");
    println!("cargo:rerun-if-changed={}", json_path.display());

    let raw = fs::read_to_string(&json_path)
        .unwrap_or_else(|e| panic!("Failed to read {}: {e}", json_path.display()));

    let mut parser = JsonParser::new(&raw);
    let root = parser.parse_value();
    let JsonVal::Object(root_fields) = root else {
        panic!("Root of L10n.strings.json must be an object");
    };

    let entries_val = root_fields
        .into_iter()
        .find(|(k, _)| k == "entries")
        .map(|(_, v)| v)
        .expect("Missing 'entries' key in L10n.strings.json");

    let JsonVal::Object(entries) = entries_val else {
        panic!("'entries' must be an object");
    };

    // BTreeMap<Vec<u8>, String> guarantees exact byte-lexicographical order matching
    // `binary_search_by_key(&vi_bytes, |&(k, _)| k.as_bytes())`.
    let mut fragments: BTreeMap<Vec<u8>, (String, String)> = BTreeMap::new();
    let mut sentences: BTreeMap<Vec<u8>, (String, String)> = BTreeMap::new();

    for (vi, entry_val) in entries {
        let JsonVal::Object(fields) = entry_val else { continue };
        let mut en = String::new();
        let mut scope = String::new();
        let mut swap = false;

        for (fk, fv) in fields {
            match (fk.as_str(), fv) {
                ("en", JsonVal::Str(s)) => en = s,
                ("scope", JsonVal::Str(s)) => scope = s,
                ("swap", JsonVal::Bool(b)) => swap = b,
                _ => {}
            }
        }

        let resolved_val = if swap {
            Some(String::new())
        } else if !en.is_empty() {
            Some(en)
        } else {
            None
        };

        if let Some(val) = resolved_val {
            let key_bytes = vi.as_bytes().to_vec();
            match scope.as_str() {
                "fragment" => {
                    fragments.insert(key_bytes, (vi, val));
                }
                "sentence" => {
                    sentences.insert(key_bytes, (vi, val));
                }
                _ => {}
            }
        }
    }

    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    let dest = out_dir.join("l10n_table.rs");
    let mut out = BufWriter::new(fs::File::create(&dest).unwrap());

    writeln!(out, "// Auto-generated from L10n.strings.json — resides in read-only __TEXT,__const.").unwrap();
    writeln!(out, "pub static FRAGMENTS: &[(&str, &str)] = &[").unwrap();
    for (_, (vi, en)) in &fragments {
        writeln!(out, "    ({vi:?}, {en:?}),").unwrap();
    }
    writeln!(out, "];").unwrap();

    writeln!(out, "pub static SENTENCES: &[(&str, &str)] = &[").unwrap();
    for (_, (vi, en)) in &sentences {
        writeln!(out, "    ({vi:?}, {en:?}),").unwrap();
    }
    writeln!(out, "];").unwrap();
}
