# SecureCom changelog

[Versioning](#versioning) · [Setup](README.md#run-locally) · [Verification](README.md#verification)

## Unreleased

- Updated the approval and audio flow diagram, documented the latest simulator checks and removed the outdated v0.2 recording and screenshot.
- Added the versioning rules below. This documentation update leaves the app and backend unchanged.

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
- Tests cover delayed operations, cleanup failures, two-way packet progress, accessibility and trace history. See the [verification results](README.md#last-tested-baseline).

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
