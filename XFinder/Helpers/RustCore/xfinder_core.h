#ifndef XFINDER_CORE_H
#define XFINDER_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct XfByteBuf {
    uint8_t * _Nullable ptr;
    size_t len;
    size_t cap;
} XfByteBuf;

typedef struct XfNoiseSession XfNoiseSession;

void xf_buf_free(XfByteBuf buf);

/// Static NUL-terminated version string of `libxfinder_core`.
const char * _Nonnull xf_core_version(void);

/// Total number of compiled localization entries residing in `__TEXT,__const`.
size_t xf_l10n_entry_count(void);

/// Zero-allocation English lookup for a UTF-8 Vietnamese key slice.
bool xf_l10n_lookup_en(
    const uint8_t * _Nullable vi_ptr,
    size_t vi_len,
    const uint8_t * _Nullable * _Nonnull out_ptr,
    size_t * _Nonnull out_len
);

// --- DeviceHub Rust Core (`xf-devicehub`) ---

bool xf_dh_x25519_pubkey(
    const uint8_t * _Nonnull secret_32,
    uint8_t * _Nonnull out_pub_32
);

bool xf_dh_device_id(
    const uint8_t * _Nonnull pubkey_32,
    uint8_t * _Nonnull out_ascii_16
);

bool xf_dh_sha256(
    const uint8_t * _Nullable data_ptr,
    size_t data_len,
    uint8_t * _Nonnull out_32
);

bool xf_dh_sas_six_digits(
    const uint8_t * _Nonnull handshake_hash_32,
    const uint8_t * _Nonnull req_nonce_16,
    const uint8_t * _Nonnull ans_nonce_16,
    uint8_t * _Nonnull out_ascii_6
);

bool xf_dh_verify_sas_commitment(
    const uint8_t * _Nullable revealed_ptr,
    size_t revealed_len,
    const uint8_t * _Nullable commit_ptr,
    size_t commit_len
);

bool xf_dh_offer_proof(
    const uint8_t * _Nonnull secret_16,
    const uint8_t * _Nonnull handshake_hash_32,
    bool is_response,
    uint8_t * _Nonnull out_mac_32
);

bool xf_dh_verify_offer_proof(
    const uint8_t * _Nonnull secret_16,
    const uint8_t * _Nonnull handshake_hash_32,
    bool is_response,
    const uint8_t * _Nullable proof_ptr,
    size_t proof_len
);

XfNoiseSession * _Nullable xf_noise_new(
    bool is_initiator,
    const uint8_t * _Nonnull static_priv_32,
    const uint8_t * _Nonnull ephemeral_priv_32
);

void xf_noise_free(XfNoiseSession * _Nullable session);

bool xf_noise_write_handshake(
    XfNoiseSession * _Nonnull session,
    XfByteBuf * _Nonnull out_frame
);

bool xf_noise_read_handshake(
    XfNoiseSession * _Nonnull session,
    const uint8_t * _Nullable record_ptr,
    size_t record_len
);

bool xf_noise_is_transport(const XfNoiseSession * _Nullable session);

bool xf_noise_remote_pubkey(
    const XfNoiseSession * _Nonnull session,
    uint8_t * _Nonnull out_pub_32
);

bool xf_noise_handshake_hash(
    const XfNoiseSession * _Nonnull session,
    uint8_t * _Nonnull out_hash_32
);

bool xf_noise_seal_envelope(
    XfNoiseSession * _Nonnull session,
    const uint8_t * _Nullable env_ptr,
    size_t env_len,
    bool paired,
    XfByteBuf * _Nonnull out_tcp_bytes
);

bool xf_noise_feed_transport_record(
    XfNoiseSession * _Nonnull session,
    const uint8_t * _Nullable record_ptr,
    size_t record_len,
    bool paired
);

bool xf_noise_pop_envelope(
    XfNoiseSession * _Nonnull session,
    XfByteBuf * _Nonnull out_env
);

bool xf_dh_encode_udp_announce(
    const uint8_t * _Nullable id_ptr,
    size_t id_len,
    const uint8_t * _Nullable name_ptr,
    size_t name_len,
    uint32_t platform,
    uint32_t form_factor,
    uint32_t port,
    bool is_reply,
    XfByteBuf * _Nonnull out_pkt
);

bool xf_dh_decode_udp_announce_json(
    const uint8_t * _Nullable pkt_ptr,
    size_t pkt_len,
    XfByteBuf * _Nonnull out_json
);

bool xf_dh_make_pair_uri(
    const uint8_t * _Nullable id_ptr,
    size_t id_len,
    const uint8_t * _Nullable name_ptr,
    size_t name_len,
    const uint8_t * _Nullable host_ptr,
    size_t host_len,
    uint32_t port,
    const uint8_t * _Nonnull pubkey_32,
    const uint8_t * _Nonnull secret_16,
    uint64_t expires_at_ms,
    XfByteBuf * _Nonnull out_uri
);

bool xf_dh_parse_pair_uri_json(
    const uint8_t * _Nullable uri_ptr,
    size_t uri_len,
    XfByteBuf * _Nonnull out_json
);

bool xf_dh_sanitize_drop_path(
    const uint8_t * _Nullable folder_ptr,
    size_t folder_len,
    const uint8_t * _Nullable name_ptr,
    size_t name_len,
    XfByteBuf * _Nonnull out_rel_path
);

bool xf_dh_wol_magic_packet(
    const uint8_t * _Nullable mac_ptr,
    size_t mac_len,
    uint8_t * _Nonnull out_102
);

bool xf_dh_is_safe_handoff_uri(
    const uint8_t * _Nullable uri_ptr,
    size_t uri_len
);

bool xf_dh_extract_otp(
    const uint8_t * _Nullable title_ptr,
    size_t title_len,
    const uint8_t * _Nullable body_ptr,
    size_t body_len,
    XfByteBuf * _Nonnull out_code
);

bool xf_dh_is_vpn_hijacking_lan(
    const uint8_t * _Nullable ip_ptr,
    size_t ip_len,
    const uint8_t * _Nullable iface_ptr,
    size_t iface_len
);

bool xf_dh_anonymize_ipv4(
    const uint8_t * _Nullable ip_ptr,
    size_t ip_len,
    XfByteBuf * _Nonnull out_ip
);

// --- File Browser SoA Index & Matcher (`xf-fs-index`) ---

typedef struct XfFsArena XfFsArena;

typedef struct XfFsRankedHit {
    uint32_t id;
    uint8_t tier;
    int32_t score;
} XfFsRankedHit;

bool xf_fs_fold_utf8(
    const uint8_t * _Nullable in_ptr,
    size_t in_len,
    XfByteBuf * _Nonnull out_folded
);

int32_t xf_fs_natural_compare(
    const uint8_t * _Nullable a_ptr,
    size_t a_len,
    const uint8_t * _Nullable b_ptr,
    size_t b_len
);

bool xf_fs_match_folded(
    const uint8_t * _Nullable query_ptr,
    size_t query_len,
    const uint8_t * _Nullable name_ptr,
    size_t name_len,
    uint8_t * _Nonnull out_tier,
    int32_t * _Nonnull out_score
);

bool xf_fs_cheap_match_folded(
    const uint8_t * _Nullable query_ptr,
    size_t query_len,
    const uint8_t * _Nullable name_ptr,
    size_t name_len,
    uint8_t * _Nonnull out_tier,
    int32_t * _Nonnull out_score
);

bool xf_fs_fuzzy_score_folded(
    const uint8_t * _Nullable query_ptr,
    size_t query_len,
    const uint8_t * _Nullable name_ptr,
    size_t name_len,
    int32_t * _Nonnull out_score
);

XfFsArena * _Nonnull xf_fs_arena_new(size_t capacity, size_t avg_name_bytes);
void xf_fs_arena_free(XfFsArena * _Nullable arena);
void xf_fs_arena_clear(XfFsArena * _Nullable arena);
void xf_fs_arena_push_raw(
    XfFsArena * _Nonnull arena,
    uint32_t id,
    const uint8_t * _Nullable name_ptr,
    size_t name_len
);
size_t xf_fs_arena_rank(
    const XfFsArena * _Nonnull arena,
    const uint8_t * _Nullable query_folded_ptr,
    size_t query_folded_len,
    size_t limit,
    size_t fuzzy_budget,
    XfFsRankedHit * _Nullable out_hits_ptr,
    size_t out_hits_cap,
    bool * _Nonnull out_tier_ended
);

// --- Clipboard & State Engine (`xf-state`) ---

bool xf_clip_looks_like_credit_card(
    const uint8_t * _Nullable text_ptr,
    size_t text_len
);

uint8_t xf_clip_classify_text(
    const uint8_t * _Nullable text_ptr,
    size_t text_len
);

bool xf_clip_matches_query(
    const uint8_t * _Nullable query_ptr,
    size_t query_len,
    const uint8_t * _Nullable snippet_ptr,
    size_t snippet_len,
    const uint8_t * _Nullable ocr_ptr,
    size_t ocr_len,
    const uint8_t * _Nullable title_ptr,
    size_t title_len
);

bool xf_url_clean(
    const uint8_t * _Nullable url_ptr,
    size_t url_len,
    XfByteBuf * _Nonnull out_cleaned,
    XfByteBuf * _Nonnull out_removed_nl,
    XfByteBuf * _Nonnull out_host
);

// --- Archive Central Directory Engine (`xf-archive`) ---

/// Returns 0 = ready (`out_cd_offset`, `out_cd_size`), 1 = needs 56-byte ZIP64 EOCD at `out_zip64_eocd_offset`,
/// 2 = not a zip / unsupported / damaged.
uint8_t xf_archive_locate_zip_cd(
    const uint8_t * _Nullable tail_ptr,
    size_t tail_len,
    uint64_t file_size,
    uint64_t * _Nonnull out_cd_offset,
    uint64_t * _Nonnull out_cd_size,
    uint64_t * _Nonnull out_zip64_eocd_offset
);

bool xf_archive_resolve_zip64_eocd(
    const uint8_t * _Nullable rec56_ptr,
    size_t rec56_len,
    uint64_t file_size,
    uint64_t * _Nonnull out_cd_offset,
    uint64_t * _Nonnull out_cd_size
);

/// Status codes:
/// 0 = OK (`out_buf` contains packed binary TOC records)
/// 1 = Contains Unix symlinks (fall back to libarchive to read link target payloads)
/// 2 = Encrypted (`out_buf` holds UTF-8 entry name)
/// 3 = TooManyEntries (`out_count` holds exceeded entry count)
/// 4 = Damaged
uint8_t xf_archive_parse_zip_cd(
    const uint8_t * _Nullable cd_ptr,
    size_t cd_len,
    size_t max_entries,
    XfByteBuf * _Nonnull out_buf,
    size_t * _Nonnull out_count
);

// --- AI Agent JSONL & Timestamp Scanner (`xf-agents`) ---

bool xf_agent_parse_iso8601_ms(
    const uint8_t * _Nullable ts_ptr,
    size_t ts_len,
    int64_t * _Nonnull out_epoch_ms
);

bool xf_agent_parse_claude_line(
    const uint8_t * _Nullable line_ptr,
    size_t line_len,
    XfByteBuf * _Nonnull out_key,
    int64_t * _Nonnull out_epoch_ms,
    int64_t * _Nonnull out_input,
    int64_t * _Nonnull out_output,
    int64_t * _Nonnull out_cache_read,
    int64_t * _Nonnull out_cache_create
);

bool xf_agent_parse_antigravity_step(
    const uint8_t * _Nullable line_ptr,
    size_t line_len,
    const uint8_t * _Nullable conv_ptr,
    size_t conv_len,
    XfByteBuf * _Nonnull out_key,
    int64_t * _Nonnull out_epoch_ms,
    int64_t * _Nonnull out_input,
    int64_t * _Nonnull out_output,
    int64_t * _Nonnull out_cache_read
);

bool xf_agent_parse_codex_tokens(
    const uint8_t * _Nullable line_ptr,
    size_t line_len,
    int64_t * _Nonnull out_epoch_ms,
    int64_t * _Nonnull out_fresh_input,
    int64_t * _Nonnull out_output
);

bool xf_agent_parse_codex_limits(
    const uint8_t * _Nullable line_ptr,
    size_t line_len,
    int64_t * _Nonnull out_observed_ms,
    bool * _Nonnull out_has_primary,
    double * _Nonnull out_p_used,
    int64_t * _Nonnull out_p_mins,
    double * _Nonnull out_p_reset,
    bool * _Nonnull out_has_secondary,
    double * _Nonnull out_s_used,
    int64_t * _Nonnull out_s_mins,
    double * _Nonnull out_s_reset,
    XfByteBuf * _Nonnull out_plan
);

// --- Safe Arithmetic (`xf-state`) ---

/// Status codes: 0=OK, 1=Empty, 2=TooLong, 3=TooDeep, 4=Unexpected(`*out_err_scalar`),
/// 5=UnexpectedEnd, 6=DivisionByZero, 7=NotFinite
uint8_t xf_math_eval(
    const uint8_t * _Nullable expr_ptr,
    size_t expr_len,
    double * _Nonnull out_value,
    uint32_t * _Nonnull out_err_scalar
);

// --- FolderSync Validator & Schedule (`xf-sync-diff`) ---

/// Verdict codes: 0=Valid, 1=EmptyOrRelative, 2=SameDirectory, 3=DestInsideSource,
/// 4=SourceInsideDest, 5=ProtectedSystemRoot
uint8_t xf_sync_validate_pair(
    const uint8_t * _Nullable src_ptr,
    size_t src_len,
    const uint8_t * _Nullable dst_ptr,
    size_t dst_len
);

bool xf_sync_should_run_daily(
    bool daily_enabled,
    int32_t target_hour,
    int32_t current_hour,
    int32_t current_day_key,
    int32_t last_run_day_key
);

// --- Storage Tree & Treemap Engine (`xf-storage-scan`) ---

typedef struct XfStorageSession XfStorageSession;

typedef struct XfTreemapRect {
    size_t index;
    double x;
    double y;
    double w;
    double h;
} XfTreemapRect;

XfStorageSession * _Nonnull xf_storage_session_new(
    const uint8_t * _Nullable root_name_ptr,
    size_t root_name_len,
    size_t node_limit,
    size_t largest_limit
);

void xf_storage_session_free(XfStorageSession * _Nullable session);

void xf_storage_session_visit_only(XfStorageSession * _Nonnull session);
void xf_storage_session_mark_skipped_current(XfStorageSession * _Nonnull session);
void xf_storage_session_skip_with_tree(XfStorageSession * _Nonnull session);

void xf_storage_session_add_dir(
    XfStorageSession * _Nonnull session,
    const uint8_t * _Nullable rel_path_ptr,
    size_t rel_path_len,
    bool skipped
);

void xf_storage_session_add_file(
    XfStorageSession * _Nonnull session,
    const uint8_t * _Nullable name_ptr,
    size_t name_len,
    const uint8_t * _Nullable rel_path_ptr,
    size_t rel_path_len,
    int64_t logical_size,
    bool has_hard_link,
    uint64_t dev,
    uint64_t ino
);

void xf_storage_session_counters(
    const XfStorageSession * _Nonnull session,
    size_t * _Nonnull out_visited,
    size_t * _Nonnull out_files,
    size_t * _Nonnull out_skipped
);

bool xf_storage_session_finish(
    XfStorageSession * _Nonnull session,
    XfByteBuf * _Nonnull out_packed
);

size_t xf_storage_squarify(
    const uint64_t * _Nullable weights_ptr,
    size_t weights_len,
    double x,
    double y,
    double w,
    double h,
    XfTreemapRect * _Nullable out_rects_ptr,
    size_t out_rects_cap
);

#ifdef __cplusplus
}
#endif

#endif /* XFINDER_CORE_H */
