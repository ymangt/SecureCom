# Release call measurements after the reconnect changes

Two enrolled iPhone 17 Pro Max simulators running iOS 27.2 used the local backend through the Mac Diagnostics controller. John was phone A and Mark was phone B. Standard Release is the product benchmark. Release with Diagnostics adds internal events that explain where time went. No Developer call runs are included.

**The strongest result is a change in behavior.** After Mark force-quit, John's outgoing counter leveled off while he waited. Both final calls in this scenario recovered after an explicit rejoin. Rejoining took longer. Initial call speed and CPU results varied by scenario.

## Matched comparisons

Scenario A starts with John calling Mark. Both approve, both reach Live and Mark hangs up. In B, Mark calls John, both reach Live, the driver swipes Mark's app card away, verifies the process exited, reopens through Diagnostics and taps Join Audio. After both return to Live, John hangs up.

Every pair below uses the earlier run on the left and the final build on the right. Times are milliseconds. CPU is cumulative process time across both phones over the first seven seconds after the backend grants access. Memory is the larger sampled per-process peak in MiB. The other columns use the later of the two first matching Mac observations.

| Configuration | Scenario and tests | Launch to controls | Grant to Live | CPU over 7 s | Live CPU, seconds 4–7 | Peak memory | Revocation to idle |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Standard Release | A · 0012 → 0024 | 2,516 → 2,217 | 3,017 → 3,432 | 1,826 → 1,824 | 612 → 553 | 364.1 → 362.1 | 991 → 882 |
| Standard Release | B · 0013 → 0025 | 2,375 → 2,072 | 3,110 → 2,658 | 2,032 → 1,786 | 579 → 530 | 363.0 → 365.3 | 926 → 1,133 |
| Release with Diagnostics | A · 0011 → 0023 | 2,392 → 2,172 | 2,704 → 3,459 | 1,923 → 1,786 | 610 → 568 | 368.4 → 365.1 | 744 → 871 |
| Release with Diagnostics | B · 0014 → 0020 | 2,484 → 2,358 | 3,401 → 2,973 | 1,861 → 1,936 | 573 → 632 | 370.2 → 369.6 | 896 → 926 |

Standard Release used 2 ms less CPU in A (0.1%) and 246 ms less in B (12.1%). The CPU windows interpolate adjacent samples from a single launch. Both phones were observed Live before second four. Test 0013 lasted over 91 seconds from grant to revocation, compared with about 35 seconds in 0025. Whole-run totals would reward the shorter operator wait.

For the final builds, Release with Diagnostics used 38 ms less CPU than Standard Release in A and 150 ms more in B (−2.1% and +8.4%). Sampled peak memory was 2.9 and 4.3 MiB higher. The Mac saw Live 27 and 315 ms later. One run per build and scenario cannot establish a repeatable overhead percentage. Both builds incur Mac observation and backend collection costs.

## Force quit and return

| Observation | Standard Release, 0013 → 0025 | Release with Diagnostics, 0014 → 0020 |
| --- | ---: | ---: |
| Process loss to observed peer mic pause | No pause seen → 3,772 ms | No pause seen → 4,644 ms |
| Relaunch to Join Audio visible | 2,270 → 2,214 ms | 2,287 → 2,429 ms |
| Rejoin request to both observed Live | 2,741 → 4,660 ms | 3,454 → 5,097 ms |
| Gap from observed exit to rejoin request, including operator delay | 19,542 → 11,612 ms | 12,681 → 11,216 ms |

In 0014, John's outgoing packet counter rose from 991 to 1,583 between the last reading before observed process loss and the last reading before the rejoin request. In 0020 it rose from 483 to 572, then remained at 572 for ten consecutive readings over 9.6 seconds during the pause. The intervals differed in length. These are sampled send counters and cannot establish what the other person heard. The resumed microphone was confirmed 2,840–2,844 ms after Mark's new token request. Requiring fresh inbound progress before restoring John's microphone makes the two directions recover in sequence. The observed rejoin penalty was 1,919 ms in Standard Release and 1,643 ms with Diagnostics.

The app intentionally waits for a confirmed departure or a sustained stall. There is still a short interval after an abrupt exit when the peer can transmit. The backend also ends a call if either participating client misses its 35-second audio deadline. The limit runs from the last valid check-in. Foreground state reads ordinarily renew it about every seven seconds. Long background periods or connectivity loss can trigger expiry.

## Internal measurements

Only Release with Diagnostics supplies these events. Ranges reflect cross-device clock alignment. Mic publication and first packets use the later phone. The Live update is SwiftUI state, and a displayed frame can follow later.

| Measurement in ms | A · 0011 → 0023 | B · 0014 → 0020 |
| --- | ---: | ---: |
| Grant to both microphones published | 476–480 → 528–532 | 436–440 → 461–465 |
| Grant to first observed positive packets | 1,519–1,524 → 1,571–1,576 | 1,539–1,544 → 1,534–1,538 |
| Grant to confirmed incoming progress | 2,539–2,544 → 2,580–2,585 | 2,613–2,618 → 2,582–2,587 |
| Grant to both Live updates | 2,575–2,580 → 2,594–2,599 | 2,629–2,634 → 2,600–2,605 |
| Local hangup tap to confirmed stop | 80 → 100 | 73 → 96 |
| Backend revocation to peer stop | 102–106 → 242–246 | 105–109 → 134–139 |

The internal Live updates changed by about +19 ms and −29 ms. The much larger changes seen by the Mac include polling delay. The longest UI sampling gaps across these trials ranged from 0.78 to 1.93 seconds. **There is no consistent evidence of faster startup or shutdown.** The slowest peer stop in 0023 spent 221 ms inside the engine availability switch and 0.08 ms waiting for the actor. That is the first place to investigate on hardware.

## Nine implementation changes

1. Suspend input and mute the publication on peer departure, reconnect or sustained loss of packet progress. Show the pause on the phone.
2. Bound abandoned calls with per-participant deadlines when both clients support them. Refuse late renewal and token completion, revoke the room, and require new approvals.
3. Distinguish first packets from sustained inbound progress. Use a strictly older SDK reading from the same stream when available. Live still requires increasing counters and a published microphone.
4. Skip repeated microphone permission requests and redundant engine switches. Allow concurrent publication after authorization. Waiting for remote presence before the first publication led to failures in the simulator.
5. Prioritize shutdown, measure the queue and engine switch separately and retain final stop verification.
6. Exclude the Developer activity trace, fingerprint display and human-readable trace formatting from Release with Diagnostics.
7. Suppress unchanged consecutive audio observations, keeping SDK timestamp changes, transitions, capture boundaries and two-second heartbeats. In the first seven seconds, combined incoming, outgoing and room samples fell from 132 to 44 in A and 132 to 46 in B.
8. Compare matching windows, separate relaunch and rejoin phases, show sampling gaps and recalculate rows for verified older revisions without modifying them.
9. Add a [repeatable simulator runner](diagnostics.md#repeatable-release-measurements) with Standard Release as the default, optional thresholds, shuffled trial order and repeated-run summaries.

## Verification and limits

The four final runs used one verified app image per configuration. All four ended by the expected hangup, with no live call at cutoff. Test 0014 uses its second revision. The eight selected revisions passed checks for file digests, event ownership, sequence continuity, references and clock correlations. There were 3,506 events and 13,812 references. The interrupted log in each instrumented B run has an unknown final tail by design. Standard Release has external observations and backend evidence only.

Keep interim runs separate. Tests 0016 and 0017 exposed the initial publication failure. Test 0018 passed A before the final recovery change. Test 0019 demonstrated timeout after the output-only audio engine failed to return to duplex. Tests 0021 and 0022 had undelivered automation actions. The final comparison uses the completed runs on matching final images. These exclusions matter when assessing reliability.

Recompute the individual rows from the private local library with `SC_SHOW_METRICS=1 node scripts/release-results.mjs 11 23 12 24 13 25 14 20`. The runner groups repeated runs by scenario, configuration and app image so earlier and later builds stay separate.

Physical iPhone audio routing, background behavior, actual microphone capture and release, silent periods, network interruptions, energy use and thermal effects remain unverified. Repeat matched runs on real hardware before treating these values as release limits.
