#ifndef SC_PEER_TLS_H
#define SC_PEER_TLS_H
#include <stddef.h>
#include <stdint.h>

// Isolated test bridge. Connections are one-shot and confined to their owner.
typedef struct SCPeer SCPeer;
enum SCFixture { SC_NORMAL, SC_NO_KEY, SC_OTHER_GROUP, SC_OTHER_SIGNATURE, SC_OTHER_ALPN,
                 SC_NO_VERIFIER, SC_X509, SC_OTHER_CIPHER, SC_TLS12 };
enum SCState { SC_FAILED = -1, SC_NEW, SC_HANDSHAKE, SC_VERIFIED };
SCPeer *sc_create(void);
void sc_free(SCPeer *p);
int sc_public(SCPeer *p, uint8_t *der, size_t len);
int sc_start(SCPeer *p, int client, const uint8_t *pin, size_t len, enum SCFixture fixture);
enum SCState sc_state(const SCPeer *p);
int sc_step(SCPeer *p);
int sc_receive(SCPeer *p, const uint8_t *bytes, size_t len);
int sc_drain(SCPeer *p, uint8_t *bytes, size_t capacity);
int sc_send_control(SCPeer *p, const uint8_t *bytes, size_t len);
int sc_read_control(SCPeer *p, uint8_t *bytes, size_t capacity);
// Compare inside the harness. No raw exporter or digest crosses the bridge.
int sc_compare(SCPeer *a, SCPeer *b, const uint8_t *g, const uint8_t *next, size_t len);
int sc_distinct(SCPeer *a, SCPeer *b, const uint8_t *g, size_t len);
unsigned long sc_reason(const SCPeer *p);
#endif
