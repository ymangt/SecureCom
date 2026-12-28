# Verify SecureCom

> **v0.5 service checks.** Follow the [Phase 2.2 procedure](approval-service.md#reproduce-the-checks) for the current HTTP service, Swift consumer, Mac bundle and profile checks. The two-simulator call, recovery and release campaigns below require matching v0.4 clients and backend until app integration. An upgrade warning with a stock app against `sc3` is expected.

[SecureCom](../README.md) · [Simulator setup](simulator-setup.md) · [Diagnostics runbook](diagnostics.md#managed-workflow) · [Hardware checklist](diagnostics-hardware.md)

Run commands from the repository root after [installing the prerequisites](simulator-setup.md#prerequisites). Choose the check that answers your question.

| Question | Check |
| --- | --- |
| Did a change break a local check? | Run `bash scripts/test-fast.sh` without a simulator. |
| Do both apps still work across normal, interrupted and declined calls? | Run the [eight-call regression](expanded-campaign.md) during development. Keep the [40-call campaign](call-test-strategy.md#two-simulators-automated-ui) for release. |
| Can both participants complete a call and shut down cleanly? | [Two-simulator smoke test](#two-simulator-smoke-test) |
| Which operation delayed a particular call? | [Record a Diagnostics test](simulator-setup.md#record-a-call) |
| Do the backend, call model and collector handle edge cases? | [Backend and Swift tests](#backend-and-swift-tests) |
| Do the controls fit at large text sizes? | [Accessibility checks](#accessibility-checks) |

## Swift security checks

The [Swift workflow](../.github/workflows/codeql.yml) runs two CodeQL analyses. Debug covers diagnostics. Standard Release covers the app and all Swift sources under `SecureMedia`. The [verification step](../.github/codeql/check-swift.py) checks for required app and media files in the database and fails on missing results or findings. The [mobile workflow](../.github/workflows/security.yml) also checks both directories and the device plist with MobSFscan. It reports all results and fails if the diagnostic ID or keyboard alerts return.

GitHub [requires an older toolchain for traced Swift builds](https://blog.github.com/changelog/2026-10-19-codeql-changes-for-macos-27-xcode-27-and-swift-6-4/). Only the analysis jobs use macOS 26 and Xcode 26.5. The project still builds with Xcode 27 and targets iOS 27. To check compilation locally, run `bash .github/codeql/build-swift.sh debug` and then `bash .github/codeql/build-swift.sh release`. Both commands use temporary build directories. GitHub runs the queries.

Each workflow runs one Mac job at a time. SwiftPM builds pinned LiveKit dependencies before CodeQL starts tracing. Release prepares separate stock and protected SDK copies, with the protected Swift patch applied in a temporary directory. The traced step invokes `swiftc` directly so SwiftPM cannot rebuild the SDK during analysis. It compiles the app against the stock API and the media module against the protected API. The check requires every app Swift file in both databases and every SecureMedia Swift file in Release. Keep the [native and integration checks](protected-audio.md) and the iOS 27 audio notification test, since the older SDK lacks those two notifications.

While GitHub default setup handles JavaScript, TypeScript and Python, read the Swift results in Actions. GitHub [rejects custom CodeQL uploads under default setup](https://docs.github.com/en/code-security/reference/code-scanning/sarif-files/troubleshoot-sarif-uploads/default-setup-enabled). A branch check cannot clear an earlier failed configuration on `main`. For a future repository-wide migration, first land the workflow on the default branch, then switch off default setup and set the repository variable `SECURECOM_ADVANCED_CODEQL=true` together. Run the workflow on `main`, verify both Swift categories, JavaScript/TypeScript, Python and Actions, and only then review stale configurations. If migration fails, unset the variable and restore default setup.

## Focused phone readiness checks

Use the [phone provisioning checklist](diagnostics-hardware.md#provision-the-phone-build-and-mac) before a signed run. The unsigned compile checks the device branches only. Simulators use loopback HTTP and WS. No simulator check establishes real Face ID, private-network reachability, provider behavior or measured call latency.

The Group E2 tests use disposable Keychain services and profiles. They cover lost replies across relaunch, participant and origin mismatches, legacy records, challenge rejection before authentication, media rejection before publication, phone profile selection, unsafe files, rate budgets and a loopback HTTPS service. The existing approval test checks the request count, including the pre-signature state refresh.

The phone service caps concurrent connections at 48. Handshake and header receipt have 8-second limits, request receipt has a 15-second limit and the body limit remains 16 KiB. The 24-second presence and 7-second change waits start after receipt. There is no new response deadline on those waits.

Per 10-second window, unauthenticated requests have a total budget of 160 and a per-address limit of 48 across at most 64 source entries. Registration is limited to 32 total and 8 per address within those budgets. Each enrolled person has separate budgets of 80 each for state, hangup, presence, changes and the remaining actions combined. These are initial test settings. Check reconnect bursts, fallback polling, lease renewal, hangup and request counts in Group H. Verify the real private network and external provider separately on hardware.

### Group G preparation

Use the [two-iPhone ledger](diagnostics-hardware.md) and a private copy of the [results worksheet](phone-results.csv) after v0.4. The following checks use the project-local Node runtime, temporary files, mock media services and disposable loopback listeners. They do not enroll phones or contact the provider.

```sh
bash scripts/node.sh --test scripts/phone-readiness.test.mjs
bash scripts/node.sh --test --test-name-pattern='^phone (profile binds|HTTPS limits|cleanup requests|restart preserves|collection and private|veto after)|^partial removal|^absent participants|^failed deletion|^slow cleanup|^shutdown expedites|^room cleanup can finish|^an unavailable backend|^backend controls reject|^standard launch uses no' Backend/test.mjs DiagnosticsCollector/test.mjs
```

The cutoff check verifies the request sent to a simulated provider. The restart check models a fresh service instance reading the same disposable enrollment store while the old room remains in the provider fixture. Neither check establishes actual provider enforcement, crash behavior on a deployed service or audible shutdown. Leave hardware rows **Not Tested** until a signed run. Keep the full release regression and paired performance campaign in Group H. Include the blank `docs/phone-results.csv` and its consistency test when reviewing release inputs. Rerun the offline worksheet check on the clean candidate. Keep filled copies outside Git.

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

## Release build checks

From the Git root, run these checks without launching an app, starting a call or changing a simulator enrollment. The first two commands are for setup. The installer checks the pinned macOS archive and keeps Node under `build/Toolchain`. Keep that directory available to the local Mac app.

```sh
bash scripts/install-node.sh
bash scripts/node.sh npm ci --prefix Backend
bash scripts/check-build-policy.sh
for variant in standard instrumented developer optimizedDeveloper; do
  bash scripts/build-simulator-variant.sh "$variant" || break
done
bash scripts/build-diagnostics-mac.sh
bash scripts/node.sh scripts/release-check.mjs verify
# For a separate staging tree containing SimulatorBuild and Current, use
# bash scripts/node.sh scripts/release-check.mjs verify-stage "$staging_root"
bash scripts/node.sh scripts/release-check.mjs sources
```

The four iOS products have separate directories in `build/SimulatorBuild`. Only the resolved package directory is shared. All keep `com.ymangt.SecureCom`. The build numbers distinguish v0.4.0 variants. The executable fingerprints distinguish successive builds of each variant.

| Variant | Build | Capture | Developer interface |
| --- | --- | --- | --- |
| Standard Release | 40001 | Off | Off |
| Release with Diagnostics | 40002 | On | Off |
| Developer | 40003 | On | On |
| Optimized Developer | 40004 | On | On |

The app target defaults to Standard for Release and Developer for Debug. The two experimental Release modes require a simulator. Signed iPhone Debug remains available for diagnostics. Use the variant script for simulator experiments. The old `SC_TEST_FLAGS` setting no longer injects compiler options.

**Artifact verification.** The variant script checks the signature, identity, version, platform, image layout and known diagnostic and developer markers before returning the app path. The Mac build stages the locked production dependencies and checks the packaged backend and controller before swapping the app. The previous bundle stays in the hidden staging directory. Quit and reopen the Mac app after rebuilding. If an older helper is reported, finish the running test, stop the backend and restart the Diagnostics helper before starting another test. Signing checks on these development builds do not establish Apple distribution signing.

**Build record.** The verify command writes `build/release-manifest.json` after checking all four images, the packaged Mac app and the shared source fingerprints. It records the revision, local changes flag, toolchain, dependency versions, backend, controller and media server identity. Set `SECURECOM_LIVEKIT_BIN` to the server path when using an external installation. The manifest records no enrollment credentials.

**Dependency review.** After building the simulator products, run `bash scripts/node.sh scripts/release-check.mjs dependencies`. This checks the vendored source snapshot, local edits, license files, resolved revisions, archive metadata and the four extracted iOS binaries against [reviewed pins](../Vendor/dependencies.json). The full build verification includes this check. SwiftPM verifies downloaded archive checksums during resolution. The local baseline detects later changes. Repeat from an empty package cache in Group H.

Before tagging, run `bash scripts/node.sh npm audit --prefix Backend --omit=dev --ignore-scripts` and review upstream advisories for [Swift](https://github.com/livekit/client-sdk-swift/security/advisories), [FFI](https://github.com/livekit/livekit-ffi-xcframework/security/advisories), [WebRTC](https://github.com/livekit/webrtc-xcframework/security/advisories), [Rust](https://github.com/livekit/rust-sdks/security/advisories) and the [media server](https://github.com/livekit/livekit/security/advisories). Record the date, versions, unresolved advisories and decisions. Check underlying component advisories and deployment versions separately. Do not silently upgrade the call stack or regenerate pins to make a mismatch pass.

**Release commit.** The sources command fails on missing or untracked release inputs, tracked private artifacts or uncommitted tracked changes. It only reports paths and counts. Review the inputs before the release commit. For Group H, repeat these steps from a clean checkout of the candidate revision with empty build directories. Run the call regressions and compare performance on that revision. For a signed Standard archive, also run `bash scripts/node.sh scripts/release-check.mjs archive /path/to/SecureCom.xcarchive` before distribution.

## Release acceptance checks

These focused checks use disposable records, synthetic enrollment files and simulated provider responses. They do not start a call or change an installed app.

```sh
# Reader and driver only
bash scripts/node.sh --test scripts/release-acceptance.test.mjs
python3 -B scripts/test_release_regression.py

# Full fast suite including the checked collector selection and synthetic audio
bash scripts/test-fast.sh
```

For Group H use the [paired release driver](diagnostics.md#repeatable-release-measurements) on the verified candidate. Check both scenarios and both release variants. Keep performance measurements even if a trial fails security acceptance. Investigate inconclusive checks before accepting a replacement batch.

## Backend and Swift tests

For the approval service alone, run `npm --prefix Backend test`. The HTTP integration tests cover enrollment, signature verification, replay, challenge and approval expiry, microphone-only token claims, hang-up, and retrying room cleanup after a new call starts.

To include the collector and its two opt-in service checks, install LiveKit and run the combined suite. One check verifies that a busy port blocks duplicate starts. The other launches an isolated service on test ports 22787, 22880, 22882 and 22444.

```sh
SC_BACKEND_TEST=1 bash scripts/node.sh --test Backend/test.mjs DiagnosticsCollector/test.mjs
```

Run the Swift call lifecycle tests on one booted simulator. Get its ID from `xcrun simctl list devices booted`.

```sh
JOHN_SIMULATOR_ID='john-simulator-id'
xcodebuild -project SecureCom.xcodeproj -scheme SecureComChecks -destination "id=$JOHN_SIMULATOR_ID" \
  -parallel-testing-enabled NO -only-testing:SecureComTests test
```

### Isolated Swift fixtures

See [pairing and approval checks](pairing.md#run-the-checks) for the read-only enrollment lookup, Keychain save and rollback cases, bounded HTTP, the isolated verification screen and the public package consumer. These checks have separate test targets and fixtures. The standard app still uses its existing calling path.

Use the [protected audio build instructions](protected-audio.md#reproduce-a-candidate) and [simulator checks](protected-audio.md#exercise-the-boundaries) for signed suite `0002`. The [matrix runner](../scripts/test-protected-matrix.sh) separates the public package from the internal SDK, renderer and independent frame-verification tools. Standard app tests and the older standalone peer suite do not run this matrix.

The [Phase 1B comparison and reproduction steps](frame-comparison.md#reproduce) cover the separate [Opus fixture](../scripts/test-frame-fixture.sh), [local forwarding and Swift rooms](../scripts/test-frame-room.sh) and [native WebRTC checks](../scripts/test-native-frame.sh). These use disposable keys and synthetic signals. Running only `FrameInteropTests` covers the PCM and gate model, without exercising the codecs, network or native cryptor.

The [mandatory SFrame test](sframe-prototype.md#reproduce) adds separate SDK and WebRTC builds, two simulator clients, [callback and recovery tests](sframe-prototype.md#qualification-runs), server disconnect and [matched clear and protected playout](frame-comparison.md#matched-room-measurements). The [transport suite](sframe-prototype.md#transport-and-replacement) checks subscriber-side packet reordering and loss, genuine feedback, server silence, remote mute and retained tasks across fresh sessions. The [packet accounting checks](sframe-prototype.md#packet-accounting-at-shutdown) add a private server build, per-generation reconciliation, mirrored receiver and sender faults, and stop-race tests. Run [the observer suite](../scripts/test-frame-receipts.sh) after linking both framework builds. The independent rebuild is a separate command. Its framework build downloads a large source tree. All new code runs outside the app targets.

Use a disposable iOS 27 simulator. These two schemes run XCTest bundles without an app host, enrolled identities, microphone access or a provider. Supply the disposable simulator’s ID in `FIXTURE_SIMULATOR_ID`.

The standalone command-line peer scripts default to historical profile `0001`. Set `SC_TEST_SUITE=0002` for both scripts together to exercise the current profile. The Swift peer test target uses `0002` by default. To compare historical cases in Xcode, set `SC_M1_FIXTURE` for both the Swift and C compilers in that test build. The protected package only accepts `0002`.

For the peer target on an Apple silicon Mac, use Xcode 27, GnuPG, Perl, Make and the pinned Node toolchain. The [build script](../scripts/build-peer-tls.sh) fetches OpenSSL 3.5.10 from the [official release](https://openssl-library.org/source/), checks the pinned SHA-256 and signature against the published primary fingerprint in a separate keyring, then builds static libraries under the ignored `build/PeerTLS` directory. The Apache 2.0 license is copied with each build. Only the peer test target links these archives. Rebuild them after changing SDKs or the dependency pin. The frame target needs no OpenSSL build.

The [reference build](../scripts/build-peer-reference.sh) checks pinned hashes for the BoringSSL source and [RFC 9881 public key example](https://www.rfc-editor.org/rfc/rfc9881.html#appendix-C.2). It builds a second TLS implementation for macOS only. Supply CMake 3.22 or later. If CMake is absent, the script uses Python 3 and pip to fetch a pinned, hash-checked CMake 3.31.6 wheel into the ignored build directory.

```sh
bash scripts/build-peer-tls.sh
bash scripts/build-peer-reference.sh
# Boot the disposable simulator first. Omit the ID from both scripts for Mac-only endpoints.
bash scripts/test-peer-tls.sh "$FIXTURE_SIMULATOR_ID"
bash scripts/test-peer-reference.sh "$FIXTURE_SIMULATOR_ID"
# The XCTest schemes below require the simulator.
for scheme in PeerTLSInteropTests FrameInteropTests; do
  xcodebuild -project SecureCom.xcodeproj -scheme "$scheme" -destination "id=$FIXTURE_SIMULATOR_ID" \
    -parallel-testing-enabled NO test || exit 1
done
```

The [peer tests](../PeerTLSInteropTests/PeerHandshakeTests.swift) exercise the provisional hybrid TLS profile, signed approvals, both caller roles, rejection cases, single-use ownership and directional exporter comparisons in process. Repeat the peer scheme with `-configuration Release` for timings. Run separately with `-enableAddressSanitizer YES -enableUndefinedBehaviorSanitizer YES` and `-enableThreadSanitizer YES` for the harness. These flags do not instrument prebuilt archives.

The [OpenSSL run](../scripts/test-peer-tls.sh) builds the endpoints, checks the service and relay fixtures and runs both caller roles in both approval orders over local pipes. The [reference run](../scripts/test-peer-reference.sh) reuses those endpoints and replaces the first Mac peer with BoringSSL. The two stacks share the Swift application logic and the wire observer. Node independently checks the approval bytes, signatures, transcript and generation context. The driver reports body sizes, local timings and remaining simulated lease. It never sends exporter material over the pipes. The [native comparison](../scripts/peer-tls-native.c) checks cross-library exporters in memory and exercises certificate, resumption and early-data policy.

For cold measurements, run `xcrun simctl spawn "$FIXTURE_SIMULATOR_ID" "$PWD/build/PeerTLS/iphonesimulator-cold"` ten times. Each process measures native setup, TLS and the change in resident memory for two synthetic peers. The generic iOS endpoint is compile-only. The [PCM test](../FrameInteropTests/SyntheticPCMTests.swift) checks both synthetic directions against the Node fixture. Neither experiment sends voice or exercises the production service.

### Mac controller

```sh
swift test --package-path DiagnosticsMac
```

For the optional helper startup test, use a private disposable library and two **stopped** Debug apps on booted, enrolled disposable simulators. Check that test ports 18787, 17880 and 17882 and the collector on 18444 are available to the selected library. The helper may keep the collector open after Stop Test for late transfers. Reuse the same library for repeats, or wait until its listener has closed. An already running app receives a Join invitation and requires explicit confirmation. The automated cold-start test cannot accept it. Finish the test and stop its backend before preparing the next run.

Some cases require a disposable environment or explicit access to saved reports. To include the local report reader on a Mac with a Diagnostics library, run the following privately. Its output can include details of past tests.

```sh
SC_VALIDATE_REPORTS="$HOME/Library/Application Support/SecureCom Diagnostics" swift test --package-path DiagnosticsMac
```

### Media status

Run `npm --prefix Backend run demo:status` in a second Terminal tab while the local simulator services are running. It reports LiveKit’s room, participant and active microphone track counts. During a call the Debug screens show received WebRTC packets. After hangup and cleanup, check for zero rooms, participants and active microphones.

## Accessibility checks

For first-run setup, use a new disposable simulator and the [designated fresh run](pairing.md#run-the-checks). A normal shared run can skip setup only after it positively identifies an enrolled installation. The designated run must see the secure setup field. The pairing screen has its own synthetic UI tests in Debug and Release.

Set `JOHN_SIMULATOR_ID` to the booted simulator’s ID as in [the Swift test command](#backend-and-swift-tests). Run the following on an enrolled, idle simulator with its local approval service running. The first check audits contrast, clipped text and hit regions at the simulator’s current text size and confirms the app stays in portrait when the simulator rotates. The second opens the Debug trace at maximum Dynamic Type and checks the call and trace buttons in both device orientations. Separately verify VoiceOver reading order, reduced transparency and the controls during a call on hardware.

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
