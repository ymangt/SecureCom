# SecureCom v0.5 verification

**Phase 3.2 · 31 December 2026 UTC · Development snapshot, local simulators only**

The ordinary app verifies peer acceptance with audio off. Opt-in tests continued an accepted call into protected audio on two simulators. Both caller orders sustained synthetic calls for up to ten minutes. **User-facing audio and physical-device behavior remain unverified.** Release sign-off is still pending.

[Run the tests](testing.md) · [Audio test methods](protected-audio.md#exercise-the-boundaries) · [Acceptance criteria](e2ee-acceptance.md) · [v0.4.0 results](release-v0.4.md)

## What ran where

[PR #2](https://github.com/ymangt/SecureCom/pull/2) reached [`7169e29`](https://github.com/ymangt/SecureCom/commit/7169e29b776ff301341bcf339ca1558b6b18d52f). That commit changed three workflows and the testing guide. The final simulator review covered [`e85bfda`](https://github.com/ymangt/SecureCom/commit/e85bfdabb0db3b09f88492a4c63835ec03a900bf), matching all 728 tracked files and modes. The review checked 177 saved evidence files against their checksums. Raw logs and the private distribution stay off GitHub.

### GitHub checks

GitHub reported **10 successful checks and one intentional skip** at `7169e29`. The functional tests repeat some cases under a second profile. A workflow pass concerns only its selected checks.

| Run | Result |
| --- | --- |
| [Functional regression](https://github.com/ymangt/SecureCom/actions/runs/53040476954) | 343 executions passed without skips. Node ran 256 in the main group, 15 in a second profile and 14 offline collector cases. Python ran 58. |
| [Swift CodeQL](https://github.com/ymangt/SecureCom/actions/runs/53040476968) | Debug and Release each verified 41 required source files and reported zero alerts. The alternative language job skipped while GitHub’s default analysis was active. |
| [Default CodeQL](https://github.com/ymangt/SecureCom/actions/runs/53040470722) | JavaScript/TypeScript and Python passed. The [duplicate-key fixture](../scripts/service-approval-fixture.mjs) still tests rejection of an escaped duplicate field. |
| [Mobile and dependency scans](https://github.com/ymangt/SecureCom/actions/runs/53040477416) | Both passed. OSV found no issues. Mobile review still has three low-severity items covering device compromise, server identity and app inspection. See [security follow-up](e2ee-acceptance.md#security-follow-up). |

### Local Apple checks

The [public Apple selection](testing.md#public-apple-tests) ran locally across three revisions. The earlier [hosted Debug job](https://github.com/ymangt/SecureCom/actions/runs/53014740142) failed without a retained Xcode error. Its cause remains unknown. The native job received no runner, and a [later combined job](https://github.com/ymangt/SecureCom/actions/runs/53020251737) was cancelled before it ran.

| Revision | Local result |
| --- | --- |
| [`3739dcf`](https://github.com/ymangt/SecureCom/commit/3739dcf9945a6a56af250892a9c2713af6d5c694) | 42 unit and three UI tests passed in each of Debug and Release using a disposable test host. |
| [`43f5b32`](https://github.com/ymangt/SecureCom/commit/43f5b3214e515c45d5921877f950615db6ca03d9) | Two simulators responded and were removed. This measured capacity only. |
| [`8a49922`](https://github.com/ymangt/SecureCom/commit/8a49922abe20920c0cb6aa3c7e2f158d77e94b4b) | Build policy, Release build, 24 default Mac tests, both interoperability profiles, native controls, shutdown sanitizers, 26 peer tests and seven frame tests passed. Six Mac tests require an explicit opt-in. |

## Observer playback

A receiver counted **52 tones from a 50-tone input**. It reported two order errors even though all 834 sends matched server writes and receives. The first 28 calls had passed. This failure stopped the selection with 19 calls unstarted.

The [simulator observer](../ProtectedMediaHarness/Integrated/Observed.mm) now requests scheduling support for each synthetic feed. The [controller](../ProtectedMediaHarness/Integrated/rooms.mjs) checks input and playout timestamps independently. In the corresponding repeat, each receiver counted 50 tones in order. The largest callback gap fell from 109.064 to 12.787 ms. Host load also changed, so the comparison cannot isolate the effect of scheduling.

| Evidence at `e85bfda` | Calls | Ordered receiver labels |
| --- | ---: | ---: |
| Retained direct calls with matching inputs | 8 | 1,200 |
| New observer runs, including three ten-call sequences | 37 | 2,300 |
| New SDK recovery calls | 3 | 600 |
| **Final selection** | **48** | **4,100** |

All 48 calls in the final selection passed. The 40 new calls recovered 2,900 ordered labels. Receiver sequences lasted 6.97–7.02 seconds. Across 36 controlled observer calls, 19,043 sends matched server writes and receives. The immediate and controlled recovery checks matched 1,671 and 1,666 sends respectively. The scheduling change applied to the test fixture. The distributed framework and timing limits stayed the same.

## Earlier evidence by build

The final review rechecked these results against their original inputs. The observer change did not trigger a fresh run of every campaign. Keep the totals separate.

### Installed apps

At [`e3bc4a0`](https://github.com/ymangt/SecureCom/commit/e3bc4a039184515d5f5e2cff401f0574041bd43d), 35 scenarios covered both callers, including seven denials before media started. All 70 app processes reported audio off at close. [Brief calls](testing.md#initial-protected-audio) exercised system input. [Sustained calls](testing.md#sustained-protected-audio) used synthetic audio with microphone access denied.

The six sustained calls ran for 60, 300 and 600 seconds in each caller order. The five-minute cases recovered from all 48 injected service interruptions. Across the six calls, the endpoints recorded 368 accepted renewals and 156 presence rotations. The longest observed progress gap was 152.211 ms.

Across the 35 scenarios, closing counters showed 406 more sends than receives. Deliberate stall tests accounted for 398. Eight differences were one frame each. These snapshots cannot explain individual frames or prove audible playback.

### Media and shutdown

At [`53f503f`](https://github.com/ymangt/SecureCom/commit/53f503fc298b14e33b4538cc9f50d336c1e0eb2d), all 1,152 [media scenarios](protected-audio.md#exercise-the-boundaries) passed across five groups and four caller/approval orders. Receivers recovered 3,200 labels. A later replay with the stricter reader rejected 151 altered reports.

- **Setup.** The 76 schedules produced 52 successes and 24 expected refusals at the required stage.
- **Timed stops.** All 41 cases passed, including complete delivery in the 40 immediate directions.
- **Untimed matrix endings.** Across 184 endings, counters showed 20,313 sealed frames, 20,309 sends and 20,307 receives. Two packaged sends lacked matching receives at close. The timed tests cannot explain those differences.

The [earlier campaign](https://github.com/ymangt/SecureCom/blob/7169e29b776ff301341bcf339ca1558b6b18d52f/docs/protected-audio.md#phase-32-package-and-startup) recorded two unmatched **direct** sends and separate failed delivery trials. Those observations retain their original outcomes.

### Restart timing

An [earlier review](https://github.com/ymangt/SecureCom/commit/1162080bbc50aa7bc7f19521f8c59edec668f21f) caught an extra-tone failure that a timing-only verdict had hidden. In a separate clock experiment, 7.12 seconds of audio windows spanned up to 8.47 seconds of elapsed time. Both ends had slowed down. The [restart test](protected-audio.md#calls-after-a-restart) now measures elapsed time independently of tone order and audio windows.

At [`30fb248`](https://github.com/ymangt/SecureCom/commit/30fb248a08310ad499d7244a365d63439fd71e7c), 17 calls on the original distributed framework produced 3,400 labels in order and 14,177 matched sends and receives across 34 directions. Measured receiver spans were 6.959–7.038 seconds. Immediate restart timing remains deferred to physical phones, even when the simulator measurements meet the limits.

## Remaining work

Both call layouts still need user-facing audio, accessibility and diagnostics checks. Explicit mute is deferred. Recovery and rejoin need their own app tests. [Signed iPhones](diagnostics-hardware.md) must establish actual microphone cutoff, audible speech, restart behavior and operation on real networks. The project has had no professional security audit.
