# SecureCom v0.4.0 candidate review

**December 21, 2026 · Local simulators · Unreleased**

[What's changed](../CHANGELOG.md#unreleased) · [Simulator setup](simulator-setup.md) · [Build checks](testing.md#release-build-checks) · [Server verification](livekit-server.md)

All seven products built from fresh output directories. Four targeted calls passed the [release checks](testing.md#release-acceptance-checks). The earlier 40-call campaign remains incomplete. These results support a local simulator demo. They do not establish reliability on a network or a physical phone.

## What was built

The isolated build used `525c1ab` plus uncommitted revisions to the offline acceptance reader and its tests. The app, backend, dependency locks and Mac controller matched the earlier candidate inputs.

| Target | Result |
| --- | --- |
| iOS Simulator | Standard Release 40001, Release with Diagnostics 40002, Developer 40003 and Optimized Developer 40004 passed packaging and variant checks. |
| Mac | SecureCom Diagnostics built with the expected controller, packaged backend and local Node runtime. |
| Generic iPhone | Debug 40003 and Release 40001 compiled unsigned. No signed archive or physical installation was tested. |

All 13 build policy checks gave the expected result with Xcode 27.3, Swift 6.4.4 and Node 26.15.1. Both unsigned iPhone builds still warn about interface orientations and full-screen support. Confirm iPad behavior before distribution. Xcode also reported LiveKit deprecations and skipped App Intents metadata extraction.

The production npm audit reported zero known vulnerabilities. The separate [local media server](livekit-server.md) used LiveKit 1.14.1 with the reviewed WebRTC replacement. WebRTC transport encryption still allows the server to access audio.

## Four targeted calls

The driver ran against two iPhone 17 Pro Max simulators on iOS 27.2 from the enrolled checkout at `ab4905f`. This kept enrollment credentials out of the isolated build. The app inputs matched the isolated builds, but the locally signed images differed. No call ran on a clean committed revision of the final candidate.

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

- **Regression suite.** The earlier candidate passed 178 of 186 selected tests with eight skips and zero failures. The revised reader later passed 11 focused tests. These are separate runs.
- **Call campaigns.** The first run accepted 21 of 22 attempts. The app switcher failed to deliver the intended exit on attempt 22, leaving cleanup unverified at cutoff. The next run accepted 38 of 39 attempts. The final recovery had an ambiguous packet sample at the pause boundary. That result remains inconclusive. Neither run completed 40 calls. The four targeted calls stand separately.
- **Interface.** All four sampled Standard Release checks passed. One Debug accessibility check failed on the developer Logs button’s contrast. The larger [accessibility plan](testing.md#accessibility-checks) remains open.
- **Diagnostic timing.** The final local-only input sample took 25.791 and 29.936 ms in two synthetic runs. Both used a stub audio room. The cause remains unknown and those values cannot establish microphone shutdown time on a phone.

## Release boundary

A release needs an identified, clean source revision and an explicit decision on the incomplete campaign. Keep enrollment stores, private screenshots, raw reports and the server executable out of Git. If authorization, microphone shutdown, cleanup or enrollment continuity fails, stop validation and preserve the attempt. Keep both apps and the backend on a compatible protocol. Do not restore the affected LiveKit 1.13.11 binary.

[Signed iPhone validation](diagnostics-hardware.md) still needs Face ID and key continuity, speech in both directions, audio routes and interruptions, microphone cutoff and remote provider enforcement. Hybrid post-quantum end-to-end encryption remains a [v0.5 proposal](../README.md#roadmap).
