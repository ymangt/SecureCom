# Release call startup and recovery across 40 simulator calls

Both Standard Release scenarios reached Live sooner in every completed trial than in their respective baseline. **Median Standard Release rejoin time fell from 4.66 to 2.46 seconds**. Two of ten rejoins exceeded the baseline. After a force quit, the other phone took longer to confirm that its mic had paused. CPU use also rose slightly in Standard Release.

[Per-test measurements (CSV)](release-recovery-trials.csv) · [Previous results](release-call-comparison.md) · [How to run the tests](diagnostics.md#repeatable-release-measurements)

## What changed

1. The client requests current receiver statistics in a short burst instead of relying exclusively on one-second SDK updates. It checks the stream, counter and measurement time. The [pinned LiveKit Swift source](../Vendor/README.md) exposes a read-only receiver query. There is no access to audio buffers.
2. An explicit rejoin can warm the SDK while the app checks access. The waiting phone checks permission and parked input while it gathers evidence. A fresh grant, foreground intent, a usable peer and real packet progress remain required before resuming. The app checks the track again before unmuting.
3. A local publication mute and the audio input shutdown can proceed concurrently. Their confirmations are separate. A request to mute never counts as a confirmed stop.
4. Timing events distinguish waiting for the audio engine, switching it, muting the sender and completing shutdown. This makes the source of variation visible.
5. The Mac brackets Live transitions, measures the last screen read and continues collecting process CPU during slow reads. An uncertain UI read cannot supply an exact transition time.
6. The runner shuffles the four scenario and build combinations once per block, checks app images and run identities, and preserves interrupted attempts. The final recovery check runs outside the retry loop so a failed safety check cannot be retried away.

## Product results

The reference in each row is **one earlier call**. Each new value is the median of ten calls on the same two enrolled iPhone 17 Pro Max simulators, iOS 27.2, using the local Diagnostics controller and backend. All times below are milliseconds unless specified. Lower is faster. The historical builds were not randomized alongside the new builds, so host load and changes to observation can influence the differences.

| Build and scenario | Reference | Approval to both observed Live | New range | Rejoin to both observed Live | New rejoin range |
| --- | --- | ---: | ---: | ---: | ---: |
| Standard Release A | 0024 | 3,432 → 1,619 (−52.8%) | 1,004–2,243 | — | — |
| Standard Release B | 0025 | 2,658 → 1,591 (−40.1%) | 1,262–2,373 | 4,660 → 2,461 (−47.2%) | 1,919–5,366 |
| Release with Diagnostics A | 0023 | 3,459 → 1,591 (−54.0%) | 980–3,143 | — | — |
| Release with Diagnostics B | 0020 | 2,973 → 1,482 (−50.2%) | 1,295–8,861 | 5,097 → 2,454.5 (−51.8%) | 1,634–3,241 |

**A** starts with John calling Mark. Both approve and reach Live. Mark hangs up. **B** starts with Mark calling John. After both reach Live, the driver swipes Mark’s SecureCom card away, verifies the process exited, waits for John’s mic pause, reopens Mark’s app via Diagnostics and taps **Join Audio**. Both phones must return to Live before John hangs up. The driver holds the initial Live state for at least seven seconds and the resumed state for at least four seconds.

Approval timing starts at the backend grant after both approvals. Rejoin timing starts when the backend receives Mark’s new token request. It excludes the time spent force-quitting, waiting, relaunching and tapping Join. Standard Release exposes backend and Mac observations only. The results describe the time until both matching states reached the Mac. They do not measure first audible sound.

### Slower observations retained in the results

* In 0072 and 0074, Standard Release took 5,366 and 5,330 ms to show both phones Live again. Mark’s matching accessibility queries took 4,945 and 4,953 ms. John was already observed Live at 1,316 and 1,597 ms. Mark’s exact transition is unknown. The mean for all ten Standard Release rejoins was 2,931 ms.
* In 0076, both instrumented apps updated Live state within 812 ms, but the Mac first saw both Live at 8,861 ms. One read failed and another took nearly three seconds. The CPU window remained available. Twelve unavailable screen reads occurred across eight completed calls.
* The new sampler estimates a window from the preceding negative read’s start to the first positive result’s return. The lower bound defaults to the phase start if no negative read exists. Subtracting a full query duration assumes the snapshot occurred at the beginning. The table keeps the full observed interval.

## What the phones recorded

Only Release with Diagnostics supplies the following measurements. Times across processes use the midpoint of each event’s clock alignment interval. A SwiftUI update can precede a displayed frame. The two-phone rows use the later endpoint.

| Milestone | A, 0023 → new median | B, 0020 → new median |
| --- | ---: | ---: |
| Grant to published microphones | 530 → 490 | 463 → 430 |
| Grant to verified incoming packet progress | 2,582 → 842 | 2,585 → 785 |
| Grant to Live updates | 2,596 → 857 | 2,603 → 802 |
| Rejoin request to John’s mic restored | — | 2,842 → 1,066 |
| Rejoin request to Live updates | — | 4,535 → 1,608 |

Most of the startup difference appeared between publication and verified incoming progress. The provider still delivers its normal updates. A bounded series of up to 16 queries spaced roughly 160 ms apart gives the app earlier evidence. After a pause, a new baseline and two counter advances separated by 100–2,000 ms on the same stream are required. In the ten instrumented returns, those two advances were 161–168 ms apart. The returning phone published at a median 329 ms after the request. John observed the second advance at 980 ms, then rechecked authorization before restoring input.

### Force quit and mic privacy

The server still requires both participants’ approvals, issues microphone-only access, and retains the existing 35-second missed-check-in limit. Mark must explicitly rejoin. The waiting phone parks its input on a known departure or after sustained loss of packet progress. **There is an interval in which John can still transmit after Mark exits.**

| Phase in B | Standard Release | Release with Diagnostics |
| --- | ---: | ---: |
| Process loss to Mac observing John’s mic pause | 3,772 → 5,032.5 | 4,644 → 5,016.5 |
| Process loss to John confirming pause | unavailable | 4,024 → 4,444.5 |
| Relaunch to Mac observing Join Audio | 2,214 → 2,152 | 2,429 → 2,261 |

John’s last detected packet increase was 321 ms before observed process loss in 0020 and a median 220 ms after it in the new calls. The timer from that increase to requesting the pause was nearly unchanged at 4,176 → 4,175 ms. The pause operation itself took 170 → 84.5 ms. These are separate medians, so they need not sum to the overall median. The timing of the last incoming sample relative to process loss matters. The four-second stall rule was unchanged.

Between the last outgoing sample before observed exit and the last before rejoin, the counter increased by 89 packets in 0020 and a median 225.5 in the new tests (152–263). These intervals include time before the exit and vary with packet rate and sampling. They cannot establish how many packets were sent after exit or what was audible. **During the confirmed pause**, all 90 outgoing readings across the ten instrumented calls stayed flat within each call. Each return showed a replacement track, two counter increases, a fresh approved state and a restored mic after Mark’s publication. Standard Release does not expose those internal events.

### Hangup and mic shutdown

| Confirmed stop | A, 0023 → new median (range) | B, 0020 → new median (range) |
| --- | ---: | ---: |
| Hanging-up phone, from tap | 100 → 109 (78–198) | 96 → 96 (79–195) |
| Peer, from server revocation | 244 → 133 (101–228) | 137 → 121 (104–203) |

All 40 endpoint shutdowns in the 20 instrumented calls confirmed the local mute and final engine and publication state. The local and peer mute confirmations came a median 92 and 121 ms after their respective start points. Full shutdown followed a median 9.6 and 1.7 ms later. These checks cannot identify the last packet heard or prove physical mic shutdown.

The sender mute duration and the combined engine queue and switch duration were within 2 ms of each other in all 40 endpoints. They overlap. Adding them would double-count work. In 0056 a peer pause began just before teardown, which waited 144 ms before an engine switch of under 1 ms. At the other 39 endpoints the wait was under 1 ms. The switch itself reached 201 ms. Faster median peer shutdown did not eliminate variability or make every local stop faster.

## CPU, memory and return to idle

| Build | CPU over first 7 s | CPU during Live, seconds 4–7 | Peak MiB | Revocation to both observed idle |
| --- | ---: | ---: | ---: | ---: |
| Standard A | 1,824 → 1,930 | 553 → 588 | 362.1 → 365.0 | 882 → 1,269 |
| Standard B | 1,786 → 1,803.5 | 530 → 563 | 365.3 → 366.1 | 1,133 → 1,324.5 |
| Diagnostics A | 1,786 → 1,875.5 | 568 → 575 | 365.1 → 368.5 | 871 → 1,489.5 |
| Diagnostics B | 1,936 → 1,845.5 | 632 → 565 | 369.6 → 369.0 | 926 → 1,408 |

CPU is summed process time across both phones. Interpolation uses adjacent samples in the same launch. The active window requires both phones observed Live by second four and subsequent Live observations. It excludes 0076, so that cell uses nine calls. Memory is the higher sampled per-process peak. Return to idle includes the interface and Mac polling, which explains why it must be reported separately from confirmed mic shutdown.

Standard Release used 5.8% more CPU in A and 1.0% more in B over the first seven seconds versus its references. Faster progress checks add work and let the app spend more of the window in Live. The experiment cannot isolate their CPU cost. Comparing builds within each randomized block, the median Diagnostics CPU difference was −42.5 ms in A and +31.5 ms in B. Its median peak memory difference was +3.4 and +3.1 MiB. The CPU direction changed across scenarios. A fixed Diagnostics overhead percentage is unsupported.

## Trial selection and verification

The final batch used seed 21, ten shuffled blocks, one verified image per configuration and the original iPhone 17 enrollment profile. The reference numbers are from the [preceding investigation](release-call-comparison.md). Each row below lists the ten completed tests in block order.

| Group | Test numbers |
| --- | --- |
| Standard A | 0050, 0053, 0055, 0062, 0064, 0067, 0077, 0079, 0084, 0087 |
| Standard B | 0048, 0051, 0058, 0059, 0065, 0072, 0074, 0082, 0086, 0090 |
| Diagnostics A | 0046, 0052, 0056, 0061, 0063, 0073, 0075, 0078, 0085, 0088 |
| Diagnostics B | 0047, 0054, 0057, 0060, 0066, 0071, 0076, 0081, 0083, 0089 |

* **Preliminary work, 0026–0045.** The pilot exposed a sampling stall. In 0041, a late increase from 330 to 332 on the old track allowed input restoration to start before the returning phone published. The stronger check rejects that evidence. The entire comparison restarted after the correction. No preliminary call contributes to the medians.
* **Final batch, 40 completed out of 45 attempts.** In 0049 the driver timed out waiting for Approve and neither approval reached the backend. In 0068–0070 the app card remained open and Mark’s process did not exit. In 0080 the switcher did not open. These five incomplete scenarios remain in Diagnostics. The driver can recheck the card and repeat a failed flick. That was necessary in 0071, 0072 and 0083. All slow completed trials remain in the comparison. Completion counts describe the simulator workflow, not a production call success rate.
* The revision audit checked 44 reports, 16,896 events and 72,640 references. The checks covered file digests, source sequences, both approvals, issuance after approval, hangup ownership, launch identity, and the absence of dropped events in retained sequences. The force-quit phone’s interrupted log has an unknown tail. Instrumented B remains **partial** by design. Standard Release has external evidence only. Both process loss and a Join Audio screen were required in B. The Mac comparison view loaded all 40 baseline pairs.

### Reproducing the review

With the same retained local library, run the following from the repository root. Test numbers are local. The commands re-read the evidence without starting calls or changing the originals.

```sh
node scripts/release-results.mjs 20 23 24 25
SC_VERIFY_RECOVERY=1 node scripts/release-results.mjs \
  50 53 55 62 64 67 77 79 84 87 48 51 58 59 65 72 74 82 86 90 \
  46 52 56 61 63 73 75 78 85 88 47 54 57 60 66 71 76 81 83 89
```

The CSV includes the four references as block 0. Blank fields mean unavailable or inapplicable. Time fields use milliseconds, `peakMiB` uses MiB, `heldSamples` and `unavailable` count observations, and `extraPackets` and `heldChange` count packet differences. `initialLower` and `returnLower` are the later lower bounds across the phones. `read` and `readRejoin` are the longer matching screen reads. `initialLive` and `rejoinLive` use the later app update. `local` means the phone that hung up. `Cutoff` measures elapsed time to confirmed mute, `Mute` the operation itself, `Wait` the audio engine queue and `Engine` the engine switch.

Physical iPhone behavior, cellular and Wi-Fi loss, audio routes, background scheduling, the mic indicator, audible cutoff, energy use and battery life remain unverified. The next hardware check should compare the physical indicator and independent audio observation with these timestamps, especially during the interval before the peer detects a force quit.
