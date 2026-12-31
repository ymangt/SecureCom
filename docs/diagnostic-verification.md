# Diagnostics verification, 18 December 2026

This historical test asked whether a reviewer could tell an approval with a lost response from a rejected request. For current procedures use [Mac Diagnostics](diagnostics.md). The [v0.5 verification record](release-v0.5.md) covers the protected call path.

## Baseline and isolation

The work started from [`50f3868`](https://github.com/ymangt/SecureCom/commit/50f3868e47e13d7697c36fee33e08a6916836514). Testing used Xcode 27.3 (27C47), iOS 27.2, two iPhone 18 Pro simulators and an iPhone SE (third generation). The service used fresh state, Node 25.9.0 and LiveKit server SDK 2.20.1. The simulator clients used LiveKit Swift 2.20.1, FFI 0.13.4 and WebRTC 150.7871.8.

## Decisions against the criteria in the runbook

| Question | Finding and decision |
| --- | --- |
| Did the service accept the request? | The first version lacked enough server evidence in all three cases. After adding receipts and decisions, an independent CLI correctly reconstructed all three server and client outcomes. With the server stream withheld, all three decisions stayed unknown. The lost response was simulated at the client adapter. |
| Can a delayed upload replace local storage? | The model retained two of two observations locally before termination and three of three through an outage. A delayed collector received zero and one respectively. Keep local copies until collection is verified. |
| How much buffering is enough? | A 100-event burst dropped 84, 36, zero and zero events at capacities 16, 64, 128 and 256. Choose 128. Every-second sampling hid two track replacements and one reset. Keep every monitor read. |
| Are the clocks aligned? | All three simulated intervals contained the known 500 ms offset. Midpoints missed by up to 49 ms on asymmetric paths. Report bounds and leave uncalibrated intervals unknown. |
| Can a video verify timing? | Sparse marks left controls visible and gave a 13.191 ms residual in one segment. The continuous overlay covered part of the form. The [later paired recordings](diagnostics-experiments.md#timing-frames-and-uncertainty) show why sparse footage cannot prove frame accuracy. |

## What happened in the final Debug pair

The two phones and service produced 945 records across three clean logs, with 67 calibration exchanges, no sequence holes and no reported drops. Four state requests lacked a unique phone link. Polling after logging stopped could explain them. The full call was cross-checked by the implementer, separately from the automated blind approval test.

Both approvals verified. The second followed the first by 7.048 seconds, including automated UI checks. The first approval reached the peer in 539–542 ms. The grant reached the other phone in 702–705 ms. The intervals include polling and scheduling.

Both phones showed incoming and outgoing packet progress. Time from permission handling to first observed incoming packets was 1.729 and 2.235 seconds. Ten provider observations saw two active microphones. At hangup, one phone confirmed local shutdown before it received the ended state. Approval polling alone would have missed that sequence. The provider returned to zero rooms, participants and microphones.

## Cost and regressions

A disposable simulator fixture exercised a lost approval, reconciliation, fake publication and offline End. The 44 trials alternated off/on/on/off. After four warmups, each arm had 20 trials. The table reports median [minimum, maximum]. Timing starts after initialization and state refresh. CPU includes writer drain. Peak RSS is cumulative, so it cannot isolate incremental memory.

| Observation | Off | On |
|---|---:|---:|
| Approval through recovery, ms | 0.137 [0.115, 0.150] | 0.395 [0.380, 0.467] |
| End through fake input blocked observation, ms | 0.731 [0.657, 0.919] | 0.937 [0.874, 1.152] |
| Main actor yield, ms | 0.018 [0.006, 0.023] | 0.014 [0.006, 0.019] |
| Process CPU, ms | 0.623 [0.535, 0.704] | 2.265 [2.160, 2.458] |
| Peak RSS, decimal MB | 305.51 [305.18, 305.73] | 305.54 [305.23, 305.73] |
| File bytes | 0 | 16,124 [16,110, 16,133] |
| Reported drops | Capture disabled | 0 across 20 |

Capture added work. A main-actor yield is a scheduling proxy. The fake room cannot measure microphone latency. Two idle ETTrace samples of roughly ten seconds showed 25.8 ms active with capture off and 51.4 ms with it on. The sample counts were too small to establish a regression or its cause.

The final checks passed 45 Swift and 13 Node tests, up from 42 and 10 before instrumentation. Wrapping the Debug row and using shorter scroll steps resolved the observed clipping and maximum-text issues on both screen sizes. The isolated Release pair reached Live, showed no Debug controls and returned to zero provider activity.

## Signed-device gates

All checks above ran locally. Use the [hardware checklist](diagnostics-hardware.md) for file protection, loss and recovery, physical clocks, accessibility, key continuity, microphone cutoff, audible speech, network changes and provider enforcement. See the [follow-up controller experiments](diagnostics-experiments.md) for transfer and timing limits.
