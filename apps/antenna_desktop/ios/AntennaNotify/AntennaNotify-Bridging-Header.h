// SPDX-License-Identifier: AGPL-3.0-only
// The core's C ABI the Notification Service Extension uses (crates/antenna-mobile/src/ffi.rs, D-164): one run, and
// freeing the report it hands back.
#include <stdint.h>

int64_t antenna_nse_run(const char *data_dir, const uint8_t *key, int64_t key_len, int32_t preview,
                        int64_t deadline_ms, uint8_t **out);
// D-164 as amended 2026-12-06: the unlock key for the run, when the keychain gives it (the phone is unlocked).
int32_t antenna_nse_unlock_key(const uint8_t *key, int64_t len);
void antenna_mobile_free(uint8_t *bytes, int64_t len);
