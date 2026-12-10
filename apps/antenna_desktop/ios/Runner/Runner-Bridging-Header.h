#import "GeneratedPluginRegistrant.h"
#include <stdint.h>

// The embedded core's C ABI (crates/antenna-mobile/src/ffi.rs) that the Swift side calls itself; the Dart side looks
// up the rest at run time. D-164: the device key before the core starts, and parking in the background.
int32_t antenna_mobile_device_key(const uint8_t *key, int64_t len);
// D-170: the PIN's device secret, at start and again when the app comes to the front.
int32_t antenna_mobile_pin_secret(const uint8_t *secret, int64_t len);
int32_t antenna_mobile_park(void);
int32_t antenna_mobile_park_within(int64_t limit_ms);
int32_t antenna_mobile_release(void);
int32_t antenna_mobile_resume(void);
// D-209: a call's VoIP push reads the mailboxes as the Notification Service Extension does (AntennaShared.swift), while
// the app's own node is parked or not running.
int64_t antenna_nse_run(const char *data_dir, const uint8_t *key, int64_t key_len, int32_t preview,
                        int64_t deadline_ms, uint8_t **out);
// D-164 as amended 2026-12-06: the unlock key, while the phone is unlocked (NULL and 0: the phone locked); and the same
// key for the next mailbox run.
int32_t antenna_mobile_unlock_key(const uint8_t *key, int64_t len);
int32_t antenna_nse_unlock_key(const uint8_t *key, int64_t len);
void antenna_mobile_free(uint8_t *bytes, int64_t len);
