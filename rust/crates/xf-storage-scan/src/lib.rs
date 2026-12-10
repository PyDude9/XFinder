#![forbid(unsafe_code)]
//! High-speed disk usage & treemap aggregation engine (`xf-storage-scan`).
//!
//! Keeps the entire 100,000-node `StorageTree`, directory hash map, hard-link `(dev, ino)`
//! deduplicator, and top-50 largest-file leaderboard in compact Rust memory outside Swift ARC,
//! plus a Bruls-Huizing-van Wijk squarified treemap layout solver.

use std::collections::{HashMap, HashSet};

pub const DEFAULT_NODE_LIMIT: usize = 100_000;
pub const FILE_LEAF_LIMIT: usize = 20;
pub const LARGEST_FILES_LIMIT: usize = 50;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ScannedFileEntry {
    pub name: String,
    pub relative_path: String,
    pub logical_size: i64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StorageNodeRecord {
    pub id: usize,
    pub name: String,
    pub path: String,
    pub parent: Option<usize>,
    pub is_directory: bool,
    pub is_aggregate: bool,
    pub bytes: i64,
    pub file_count: usize,
    pub skipped: bool,
    pub children: Vec<usize>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StorageScanSnapshot {
    pub visited_entries: usize,
    pub file_count: usize,
    pub skipped_count: usize,
    pub logical_bytes: i64,
    pub did_overflow: bool,
    pub simplified: bool,
    pub largest_files: Vec<ScannedFileEntry>,
    pub nodes: Vec<StorageNodeRecord>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TreemapRect {
    pub index: usize,
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

#[inline]
fn saturating_i64_sum(a: i64, b: i64) -> (i64, bool) {
    match a.checked_add(b) {
        Some(v) => (v, false),
        None => (i64::MAX, true),
    }
}

#[inline]
fn deleting_last_component(path: &str) -> &str {
    let trimmed = path.trim_end_matches('/');
    match trimmed.rfind('/') {
        Some(0) => "/",
        Some(idx) => &trimmed[..idx],
        None => "",
    }
}

#[inline]
fn last_component(path: &str) -> &str {
    let trimmed = path.trim_end_matches('/');
    match trimmed.rfind('/') {
        Some(idx) => &trimmed[idx + 1..],
        None => trimmed,
    }
}

#[inline]
fn node_precedes(a_bytes: i64, a_path: &str, b_bytes: i64, b_path: &str) -> bool {
    if a_bytes != b_bytes {
        a_bytes > b_bytes
    } else {
        a_path.as_bytes() < b_path.as_bytes()
    }
}

pub struct StorageSession {
    visited_entries: usize,
    file_count: usize,
    skipped_count: usize,
    logical_bytes: i64,
    did_overflow: bool,
    seen_hard_links: HashSet<(u64, u64)>,
    largest_files: Vec<ScannedFileEntry>,
    largest_limit: usize,

    nodes: Vec<StorageNodeRecord>,
    directories: HashMap<String, usize>,
    aggregates: Vec<usize>, // indexed by dir node id (0 if non-dir)
    files_by_dir: HashMap<usize, Vec<usize>>,
    simplified: bool,
    node_limit: usize,
}

impl StorageSession {
    pub fn new(root_name: &str, node_limit: usize, largest_limit: usize) -> Self {
        let cap_limit = node_limit.max(2);
        let mut nodes = Vec::with_capacity(cap_limit.min(4096));
        nodes.push(StorageNodeRecord {
            id: 0,
            name: String::from(root_name),
            path: String::new(),
            parent: None,
            is_directory: true,
            is_aggregate: false,
            bytes: 0,
            file_count: 0,
            skipped: false,
            children: vec![1],
        });
        nodes.push(StorageNodeRecord {
            id: 1,
            name: String::new(),
            path: String::new(),
            parent: Some(0),
            is_directory: false,
            is_aggregate: true,
            bytes: 0,
            file_count: 0,
            skipped: false,
            children: Vec::new(),
        });
        let mut directories = HashMap::with_capacity(1024);
        directories.insert(String::new(), 0);

        Self {
            visited_entries: 0,
            file_count: 0,
            skipped_count: 0,
            logical_bytes: 0,
            did_overflow: false,
            seen_hard_links: HashSet::new(),
            largest_files: Vec::with_capacity(largest_limit.min(64)),
            largest_limit,
            nodes,
            directories,
            aggregates: vec![1, 0],
            files_by_dir: HashMap::new(),
            simplified: false,
            node_limit: cap_limit,
        }
    }

    #[inline]
    pub fn visited_entries(&self) -> usize {
        self.visited_entries
    }

    #[inline]
    pub fn file_count(&self) -> usize {
        self.file_count
    }

    #[inline]
    pub fn skipped_count(&self) -> usize {
        self.skipped_count
    }

    pub fn visit_entry_only(&mut self) {
        self.visited_entries = self.visited_entries.saturating_add(1);
    }

    pub fn mark_skipped_current_entry(&mut self) {
        self.skipped_count = self.skipped_count.saturating_add(1);
    }

    pub fn skip_entry_with_tree(&mut self) {
        self.visit_entry_only();
        self.mark_skipped_current_entry();
        self.nodes[0].skipped = true;
    }

    fn owner(&self, path: &str) -> usize {
        let mut cur = deleting_last_component(path);
        while !cur.is_empty() {
            if let Some(&id) = self.directories.get(cur) {
                return id;
            }
            cur = deleting_last_component(cur);
        }
        0
    }

    pub fn add_directory(&mut self, rel_path: &str, skipped: bool) {
        let parent = self.owner(rel_path);
        if self.nodes.len() + 2 > self.node_limit {
            self.simplified = true;
            self.nodes[parent].skipped = self.nodes[parent].skipped || skipped;
            return;
        }
        let id = self.nodes.len();
        let agg = id + 1;
        self.nodes.push(StorageNodeRecord {
            id,
            name: String::from(last_component(rel_path)),
            path: String::from(rel_path),
            parent: Some(parent),
            is_directory: true,
            is_aggregate: false,
            bytes: 0,
            file_count: 0,
            skipped,
            children: vec![agg],
        });
        self.nodes.push(StorageNodeRecord {
            id: agg,
            name: String::new(),
            path: String::from(rel_path),
            parent: Some(id),
            is_directory: false,
            is_aggregate: true,
            bytes: 0,
            file_count: 0,
            skipped: false,
            children: Vec::new(),
        });
        self.aggregates.push(agg);
        self.aggregates.push(0);
        self.nodes[parent].children.push(id);
        self.directories.insert(String::from(rel_path), id);
    }

    fn insert_largest(&mut self, entry: ScannedFileEntry) {
        if self.largest_limit == 0 {
            self.largest_files.clear();
            return;
        }
        let mut low = 0usize;
        let mut high = self.largest_files.len();
        while low < high {
            let mid = low + (high - low) / 2;
            let cur = &self.largest_files[mid];
            if node_precedes(
                entry.logical_size,
                &entry.relative_path,
                cur.logical_size,
                &cur.relative_path,
            ) {
                high = mid;
            } else {
                low = mid + 1;
            }
        }
        if low >= self.largest_limit {
            return;
        }
        self.largest_files.insert(low, entry);
        if self.largest_files.len() > self.largest_limit {
            self.largest_files.pop();
        }
    }

    fn fold_into(&mut self, bytes: i64, count: usize, agg_id: usize) {
        let (sum, _) = saturating_i64_sum(self.nodes[agg_id].bytes, bytes);
        self.nodes[agg_id].bytes = sum;
        self.nodes[agg_id].file_count += count;
    }

    pub fn add_file(
        &mut self,
        name: &str,
        rel_path: &str,
        logical_size: i64,
        hard_link: Option<(u64, u64)>,
    ) {
        if let Some(hl) = hard_link {
            if !self.seen_hard_links.insert(hl) {
                self.visit_entry_only();
                return;
            }
        }
        self.visit_entry_only();
        if logical_size < 0 {
            self.mark_skipped_current_entry();
            return;
        }
        self.file_count = self.file_count.saturating_add(1);
        let (sum, overflow) = saturating_i64_sum(self.logical_bytes, logical_size);
        self.logical_bytes = sum;
        if overflow {
            self.did_overflow = true;
        }
        self.insert_largest(ScannedFileEntry {
            name: String::from(name),
            relative_path: String::from(rel_path),
            logical_size,
        });

        let parent = self.owner(rel_path);
        let agg = self.aggregates[parent];
        let direct_parent = deleting_last_component(rel_path);
        let direct_matches = self.directories.get(direct_parent).copied() == Some(parent);

        if !direct_matches {
            self.simplified = true;
            self.fold_into(logical_size, 1, agg);
            return;
        }

        let leaves_len = self.files_by_dir.get(&parent).map_or(0, Vec::len);
        if leaves_len < FILE_LEAF_LIMIT && self.nodes.len() < self.node_limit {
            let new_id = self.nodes.len();
            self.nodes.push(StorageNodeRecord {
                id: new_id,
                name: String::from(name),
                path: String::from(rel_path),
                parent: Some(parent),
                is_directory: false,
                is_aggregate: false,
                bytes: logical_size,
                file_count: 1,
                skipped: false,
                children: Vec::new(),
            });
            self.aggregates.push(0);
            self.nodes[parent].children.push(new_id);
            self.files_by_dir.entry(parent).or_default().push(new_id);
            return;
        }

        // Find smallest leaf in `parent`
        let smallest_id = self.files_by_dir.get(&parent).and_then(|leaves| {
            leaves.iter().copied().min_by(|&a, &b| {
                if node_precedes(
                    self.nodes[b].bytes,
                    &self.nodes[b].path,
                    self.nodes[a].bytes,
                    &self.nodes[a].path,
                ) {
                    core::cmp::Ordering::Less
                } else {
                    core::cmp::Ordering::Greater
                }
            })
        });

        if let Some(sm) = smallest_id {
            if node_precedes(logical_size, rel_path, self.nodes[sm].bytes, &self.nodes[sm].path) {
                let old_bytes = self.nodes[sm].bytes;
                let old_count = self.nodes[sm].file_count;
                self.fold_into(old_bytes, old_count, agg);
                self.nodes[sm].name = String::from(name);
                self.nodes[sm].path = String::from(rel_path);
                self.nodes[sm].bytes = logical_size;
                self.nodes[sm].file_count = 1;
                return;
            }
        }

        if leaves_len < FILE_LEAF_LIMIT {
            self.simplified = true;
        }
        self.fold_into(logical_size, 1, agg);
    }

    pub fn finish(&mut self) -> StorageScanSnapshot {
        for id in (0..self.nodes.len()).rev() {
            if !self.nodes[id].is_directory {
                continue;
            }
            let mut bytes = 0i64;
            let mut count = 0usize;
            let mut skipped = self.nodes[id].skipped;
            let mut valid_children = Vec::with_capacity(self.nodes[id].children.len());
            for &child in &self.nodes[id].children {
                let cnode = &self.nodes[child];
                let (s, _) = saturating_i64_sum(bytes, cnode.bytes);
                bytes = s;
                count += cnode.file_count;
                skipped = skipped || cnode.skipped;
                if !cnode.is_aggregate || cnode.file_count > 0 {
                    valid_children.push(child);
                }
            }
            valid_children.sort_by(|&a, &b| {
                if node_precedes(
                    self.nodes[a].bytes,
                    &self.nodes[a].path,
                    self.nodes[b].bytes,
                    &self.nodes[b].path,
                ) {
                    core::cmp::Ordering::Less
                } else {
                    core::cmp::Ordering::Greater
                }
            });
            self.nodes[id].bytes = bytes;
            self.nodes[id].file_count = count;
            self.nodes[id].skipped = skipped;
            self.nodes[id].children = valid_children;
        }

        StorageScanSnapshot {
            visited_entries: self.visited_entries,
            file_count: self.file_count,
            skipped_count: self.skipped_count,
            logical_bytes: self.logical_bytes,
            did_overflow: self.did_overflow,
            simplified: self.simplified,
            largest_files: core::mem::take(&mut self.largest_files),
            nodes: core::mem::take(&mut self.nodes),
        }
    }
}

/// Computes squarified treemap rectangles (Bruls, Huizing, van Wijk) for positive weights.
pub fn squarify_rects(weights: &[u64], mut x: f64, mut y: f64, mut w: f64, mut h: f64) -> Vec<TreemapRect> {
    if w <= 0.0 || h <= 0.0 || weights.is_empty() {
        return Vec::new();
    }
    let mut indexed: Vec<(usize, f64)> = weights
        .iter()
        .enumerate()
        .filter(|&(_, &wt)| wt > 0)
        .map(|(i, &wt)| (i, wt as f64))
        .collect();
    if indexed.is_empty() {
        return Vec::new();
    }
    indexed.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(core::cmp::Ordering::Equal));
    let total_weight: f64 = indexed.iter().map(|v| v.1).sum();
    if total_weight <= 0.0 {
        return Vec::new();
    }
    let scale = (w * h) / total_weight;
    for item in &mut indexed {
        item.1 *= scale;
    }

    let mut out = Vec::with_capacity(indexed.len());
    let mut cursor = 0usize;
    while cursor < indexed.len() && w > 0.0 && h > 0.0 {
        let short_side = w.min(h);
        if short_side <= 1e-9 {
            break;
        }
        let mut row_end = cursor + 1;
        let mut row_sum = indexed[cursor].1;
        let mut best_worst = worst_aspect(&indexed[cursor..row_end], row_sum, short_side);

        while row_end < indexed.len() {
            let next_sum = row_sum + indexed[row_end].1;
            let cand_worst = worst_aspect(&indexed[cursor..=row_end], next_sum, short_side);
            if cand_worst <= best_worst {
                best_worst = cand_worst;
                row_sum = next_sum;
                row_end += 1;
            } else {
                break;
            }
        }

        let horizontal_strip = w >= h; // lay row along `h` on the left when wide, or along `w` on top when tall
        if horizontal_strip {
            let strip_w = (row_sum / h).min(w);
            let mut ry = y;
            for &(orig_idx, area) in &indexed[cursor..row_end] {
                let rh = if strip_w > 0.0 { area / strip_w } else { 0.0 };
                out.push(TreemapRect {
                    index: orig_idx,
                    x,
                    y: ry,
                    w: strip_w,
                    h: rh,
                });
                ry += rh;
            }
            x += strip_w;
            w = (w - strip_w).max(0.0);
        } else {
            let strip_h = (row_sum / w).min(h);
            let mut rx = x;
            for &(orig_idx, area) in &indexed[cursor..row_end] {
                let rw = if strip_h > 0.0 { area / strip_h } else { 0.0 };
                out.push(TreemapRect {
                    index: orig_idx,
                    x: rx,
                    y,
                    w: rw,
                    h: strip_h,
                });
                rx += rw;
            }
            y += strip_h;
            h = (h - strip_h).max(0.0);
        }
        cursor = row_end;
    }
    out
}

fn worst_aspect(row: &[(usize, f64)], sum: f64, side: f64) -> f64 {
    if row.is_empty() || sum <= 0.0 || side <= 0.0 {
        return f64::INFINITY;
    }
    let s2 = sum * sum;
    let side2 = side * side;
    let mut max_a = 0.0f64;
    let mut min_a = f64::INFINITY;
    for &(_, area) in row {
        if area > max_a {
            max_a = area;
        }
        if area < min_a {
            min_a = area;
        }
    }
    if min_a <= 0.0 {
        return f64::INFINITY;
    }
    ((side2 * max_a) / s2).max(s2 / (side2 * min_a))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn storage_session_matches_top20_aggregate_and_hardlink_dedup() {
        let mut s = StorageSession::new("root", DEFAULT_NODE_LIMIT, 50);
        s.add_directory("folder", false);
        for n in 1..=30 {
            s.add_file(
                &format!("f{n}"),
                &format!("folder/f{n}"),
                n as i64,
                None,
            );
        }
        // Duplicate hard-link should only increment visited_entries, not bytes or file_count
        s.add_file("hl1", "folder/hl1", 100, Some((1, 999)));
        s.add_file("hl2", "folder/hl2", 100, Some((1, 999)));

        let snap = s.finish();
        assert_eq!(snap.file_count, 31);
        assert_eq!(snap.visited_entries, 32);
        assert_eq!(snap.nodes[0].bytes, 465 + 100);
        let folder = snap
            .nodes
            .iter()
            .find(|n| n.path == "folder" && n.is_directory)
            .unwrap();
        assert_eq!(folder.children.len(), 21); // 20 largest files + 1 aggregate
    }

    #[test]
    fn squarified_treemap_preserves_total_area() {
        let rects = squarify_rects(&[60, 30, 20, 10], 0.0, 0.0, 200.0, 100.0);
        assert_eq!(rects.len(), 4);
        let area: f64 = rects.iter().map(|r| r.w * r.h).sum();
        assert!((area - 20_000.0).abs() < 1e-6);
    }
}
