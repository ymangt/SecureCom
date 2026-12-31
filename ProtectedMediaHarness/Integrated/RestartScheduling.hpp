#pragma once
#include <TargetConditionals.h>
#if !TARGET_OS_SIMULATOR || defined(SC_PACKAGE) || (defined(SC_SDK_PROBES) == defined(SC_OBSERVER))
#error "Only one disposable simulator audio fixture may schedule a feed"
#endif
#include <array>
#include <cstring>
#include <mach/mach.h>
#include <mach/task_policy.h>
#include <memory>
#include <pthread.h>
#include <pthread/qos.h>
#include <string_view>

namespace restart_fixture {
// simctl spawns a command-line process. Request the ordinary application
// scheduling role for this process alone. It exits after one synthetic call.
inline bool application() {
    auto read=[](task_role_t& role) {
        task_category_policy_data_t policy{};
        mach_msg_type_number_t count=TASK_CATEGORY_POLICY_COUNT;
        boolean_t useDefault=false;
        if (task_policy_get(mach_task_self(),TASK_CATEGORY_POLICY,
                reinterpret_cast<task_policy_t>(&policy),&count,&useDefault)!=KERN_SUCCESS ||
            count!=TASK_CATEGORY_POLICY_COUNT || useDefault) return false;
        role=policy.role;
        return true;
    };
    task_role_t current{};
    if (!read(current)) return false;
    if (current==TASK_DEFAULT_APPLICATION) return true;
    if (current!=TASK_UNSPECIFIED) return false;
    task_category_policy_data_t policy{TASK_DEFAULT_APPLICATION};
    return task_policy_set(mach_task_self(),TASK_CATEGORY_POLICY,
               reinterpret_cast<task_policy_t>(&policy),TASK_CATEGORY_POLICY_COUNT)==KERN_SUCCESS &&
           read(current) && current==TASK_DEFAULT_APPLICATION;
}

// Called once on the manual audio thread at the beginning of each feed.
// The encoder queue inherits QoS from the renderer submitting its work.
inline bool renderer() {
    char name[64]{};
    if (pthread_main_np() || pthread_getname_np(pthread_self(),name,sizeof(name)) ||
        std::strcmp(name,"render_thread")) return false;
    if (qos_class_self()!=QOS_CLASS_USER_INTERACTIVE &&
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE,0)) return false;
    return qos_class_self()==QOS_CLASS_USER_INTERACTIVE;
}

// The pinned peer factory owns one network thread and one worker for its
// lifetime. Only the pending feed depends on them. Scope the overrides to
// that work and leave each thread's own requested QoS intact.
class Transport final {
    std::array<pthread_override_t,2> boosts{};
    Transport()=default;

    bool attach() {
        thread_act_array_t threads=nullptr;
        mach_msg_type_number_t count=0;
        if (task_threads(mach_task_self(),&threads,&count)!=KERN_SUCCESS) return false;
        std::array<pthread_t,2> targets{};
        bool unique=true;
        for (mach_msg_type_number_t i=0; i<count; ++i) {
            thread_extended_info_data_t info{};
            mach_msg_type_number_t size=THREAD_EXTENDED_INFO_COUNT;
            if (thread_info(threads[i],THREAD_EXTENDED_INFO,reinterpret_cast<thread_info_t>(&info),
                            &size)==KERN_SUCCESS && size==THREAD_EXTENDED_INFO_COUNT) {
                std::string_view name(info.pth_name,strnlen(info.pth_name,sizeof(info.pth_name)));
                int slot=name.starts_with("network_thread 0x") ? 0 : name.starts_with("worker_thread 0x") ? 1 : -1;
                if (slot>=0) {
                    auto thread=pthread_from_mach_thread_np(threads[i]);
                    if (targets[slot] || !thread || pthread_mach_thread_np(thread)!=threads[i]) unique=false;
                    else targets[slot]=thread;
                }
            }
            mach_port_deallocate(mach_task_self(),threads[i]);
        }
        vm_deallocate(mach_task_self(),reinterpret_cast<vm_address_t>(threads),count*sizeof(thread_t));
        if (!unique || !targets[0] || !targets[1]) return false;
        for (size_t i=0; i<targets.size(); ++i) {
            boosts[i]=pthread_override_qos_class_start_np(targets[i],QOS_CLASS_USER_INTERACTIVE,0);
            if (!boosts[i]) return false;
        }
        return true;
    }
public:
    Transport(const Transport&)=delete;
    Transport& operator=(const Transport&)=delete;
    static std::unique_ptr<Transport> begin() {
        if (!application()) return {};
        std::unique_ptr<Transport> active(new Transport);
        if (!active->attach()) return {};
        return active;
    }
    bool finish() {
        bool ok=true;
        for (auto& token:boosts) {
            if (token && pthread_override_qos_class_end_np(token)!=0) ok=false;
            token=nullptr;
        }
        return ok;
    }
    ~Transport() { finish(); }
};
}

// Each fixture includes this bridge in exactly one translation unit. Keep
// the original Swift linkage while sharing the same scoped implementation.
#if defined(SC_SCHEDULING_BRIDGE)
extern "C" void* sc_fixture_begin_restart_transport() {
    return restart_fixture::Transport::begin().release();
}
extern "C" int sc_fixture_end_restart_transport(void* token) {
    std::unique_ptr<restart_fixture::Transport> active(static_cast<restart_fixture::Transport*>(token));
    return active && active->finish();
}
extern "C" int sc_fixture_restart_renderer() { return restart_fixture::renderer(); }
#endif
