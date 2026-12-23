//
//  mac_adi.h
//  Union: Apple's Mac CoreADI (x86_64, from iTunes 12.8.3) under Unicorn.
//
#ifndef UNION_MAC_ADI_H
#define UNION_MAC_ADI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Every call returns 0 on success, or a negative ADI / loader error, and puts
// malloc'd JSON in *out_json ({"error": ...} on failure). `store_dir` holds the
// provisioning files of one identity; `host_uuid` is its 16-byte host UUID.

#define MAC_ADI_ERR_LOAD            (-2)
#define MAC_ADI_ERR_NOT_PROVISIONED (-45061)

/// {"X-Apple-I-MD", "X-Apple-I-MD-M", "X-Apple-I-MD-RINFO"}
int32_t mac_adi_headers(const char *library, const char *store_dir, const uint8_t *host_uuid, char **out_json);

/// {"cpim_base64", "session"}; finish with mac_adi_provision_end and nothing in between.
int32_t mac_adi_provision_start(const char *library, const char *store_dir, const uint8_t *host_uuid,
                                const uint8_t *spim, uint32_t spim_len, char **out_json);

int32_t mac_adi_provision_end(const char *store_dir, uint32_t session,
                              const uint8_t *ptm, uint32_t ptm_len,
                              const uint8_t *tk, uint32_t tk_len,
                              uint64_t routing, char **out_json);

/// Throws the emulator away (and any provisioning in progress).
void mac_adi_reset(void);

#ifdef __cplusplus
}
#endif

#endif
