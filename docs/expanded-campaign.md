# Eight-call development regression

Use `bash scripts/test-fast.sh` after local changes. Run these eight calls for changes that affect both apps. Keep the full 40 on a release candidate or when investigating intermittent behavior. One clean example per case provides less reliability evidence than ten repetitions.

Follow the [release setup](diagnostics.md#repeatable-release-measurements) first. Both commands use the enrolled simulator pair, local backend, microphone and visible Device Hub windows. They update the selected apps in place. Choose one command.

```sh
# Development timing baseline on the dedicated simulator pair
python3 scripts/release-regression.py --expanded --fresh --seed 42

# Release reliability
python3 scripts/release-regression.py --variant both --scenario both --repeat 10 --seed 42
```

`--fresh` starts the eight calls from a clean simulator boot. Finish other work on the selected pair first. It checks the Diagnostics library for an idle service and stopped runs, checks both IDs against the enrolled iPhone 17 pair, then shuts down just those two simulators if running. Diagnostics boots them for the first call. No app data is erased. The eight calls share that session. Omit `--fresh` for a warm functional run or when resuming. The release campaign rejects this flag.

## What runs

The driver runs C through F with Diagnostics, then the same seeded four-call block as the release campaign. Only A and B run on both Standard Release and Release with Diagnostics. The default invocation still selects the two Standard cases. The expanded option cannot be combined with a scenario, variant or additional repetitions.

| Case | Action after dialing | Acceptance evidence |
| --- | --- | --- |
| C | Mark calls John. John hangs up. | Reverse A. Both approve and reach Live, then both stop. |
| D | John calls Mark. John force quits and rejoins. Mark hangs up. | Reverse B, including the survivor’s pause, replacement publication and renewed authorization. |
| E | John approves. Mark declines. | Exactly one verified approval, no grant or token request, no input, publication, Live or Join. Both apps apply the decline and return to idle. No room deletion expected. |
| F | Mark calls John. Mark force quits. John hangs up while Mark is absent. | Both had audio progress. John pauses and outgoing packets stay flat through the hangup tap. Mark reopens after revocation, applies the end and stays off. No new token, Join or renewal. |
| A × 2 | John calls Mark. Mark hangs up. | Both approve, both reach Live, then both return to idle. Instrumentation adds packet and engine evidence. |
| B × 2 | Mark calls John. Mark force quits and rejoins. John hangs up. | John shows mic off. Mark must choose Join Audio. Both renew and return to Live. Instrumentation adds track, pause and publish ordering checks. |

Force quit uses the [verified app-switcher gesture](call-test-strategy.md#what-counts-as-a-force-quit). The driver checks the app card, observes process exit and requires a fresh peer screen. For granted calls it preserves the seven-second CPU measurement. Every case retains the four-second observation tail, stopped report, enrollment check and local provider counts. The [reader](../scripts/release-results.mjs) derives each path from the recorded caller, process lifetime, termination and reappearance. The driver checks it against the plan.

**Review.** Run `bash scripts/node.sh scripts/release-results.mjs --expanded` followed by the test numbers from the same Diagnostics library. Set `SC_SHOW_METRICS=1` for individual rows. The reader can review a subset. Only a completed driver batch verifies all eight planned identities, app images and operator actions. Preserve any failed or inconclusive result. Use the same options on resume. An attempted call without acceptance blocks resume and needs investigation.

### Reader versions

New batches use reader 3. For the original expanded baseline below, add `--historical` to `--expanded` to reproduce reader 2. Review the `readerVersion` field before comparing verdicts. Historical review does not resume a batch or change a saved revision.

* In B and D, check every Live read after the survivor pauses and in the returning launch. An observation ending before the second confirmation fails. Equality or overlap is inconclusive unless a linked reply and local sequence independently prove the app event happened later. A screen read has no such link. A later valid sample cannot erase a violation.
* In E, link the caller’s required signature to the local approval operation and its verified backend request. Any approval work by the declining participant fails, even when no decision reached the server.
* In F, attribute both original token successes to distinct authenticated slots. The missing tail belongs only to the interrupted launch. The surviving and reopened logs must close cleanly. Keep the interrupted tail marked unknown.

The driver checks plan and reader versions on resume. It re-reads each trial and compares the full row, including the run, test, revision and manifest digest, scenario, variant, image and both verdicts. It repeats the comparison on the final batch. Preserve earlier unversioned batches for historical review.

## Which times to compare with v0.5

Use the expanded reader’s `timing` array in each private `results.json` and the final driver output. Match scenario, variant and participant across versions. The first entry of each pair is John (A), the second Mark (B). Keep clock intervals intact.

* **App.** For instrumented calls, compare grant to publication, incoming audio and Live update, then revocation to mic stop and enabled call control. Recovery adds backend link loss to confirmed pause and replacement request to Live update. These are aligned event intervals. A UI callback cannot identify the exact instant that pixels appeared.
* **Backend.** Compare final approval processing, renewal after the replacement token, or creation to decline on E. The last measure includes the operator’s decision time. Keep it separate from server processing time.
* **Screens.** Check both independent screens. The `screenStatus` field is `bounded`, `delayed` or `incomplete`. It includes pause on the surviving phone. The slower of the two screen observations still feeds the original performance limits. Use these for coarse end-to-end checks. Never subtract a read duration or use a delayed observation to estimate small changes in encryption overhead.
* **Missing data.** Standard has no app timestamps. A null side can be inapplicable, such as mic stop on a force-quit process. The `missing` list identifies expected app or backend values without proof. Investigate missing evidence before comparing that metric. A screen read cannot substitute for a missing internal timestamp.

The [observer](../DiagnosticsCollector/performance.mjs) still uses a single outstanding query per launch. For 2.5 seconds after approval or Join Audio in the expanded run, it waits 60 ms instead of 220 ms before querying an active microphone awaiting Live or a paused peer. This narrows the gap between independent reads. The 1,000 ms read and 1,500 ms window thresholds, observer timeouts, physical taps, app-card verification and seven-second CPU window are unchanged.

## Performance limits

The [baseline](../scripts/campaign-limits.mjs) contains the largest observed values in each group of ten accepted [December 21 v0.4 trials](release-v0.4.md#40-call-simulator-run). The expanded run uses the following provisional upper limits, each maximum plus 20% rounded up. This margin is a development choice for this Mac and simulator pair. It is neither a percentile nor a hardware target. Review the raw data before changing any limit.

| Scenario and build | CPU ms | Peak MiB | Live ms | Idle ms | Rejoin ms | Renewal ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| A Standard | 2058 | 441 | 3987 | 3702 | — | — |
| B Standard | 2112 | 447 | 8838 | 6820 | 9468 | 1361 |
| A or C with Diagnostics | 2013 | 444 | 4557 | 9821 | — | — |
| B or D with Diagnostics | 2080 | 448 | 7419 | 3807 | 4868 | 1336 |
| F with Diagnostics | 2080 | — | 7419 | — | — | — |

CPU sums both apps for the first seven seconds after grant. Memory is the higher sampled peak. Live, idle and rejoin use the slower of the two Mac observations. Renewal measures the time from the replacement token to both backend confirmations. An unavailable required window makes the performance verdict inconclusive. A value over budget fails it. Existing Standard overrides can tighten these limits. The release campaign keeps its original policy.

E has no grant. F has no rejoin, and its idle timing includes a cold launch. Both still require memory and idle readings, with no historical limit on those values. Inspect these cases separately until enough comparable runs exist. A fast rejection cannot establish that the microphone stayed off.

## Pre-v0.5 baseline from December 23, 2026

**Use the fresh eight-call run for v0.5 comparisons.** The command above completed in 328.33 seconds including startup. All eight calls passed, including four verified app-switcher exits, three deliberate rejoins and one hangup while the caller was absent. All 92 acceptance checks passed. The 411 populated fields matched the prior eight calls by case, variant, label and phone. App images matched across runs. All expected internal intervals were present. Standard remains external only.

| Measurement | Prior eight | Fresh eight |
| --- | ---: | ---: |
| Delayed screen transitions in A and B | 10 / 22 | 0 / 22 |
| Delayed transitions across all cases | 14 / 40 | 1 / 40 |
| Median first usable post-tap query in A and B | 1,157 ms | 534.5 ms |
| Median first usable post-tap query across all cases | 1,131 ms | 369 ms |
| Post-tap queries exceeding one second | 22 / 34 | 0 / 34 |
| Reported event drops | 0 | 0 |

Four screen queries timed out during initial boot before the first dial. All 40 transitions were observed. The remaining delayed reading was the returning phone’s idle screen in F. It relaunched 1,875 ms after revocation, logged its enabled control at 3,827–3,888 ms and was observed idle at 4,416 ms. The final query took 336 ms, but the observation window was 2,318 ms wide. Keep that flag and the startup timeouts visible.

**Diagnosis.** A separate one-button SwiftUI fixture reproduced the post-tap slowdown without SecureCom, audio or the backend. After repeated accessibility queries, two of eight post-tap reads exceeded one second even after relaunching the fixture. After restarting the same simulator, none exceeded one second in the same sequence. Both label and point taps exhibited extra post-tap latency. This isolates a simulator-session effect. The trace cannot distinguish AXe internals from CoreSimulator or iOS accessibility work. Separately, the prior 220 ms polling gap could make two ordinary reads span more than 1,500 ms on rejoin. The fresh session and shorter gap were used together in the final batch. One run cannot assign each change a share of the improvement or guarantee it will persist in a 40-call run.

To reproduce the comparison, match screen observations by scenario, variant, participant and transition. Count `Delayed` on each side of each matched pair. Report missing and unmatched observations separately. Of 22 matches, two were delayed in the original visible four-call control and none in the new run. The prior eight-call run had ten delays on those same transitions.

## Earlier simulator validation on December 23, 2026

**The completed batch passed all eight scenarios in 339.68 seconds** including revalidation. The earlier 40-call run took 31 minutes 42 seconds. The shorter run sampled each case once. That comparison excludes warm-up, previous attempts and investigation time.

| Run order | Seconds | Passed checks | Populated fields | Delayed / total transitions |
| --- | ---: | ---: | ---: | ---: |
| C Diagnostics | 32.19 | 12 | 59 | 1 / 4 |
| D Diagnostics | 52.51 | 12 | 71 | 1 / 7 |
| E Diagnostics | 23.76 | 12 | 25 | 0 / 2 |
| F Diagnostics | 48.02 | 12 | 56 | 2 / 5 |
| B Diagnostics | 57.02 | 12 | 71 | 3 / 7 |
| A Standard | 34.29 | 10 | 31 | 2 / 4 |
| B Standard | 55.68 | 10 | 39 | 3 / 7 |
| A Diagnostics | 36.05 | 12 | 59 | 2 / 4 |

All eight passed the applicable performance checks. The private reports contained 411 populated phone fields across 260 rows, 3,392 events, zero reported drops and 441 completed screen reads with none unavailable. All four app-switcher swipes produced process exit and peer pause. Three ended with deliberate rejoin. F ended before relaunch. The instrumented pauses in D, F and B had 10, 6 and 11 flat outgoing samples respectively. A force quit still leaves the final log tail unknown on that process.

**Data comparison.** The four shared cases matched the [previous visible block](call-test-strategy.md#evidence-comparison) on all 200 populated fields by case, build variant, label and phone, all 44 acceptance checks, file types, source coverage, event types and warning counts. Only six displayed measurement values were identical. C and D also matched all 59 and 71 applicable fields after reversing roles. E and F have different end conditions. The Standard binary matched the earlier block. The instrumented image changed between batches. The driver verified one consistent image per variant within this batch.

**Screen timing was less precise than in the earlier block.** Ten of 22 shared transitions were delayed, up from two. Four were initial Live, two were return to Live and four were idle. In the December 21 campaign, 89 of 220 transitions were delayed, ranging from three to fourteen per four-call block. No transition was missing. Use the recorded quality labels when comparing times. This does not establish a change in app latency.

**Earlier attempts are separate.** An early E checker treated signing success as room access. After correcting it, the three retained records passed offline. A setup attempt stopped before dialing because a prior isolated helper held the collector port. Two other batches stopped at a pause boundary. In B the first outgoing sample shared the millisecond of the pause. In F, a one-packet change spanned the boundary, with the earlier sample about 69 ms before the pause. Both remain inconclusive. The reader still rejects these cases. No interrupted batch contributed a call to the completed eight.

The original 40 saved reports passed a separate strict offline replay with identical trial measurements and verdicts. They also passed the new limits. These are the same reports used to set the baseline. The 40 calls were not repeated live.

See the [v0.5 acceptance plan](e2ee-acceptance.md) for protected-media evidence beyond the simulator baseline.
