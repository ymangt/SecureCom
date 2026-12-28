#pragma once
#ifdef NDEBUG
#error "Tests require assertions"
#endif
#include "../../SecureMedia/Native/Gate.hpp"
#include "../../SecureMedia/RTC/Fence.hpp"
#include <cassert>
#include <iostream>
#include <thread>
#include <vector>
#include <barrier>
using namespace protected_audio;
using Buffer = std::array<uint8_t, kMaxWire>;
static std::atomic<uint64_t> tick{1};
uint64_t clockNow() { return tick.load(); }
static const uint8_t keyA[32]{1}, keyB[32]{2}, trailer[]{4,5,6};
static const uint8_t opus[]{0xf8,0xff,0xfe};
static int enc, dec;

struct Pair {
    Gate a,b;
    Pair(Bytes first=keyA, Bytes second=keyB, RealtimeFence* receiverFence=nullptr)
        : a(first,second,1,clockNow()+30*kSecond,clockNow),
          b(second,first,2,clockNow()+30*kSecond,clockNow,receiverFence) {
        for (auto* g:{&a,&b}) {
            assert(!g->capture() && !g->render());
            assert(g->attach(&enc,&dec,trailer));
            assert(!g->bound() && g->bind(true,&enc,42) && !g->bound());
            assert(g->bind(false,&dec,99) && g->bound() && g->arm());
        }
    }
    static Buffer seal(Gate& g, size_t& n, uint64_t ticket=0) {
        Buffer out{};
        n=g.seal(42,opus,out,ticket);
        assert(n>=20 && n<=23);
        assert(g.send({out.data(),n},42,[]{return true;}));
        return out;
    }
    void probes() {
        for(int i=0;i<3;i++) {
            size_t n;
            auto x=seal(a,n);
            Buffer plain{};
            if(i!=2) assert(!b.open({x.data(),n},plain));
            auto y=seal(b,n);
            assert(!a.open({y.data(),n},plain));
        }
        for (auto* g:{&a,&b}) {
            assert(g->ready() && !g->capture() && !g->render());
            assert(g->beginProbeDrain() && g->probesDrained());
            auto end=g->freeze();
            assert(end && *end==2 && g->commit(2));
            assert(!g->capture() && !g->render());
        }
    }
    void live() {
        probes();
        assert(a.release() && b.release());
        assert(a.capture() && b.capture());
    }
};
