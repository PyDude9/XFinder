#![forbid(unsafe_code)]
//! High-speed Structure-of-Arrays (`SoANameArena`) filename indexer, Vietnamese
//! diacritic-folding normalizer (NFC + NFD), Finder-compatible natural comparator,
//! and zero-allocation tiered subsequence/fuzzy matcher for XFinder Browser & QuickSearch.

use core::cmp::Ordering;

#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum MatchTier {
    Exact = 0,
    Prefix = 1,
    WordPrefix = 2,
    Substring = 3,
    Fuzzy = 4,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NameMatch {
    pub tier: MatchTier,
    pub score: i32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RankedHit {
    pub id: u32,
    pub tier: MatchTier,
    pub score: i32,
}

#[inline]
const fn is_digit(b: u8) -> bool {
    b >= b'0' && b <= b'9'
}

#[inline]
const fn is_lower_ascii(b: u8) -> bool {
    b >= b'a' && b <= b'z'
}

#[inline]
const fn is_separator(b: u8) -> bool {
    b == b' ' || b == b'-' || b == b'_' || b == b'.'
}

#[inline]
const fn is_combining_mark(cp: u32) -> bool {
    (cp >= 0x0300 && cp <= 0x036F)
        || (cp >= 0x1AB0 && cp <= 0x1AFF)
        || (cp >= 0x1DC0 && cp <= 0x1DFF)
        || (cp >= 0x20D0 && cp <= 0x20FF)
        || (cp >= 0xFE20 && cp <= 0xFE2F)
}

/// Maps precomposed Latin-1, Latin Extended-A/B, and Vietnamese Latin Extended Additional
/// codepoints (`U+0080..=U+024F`, `U+1E00..=U+1EFF`) to their ASCII case+diacritic-folded bytes,
/// including `Đ`/`đ` -> `"d"`, `Ơ`/`ơ` -> `"o"`, `Ư`/`ư` -> `"u"`.
fn fold_latin_scalar(ch: char) -> Option<&'static [u8]> {
    let cp = ch as u32;
    // Vietnamese Latin Extended Additional block (U+1EA0..=U+1EF9) + Latin Extended Additional
    if (0x1EA0..=0x1EF9).contains(&cp) {
        let b: &'static [u8] = match cp {
            0x1EA0..=0x1EB7 => b"a", // Ạ..ặ (all A/Â/Ă tones)
            0x1EB8..=0x1EC7 => b"e", // Ẹ..ệ (all E/Ê tones)
            0x1EC8..=0x1ECB => b"i", // Ỉ..ị
            0x1ECC..=0x1EE3 => b"o", // Ọ..ợ (all O/Ô/Ơ tones)
            0x1EE4..=0x1EF1 => b"u", // Ụ..ự (all U/Ư tones)
            0x1EF2..=0x1EF9 => b"y", // Ỳ..ỹ
            _ => return None,
        };
        return Some(b);
    }
    match ch {
        'À' | 'Á' | 'Â' | 'Ã' | 'Ä' | 'Å' | 'à' | 'á' | 'â' | 'ã' | 'ä' | 'å' | 'Ā' | 'ā'
        | 'Ă' | 'ă' | 'Ą' | 'ą' | 'Ǎ' | 'ǎ' | 'Ǻ' | 'ǻ' | 'Ȁ' | 'ȁ' | 'Ȃ' | 'ȃ' | 'Ȧ' | 'ȧ' => {
            Some(b"a")
        }
        'Æ' | 'æ' | 'Ǽ' | 'ǽ' => Some(b"ae"),
        'Ç' | 'ç' | 'Ć' | 'ć' | 'Ĉ' | 'ĉ' | 'Ċ' | 'ċ' | 'Č' | 'č' => Some(b"c"),
        'Ð' | 'ð' | 'Ď' | 'ď' | 'Đ' | 'đ' => Some(b"d"),
        'È' | 'É' | 'Ê' | 'Ë' | 'è' | 'é' | 'ê' | 'ë' | 'Ē' | 'ē' | 'Ĕ' | 'ĕ' | 'Ė' | 'ė'
        | 'Ę' | 'ę' | 'Ě' | 'ě' | 'Ȅ' | 'ȅ' | 'Ȇ' | 'ȇ' | 'Ȩ' | 'ȩ' => Some(b"e"),
        'Ĝ' | 'ĝ' | 'Ğ' | 'ğ' | 'Ġ' | 'ġ' | 'Ģ' | 'ģ' | 'Ǧ' | 'ǧ' | 'Ǵ' | 'ǵ' => Some(b"g"),
        'Ĥ' | 'ĥ' | 'Ħ' | 'ħ' | 'Ȟ' | 'ȟ' => Some(b"h"),
        'Ì' | 'Í' | 'Î' | 'Ï' | 'ì' | 'í' | 'î' | 'ï' | 'Ĩ' | 'ĩ' | 'Ī' | 'ī' | 'Ĭ' | 'ĭ'
        | 'Į' | 'į' | 'İ' | 'ı' | 'Ǐ' | 'ǐ' | 'Ȉ' | 'ȉ' | 'Ȋ' | 'ȋ' => Some(b"i"),
        'Ĳ' | 'ĳ' => Some(b"ij"),
        'Ĵ' | 'ĵ' => Some(b"j"),
        'Ķ' | 'ķ' | 'Ǩ' | 'ǩ' => Some(b"k"),
        'Ĺ' | 'ĺ' | 'Ļ' | 'ļ' | 'Ľ' | 'ľ' | 'Ŀ' | 'ŀ' | 'Ł' | 'ł' => Some(b"l"),
        'Ñ' | 'ñ' | 'Ń' | 'ń' | 'Ņ' | 'ņ' | 'Ň' | 'ň' | 'Ǹ' | 'ǹ' => Some(b"n"),
        'Ò' | 'Ó' | 'Ô' | 'Õ' | 'Ö' | 'Ø' | 'ò' | 'ó' | 'ô' | 'õ' | 'ö' | 'ø' | 'Ō' | 'ō'
        | 'Ŏ' | 'ŏ' | 'Ő' | 'ő' | 'Ơ' | 'ơ' | 'Ǒ' | 'ǒ' | 'Ǫ' | 'ǫ' | 'Ǭ' | 'ǭ' | 'Ǿ' | 'ǿ'
        | 'Ȍ' | 'ȍ' | 'Ȏ' | 'ȏ' | 'Ȫ' | 'ȫ' | 'Ȭ' | 'ȭ' | 'Ȯ' | 'ȯ' | 'Ȱ' | 'ȱ' => Some(b"o"),
        'Œ' | 'œ' => Some(b"oe"),
        'Ŕ' | 'ŕ' | 'Ŗ' | 'ŗ' | 'Ř' | 'ř' | 'Ȑ' | 'ȑ' | 'Ȓ' | 'ȓ' => Some(b"r"),
        'Ś' | 'ś' | 'Ŝ' | 'ŝ' | 'Ş' | 'ş' | 'Š' | 'š' | 'Ș' | 'ș' => Some(b"s"),
        'ß' => Some(b"ss"),
        'Ţ' | 'ţ' | 'Ť' | 'ť' | 'Ŧ' | 'ŧ' | 'Ț' | 'ț' => Some(b"t"),
        'Ù' | 'Ú' | 'Û' | 'Ü' | 'ù' | 'ú' | 'û' | 'ü' | 'Ũ' | 'ũ' | 'Ū' | 'ū' | 'Ŭ' | 'ŭ'
        | 'Ů' | 'ů' | 'Ű' | 'ű' | 'Ų' | 'ų' | 'Ư' | 'ư' | 'Ǔ' | 'ǔ' | 'Ǖ' | 'ǖ' | 'Ǘ' | 'ǘ'
        | 'Ǚ' | 'ǚ' | 'Ǜ' | 'ǜ' | 'Ȕ' | 'ȕ' | 'Ȗ' | 'ȗ' => Some(b"u"),
        'Ŵ' | 'ŵ' => Some(b"w"),
        'Ý' | 'ý' | 'ÿ' | 'Ÿ' | 'Ŷ' | 'ŷ' | 'Ȳ' | 'ȳ' => Some(b"y"),
        'Ź' | 'ź' | 'Ż' | 'ż' | 'Ž' | 'ž' => Some(b"z"),
        'Þ' | 'þ' => Some(b"th"),
        _ => None,
    }
}

/// Folds `input` into `out` (case-insensitive, diacritic-insensitive, `Đ/đ -> d`, NFC and NFD identical).
pub fn fold_vietnamese_into(input: &str, out: &mut Vec<u8>) {
    if input.is_ascii() {
        out.reserve(input.len());
        for &b in input.as_bytes() {
            out.push(b.to_ascii_lowercase());
        }
        return;
    }
    out.reserve(input.len());
    let mut utf8_buf = [0u8; 4];
    for ch in input.chars() {
        let cp = ch as u32;
        if cp < 0x80 {
            out.push((cp as u8).to_ascii_lowercase());
        } else if is_combining_mark(cp) {
            // Strip NFD combining accents/horns (e.g. U+0300..U+036F, U+031B)
            continue;
        } else if let Some(mapped) = fold_latin_scalar(ch) {
            out.extend_from_slice(mapped);
        } else {
            for lc in ch.to_lowercase() {
                let s = lc.encode_utf8(&mut utf8_buf);
                out.extend_from_slice(s.as_bytes());
            }
        }
    }
}

pub fn fold_vietnamese(input: &str) -> Vec<u8> {
    let mut out = Vec::with_capacity(input.len());
    fold_vietnamese_into(input, &mut out);
    out
}

/// Finder-compatible natural three-way comparison on folded UTF-8 keys:
/// `"file2" < "file10"`, leading zeros normalized by significant digit count, digits before letters.
pub fn natural_compare(a: &[u8], b: &[u8]) -> Ordering {
    let mut i = 0usize;
    let mut j = 0usize;
    let na = a.len();
    let nb = b.len();
    while i < na && j < nb {
        let ca = a[i];
        let cb = b[j];
        if is_digit(ca) && is_digit(cb) {
            let mut si = i;
            while si < na && a[si] == b'0' {
                si += 1;
            }
            let mut sj = j;
            while sj < nb && b[sj] == b'0' {
                sj += 1;
            }
            let mut ei = si;
            while ei < na && is_digit(a[ei]) {
                ei += 1;
            }
            let mut ej = sj;
            while ej < nb && is_digit(b[ej]) {
                ej += 1;
            }
            let la = ei - si;
            let lb = ej - sj;
            if la != lb {
                return la.cmp(&lb);
            }
            let mut k = 0usize;
            while k < la {
                if a[si + k] != b[sj + k] {
                    return a[si + k].cmp(&b[sj + k]);
                }
                k += 1;
            }
            i = ei;
            j = ej;
            continue;
        }
        if ca != cb {
            return ca.cmp(&cb);
        }
        i += 1;
        j += 1;
    }
    (na - i).cmp(&(nb - j))
}

/// Stack-allocated word-start bitmap for the first 256 bytes of a filename, with inline fallback
/// beyond 256 bytes so `match_folded` performs zero heap allocations.
struct WordStartMap<'a> {
    name: &'a [u8],
    bits: [u64; 4],
}

impl<'a> WordStartMap<'a> {
    #[inline]
    fn new(name: &'a [u8]) -> Self {
        let mut bits = [0u64; 4];
        if !name.is_empty() {
            bits[0] |= 1;
            let cap = name.len().min(256);
            for i in 1..cap {
                if Self::compute_is_start(name, i) {
                    bits[i >> 6] |= 1u64 << (i & 63);
                }
            }
        }
        Self { name, bits }
    }

    #[inline]
    fn compute_is_start(name: &[u8], i: usize) -> bool {
        if i == 0 {
            return !name.is_empty();
        }
        let prev = name[i - 1];
        let cur = name[i];
        if is_separator(prev) {
            return !is_separator(cur);
        }
        let prev_digit = is_digit(prev);
        let cur_digit = is_digit(cur);
        let prev_letter = is_lower_ascii(prev);
        let cur_letter = is_lower_ascii(cur);
        (prev_digit && cur_letter) || (prev_letter && cur_digit)
    }

    #[inline]
    fn contains(&self, i: usize) -> bool {
        if i < 256 {
            (self.bits[i >> 6] & (1u64 << (i & 63))) != 0
        } else {
            Self::compute_is_start(self.name, i)
        }
    }
}

#[inline]
fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || haystack.len() < needle.len() {
        return None;
    }
    let first = needle[0];
    let limit = haystack.len() - needle.len();
    let mut i = 0usize;
    while i <= limit {
        if haystack[i] == first && &haystack[i..i + needle.len()] == needle {
            return Some(i);
        }
        i += 1;
    }
    None
}

/// Evaluates tiers cheaper than fuzzy (`Exact`, `Prefix`, `WordPrefix`, `Substring`) with zero allocations.
pub fn cheap_match_folded(query: &[u8], name: &[u8]) -> Option<NameMatch> {
    if query.is_empty() {
        return None;
    }
    if query == name {
        return Some(NameMatch {
            tier: MatchTier::Exact,
            score: 0,
        });
    }
    if name.len() >= query.len() && &name[..query.len()] == query {
        let diff = (name.len() - query.len()) as i32;
        return Some(NameMatch {
            tier: MatchTier::Prefix,
            score: -diff,
        });
    }
    if name.len() >= query.len() {
        let max_start = name.len() - query.len();
        for start in 1..=max_start {
            if WordStartMap::compute_is_start(name, start)
                && &name[start..start + query.len()] == query
            {
                let score = -((start as i32) * 1000 + (name.len() - query.len()) as i32);
                return Some(NameMatch {
                    tier: MatchTier::WordPrefix,
                    score,
                });
            }
        }
    }
    if let Some(at) = find_subslice(name, query) {
        return Some(NameMatch {
            tier: MatchTier::Substring,
            score: -(at as i32),
        });
    }
    None
}

/// Greedy subsequence scorer matching `NameMatcher.fuzzyScore` (+3 word start, +2 consecutive, -firstMatch).
pub fn fuzzy_score_folded(query: &[u8], name: &[u8]) -> Option<i32> {
    if query.is_empty() || name.len() < query.len() {
        return None;
    }
    let starts = WordStartMap::new(name);
    let mut qi = 0usize;
    let mut last_matched: isize = -2;
    let mut score: i32 = 0;
    let mut first_match: i32 = -1;
    for (ni, &b) in name.iter().enumerate() {
        if qi >= query.len() {
            break;
        }
        if b == query[qi] {
            if first_match < 0 {
                first_match = ni as i32;
            }
            if starts.contains(ni) {
                score += 3;
            }
            if (ni as isize) == last_matched + 1 {
                score += 2;
            }
            last_matched = ni as isize;
            qi += 1;
        }
    }
    if qi != query.len() {
        return None;
    }
    Some(score - first_match)
}

pub fn match_folded(query: &[u8], name: &[u8]) -> Option<NameMatch> {
    if let Some(cheap) = cheap_match_folded(query, name) {
        return Some(cheap);
    }
    fuzzy_score_folded(query, name).map(|score| NameMatch {
        tier: MatchTier::Fuzzy,
        score,
    })
}

/// Structure-of-Arrays flat UTF-8 filename pool. Keeps 100k+ folded names in a single contiguous
/// `Vec<u8>` buffer outside Swift ARC for cache-local scanning and zero pointer chasing.
#[derive(Default)]
pub struct SoANameArena {
    bytes: Vec<u8>,
    offsets: Vec<u32>,
    lengths: Vec<u16>,
    ids: Vec<u32>,
}

impl SoANameArena {
    pub fn with_capacity(entries: usize, avg_name_bytes: usize) -> Self {
        Self {
            bytes: Vec::with_capacity(entries.saturating_mul(avg_name_bytes)),
            offsets: Vec::with_capacity(entries),
            lengths: Vec::with_capacity(entries),
            ids: Vec::with_capacity(entries),
        }
    }

    pub fn clear(&mut self) {
        self.bytes.clear();
        self.offsets.clear();
        self.lengths.clear();
        self.ids.clear();
    }

    pub fn len(&self) -> usize {
        self.ids.len()
    }

    pub fn is_empty(&self) -> bool {
        self.ids.is_empty()
    }

    pub fn push_raw(&mut self, id: u32, raw_name: &str) {
        let start = self.bytes.len();
        fold_vietnamese_into(raw_name, &mut self.bytes);
        let written = (self.bytes.len() - start).min(u16::MAX as usize);
        self.bytes.truncate(start + written);
        self.offsets.push(start as u32);
        self.lengths.push(written as u16);
        self.ids.push(id);
    }

    pub fn push_folded(&mut self, id: u32, folded: &[u8]) {
        let start = self.bytes.len();
        let take = folded.len().min(u16::MAX as usize);
        self.bytes.extend_from_slice(&folded[..take]);
        self.offsets.push(start as u32);
        self.lengths.push(take as u16);
        self.ids.push(id);
    }

    #[inline]
    fn slice_at(&self, idx: usize) -> &[u8] {
        let start = self.offsets[idx] as usize;
        let end = start + (self.lengths[idx] as usize);
        &self.bytes[start..end]
    }

    /// Ranks all entries in the arena against `query_folded` using budgeted fuzzy fallback.
    pub fn rank(
        &self,
        query_folded: &[u8],
        limit: usize,
        fuzzy_budget: usize,
    ) -> (Vec<RankedHit>, bool) {
        if query_folded.is_empty() || limit == 0 || self.is_empty() {
            return (Vec::new(), false);
        }
        let mut scored: Vec<(usize, RankedHit)> = Vec::with_capacity(self.len().min(limit * 2));
        let mut fuzzy_tried = 0usize;
        let mut tier_ended = false;

        for idx in 0..self.len() {
            let name = self.slice_at(idx);
            let id = self.ids[idx];
            if let Some(m) = cheap_match_folded(query_folded, name) {
                scored.push((
                    idx,
                    RankedHit {
                        id,
                        tier: m.tier,
                        score: m.score,
                    },
                ));
                continue;
            }
            if fuzzy_tried >= fuzzy_budget {
                tier_ended = true;
                continue;
            }
            fuzzy_tried += 1;
            if let Some(fscore) = fuzzy_score_folded(query_folded, name) {
                scored.push((
                    idx,
                    RankedHit {
                        id,
                        tier: MatchTier::Fuzzy,
                        score: fscore,
                    },
                ));
            }
        }

        scored.sort_by(|(ia, a), (ib, b)| {
            a.tier
                .cmp(&b.tier)
                .then_with(|| b.score.cmp(&a.score))
                .then_with(|| natural_compare(self.slice_at(*ia), self.slice_at(*ib)))
        });

        if scored.len() > limit {
            scored.truncate(limit);
        }
        (scored.into_iter().map(|(_, hit)| hit).collect(), tier_ended)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn folds_vietnamese_nfc_and_nfd_identically() {
        let nfc = "Báo cáo Đề án Ước tính Hợp đồng.pdf";
        let nfd = "Ba\u{0301}o ca\u{0301}o \u{0110}e\u{0302}\u{0300} a\u{0301}n U\u{031B}o\u{031B}\u{0301}c ti\u{0301}nh Ho\u{031B}\u{0323}p \u{0111}o\u{0302}\u{0300}ng.pdf";
        assert_eq!(fold_vietnamese(nfc), b"bao cao de an uoc tinh hop dong.pdf");
        assert_eq!(fold_vietnamese(nfd), b"bao cao de an uoc tinh hop dong.pdf");
    }

    #[test]
    fn natural_compare_orders_numbers_by_magnitude() {
        assert_eq!(natural_compare(b"file2.txt", b"file10.txt"), Ordering::Less);
        assert_eq!(natural_compare(b"file02.txt", b"file2.txt"), Ordering::Equal);
        assert_eq!(natural_compare(b"10_intro", b"a_intro"), Ordering::Less);
    }

    #[test]
    fn tiered_matcher_matches_swift_contract() {
        let name = fold_vietnamese("report_v2.pdf");
        assert_eq!(match_folded(b"", &name), None);
        assert_eq!(
            match_folded(b"report_v2.pdf", &name),
            Some(NameMatch {
                tier: MatchTier::Exact,
                score: 0
            })
        );
        assert_eq!(
            match_folded(b"rep", &name).map(|m| m.tier),
            Some(MatchTier::Prefix)
        );
        assert_eq!(
            match_folded(b"v2", &name).map(|m| m.tier),
            Some(MatchTier::WordPrefix)
        );
        assert_eq!(
            match_folded(b"2", &name).map(|m| m.tier),
            Some(MatchTier::WordPrefix)
        );
        assert_eq!(
            match_folded(b"port", &name).map(|m| m.tier),
            Some(MatchTier::Substring)
        );
        assert_eq!(
            match_folded(b"rpv", &name).map(|m| m.tier),
            Some(MatchTier::Fuzzy)
        );
    }

    #[test]
    fn soa_arena_ranks_and_enforces_fuzzy_budget() {
        let mut arena = SoANameArena::with_capacity(8, 16);
        arena.push_raw(10, "x_y_z_1.txt");
        arena.push_raw(20, "x_y_z_2.txt");
        arena.push_raw(30, "yz_prefix.txt");
        arena.push_raw(40, "x_y_z_3.txt");

        let (hits, ended) = arena.rank(b"yz", 10, 2);
        assert!(ended);
        assert_eq!(hits.len(), 3);
        assert_eq!(hits[0].id, 30); // prefix beats fuzzy
        assert_eq!(hits[0].tier, MatchTier::Prefix);
    }
}
