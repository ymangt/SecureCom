# SecureCom changelog

[Versioning](#versioning) · [Setup](README.md#run-locally) · [Verification](README.md#verification)

## Unreleased

**v0.5 development · Phase 3.2** · [Simulator verification and limits](docs/release-v0.5.md)

**Upgrade both apps, the approval service and Mac Diagnostics together.** The clients require `sc3` and signed profile `0002`. Keep existing installations on their original enrollment profile. [Prepare the matching SecureMedia archive](docs/approval-service.md#prepare-the-app) before building.

- Added a [16-group comparison](docs/pairing.md) of both installations and service addresses. Each approval binds a fresh peer key to one call. The ordinary controls stop at **Peer acceptance verified** with audio off.
- Added an authenticated peer channel and separate SFrame keys for each sender. The [simulator audio checks](docs/testing.md#sustained-protected-audio) exercise short-lived authorization, service interruptions, two-way progress and shutdown. User-facing audio, rejoin and physical-device validation remain pending.
- Unanswered invitations expire after two minutes. A lost approval reply can be looked up without signing again.
- Mac Diagnostics distinguishes a service approval from peer acceptance. Production and Production with Diagnostics are the primary choices. Developer Debug remains under Advanced tools.
- Added [fast regressions](docs/testing.md#fast-functional-checks) for pull requests and a [local Apple test runner](docs/testing.md#public-apple-tests). Public checks run without the private app archive.

## v0.4.0 · 2026-12-21

**Update both apps and the approval server together.** The audio recovery protocol changed. Keep the existing simulator installations and [enrollment profile](docs/simulator-setup.md#pick-the-enrollment-profile). The [verification results](docs/release-v0.4.md) cover local simulators. Signed iPhones and network deployment remain unverified.

- Each phone renews a 35-second audio authorization. After an interruption, both phones must confirm recovery before showing **Live**. Reopening the app requires **Join Audio**.
- Hangup starts local microphone shutdown even if the server is unreachable. The [call screen](docs/call-lifecycle.md#reading-the-call-screen) distinguishes a pending stop from a confirmed stop and offers a retry if needed.
- Updated the approval countdown, microphone status and hangup controls. Separated Standard Release from diagnostic capture and developer controls.
- Tightened checks on enrollment, origin, identity and request rates. Added controls for diagnostic consent, redaction and deletion, plus checks for provider cleanup after a restart.
- The [release checks](docs/testing.md#release-acceptance-checks) report security and performance separately. The reader now distinguishes when a packet counter was sampled from when it was logged. Ambiguous microphone pauses remain inconclusive.
- The paired simulator test now waits for both apps to be ready before dialing. The regression driver checks fresh screen observations before retrying a tap. All 40 calls passed in the [subsequent simulator run](docs/release-v0.4.md#40-call-simulator-run).
- Documented the [local LiveKit build](docs/livekit-server.md) used to address the DTLS and WebRTC advisories. The server binary lives outside Git. LiveKit can still access call audio.

### Cross-device diagnostics (`dde3d95`)

- Added a native [macOS controller](docs/diagnostics.md) for two iOS Debug apps and the Node.js backend. Operators can launch simulator pairs, select their enrollment profile, collect event logs and compare saved reports locally.
- Added automatic collection, recovery for missing logs and [offline review](docs/reviewer.md). Signed iPhone collection still needs [hardware validation](docs/diagnostics-hardware.md).

### Call performance (`1971d97`)

- Added authenticated change notifications with a fresh state check, a periodic refresh and a polling fallback. Updated microphone permission handling, audio preparation, packet progress checks and hangup cleanup.
- In three paired simulator scenarios, the delay from backend approval to the other phone applying it fell from 827–937 ms to 0–7 ms. Combined synchronization requests per second fell by 63%. One local microphone stop took longer. See [all nine changes, measurements and limitations](docs/diagnostics-performance-followup.md).

### Documentation

- Updated the [README](README.md) with three screenshots from one Standard Release call and links to [Mac reports](docs/diagnostics.md) and [performance results](docs/diagnostics-performance-followup.md).
- Moved detailed [simulator setup](docs/simulator-setup.md), [call behavior and trace measurements](docs/call-lifecycle.md) and [test instructions and results](docs/testing.md) into separate guides.
- Retired the outdated v0.2 recording and screenshot and documented the [versioning rules](#versioning).

## v0.3.0-pre-observability · 2026-12-18

[Tagged source](https://github.com/ymangt/SecureCom/tree/v0.3.0-pre-observability) · [14 commits since the v0.2 prototype](https://github.com/ymangt/SecureCom/compare/f0ac03f...86c43c3)

This checkpoint captures the behavior tested before adding diagnostics across devices. The minimum deployment target is now iOS and iPadOS 27.0. Physical iPhone validation is pending.

### Enrollment and approval

- Registration stays tied to the submitted participant across edits, retries and relaunches. A lost response can be retried with the existing key and session.
- Setup checks signing eligibility before accepting a code. Locked storage, a damaged installation and a new installation have separate recovery paths.
- The app refreshes state after ambiguous failures, distinguishes stale approvals from current results and rechecks the call after authentication.

### Audio and call lifecycle

- A restored call requires **Join Audio** before the app requests credentials or starts the microphone. Windows share a single call session.
- **Live** tracks recent packet progress on the current peer track. Past audio activity still informs whether the action is **Hang Up**.
- Hanging up starts local capture shutdown independently of the server response. The next audio session waits for confirmed teardown.
- The backend tracks participant removal and room deletion separately, retries cleanup for the original call and waits briefly for pending rooms on shutdown.

### Interface, diagnostics and tests

- Call instructions and microphone state appear before signature details. Controls adapt to larger text and diagnostics scroll with the form.
- The app filters unexpected service errors, uses consistent signing intervals and clears stale audio milestones from Recent Activity.
- Tests cover delayed operations, cleanup failures, two-way packet progress, accessibility and trace history. See the [verification results](https://github.com/ymangt/SecureCom/blob/v0.4.0/docs/testing.md#last-tested-baseline).

## Earlier prototypes

These names identify historical development stages. The first Git tag is `v0.3.0-pre-observability`.

- **v0.2** · [December 6, 2026](https://github.com/ymangt/SecureCom/tree/f0ac03fe0d9b28eb81d238871bb16d4193744f71) — Made ML-DSA-65 mandatory, kept P-256 ECDSA as an optional comparison and added a paired simulator test.
- **v0.1** · [December 1, 2026](https://github.com/ymangt/SecureCom/tree/4f44e6a79eadd48dbe44fbad6691a1d941c5e48d) — Introduced two-party P-256 approval and LiveKit audio on simulators.

## Versioning

SecureCom uses one project version for the app and backend tested together. Git tags use `vMAJOR.MINOR.PATCH`. An optional suffix describes a checkpoint, such as `-pre-observability`.

- **During 0.x development**, increase the minor number for a feature milestone or an incompatible change. Call out any migration steps here. Reserve patch increments for compatible fixes. For example, after `v0.3.0`, a compatible fix would be `v0.3.1` and a new feature milestone would be `v0.4.0`.
- **From 1.0.0 onward**, increase the major number for incompatible changes, the minor number for compatible features and the patch number for compatible fixes. Reset the numbers to the right when one increases.
- **Between milestones**, add changes under Unreleased. For a named checkpoint, record the date and tested scope here and create an annotated tag on the exact commit. Keep existing tags in place. Publishing a GitHub Release is a separate decision.

For test reports, record the exact commits used on each device and the backend. Include the Xcode app version and build number for each installation. At `v0.3.0-pre-observability`, the Xcode project still specifies app version `1.0` (`MARKETING_VERSION`) and build `1` (`CURRENT_PROJECT_VERSION`). Those values predate this convention. For future distributed builds, use the numeric project version in Xcode, keep the suffix in Git and increment the build number for each distinct build shared with testers.
