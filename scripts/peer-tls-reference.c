// macOS test peer only. Built separately with BoringSSL, never linked into the app.
// Uses BoringSSL's credential and protocol-ID APIs independently of PeerTLS.c.
#include "PeerTLS.h"
#include "../SecureMedia/TLS/PeerWire.h"
#include <openssl/ssl.h>
#include <openssl/err.h>
#include <stdlib.h>

#ifndef OPENSSL_IS_BORINGSSL
#error "The reference peer must be built with BoringSSL"
#endif

struct SCPeer {
    SSL *ssl;
    EVP_PKEY *key;
    uint8_t pin[1974];
    enum SCState state;
    SCWire wire;
    unsigned checks;
};

static const uint8_t protocol[] = "\x10securecom-call/3";
static const uint16_t cipher = SSL_CIPHER_AES_256_GCM_SHA384;
static const uint16_t signature = SSL_SIGN_ML_DSA_65;
static const uint16_t group = SSL_GROUP_X25519_MLKEM768;
static int index_for_peer = -1; // One synchronous fixture per process.

static int stop(SCPeer *p) {
    if (p) p->state = SC_FAILED;
    return 0;
}

static int encode(const EVP_PKEY *key, uint8_t *der) {
    return key && EVP_PKEY_id(key) == EVP_PKEY_ML_DSA_65 &&
        i2d_PUBKEY(key, NULL) == 1974 && i2d_PUBKEY(key, &der) == 1974;
}

static int matches(SCPeer *p) {
    uint8_t actual[1974];
    return SSL_get_peer_cert_type(p->ssl) == TLSEXT_cert_type_rpk &&
        encode(SSL_get0_peer_rpk(p->ssl), actual) && !memcmp(actual,p->pin,sizeof(actual));
}

static enum ssl_verify_result_t verify(SSL *ssl, uint8_t *alert) {
    SCPeer *p = SSL_get_ex_data(ssl,index_for_peer);
    if (p && p->ssl == ssl && ++p->checks == 1 && matches(p)) return ssl_verify_ok;
    *alert = SSL_AD_BAD_CERTIFICATE;
    return ssl_verify_invalid;
}

static void inspect(int write, int version, int type, const void *bytes, size_t n,
                    SSL *ssl, void *arg) {
    (void)version; (void)ssl;
    SCPeer *p = arg;
    observe(&p->wire,p->pin,write,type,bytes,n);
}

static int select_protocol(SSL *ssl, const uint8_t **out, uint8_t *len,
                           const uint8_t *input, unsigned n, void *arg) {
    (void)ssl; (void)arg;
    if (n != sizeof(protocol)-1 || memcmp(input,protocol,n)) return SSL_TLSEXT_ERR_ALERT_FATAL;
    *out = input+1;
    *len = input[0];
    return SSL_TLSEXT_ERR_OK;
}

SCPeer *sc_create(void) {
    if (index_for_peer < 0) index_for_peer = SSL_get_ex_new_index(0,NULL,NULL,NULL,NULL);
    if (index_for_peer < 0) return NULL;
    SCPeer *p = calloc(1,sizeof(*p));
    if (p && !(p->key = EVP_PKEY_generate_from_alg(EVP_pkey_ml_dsa_65()))) {
        free(p);
        return NULL;
    }
    return p;
}

void sc_free(SCPeer *p) {
    if (!p) return;
    EVP_PKEY_free(p->key);
    SSL_free(p->ssl);
    free(p);
}

enum SCState sc_state(const SCPeer *p) { return p ? p->state : SC_FAILED; }
int sc_public(SCPeer *p, uint8_t *der, size_t n) {
    return sc_state(p) == SC_NEW && der && n == 1974 && encode(p->key,der);
}

int sc_start(SCPeer *p, int client, const uint8_t *pin, size_t n, enum SCFixture fixture) {
    uint8_t self[1974], raw = TLSEXT_cert_type_rpk;
    if (fixture != SC_NORMAL || !pin || !sc_public(p,self,n) || !memcmp(pin,self,n)) return stop(p);
    memcpy(p->pin,pin,n);
    SSL_CTX *ctx = SSL_CTX_new(TLS_method());
    if (!ctx) return stop(p);
    SSL_CREDENTIAL *cred = SSL_CREDENTIAL_new_raw_public_key(p->key);
    SSL_CTX_set_session_cache_mode(ctx,SSL_SESS_CACHE_OFF);
    SSL_CTX_set_options(ctx,SSL_OP_NO_TICKET);
    SSL_CTX_set_early_data_enabled(ctx,0);
    SSL_CTX_set_custom_verify(ctx,SSL_VERIFY_PEER | (client ? 0 : SSL_VERIFY_FAIL_IF_NO_PEER_CERT),verify);
    if (!client) SSL_CTX_set_alpn_select_cb(ctx,select_protocol,NULL);
    int ok = cred && SSL_CTX_set_min_proto_version(ctx,TLS1_3_VERSION)
        && SSL_CTX_set_max_proto_version(ctx,TLS1_3_VERSION)
        && SSL_CTX_set1_tls13_ciphers(ctx,&cipher,NULL,1)
        && SSL_CTX_set1_group_ids(ctx,&group,1)
        && SSL_CTX_set_verify_algorithm_prefs(ctx,&signature,1)
        && SSL_CREDENTIAL_set1_signing_algorithm_prefs(cred,&signature,1)
        && SSL_CTX_set1_accepted_peer_cert_types(ctx,&raw,1)
        && (!client || SSL_CTX_set1_available_client_cert_types(ctx,&raw,1))
        && SSL_CTX_set_num_tickets(ctx,0)
        && (!client || SSL_CTX_set_alpn_protos(ctx,protocol,sizeof(protocol)-1) == 0)
        && (p->ssl = SSL_new(ctx)) != NULL && SSL_add1_credential(p->ssl,cred)
        && SSL_set_ex_data(p->ssl,index_for_peer,p);
    SSL_CREDENTIAL_free(cred);
    SSL_CTX_free(ctx);
    if (!ok) return stop(p);
    EVP_PKEY_free(p->key);
    p->key = NULL;
    BIO *in = BIO_new(BIO_s_mem()), *out = BIO_new(BIO_s_mem());
    if (!in || !out) { BIO_free(in); BIO_free(out); return stop(p); }
    SSL_set_bio(p->ssl,in,out);
    SSL_set_msg_callback(p->ssl,inspect);
    SSL_set_msg_callback_arg(p->ssl,p);
    if (client) SSL_set_connect_state(p->ssl);
    else SSL_set_accept_state(p->ssl);
    p->state = SC_HANDSHAKE;
    return 1;
}

int sc_step(SCPeer *p) {
    if (sc_state(p) == SC_VERIFIED) return 1;
    if (sc_state(p) != SC_HANDSHAKE) return stop(p);
    SSL *s = p->ssl;
    ERR_clear_error();
    int result = SSL_do_handshake(s);
    if (result != 1) {
        int error = SSL_get_error(s,result);
        return error == SSL_ERROR_WANT_READ || error == SSL_ERROR_WANT_WRITE || stop(p);
    }
    const uint8_t *selected = NULL;
    unsigned size = 0;
    SSL_get0_alpn_selected(s,&selected,&size);
    if (SSL_version(s) != TLS1_3_VERSION || SSL_session_reused(s) || SSL_early_data_accepted(s)
        || SSL_get_group_id(s) != group || SSL_get_peer_signature_algorithm(s) != signature
        || SSL_CIPHER_get_protocol_id(SSL_get_current_cipher(s)) != cipher
        || size != protocol[0] || memcmp(selected,protocol+1,size)
        || p->checks != 1 || !matches(p) || !observed(&p->wire)) return stop(p);
    SSL_certs_clear(s);
    if (SSL_get_privatekey(s) || SSL_CTX_get0_privatekey(SSL_get_SSL_CTX(s))) return stop(p);
    p->state = SC_VERIFIED;
    return 1;
}

int sc_receive(SCPeer *p, const uint8_t *bytes, size_t n) {
    if (sc_state(p) < SC_HANDSHAKE || !bytes || !n || n > 8192) return stop(p);
    BIO *input = SSL_get_rbio(p->ssl);
    return (BIO_pending(input) <= 65536-n && BIO_write(input,bytes,(int)n) == (int)n) || stop(p);
}

int sc_drain(SCPeer *p, uint8_t *bytes, size_t n) {
    if (sc_state(p) < SC_HANDSHAKE || !bytes || !n || n > 8192) return -1;
    BIO *output = SSL_get_wbio(p->ssl);
    return BIO_pending(output) ? BIO_read(output,bytes,(int)n) : 0;
}

int sc_send_control(SCPeer *p, const uint8_t *bytes, size_t n) {
    return (sc_state(p) == SC_VERIFIED && bytes && n && n <= 514
        && SSL_write(p->ssl,bytes,(int)n) == (int)n) || stop(p);
}

int sc_read_control(SCPeer *p, uint8_t *bytes, size_t n) {
    if (sc_state(p) != SC_VERIFIED || !bytes || !n || n > 514) return -1;
    ERR_clear_error();
    int count = SSL_read(p->ssl,bytes,(int)n);
    if (p->wire.invalid) return -1;
    if (count > 0) return count;
    int error = SSL_get_error(p->ssl,count);
    if (error == SSL_ERROR_WANT_READ || error == SSL_ERROR_WANT_WRITE) return 0;
    stop(p);
    return -1;
}

#ifdef SC_CROSS_LIBRARY
// Called only by the in-process native test. No exporter leaves that process.
int sc_reference_matches(SCPeer *p, const uint8_t *expected, const uint8_t *context, int slot) {
    if (sc_state(p) != SC_VERIFIED || !expected || !context || (slot != 1 && slot != 2)) return -1;
#ifdef SC_M1_FIXTURE
    const char *label = slot == 1 ? "EXPERIMENTAL-SecureCom-v3-M1-slot1" : "EXPERIMENTAL-SecureCom-v3-M1-slot2";
#else
    const char *label = slot == 1 ? "EXPERIMENTAL-SecureCom-v3-SFrame-slot1" : "EXPERIMENTAL-SecureCom-v3-SFrame-slot2";
#endif
    uint8_t output[32];
    int result = SSL_export_keying_material(p->ssl,output,sizeof(output),label,strlen(label),context,32,1);
    int ok = result == 1 ? !CRYPTO_memcmp(output,expected,sizeof(output)) : -1;
    OPENSSL_cleanse(output,sizeof(output));
    return ok;
}
#endif
