# Release calls after the microphone pause changes

**After a force quit, the Mac saw the other mic paused about four seconds sooner.** In Standard Release that interval fell from 5,033 to 978 ms. CPU time dropped in every matched call. Initial audio publication and complete microphone shutdown at normal hangup took longer in the instrumented builds. Eight additional recovery attempts expired. The most important remaining reliability issue is a late rejoin that can return to Live briefly before authorization expires.

[80 calls and their measurements (CSV)](release-pause-trials.csv) · [Previous 40 calls](release-recovery-benchmark.md) · [Test setup](diagnostics.md#repeatable-release-measurements)

## What the Mac observed

The comparison uses 10 earlier and 10 new calls per row. A is a normal call. B includes a force quit and rejoin. Each cell shows the earlier and new medians in milliseconds with the percent change. Lower is faster. The final fraction counts matched blocks where the new value was lower.

| Build and scenario | Approval to both Live | Rejoin request to both Live | Process loss poll to mic paused | Revocation to both ready |
| --- | ---: | ---: | ---: | ---: |
| Standard A | 1,619 → 1,874.5 (+15.8%, 3/10) | — | — | 397 → 448 (+12.8%, 6/10) |
| Standard B | 1,591 → 2,392.5 (+50.4%, 2/10) | 2,461 → 2,387.5 (−3.0%, 8/10) | 5,032.5 → 977.5 (−80.6%, 10/10) | 501 → 1,441.5 (+187.7%, 1/10) |
| Diagnostics A | 1,591 → 1,627.5 (+2.3%, 4/10) | — | — | 401 → 392.5 (−2.1%, 5/10) |
| Diagnostics B | 1,482 → 4,538 (+206.2%, 1/10) | 2,454.5 → 2,473 (+0.8%, 5/10) | 5,016.5 → 982.5 (−80.4%, 10/10) | 436.5 → 618 (+41.6%, 3/10) |

The Mac measures receipt of a matching accessibility result on the slower phone. Approval starts when the backend grants access. Rejoin starts at the new token request and excludes the interruption, relaunch and time spent tapping Join. The pause observation uses John’s phone alone. It requires a query started after the first process-absent poll in both cohorts. A separate exit-notification timeline below includes earlier matching results.

**Why the large screen delays matter.** The old batch had 12 unavailable reads in eight calls. The new one had 36 in 19. In Test 0139 both phones updated Live state within 1,124 ms but the Mac observed both at 11,431 ms. In 0148 the apps updated Live after rejoin at 1,750 ms and the Mac took 11,947 ms. In 0127 the call controls were enabled at about 22 ms and the Mac saw both ready at 8,800 ms. All are included. Gaps can obscure a real change in the other direction as well. Standard Release cannot provide the internal timestamps needed to resolve its exact delays.

**Ready to call.** The previous study discarded reads that crossed revocation. Recomputing both cohorts with the current rule changed 38 earlier and 34 new observations. The CSV retains the former calculation as `strictIdle`. For example, the earlier Standard B median is 501 ms with the correction and 1,324.5 ms under the old calculation. Comparing the old calculation with the new one would misstate the change. The Mac-ready metric remains vulnerable to missed observations.

## Did the microphone stay on?

In all 20 new B calls the backend reported one interrupted connection belonging to Mark. No completed A call had a link interruption. In all ten new instrumented B calls John’s pause was triggered by the backend interruption. The following intervals have different origins and cannot be added as independent durations.

| New evidence | Median | Range | Calls |
| --- | ---: | ---: | ---: |
| Mac exit notification to backend signal | 151 ms | 150–152 | 20 |
| Mac exit notification to John starting the pause | 154 ms | 153–156 | 10 |
| Backend signal to John confirming the pause | 85.9 ms | 72–125 | 10 |
| Mac exit notification to John confirming the pause | **237.5 ms** | **223–276** | 10 |
| Mac exit notification to first returned paused screen | 787.5 ms | 371–1,184 | 20 |

The exit notification can arrive after kernel exit and the phone comparison assumes the simulator and Mac share a clock. These are estimates. The original campaign did not collect this notification. Its first absent poll preceded confirmed pause by a median of 4,444.5 ms. In the new batch that poll arrived 26–490 ms after the notification and four times **after** confirmed pause in the instrumented calls. A negative poll-relative value in the CSV is a sampling artifact. The comparable percentage above uses the same screen measurement in both batches.

John’s sender can still transmit between Mark’s exit and local cutoff. The new gap was too short for two fresh sender readings inside it. There is no basis for a zero-packet claim. The older readings showed a median increase of 130 packets between sampled points in the pre-pause interval. The pause operation itself took a median 84.4 ms previously and 82.6 ms now. Most of the gain came from detecting the interruption sooner.

All 122 recorded sender readings between confirmed pause and restarting input were flat within their respective calls. Rechecking SDK timestamps left 119 distinct readings at least 100 ms inside both boundaries, also flat. Every instrumented B recovery showed publication by the returning phone, two fresh increases on one replacement stream and another current authorization check before John restarted input. The waiting phone cannot restart from connection recovery alone. Standard Release has no equivalent packet telemetry. None of these tests measures remote audibility or physical microphone hardware.

## CPU and memory

The CPU columns sum interpolated process CPU milliseconds for the two apps after the backend grant. The first second is part of the seven-second interval. Peak memory is the larger sampled process peak in MiB. The CPU windows exclude the later force quit. The Mac, approval service and media server are outside these numbers.

| Build and scenario | First second | First seven seconds | Sampled peak MiB |
| --- | ---: | ---: | ---: |
| Standard A | 718.8 → 452.5 (−37.0%) | 1,930 → 1,647 (−14.7%) | 365.0 → 363.2 |
| Standard B | 632.3 → 417.2 (−34.0%) | 1,803.5 → 1,576.5 (−12.6%) | 366.1 → 364.6 |
| Diagnostics A | 655.1 → 423.8 (−35.3%) | 1,875.5 → 1,698.5 (−9.4%) | 368.5 → 365.9 |
| Diagnostics B | 642.7 → 402.2 (−37.4%) | 1,845.5 → 1,463 (−20.7%) | 369.0 → 368.3 |

Seven-second CPU fell in 40/40 matched pairs. The combined Standard Release median fell from 1,883.5 to 1,629 ms (−13.5%). Across both builds, the 31 matched pairs with sufficient evidence of Live during seconds 4–7 used a median 568.5 → 515.9 ms (−9.3%). The other nine lacked qualifying observations in at least one cohort. A slower start can shift work outside the first second. These data do not measure battery life or isolate the cost of Diagnostics.

Two separate Standard A Time Profiler runs on John’s simulator (0092 and 0095) guided the logging change. In the seven seconds after grant, samples containing string interpolation fell from 41 to 10. Total samples went from 795 to 878 and those with WebRTC frames rose from 292 to 379. One profile per build can identify work worth inspecting but cannot attribute the CPU improvement to any one change. The extended call in 0095 also stayed up across normal presence rotation.

## Where time changed inside the phones

For these comparisons only Release with Diagnostics has phone events. The table pools A and B equally unless marked B. Cross-process times use the midpoint of clock-alignment bounds. A two-phone measurement takes the later endpoint or longer duration. Intervals can overlap and medians do not add.

| Measurement | Previous median, ms | New median, ms | Change |
| --- | ---: | ---: | ---: |
| Grant to room connection | 128.5 | 70.6 | −45.1% |
| Publish operation duration | 344.0 | 669.9 | +94.7% |
| Grant to published microphone | 473.7 | 740.8 | +56.4% |
| Later publication to later first incoming progress | 349.3 | 350.0 | +0.2% |
| Grant to both Live updates | 840.1 | 1,107.6 | +31.8% |
| B rejoin request to John’s restored mic | 1,065.6 | 1,005.4 | −5.6% |
| B rejoin request to both Live updates | 1,607.7 | 1,760.6 | +9.5% |
| Hangup tap to local mic shutdown confirmed | 99.8 | 153.5 | +53.8% |
| Revocation to peer mic shutdown confirmed | 123.1 | 164.9 | +33.9% |
| Revocation to peer sender mute confirmed | 121.2 | 39.3 | −67.6% |
| Revocation to both ended state updates | 22.1 | 21.9 | −0.9% |
| Revocation to both enabled call controls | — | 21.8 | New measurement |

**The startup slowdown is real in the instrumented cohort.** Every matched initial Live update took longer. Enabling the engine took about 0.08 ms in both cohorts. The following interval through publication rose from 343.9 to 669.8 ms. This locates the delay in the path that includes the SDK microphone request. The subsequent proof of packet progress took almost exactly as long as before. A controlled profile of audio publication under the same host conditions is needed to separate SDK work, scheduling and simulator audio initialization.

**Normal hangup differs from a force quit.** The peer’s sender muted sooner while complete stop confirmation took longer. The local engine switch rose from 88.9 to 149.5 ms and the peer switch from 95.4 to 123.4 ms. The local sender cutoff itself rose from 92.0 to 140.0 ms. Keep mute and engine verification separate. An enabled control does not prove completed teardown. A new audio session still waits for cleanup.

## Incomplete attempts and limits

The previous batch completed 40 of 45 attempts. This one completed **40 of 54** (0096–0149). The requested comparison uses only fully verified scenarios. All 14 other attempts are retained separately, including eight authorization expiries. This is an automation completion rate, not an estimate of production call reliability.

* 0097 never opened the app switcher. In 0098 the test driver stopped because the installed Python queue did not support a context manager. Explicit resource closing fixed it before another swipe.
* 0107 reached one approval only. In 0140–0142 the driver could not obtain John’s start control and the backend saw no call creation.
* 0105, 0111, 0113, 0114, 0116, 0117, 0118 and 0136 ended at the 35-second audio lease deadline. Four of those (0105, 0117, 0118 and 0136) showed both Live again before the deadline interrupted the planned hangup. The 35 seconds run from the last eligible check-in, which can precede process exit by many seconds. Token requests, screen reads and presence alone cannot renew a lease. In 0105 Mark’s new token request arrived about 6.9 seconds before expiry. The next regular check-in would have been too late.
* All five instrumented expiry attempts confirmed mic shutdown on both surviving app processes. In 0117 the first outgoing count logged during the pause came from an SDK sample 337 ms **before** confirmation. The next count was two packets higher. All 12 sampled counts inside the pause were flat. This cannot time those last two packets. The test remains outside the verified set.
* The first seven expiries involved a repeated swipe. After 0118 the driver used its more reliable continuous drag from the verified card center first. The same app-switcher exit, explicit join, hold durations and verification criteria applied. In 0136 the first Join tap left the control visible and the retry came about 14 seconds later. Mark’s simulator was restarted in place after 0118 and John’s after 0142. The two build images stayed constant throughout the batch. Completed retries with repeated flicks (0106, 0110 and 0115) and all slow observations were retained.
* 0091–0095 were profiling or preflight runs. The first profiler attachment failed and an early pilot used a stale collector. The refreshed collector was verified before 0096. No preliminary call entered either cohort.

A focused follow-up should check in immediately when the returning phone first meets **all** existing renewal conditions. Test both sides of expiry and verify that an expired call cannot revive. Keep the 35-second deadline and both approvals. Repeat on physical hardware under loss, lock, backgrounding, quiet audio, Bluetooth route changes and a proxy that delays connection closure. The two-second stall fallback and the short pause measured on localhost are different mechanisms. Neither supplies a hard upper bound on a real network.

## Changes under test

1. The waiting phone parks its mic on peer loss, including a lost presence connection. After established audio, the packet stall limit is two seconds. Initial startup retains a four-second allowance.
2. A monotonic deadline wakes the monitor even without another SDK callback. Repeated counts cannot extend it.
3. The backend monitors an independent, authenticated connection for each participating phone. A break wakes the peer after a 150 ms grace period. Normal 24-second rotation allows 1.5 seconds for replacement. A lost socket can reflect a network change. It can request a pause and has no authority to grant, renew or restore access.
4. A screen read spanning revocation can establish readiness only if it began after this call’s grant and returned both ended and ready without an active call or mic. Live still requires the read to start after its origin.
5. Compare separates the ended state, the enabled call control, microphone shutdown and the Mac observation. An observation includes query time. SwiftUI state changes do not establish frame presentation.
6. Time Profiler on Standard Release identified work formatting disabled SDK messages. Both logging wrappers now defer formatting. The seven-second CPU measurement also has a separate first-second breakdown.
7. Receiver checks use fresh SDK readings first. On-demand probes start 160 ms apart, back off to 640 ms on missing or stationary readings and stop on proof or at their budget of 16 attempts.
8. The audio monitor coalesces callbacks while preserving pending loss signals, reuses stream identity and avoids redundant lookups. It requires one unambiguous incoming stream for proof.
9. The randomized driver verifies the selected app card and timestamps process-exit notifications. The checks cover silent stalls, connection loss and replacement, authorization, interrupted recordings and recovery.

## Protocol

The two cohorts used the same enrolled iPhone 17 Pro Max simulators on iOS 27.2, local backend and Diagnostics controller. Each cohort had ten blocks with one of each combination shuffled within each block (seed 21). The new runs repeated the same order. Pair by block, build and scenario. The old and new versions ran at different times, so load, simulator state and accessibility latency can affect the result. All completed calls count, including unusually slow observations.

* **A** — John calls Mark. Both approve and reach Live. After at least seven seconds, Mark hangs up.
* **B** — Mark calls John. Both approve and reach Live. After at least seven seconds the driver opens Mark’s app switcher and swipes away SecureCom. It confirms exit and John’s paused mic, reopens through Diagnostics, taps Join Audio and waits for both to return to Live. John hangs up after at least four more seconds.
* **Standard Release** uses external process, screen and backend observations. **Release with Diagnostics** adds phone events. Interrupted Mark recordings have an expected unclean end. The reopened process has a new recording. A missing value stays blank.
* Times are milliseconds unless noted. Each cell compares the earlier and later medians. Percent change uses the earlier median as denominator. A negative time change means less time. The count is the number of matched blocks with a lower new value. Ten calls in each group cannot estimate rare failures or establish a causal effect.

Reproduce with the [Release test instructions](diagnostics.md#repeatable-release-measurements) and `--variant both --scenario both --repeat 10 --seed 21 --retries 2`. The private driver log is needed for the separate exit-notification timeline. Keep the recovery verifier enabled. Old results are the forty block-numbered rows of the [previous study](release-recovery-trials.csv), excluding its four historical references.

## Reading the CSV

* The key is `batch`, `block`, `variant` and `scenario`. Each row identifies the local test and event count. Decimal values are rounded to two places. `instrumented` means Release with Diagnostics. No raw events, device IDs, credentials, process IDs, absolute timestamps or recordings are included.
* `observedLiveMs`, `rejoinMs` and `observedIdleMs` are Mac observations. The corresponding lower bounds and read durations describe uncertainty. `observedPause` uses the historical process poll. `kernelObservedPause` uses the new notification and the first paused result returned after it. `pollLag` is the first absent poll minus notification time. `exitUncertainty` spans the last present sample to the first absent poll.
* `kernelTrigger` and `kernelPause` measure notification to pause start and confirmation. `linkDelay` runs to the backend interruption. `signalPause` runs from that interruption to confirmed pause. `pauseAfterLoss` is relative to the historical poll. `pauseStopMs` uses one phone’s monotonic clock. `parkedReads` counts observed sender readings before input restarts. `interiorReads` applies the SDK timestamp check with a 100 ms margin. `heldChange` is the sender counter difference. `proofSpan` separates the incoming advances used in recovery.
* `cpu7Ms`, `startupCPU` and `activeCPU` cover the first seven seconds, first second and qualifying seconds 4–7. `initialLive`, `rejoinLive`, `endUpdate` and `afterReady` use internal state updates. Local stop and cutoff start at the hangup tap. Peer stop and cutoff start at backend revocation. Engine fields are operation durations.
* All 80 retained revisions passed manifest and evidence checks, including 31,241 observations and 133,305 references. The Mac comparison test opened all 40 matched pairs. No original report was rewritten.
* All 44 backend and collector tests passed, including the opt-in lifecycle checks. The iOS suite had 61 passes and one optional cost benchmark skipped. The Mac suite had 14 passes and four opt-in tests skipped. The enrolled-pair scenario ran separately for each trial. Both installed executables matched Standard Release at the end. Both enrollment profiles and their setup files matched the original checksums.
