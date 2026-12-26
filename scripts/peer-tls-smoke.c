#include "PeerTLS.h"
#include <assert.h>
#include <stdio.h>
#include <time.h>
#include <mach/mach.h>

static uint64_t resident(void) {
    mach_task_basic_info_data_t info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    assert(task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count) == KERN_SUCCESS);
    return info.resident_size;
}

static int flight(SCPeer *from, SCPeer *to) {
    unsigned char bytes[8192];
    int n = sc_drain(from, bytes, sizeof(bytes));
    if (n > 0 && !sc_receive(to, bytes, n)) return -1;
    return n;
}

int main(void) {
    uint64_t before = resident();
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    SCPeer *a = sc_create(), *b = sc_create();
    unsigned char x[1974], y[1974];
    assert(a && b && sc_public(a, x, sizeof(x)) && sc_public(b, y, sizeof(y)));
    assert(sc_start(a, 1, y, sizeof(y), SC_NORMAL));
    assert(sc_start(b, 0, x, sizeof(x), SC_NORMAL));
    uint64_t configured = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    int sent = 0;
    for (int i = 0; i < 12; i++) {
        if (!sc_step(a) || !sc_step(b)) break;
        if (sc_state(a) == SC_VERIFIED && sc_state(b) == SC_VERIFIED) break;
        int ab = flight(a, b), ba = flight(b, a);
        if (ab < 0 || ba < 0 || ab + ba == 0) break;
        sent += ab + ba;
    }
    int ok = sc_state(a) == SC_VERIFIED && sc_state(b) == SC_VERIFIED;
    uint64_t end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    int64_t delta = (int64_t)resident() - (int64_t)before;
    printf("cold setup_us=%llu tls_us=%llu rss_delta=%lld\n",
           (unsigned long long)((configured-start)/1000), (unsigned long long)((end-configured)/1000),
           (long long)delta);
    printf("handshake bytes=%d client=%d server=%d reasons=%lu,%lu\n",
           sent, sc_state(a), sc_state(b), sc_reason(a), sc_reason(b));
    if (ok) {
        uint8_t chunk[514];
        assert(sc_shutdown(a) && sc_state(a)==SC_ENDED && !sc_shutdown(a));
        int n = sc_drain(a,chunk,sizeof(chunk));
        assert(n > 1 && !sc_drain(a,chunk,sizeof(chunk)));
        for (int i=0; i<n; ++i) {
            assert(sc_receive(b,chunk+i,1));
            uint8_t output[1];
            assert(sc_read_control(b,output,1) == (i==n-1 ? -2 : 0));
        }
        assert(sc_state(b)==SC_PEER_ENDED && sc_shutdown(b) && sc_state(b)==SC_ENDED);
        assert(sc_drain(b,chunk,sizeof(chunk))>0 && !sc_drain(b,chunk,sizeof(chunk)));
        assert(!sc_send_control(a,chunk,1) && !sc_send_control(b,chunk,1));
        assert(!sc_shutdown(a) && !sc_shutdown(b));
    }
    sc_free(a);
    sc_free(b);
    return !ok;
}
