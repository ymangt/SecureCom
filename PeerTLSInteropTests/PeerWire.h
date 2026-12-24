#ifndef SC_PEER_WIRE_H
#define SC_PEER_WIRE_H
#include <stdint.h>
#include <string.h>

// Observe complete, decrypted TLS handshake messages only in the isolated test
// target. Compare in place and retain counters, never a copy of the transcript.
typedef struct {
    unsigned certificates, signatures, finished, alerts;
    int invalid;
} SCWire;

static size_t u24(const uint8_t *b) {
    return ((size_t)b[0] << 16) | ((size_t)b[1] << 8) | b[2];
}

static void observe(SCWire *w, const uint8_t *pin, int writing, int type,
                    const void *bytes, size_t n) {
    const uint8_t *m = bytes;
    if (type == 21) { ++w->alerts; return; }
    if (writing || type != 22) return;
    if (n < 4 || u24(m+1) != n-4) { w->invalid = 1; return; }
    switch (m[0]) {
    case 11: // Certificate: empty request context and exactly one pinned DER SPKI.
        if (++w->certificates != 1 || n < 13+1974 || m[4] != 0 ||
            u24(m+5) != n-8 || u24(m+8) != 1974 || memcmp(m+11, pin, 1974) ||
            (size_t)m[1985]*256 + m[1986] != n-1987) w->invalid = 1;
        break;
    case 15: // CertificateVerify: mldsa65, fixed-length signature.
        if (++w->signatures != 1 || n != 8+3309 || m[4] != 9 || m[5] != 5 ||
            m[6]*256 + m[7] != 3309) w->invalid = 1;
        break;
    case 20: ++w->finished; break;
    case 4: w->invalid = 1; break; // NewSessionTicket is outside this profile.
    }
}

static int observed(const SCWire *w) {
    return !w->invalid && w->certificates == 1 && w->signatures == 1 && w->finished == 1;
}
#endif
