# SecureCom

**Did the other phone approve this call?** A familiar voice can be cloned. SecureCom is a SwiftUI calling prototype for iOS. Two people compare their phones’ keys in advance, then check that both installations signed the same call. A signature can’t tell you who is speaking or whether to trust a spoken request.

**v0.5 development · Local simulators only.** The app currently stops at **Peer acceptance verified** with the microphone off. Opt-in tests on the Mac exercise end-to-end encrypted audio. The full iOS app needs a private SecureMedia archive. You can [run the fast tests](#run-locally) from a public checkout.

[How it works](#how-it-works) · [Setup](docs/simulator-setup.md) · [Test guide](docs/testing.md) · [Results](docs/release-v0.5.md) · [Security reporting](SECURITY.md)

## How it works

1. **Compare phones once.** John and Mark enroll separate installations. They compare all 16 groups on their screens in person or over a channel they already trust. The comparison covers both public keys and both service addresses. A changed pairing requires a new comparison.
2. **Approve each call.** Each phone signs a fresh challenge tied to the pair, call, role and a one-call public key. **Both approved** means the Node.js service accepted both signatures.
3. **Check the peer.** Each phone verifies both records and authenticates its peer over TLS 1.3 through the relay. Check for **Peer acceptance verified** on *both* phones. Either person can now tap **End Call**.

The phones exchange approvals and encrypted control messages through the service. Only the opt-in audio tests continue the same call through LiveKit.

```mermaid
flowchart TB
    S["Approval service and peer relay"]
    A["John’s phone"]
    B["Mark’s phone"]
    L["LiveKit · audio tests only"]
    S <-->|"Approvals and TLS"| A
    S <-->|"Approvals and TLS"| B
    A <-->|"SFrame audio"| L
    B <-->|"SFrame audio"| L
```

### Security design

The [approval service](docs/approval-service.md) verifies ML-DSA-65 signatures and enforces short-lived access. It forwards TLS records between the phones without terminating their session. The phones derive a separate key for each sender. [SecureMedia](docs/protected-audio.md) protects compressed audio with SFrame before LiveKit forwards it. LiveKit can still observe participants, timing, packet sizes and routing.

Each phone needs a current service decision and fresh two-way media progress to extend audio access. An expired grant or stalled media stops the call. The design assumes trusted endpoints, correct enrollment and an independent [device comparison](docs/pairing.md). Physical iPhones and real networks still need validation. The project has had no professional security audit.

## Run locally

On macOS with Python 3, run these commands from the repository root. The installer puts the pinned Node.js runtime under `build/`.

```sh
bash scripts/install-node.sh
bash scripts/node.sh npm --prefix Backend ci --ignore-scripts
bash scripts/test-fast.sh
```

This suite uses temporary data and local services. It needs no iOS simulator, private SDK, enrollment or microphone. For the public Xcode checks, see [Apple tests](docs/testing.md#public-apple-tests).

**To run the app**, [prepare the matching archive](docs/approval-service.md#prepare-the-app) and follow the [two-simulator guide](docs/simulator-setup.md). Update both apps, the approval service and Mac Diagnostics together. Keep existing installations on their original enrollment profile. After both people approve, look for **Peer acceptance verified** and **Microphone off · Audio unavailable** on each screen.

## Verification

The [Phase 3.2 record](docs/release-v0.5.md) separates GitHub checks from local experiments and identifies the revisions each result covers.

- **Brief microphone calls** exercised system input and shutdown on simulators.
- **Sustained calls** ran for one, five and ten minutes in both caller orders with synthetic input and microphone access denied.
- **Playback checks** caught a receiver counting 52 tones from a 50-tone input even though all 834 sends matched server writes and receives. [See the failure and repeat measurements](docs/release-v0.5.md#observer-playback).

The user-facing audio controls, automatic rejoin and physical-device speech quality remain open. See the [acceptance criteria](docs/e2ee-acceptance.md) and [hardware checklist](docs/diagnostics-hardware.md).

[Mac Diagnostics](docs/diagnostics.md) aligns the two phones’ events with backend decisions without recording audio. [Explore a synthetic report](docs/diagnostic-report-example/Report.md) or [compare two reports](docs/images/diagnostics-compare.png).

## Earlier release

The [v0.4.0 release](https://github.com/ymangt/SecureCom/tree/v0.4.0) included Live and Join Audio. LiveKit could access audio in that version. See its [screenshots and diagrams](docs/release-v0.4.md#the-v04-call-on-screen), [40-call results](docs/release-v0.4.md#40-call-simulator-run), [matched trial data](docs/release-renewal-trials.csv) and [startup measurements](docs/release-renewal-benchmark.md).

[Changelog](CHANGELOG.md) · [Test procedures](docs/testing.md) · [Report a vulnerability privately](SECURITY.md)
