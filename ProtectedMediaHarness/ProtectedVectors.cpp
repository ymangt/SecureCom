// Exercise the exact patched libraries, outside the narrower live audio profile.
// Only pinned public vectors enter this program. It is not part of the package.
#include <header.h>
#include <algorithm>
#include <array>
#include <cstdio>
#include <cstdlib>

using namespace sc_sframe;

namespace {
struct Example {
    uint64_t kid, counter;
    size_t length;
    std::array<uint8_t,Header::max_size> bytes;
};
#include "SFrameAnswers.h"

void check(bool valid, const char* stage) {
    if (!valid) {
        std::fprintf(stderr,"SFrame conformance failed at %s\n",stage);
        std::exit(1);
    }
}
template<class A, class B>
bool equalBytes(const A& a, const B& b) {
    return a.size()==b.size() && std::equal(a.begin(),a.end(),b.begin());
}
}

int main() {
    for (const auto& e: headers) {
        const input_bytes bytes{e.bytes.data(),e.length};
        const Header encoded(e.kid,e.counter);
        check(equalBytes(encoded.encoded(),bytes),"encode header");
        auto parsed=Header::parse(bytes);
        check(parsed.is_ok(),"parse header");
        const Header decoded=parsed.value(); // Result::value() moves its payload.
        check(decoded.key_id==e.kid && decoded.counter==e.counter &&
              equalBytes(decoded.encoded(),bytes),"decoded header");
        check(!Header::parse({e.bytes.data(),e.length-1}).is_ok(),"incomplete header");
    }
    constexpr auto suite=CipherSuite::AES_GCM_256_SHA512;
    for (unsigned id=1;id<=8;++id) {
        if (id==static_cast<unsigned>(suite)) continue;
        Context disabled(static_cast<CipherSuite>(id));
        check(!disabled.add_key(kid,KeyUsage::protect,base_key).is_ok(),"disabled suite");
    }

    // Exercise the counter through the public API, including both header
    // width increases before the RFC 9605 Appendix C.3 example at 0x4567.
    Context sender(suite), receiver(suite);
    check(sender.add_key(kid,KeyUsage::protect,base_key).is_ok() &&
          receiver.add_key(kid,KeyUsage::unprotect,base_key).is_ok(),"install");
    std::array<uint8_t,128> out{}, plain{};
    check(!receiver.protect(kid,out,pt,metadata).is_ok() &&
          !sender.unprotect(plain,ct,metadata).is_ok(),"direction");
    for (uint64_t i=0;i<counter;++i) {
        check(sender.protect(kid,out,pt,metadata).is_ok(),"counter advance");
    }
    auto other=base_key;
    other[0]^=1;
    check(!sender.add_key(kid,KeyUsage::protect,other).is_ok() &&
          !receiver.add_key(kid,KeyUsage::unprotect,other).is_ok(),"key replacement");
    auto sealed=sender.protect(kid,out,pt,metadata);
    check(sealed.is_ok() && equalBytes(sealed.value(),ct),"published ciphertext");
    auto opened=receiver.unprotect(plain,ct,metadata);
    check(opened.is_ok() && equalBytes(opened.value(),pt),"published plaintext");
    auto altered=ct;
    altered.back()^=1;
    check(!receiver.unprotect(plain,ct,{}).is_ok() &&
          !receiver.unprotect(plain,altered,metadata).is_ok(),"invalid data");
    std::printf("Matched %zu header vectors and RFC 9605 suite 5, rejected truncated headers, "
                "seven disabled suites, changed keys, direction, metadata and tag\n",std::size(headers));
}
