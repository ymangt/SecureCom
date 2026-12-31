# Eight-call regression for the v0.4 audio path

**Historical baseline.** These scenarios expect Live and Join Audio. The current v0.5 interface stops at peer acceptance. Use the [current test guide](testing.md#choose-a-check) for v0.5 and the [Phase 3.2 record](release-v0.5.md) for protected audio results.

The [December 23 source and setup](https://github.com/ymangt/SecureCom/blob/e0fc1c8118c1079ba4e2ec822efebd282a3f7234/docs/diagnostics.md#repeatable-release-measurements) match this campaign. Both commands update enrolled simulators in place and use the microphone, local backend and visible Device Hub windows. Choose one command. The shorter run covers each case once. Use repeated blocks for intermittent behavior.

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

The fresh batch took 328.33 seconds including startup. All eight calls and 92 acceptance checks passed. Four app-switcher exits led to three deliberate rejoins and one hangup while the caller was absent. The two batches used matching app images and populated the same 411 fields. Standard supplies external observations only.

| Measurement | Prior eight | Fresh eight |
| --- | ---: | ---: |
| Delayed screen transitions in A and B | 10 / 22 | 0 / 22 |
| Delayed transitions across all cases | 14 / 40 | 1 / 40 |
| Median first usable post-tap query in A and B | 1,157 ms | 534.5 ms |
| Median first usable post-tap query across all cases | 1,131 ms | 369 ms |
| Post-tap queries exceeding one second | 22 / 34 | 0 / 34 |
| Reported event drops | 0 | 0 |

Four screen queries timed out before dialing. All 40 transitions were observed. The delayed reading in F spanned 2,318 ms during relaunch. A separate one-button fixture also showed slow post-tap reads. The fresh boot and shorter polling gap changed together, so these batches cannot isolate their individual effects.

For comparisons, match scenario, variant, participant and transition. Count delayed, unavailable and unmatched observations separately. See [the visible Device Hub control](call-test-strategy.md#evidence-comparison).

## Earlier simulator validation on December 23, 2026

The earlier completed eight-call batch took 339.68 seconds, including revalidation. All applicable performance checks passed. A strict offline replay of the original 40 reports preserved their measurements and verdicts. Those same reports supplied the limits above.

Keep earlier attempts separate. A checker initially mistook signing for room access. Three retained records passed after correction. A busy collector port stopped another setup before dialing. In two interrupted batches a packet observation straddled the pause boundary or shared its timestamp. Both remain inconclusive. None contributed a call to the completed batch.

[Original per-case timings and limitations](https://github.com/ymangt/SecureCom/blob/7169e29b776ff301341bcf339ca1558b6b18d52f/docs/expanded-campaign.md#earlier-simulator-validation-on-december-23-2026) · [v0.5 acceptance criteria](e2ee-acceptance.md)
