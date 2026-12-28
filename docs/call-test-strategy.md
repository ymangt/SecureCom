# SecureCom call testing for v0.5

[Verification guide](testing.md) · [Release driver](diagnostics.md#repeatable-release-measurements) · [v0.4 results](release-v0.4.md#40-call-simulator-run) · [Hardware checklist](diagnostics-hardware.md)

**Phase 3.1.** Run [the fast checks and disposable pair](testing.md#two-simulator-smoke-test) for changes to approval, peer acceptance and End. Exercise both roles with microphone permission denied and granted. These controls keep audio off in every case. Use the [separate simulator audio check](testing.md#initial-protected-audio) for denial, replacement, first call after boot, warm call and confirmed shutdown.

**Media campaigns.** The eight and forty calls below exercised v0.4. They expect Live. Adapt them to protected media before using them for v0.5. Keep the [eight-call regression](expanded-campaign.md) for changes that cross both phones and the 40-call run for reliability. The shorter run covers all four release combinations once and adds four instrumented edge cases.

The [release driver](../scripts/release-regression.py) already operates both simulators from Terminal. By default it runs two Standard calls. The [v0.4 campaign](release-v0.4.md#40-call-simulator-run) used ten shuffled blocks of four calls. Each block ran the following two scenarios on Standard Release and Release with Diagnostics.

| Scenario | What the driver does | UI input in the campaign |
| --- | --- | ---: |
| A · Normal | John calls Mark. Both approve and reach Live. Mark hangs up. | 20 calls × 4 taps |
| B · Recovery | Mark calls John. Both approve and reach Live. Mark quits, reopens and taps Join Audio. Both return to Live. John hangs up. | 20 calls × 5 taps, plus app-switcher gestures |

These are **four combinations repeated ten times**. All 40 use the app interface. One block exercises all combinations once and gives much less evidence about intermittent failures. The [earlier campaigns](release-v0.4.md#earlier-evidence-and-open-issues) reached attempts 22 and 39 before an unverified exit and an ambiguous packet sample respectively.

## Which check to run

| Change | Start here | Evidence still needed |
| --- | --- | --- |
| Backend, report reader or test driver | Run the checks below without a simulator. | App behavior, real media and visible controls. |
| Approval, pause, lease, rejoin or shutdown logic | Run the Swift tests on one simulator. They drive the model with controlled inputs. | OS termination, two live clients and the media service. |
| One recovery issue | Run B once with Diagnostics. | Standard behavior, normal calls and repetition. |
| A change that affects both apps | Run the eight-call regression. | Long-run reliability. |
| Release candidate or reliability investigation | Run all 40 on the same candidate. Keep separate targeted cases for any new behaviors. | The v0.5 media checks below and, later, hardware validation. |

This is a proposed cadence. It follows [Apple’s testing guidance](https://developer.apple.com/documentation/xcode/testing). Keep paired calls serial because the [simulator profiles](simulator-setup.md#pick-the-enrollment-profile) share services and ports.

### No simulators

From the project root with the [local Node runtime and dependencies](simulator-setup.md#prerequisites) installed, run

```sh
bash scripts/test-fast.sh
```

The [backend tests](../Backend/test.mjs) use temporary local services for approvals, expiry, renewal and cleanup. The [acceptance tests](../scripts/release-acceptance.test.mjs) check verdicts against fixtures. The [driver tests](../scripts/test_release_regression.py) exercise the campaign plans, delayed observations, tap retries, window selection on resume and preservation of failed attempts with simulated inputs. The command also checks the hardware worksheet, selected collector behavior and the [synthetic audio fixture](e2ee-acceptance.md). None places a live call.

### One simulator, no UI gestures

Use a booted test simulator for the [Swift tests](testing.md#backend-and-swift-tests). Select the unit test target explicitly because the [scheme](../SecureCom.xcodeproj/xcshareddata/xcschemes/SecureComChecks.xcscheme) also includes UI tests.

```sh
xcodebuild -project SecureCom.xcodeproj -scheme SecureComChecks \
  -destination "id=$JOHN_SIMULATOR_ID" -parallel-testing-enabled NO \
  -only-testing:SecureComTests test
```

For the force-quit example, [CallModelTests](../SecureComTests/CallModelTests.swift) already checks both halves separately. `testAbsentPeerPausesAndOnlyFreshProgressCanRepublish` simulates peer loss and checks input stays off through insufficient progress. `testRelaunchKeepsApprovalButRequiresDeliberateAudioReturn` constructs a new model with saved state and checks that audio waits for explicit intent. The paired test connects those behaviors to an actual process exit.

### Two simulators, automated UI

Choose **one** command after following the [release setup](diagnostics.md#repeatable-release-measurements). Use the enrolled `iphone17` pair, microphone permission, verified local services and AXe. Export `SC_TEST_A` for John, `SC_TEST_B` for Mark and `SC_AXE_BIN` for the AXe executable. Stop existing calls, recordings and the managed backend first. The driver updates the apps in place and uses the microphone.

```sh
# One instrumented recovery
python3 scripts/release-regression.py --variant instrumented --scenario B --repeat 1

# One block of four
python3 scripts/release-regression.py --variant both --scenario both --repeat 1 --seed 42

# Eight calls for a timing baseline. This restarts the selected idle simulators.
python3 scripts/release-regression.py --expanded --fresh --seed 42

# Ten blocks of four
python3 scripts/release-regression.py --variant both --scenario both --repeat 10 --seed 42
```

Keep the [existing acceptance checks](diagnostics.md#repeatable-release-measurements) for every trial. Preserve both approval records, independent Live and idle observations, revocation, provider cleanup and enrollment continuity. Retain the additional instrumented checks for shutdown, packet progress and recovery ordering. Preserve failed and inconclusive attempts. The driver stops after a failed call and allows retries only for eligible setup failures.

## Device Hub comparison

**December 23, 2026 · Eight new simulator calls.** All eight passed. Keep the visible workflow as the default. Windowless mode preserved measurement coverage in this experiment and produced more delayed screen observations. It did not save time overall.

I booted the same enrolled iPhone 17 Pro Max simulator pair on iOS 27.2, prepared both Release images with Xcode 27.3 and used a separate private Diagnostics library. With both windows initially closed, I ran the two commands below in order. The [Mac session](../DiagnosticsMac/Sources/Library.swift) skipped window presentation only for the first batch. Both used the same [paired test](../DiagnosticsMac/Tests/DeviceHubTests.swift), image per variant, local server, scenario order, observation windows and acceptance rules.

```sh
python3 scripts/release-regression.py --variant both --scenario both --repeat 1 --seed 42 --no-windows
python3 scripts/release-regression.py --variant both --scenario both --repeat 1 --seed 42
```

| In run order | Without windows | Visible |
| --- | ---: | ---: |
| B · Diagnostics recovery | 54.93 s | 51.58 s |
| A · Standard normal | 39.04 s | 31.46 s |
| B · Standard recovery | 50.89 s | 50.53 s |
| A · Diagnostics normal | 31.75 s | 31.62 s |
| **Full driver including final revalidation** | **176.74 s** | **165.33 s** |
| First call action through both screens idle, summed over four calls | 109.89 s | 110.91 s |

The windowless batch took **11.41 seconds longer**. The second trial alone spent 12.98 seconds reaching the session’s `started` marker without windows and 6.17 seconds with them. The active call intervals differed by about one second in total. One batch per mode in fixed order cannot separate window effects from startup variability or caches. An independent Mac window count sampled roughly every half second found no Device Hub process in all 351 windowless samples and two visible windows during each control run’s call actions.

### Evidence comparison

| Across four calls per mode | Without windows | Visible |
| --- | ---: | ---: |
| Security checks passed | 44/44 | 44/44 |
| Performance verdicts passed | 4/4 | 4/4 |
| App-switcher force quits and successful rejoins | 2/2 | 2/2 |
| Button taps / retries | 18 / 0 | 18 / 0 |
| Populated measurements across 136 report rows | 200 | 200 |
| Completed screen reads / unavailable | 228 / 0 | 221 / 0 |
| Bounded / delayed transition observations | 17 / 5 | 20 / 2 |
| Recorded events / reported drops | 1,496 / 0 | 1,507 / 0 |
| Flat outgoing packet samples during the instrumented pause | 11 | 10 |

I reran the [strict reader](../scripts/release-results.mjs) on the saved revisions and compared each matching pair. Report file types, source coverage, event types by source, warning categories and counts, security verdicts and populated metric fields matched. Only four of 200 displayed values matched exactly. Counts, clocks, CPU, memory and sampled timings vary across independent calls. [Screen quality](../scripts/performance.mjs) changed for five of 22 observations. Four were delayed only without windows, one only with windows. All five concerned initial or returning Live. A delayed label means the read exceeded one second or the observation window exceeded 1.5 seconds.

All four recoveries recorded the app-card swipe, process exit, peer pause, deliberate rejoin, renewed authorization, both screens Live again, hangup and cleanup. In the instrumented recovery, the app’s pause was bounded at 66–71 ms after backend link loss without windows and 65–69 ms with them. The Mac observed pause 1,150 ms and 694 ms after its process-loss observation respectively. The clocks and starting events differ. Keep the two measures separate.

Both Standard runs per mode have external evidence only. The interrupted process in both instrumented recoveries has an unknown final log tail by design. Zero reported drops cannot recover that tail. No physical microphone test was performed. The private reports and comparison files stay outside Git.

## Where the time went in the earlier 40 calls

I rechecked the [December 21 campaign](release-v0.4.md#40-call-simulator-run) using [the release reader](../scripts/release-results.mjs) with `SC_REQUIRE_ACCEPTANCE=1`, `SC_VERIFY_RECOVERY=1` and `SC_VERIFY_RENEWAL=1`. All 40 distinct saved trials passed both security and performance checks. This was an offline review of v0.4, separate from the eight calls above.

| Historical measurement | Time |
| --- | ---: |
| One normal call, median of 20 | 34.6 s |
| One recovery, median of 20 | 55.9 s |
| Four consecutive calls covering all combinations, median of ten blocks | 2 min 59 s |
| [Separate four targeted calls](release-v0.4.md#four-targeted-calls), including their own setup | 3 min 51 s |
| Full 40-call campaign | 31 min 42 s |

The following estimates divide the 1,901.8 seconds into nonoverlapping intervals. Each row includes any app work that occurred during the interval. Removing a command or window would not necessarily save that time.

| Interval | Seconds |
| --- | ---: |
| Deliberate waits, 11 seconds in A and 20 in B | 620.0 |
| Tap command return to first usable new screen read on that simulator | 340.1 |
| Trial setup through both apps ready to dial | 324.7 |
| Reserved control to AXe tap command return, 180 taps | 305.3 |
| App-switcher entry through confirmed absence, plus relaunch request to completion | 166.3 |
| Final checks, teardown and result writing after the observation tail | 85.0 |
| Other transitions and coordination, including waiting for both screens | 60.5 |

The [driver](../scripts/release-regression.py) waits seven seconds after both screens show Live for the CPU measurement and four after both return to idle. Recovery adds four seconds after process loss, one before Join Audio and four after Live returns. Preserve those windows for comparable release results. The table counts the switcher’s own waits with the gesture.

**The clearest slowdown came after taps.** The first 20 calls took 14 min 24 s and the last 20 took 17 min 17 s. Each half had the same mix and 90 taps. The median wait from tap return to a usable fresh screen read rose from 0.88 to 2.30 seconds. Those waits totaled 85.4 and 254.7 seconds respectively. Nine initial reads timed out in the last half, but the driver recovered without repeating a tap. These intervals include observation delays. They cannot establish how quickly the app responded or why the observer slowed.

**Measurement method.** I used private batch metadata and saved [monitor samples](../DiagnosticsCollector/performance.mjs). Elapsed time runs from the plan file write to the last individual accepted result, excluding final batch revalidation. Each trial starts at the preceding result or the plan. I matched each logged tap completion to the first read requested at or after it on the same simulator that returned a nonempty state other than `away`. All 180 reads finished by the next driver event. Missing reads count toward elapsed time. The numbers are rounded and host-specific. No private reports, IDs or enrollment files are included here.

## What Terminal can test

**Device control.** Apple supports [starting simulators from Terminal](https://developer.apple.com/documentation/xcode/interacting-with-devices-using-the-command-line). Use each simulator’s UDID because `booted` can select either phone. The [launcher](../DiagnosticsCollector/launch.mjs) already uses `xcrun simctl bootstatus <UDID> -b` when needed. Xcode 27.3’s `xcrun simctl help` lists installation, launch and termination. Its `help ui` and `help io` cover display settings and capture but offer no general tap or swipe command.

**UI checks.** The [smoke script](../scripts/simulator-smoke.sh) uses [`xcodebuild`](https://developer.apple.com/library/archive/technotes/tn2339/_index.html) to build once and run an XCTest role on each simulator. The [paired tests](../SecureComSmokeTests/TwoSimulatorCallTests.swift) use [XCUIAutomation](https://developer.apple.com/documentation/xcuiautomation) to tap controls and inspect their state. The [release driver](../scripts/release-regression.py) uses AXe for gestures and Diagnostics for fresh screen observations. Calling the model or backend directly skips those checks.

**Without Device Hub windows.** The [driver](../scripts/release-regression.py) accepts `--no-windows` and checks the choice on resume. It leaves existing windows alone. Both modes retain `together` and `deviceHub` for [build verification](../DiagnosticsCollector/performance.mjs) and [launch ordering](../DiagnosticsCollector/controller.mjs). The [window code](../DiagnosticsMac/Sources/DeviceHub.swift) schedules 220 ms per window, but launch and presentation can overlap. A full windowless 40-call campaign remains untested.

**Post-tap timing.** In the first and second halves of the historical 40, the median duration of the first usable query after a tap rose from 800 to 2,033 ms. Other usable queries stayed around 640 ms. The [development baseline](expanded-campaign.md#which-times-to-compare-with-v05) starts from a fresh simulator boot, reports the app’s clock-aligned updates separately and narrows the observation interval during the transition to Live. The [driver tests](../scripts/test_release_regression.py) still require fresh observations before a retry.

## What counts as a force quit

Scenario B exercises [swiping away the app preview](https://support.apple.com/en-us/109359). The [driver](../scripts/release-regression.py) opens the switcher with two simulated Home events. It verifies Mark’s SecureCom card, drags it up, checks process exit independently and waits for **Mic off · Waiting for peer audio** on John’s screen. It reopens SecureCom through Diagnostics, requires **Join Audio**, then checks **Live** on both screens and cleanup after hangup. The exact bottom-edge swipe and pause used to enter the switcher on a Face ID phone is outside this test.

Use `simctl terminate` or [`XCUIApplication.terminate()`](https://developer.apple.com/documentation/xcuiautomation/xcuiapplication/terminate%28%29) for a separate process-loss test. Neither command documents an app-switcher gesture. Apple distinguishes user dismissal from system termination in [background transfer handling](https://developer.apple.com/documentation/foundation/urlsessionconfiguration/background%28withidentifier%3A%29). A process exit alone cannot establish which path ran.

## Where to add v0.5 coverage

Run the two [isolated fixture schemes](testing.md#isolated-swift-fixtures) before extending the UI matrix. The [v0.4 acceptance reader](../scripts/release-results.mjs) can check packet progress and recovery ordering. It cannot tell whether the receiver decrypted the intended audio.

1. **Approval and key confirmation without a microphone.** Use disposable identities and public fixtures. Drive [CallModel](../SecureCom/CallModel.swift) and [CallAttemptDriver](../SecureCom/CallAttemptDriver.swift) through their injected dependencies. Change the peer, call, version or confirmation timing one at a time. Check that audio stays off, a late result cannot restart a canceled call, and the UI never claims a protected call prematurely.
2. **Protected media without repeated human interaction.** Build a separate test using the pinned SDK, a synthetic signal and controlled receivers. Exercise both directions at startup, republish and full reconnect. Check the first and last frames at each transition, including time before protection is ready. Verify the correct receiver recovers the signal, a receiver without the key cannot, and no unprotected frames were sent. A decode failure alone is inconclusive. See the SDK’s [frame-discard option](../Vendor/client-sdk-swift/Sources/LiveKit/E2EE/KeyProvider.swift), [handler installation](../Vendor/client-sdk-swift/Sources/LiveKit/E2EE/E2EEManager.swift) and [reconnect handling](../Vendor/client-sdk-swift/Sources/LiveKit/Core/Room.swift).

The [v0.5 acceptance plan](e2ee-acceptance.md) separates fixture checks from future protected-media tests. The expanded campaign already covers reverse roles, a decline and a hangup while the caller is absent. Add delayed approval, cancellation, offline hangup and a subsequent call as focused cases. If relaunch requires fresh approval, explicitly test the new safe outcome and report it separately from v0.4 rejoin.

## What needs two physical iPhones

Apple documents [differences in simulator performance and features](https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices). Keep Face ID, key continuity, audible speech, physical microphone cutoff, route changes, interruptions and phone latency in the [signed hardware checks](diagnostics-hardware.md). Local room cleanup leaves remote provider enforcement unverified.
