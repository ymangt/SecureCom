#include "PeerTLS.h"
#include "PeerWire.h"
#include <openssl/ssl.h>
#include <openssl/err.h>
#include <string.h>

#if OPENSSL_VERSION_MAJOR != 3 || OPENSSL_VERSION_MINOR != 5 || OPENSSL_VERSION_PATCH != 10
#error "Review the peer fixture and library pin together"
#endif

enum { SPKI = 1974, CHUNK = 8192, LIMIT = CHUNK * 8, CONTROL = 514 };
static const unsigned char alpn[] = "\x10securecom-call/3";
static const unsigned char rpk = TLSEXT_cert_type_rpk;
struct SCPeer {
    SSL *ssl;
    EVP_PKEY *key;
    unsigned char pin[SPKI];
    int checks;
    SCWire wire;
    int offered_psk, offered_early;
    unsigned long reason;
    enum SCState state;
};

static int fail(SCPeer *p) {
    if (p && p->state != SC_FAILED) {
        p->state = SC_FAILED;
        p->reason = ERR_GET_REASON(ERR_peek_last_error());
    }
    return 0;
}

SCPeer *sc_create(void) {
    SCPeer *p = OPENSSL_zalloc(sizeof(*p));
    if (p && !(p->key = EVP_PKEY_Q_keygen(NULL, NULL, "ML-DSA-65"))) {
        sc_free(p);
        return NULL;
    }
    return p;
}

void sc_free(SCPeer *p) {
    if (!p) return;
    SSL_free(p->ssl);
    EVP_PKEY_free(p->key);
    OPENSSL_clear_free(p, sizeof(*p));
}

enum SCState sc_state(const SCPeer *p) { return p ? p->state : SC_FAILED; }
unsigned long sc_reason(const SCPeer *p) { return p ? p->reason : 0; }

static int encode(EVP_PKEY *key, unsigned char *der) {
    return key && EVP_PKEY_is_a(key, "ML-DSA-65") && i2d_PUBKEY(key, NULL) == SPKI
        && i2d_PUBKEY(key, &der) == SPKI;
}

int sc_public(SCPeer *p, uint8_t *der, size_t len) {
    return sc_state(p) == SC_NEW && der && len == SPKI && encode(p->key, der);
}

static int pinned(const SCPeer *p, EVP_PKEY *key) {
    unsigned char der[SPKI];
    return encode(key, der) && CRYPTO_memcmp(p->pin, der, SPKI) == 0;
}

static int verify_pin(X509_STORE_CTX *store, void *arg) {
    SCPeer *p = arg;
    int ok = p->state == SC_HANDSHAKE && ++p->checks == 1
        && X509_STORE_CTX_get_ex_data(store, SSL_get_ex_data_X509_STORE_CTX_idx()) == p->ssl
        && pinned(p, X509_STORE_CTX_get0_rpk(store));
    X509_STORE_CTX_set_error(store, ok ? X509_V_OK : X509_V_ERR_APPLICATION_VERIFICATION);
    return ok;
}

static int select_alpn(SSL *ssl, const unsigned char **out, unsigned char *len,
                       const unsigned char *in, unsigned int size, void *arg) {
    (void)ssl; (void)arg;
    if (size != sizeof(alpn)-1 || memcmp(in, alpn, size)) return SSL_TLSEXT_ERR_ALERT_FATAL;
    *out = in+1;
    *len = in[0];
    return SSL_TLSEXT_ERR_OK;
}

static void inspect(int writing, int version, int type, const void *bytes, size_t n,
                    SSL *ssl, void *arg) {
    (void)version; (void)ssl;
    SCPeer *p = arg;
    observe(&p->wire, p->pin, writing, type, bytes, n);
}

// A server can otherwise ignore an offered PSK and negotiate a full handshake.
// The fixture requires a new connection with no resumption or 0-RTT offer.
static int fresh_only(SSL *ssl, int *alert, void *arg) {
    SCPeer *p = arg;
    const unsigned char *ext = NULL;
    size_t size = 0;
    p->offered_psk = SSL_client_hello_get0_ext(ssl, TLSEXT_TYPE_psk, &ext, &size);
    p->offered_early = SSL_client_hello_get0_ext(ssl, TLSEXT_TYPE_early_data, &ext, &size);
    if (p->offered_psk || p->offered_early) {
        *alert = SSL_AD_ILLEGAL_PARAMETER;
        return SSL_CLIENT_HELLO_ERROR;
    }
    return SSL_CLIENT_HELLO_SUCCESS;
}

int sc_start(SCPeer *p, int client, const uint8_t *pin, size_t len, enum SCFixture fixture) {
    unsigned char own[SPKI];
    if (!pin || !sc_public(p, own, len) || !memcmp(own, pin, SPKI)) return fail(p);
    ERR_clear_error();
    p->state = SC_HANDSHAKE;
    memcpy(p->pin, pin, SPKI);
    SSL_CTX *ctx = SSL_CTX_new(TLS_method());
    if (!ctx) return fail(p);
    BIO *in = BIO_new(BIO_s_mem()), *out = BIO_new(BIO_s_mem());
    int version = fixture == SC_TLS12 ? TLS1_2_VERSION : TLS1_3_VERSION;
    const char *group = fixture == SC_OTHER_GROUP ? "X25519" : "X25519MLKEM768";
    const char *sig = fixture == SC_OTHER_SIGNATURE ? "ecdsa_secp256r1_sha256" : "mldsa65";
    const char *cipher = fixture == SC_OTHER_CIPHER ? "TLS_AES_128_GCM_SHA256" : "TLS_AES_256_GCM_SHA384";
    const unsigned char *wire = fixture == SC_OTHER_ALPN ? (const unsigned char *)"\x10securecom-call/2" : alpn;
    SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_OFF);
    const uint64_t options = SSL_OP_NO_TICKET | SSL_OP_NO_RENEGOTIATION;
    SSL_CTX_set_options(ctx, options);
    SSL_CTX_set_post_handshake_auth(ctx, 0);
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER | (client ? 0 : SSL_VERIFY_FAIL_IF_NO_PEER_CERT), NULL);
    if (fixture != SC_NO_VERIFIER) SSL_CTX_set_cert_verify_callback(ctx, verify_pin, p);
    if (!client) SSL_CTX_set_alpn_select_cb(ctx, select_alpn, NULL);
    if (!client) SSL_CTX_set_client_hello_cb(ctx, fresh_only, p);
    int ok = in && out && (SSL_CTX_get_options(ctx) & options) == options
        && SSL_CTX_get_session_cache_mode(ctx) == SSL_SESS_CACHE_OFF
        && SSL_CTX_set_min_proto_version(ctx, version)
        && SSL_CTX_set_max_proto_version(ctx, version)
        && SSL_CTX_set_num_tickets(ctx, 0) && SSL_CTX_set_max_early_data(ctx, 0)
        && SSL_CTX_set_ciphersuites(ctx, cipher)
        && SSL_CTX_set1_groups_list(ctx, group)
        && SSL_CTX_set1_sigalgs_list(ctx, sig) && SSL_CTX_set1_client_sigalgs_list(ctx, sig)
        && (fixture == SC_X509 || (SSL_CTX_set1_client_cert_type(ctx, &rpk, 1)
            && SSL_CTX_set1_server_cert_type(ctx, &rpk, 1)))
        && (!client || SSL_CTX_set_alpn_protos(ctx, wire, sizeof(alpn)-1) == 0)
        && (p->ssl = SSL_new(ctx)) != NULL
        && (fixture == SC_NO_KEY || SSL_use_PrivateKey(p->ssl, p->key) == 1);
    SSL_CTX_free(ctx);
    if (!ok) {
        BIO_free(in);
        BIO_free(out);
        return fail(p);
    }
    // Only this connection needs the key, never its parent context.
    EVP_PKEY_free(p->key);
    p->key = NULL;
    SSL_set_msg_callback(p->ssl, inspect);
    SSL_set_msg_callback_arg(p->ssl, p);
    SSL_set_bio(p->ssl, in, out);
    if (client) SSL_set_connect_state(p->ssl);
    else SSL_set_accept_state(p->ssl);
    return 1;
}

static int verified(SCPeer *p) {
    SSL *s = p->ssl;
    const char *local = NULL, *remote = NULL, *group = SSL_get0_group_name(s);
    const unsigned char *protocol = NULL;
    unsigned int len = 0;
    SSL_get0_alpn_selected(s, &protocol, &len);
    return observed(&p->wire) && SSL_is_init_finished(s) && !SSL_session_reused(s) && SSL_version(s) == TLS1_3_VERSION
        && SSL_get_early_data_status(s) == SSL_EARLY_DATA_NOT_SENT
        && SSL_get_num_tickets(s) == 0 && SSL_get_max_early_data(s) == 0
        && SSL_get_verify_result(s) == X509_V_OK && p->checks == 1
        && SSL_get_negotiated_client_cert_type(s) == rpk
        && SSL_get_negotiated_server_cert_type(s) == rpk && pinned(p, SSL_get0_peer_rpk(s))
        && group && !strcmp(group, "X25519MLKEM768")
        && !strcmp(SSL_get_cipher_name(s), "TLS_AES_256_GCM_SHA384")
        && SSL_get0_signature_name(s, &local) && local && !strcmp(local, "mldsa65")
        && SSL_get0_peer_signature_name(s, &remote) && remote && !strcmp(remote, "mldsa65")
        && len == alpn[0] && !memcmp(protocol, alpn+1, len);
}

static int pending(SCPeer *p, int result) {
    int error = SSL_get_error(p->ssl, result);
    return error == SSL_ERROR_WANT_READ || error == SSL_ERROR_WANT_WRITE;
}

int sc_step(SCPeer *p) {
    if (sc_state(p) == SC_VERIFIED) return 1;
    if (sc_state(p) != SC_HANDSHAKE) return fail(p);
    ERR_clear_error();
    int result = SSL_do_handshake(p->ssl);
    if (result != 1) return pending(p, result) || fail(p);
    if (!verified(p)) return fail(p);
    SSL_certs_clear(p->ssl);
    if (SSL_get_privatekey(p->ssl) || SSL_CTX_get0_privatekey(SSL_get_SSL_CTX(p->ssl))) return fail(p);
    p->state = SC_VERIFIED;
    return 1;
}

int sc_receive(SCPeer *p, const uint8_t *bytes, size_t len) {
    if (sc_state(p) < SC_HANDSHAKE || !bytes || !len || len > CHUNK) return fail(p);
    BIO *in = SSL_get_rbio(p->ssl);
    return (BIO_ctrl_pending(in) <= LIMIT-len && BIO_write(in, bytes, (int)len) == (int)len) || fail(p);
}

int sc_drain(SCPeer *p, uint8_t *bytes, size_t capacity) {
    if (sc_state(p) < SC_HANDSHAKE || !bytes || !capacity || capacity > CHUNK) return -1;
    BIO *out = SSL_get_wbio(p->ssl);
    if (BIO_ctrl_pending(out) == 0) return 0;
    int count = BIO_read(out, bytes, (int)capacity);
    if (count <= 0) { fail(p); return -1; }
    return count;
}

// The write BIO is an in-memory sink with no partial-write mode. Fail on a short write.
int sc_send_control(SCPeer *p, const uint8_t *bytes, size_t len) {
    if (sc_state(p) != SC_VERIFIED || !bytes || !len || len > CONTROL ||
        BIO_ctrl_pending(SSL_get_wbio(p->ssl)) > LIMIT-1024) return fail(p);
    size_t written = 0;
    ERR_clear_error();
    return (SSL_write_ex(p->ssl, bytes, len, &written) == 1 && written == len) || fail(p);
}

int sc_read_control(SCPeer *p, uint8_t *bytes, size_t capacity) {
    if (sc_state(p) != SC_VERIFIED || !bytes || !capacity || capacity > CONTROL) return -1;
    size_t count = 0;
    ERR_clear_error();
    int result = SSL_read_ex(p->ssl, bytes, capacity, &count);
    if (p->wire.invalid) { fail(p); return -1; }
    if (result == 1) return (int)count;
    if (pending(p, result)) return 0;
    fail(p);
    return -1;
}

static int derive(SCPeer *p, const uint8_t *g, int slot, unsigned char *out) {
    const char *label = slot == 1 ? "EXPERIMENTAL-SecureCom-v3-M1-slot1" : "EXPERIMENTAL-SecureCom-v3-M1-slot2";
    return SSL_export_keying_material(p->ssl, out, 32, label, strlen(label), g, 32, 1) == 1;
}

// Hold label and context constant across two different successful handshakes.
int sc_distinct(SCPeer *a, SCPeer *b, const uint8_t *g, size_t len) {
    if (sc_state(a) != SC_VERIFIED || sc_state(b) != SC_VERIFIED || a == b || !g || len != 32) return 0;
    unsigned char keys[2][32];
    int ok = derive(a, g, 1, keys[0]) && derive(b, g, 1, keys[1])
        && CRYPTO_memcmp(keys[0], keys[1], 32) != 0;
    OPENSSL_cleanse(keys, sizeof(keys));
    return ok;
}

int sc_compare(SCPeer *a, SCPeer *b, const uint8_t *g, const uint8_t *next, size_t len) {
    if (sc_state(a) != SC_VERIFIED || sc_state(b) != SC_VERIFIED || a == b ||
        !g || !next || len != 32 || !memcmp(g, next, len)) return 0;
    unsigned char keys[2][4][32];
    int ok = 1;
    for (int i=0; ok && i<4; ++i) {
        const uint8_t *context = i < 2 ? g : next;
        ok = derive(a, context, 1+i%2, keys[0][i]) && derive(b, context, 1+i%2, keys[1][i])
            && !CRYPTO_memcmp(keys[0][i], keys[1][i], 32);
        for (int j=0; ok && j<i; ++j)
            ok = CRYPTO_memcmp(keys[0][i], keys[0][j], 32) != 0;
    }
    OPENSSL_cleanse(keys, sizeof(keys));
    return ok;
}
