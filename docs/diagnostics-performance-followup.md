# SecureCom simulator call comparison

Diagnostics saved three complete one-call reruns. Each used the same two installations, caller, approval order and hangup side as its baseline. John was A and Mark was B. The caller approved first. The Mac test harness used the Diagnostics session's normal Start Test, Stop Test, collection and publication paths. Simulator UI automation tapped the actual call controls. All phones were already booted. App processes started cold.

| Pair | Simulators | Caller | Hangup |
| --- | --- | --- | --- |
| 0004 → 0007 | Two iPhone 17 Pro Max | John | John |
| 0005 → 0008 | iPhone 18 Pro and Pro Max | John | Mark |
| 0006 → 0009 | Two iPhone 17 Pro Max | Mark | John |

The clearest improvement was how quickly the other phone learned that the backend had granted access. Even the slowest rerun took at most 7 ms. For a conservative comparison, divide the largest rerun upper bound by the smallest baseline lower bound. Even 7 ms divided by 827 ms is under 1% of the original delay. This comparison covers propagation of approval to the other phone’s app state.

![Paired approval, revocation and remote microphone stop times for all six simulator tests](images/call-performance.svg)

## What changed

1. The approval service now wakes an authenticated client after a state change. A version mismatch covers updates that happen between waits. The notification contains no approval or credentials. The phone still obtains an authoritative snapshot.
2. On unexpected room closure the phone starts teardown, checks call state and offers a retry only for a surviving attempt. An ordinary hangup no longer has to look like an audio failure.
3. Connection callbacks wake the audio monitor immediately. The state update can independently stop the peer. Neither waits for backend room deletion.
4. Enrolled users can grant microphone permission before the first call. The join path still checks permission.
5. The shared SDK initializes during pending approvals. Token access, connection and input remain behind the approval checks.
6. Live requires local publication and a positive change in the same peer track's packet count across distinct SDK readings. Missing counts cannot act as zero. Track callbacks supplement the timer.
7. The client reuses state obtained from its own actions, reconciles on seven-second heartbeats and falls back to one-second checks for older servers or failed waits.
8. Diagnostics shares simultaneous simulator inventories, overlaps app and process checks and reuses the current launch check. It records launch phases and host load in the private run inventory.
9. New diagnostic observations separate change waits, permission setup, SDK preparation, room creation, packet progress and input suspension. The Mac timeline shows confirmed packet progress. Detailed measurements stay in the files.

![Before and after sequence diagram for call state synchronization](images/state-sync.svg)

## Measurements

Each cell shows baseline → rerun. Cross-process ranges are rounded outward using the report's clock bounds. The peer is the phone that did not initiate the event. State application measures the phone model, which can precede visible screen updates.

| Milestone | 0004 → 0007 | 0005 → 0008 | 0006 → 0009 |
| --- | ---: | ---: | ---: |
| Start Test to both recording, seconds | 3.68 → 1.75 | 9.56 → 1.77 | 2.61 → 1.77 |
| Call created to peer application, ms | 669–674 → 2–7 | 113–118 → 1–5 | 859–863 → 2–7 |
| Final approval to peer application, ms | 861–866 → 2–7 | 933–937 → 2–6 | 827–831 → 0–4 |
| Final approval to both mics published, seconds | 13.43 → 0.55 | 2.06 → 0.48 | 1.24 → 0.56 |
| Final approval to both seeing packets, seconds | 14.95 → 1.58 | 3.57 → 1.51 | 2.62 → 1.62 |
| Final approval to both showing Live, seconds | 14.95 → 2.60 | 3.57 → 2.56 | 2.62 → 2.65 |
| Final approval to both proving packet progress, seconds | 15.88 → 2.60 | 4.48 → 2.56 | 3.69 → 2.65 |
| Revocation to peer application, ms | 658–662 → 2–6 | 620–624 → 4–9 | 780–784 → 3–8 |
| Revocation to peer confirmed stop, ms | 395–400 → 96–100 | 271–276 → 103–107 | 580–585 → 179–184 |
| Local hangup tap to confirmed stop, ms | 64 → 64 | 71 → 189 | 178 → 77 |
| Hangups flagged as audio failures | 1 → 0 | 1 → 0 | 1 → 0 |

**Compare the same evidence.** Test 0004 included overlapping first-use permission waits of 12.09 and 7.60 seconds. All reruns already had permission. Use 0005 and 0006 for the better startup comparisons. Time from the join operation to the permission check fell from 70–314 ms to 11–28 ms. In the new runs SDK preparation took 70–139 ms during approval and room construction took 6–16 ms. The exact effects of individual changes cannot be isolated from three paired runs.

Earlier builds could show Live at the first positive reading. The new builds took about one more second after the first reading to confirm progress. Test 0009 showed Live about 30 ms later than 0006 even though comparable packet progress arrived about a second sooner. None of the reruns reached one second to Live. There were no observed Live dropouts after confirmation in the reruns.

**Local shutdown remains variable.** In 0008, Mark's local input suspension spanned 184.9 ms of 188.9 ms from tap to confirmed shutdown. In 0009 the same phone spent 147.7 ms suspending as the peer. These intervals include scheduling and SDK work. They do not isolate the audio driver. Both phones confirmed input disabled, engine stopped and microphone unpublished in every run. The next investigation should separately time actor scheduling and the SDK switch on hardware. Keep the confirmation check.

## What the operator saw

[The baseline report](images/diagnostics-0006.png) shows the disconnect warning on iPhone B. [The rerun report](images/diagnostics-0009.png) shows the same call direction and no warning. The comparison below counts those warnings. Its “Wait for access” includes user interaction and cannot establish propagation latency.

![Native Compare panel for Tests 0006 and 0009 showing complete log coverage and the change from one warning to zero](images/diagnostics-compare.png)

## Traffic and evidence

| Test | Mean phone log seconds | Routine state reads | Change waits started | Combined per second across both phones |
| --- | ---: | ---: | ---: | ---: |
| 0004 | 56.1 | 107 | 0 | 1.91 |
| 0007 | 50.6 | 17 | 21 | 0.75 |
| 0005 | 61.4 | 115 | 0 | 1.87 |
| 0008 | 44.2 | 13 | 17 | 0.68 |
| 0006 | 165.4 | 322 | 0 | 1.95 |
| 0009 | 63.5 | 21 | 25 | 0.72 |

To calculate the pooled rate, divide total requests by the sum of each test’s mean phone log duration. Using unrounded durations, the baseline had 544 routine reads in 282.92 seconds. The reruns had 51 reads and 63 change waits in 158.31 seconds.

Pooled across the runs, routine state reads fell by 83% per second. Counting change waits as requests as well gives 1.92 → 0.72 requests per second, a 63% reduction. A wait can remain open when capture stops. Routine reads exclude explicit revalidation during approval. Including the other approval-service requests gives 2.03 → 0.91 per second. These are request counts. They do not measure network bytes, battery use, media traffic or Diagnostics transfers.

Verification used revision 1 of each test. The local manifest digests, file hashes, sequence continuity, source identities and clean ends matched for all 18 logs. All 574 baseline and 81 rerun ordinary requests matched a single server receipt, reply, finish and client response. The 63 change waits were counted separately from phone watch starts. Both required and optional signatures verified on all approvals. Early startup records before foreground activation lacked cross-clock calibration on both phones in each test. Call measurements used aligned events only. Launch timings came from Mac history.

These are local simulator results with different operator delays, call lengths and host conditions. The unusually slow 0005 launch did not recur. Its exact cause is unknown. Test the fresh permission prompt, real network recovery, audible speech, system mic indicators and shutdown latency using the [hardware checklist](diagnostics-hardware.md). No physical testing or external deployment was performed.
