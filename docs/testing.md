# Verify SecureCom

[SecureCom](../README.md) · [Simulator setup](simulator-setup.md) · [Diagnostics runbook](diagnostics.md#managed-workflow) · [Hardware checklist](diagnostics-hardware.md)

Run commands from the repository root after [installing the prerequisites](simulator-setup.md#prerequisites). Choose the check that answers your question.

| Question | Check |
| --- | --- |
| Can both participants complete a call and shut down cleanly? | [Two-simulator smoke test](#two-simulator-smoke-test) |
| Which operation delayed a particular call? | [Record a Diagnostics test](simulator-setup.md#record-a-call) |
| Do the backend, call model and collector handle edge cases? | [Backend and Swift tests](#backend-and-swift-tests) |
| Do the controls fit at large text sizes? | [Accessibility checks](#accessibility-checks) |

## Two-simulator smoke test

The test opens SecureCom on both simulators and drives the call as John and Mark. It checks that one approval leaves the room locked. After both approvals, both simulators must show **Live** and increasing packet counts before John hangs up. Both screens must show revocation, and the local LiveKit service must report zero rooms, participants and active microphones afterward.

The script uses XCTest to drive both phones automatically. The normal invocation uses a Debug build. It expects a running backend and does not choose or switch the enrollment profile.

Follow [simulator setup](simulator-setup.md) to start the services for the correct pair, enroll both simulators and grant microphone access. Leave the services running. End any active call and stop any Diagnostics recording. In a second Terminal tab, list the booted simulators and substitute their IDs below. Use **John first, Mark second**, regardless of the A and B labels in Diagnostics.

```sh
xcrun simctl list devices booted
JOHN_SIMULATOR_ID='john-simulator-id'
MARK_SIMULATOR_ID='mark-simulator-id'
bash scripts/simulator-smoke.sh "$JOHN_SIMULATOR_ID" "$MARK_SIMULATOR_ID"
```

Run the same command each time you want to rerun the test. A successful run prints `Both simulator roles passed` and the path to the results folder. Open `John.xcresult` or `Mark.xcresult` from that folder in Xcode. If a test fails, look in the same folder for `John.log` and `Mark.log`.

**What the runner icon does.** `SecureComSmokeTests-Runner` lets XCTest control the regular SecureCom app. Xcode installs and launches the helper each run. Tapping its Home Screen icon directly can show a launch error because it needs an active XCTest session. The script removes the helper when it finishes and keeps the SecureCom app and both enrollments in place.

## Backend and Swift tests

For the approval service alone, run `npm --prefix Backend test`. The HTTP integration tests cover enrollment, signature verification, replay, challenge and approval expiry, microphone-only token claims, hang-up, and retrying room cleanup after a new call starts.

To include the collector and its two opt-in service checks, install LiveKit and run the combined suite. One check verifies that a busy port blocks duplicate starts. The other launches an isolated service on test ports 22787, 22880, 22882 and 22444.

```sh
SC_BACKEND_TEST=1 node --test Backend/test.mjs DiagnosticsCollector/test.mjs
```

Run the Swift call lifecycle tests on one booted simulator. Get its ID from `xcrun simctl list devices booted`.

```sh
JOHN_SIMULATOR_ID='john-simulator-id'
xcodebuild -project SecureCom.xcodeproj -scheme SecureComChecks -destination "id=$JOHN_SIMULATOR_ID" \
  -parallel-testing-enabled NO -only-testing:SecureComTests test
```

### Mac controller

```sh
swift test --package-path DiagnosticsMac
```

Some cases require a disposable environment or explicit access to saved reports. To include the local report reader on a Mac with a Diagnostics library, run the following privately. Its output can include details of past tests.

```sh
SC_VALIDATE_REPORTS="$HOME/Library/Application Support/SecureCom Diagnostics" swift test --package-path DiagnosticsMac
```

### Media status

Run `npm --prefix Backend run demo:status` in a second Terminal tab while the local simulator services are running. It reports LiveKit’s room, participant and active microphone track counts. During a call the Debug screens show received WebRTC packets. After hangup and cleanup, check for zero rooms, participants and active microphones.

## Accessibility checks

Set `JOHN_SIMULATOR_ID` to the booted simulator’s ID as in [the Swift test command](#backend-and-swift-tests). Run the following on an enrolled, idle simulator with its local approval service running. The first check audits contrast, clipped text and hit regions at the simulator’s current text size. The second opens the trace at maximum Dynamic Type in portrait and landscape and checks the call and trace buttons. Separately verify VoiceOver reading order, reduced transparency and the controls during a call on hardware.

```sh
xcodebuild -project SecureCom.xcodeproj -scheme SecureComChecks -destination "id=$JOHN_SIMULATOR_ID" \
  -parallel-testing-enabled NO \
  -only-testing:SecureComSmokeTests/TwoSimulatorCallTests/testCallScreenAccessibility \
  -only-testing:SecureComSmokeTests/TwoSimulatorCallTests/testLargeTextCallControlsAndTrace test
```

## Verification record

### After the nine performance changes

These results cover the code in `1971d97`. Skips are listed separately from passes.

| Check | Passed | Skipped | Failed |
| --- | ---: | ---: | ---: |
| Node backend and collector, including service checks | 31 | 0 | 0 |
| iOS call model and unit tests | 50 | 1 | 0 |
| Mac controller, including local report validation | 12 | 4 | 0 |

The skipped iOS case requires the private benchmark collector. The four skipped Mac cases require separate opt-in environments for recovery, simulator services or UI automation.

[Tests 0007–0009](diagnostics-performance-followup.md) repeated the scenarios from 0004–0006 through Diagnostics. The harness used the Mac session’s start, stop and collection paths with UI automation on the simulators. These measurements are separate from the standalone smoke test above.

The [iPhone screenshots in the README](../README.md) came from a separate Release call between two iPhone 17 Pro Max simulators on iOS 27.2. Mark called and hung up. John’s screen showed a locked room, then **Live** with his microphone on and audio arriving, then revoked access. The Release screens omit the Logs button, Recent Activity and the packet counter. LiveKit reported zero rooms, participants and active microphones after cleanup.

### Last tested baseline

This is the historical `v0.3.0-pre-observability` checkpoint. The accessibility and Release results below apply to that build.

At [`86c43c3`](https://github.com/ymangt/SecureCom/commit/86c43c33727f0a279c983583651f2636e97e3af3), the simulator pair was an iPhone 18 Pro and an iPhone SE (3rd generation) on iOS 27.2. Earlier checks also used the iPhone 18 Pro Max.

| Check | Observed result |
| --- | --- |
| Swift and backend tests | 42 Swift tests passed on each of three runs. All 10 backend tests passed. |
| Accessibility | Both UI tests passed on the SE. They covered contrast, clipping, tap targets and maximum text size in portrait and landscape. |
| Debug call | Incoming packet counts advanced on both simulators. Both screens showed revocation after hang-up. |
| Release call | Both devices reported receiving audio. LiveKit counted two active microphone tracks during the call and zero rooms, participants and active microphones after hang-up. Debug controls were absent. |

See the [diagnostics experiments](diagnostics-experiments.md) for separate collection checks. Signed builds, hardware-backed signing and audible speech on physical iPhones still require [device validation](diagnostics-hardware.md).
