// Retire a live sender/receiver at each observable handoff. Use the same
// native Gate as the library and keep the small packet queue in this test.
#include "Integrated/GateFixture.hpp"

namespace {
constexpr uint64_t ticket = 11;
enum class Cut { queued, sealed, sent, opened, inserted };
enum class End { stop, pause, lostBinding, expiry };

struct Frame {
    Buffer data{};
    size_t size = 0;
    Bytes bytes() const { return {data.data(), size}; }
};

void retireEndpoint(End end, Gate& g) {
    switch (end) {
    case End::stop: g.stop(); break;
    case End::pause:
        assert(g.beginPause());
        assert(!g.capture() && !g.render());
        assert(g.finishPause());
        break;
    case End::lostBinding: g.invalidate(); break;
    case End::expiry: assert(g.snapshot().reason == Reason::expired); break;
    }
    assert(!g.capture() && !g.render());
}

void liveControl(Gate& tx, Gate& rx) {
    assert(tx.setTicket(ticket) && rx.setTicket(ticket));
    Buffer decoded{};
    size_t length;
    auto first = Pair::seal(tx, length, ticket);
    assert(rx.open({first.data(), length}, decoded, ticket) == sizeof(opus));
    assert(!std::memcmp(decoded.data(), opus, sizeof(opus)));
    assert(rx.insert(99, [] { return true; }) && rx.render());
}

void trial(bool reverse, End end, Cut cut, size_t n) {
    tick = 1;
    auto pair = std::make_unique<Pair>();
    pair->live();
    Gate& tx = reverse ? pair->b : pair->a;
    Gate& rx = reverse ? pair->a : pair->b;
    liveControl(tx, rx);
    Buffer decoded{};
    const auto before = tx.snapshot(), prior = rx.snapshot();

    std::vector<Frame> queue(n);
    size_t sent = 0, inserted = 0;
    for (auto& f : queue) {
        assert(tx.beginEncoded(ticket));
        if (cut == Cut::queued) continue;
        f.size = tx.seal(42, opus, f.data, ticket);
        assert(f.size > sizeof(opus) && tx.finishEncoded(ticket, true));
        if (cut == Cut::sealed) continue;
        assert(tx.send(f.bytes(), 42, [&] { ++sent; return true; }));
        if (cut == Cut::sent) continue;
        assert(rx.open(f.bytes(), decoded, ticket) == sizeof(opus));
        assert(!std::memcmp(decoded.data(), opus, sizeof(opus)));
        if (cut == Cut::opened) continue;
        assert(rx.insert(99, [&] { ++inserted; return true; }));
    }
    if (end == End::expiry) tick += 31*kSecond;
    retireEndpoint(end, tx);
    retireEndpoint(end, rx);
    assert(tx.drained() == (cut != Cut::queued));
    assert(rx.drained());

    // Retry every possible late handoff, including a pending decoder
    // insertion before another open could clear its authorization.
    auto forbidden = [] { assert(false && "handoff after retirement"); return false; };
    assert(!rx.insert(99, forbidden));
    for (auto& f : queue) {
        Buffer scratch{};
        assert(!tx.seal(42, opus, scratch, ticket));
        if (cut == Cut::queued) {
            assert(tx.finishEncoded(ticket, false));
        } else {
            assert(!tx.send(f.bytes(), 42, forbidden));
            scratch.fill(0xcc);
            assert(!rx.open(f.bytes(), scratch, ticket));
            assert(std::ranges::all_of(scratch, [](uint8_t b) { return b == 0xcc; }));
            assert(!rx.insert(99, forbidden));
        }
    }
    assert(tx.drained() && rx.drained());
    const bool parked = end == End::pause || end == End::stop;
    assert(tx.safeToPark() == parked && rx.safeToPark() == parked);
    const auto a = tx.snapshot(), b = rx.snapshot();
    const auto reason = parked ? Reason::stopped : end == End::expiry ? Reason::expired : Reason::binding;
    assert(a.reason == reason && b.reason == reason);
    assert(a.encoded - before.encoded == n);
    assert(a.discarded - before.discarded == (cut == Cut::queued ? n : 0));
    assert(a.submitted - before.submitted == (cut >= Cut::sealed ? n : 0));
    assert(a.sealed - before.sealed == a.submitted - before.submitted);
    assert(a.sent - before.sent == sent && sent == (cut >= Cut::sent ? n : 0));
    assert(b.received - prior.received == (cut >= Cut::opened ? n : 0));
    assert(b.inserted - prior.inserted == inserted && inserted == (cut == Cut::inserted ? n : 0));
    assert(!tx.capture() && !rx.render());
}

// A sender can complete a local handoff before learning that its peer
// stopped. Hold the packet outside the receiver until its gate has closed.
void receiverFirst(bool reverse, End end, bool duringSend) {
    tick = 1;
    auto pair = std::make_unique<Pair>();
    pair->live();
    Gate& tx = reverse ? pair->b : pair->a;
    Gate& rx = reverse ? pair->a : pair->b;
    liveControl(tx, rx);
    const auto before = tx.snapshot(), prior = rx.snapshot();
    Frame last;
    assert(tx.beginEncoded(ticket));
    last.size = tx.seal(42, opus, last.data, ticket);
    assert(last.size > sizeof(opus) && tx.finishEncoded(ticket, true));

    auto endReceiver = [&] {
        if (end == End::expiry) {
            assert(rx.shorten(clockNow() + 1));
            ++tick;
        }
        retireEndpoint(end, rx);
    };
    if (!duringSend) endReceiver();
    assert(tx.send(last.bytes(), 42, [&] {
        if (duringSend) endReceiver();
        return true;
    }));
    assert(tx.capture() && tx.snapshot().sent == before.sent + 1);
    assert(rx.drained() && !rx.capture() && !rx.render());
    Buffer scratch{};
    scratch.fill(0xcc);
    assert(!rx.open(last.bytes(), scratch, ticket));
    assert(std::ranges::all_of(scratch, [](uint8_t b) { return b == 0xcc; }));
    assert(!rx.insert(99, [] { assert(false && "late decoder insertion"); return true; }));
    const auto after = rx.snapshot();
    const bool parked = end == End::pause || end == End::stop;
    assert(after.reason == (parked ? Reason::stopped : end == End::expiry ? Reason::expired : Reason::binding));
    assert(rx.safeToPark() == parked);
    assert(after.received == prior.received && after.inserted == prior.inserted);
    assert(!rx.render() && rx.drained());
    retireEndpoint(End::stop, tx);
    assert(tx.drained());
}
} // namespace

int main() {
    unsigned cases = 0;
    for (bool reverse : {false, true})
        for (auto end : {End::stop, End::pause, End::lostBinding, End::expiry})
            for (auto cut : {Cut::queued, Cut::sealed, Cut::sent, Cut::opened, Cut::inserted})
                for (size_t n : {1, 2, 8}) {
                    // One worker can have only one decoded frame awaiting insert.
                    if (cut == Cut::opened && n > 1) continue;
                    trial(reverse, end, cut, n);
                    ++cases;
                }
    assert(cases == 104);
    for (bool reverse : {false, true})
        for (auto end : {End::stop, End::pause, End::lostBinding, End::expiry})
            for (bool duringSend : {false, true}) {
                receiverFirst(reverse, end, duringSend);
                ++cases;
            }
    assert(cases == 120);
    std::cout << "120 shutdown checks, 120 live controls, zero handoffs accepted by a retired endpoint\n";
}
