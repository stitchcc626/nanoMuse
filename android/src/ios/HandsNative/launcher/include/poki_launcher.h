// nanoMuse Hands native launcher: trimmed from PokiLauncher (JosssphZhou/poki, AGPL-3.0).
// On-device pairing (iOS 27) and mounting the developer disk image over the loopback 10.7.0.1.
// Every string passed in is UTF-8 and only read during the call; event strings are valid only
// during the callback, which runs on a launcher thread.
#ifndef POKI_LAUNCHER_H
#define POKI_LAUNCHER_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct PokiPairing PokiPairing;
typedef void (*poki_event_cb)(void *context, const char *event_json);

// config_json: {"host_name": "nanoMuse", "out_path": "...", "identity_path": "..."}
// Events: {"event": "advertise", "service_type": "_remotepairing-pairable-host._tcp", "instance": "...",
//   "port": n, "txt": {...}} (publish it with Bonjour), {"event": "pin", "pin": "123456"},
//   {"event": "paired", "path": "..."}, {"event": "failed", "detail": "..."}
PokiPairing *poki_pair_start(const char *config_json, poki_event_cb cb, void *context);
void poki_pair_cancel(PokiPairing *pairing);

// The phone's remote pairing port, as found in Bonjour (_remotepairing._tcp): iOS moves the service
// off 49152 when it starts it again. 0 means 49152.
void poki_set_remote_pairing_port(uint16_t port);
void poki_set_pairing_port_search(bool searching);

// config_json: {"device_address": "10.7.0.1", "pairing_file": "...", "host_name": "nanoMuse", "ddi_dir": "..."}
// Blocks until the loopback tunnel is up, the pairing is verified, and the developer disk image is
// mounted (or already mounted). Returns a malloc'd JSON string, free it with poki_string_free:
// {"ok": true, "pairing": "remote|lockdown", "ios": "...", "mounted": bool}
// {"ok": false, "code": "...", "detail": "...", "fix": "..."}
char *poki_ddi_prepare(const char *config_json);
void poki_string_free(char *text);

#ifdef __cplusplus
}
#endif

#endif
