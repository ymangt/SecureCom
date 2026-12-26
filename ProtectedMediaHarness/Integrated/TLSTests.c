// Host-only verifier for the actual non-fixture TLS object and its one-way
// installation API. No client, server, Swift or test logs receive raw keys.
#include "../../SecureMedia/Native/Install.h"
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <assert.h>
#include <stdio.h>
#include <string.h>
#if !defined(SC_INSTALL_TEST) || defined(NDEBUG) || defined(SC_PEER_TEST)
#error "Use the standalone install test with assertions and production TLS"
#endif

struct SCMedia { unsigned slot; uint8_t tx[32],rx[32]; };
static SCMedia calls[4];
static unsigned created;
static int reject_install;
SCMedia *sc_media_create(const uint8_t tx[32], const uint8_t rx[32], unsigned slot,uint64_t end) {
    assert(created<4 && slot>0 && slot<3 && end==100);
    assert(CRYPTO_memcmp(tx,rx,32));
    if (reject_install) return NULL;
    SCMedia *out=&calls[created++];
    out->slot=slot;
    memcpy(out->tx,tx,32);
    memcpy(out->rx,rx,32);
    return out;
}

static const uint8_t transcript[32]={7}, recovery[16]={[6]=0x40,[8]=0x80,[15]=1};
static void context(uint8_t out[32], uint8_t generation) {
    static const char label[]="SecureCom SFrame media v3";
    uint8_t input[2+sizeof(label)-1+32+5+16]={0,sizeof(label)-1};
    memcpy(input+2,label,sizeof(label)-1);
    uint8_t *body=input+2+sizeof(label)-1;
    memcpy(body,transcript,32);
    body[35]=generation;
    body[36]=generation>1;
    if(body[36]) memcpy(body+37,recovery,16);
    size_t size=0;
    assert(EVP_Q_digest(NULL,"SHA256",NULL,input,sizeof(input)-(generation==1?16:0),out,&size) && size==32);
}
static int move(SCPeer *from,SCPeer *to) {
    uint8_t bytes[8192];
    const int n=sc_drain(from,bytes,sizeof(bytes));
    assert(n>=0 && (!n || sc_receive(to,bytes,(size_t)n)));
    return n;
}
static void verified(SCPeer *a,SCPeer *b,unsigned clientSlot) {
    uint8_t x[1974],y[1974];
    assert(sc_public(a,x,sizeof(x)) && sc_public(b,y,sizeof(y)));
    assert(sc_start(a,1,y,sizeof(y),clientSlot,transcript,32));
    assert(sc_start(b,0,x,sizeof(x),3-clientSlot,transcript,32));
    for(int i=0;i<20;i++) {
        assert(sc_step(a) && sc_step(b));
        if(sc_state(a)==SC_VERIFIED && sc_state(b)==SC_VERIFIED) return;
        int n=move(a,b);
        assert(move(b,a)+n>0);
    }
    assert(0);
}
static void generation(SCPeer *a,SCPeer *b,unsigned slot,unsigned n,const uint8_t g[32]) {
    SCMedia *x=sc_install(a,n,g,32,n==1?NULL:recovery,n==1?0:16,100);
    SCMedia *y=sc_install(b,n,g,32,n==1?NULL:recovery,n==1?0:16,100);
    assert(x && y && x->slot==slot && y->slot==3-slot);
    assert(!CRYPTO_memcmp(x->tx,y->rx,32) && !CRYPTO_memcmp(x->rx,y->tx,32));
    if(n>1) {
        assert(CRYPTO_memcmp(x->tx,calls[0].tx,32) && CRYPTO_memcmp(x->tx,calls[0].rx,32));
        assert(CRYPTO_memcmp(x->rx,calls[0].tx,32) && CRYPTO_memcmp(x->rx,calls[0].rx,32));
    }
}
int main(void) {
    for(int i=0;i<16;i++) {
        SCPeer *a=sc_create(), *b=sc_create();
        assert(a && b);
        unsigned slot=1+i%2;
        uint8_t g[32],h[32],id[16];
        context(g,1); context(h,2); memcpy(id,recovery,16);
        created=0;
        reject_install=0;
        if(i==0) {
            uint8_t key[1974];
            assert(sc_public(b,key,sizeof(key)));
            assert(!sc_start(a,1,key,sizeof(key),3,transcript,32));
        } else if(i!=1) verified(a,b,slot);
        if(i<9) {
            if(i==2) g[31]^=1;
            if(i==3) reject_install=1;
            assert(!sc_install(a,i==4?2:i==5?0:1,i==6?NULL:g,i==7?31:32,
                               i==8?id:NULL,i==8?16:0,100));
            assert(created==0);
        } else {
            generation(a,b,slot,1,g);
            if(i==9) assert(!sc_install(a,1,g,32,NULL,0,100));
            if(i==10) assert(!sc_install(a,3,h,32,id,16,100));
            if(i==11) assert(!sc_install(a,2,g,32,id,16,100));
            if(i==12 || i==13) {
                id[i==12?15:6]^=0x10;
                assert(!sc_install(a,2,h,32,id,16,100));
            }
            if(i>=14) {
                generation(a,b,slot,2,h);
                assert(created==4);
                assert(!sc_install(a,2,h,32,id,16,100));
            } else assert(created==2);
        }
        assert(sc_state(a)==SC_FAILED);
        unsigned before=created;
        assert(!sc_install(a,1,g,32,NULL,0,100) && before==created);
        sc_free(a); sc_free(b);
        OPENSSL_cleanse(calls,sizeof(calls));
    }
    puts("16 TLS installation cases passed, including both roles and two generations");
}
