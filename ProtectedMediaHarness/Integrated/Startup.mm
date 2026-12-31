// One no-device client per process. Include the same ownership translation
// unit used by the product. Only this disposable SDK fixture gets the reads.
#import <TargetConditionals.h>
#if !TARGET_OS_SIMULATOR || !defined(SC_SDK_PROBES)
#error "Simulator SDK fixture only"
#endif
#include "../../SecureMedia/Native/Media.mm"
#include "RestartScheduling.hpp"

// Only the command path starts and releases these scoped dependencies.
extern "C" void* sc_fixture_begin_restart_transport() {
    return restart_fixture::Transport::begin().release();
}
extern "C" int sc_fixture_end_restart_transport(void* token) {
    std::unique_ptr<restart_fixture::Transport> active(static_cast<restart_fixture::Transport*>(token));
    return active && active->finish();
}
extern "C" int sc_fixture_restart_renderer() { return restart_fixture::renderer(); }

// Called off the audio thread, after confirmation and before asking for
// release. The next ticket is useful only for asking the existing fence
// about this particular release. Never publish it or return it to the driver.
extern "C" uint64_t sc_fixture_release_ticket() {
    std::lock_guard guard(registry);
    if (participant.expired() || (ticket&7)!=2) return 0;
    return ticket+1;
}

// No locks, object retains, tracing or permission changes on the audio thread.
// Read twice in the callback to distinguish a transition from a stable view.
extern "C" uint32_t sc_fixture_permissions(uint64_t expected) {
    if (!expected) return 0;
    const auto now=continuous();
    return 1u | (audioFence.allows(expected,false,now) ? 2u : 0u)
              | (audioFence.allows(expected,true,now) ? 4u : 0u);
}
