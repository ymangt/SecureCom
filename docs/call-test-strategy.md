# Choosing a call test

[Commands and prerequisites](testing.md) · [v0.5 results](release-v0.5.md) · [Historical v0.4 results](release-v0.4.md#40-call-simulator-run) · [Hardware checklist](diagnostics-hardware.md)

## Which check to run

Pick a check that observes the behavior you changed. Keep paired runs serial because they share ports and services. A fast service test can establish that a request was denied. Checking whether the microphone stayed off also requires evidence from the phone.

| Change | First check | Follow-up |
| --- | --- | --- |
| Service, evidence reader or driver | [Fast regression](testing.md#fast-functional-checks) | Replay a retained failure and a known pass when the reader changes. |
| Pairing, signatures or relay | [Public Apple selection](testing.md#public-apple-tests) | Use the [disposable pair](testing.md#two-simulator-smoke-test) in both layouts. Check acceptance on both phones and that audio stays off. |
| Permission, activation or local shutdown | [Deny microphone access](testing.md#initial-protected-audio) | With permission, check the first and next calls using system input, in both caller orders. |
| Lease renewal or stalled audio | [Sustained simulator tests](testing.md#sustained-protected-audio) | Check both senders and receivers through rotations, outages, denial and expiry. |
| Synthetic playback or frame accounting | [Media fixtures](protected-audio.md#exercise-the-boundaries) | Compare delivery, order and elapsed time independently. Keep [restart checks](protected-audio.md#calls-after-a-restart) separate from warm trials. |
| Release candidate | [Release checks](testing.md#release-build-checks) and [acceptance criteria](e2ee-acceptance.md) | Record the revision, unresolved observations and physical-device gaps. |

Use the [v0.4 campaign](expanded-campaign.md) for historical comparisons. Its Live and Join controls belong to the earlier app. The current controls stop at peer acceptance.

### No simulators

From the project root with the [local Node runtime and dependencies](simulator-setup.md#prerequisites) installed, run

```sh
bash scripts/test-fast.sh
```

The fast suite checks the backend, reusable test readers and drivers with temporary data. It places no live calls.

### One simulator, no UI gestures

Follow the [Swift test selection](testing.md#backend-and-swift-tests) to exercise the model on a disposable simulator. It excludes the paired microphone suite. Historical pause and rejoin tests use the [isolated stock test host](testing.md#isolated-swift-fixtures).

### Two simulators, automated UI

For the current app, use the [two-simulator runner](testing.md#two-simulator-smoke-test). Test a lost reply, cancellation, an interrupted relay read and End. A late message must never restart a cancelled attempt. Confirm both phones stay off even when permission is available.

## Historical Live and recovery campaigns

**Use only with the earlier audio-capable app.** The [campaign snapshot](https://github.com/ymangt/SecureCom/blob/e0fc1c8118c1079ba4e2ec822efebd282a3f7234/docs/diagnostics.md#repeatable-release-measurements) contains the matching setup. These commands update the enrolled simulators in place and use the microphone. Export `SC_TEST_A` for John, `SC_TEST_B` for Mark and `SC_AXE_BIN` for AXe. Stop existing recordings, calls and the managed backend first.

A normal call (A) and a force quit with deliberate rejoin (B) each ran on Standard Release and Release with Diagnostics. One block covers those four combinations. The [eight-call run](expanded-campaign.md#what-runs) adds four edge cases. Ten shuffled blocks of four test repeatability. Choose one command.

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

In the December 23 v0.4 comparison, all eight calls passed. Keep Device Hub visible by default. The windowless batch took longer and produced more delayed screen observations.

The same iPhone 17 Pro Max simulator pair ran iOS 27.2 with both Release images built in Xcode 27.3. Both batches used the same scenario order, local service and observation windows. Start with both windows closed and run the commands in order.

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

The windowless batch took 11.41 seconds longer. In the second trial alone, reaching the start marker took 12.98 seconds without windows and 6.17 seconds with them. With one batch per mode in fixed order, startup variability and cache effects remain possible.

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

All four recoveries showed a verified exit, peer pause, deliberate rejoin and cleanup. Each mode populated the same 200 fields, but five of 22 screen observations changed quality. A delayed read exceeds one second or spans an observation window over 1.5 seconds. Standard collects external evidence only. A force quit leaves the final log tail unknown, even when the drop count is zero.

## Where the time went in the earlier 40 calls

I rechecked the [December 21 campaign](release-v0.4.md#40-call-simulator-run) using [the release reader](../scripts/release-results.mjs) with `SC_REQUIRE_ACCEPTANCE=1`, `SC_VERIFY_RECOVERY=1` and `SC_VERIFY_RENEWAL=1`. All 40 distinct saved trials passed both security and performance checks. This was an offline review of v0.4, separate from the eight calls above.

| Historical measurement | Time |
| --- | ---: |
| One normal call, median of 20 | 34.6 s |
| One recovery, median of 20 | 55.9 s |
| Four consecutive calls covering all combinations, median of ten blocks | 2 min 59 s |
| [Separate four targeted calls](release-v0.4.md#four-targeted-calls), including their own setup | 3 min 51 s |
| Full 40-call campaign | 31 min 42 s |

The 40 calls included 620 seconds of deliberate waits. Preserve the seven-second CPU sample and four-second idle observation. Recovery adds four seconds after process loss, one before Join Audio and four after Live returns.

Median wait from tap completion to a usable fresh read rose from 0.88 seconds in the first half to 2.30 in the second. Nine initial reads timed out in the second half. The driver recovered without repeating a tap. These delays include observation overhead. See the [original time breakdown and method](https://github.com/ymangt/SecureCom/blob/7169e29b776ff301341bcf339ca1558b6b18d52f/docs/call-test-strategy.md#where-the-time-went-in-the-earlier-40-calls).

## What Terminal can test

**Device control.** Apple supports [starting simulators from Terminal](https://developer.apple.com/documentation/xcode/interacting-with-devices-using-the-command-line). Use each simulator’s UDID because `booted` can select either phone. The [launcher](../DiagnosticsCollector/launch.mjs) already uses `xcrun simctl bootstatus <UDID> -b` when needed. Xcode 27.3’s `xcrun simctl help` lists installation, launch and termination. Its `help ui` and `help io` cover display settings and capture but offer no general tap or swipe command.

**UI checks.** The [smoke script](../scripts/simulator-smoke.sh) uses [`xcodebuild`](https://developer.apple.com/library/archive/technotes/tn2339/_index.html) to build once and run an XCTest role on each simulator. The [paired tests](../SecureComSmokeTests/TwoSimulatorCallTests.swift) use [XCUIAutomation](https://developer.apple.com/documentation/xcuiautomation) to tap controls and inspect their state. The [release driver](../scripts/release-regression.py) uses AXe for gestures and Diagnostics for fresh screen observations. Calling the model or backend directly skips those checks.

**Without Device Hub windows.** The [driver](../scripts/release-regression.py) accepts `--no-windows` and checks the choice on resume. It leaves existing windows alone. Both modes retain `together` and `deviceHub` for [build verification](../DiagnosticsCollector/performance.mjs) and [launch ordering](../DiagnosticsCollector/controller.mjs). The [window code](../DiagnosticsMac/Sources/DeviceHub.swift) schedules 220 ms per window, but launch and presentation can overlap. A full windowless 40-call campaign remains untested.

The [expanded baseline](expanded-campaign.md#which-times-to-compare-with-v05) separates app events from screen observations. The [driver tests](../scripts/test_release_regression.py) require a fresh observation before retrying a tap.

## What counts as a force quit

Scenario B exercises [swiping away the app preview](https://support.apple.com/en-us/109359). The [driver](../scripts/release-regression.py) opens the switcher with two simulated Home events. It verifies Mark’s SecureCom card, drags it up, checks process exit independently and waits for **Mic off · Waiting for peer audio** on John’s screen. It reopens SecureCom through Diagnostics, requires **Join Audio**, then checks **Live** on both screens and cleanup after hangup. The exact bottom-edge swipe and pause used to enter the switcher on a Face ID phone is outside this test.

Use `simctl terminate` or [`XCUIApplication.terminate()`](https://developer.apple.com/documentation/xcuiautomation/xcuiapplication/terminate%28%29) for a separate process-loss test. Neither command documents an app-switcher gesture. Apple distinguishes user dismissal from system termination in [background transfer handling](https://developer.apple.com/documentation/foundation/urlsessionconfiguration/background%28withidentifier%3A%29). A process exit alone cannot establish which path ran.

## Extending the protected path

Use the [isolated fixtures](testing.md#isolated-swift-fixtures) and the [media matrix](protected-audio.md#exercise-the-boundaries) to check both directions. The [v0.4 reader](../scripts/release-results.mjs) can check packet progress and recovery order. It cannot establish that the receiver decrypted the expected signal.

For each new UI transition, connect the screen observation to the underlying approval, media and shutdown evidence. Exercise both roles, including cancellation, an offline End and a subsequent call. Keep deliberate rejoin, replacement and fresh approval after relaunch distinct in the [acceptance checklist](e2ee-acceptance.md).

## What needs two physical iPhones

Apple documents [differences in simulator performance and features](https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices). Keep Face ID, key continuity, audible speech, physical microphone cutoff, route changes, interruptions and phone latency in the [signed hardware checks](diagnostics-hardware.md). Local room cleanup leaves remote provider enforcement unverified.
