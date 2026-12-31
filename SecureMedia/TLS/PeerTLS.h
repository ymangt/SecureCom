#ifndef SC_PEER_TLS_H
#define SC_PEER_TLS_H
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Private TLS bridge. Connections are one-shot and confined to their owner.
typedef struct SCPeer SCPeer;
#ifdef SC_PEER_TEST
enum SCFixture { SC_NORMAL, SC_NO_KEY, SC_OTHER_GROUP, SC_OTHER_SIGNATURE, SC_OTHER_ALPN,
                 SC_NO_VERIFIER, SC_X509, SC_OTHER_CIPHER, SC_TLS12 };
#endif
enum SCState { SC_FAILED = -1, SC_NEW, SC_HANDSHAKE, SC_VERIFIED, SC_PEER_ENDED, SC_ENDED };
SCPeer *sc_create(void);
void sc_free(SCPeer *p);
int sc_public(SCPeer *p, uint8_t *der, size_t len);
#ifdef SC_PEER_TEST
int sc_start(SCPeer *p, int client, const uint8_t *pin, size_t len, enum SCFixture fixture);
#else
int sc_start(SCPeer *p, int client, const uint8_t *pin, size_t len, unsigned slot,
             const uint8_t *transcript, size_t count);
#endif
enum SCState sc_state(const SCPeer *p);
int sc_step(SCPeer *p);
int sc_receive(SCPeer *p, const uint8_t *bytes, size_t len);
int sc_drain(SCPeer *p, uint8_t *bytes, size_t capacity);
int sc_send_control(SCPeer *p, const uint8_t *bytes, size_t len);
int sc_shutdown(SCPeer *p);
// Positive length, 0 for more input, -2 for authenticated close_notify, -1 for failure.
int sc_read_control(SCPeer *p, uint8_t *bytes, size_t capacity);
#ifdef SC_PEER_TEST
// Compare inside the harness. No raw exporter or digest crosses the bridge.
int sc_compare(SCPeer *a, SCPeer *b, const uint8_t *g, const uint8_t *next, size_t len);
int sc_distinct(SCPeer *a, SCPeer *b, const uint8_t *g, size_t len);
unsigned long sc_reason(const SCPeer *p);
#endif
#ifdef __cplusplus
}
#endif
#endif
