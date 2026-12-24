// Native-only white-box tests. One process, no socket, disk credential, or audio.
// Retain direct access to test observations without widening the Swift interface.
#ifdef NDEBUG
#error "Assertions are required"
#endif
#include "../PeerTLSInteropTests/PeerTLS.c"
#include <assert.h>
#include <dlfcn.h>
#include <openssl/x509v3.h>
#include <stdio.h>

// Load the reference library locally, linked with only its own adapter symbols
// exported. The two implementations must never resolve one another's SSL APIs.
static void cross(void *module, int client, int wrong) {
#define LOAD(name) __typeof__(&name) ref_##name = (__typeof__(&name))dlsym(module,#name); assert(ref_##name)
    LOAD(sc_create); LOAD(sc_free); LOAD(sc_public); LOAD(sc_start); LOAD(sc_step);
    LOAD(sc_state); LOAD(sc_receive); LOAD(sc_drain); LOAD(sc_send_control); LOAD(sc_read_control);
#undef LOAD
    int (*equal)(SCPeer *,const uint8_t *,const uint8_t *,int) = dlsym(module,"sc_reference_matches");
    assert(equal && ref_sc_create != sc_create);
    SCPeer *a = sc_create(), *b = ref_sc_create();
    uint8_t x[SPKI], y[SPKI], wire[8192];
    assert(a && b && sc_public(a,x,sizeof(x)) && ref_sc_public(b,y,sizeof(y)));
    if (wrong) x[100] ^= 1;
    assert(sc_start(a,client,y,sizeof(y),SC_NORMAL));
    assert(ref_sc_start(b,!client,x,sizeof(x),SC_NORMAL));
    for (int i=0; i<16; ++i) {
        if (!sc_step(a) || !ref_sc_step(b)) break;
        int ab = sc_drain(a,wire,sizeof(wire));
        assert(ab >= 0 && (!ab || ref_sc_receive(b,wire,ab)));
        int ba = ref_sc_drain(b,wire,sizeof(wire));
        assert(ba >= 0 && (!ba || sc_receive(a,wire,ba)));
        if (!ab && !ba) break;
    }
    if (wrong) {
        assert(ref_sc_state(b) == SC_FAILED);
    } else {
        assert(sc_state(a) == SC_VERIFIED && ref_sc_state(b) == SC_VERIFIED);
        // This checks TLS exporter interoperability only. Bilateral application
        // consent and START/MATCH are exercised separately by the Swift drivers.
        uint8_t context[32] = {0}, expected[32];
        for (int gen=1; gen<=2; gen++) for (int slot=1; slot<=2; slot++) {
            context[0]=(uint8_t)gen;
            assert(derive(a,context,slot,expected) == 1);
            assert(equal(b,expected,context,slot) == 1);
            assert(equal(b,expected,context,3-slot) == 0);
            assert(equal(b,expected,context,0) == -1);
            context[1]=1;
            assert(equal(b,expected,context,slot) == 0);
            context[1]=0;
            OPENSSL_cleanse(expected,sizeof(expected));
        }
        const uint8_t sample[] = {0x10,0x20};
        assert(ref_sc_send_control(b,sample,sizeof(sample)));
        int n = ref_sc_drain(b,wire,sizeof(wire));
        assert(n > 0 && sc_receive(a,wire,n) && sc_read_control(a,wire,2) == 2);
        assert(!memcmp(wire,sample,2));
        assert(sc_send_control(a,sample,sizeof(sample)));
        n = sc_drain(a,wire,sizeof(wire));
        assert(n > 0 && ref_sc_receive(b,wire,n) && ref_sc_read_control(b,wire,2) == 2);
        assert(!memcmp(wire,sample,2));
    }
    sc_free(a);
    ref_sc_free(b);
}

// Unrelated certificate authority and leaf exist only in this test process.
// Their positive control must verify successfully before testing strict RPKs.
static X509 *certificate(EVP_PKEY *key, X509 *issuer, EVP_PKEY *signer) {
    X509 *x = X509_new();
    assert(x && X509_set_version(x,2) && ASN1_INTEGER_set(X509_get_serialNumber(x),issuer ? 2 : 1));
    assert(X509_gmtime_adj(X509_getm_notBefore(x),-60) && X509_gmtime_adj(X509_getm_notAfter(x),600));
    X509_NAME *name = X509_get_subject_name(x);
    const char *cn = issuer ? "leaf.invalid" : "fixture CA";
    assert(X509_NAME_add_entry_by_txt(name,"CN",MBSTRING_ASC,(const uint8_t *)cn,-1,-1,0));
    assert(X509_set_issuer_name(x,issuer ? X509_get_subject_name(issuer) : name));
    X509_EXTENSION *bc = X509V3_EXT_conf_nid(NULL,NULL,NID_basic_constraints,
                                            issuer ? "critical,CA:FALSE" : "critical,CA:TRUE");
    assert(bc && X509_add_ext(x,bc,-1));
    X509_EXTENSION_free(bc);
    assert(X509_set_pubkey(x,key) && X509_sign(x,signer,NULL) > 0);
    return x;
}

static SSL *side(SSL_CTX *ctx, int client) {
    SSL *s = SSL_new(ctx);
    BIO *in = BIO_new(BIO_s_mem()), *out = BIO_new(BIO_s_mem());
    assert(s && in && out);
    SSL_set_bio(s,in,out);
    if (client) SSL_set_connect_state(s); else SSL_set_accept_state(s);
    return s;
}

static int transfer(SSL *from, SSL *to) {
    uint8_t wire[8192];
    int total = 0;
    while (BIO_ctrl_pending(SSL_get_wbio(from))) {
        int n = BIO_read(SSL_get_wbio(from),wire,sizeof(wire));
        assert(n > 0 && BIO_write(SSL_get_rbio(to),wire,n) == n);
        total += n;
    }
    return total;
}

static void pump(SSL *s) {
    ERR_clear_error();
    int r = SSL_do_handshake(s);
    assert(r == 1 || SSL_get_error(s,r) == SSL_ERROR_WANT_READ);
}

static void establish(SSL *c, SSL *s) {
    for (int i=0; i<8; i++) {
        pump(c);
        transfer(c,s);
        pump(s);
        transfer(s,c);
        if (SSL_is_init_finished(c) && SSL_is_init_finished(s)) return;
    }
    assert(0 && "control handshake failed");
}

static void reject_offers(void) {
    EVP_PKEY *rootkey = EVP_PKEY_Q_keygen(NULL,NULL,"ML-DSA-65");
    EVP_PKEY *leafkey = EVP_PKEY_Q_keygen(NULL,NULL,"ML-DSA-65");
    X509 *ca = certificate(rootkey,NULL,rootkey), *leaf = certificate(leafkey,ca,rootkey);
    SSL_CTX *server = SSL_CTX_new(TLS_server_method()), *client = SSL_CTX_new(TLS_client_method());
    assert(server && client && SSL_CTX_use_certificate(server,leaf) && SSL_CTX_use_PrivateKey(server,leafkey));
    assert(X509_STORE_add_cert(SSL_CTX_get_cert_store(client),ca));
    SSL_CTX_set_verify(client,SSL_VERIFY_PEER,NULL);
    SSL_CTX_set_alpn_select_cb(server,select_alpn,NULL);
    assert(SSL_CTX_set_alpn_protos(client,alpn,sizeof(alpn)-1) == 0);
    for (int i=0; i<2; i++) {
        SSL_CTX *ctx = i ? server : client;
        assert(SSL_CTX_set_min_proto_version(ctx,TLS1_3_VERSION));
        assert(SSL_CTX_set1_groups_list(ctx,"X25519MLKEM768"));
        assert(SSL_CTX_set1_sigalgs_list(ctx,"mldsa65"));
        assert(SSL_CTX_set_ciphersuites(ctx,"TLS_AES_256_GCM_SHA384"));
    }
    assert(SSL_CTX_set_num_tickets(server,1) && SSL_CTX_set_max_early_data(server,1024));
    SSL_CTX_set_session_cache_mode(client,SSL_SESS_CACHE_CLIENT);
    unsigned char pin[SPKI];
    assert(encode(leafkey,pin));
    for (int mode=0; mode<3; mode++) {
        SSL *c = side(client,1), *s = side(server,0);
        establish(c,s);
        assert(SSL_get_verify_result(c) == X509_V_OK && SSL_get0_peer_certificate(c));
        uint8_t scratch[64];
        int r = SSL_read(c,scratch,sizeof(scratch));
        assert(r <= 0 && SSL_get_error(c,r) == SSL_ERROR_WANT_READ);
        SSL_SESSION *ticket = SSL_get1_session(c);
        assert(ticket && SSL_SESSION_is_resumable(ticket) && SSL_SESSION_get_max_early_data(ticket)>0);
        SSL *offer = side(client,1);
        assert(SSL_set_session(offer,ticket));
        if (mode == 0) {
            SSL *accept = side(server,0);
            establish(offer,accept);
            assert(SSL_session_reused(offer) && SSL_session_reused(accept));
            SSL_free(accept);
        } else {
            SCPeer *strict = sc_create();
            assert(sc_start(strict,0,pin,sizeof(pin),SC_NORMAL));
            if (mode == 2) {
                size_t count=0;
                assert(SSL_write_early_data(offer,"x",1,&count) == 1 && count == 1);
            } else pump(offer);
            assert(transfer(offer,strict->ssl)>0 && !sc_step(strict));
            assert(strict->offered_psk && strict->offered_early == (mode == 2));
            assert(strict->wire.alerts && sc_state(strict)==SC_FAILED);
            assert(sc_read_control(strict,scratch,sizeof(scratch)) < 0);
            sc_free(strict);
        }
        SSL_SESSION_free(ticket);
        SSL_free(offer); SSL_free(c); SSL_free(s);
    }
    // Even a separately trusted X.509 chain with the correct leaf pin cannot
    // substitute for a raw public key. No network trust store is used.
    SCPeer *strict = sc_create();
    assert(sc_start(strict,1,pin,sizeof(pin),SC_NORMAL));
    assert(X509_STORE_add_cert(SSL_CTX_get_cert_store(SSL_get_SSL_CTX(strict->ssl)),ca));
    SSL *other = side(server,0);
    assert(sc_step(strict) && transfer(strict->ssl,other)>0);
    ERR_clear_error();
    int result = SSL_do_handshake(other);
    assert(result == 1 || SSL_get_error(other,result) == SSL_ERROR_WANT_READ ||
           BIO_ctrl_pending(SSL_get_wbio(other)));
    assert(transfer(other,strict->ssl)>0 && !sc_step(strict));
    assert(strict->wire.alerts && strict->state==SC_FAILED);
    sc_free(strict); SSL_free(other);
    SSL_CTX_free(server); SSL_CTX_free(client);
    EVP_PKEY_free(rootkey); EVP_PKEY_free(leafkey); X509_free(leaf); X509_free(ca);
}

int main(int argc, char **argv) {
    assert(argc == 2);
    void *module = dlopen(argv[1],RTLD_NOW | RTLD_LOCAL | RTLD_FIRST);
    assert(module);
    for (int client=0; client<2; ++client) for (int wrong=0; wrong<2; ++wrong) cross(module,client,wrong);
    puts("Independent TLS stacks: both roles, wire pins, mismatched pins and exporters passed");
    reject_offers();
    puts("Trusted X.509 control, resumption control, ticket, early-data and alert checks passed");
    return 0;
}
