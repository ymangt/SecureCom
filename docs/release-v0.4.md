# SecureCom v0.4.0 verification results

**December 21, 2026 · Local simulators only**

[What's changed](../CHANGELOG.md#v040--2026-12-21) · [Simulator setup](https://github.com/ymangt/SecureCom/blob/v0.4.0/docs/simulator-setup.md) · [Build checks](https://github.com/ymangt/SecureCom/blob/v0.4.0/docs/testing.md#release-build-checks) · [Server verification](livekit-server.md) · [Current development results](release-v0.5.md)

All four [targeted calls](#four-targeted-calls) passed the [release checks](https://github.com/ymangt/SecureCom/blob/v0.4.0/docs/testing.md#release-acceptance-checks). All 40 calls in a [separate simulator run](#40-call-simulator-run) also passed. The [clean checkout](#clean-build-and-automated-checks) passed 75 automated tests with six skips and no failures. Physical iPhone behavior and network deployment remain unverified.

## The v0.4 call on screen

These screens show the [v0.4.0 app](https://github.com/ymangt/SecureCom/tree/v0.4.0) on a simulator. LiveKit could access audio in this version. The current development interface stops before audio starts.

<p align="center">
  <a href="images/iphone-incoming.png"><img src="images/iphone-incoming.png" width="31%" alt="John’s phone has approved. Mark’s approval is pending, the room is locked and his microphone is off."></a>
  <a href="images/iphone-live.png"><img src="images/iphone-live.png" width="31%" alt="Mark is live with John. Both approvals are verified, Mark’s microphone is on and audio packets are arriving."></a>
  <a href="images/iphone-ended.png"><img src="images/iphone-ended.png" width="31%" alt="Mark has hung up. Both approvals have ended, the room is locked and his microphone is off."></a>
</p>

<p align="center"><em>Mark’s view of one call, from approval to hangup. Standard Release 40001 · iPhone 17 Pro Max simulator · iOS 27.2</em></p>

<details>
<summary>Call flow, synchronization and performance diagrams</summary>

<picture>
  <source media="(max-width: 760px)" srcset="images/call-flow-mobile.svg">
  <img src="images/call-flow.svg" width="100%" alt="Each phone signs a separate challenge. The service verifies both ML-DSA-65 signatures, then issues individual room tokens. Both encrypted audio connections terminate at LiveKit.">
</picture>

In three matched simulator pairs, the time from a backend decision to the peer applying it fell from 827–937 ms to 0–7 ms. The lower bound reflects clock uncertainty. See the [paired measurements and limits](diagnostics-performance-followup.md).

<picture>
  <source media="(max-width: 760px)" srcset="images/state-sync-mobile.svg">
  <img src="images/state-sync.svg" width="100%" alt="With polling, the peer waits for its next timer. A versioned change request wakes on approval so the phone can immediately fetch the current state.">
</picture>

<picture>
  <source media="(max-width: 760px)" srcset="images/call-performance-mobile.svg">
  <img src="images/call-performance.svg" width="100%" alt="Three matched pairs. Approval propagation fell from 827–937 to 0–7 ms, revocation propagation from 620–784 to 2–9 ms, and confirmed peer microphone stop from 271–585 to 96–184 ms.">
</picture>

In a separate study, both apps reported Live sooner in all 20 matched instrumented pairs. Median approval-to-Live time fell 29.8%, from 1,107.6 to 777.8 ms. These are internal app timestamps. The Mac sometimes observed screen changes seconds later.

<picture>
  <source media="(max-width: 760px)" srcset="images/audio-startup-mobile.svg">
  <img src="images/audio-startup.svg" width="100%" alt="Median times from approval in 20 matched pairs. Both mics published in 740.8 versus 409.2 ms, incoming progress in 1,092.7 versus 759.0 ms and both Live updates in 1,107.6 versus 777.8 ms.">
</picture>

[Matched trials](release-renewal-trials.csv) · [Recovery, shutdown and trade-offs](release-renewal-benchmark.md)

</details>

## Clean build and automated checks

A clean checkout of [`3e615ae`](https://github.com/ymangt/SecureCom/commit/3e615aeb881c61eac78b523d7a36752db913d96a) passed the build policy and dependency checks. All four simulator builds and the Mac Diagnostics package passed verification. Their individual manifests and the combined release manifest all identified the same clean revision.

| Check on `3e615ae` | Result |
| --- | --- |
| Backend and offline regression driver | 29 backend tests and 7 driver tests passed. |
| Release acceptance, phone readiness and focused diagnostics | 22 tests passed using fixtures and local checks. |
| Mac Diagnostics | 17 tests passed. Six opt-in tests required separate setups, calls or reports and were skipped. |
| Paired simulator tests | Compiled in Debug and Release. |

All eight GitHub checks passed on that revision in [PR #1](https://github.com/ymangt/SecureCom/pull/1). They covered [JavaScript and TypeScript with CodeQL](https://github.com/ymangt/SecureCom/actions/runs/50880813506), iOS sources with mobsfscan and backend dependencies with OSV-Scanner. The latter two scans ran on both the [branch push](https://github.com/ymangt/SecureCom/actions/runs/50880795950) and the [pull request](https://github.com/ymangt/SecureCom/actions/runs/50880818062).

## 40-call simulator run

After [two incomplete runs](#earlier-evidence-and-open-issues), we updated the paired test to wait for the receiving app to confirm it was idle before dialing. The regression driver switched to touch-down and touch-up events and allowed more time for fresh screen observations before retrying a tap.

With those fixes in place, all 40 calls passed on a disposable simulator pair. The driver completed 180 taps without a retry. The four targeted calls below were a separate run.

## Earlier build checks

The seven builds below used `525c1ab` plus uncommitted revisions to the offline acceptance reader and its tests. The app, backend, dependency locks and Mac controller matched the earlier build inputs.

| Target | Result |
| --- | --- |
| iOS Simulator | Standard Release 40001, Release with Diagnostics 40002, Developer 40003 and Optimized Developer 40004 passed packaging and variant checks. |
| Mac | SecureCom Diagnostics built with the expected controller, packaged backend and local Node runtime. |
| Generic iPhone | Debug 40003 and Release 40001 compiled unsigned. No signed archive or physical installation was tested. |

All 13 build policy checks gave the expected result with Xcode 27.3, Swift 6.4.4 and Node 26.15.1. Both unsigned iPhone builds still warn about interface orientations and full-screen support. Confirm iPad behavior before distribution. Xcode also reported LiveKit deprecations and skipped App Intents metadata extraction.

The production npm audit reported zero known vulnerabilities. The separate [local media server](livekit-server.md) used LiveKit 1.14.1 with the reviewed WebRTC replacement. WebRTC transport encryption still allows the server to access audio.

## Four targeted calls

For these four calls, the driver ran against two iPhone 17 Pro Max simulators on iOS 27.2 from the enrolled checkout at `ab4905f`. This kept enrollment credentials out of the isolated build. The app inputs matched the isolated builds, but the locally signed images differed.

- **Normal.** John called Mark. Both approved, both showed **Live**, then Mark hung up.
- **Recovery.** Mark called John. After both showed **Live**, Mark quit the app. John’s microphone paused. Mark reopened the app and tapped **Join Audio**. Both returned to **Live**, then John hung up.

| Build and scenario | Security | Performance record | Both recovery confirmations | Both screens observed live after rejoin |
| --- | --- | --- | ---: | ---: |
| Standard · normal | Pass | Complete | — | — |
| Standard · recovery | Pass | Complete | 995 ms | 2,514 ms |
| Diagnostics · normal | Pass | Complete | — | — |
| Diagnostics · recovery | Pass | Complete | 1,008 ms | 1,749 ms |

Both recovery intervals start at the replacement token request. The driver attempted each combination once. An independent read of all four reports agreed. Each call ended with revocation, successful room cleanup, no outstanding cleanup, both apps idle and both enrollment profiles unchanged.

Standard provides external observations. The instrumented build also confirmed microphone shutdown on both phones. During its recovery the outgoing packet counter stayed flat across 11 samples. The returning stream showed new progress and the app refreshed its authorization. A simulator cannot establish physical microphone cutoff or audible speech.

### Timing limits

The performance reader found all required measurements. No absolute speed limit was configured. One call per combination cannot establish a trend or a percentile.

The slowest external observation of **Live** took 7,997 ms. In that instrumented call both apps logged a Live update within 734 ms of the grant. During Standard recovery, the observer reported both phones idle 7,432 ms after revocation. By about 1,831 ms on the Mac clock, screenshots from both phones already showed a locked room and the microphone off. Neither the screenshots nor the app events establish when the first frame appeared.

## Earlier evidence and open issues

- **Regression suite.** The earlier build passed 178 of 186 selected tests with eight skips and zero failures. The revised reader later passed 11 focused tests. These are separate runs.
- **Call campaigns.** The first run accepted 21 of 22 attempts. The app switcher failed to deliver the intended exit on attempt 22, leaving cleanup unverified at cutoff. The next run accepted 38 of 39 attempts. The final recovery had an ambiguous packet sample at the pause boundary. That result remains inconclusive. Neither run completed 40 calls. The four targeted calls stand separately.
- **Interface.** All four sampled Standard Release checks passed. One Debug accessibility check failed on the developer Logs button’s contrast. The larger [accessibility plan](https://github.com/ymangt/SecureCom/blob/v0.4.0/docs/testing.md#accessibility-checks) remains open.
- **Diagnostic timing.** The final local-only input sample took 25.791 and 29.936 ms in two synthetic runs. Both used a stub audio room. The cause remains unknown and those values cannot establish microphone shutdown time on a phone.

## Release boundary

The 40-call run used the test fixes later committed in `3e615ae`. The clean checkout verification did not repeat those calls. Keep enrollment stores, private screenshots, raw reports and the server executable out of Git. If authorization, microphone shutdown, cleanup or enrollment continuity fails, stop validation and preserve the attempt. Keep both apps and the backend on a compatible protocol. Do not restore the affected LiveKit 1.13.11 binary.

[Signed iPhone validation](diagnostics-hardware.md) still needs Face ID and key continuity, speech in both directions, audio routes and interruptions, microphone cutoff and remote provider enforcement.
