// SPDX-License-Identifier: AGPL-3.0-only
// The embedded core's C ABI (crates/antenna-mobile/src/ffi.rs, D-152, D-164, D-170, D-210), the native app's bridging
// header: every Swift file of the app calls it directly, the shared Swift of the Flutter Runner (AntennaShared.swift,
// AntennaPin.swift, AntennaPaths.swift) included. Keep it equal to ffi.rs's own list.
#include <stdint.h>

/// The core's bytes for connection `conn`; `(conn, NULL, 0)` once at its end. Runs on a core thread; every non-NULL
/// `bytes` goes back to `antenna_mobile_free` once.
typedef void (*antenna_on_data)(int64_t conn, uint8_t *bytes, int64_t len);

int32_t antenna_mobile_start(const char *data_dir, const char *links_dir, const char *relay, const char *bind_ip,
                             antenna_on_data cb);
int64_t antenna_mobile_open(void);
int32_t antenna_mobile_write(int64_t conn, const uint8_t *bytes, int64_t len);
void antenna_mobile_close(int64_t conn);
void antenna_mobile_free(uint8_t *bytes, int64_t len);
int32_t antenna_mobile_stop(void);
int64_t antenna_mobile_last_error(uint8_t *buf, int64_t cap);
int32_t antenna_mobile_device_key(const uint8_t *key, int64_t len);
int32_t antenna_mobile_pin_secret(const uint8_t *secret, int64_t len);
int32_t antenna_mobile_unlock_key(const uint8_t *key, int64_t len);
int32_t antenna_mobile_park(void);
int32_t antenna_mobile_park_within(int64_t limit_ms);
int32_t antenna_mobile_release(void);
int32_t antenna_mobile_resume(void);
int64_t antenna_mobile_group_call_key(const char *group, uint64_t epoch, uint32_t index, uint64_t ctx, uint8_t *out,
                                      int64_t cap);
int64_t antenna_nse_run(const char *data_dir, const uint8_t *key, int64_t key_len, int32_t preview,
                        int64_t deadline_ms, uint8_t **out);
int32_t antenna_nse_unlock_key(const uint8_t *key, int64_t len);
