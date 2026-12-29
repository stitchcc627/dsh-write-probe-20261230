// PocketFish Lab launcher C ABI (Rust static lib, launcher/src/lib.rs).
#ifndef PhoneLauncherBridge_h
#define PhoneLauncherBridge_h

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*pf_launcher_callback)(const char *status_json, void *ctx);

/// Start pairing -> tunnel -> DDI -> testmanagerd Runner launch + keep-alive.
/// config_json: see LauncherConfig in launcher/src/lib.rs. Returns 0 on accept.
int32_t pf_launcher_start(const char *config_json, pf_launcher_callback callback, void *ctx);
void pf_launcher_stop(void);
/// Latest status JSON (caller frees with pf_launcher_free_string).
char *pf_launcher_status_json(void);
void pf_launcher_free_string(char *ptr);

#ifdef __cplusplus
}
#endif

#endif
