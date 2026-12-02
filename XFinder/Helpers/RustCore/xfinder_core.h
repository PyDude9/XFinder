#ifndef XFINDER_CORE_H
#define XFINDER_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Static NUL-terminated version string of `libxfinder_core`.
const char * _Nonnull xf_core_version(void);

/// Total number of compiled localization entries residing in `__TEXT,__const`.
size_t xf_l10n_entry_count(void);

/// Zero-allocation English lookup for a UTF-8 Vietnamese key slice.
/// Returns `true` when found and writes static UTF-8 pointer + byte length to `out_ptr` / `out_len`.
bool xf_l10n_lookup_en(
    const uint8_t * _Nullable vi_ptr,
    size_t vi_len,
    const uint8_t * _Nullable * _Nonnull out_ptr,
    size_t * _Nonnull out_len
);

#ifdef __cplusplus
}
#endif

#endif /* XFINDER_CORE_H */
