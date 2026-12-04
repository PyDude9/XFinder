#![forbid(unsafe_code)]
//! Pure-Rust FolderSync safety validator, daily schedule gate, and incremental manifest diff engine (`xf-sync-diff`).

use std::collections::HashMap;

#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SyncPairVerdict {
    Valid = 0,
    EmptyOrRelative = 1,
    SameDirectory = 2,
    DestInsideSource = 3,
    SourceInsideDest = 4,
    ProtectedSystemRoot = 5,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ManifestEntry {
    pub rel_path: String,
    pub size: u64,
    pub mtime_sec: i64,
    pub is_dir: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SyncDiffPlan {
    pub to_create: Vec<String>,
    pub to_update: Vec<String>,
    pub to_delete: Vec<String>,
    pub unchanged_count: usize,
    pub transfer_bytes: u64,
}

/// Normalizes a POSIX path lexically (resolving `.`, `..`, duplicate `/`, trailing `/`, and macOS
/// `/var` -> `/private/var`, `/tmp` -> `/private/tmp`, `/etc` -> `/private/etc` firmlinks).
pub fn normalize_sync_path(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if !trimmed.starts_with('/') {
        return None;
    }
    let mut parts: Vec<&str> = Vec::new();
    for seg in trimmed.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            parts.pop();
        } else {
            parts.push(seg);
        }
    }
    let joined = if parts.is_empty() {
        String::from("/")
    } else {
        format!("/{}", parts.join("/"))
    };
    for symlink_root in ["/var", "/tmp", "/etc"] {
        if joined == symlink_root {
            return Some(format!("/private{joined}"));
        }
        if let Some(rest) = joined.strip_prefix(symlink_root) {
            if rest.starts_with('/') {
                return Some(format!("/private{joined}"));
            }
        }
    }
    Some(joined)
}

fn is_protected_root(norm: &str) -> bool {
    matches!(
        norm,
        "/" | "/System" | "/Applications" | "/Library" | "/Users" | "/private" | "/Volumes"
    )
}

/// Validates a one-way `(source -> dest)` sync pair before persisting or executing `rsync`.
/// Catches both `dest` inside `source` (infinite recursion) AND `source` inside `dest`
/// (catastrophic data loss when `deleteExtras` / `rsync --delete` is enabled).
pub fn validate_sync_pair(source_raw: &str, dest_raw: &str) -> SyncPairVerdict {
    let (Some(src), Some(dst)) = (normalize_sync_path(source_raw), normalize_sync_path(dest_raw)) else {
        return SyncPairVerdict::EmptyOrRelative;
    };
    if is_protected_root(&src) || is_protected_root(&dst) {
        return SyncPairVerdict::ProtectedSystemRoot;
    }
    if src == dst {
        return SyncPairVerdict::SameDirectory;
    }
    let src_prefix = format!("{src}/");
    if dst.starts_with(&src_prefix) {
        return SyncPairVerdict::DestInsideSource;
    }
    let dst_prefix = format!("{dst}/");
    if src.starts_with(&dst_prefix) {
        return SyncPairVerdict::SourceInsideDest;
    }
    SyncPairVerdict::Valid
}

/// Pure deterministic daily schedule decision (`day_key` = `YYYY * 10000 + MM * 100 + DD`).
pub fn should_run_daily(
    daily_enabled: bool,
    target_hour: i32,
    current_hour: i32,
    current_day_key: i32,
    last_run_day_key: i32,
) -> bool {
    if !daily_enabled || current_hour != target_hour {
        return false;
    }
    current_day_key != last_run_day_key
}

/// Computes an incremental one-way sync diff plan between `source` and `dest` manifests.
pub fn diff_manifests(
    source: &[ManifestEntry],
    dest: &[ManifestEntry],
    delete_extras: bool,
    mtime_tolerance_sec: i64,
) -> SyncDiffPlan {
    let mut dst_map: HashMap<&str, &ManifestEntry> = HashMap::with_capacity(dest.len());
    for d in dest {
        if d.rel_path != ".DS_Store" && !d.rel_path.ends_with("/.DS_Store") {
            dst_map.insert(d.rel_path.as_str(), d);
        }
    }

    let mut to_create = Vec::new();
    let mut to_update = Vec::new();
    let mut unchanged_count = 0usize;
    let mut transfer_bytes = 0u64;
    let tol = mtime_tolerance_sec.max(0);

    for s in source {
        if s.rel_path == ".DS_Store" || s.rel_path.ends_with("/.DS_Store") {
            continue;
        }
        match dst_map.remove(s.rel_path.as_str()) {
            None => {
                to_create.push(s.rel_path.clone());
                if !s.is_dir {
                    transfer_bytes = transfer_bytes.saturating_add(s.size);
                }
            }
            Some(d) => {
                if s.is_dir && d.is_dir {
                    unchanged_count += 1;
                } else if s.is_dir != d.is_dir
                    || s.size != d.size
                    || (s.mtime_sec - d.mtime_sec).abs() > tol
                {
                    to_update.push(s.rel_path.clone());
                    if !s.is_dir {
                        transfer_bytes = transfer_bytes.saturating_add(s.size);
                    }
                } else {
                    unchanged_count += 1;
                }
            }
        }
    }

    let mut to_delete = Vec::new();
    if delete_extras {
        for leftover in dst_map.keys() {
            to_delete.push(String::from(*leftover));
        }
        to_delete.sort();
    }

    to_create.sort();
    to_update.sort();

    SyncDiffPlan {
        to_create,
        to_update,
        to_delete,
        unchanged_count,
        transfer_bytes,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sync_pair_validator_blocks_nested_firmlinks_and_system_roots() {
        assert_eq!(
            validate_sync_pair("/Users/me/Docs", "/Volumes/Backup/Docs"),
            SyncPairVerdict::Valid
        );
        assert_eq!(
            validate_sync_pair("/tmp/a/", "/private/tmp/a"),
            SyncPairVerdict::SameDirectory
        );
        assert_eq!(
            validate_sync_pair("/Users/me/Docs", "/Users/me/Docs/Sub"),
            SyncPairVerdict::DestInsideSource
        );
        assert_eq!(
            validate_sync_pair("/Users/me/Docs/Sub", "/Users/me/Docs"),
            SyncPairVerdict::SourceInsideDest
        );
        assert_eq!(
            validate_sync_pair("/", "/Volumes/Backup"),
            SyncPairVerdict::ProtectedSystemRoot
        );
    }

    #[test]
    fn manifest_diff_computes_create_update_and_delete() {
        let src = vec![
            ManifestEntry {
                rel_path: String::from("a.txt"),
                size: 100,
                mtime_sec: 1000,
                is_dir: false,
            },
            ManifestEntry {
                rel_path: String::from("b.txt"),
                size: 250,
                mtime_sec: 2000,
                is_dir: false,
            },
        ];
        let dst = vec![
            ManifestEntry {
                rel_path: String::from("a.txt"),
                size: 100,
                mtime_sec: 1000,
                is_dir: false,
            },
            ManifestEntry {
                rel_path: String::from("b.txt"),
                size: 200,
                mtime_sec: 1500,
                is_dir: false,
            },
            ManifestEntry {
                rel_path: String::from("old.txt"),
                size: 50,
                mtime_sec: 900,
                is_dir: false,
            },
        ];
        let plan = diff_manifests(&src, &dst, true, 1);
        assert_eq!(plan.unchanged_count, 1);
        assert_eq!(plan.to_update, vec!["b.txt"]);
        assert_eq!(plan.to_delete, vec!["old.txt"]);
        assert_eq!(plan.transfer_bytes, 250);
    }
}
