# Verify SecureCom

> **v0.5 · Phase 3.2.** The [app check](#two-simulator-smoke-test) exercises the public controls through peer acceptance with audio off. A separate [hosted check](#initial-protected-audio) continues the same attempt into protected audio. [Sustained calls](#sustained-protected-audio) check monitoring, expiry and shutdown with synthetic input. The [service checks](approval-service.md#reproduce-the-checks) cover HTTP, the isolated SDK consumer, Mac packaging and both enrollment profiles. Live UI, recovery and release campaign instructions still describe v0.4.

[SecureCom](../README.md) · [Simulator setup](simulator-setup.md) · [Diagnostics runbook](diagnostics.md#managed-workflow) · [Hardware checklist](diagnostics-hardware.md)

Run commands from the repository root after [installing the prerequisites](simulator-setup.md#prerequisites). Choose the check that answers your question.

| Question | Check |
| --- | --- |
| Did a change break a local check? | Run `bash scripts/test-fast.sh` without a simulator. |
| Which Apple checks run here and on GitHub? | See [public Apple tests](#public-apple-tests) and [local build options](#local-build-options). |
| Do both apps handle approval, cancellation and failure? | Run the [disposable pair](#two-simulator-smoke-test). Keep the [v0.4 campaign](expanded-campaign.md) for comparison. |
| Can both simulator apps start protected audio and stop? | [Initial protected audio](#initial-protected-audio) |
| Which operation delayed a particular call? | [Record a Diagnostics test](simulator-setup.md#record-a-call) |
| Do the backend, call model and collector handle edge cases? | [Backend and Swift tests](#backend-and-swift-tests) |
| Do the controls fit at large text sizes? | [Accessibility checks](#accessibility-checks) |

## Fast functional checks

Run `bash scripts/test-fast.sh` with the [pinned Node runtime](../scripts/install-node.sh), locked backend dependencies and Python 3. The [functional workflow](../.github/workflows/fast.yml) runs the same command on pull requests and pushes to `main`. It also supports a manual run. All service fixtures use disposable local data. No private SDK, enrollment store, simulator or microphone is required.

The [Node runner](../scripts/run-fast.mjs) checks each file and group separately. It runs the main group, repeats the peer checks with suite `0002` and selects only the offline collector tests. The [Python runner](../scripts/run-fast.py) checks the release driver, package references, pinned inputs, public test selection and local build reuse. This job uses the standard Intel Mac runner with the pinned x64 Node archive. Missing tests, unexpected counts, failures, cancellations, skips and unfinished tests fail the run. When intentionally changing the suite, review its expected counts in the corresponding runner. Keep the [private binary checks](#release-build-checks) and paired runs separate.

The Phase 3.2 selection accounts for 343 executions. Node runs 256 tests in the main group, 15 in the alternate profile and 14 offline collector cases. Python runs 58, including local Apple suite selection, setup refusals, shutdown accounting, [restart playback and elapsed time](protected-audio.md#calls-after-a-restart) and early sound. The groups intentionally overlap. Count the live backend and collector checks separately.

## Public Apple tests

**Run the full selection on the development Mac before signing off a phase or release.** Use Apple silicon, Xcode 27.3 build 27C47 and the iOS 27.2 simulator runtime. Native checks need Python 3.13, GnuPG and network access for pinned public dependencies. The reference build can fetch a pinned CMake wheel. Avoid competing simulator work.

```bash
bash scripts/test-local-apple.sh
```

The [local runner](../scripts/test-local-apple.sh) requires a clean checkout. It prints the commit and exports its tracked files to a fresh, short path under `/private/tmp`. It leaves development build products alone and prints the location of the private logs. It runs Mac checks, app tests, paired simulator capacity and native checks in order. It stops on failure. The default is three build workers. Set `SC_BUILD_JOBS=2` or `4` to adjust compiler load.

For a focused check of a commit, append `app` (both configurations followed by capacity), `mac`, `native` or `mac-native`. For uncommitted changes, run the affected commands below directly. The direct native command needs a fresh checkout with the pinned Node runtime and locked backend dependencies installed. It writes to fixed build paths.

Record the revision, each result and confirmed simulator cleanup in the review. A green GitHub run alone cannot establish these results. Preserve failures and distinguish a runner that never started from a build or test failure.

**On GitHub**, the fast tests, [Swift CodeQL](../.github/workflows/codeql.yml) and [mobile and dependency scans](../.github/workflows/security.yml) run once per pull request update, including drafts, and on pushes to `main`. On a development branch, open a draft pull request to get these checks automatically. GitHub manages JavaScript, TypeScript and Python CodeQL separately.

The [Xcode 27 workflow](../.github/workflows/apple.yml) is an optional manual comparison because hosted capacity has been unreliable. Choose `all`, `mac-native` or `app`. GitHub [enables manual runs](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax#onworkflow_dispatch) once the workflow is on the default branch.

| Command | Required result |
| --- | --- |
| `bash scripts/test-public-apple.sh mac` | Check 23 build configurations and two rejected invocations. Compile Mac Diagnostics in Release. Account for all 30 default XCTest results, including six [explicit opt-ins](../scripts/apple_checks.py) for private reports, Device Hub and local services. |
| `bash scripts/test-public-apple.sh app` | Run 42 unchanged unit tests covering pairing, approval, verification, relay and service behavior plus three comparison UI tests in **each** of Debug and Release. The disposable host uses synthetic identities. It exercises contrast, hit regions, clipping, large type, cancellation and correction. |
| `bash scripts/test-public-apple.sh capacity` | After the single simulator succeeds, boot one iPhone 17 and one SE, verify both respond and confirm cleanup. This measures capacity only. |
| `bash scripts/test-public-apple.sh native` | Rebuild pinned public dependencies. Run both TLS profiles and their reference comparisons, the frame fixture, SFrame vectors, native controls, shutdown races, sanitizers and the 26 peer and seven frame XCTest cases. |

The [selection checker](../scripts/apple_checks.py) builds a temporary project from the original target settings and an explicit source list. It checks every test name and outcome. Missing, duplicated or unexpectedly skipped cases fail. Public jobs have read-only repository access. They do not take private inputs or upload raw logs, screenshots, results or caches.

The full app imports a private SecureMedia package. The paired call also requires the verified server. Keep the real app, lifecycle and monitoring suites, all three signed variants, fresh enrollment, permission denial, paired calls, fault injection, full media matrix and performance checks on the development Mac. A responsive simulator pair gives no evidence of encrypted audio. Do not place the archive, server configuration, certificates or enrollment material in a public job.

## Local build options

For ordinary changes run the focused regression and its positive control first. Aim for 30 seconds to three minutes of feedback. A change to an evidence reader can use a retained run before scheduling another call.

Use `SC_BUILD_JOBS=3` before the build or test command to reduce compiler concurrency. The supported values are 2, 3 and 4. Unset it for the original defaults, including ten WebRTC and eight OpenSSL workers. This option can lengthen builds. Keep compilation separate from timing measurements and run paired checks serially.

On one development Mac the three-worker build reduced average host CPU use from 66% to 49% for WebRTC and from 69% to 44% for OpenSSL. Elapsed times increased from 311 to 727 seconds and from 46 to 80 seconds respectively. The libraries matched byte for byte. These limits apply to compilation. Simulator provisioning can still use all available CPU.

For local iteration, reuse both verified Developer test products across runs.

```bash
SC_BUILD_JOBS=3 SC_REUSE_AUDIO_BUILD=1 bash scripts/test-initial-audio.sh --monitor-smoke
SC_BUILD_JOBS=3 SC_REUSE_AUDIO_BUILD=1 bash scripts/test-initial-audio.sh --monitor-startup
```

The first matching run saves two signed product trees in the ignored `build/AudioProducts` directory. The [cache](../scripts/audio_build_cache.py) checks inputs, toolchain, SDK, build settings, test plans, file permissions and contents. A changed key requires a fresh build. A mismatched or damaged entry fails. Omit the reuse flag for a clean build, or move the affected cache entry aside while no tests are running. Reuse is disabled on CI. The runner always verifies the installed package and embedded slices, creates its own pair, enrolls it, compares identities and checks shutdown. No device, enrollment, approval or earlier call outcome is cached.

In a three-worker comparison, the fresh and reused smoke checks each included a permission denial and both caller orders. Reuse reduced CPU time in the test processes from 82 to 28 seconds and build preparation from 41 to 7 seconds. Total time fell from 180 to 172 seconds. Simulator boot and enrollment varied between runs, and host CPU usage still peaked at 100% in both.

Keep independent builds, package acceptance and release checks clean. Reuse verified dependency slices only when the matching inputs and tools are unchanged. Rebuild the affected slice and all consumers after a dependency, SDK or patch change. Repeat the [full sustained calls](#sustained-protected-audio) for a candidate. Their 32 minutes of call time exclude provisioning, enrollment and shutdown.

## Swift security checks

The [Swift workflow](../.github/workflows/codeql.yml) runs Debug and Standard Release. Both require every first-party Swift source in `SecureCom` and `SecureMedia`. The [verification step](../.github/codeql/check-swift.py) fails if a required file is absent from the analysis.

GitHub [requires an older toolchain for traced Swift builds](https://blog.github.com/changelog/2026-10-19-codeql-changes-for-macos-27-xcode-27-and-swift-6-4/). The Swift analysis jobs use macOS 26 and Xcode 26.5. The project still builds with Xcode 27 and targets iOS 27. To check compilation locally, run `bash .github/codeql/build-swift.sh debug` and then `bash .github/codeql/build-swift.sh release`. Both commands use temporary build directories. GitHub runs the queries.

Debug and Release can run in parallel when GitHub has two Macs available. The [analysis build](../.github/codeql/build-swift.sh) resolves the independent SDK host’s pinned dependencies and prepares the overlay in a temporary copy. During tracing, it compiles the first-party SecureMedia module, then the app that imports it. This checks source coverage. The iOS 27 build and [embedded product checks](#release-build-checks) separately verify the actual private binaries.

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

After [preparing the package](approval-service.md#prepare-the-app), use a full Git checkout containing `4f35fa2c` for the old-service test. The runner uses Xcode, the iOS 27.2 Simulator runtime and temporary iPhone 17 and iPhone SE (3rd generation) devices. Leave loopback TCP ports 18787, 17880 and 18446 and UDP port 17882 free. Close any competing lab run and quit its simulator apps first. A phone can keep polling even after its approval server stops. The runner rejects requests during fresh setup and unexpected replies, including a different installation's unauthorized requests.

```sh
bash scripts/test-call-attempt.sh
```

By default John uses the iPhone 17 and Mark uses the SE. For a second pass with the screen sizes reversed, wait for the first run to finish and run `bash scripts/test-call-attempt.sh --swap-screens`. Each run creates a fresh pair.

The [runner](../scripts/test-call-attempt.sh) builds and verifies all three supported simulator products, enrolls the new pair, checks every comparison group and exercises both layouts. It saves, cancels deletion and deletes a test log with an empty library and again with prior logs. Existing copies must stay byte-identical. It tests the previous service, a lost approval reply, held requests, missing peer acceptance, expiry and an offline End across relaunch. It also checks maximum text size, controls, microphone permission and the real diagnostic transfer on Production with Diagnostics. It then returns to Developer Debug on the same pair and verifies a new recording. The credentials and temporary pair are removed on exit. XCTest retains the non-setup test results and attachments without collecting full system diagnostics on failure. Keep the remaining results under `build` private.

[Verification](../scripts/verify-call-attempt.mjs) checks UI checkpoints against service requests, queues, provider calls, local media sockets, permission state and available recordings. For captured successes require the same call on both phones, two verified records per endpoint, both peer ACCEPT events, audio off and local shutdown. A Standard run supplies external observations only. The reader checks the route and diagnostic link counts against individual requests. It requires explicit values for the final grant, service activity and media counters. A missed checkpoint fails the run. When a phone restores a previous End on launch, the runner requires a linked read of an empty service before a new intent. Any action on the old ID or later reference to that ID fails the check. The disposable service also checks saved phone and server epochs for parts of the actual test keys, approvals and relay messages. It keeps the search values in memory only. See [how to interpret the evidence](reviewer.md#reading-v2).

The Developer overlap case disconnects the first pull on the app side while the service still holds its reader. It delays peer writes until the six-second wait finishes. The check requires a pending response, the same reader respecting the retry delay, a successful read after the wait, bilateral peer acceptance and confirmed shutdown with audio off.

### Check enrollment and comparison in one build

For a focused run on new iPhone 17 Pro Max and SE simulators, use one of these commands at a time. Each enrolls both phones, checks all 16 groups and the Confirm button inside the comparison sheet, relaunches the app and completes one call through peer acceptance and End with microphone permission denied. Developer also repeats the call with the interrupted relay read. The Standard layout can expose a second scroll view behind the sheet. The test requires the whole button to be visible and tappable in the sheet itself. Both commands use the same private ports and cleanup as the full run. They skip the old-service test and the remaining call scenarios.

```sh
bash scripts/test-call-attempt.sh --pair-smoke developer
bash scripts/test-call-attempt.sh --pair-smoke standard
```

### Managed checks in Device Hub

The opt-in [Device Hub test](../DiagnosticsMac/Tests/DeviceHubTests.swift) and [paired UI tests](../SecureComSmokeTests/TwoSimulatorCallTests.swift) can share a disposable, enrolled pair. Run the Mac test with its own private library. Wait for its `started` file before driving the two installed apps. With `SC_HUB_VARIANT` unset the Mac test uses the same default as New Test, Production with Diagnostics. Use `standard`, `instrumented` or `developer` to select a build explicitly. The release benchmark requires an explicit Release build. Pass `TEST_RUNNER_SC_MANAGED=1` for Developer Debug and `TEST_RUNNER_SC_MANAGED=release` for either production choice. These are UI test runner settings only. Use the same private marker folder and different roles for the two tests. Signal `ended` to the Mac after both `John-ended` and `Mark-ended` exist.

Check **Peer acceptance verified**, **Microphone off** and the locked room after End on both screens. Developer Debug also checks Add marker and the transfer result on each phone. Both Release layouts must omit those controls. Verify the Mac revision separately. Expect three clean receipts for a recorded run and one service receipt for Production. Only the recorded runs can establish a complete two-phone verdict. Keep the profile, logs and test results private.

### Already compared simulators

For a shorter XCTest run, [start the services](simulator-setup.md), enroll and compare both phones first. Leave the backend running, end any active call and stop recording. The script uses Debug by default and `SC_RELEASE=1` selects Standard. It leaves the enrollment profile unchanged. Both phones must show peer acceptance with the microphone off, then revocation and a locked room. In a second Terminal tab, list the booted simulators.

```sh
xcrun simctl list devices booted
JOHN_SIMULATOR_ID='john-simulator-id'
MARK_SIMULATOR_ID='mark-simulator-id'
bash scripts/simulator-smoke.sh "$JOHN_SIMULATOR_ID" "$MARK_SIMULATOR_ID"
```

Run the same command each time you want to rerun the test. A successful run prints `Both simulator roles passed` and the path to the results folder. Open `John.xcresult` or `Mark.xcresult` from that folder in Xcode. If a test fails, look in the same folder for `John.log` and `Mark.log`.

**What the runner icon does.** `SecureComSmokeTests-Runner` lets XCTest control the regular SecureCom app. Xcode installs and launches the helper each run. Tapping its Home Screen icon directly can show a launch error because it needs an active XCTest session. The script removes the helper when it finishes and keeps the SecureCom app and both enrollments in place.

## Initial protected audio

Use Xcode 27, the iOS 27.2 runtime, the [verified package](approval-service.md#prepare-the-app) and the pinned local LiveKit server. Keep loopback ports 18787, 17880 and 17882 free. Run one test at a time. Each command creates two disposable simulators, enrolls a temporary pair and compares their keys. The regular app buttons end at peer acceptance. The [hosted XCTest](../SecureComTests/SimulatorMicrophoneTests.swift) invokes the model’s internal Join action after both peers have accepted.

```bash
bash scripts/test-initial-audio.sh --denied-only
```

With permission denied, the preflight and Join must leave both phones off. No token, presence, room or renewal is allowed. The following command also **uses the Mac microphone and speakers briefly**. Run it only with permission, in a quiet setting where short playback or echo is acceptable. No audio is recorded. Media stays on the local simulator pair and loopback server.

```bash
bash scripts/test-initial-audio.sh --microphone
bash scripts/test-initial-audio.sh --microphone-reversed
```

The [runner](../scripts/test-initial-audio.sh) verifies the signed Developer app before adding XCTest, then compares its code, metadata and all three framework binaries to the hosted copy. It first checks denial and an unexpected session replacement. The first normal attempt after restarting both simulators is separate from the next attempt on the already running pair. The runner adds no audio warm-up, startup sleep or retry. Boot completion to test launch and launch to the call request are separate measurements.

Each endpoint must have one initial token and fresh service decisions for setup, activation and release. The final probe counts are frozen before system input. Require additional sends, incoming traffic and authenticated decoder insertions on both phones after input starts. Confirm both local stops, room deletion and service shutdown. These are short initial calls, with no lease renewal, automatic recovery, user-facing Live claim or acoustic quality measurement. The [synthetic qualification](protected-audio.md#exercise-the-boundaries) checks markers separately.

The command prints the private results directory. After a full run, keep that directory intact. The [offline checker](../scripts/verify-initial-audio.mjs) matches each temporary phone to its boot log for the first call, requires both XCTest methods to have run and checks the endpoint observations against the service activity. Replace the example path with the printed directory.

```bash
run=build/AudioSetup.XXXXXXXX
bash scripts/node.sh scripts/verify-initial-audio.mjs "$run"/{denied,replacement,cold,warm}-*
```

Keep failed attempts and their conditions alongside later results. Incomplete evidence cannot demonstrate success. The script removes the pair and disposable enrollment material. Keep local XCTest logs private.

## Sustained protected audio

Use the [same prerequisites](#initial-protected-audio). Each run starts with the real denial check. The [test bundle](../SecureComTests/SimulatorMonitoring.swift) then selects the packaged manual engine in an isolated foreground model. It supplies the two permission and system-input predicates needed to exercise the model while the OS denies microphone access. It rejects actual system input. Session checks, grants, packet progress, decoder insertions, timing, shutdown and room operations all run on the ordinary implementations. No synthetic controls ship in the app.

```bash
bash scripts/test-initial-audio.sh --monitor-smoke
bash scripts/test-initial-audio.sh --monitor-startup
bash scripts/test-initial-audio.sh --monitor-faults
bash scripts/test-initial-audio.sh --sustained
```

| Run | Required observations in both caller orders |
| --- | --- |
| Smoke | Five seconds of two-way progress, followed by End and confirmed retirement. |
| Startup | An immediate call after restarting the pair, then a warm attempt. Delay the caller’s setup flight and remove that participant on the local provider when the caller reaches binding and the other side reaches arming. Neither side may start input or playout. Verify [actual publication delays](protected-audio.md#exercise-the-boundaries) separately. |
| Faults | Deny the renewal, replace a session, suspend only the local media server for 2.55 seconds, then withhold confirmation beyond the original lease in separate calls. Both endpoints must stop autonomously. |
| Sustained | One minute, five minutes with service faults and ten minutes. Track the same two participants and publications independently on the local provider. Suppress Live eligibility during stale service state. Require both authenticated directions and multiple rotations and renewals without a second token. |

The five-minute run changes the responses to separate renewal requests on **each phone**. It supplies 429, 500, 502, 503 and 504 with and without a one-second retry floor, drops a response and delays another past the freshness window. The service may already have committed its decision. The app must still keep its old bound until both sides of the [local renewal check](approval-service.md#established-audio) succeed. The test counts unsuccessful checks and fresh read confirmations separately from the expected presence rotations. A stalled stream must stop near its last proof deadline. A refused extension must keep delivering protected frames through the earlier lease and stop near its expiry. Both phones wait separately for local retirement, End acknowledgment and confirmed server cleanup.

Use the printed private directory to recheck the evidence. Supply the actual scenario paths for that command. For example, after a full sustained run use the following commands.

```bash
run=build/AudioSetup.XXXXXXXX
bash scripts/node.sh scripts/verify-initial-audio.mjs "$run"/denied-*
bash scripts/node.sh scripts/monitor-audio.mjs "$run"/{minute,faults,soak}-*
```

Both installed-app readers compare each phone’s final receives with the other phone’s final sends. A surplus fails even if the earlier progress samples looked consistent or opposite differences cancel in the total. Record unmatched sends separately. These untimed counters cannot establish when or why a frame went missing.

Each monitored endpoint reports when its test loop left the call, when it first saw a retired local engine, when the service reported the call ended and when cleanup was clear. The test samples all three conditions every 10 ms under one ten-second limit. The local engine can finish before or after the service reply. These observations include scheduling delay. They cannot establish the precise instant the hardware stopped. Each call still requires the provider's independent closure check.

Measure the call from the first observed progress, even if writing its record was delayed. The offline reader requires closure in under eight seconds for a stall, 16 seconds for denial or replacement and 40 seconds for expiry. These limits include test and service overhead. The engine enforces its own earlier cutoffs.

Use `--legacy-combined-stop` after `scripts/monitor-audio.mjs` only when replaying earlier combined shutdown evidence. It cannot distinguish the local and remote delays. New runs always require separate observations.

Keep retirement counts separate from acoustic evidence. A render callback measures engine activity. It cannot establish that someone heard a particular frame. These hosted runs make no claim about user-interface presentation, physical devices or network switching.

## Release build checks

From the Git root, run these checks without launching an app, starting a call or changing a simulator enrollment. The first two commands are for setup. The installer checks the pinned macOS archive and keeps Node under `build/Toolchain`. Keep that directory available to the local Mac app.

```sh
bash scripts/install-node.sh
bash scripts/node.sh npm ci --prefix Backend
/usr/bin/python3 -B scripts/protected-app.py prepare "$archive"
bash scripts/check-build-policy.sh
for variant in standard instrumented developer; do
  bash scripts/build-simulator-variant.sh "$variant" || break
done
bash scripts/build-diagnostics-mac.sh
bash scripts/node.sh scripts/release-check.mjs verify
# For a separate staging tree containing SimulatorBuild and Current, use
# bash scripts/node.sh scripts/release-check.mjs verify-stage "$staging_root"
bash scripts/node.sh scripts/release-check.mjs sources
```

Each iOS product has its own directory in `build/SimulatorBuild`. All use the same [verified distribution](../Vendor/ProtectedApp/archive.sha256) and `com.ymangt.SecureCom` application identifier. Build numbers distinguish variants. They retain the previous version metadata during development.

| Mac choice | `SC_VARIANT` | Configuration | Build | Phone logging available | Developer interface |
| --- | --- | --- | --- | --- | --- |
| Production | `standard` | Release | 40001 | No | No |
| Production with Diagnostics | `instrumented` | Release, simulator only | 40002 | Yes | No |
| Developer Debug under Advanced tools | `developer` | Debug | 40003 | Yes | Yes |

Xcode defaults to `standard` for Release and `developer` for Debug. [Mac Diagnostics](diagnostics.md#choosing-a-simulator-build) opens with `instrumented` selected on the regular simulator service. New Test keeps the current selection while the app is open. Selecting a build alone starts no recording. The installed Debug option skips building, installation and Mac performance sampling. Signed phones support only the two Xcode defaults.

Build 40004 (Optimized Developer) is retired. Preserve its identifier in archived evidence. Verify that old reports open and that the retired build, its developer UI flag and the old `SC_TEST_FLAGS` override fail before installation. Ignore stale build folders when checking a new release manifest.

**Artifact verification.** The [bundle verifier](../scripts/protected-app.py) checks the application’s direct dependency, the exact embedded frameworks, signed image contents, required symbols, privacy files and notices. The [mutation tests](../scripts/test-protected-app.py) change private copies only. Run `python3 -B scripts/test-protected-app.py "$app" iphonesimulator` with a built simulator app, or use `iphoneos` with a generic phone build. The release checker also verifies identity, signing, platform, capture policy and developer markers. The Mac stage checks its production dependencies, controller and backend. These local checks do not establish distribution signing.

**Build record.** The verify command writes `build/release-manifest.json` after checking all three iOS images, the packaged Mac app and the shared source fingerprints. It records the revision, local changes flag, toolchain, dependency versions, backend, controller and media server identity. Set `SECURECOM_LIVEKIT_BIN` to the server path when using an external installation. The manifest records no enrollment credentials.

**Dependency review.** Use `bash scripts/node.sh scripts/release-check.mjs dependencies "$w/SourcePackages"` with the [independent SDK build](protected-audio.md#reproduce-a-candidate). It checks the source snapshot, local edits, license files, resolved revisions, archive metadata and four upstream iOS binaries against [reviewed pins](../Vendor/dependencies.json). The app uses a local package and has no separate SwiftPM checkout of the stock SDK. Repeat the SDK checks from an empty cache for release.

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

Run the Swift call lifecycle tests on one booted simulator. Get its ID from `xcrun simctl list devices booted`. Keep the [paired microphone test](#initial-protected-audio) in its own runner.

```sh
JOHN_SIMULATOR_ID='john-simulator-id'
xcodebuild -project SecureCom.xcodeproj -scheme SecureComChecks -destination "id=$JOHN_SIMULATOR_ID" \
  -parallel-testing-enabled NO -only-testing:SecureComTests -skip-testing:SecureComTests/SimulatorMicrophoneTests test
```

### Isolated Swift fixtures

See [pairing and approval checks](pairing.md#run-the-checks) for read-only enrollment, Keychain rollback, bounded HTTP, the isolated verification screen and the public consumer. For the previous stock call tests, use `bash scripts/test-stock-history.sh "$w" "$FIXTURE_SIMULATOR_ID"` with a private absolute directory and disposable simulator. It extracts the pinned v0.4 sources to an isolated test host. The current app contains no legacy audio path.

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

Run `npm --prefix Backend run demo:status` in a second Terminal tab while the local simulator services are running. It reports LiveKit’s room, participant and active microphone track counts. For the current app, check for zero rooms, participants and active microphones before approval, while both phones show peer acceptance and after End. These point samples complement the provider calls and socket observations in the disposable test.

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

The current pass conditions are in the [two-simulator check](#two-simulator-smoke-test). The results below describe earlier versions with media enabled.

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
