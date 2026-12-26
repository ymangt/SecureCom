#pragma once
#include "../TLS/PeerTLS.h"

#ifdef __cplusplus
extern "C" {
#endif
typedef struct SCMedia SCMedia;
SCMedia *sc_install(SCPeer *p, uint32_t generation, const uint8_t *context, size_t count,
                    const uint8_t *recovery, size_t size, uint64_t expires_ns);
// Called synchronously inside sc_install. Never retain the caller's buffers.
__attribute__((visibility("hidden")))
SCMedia *sc_media_create(const uint8_t local[32], const uint8_t remote[32],
                         unsigned slot, uint64_t expires_ns);
#ifdef __cplusplus
}
#endif
