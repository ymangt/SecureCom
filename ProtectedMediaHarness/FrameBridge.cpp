// Matched format test. Cisco SFrame and a LiveKit wire-format reference
// share OpenSSL. The real WebRTC binary is exercised separately by NativePeer.
#include "FrameBridge.h"
#include <sframe/sframe.h>
#include <openssl/evp.h>
#include <openssl/kdf.h>
#include <openssl/crypto.h>
#include <opus.h>
#include <array>
#include <algorithm>
#include <memory>
#include <cstring>

namespace {
constexpr auto suite = sframe::CipherSuite::AES_GCM_256_SHA512;
using Bytes = std::array<uint8_t,32>;
void be(uint8_t *p, uint32_t n) {
    for (int i=3; i>=0; --i) { p[i]=uint8_t(n); n>>=8; }
}
// Pinned libwebrtc DeriveHkdfSha256FromSecret uses 128 zero info bytes.
bool derive(const uint8_t *base, Bytes &key) {
    std::unique_ptr<EVP_PKEY_CTX,decltype(&EVP_PKEY_CTX_free)> ctx(
        EVP_PKEY_CTX_new_id(EVP_PKEY_HKDF,nullptr), EVP_PKEY_CTX_free);
    auto c=ctx.get();
    constexpr unsigned char salt[]="LKFrameEncryptionKey";
    unsigned char info[128]={};
    size_t len=key.size();
    return c && EVP_PKEY_derive_init(c)>0 && EVP_PKEY_CTX_set_hkdf_md(c,EVP_sha256())>0 &&
        EVP_PKEY_CTX_set1_hkdf_salt(c,salt,sizeof salt-1)>0 &&
        EVP_PKEY_CTX_set1_hkdf_key(c,base,32)>0 && EVP_PKEY_CTX_add1_hkdf_info(c,info,sizeof info)>0 &&
        EVP_PKEY_derive(c,key.data(),&len)>0 && len==32;
}
// One authenticated clear Opus TOC byte. The body includes the full GCM tag.
int transform(bool seal, const Bytes &key, const uint8_t *iv, const uint8_t *src, int n, uint8_t *dst) {
    std::unique_ptr<EVP_CIPHER_CTX,decltype(&EVP_CIPHER_CTX_free)> owner(EVP_CIPHER_CTX_new(),EVP_CIPHER_CTX_free);
    auto c=owner.get();
    int count=0, final=0;
    if (!c || EVP_CipherInit_ex(c,EVP_aes_256_gcm(),nullptr,key.data(),iv,seal)!=1 ||
        EVP_CipherUpdate(c,nullptr,&count,src,1)!=1 ||
        EVP_CipherUpdate(c,dst+1,&count,src+1,n-1)!=1 || count!=n-1 ||
        (!seal && EVP_CIPHER_CTX_ctrl(c,EVP_CTRL_GCM_SET_TAG,16,const_cast<uint8_t*>(src+n))!=1) ||
        EVP_CipherFinal_ex(c,dst+n,&final)!=1 || final!=0 ||
        (seal && EVP_CIPHER_CTX_ctrl(c,EVP_CTRL_GCM_GET_TAG,16,dst+n)!=1)) return -1;
    dst[0]=src[0];
    return n;
}
// Expose the initial counter only to the RFC vector and exhaustion test.
struct VectorContext : sframe::Context {
    VectorContext(): Context(suiteID()) {}
    static sframe::CipherSuite suiteID(){ return sframe::CipherSuite::AES_GCM_256_SHA512; }
    void start(uint64_t id,uint64_t counter){ keys.at(id).counter=counter; }
};
}
struct FramePair {
    bool sf;
    uint64_t kid, count=0;
    Bytes key{};
    sframe::Context send{suite}, receive{suite};
    FramePair(bool useSF, uint64_t id):sf(useSF),kid(id){}
    ~FramePair(){ OPENSSL_cleanse(key.data(),key.size()); }
};
FramePair *frame_create(int sf, const uint8_t *key, uint64_t id) try {
    if (!key || id<1 || id>2) return nullptr;
    auto p=std::make_unique<FramePair>(sf,id);
    if (sf) {
        if (!p->send.add_key(id,sframe::KeyUsage::protect,{key,32}).is_ok() ||
            !p->receive.add_key(id,sframe::KeyUsage::unprotect,{key,32}).is_ok()) return nullptr;
    } else if (!derive(key,p->key)) return nullptr;
    return p.release();
} catch (...) { return nullptr; }
void frame_free(FramePair *p){delete p;}
int frame_seal(FramePair *p,const uint8_t *src,int n,uint32_t ssrc,uint32_t ts,uint8_t *dst,int cap) try {
    if(!p || !src || !dst || n<1 || n>1275 || cap<n+33 || p->count>=UINT32_MAX) return -1;
    const auto index=p->count++;
    if (p->sf) {
        auto r=p->send.protect(p->kid,{dst,size_t(cap)},{src,size_t(n)},{});
        return r.is_ok()?int(r.value().size()):-1;
    }
    auto iv=dst+n+16;
    be(iv,ssrc); be(iv+4,ts); be(iv+8,ts-uint32_t(index%65535));
    iv[12]=12;iv[13]=0;
    return transform(true,p->key,iv,src,n,dst)==n?n+30:-1;
} catch (...) {return -1;}
int frame_open(FramePair *p,const uint8_t *src,int n,uint8_t *out,int cap) try {
    if(!p || !src || !out || n<18 || n>1308 || cap<n) return -1;
    // Do not expose speculative decoder input on failed authentication.
    uint8_t tmp[1308]={};
    int len=-1;
    if (p->sf) {
        // The harness accepts one compact KID (1 or 2), no metadata.
        int header=1+((src[0]&8)?(src[0]&7)+1:0);
        if ((src[0]>>4)!=p->kid || n<=header+16) return -1;
        if (header>1 && (!src[1] || (header==2 && src[1]<8))) return -1;
        auto r=p->receive.unprotect({tmp,sizeof tmp},{src,size_t(n)},{});
        if (r.is_ok()) len=int(r.value().size());
    } else if(n>30 && src[n-2]==12 && !src[n-1]) {
        len=transform(false,p->key,src+n-14,src,n-30,tmp);
    }
    if(len>0 && len<=1275) std::memcpy(out,tmp,len);
    OPENSSL_cleanse(tmp,sizeof tmp);
    return len>0 && len<=1275?len:-1;
} catch (...) {return -1;}

// RFC 9605 Appendix C.3, cipher suite 0x0005. Public test data only.
int frame_vector() try {
    VectorContext a,b;
    uint8_t key[16];
    for(int i=0;i<16;++i)key[i]=i;
    const uint8_t pt[]="draft-ietf-sframe-enc", meta[]="IETF SFrame WG";
    const uint8_t expected[]={0x99,0x01,0x23,0x45,0x67,0x94,0xf5,0x09,0xd3,0x6e,0x9b,0xea,0xcb,0x0e,0x26,0x1d,
        0x99,0xc7,0xd1,0xe9,0x72,0xf1,0xfe,0xd7,0x87,0xd4,0x04,0x9f,0x17,0xca,0x21,0x35,
        0x3c,0x1c,0xc2,0x4d,0x56,0xce,0xab,0xce,0xd2,0x79};
    if (!a.add_key(0x123,sframe::KeyUsage::protect,key).is_ok() ||
        !b.add_key(0x123,sframe::KeyUsage::unprotect,key).is_ok()) return 0;
    a.start(0x123,0x4567);
    uint8_t dest[100],plain[100];
    auto r=a.protect(0x123,dest,{pt,sizeof pt-1},{meta,sizeof meta-1});
    if (!r.is_ok() || r.value().size()!=sizeof expected || memcmp(dest,expected,sizeof expected)) return 0;
    auto q=b.unprotect(plain,expected,{meta,sizeof meta-1});
    if(!q.is_ok() || q.value().size()!=sizeof pt-1 || memcmp(plain,pt,sizeof pt-1) ||
        b.unprotect(plain,expected,{}).is_ok()) return 0;
    a.start(0x123,UINT64_MAX-1);
    return a.protect(0x123,dest,{pt,sizeof pt-1},{}).is_ok() &&
        !a.protect(0x123,dest,{pt,sizeof pt-1},{}).is_ok();
} catch(...){return 0;}

struct AudioCodec {
    OpusEncoder *enc=nullptr;
    OpusDecoder *dec=nullptr;
    ~AudioCodec(){if(enc) opus_encoder_destroy(enc);if(dec) opus_decoder_destroy(dec);}
};
AudioCodec *audio_create() {
    auto c=std::make_unique<AudioCodec>();
    int err=0;
    c->enc=opus_encoder_create(48000,1,OPUS_APPLICATION_AUDIO,&err);
    if (!c->enc || err!=OPUS_OK) return nullptr;
    c->dec=opus_decoder_create(48000,1,&err);
    if (!c->dec || err!=OPUS_OK || opus_encoder_ctl(c->enc,OPUS_SET_DTX(0)) ||
        opus_encoder_ctl(c->enc,OPUS_SET_INBAND_FEC(0)) || opus_encoder_ctl(c->enc,OPUS_SET_VBR(0)) ||
        opus_encoder_ctl(c->enc,OPUS_SET_BITRATE(64000))) return nullptr;
    return c.release();
}
void audio_free(AudioCodec *p){delete p;}
int audio_delay(AudioCodec *p){int n;return opus_encoder_ctl(p->enc,OPUS_GET_LOOKAHEAD(&n))?-1:n;}
int audio_encode(AudioCodec *p,const int16_t *pcm,uint8_t *out,int cap){return opus_encode(p->enc,pcm,960,out,cap);}
int audio_decode(AudioCodec *p,const uint8_t *in,int n,int16_t *out){return opus_decode(p->dec,in,n,out,960,0);}
