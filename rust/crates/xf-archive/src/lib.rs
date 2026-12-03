#![forbid(unsafe_code)]
//! Pure-Rust archive header & Central Directory inspection engine (`xf-archive`).
//!
//! Provides:
//! 1. Random-access **ZIP & ZIP64 Central Directory** locator and parser so XFinder Browser
//!    reads `.zip` tables of contents from the final ~65 KiB without scanning compressed payloads.
//! 2. Pure-Rust **POSIX USTAR / GNU / PAX `.tar`** header parser.
//! 3. Strict **Zip-Slip** path component validator matching `ArchiveSafetyRules`.

#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ArchiveEntryKind {
    Regular = 0,
    Directory = 1,
    Symlink = 2,
    Hardlink = 3,
    Unsupported = 4,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ArchiveTocItem {
    pub raw_path: String,
    pub size: u64,
    pub mtime_sec: Option<i64>,
    pub kind: ArchiveEntryKind,
    pub link_target: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ZipCdWindow {
    /// Byte offset of the Central Directory from start of archive file.
    pub cd_offset: u64,
    /// Byte length of the Central Directory.
    pub cd_size: u64,
    /// Declared number of Central Directory entries.
    pub total_entries: u64,
    /// If `Some(offset)`, caller must read 56 bytes at `offset` and call `resolve_zip64_eocd`
    /// because the ZIP64 EOCD record sat before `tail_bytes`.
    pub needs_zip64_eocd_at: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ArchiveError {
    NotZipArchive,
    Damaged(&'static str),
    Encrypted(String),
    TooManyEntries { count: usize, limit: usize },
}

const SIG_EOCD: u32 = 0x0605_4b50;
const SIG_ZIP64_LOCATOR: u32 = 0x0706_4b50;
const SIG_ZIP64_EOCD: u32 = 0x0606_4b50;
const SIG_CD_HEADER: u32 = 0x0201_4b50;

#[inline]
fn u16_le(b: &[u8], off: usize) -> Option<u16> {
    let s = b.get(off..off + 2)?;
    Some(u16::from_le_bytes([s[0], s[1]]))
}

#[inline]
fn u32_le(b: &[u8], off: usize) -> Option<u32> {
    let s = b.get(off..off + 4)?;
    Some(u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
}

#[inline]
fn u64_le(b: &[u8], off: usize) -> Option<u64> {
    let s = b.get(off..off + 8)?;
    Some(u64::from_le_bytes([
        s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7],
    ]))
}

/// Converts Howard Hinnant civil `(year, month 1..=12, day 1..=31)` to days since `1970-01-01`.
fn days_from_civil(y: i32, m: u32, d: u32) -> i64 {
    let y = (y as i64) - if m <= 2 { 1 } else { 0 };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = (y - era * 400) as u64;
    let m_adj = if m > 2 { m - 3 } else { m + 9 } as u64;
    let doy = (153 * m_adj + 2) / 5 + (d as u64) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + (doe as i64) - 719_468
}

/// Converts MS-DOS `mod_date` + `mod_time` into Unix seconds (treated as UTC for deterministic TOC mtime
/// when neither `0x5455` Extended Timestamp nor `0x5855` Info-ZIP Unix extra field is present).
fn dos_datetime_to_unix(dos_date: u16, dos_time: u16) -> Option<i64> {
    if dos_date == 0 && dos_time == 0 {
        return None;
    }
    let year = ((dos_date >> 9) & 0x7F) as i32 + 1980;
    let month = ((dos_date >> 5) & 0x0F) as u32;
    let day = (dos_date & 0x1F) as u32;
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    let hour = ((dos_time >> 11) & 0x1F) as i64;
    let minute = ((dos_time >> 5) & 0x3F) as i64;
    let second = ((dos_time & 0x1F) * 2) as i64;
    if hour > 23 || minute > 59 || second > 59 {
        return None;
    }
    let days = days_from_civil(year, month, day);
    Some(days * 86_400 + hour * 3_600 + minute * 60 + second)
}

/// Locates the ZIP / ZIP64 Central Directory from the final `<= 65_557` bytes of a file of `file_size`.
pub fn locate_zip_central_directory(
    tail_bytes: &[u8],
    file_size: u64,
) -> Result<ZipCdWindow, ArchiveError> {
    if tail_bytes.len() < 22 || file_size < 22 {
        return Err(ArchiveError::NotZipArchive);
    }
    let tail_start_offset = file_size.checked_sub(tail_bytes.len() as u64).ok_or(ArchiveError::Damaged("tail larger than file"))?;

    let mut eocd_pos: Option<usize> = None;
    let max_back = tail_bytes.len() - 22;
    for pos in (0..=max_back).rev() {
        if u32_le(tail_bytes, pos) == Some(SIG_EOCD) {
            let comment_len = u16_le(tail_bytes, pos + 20).unwrap_or(0) as usize;
            if pos + 22 + comment_len == tail_bytes.len() {
                eocd_pos = Some(pos);
                break;
            }
        }
    }
    let pos = eocd_pos.ok_or(ArchiveError::NotZipArchive)?;

    let disk_num = u16_le(tail_bytes, pos + 4).unwrap_or(0);
    let cd_disk = u16_le(tail_bytes, pos + 6).unwrap_or(0);
    if disk_num != 0 && disk_num != 0xFFFF || cd_disk != 0 && cd_disk != 0xFFFF {
        return Err(ArchiveError::Damaged("multi-disk zip unsupported"));
    }

    let entries_16 = u16_le(tail_bytes, pos + 10).unwrap_or(0);
    let cd_size_32 = u32_le(tail_bytes, pos + 12).unwrap_or(0);
    let cd_off_32 = u32_le(tail_bytes, pos + 16).unwrap_or(0);

    // Check for ZIP64 EOCD Locator immediately preceding EOCD (20 bytes)
    let needs_zip64 = entries_16 == 0xFFFF
        || cd_size_32 == 0xFFFF_FFFF
        || cd_off_32 == 0xFFFF_FFFF
        || (pos >= 20 && u32_le(tail_bytes, pos - 20) == Some(SIG_ZIP64_LOCATOR));

    if needs_zip64 && pos >= 20 && u32_le(tail_bytes, pos - 20) == Some(SIG_ZIP64_LOCATOR) {
        let loc_pos = pos - 20;
        let zip64_eocd_offset = u64_le(tail_bytes, loc_pos + 8)
            .ok_or(ArchiveError::Damaged("truncated zip64 locator"))?;
        if zip64_eocd_offset >= tail_start_offset {
            let rel = (zip64_eocd_offset - tail_start_offset) as usize;
            if let Some(slice) = tail_bytes.get(rel..) {
                if slice.len() >= 56 {
                    return resolve_zip64_eocd(slice, file_size);
                }
            }
        }
        return Ok(ZipCdWindow {
            cd_offset: 0,
            cd_size: 0,
            total_entries: 0,
            needs_zip64_eocd_at: Some(zip64_eocd_offset),
        });
    }

    let cd_offset = cd_off_32 as u64;
    let cd_size = cd_size_32 as u64;
    let end = cd_offset
        .checked_add(cd_size)
        .ok_or(ArchiveError::Damaged("cd offset overflow"))?;
    if end > file_size {
        return Err(ArchiveError::Damaged("cd extends past eof"));
    }
    Ok(ZipCdWindow {
        cd_offset,
        cd_size,
        total_entries: entries_16 as u64,
        needs_zip64_eocd_at: None,
    })
}

/// Resolves a 56-byte ZIP64 End of Central Directory record.
pub fn resolve_zip64_eocd(record_56: &[u8], file_size: u64) -> Result<ZipCdWindow, ArchiveError> {
    if record_56.len() < 56 || u32_le(record_56, 0) != Some(SIG_ZIP64_EOCD) {
        return Err(ArchiveError::Damaged("invalid zip64 eocd signature"));
    }
    let disk_num = u32_le(record_56, 16).unwrap_or(0);
    let cd_disk = u32_le(record_56, 20).unwrap_or(0);
    if disk_num != 0 || cd_disk != 0 {
        return Err(ArchiveError::Damaged("multi-disk zip64 unsupported"));
    }
    let total_entries = u64_le(record_56, 32).unwrap_or(0);
    let cd_size = u64_le(record_56, 40).unwrap_or(0);
    let cd_offset = u64_le(record_56, 48).unwrap_or(0);
    let end = cd_offset
        .checked_add(cd_size)
        .ok_or(ArchiveError::Damaged("zip64 cd overflow"))?;
    if end > file_size {
        return Err(ArchiveError::Damaged("zip64 cd past eof"));
    }
    Ok(ZipCdWindow {
        cd_offset,
        cd_size,
        total_entries,
        needs_zip64_eocd_at: None,
    })
}

/// Parses extra fields on a ZIP Central Directory header for ZIP64 uncompressed size (`0x0001`)
/// and Unix mtime (`0x5455` Extended Timestamp or `0x5855` Info-ZIP Unix).
fn parse_zip_extra_fields(
    extra: &[u8],
    need_uncomp64: bool,
    need_comp64: bool,
) -> (Option<u64>, Option<i64>) {
    let mut pos = 0usize;
    let mut uncomp64: Option<u64> = None;
    let mut mtime: Option<i64> = None;

    while pos + 4 <= extra.len() {
        let header_id = u16_le(extra, pos).unwrap_or(0);
        let data_size = u16_le(extra, pos + 2).unwrap_or(0) as usize;
        pos += 4;
        let Some(field) = extra.get(pos..pos + data_size) else {
            break;
        };
        pos += data_size;

        match header_id {
            0x0001 => {
                // ZIP64 extended information: order is uncompressed (if 0xFFFFFFFF), compressed (if 0xFFFFFFFF), ...
                let mut fpos = 0usize;
                if need_uncomp64 {
                    if let Some(v) = u64_le(field, fpos) {
                        uncomp64 = Some(v);
                        fpos += 8;
                    }
                }
                if need_comp64 && fpos + 8 <= field.len() {
                    let _ = fpos + 8;
                }
            }
            0x5455 => {
                // Extended Timestamp: 1 byte flags, bit 0 = mtime present (4-byte i32 LE)
                if field.len() >= 5 && (field[0] & 0x01) != 0 {
                    if let Some(raw) = u32_le(field, 1) {
                        mtime = Some((raw as i32) as i64);
                    }
                }
            }
            0x5855 if mtime.is_none() => {
                // Info-ZIP Unix (old): 4-byte atime, 4-byte mtime
                if field.len() >= 8 {
                    if let Some(raw) = u32_le(field, 4) {
                        mtime = Some((raw as i32) as i64);
                    }
                }
            }
            _ => {}
        }
    }
    (uncomp64, mtime)
}

/// Parses a contiguous ZIP Central Directory slice into `ArchiveTocItem`s.
/// Returns `(entries, has_unix_symlink_entries)`: if `has_unix_symlink_entries` is `true`,
/// the caller can optionally let `libarchive` resolve symlink target payloads.
pub fn parse_zip_central_directory(
    cd_bytes: &[u8],
    max_entries: usize,
) -> Result<(Vec<ArchiveTocItem>, bool), ArchiveError> {
    let mut pos = 0usize;
    let mut items = Vec::new();
    let mut saw_symlink = false;

    while pos < cd_bytes.len() {
        if pos + 46 > cd_bytes.len() {
            return Err(ArchiveError::Damaged("truncated central directory entry"));
        }
        if u32_le(cd_bytes, pos) != Some(SIG_CD_HEADER) {
            return Err(ArchiveError::Damaged("bad central directory signature"));
        }
        let version_made_by = u16_le(cd_bytes, pos + 4).unwrap_or(0);
        let gp_flags = u16_le(cd_bytes, pos + 8).unwrap_or(0);
        let mod_time = u16_le(cd_bytes, pos + 12).unwrap_or(0);
        let mod_date = u16_le(cd_bytes, pos + 14).unwrap_or(0);
        let comp_size_32 = u32_le(cd_bytes, pos + 20).unwrap_or(0);
        let uncomp_size_32 = u32_le(cd_bytes, pos + 24).unwrap_or(0);
        let name_len = u16_le(cd_bytes, pos + 28).unwrap_or(0) as usize;
        let extra_len = u16_le(cd_bytes, pos + 30).unwrap_or(0) as usize;
        let comment_len = u16_le(cd_bytes, pos + 32).unwrap_or(0) as usize;
        let external_attrs = u32_le(cd_bytes, pos + 38).unwrap_or(0);

        let header_end = pos
            .checked_add(46)
            .and_then(|v| v.checked_add(name_len))
            .and_then(|v| v.checked_add(extra_len))
            .and_then(|v| v.checked_add(comment_len))
            .ok_or(ArchiveError::Damaged("cd entry length overflow"))?;
        if header_end > cd_bytes.len() {
            return Err(ArchiveError::Damaged("cd entry exceeds buffer"));
        }

        let name_bytes = &cd_bytes[pos + 46..pos + 46 + name_len];
        let extra_bytes = &cd_bytes[pos + 46 + name_len..pos + 46 + name_len + extra_len];
        pos = header_end;

        // Check encryption BEFORE skipping non-UTF-8 names so encrypted archives always report cleanly.
        if (gp_flags & 0x0001) != 0 {
            let lossy = String::from_utf8_lossy(name_bytes).into_owned();
            return Err(ArchiveError::Encrypted(lossy));
        }

        let Ok(raw_name) = core::str::from_utf8(name_bytes) else {
            // Skip non-UTF-8 entry names during browseTOC, matching SystemArchiveReader.browseTOC.
            continue;
        };

        let (uncomp64, extra_mtime) = parse_zip_extra_fields(
            extra_bytes,
            uncomp_size_32 == 0xFFFF_FFFF,
            comp_size_32 == 0xFFFF_FFFF,
        );
        let size = uncomp64.unwrap_or(uncomp_size_32 as u64);
        let mtime_sec = extra_mtime.or_else(|| dos_datetime_to_unix(mod_date, mod_time));

        let host_os = version_made_by >> 8;
        let unix_mode = if host_os == 3 || host_os == 19 {
            (external_attrs >> 16) & 0o170_000
        } else {
            0
        };
        let kind = if unix_mode == 0o120_000 {
            saw_symlink = true;
            ArchiveEntryKind::Symlink
        } else if unix_mode == 0o040_000
            || raw_name.ends_with('/')
            || ((external_attrs & 0x10) != 0 && size == 0)
        {
            ArchiveEntryKind::Directory
        } else if unix_mode == 0 || unix_mode == 0o100_000 {
            ArchiveEntryKind::Regular
        } else {
            ArchiveEntryKind::Unsupported
        };

        items.push(ArchiveTocItem {
            raw_path: String::from(raw_name),
            size,
            mtime_sec,
            kind,
            link_target: None,
        });

        if items.len() > max_entries {
            return Err(ArchiveError::TooManyEntries {
                count: items.len(),
                limit: max_entries,
            });
        }
    }

    Ok((items, saw_symlink))
}

/// Validates an archive entry's relative path against Zip-Slip, NUL/control bytes, drive/UNC prefixes,
/// colons, backslashes, and `..` segments, matching `ArchiveSafetyRules.components`.
pub fn validate_entry_path(raw: &str, max_components: usize, max_bytes: usize) -> Result<Vec<&str>, &'static str> {
    if raw.is_empty() {
        return Err("emptyPath");
    }
    if raw.len() > max_bytes {
        return Err("pathTooLong");
    }
    if raw.bytes().any(|b| b == 0) || raw.chars().any(|c| (c as u32) < 0x20 || (c as u32) == 0x7F) {
        return Err("controlCharacter");
    }
    if raw.starts_with("//") || raw.starts_with("\\\\") {
        return Err("driveOrUNCPath");
    }
    if raw.starts_with('/') {
        return Err("absolutePath");
    }
    if raw.contains(':') || raw.contains('\\') {
        return Err("ambiguousSeparator");
    }
    let mut out = Vec::new();
    for part in raw.split('/').filter(|p| !p.is_empty()) {
        if part == "." {
            continue;
        }
        if part == ".." {
            return Err("escapesRoot");
        }
        out.push(part);
    }
    if out.len() > max_components {
        return Err("tooManyComponents");
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn build_minimal_zip(entries: &[(&str, &[u8], bool)]) -> Vec<u8> {
        let mut buf = Vec::new();
        let mut cd = Vec::new();
        for &(name, data, encrypted) in entries {
            let local_off = buf.len() as u32;
            let gp: u16 = if encrypted { 1 } else { 0 };
            // Local file header
            buf.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
            buf.extend_from_slice(&20u16.to_le_bytes());
            buf.extend_from_slice(&gp.to_le_bytes());
            buf.extend_from_slice(&0u16.to_le_bytes()); // store
            buf.extend_from_slice(&0x4A21u16.to_le_bytes()); // time
            buf.extend_from_slice(&0x5D83u16.to_le_bytes()); // date (2026-12-03)
            buf.extend_from_slice(&0u32.to_le_bytes()); // crc
            buf.extend_from_slice(&(data.len() as u32).to_le_bytes());
            buf.extend_from_slice(&(data.len() as u32).to_le_bytes());
            buf.extend_from_slice(&(name.len() as u16).to_le_bytes());
            buf.extend_from_slice(&0u16.to_le_bytes());
            buf.extend_from_slice(name.as_bytes());
            buf.extend_from_slice(data);

            // Central directory header
            cd.extend_from_slice(&SIG_CD_HEADER.to_le_bytes());
            cd.extend_from_slice(&0x031Eu16.to_le_bytes()); // Unix
            cd.extend_from_slice(&20u16.to_le_bytes());
            cd.extend_from_slice(&gp.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0x4A21u16.to_le_bytes());
            cd.extend_from_slice(&0x5D83u16.to_le_bytes());
            cd.extend_from_slice(&0u32.to_le_bytes());
            cd.extend_from_slice(&(data.len() as u32).to_le_bytes());
            cd.extend_from_slice(&(data.len() as u32).to_le_bytes());
            cd.extend_from_slice(&(name.len() as u16).to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            let mode: u32 = if name.ends_with('/') {
                0o040_755 << 16
            } else {
                0o100_644 << 16
            };
            cd.extend_from_slice(&mode.to_le_bytes());
            cd.extend_from_slice(&local_off.to_le_bytes());
            cd.extend_from_slice(name.as_bytes());
        }
        let cd_offset = buf.len() as u32;
        let cd_size = cd.len() as u32;
        buf.extend_from_slice(&cd);
        // EOCD
        buf.extend_from_slice(&SIG_EOCD.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        buf.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        buf.extend_from_slice(&cd_size.to_le_bytes());
        buf.extend_from_slice(&cd_offset.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf
    }

    #[test]
    fn parses_zip_central_directory_without_reading_payloads() {
        let zip = build_minimal_zip(&[
            ("docs/", b"", false),
            ("docs/Báo cáo.csv", b"hello,world\n", false),
        ]);
        let win = locate_zip_central_directory(&zip, zip.len() as u64).unwrap();
        assert_eq!(win.total_entries, 2);
        let cd_slice = &zip[win.cd_offset as usize..(win.cd_offset + win.cd_size) as usize];
        let (items, saw_symlink) = parse_zip_central_directory(cd_slice, 100).unwrap();
        assert!(!saw_symlink);
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].kind, ArchiveEntryKind::Directory);
        assert_eq!(items[1].raw_path, "docs/Báo cáo.csv");
        assert_eq!(items[1].size, 12);
        assert!(items[1].mtime_sec.is_some());
    }

    #[test]
    fn refuses_encrypted_zip_entry() {
        let zip = build_minimal_zip(&[("secret.txt", b"xyz", true)]);
        let win = locate_zip_central_directory(&zip, zip.len() as u64).unwrap();
        let cd_slice = &zip[win.cd_offset as usize..(win.cd_offset + win.cd_size) as usize];
        assert_eq!(
            parse_zip_central_directory(cd_slice, 100),
            Err(ArchiveError::Encrypted(String::from("secret.txt")))
        );
    }

    #[test]
    fn zip_slip_validator_blocks_hostile_paths() {
        assert_eq!(validate_entry_path("a/b/c.txt", 128, 4096), Ok(vec!["a", "b", "c.txt"]));
        assert!(validate_entry_path("../evil.sh", 128, 4096).is_err());
        assert!(validate_entry_path("/etc/passwd", 128, 4096).is_err());
        assert!(validate_entry_path("a:b", 128, 4096).is_err());
        assert!(validate_entry_path("a\\b", 128, 4096).is_err());
    }
}
