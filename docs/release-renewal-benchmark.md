# Recovery after a force quit on two iPhone simulators

**All 20 verified recoveries returned to Live and ended by hangup.** Across all attempts with a recorded process exit, authorization expired in 8 of 28 earlier recoveries and 0 of 21 new ones. The 35-second deadline stayed the same. The extra new recovery ended normally but lacked a final screen reading. No physical phones were tested.

[80 matched calls (CSV)](release-renewal-trials.csv) · [Previous 40 verified calls](release-pause-benchmark.md) · [Run the protocol](diagnostics.md#repeatable-release-measurements)

## What changed

A returning phone could finish connecting just before its deadline and then wait up to seven seconds for its next ordinary state check. Seven of the eight earlier expiry attempts requested the replacement token with less than seven seconds of estimated time left. Four briefly showed Live. The new phone builds check in as soon as they can confirm an active audio session. The Mac also shares screen observations between Diagnostics and the test driver, and Compare identifies slow and missing readings.

1. **Before reconnecting**, the returning user still chooses Join Audio. The backend still requires the approved call. Replacing the token starts a new recovery ID for two supported sessions. A token, presence connection or app launch cannot extend either deadline.
2. **Before publishing**, the returning app refreshes authorization after connecting. The surviving app waits for two new packet advances on the same incoming stream and fresh foreground authorization before restarting its input. Initial and ongoing stall limits remain four and two seconds.
3. **After publishing**, each phone can use an immediate authenticated state check to confirm its own monitored session. An ordinary qualifying read also counts. The server checks the call, participant, current session, recovery ID, link status and both deadlines. It wakes waiting clients on the second confirmation. This adds no periodic timer.
4. **Before showing Live again**, each app needs both server confirmations and its local audio evidence. The mic can be on while the UI says “Confirming recovery.” The server accepts client check-ins. They cannot independently attest that either speaker produced sound.

## What the Mac observed on both Release builds

Times are milliseconds. Each entry gives the earlier and new medians, percentage change and the count of matched blocks with a lower new result. Each row has ten earlier and ten new calls. A is a normal call. B includes a force quit and rejoin. Diagnostics means Release with Diagnostics. The Mac sees the first matching accessibility response on the slower phone, except for the one surviving phone during the pause.

| Build and scenario | Grant to both Live | Return request to both Live | Exit notification to visible pause | Revocation to both ready |
| --- | ---: | ---: | ---: | ---: |
| Standard A | 1,874.5 → 1,678.5 (−10.5%, 7/10) | — | — | 448 → 1,262 (+181.7%, 1/10) |
| Standard B | 2,392.5 → 2,146 (−10.3%, 7/10) | 2,387.5 → 2,247 (−5.9%, 4/10) | 787.5 → 694.5 (−11.8%, 6/10) | 1,441.5 → 1,033 (−28.3%, 4/10) |
| Diagnostics A | 1,627.5 → 1,465 (−10.0%, 7/10) | — | — | 392.5 → 1,115 (+184.1%, 1/10) |
| Diagnostics B | 4,538 → 2,129.5 (−53.1%, 9/10) | 2,473 → 2,118 (−14.4%, 8/10) | 788 → 732.5 (−7.0%, 7/10) | 618 → 2,908.5 (+370.6%, 1/10) |

Standard Release reached the first observed Live sooner in 14 of 20 matched calls. The rejoin median fell 5.9%, but only four of ten matched rejoin times fell. The evidence for a consistent Standard Release rejoin speedup is weak. The clear improvement is that the recoveries stayed authorized. Rejoin time starts at the replacement token request, excluding the interruption, relaunch and time to select Join Audio.

**Which pause clock to use.** The independent exit notification is closer to the event than the first process-absent poll, though it includes notification latency. The historical Compare measure starts at that poll and requires a later query. Under that definition Standard B went from 977.5 to 1,049.5 ms (+7.4%) and Diagnostics B from 982.5 to 864.5 ms (−12.0%). Neither screen metric timestamps microphone shutdown.

## Evidence from the phones

Only Release with Diagnostics provides the internal events below. Times across processes use the midpoint of a calibrated interval. The exit comparison uses the shared Mac and simulator clock. Local stop times start at the tap. Peer stop times start at backend revocation.

| Phone event or operation, ms | A | B |
| --- | ---: | ---: |
| Creation to peer state | 3.92 → 6.29 (+60.7%, 2/10) | 5.23 → 7.28 (+39.0%, 3/10) |
| Grant to peer state | 2.13 → 2.42 (+13.5%, 2/10) | 2.27 → 2.57 (+13.2%, 6/10) |
| Grant to both connected to media | 79 → 68.4 (−13.4%, 7/10) | 65.8 → 66 (+0.4%, 5/10) |
| Microphone publication operation | 664.3 → 343.2 (−48.3%, 10/10) | 677.9 → 341.1 (−49.7%, 10/10) |
| Grant to both published | 740.8 → 419.8 (−43.3%, 10/10) | 745.8 → 409.2 (−45.1%, 10/10) |
| Grant to incoming progress | 1,092.7 → 767.7 (−29.7%, 10/10) | 1,095.8 → 759 (−30.7%, 10/10) |
| Grant to both Live updates | 1,107.6 → 786.3 (−29.0%, 10/10) | 1,114 → 777.8 (−30.2%, 10/10) |
| Exit notification to pause requested | — | 154 → 155 (+0.6%, 1/10) |
| Pause request to mic off | — | 82.6 → 88.4 (+7.0%, 5/10) |
| Exit notification to confirmed pause | — | 237.5 → 243 (+2.3%, 5/10) |
| Rejoin request to returning publication | — | 374.5 → 306.6 (−18.1%, 8/10) |
| Rejoin request to surviving mic restored | — | 1,005.4 → 1,040 (+3.4%, 5/10) |
| Rejoin request to both Live updates | — | 1,760.6 → 1,689.5 (−4.0%, 8/10) |
| Revocation to peer state | 12.4 → 8.4 (−32.1%, 5/10) | 5.49 → 5.74 (+4.5%, 4/10) |
| Local sender mute | 118.5 → 90.9 (−23.3%, 7/10) | 159.7 → 103.9 (−34.9%, 8/10) |
| Peer sender mute | 39.3 → 69.1 (+75.7%, 4/10) | 39.4 → 72.6 (+84.4%, 5/10) |
| Full local mic shutdown | 142.8 → 101.5 (−28.9%, 7/10) | 161.3 → 106.7 (−33.8%, 9/10) |
| Full peer mic shutdown | 152.6 → 133.1 (−12.8%, 9/10) | 176.8 → 127.3 (−28.0%, 8/10) |
| Revocation to both enabled controls | 23.2 → 22.4 (−3.1%, 3/10) | 21 → 21.9 (+4.2%, 5/10) |

**Initial Live.** The combined median fell from 1,107.6 to 777.8 ms (−29.8%) and all 20 matched times fell. Publication took 341.1 ms instead of 669.9 ms. The interval from both publications to both incoming progress checks stayed near 350 ms. The timing difference is concentrated in publication. Different host sessions and simulator audio conditions prevent attributing that entire change to this patch.

**Force quit.** The backend reported an interruption a median 151 ms after the process exit notification in both batches. Pause requests followed at 154 → 155 ms from exit. Confirmed mic pause took 237.5 → 243 ms (+2.3%), with ranges of 223–276 and 212–347 ms. The slowest new pause was Test 0156. Its pause operation took about 192 ms. The extra spread was in stopping audio. In all ten new instrumented B calls the outgoing packet counter was flat inside each pause, across 110 distinct interior samples with a 100 ms margin at each boundary. No mic-on state appeared between confirmation and restart. These observations cannot identify the last transmitted or audible packet.

**Rejoin.** In all 20 new B calls the backend accepted exactly one recovery confirmation per participant. Mark confirmed after a median 303.5 ms and both confirmed after 1,058.8 ms (976.2–1,311.5). In all ten instrumented B calls even the earliest aligned bound of each Live callback followed the final confirmation by at least 3 ms. On John’s phone the two incoming advances on the replacement stream were 162–170.8 ms apart. Both the fresh authorization and Mark’s publication preceded input restart. John’s confirmed mic restoration took 34.6 ms longer at the median, while both Live updates arrived 71.1 ms sooner.

**Normal hangup.** Full shutdown improved from 153.5 to 106.5 ms locally and from 164.9 to 131.1 ms on the peer. The peer took longer to confirm sender mute, 39.3 → 69.1 ms (+29.8 ms). The peer SDK mute operation itself went from 13.2 to 39.6 ms. Mute and engine work can overlap. This deserves an on-device check even though full shutdown was faster. The first enabled call control cannot prove audio shutdown.

## CPU and memory

| Build and scenario | First 7 s CPU, ms | First second CPU, ms | Live seconds 4–7 CPU, ms | Peak process memory, MiB |
| --- | ---: | ---: | ---: | ---: |
| Standard A | 1,647 → 1,619.5 (−1.7%, 6/10) | 452.5 → 485.3 (+7.2%, 2/10) | 511.3 → 541.3 (+5.9%, 2/10) | 363.2 → 361.5 (−0.5%, 7/10) |
| Standard B | 1,576.5 → 1,669 (+5.9%, 2/10) | 417.2 → 473 (+13.4%, 1/10) | 518.8 → 551.6 (+6.3%, 3/7) | 364.6 → 364.9 (+0.1%, 4/10) |
| Diagnostics A | 1,698.5 → 1,651 (−2.8%, 7/10) | 423.8 → 501.7 (+18.4%, 2/10) | 539.7 → 552.5 (+2.4%, 5/9) | 365.9 → 364.7 (−0.3%, 8/10) |
| Diagnostics B | 1,463 → 1,622.5 (+10.9%, 1/10) | 402.2 → 508.9 (+26.5%, 2/10) | 512 → 530.3 (+3.6%, 1/4) | 368.3 → 368.1 (−0.1%, 8/10) |

Standard Release used 1,629 → 1,641.5 ms of combined app CPU in the first seven seconds (+0.8%). Both B groups used more, even though this window ends before the swipe. Faster startup can move work into the first second. Across both builds, 30 matched pairs qualified for seconds 4–7 and their median rose from 515.5 to 545.7 ms (+5.9%). Initial authenticated state reads in seconds 1–8 remained exactly two per call across both phones. These samples leave host load and other sources of variation unresolved.

CPU uses interpolated cumulative process samples within one launch, omitting gaps over two seconds. Seconds 4–7 require Live observations by second four and continued Live at subsequent qualifying samples. Peak memory is the larger phone process peak. The figures exclude the Mac app, backend and media server. They cannot establish physical battery impact or isolate observation overhead.

## How much to trust the screen timings

The collector ties reads to one simulator launch and process. The driver gets recognized states and controls over the private local socket, reserves a short gap for a tap or swipe, and checks fresh observations before repeating an action. CPU sampling continues during slow screen queries. The Mac marks a measurement Delayed if the final read exceeds one second or the window exceeds 1.5 seconds. Unavailable means there is no usable result. An observation bounds when a screen may have changed, assuming it stayed in that state.

| Observation check | Previous | New |
| --- | ---: | ---: |
| Unavailable / finished reads in verified calls | 36 / 3,884 (0.93%) | 22 / 3,153 (0.70%) |
| Verified calls with any unavailable read | 19 / 40 | 15 / 40 |
| Reads left unfinished when observation ended | 67 | 50 |
| Unavailable / finished reads across all attempts | 59 / 5,329 (1.11%) | 32 / 3,801 (0.84%) |
| Delayed initial Live readings | 39 / 80 | 39 / 80 |
| Delayed rejoin Live readings | 15 / 40 | 21 / 40 |
| Delayed pause readings | 4 / 20 | 0 / 20 |
| Delayed ready readings | 9 / 80 | 21 / 80 |

All 22 unavailable reads in new verified calls timed out. Eighteen were on John’s simulator. The rate fell by about 25% relative to the earlier rate, but the collector took fewer readings and more results spanned wide windows. Fewer reads failed, but the Mac still saw some screen changes several seconds late.

**Why ready sometimes looks worse.** In 32 of the earlier 40 calls, the successful ready query on the phone that hung up began before revocation. In the new batch that happened zero times. The driver now reserves the reader for the tap. On the tapping phone the median start of that query moved from 373 ms before revocation to 246.5 ms after, and its median duration rose from 654 to 1,051 ms. The tapping phone was last or tied in 39 of 40 new calls. Across the 20 instrumented calls the actual enabled-control update changed from 21.8 to 22.0 ms. In Test 0189 it occurred at about 22 ms and the Mac saw both ready at 8,359 ms.

A sensitivity check requiring the query to start after revocation on both phones gives a combined ready median of 1,541.5 → 1,327.5 ms. Allowing a terminal query to span revocation gives 540.5 → 1,297.5 ms. Neither comparison can establish how fast Standard Release actually updated the screen.

## Attempts and verification

The earlier campaign had 40 verified calls in 54 attempts (0096–0149). The new one had **40 in 53** (0155–0207). The new batch includes all 40 complete measurements, regardless of speed. There were 50 grants in each campaign. The number of successful recoveries increased from 20 of 28 recorded exits to 21 of 21. Across those 21 new recoveries, the first returning Live screen result followed the final backend confirmation by at least 107 ms. This is a small simulator sample. It does not establish a zero failure rate.

* **0174, 0177–0179, 0201–0202 and 0204–0206** reached the app switcher step but never verified a process exit. No recovery began.
* **0190** recorded both check-ins, Live on both screens and a normal hangup. John’s final two checks timed out. Including its available readings in Standard B would give 2,288 ms to initial Live and 2,343 ms to rejoin. It is excluded from all paired medians.
* **0196–0198** could not confirm controls during call setup. None granted access or issued a token.
* The affected simulator was restarted in place after 0179, 0198 and 0206. The runner resumed the same unfinished slot without replacing any verified call. No simulator was erased or re-enrolled.

**Separate checks before the campaign.** Tests 0150–0152 exposed missed taps and an unrecognized Cancel control. Test 0153 completed the corrected B flow. Test 0154 added a deliberate 16-second wait before Join Audio. The token request came 38.64 seconds after approval with an estimated 3.36 seconds left on Mark’s deadline. Mark checked in 438 ms later, both confirmed by 1,033 ms and the call ended by hangup after 47.19 seconds, beyond the former deadline. No pilot enters the paired comparison.

**Automated checks.** All 49 backend and collector tests passed. Simulated clock tests covered one millisecond before, exactly at and one millisecond after expiry, as well as stale sessions, wrong participants and repeat replacement. The iOS suite passed 63 tests with one optional cost test skipped. It checked that expiry during connection prevents publication and that a monitored return waits for both confirmations. The Mac suite passed 15 tests with four opt-in tests skipped. The real enrolled-pair workflow ran separately for the trials. All 40 matching report pairs loaded in the Mac comparison test.

**Evidence integrity.** All 80 retained revisions passed manifest and file checks, covering 32,403 events and 135,969 references. We checked launch identities, build consistency, sequence gaps, duplicates, approvals, call and token ordering, interruption and the two check-ins. Interrupted phone recordings have an expected unclean end. The relaunched process has its own recording. Neither Standard Release phone stored an internal diagnostic trace. The installed apps matched Standard Release at completion. Both enrollment profiles and setup files matched their original checksums.

## Reproduction and limits

Use the [Release protocol](diagnostics.md#repeatable-release-measurements) and `--variant both --scenario both --repeat 10 --seed 21 --retries 2`. The runner uses the same Mac session as Start Test. Pair on build, scenario and shuffled block. Each of ten blocks contains all four combinations. The previous group is the 40 rows labeled `new` in the [pause study data](release-pause-trials.csv). Both campaigns used the same two enrolled iPhone 17 Pro Max simulators on iOS 27.2. Each build kept a single executable image within a campaign. Results from separate sessions can vary with host and simulator state.

* **A** — John calls Mark. Both approve and reach Live. Mark hangs up after at least seven seconds.
* **B** — Mark calls John. Both approve and reach Live. After at least seven seconds the driver opens the app switcher and swipes away Mark’s verified SecureCom card. It checks exit and John’s paused mic, relaunches Mark through Diagnostics and selects Join Audio. John hangs up after at least four more seconds of Live.
* **CSV** — One row per verified call. Blank fields are unavailable or inapplicable. Times are milliseconds unless noted. Decimal values are rounded to two places. See the [original column guide](release-pause-benchmark.md#reading-the-csv) for shared fields. `peerCreated`, `peerGrant` and `peerRevocation` measure the peer’s applied state relative to the backend. `healthyReads` counts authenticated state requests from second one up to second eight.
* `observed` and `delayed` count classified phone milestones. `finishedReads`, `noResult`, `missedA` and `timeouts` distinguish completed readings, unfinished queries, unavailable reads on John’s phone and timeouts. Older records lack timeout reasons. `liveWindowMs` and `idleWindowMs` give the widest per-phone window. `markRenewMs` and `bothRenewMs` start at the rejoin token request. `earliestLiveMargin` gives the smallest aligned lower bound of a returning Live update relative to the final check-in.
* Keep raw reports, private driver logs and setup files local. Saved reports are read in place. The independent exit time requires the private driver log. Packet counters and UI state cannot prove physical microphone cutoff, audio delivery, behavior under real network loss or battery cost. Verify these on two phones before treating this as a release candidate.
