// Standalone iOS simulator test. No WebRTC, server, microphone or call.
#ifdef NDEBUG
#error Assertions are required
#endif
#define SC_SCHEDULING_BRIDGE 1
#include "RestartScheduling.hpp"
#include <cassert>
#include <dispatch/dispatch.h>
#include <semaphore>
#include <thread>

namespace {
struct Worker {
    std::binary_semaphore ready{0}, stop{0};
    std::thread thread;
    explicit Worker(const char* name):thread([this,name] {
        assert(!pthread_setname_np(name));
        assert(!pthread_set_qos_class_self_np(QOS_CLASS_DEFAULT,0));
        ready.release();
        stop.acquire();
    }) { ready.acquire(); }
    ~Worker() { stop.release(); thread.join(); }
    int priority() {
        thread_extended_info_data_t info{};
        mach_msg_type_number_t size=THREAD_EXTENDED_INFO_COUNT;
        assert(thread_info(pthread_mach_thread_np(thread.native_handle()),THREAD_EXTENDED_INFO,
                           reinterpret_cast<thread_info_t>(&info),&size)==KERN_SUCCESS);
        return info.pth_priority;
    }
};

void transport() {
    using restart_fixture::Transport;
    Worker network("network_thread 0x123"), other("worker_thread_test");
    int a=network.priority(), b=other.priority();
    assert(!Transport::begin()); // Missing worker.
    assert(!sc_fixture_begin_restart_transport());
    assert(!sc_fixture_end_restart_transport(nullptr));
    Worker worker("worker_thread 0x456");
    int c=worker.priority();
    {
        Worker duplicate("network_thread 0x789");
        assert(!Transport::begin());
        assert(!sc_fixture_begin_restart_transport());
        assert(network.priority()==a && other.priority()==b && worker.priority()==c);
    }
    // Exercise the same C entry points as the two Swift feeds in a recovery.
    for (int generation=0; generation<2; ++generation) {
        auto token=sc_fixture_begin_restart_transport();
        assert(token && network.priority()>a && other.priority()==b && worker.priority()>c);
        assert(sc_fixture_end_restart_transport(token)==1);
        assert(network.priority()==a && other.priority()==b && worker.priority()==c);
    }
    for (int i=0; i<2; ++i) {
        auto active=Transport::begin();
        assert(active && network.priority()>a && other.priority()==b && worker.priority()>c);
        if (!i) assert(active->finish());
        active.reset(); // Second iteration exercises early-exit cleanup.
        assert(network.priority()==a && other.priority()==b && worker.priority()==c);
    }
}
}

int main() {
    assert(!restart_fixture::renderer());
    assert(!sc_fixture_restart_renderer());
    assert(restart_fixture::application());
    assert(restart_fixture::application()); // Second generation in the same process.
    transport();
    auto queue=dispatch_queue_create_with_target("AudioEncoderQueue",DISPATCH_QUEUE_SERIAL,
        dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT,0));
    auto done=dispatch_semaphore_create(0);
    std::thread audio([&] {
        auto initial=qos_class_self();
        assert(!pthread_setname_np("other_render_thread"));
        assert(!restart_fixture::renderer());
        assert(qos_class_self()==initial);
        assert(!pthread_setname_np("render_thread"));
        for (int generation=0; generation<2; ++generation) {
            assert(sc_fixture_restart_renderer()==1);
            assert(qos_class_self()==QOS_CLASS_USER_INTERACTIVE);
            dispatch_async_f(queue,&done,[](void* context) {
                assert(qos_class_self()>=QOS_CLASS_USER_INITIATED);
                dispatch_semaphore_signal(*static_cast<dispatch_semaphore_t*>(context));
            });
            assert(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC)));
        }
    });
    audio.join();
    dispatch_release(done);
    dispatch_release(queue);
}
