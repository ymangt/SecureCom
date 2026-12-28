# Reconstructing a SecureCom test

**v0.5 · Phase 2.3.** [Set up both phones](simulator-setup.md) and read the [v2 event guide](reviewer.md#reading-v2). For this phase, verify the same call’s approval records, peer acceptance and local stop on both endpoints. Audio stays off. A report with just the service and screen observations cannot prove both endpoints verified ACCEPT. The live audio, rejoin and performance procedures below describe v0.4.

See the [simulator comparison for Tests 0004–0009](diagnostics-performance-followup.md) for measured latency, request counts and limitations.

| Question | Minimum observations | Independent check | Limit |
|---|---|---|---|
| Was the installation usable? | Restored installation slot when available. Enrollment itself is excluded | Reopen and challenge | Key continuity needs hardware |
| Who approved? | Tap, challenge, authentication, recheck, signature outcomes, server commit | Other participant's next state | Possession does not identify a speaker |
| Did a request land? | Attempt before send, receipt, rejection or commit, response queued/finished, local completion | Reconciliation after lost response | Missing receipt cannot prove nonarrival |
| What was slow? | Local intervals and four stamps per returned request | Controlled delay, independent clock | No exact one-way split |
| Did the screen catch up? | Generation, applied/discarded state, marker | Actual video frame PTS | Rendering and system UI gaps |
| Did media flow? | Intent, permission, connection, publication, track-scoped samples | Opposite endpoint and operator | Packets cannot prove audibility |
| Did it stop? | Persisted intent, cancellation, suspension, worker completion, engine and publication checks | Mic indicator and provider observations | Absence cannot prove token invalidation |
| Is this complete? | Process boundaries, sequence, drops, clean footer | Expected epochs and file counts | Missing whole files and unflushed tail |

## Decision criteria

First distinguish a returned approval from an accepted approval with a lost response, without consulting fixture truth. Require a unique, route-matched request link or explicitly withhold attribution. Prefer the least operator work among options preserving the same evidence across an outage and termination without unapproved transport. For buffering use the smallest tested capacity surviving a burst of 100 observations before the writer runs. Keep every state change, compare sample thinning against short track changes and resets. Prefer existing request timestamps over extra traffic if they bound the known offset under asymmetric delay. Prefer sparse marks if residual is within two recorded frames on a continuous segment with fewer updates and no controls covered. Report any unmet criterion.

## Managed workflow

### One-time setup

1. Use a local encrypted, non-synced operator account. Install Xcode with iOS support and OpenSSL. Run `bash scripts/install-node.sh` and `bash scripts/node.sh npm ci --prefix Backend` in the project, then `bash scripts/build-diagnostics-mac.sh` in the Git root. Open **build/Current/SecureCom Diagnostics.app**. Bookmark this path. Each successful rebuild updates it in place. Quit and reopen the app after rebuilding to load the new version. The local ad-hoc signature is for development. The bundle contains the native viewer, local helpers and installed Node dependencies. It excludes service state, certificates, credentials, recordings and the media server. The helper starts automatically. Keep this app version in place through recovery.
2. For simulators, select your existing enrolled pair and grant microphone permissions when needed. For a new simulator, install SecureCom and enroll outside the test. Signed iPhones still require compatible signed Debug apps. Do not uninstall or erase the simulator. The local Mac build remembers the project Backend directory so it can run the same `node start.mjs` as `npm --prefix Backend start`. Rebuild Diagnostics if you move the checkout. Choose a local livekit-server executable if it is outside the standard install paths. The simulator workflow restarts SecureCom for build selection. It never erases a simulator, uninstalls the app or edits enrollment records.
3. **Show private configuration folder** opens `~/Library/Application Support/SecureCom Diagnostics`. This is the diagnostics library. The default simulator enrollment stays in `Backend/private/approval-v2`. Named profiles have separate directories as described below. Existing simulators enrolled there need no new codes. Only for a fresh installation, provision privately with `setup-codes.json` outside any recording or report. For an authorized signed profile use the [hardware checklist](diagnostics-hardware.md) and separate `phones` subtree. Keep all private state outside the review folders. Never reuse a production deployment. Readiness and pairing before enrollment do not require a call session.
4. In New Test select the environment and two different participants. Refresh devices and use **Check build**. Simulator preflight hashes the installed Debug dylib or Release executable. The selected build is verified again after installation. For a signed installation, verify the intended Debug build privately. Paired discovery checks the bundle and process state. A logging client reports the actual hash on first contact. Confirm free storage and permissions on both devices, check the selected Mac interface, approval origin and backend build. The first authenticated connection tests reachability and certificate trust. An unassigned device remains expected.

### Choosing a simulator build

In **New Test → App on both phones**, choose the build for both members of one enrolled pair. **Start Test** compiles the current checkout with Xcode, checks both existing installations, closes SecureCom if open and installs the matching app in place where necessary. Finish calls first. The first build can take several minutes. Each variant has its own build directory under `build/SimulatorBuild`. The [build checks](testing.md#release-build-checks) verify the signed image and backend before installation. **Stop Test** leaves the selected version installed.

| Choice | Interface and compiler | Evidence |
| --- | --- | --- |
| Developer | Developer UI, Debug | Phone logs, backend and Mac observations |
| Release with Diagnostics | Release UI and optimization with the app-only `SC_CAPTURE` flag | Phone logs, backend and Mac observations |
| Standard Release | Normal Release without capture flags or launch tickets | Backend and Mac observations only |

The advanced **Optimized Developer** control uses Release optimization and capture with the developer interface. It can help isolate UI differences. **Use an existing Debug session** preserves the older attach workflow and skips installation and performance sampling. These choices apply to the regular local simulator service. Signed phones and custom lab ports retain their existing workflows.

**Compare** loads two verified revisions. Choose **Third test** for three sets of performance measurements. Pair the same scenarios and roles. Match the order of calls when a test contains more than one. A dash indicates unavailable evidence. A SwiftUI update describes a state change and does not prove a frame reached the screen. Standard Release has no internal timing, device log, diagnostic request tag or isolated timing probe.

The private revision includes `performance.json` with Mac observations per process launch, plus derived rows in `analysis.json`. The Mac samples cumulative process CPU time and resident memory. Totals depend on run length and include relaunched processes. Mac polling itself costs resources. For screen states install AXe locally and run `SC_AXE_BIN=/absolute/path/to/axe bash scripts/build-diagnostics-mac.sh` or put `axe` on PATH before building. The bundle pins the local executable digest. Rebuild if it moves or changes. Without AXe, CPU and memory collection still work. The helper retains only recognized states of the selected app, never accessibility text or screenshots. Launch timing begins with the Mac launch request, including invitation preparation when applicable. Observed timings include polling delay. Do not use them as frame times or as proof that logging adds no overhead.

For an intentional force quit, swipe the SecureCom card away in the app switcher. After the process exits, use **Participants → Reopen and recover interrupted log** on a logging simulator, or **Launch** for Standard Release. Tap **Join Audio** on the reopened phone when appropriate. The earlier log can end without a footer. Diagnostics keeps that interval partial and preserves the later launch separately. An observed exit followed by a clean record of the same call ending supersedes stale activity flags from the old process. The interrupted log cannot establish its unflushed tail.

### Reconnect behavior

On the updated phone builds, loss of the remote participant or a reconnect pauses the microphone. Once packet progress has been established, a dedicated monotonic timer requests a pause after two seconds without fresh progress. Before the first proof, the monitor allows four seconds. The actual time to stop includes scheduling and the audio engine operation. A stall alone does not establish that the peer quit. The app parks input and output, mutes the publication, and keeps transport statistics available. A return requires new packet progress and another foreground call-state check. A relaunched app requires **Join Audio**.

During an eligible audio attempt the phone also holds an authenticated, empty `POST /presence` open independently of screen updates. A per-token identifier binds the request to the current participant and call. Never log the headers. The service rotates the request after 24 seconds and allows 1.5 seconds for replacement. An unexpected socket close allows 150 ms for replacement or hangup. If the link stays down, the server wakes the other phone to refresh its call state. A reported loss requests a mic pause. The link cannot grant access, extend a lease or restart a microphone. Connection loss can have many causes, including a network change. Intermediaries may delay or hide it, so the local packet deadline remains necessary.

The v0.4 server requires the v2 audio lease protocol for approval and token issuance. After both approvals it sets a 35-second deadline for each participant. A foreground, monitored, unpaused audio session renews only its own deadline in normal state reads. Change notifications time out approximately every seven seconds. The time remaining after an exit therefore depends on the last successful check-in. Reading the idle screen, opening the app or asking for a token cannot extend the deadline. A missed deadline revokes access, initiates room cleanup and requires a new call with fresh approvals. Update both apps and the backend together. A prolonged background interval or network outage can also trigger expiry.

In v0.4, replacing a participant’s audio session starts a fresh recovery ID. The returning phone checks access again after connecting and before publishing. The surviving phone still needs two fresh packet advances on the same stream and a fresh authorization before it restarts input. When a phone is foregrounded, publishing and monitoring again, it can check in immediately through the authenticated state route. Normal checks can satisfy the same requirement. Each check-in must identify that participant’s current audio session and recovery ID. It can renew only that participant’s deadline. An old request cannot satisfy a later recovery. The server rejects a renewal at or after either deadline.

**Mic on · Confirming recovery** means the mic is published while the client waits for the two server confirmations. Recovery check-ins describe an active session and provide no independent proof of sound. The app still requires recent incoming progress for **Live**.

### Repeatable Release measurements

The [recovery verification](release-renewal-benchmark.md) covers the two-party check-in and observation timing. The [pause and CPU study](release-pause-benchmark.md) compares two groups of 40 verified calls. The [previous recovery study](release-recovery-benchmark.md) compared the first group against Tests 0020 and 0023–0025. The [earlier paired measurements](release-call-comparison.md) include Tests 0011–0014.

Use the existing John and Mark iPhone 17 Pro Max pair in portrait with microphone permissions granted. Stop any active test and the managed backend first. The command uses the same Mac session as **Start Test**. It updates existing apps in place, opens a real microphone call and saves private test revisions. It does not enroll devices. Scenario A has John call Mark and Mark hang up. Scenario B has Mark call John, then swipes Mark’s SecureCom card away, verifies process loss and the peer pause, reopens through Diagnostics, joins audio and has John hang up.

```sh
export SC_TEST_A='<John simulator UDID>'
export SC_TEST_B='<Mark simulator UDID>'
export SC_AXE_BIN='/absolute/path/to/axe'
python3 scripts/release-regression.py --variant standard --scenario both --repeat 1 --seed 42
```

**Eight-call development run.** With the same prerequisites and exports, run `python3 scripts/release-regression.py --expanded --seed 42`. For a timing baseline, add `--fresh` to restart the selected idle simulator pair first. Finish other work on those simulators before using the flag. The [expanded campaign](expanded-campaign.md) keeps one four-call release block and adds four instrumented scenarios. Use `--expanded` without `--fresh` for resume or offline review. The 40-call command and its acceptance rules remain unchanged.

**Optional windowless run.** Append `--no-windows` to skip presenting the Device Hub windows at startup and relaunch. Start with both windows closed. This option leaves existing windows alone and keeps both simulators, microphone use, AXe taps, the app-switcher swipe, screen sampling and acceptance checks active. Use the same window option on resume. Visible windows remain the default. The [four-call comparison](call-test-strategy.md#device-hub-comparison) found the same measurement coverage in both modes and more delayed screen observations without windows.

Use `--variant both` for randomized Standard Release and Release with Diagnostics trials, or `--variant instrumented` for the latter alone. Runs retain the last selected build. By default the runner stops on failure. With `--retries 2` it may retry setup up to twice after the controller returns, provided the first call action has never been attempted and the enrollment files are unchanged. A marker written before the first call tap prevents retries and resume from replacing an unresolved trial. Check the session log and operator timestamps in its private temporary directory. Use `--resume /private/tmp/sc-trials.…` with the original seed, repeat count, variant and scenario to continue a stopped batch. The runner checks for duplicate run IDs and changes of image within each configuration and validates all selected runs again on completion. The driver and collector share one screen reader per simulator process over the local private controller socket. Driver commands get recognized states and control names. The driver reserves the reader around actions and requires two fresh observations of the unchanged control before repeating a tap. This can delay the first post-action reading. A reservation expires even if the driver stops. A tap alone is not evidence of success.

In B the driver confirms the SecureCom card and selects the process for that simulator. It registers for a macOS process-exit notification before the swipe. The private driver log saves the notification time without the process ID. This timestamp includes delivery latency. Compare continues to use the Mac’s first process-absent poll for historical compatibility. It can arrive after the peer has already paused.

`bash scripts/node.sh scripts/release-results.mjs 11 12 13 14` checks the latest retained revision of each selected test, then computes the same metrics from saved samples without editing old reports. Set `SC_SHOW_METRICS=1` for individual phone rows. This plain A/B command preserves historical reader 2. Use `--v3` to apply the current checks. The runner selects reader 3 on each trial, on resume and on the final batch. This requires new instrumented B runs to show a replacement track with two packet increases, renewed approval before input restarts, publication by the returning peer and flat outgoing counts during the pause. The renewal check requires one backend confirmation per participant after token replacement and rejects a Live observation or an aligned phone callback clearly preceding the second confirmation. Reader 3 blocks unresolved clock overlap and equality and checks all recovery observations. The [expanded reader](expanded-campaign.md#reader-versions) uses the same rules. The older `SC_REQUIRE_ACCEPTANCE`, `SC_VERIFY_RECOVERY` and `SC_VERIFY_RENEWAL` flags remain available for historical comparison. A failed final check leaves the evidence intact and stops the comparison. Use distinct runs of the same code for a repeated-trial summary. Grouping is by scenario, build configuration and app image. Missing required results fail the check. Medians are reported for available values and nearest-rank p95 starts at 20 usable trials per group. Optional positive limits such as `SC_MAX_OBSERVEDLIVEMS`, `SC_MAX_CPU7MS` and `SC_MAX_REJOINMS` apply to individual Standard Release results.

**Release acceptance.** Each trial has independent `performance` and `security` results. Both must pass. Missing proof is inconclusive. Contradictory evidence such as an active engine after stop or remaining provider activity fails acceptance. The runner retains the trial output in its private `results.json` before checking the verdict. A missing or damaged revision, a failed controller check or a change during teardown also blocks the batch. Review the original attempt and start a new batch if needed. Never reuse a failed attempt as a clean trial.

* Before starting, the driver requires readable `state.json` and `setup-codes.json` files in both simulator profiles. It compares their hashes in memory after the call and again following teardown. Only a verdict enters the revision. This does not inspect the simulators’ Keychains.
* A Live observation requires the explicit Live heading. Receiving audio on its own is insufficient. Older observations keep their original classification. Compare timings across observer versions with care.
* After both screens return to idle and the four-second observation tail ends, the driver closes performance sampling. While the same simulator service and recording are still running, Diagnostics polls the local LiveKit status reader for up to 12 seconds plus service checks. It records only counts, timestamps and the recording epoch. A restarted backend or unavailable reader cannot certify cleanup.
* The reader verifies distinct authenticated approvals, hangup, final confirmed or already-absent room deletion for the same call and attempt, zero outstanding cleanup at cutoff, and zero remaining SecureCom rooms, participants and active microphone tracks. A pending response may be superseded by a proven successful retry. Both final launches must return to idle. Instrumented trials also require confirmed microphone, input and engine shutdown in each final process, with no later activation.
* Standard Release has external simulator evidence only. Neither scope confirms physical microphone cutoff, audible silence or invalidation of old cloud credentials. Older revisions can still be read for performance without the strict flags. They cannot pass current release acceptance.

The first seven seconds after the backend grant include startup. Compare also isolates the first second of that interval. CPU estimates interpolate adjacent samples in a single process and reject gaps over two seconds. Seconds 4–7 are reported separately when both phones were observed Live by second four and stayed Live at the subsequent samples. Relaunch timings are separate from initial launch. Rejoin starts at the returning phone’s token request and excludes the operator’s delay before joining. Compare like scenarios on the same host. A single pair cannot estimate consistent overhead, battery use or physical-device behavior.

### Audio progress and measurement uncertainty

SecureCom uses a [local, pinned LiveKit Swift package](../Vendor/README.md) with a read-only receiver statistics extension. During startup or recovery, the phone uses recent SDK readings first and requests fresh receiver counts as needed. Checks start 160 ms apart and back off to at most 640 ms on missing or stationary readings. The burst stops after confirming progress or 16 attempts. Startup requires an increase on the same stream. After a pause, one burst of late packets is insufficient. Recovery requires a fresh baseline and two advances on that stream, separated by 100 ms to two seconds of WebRTC sample time. An expired advance starts a new pair. Counters are evidence of packet delivery, not proof of voice or of a specific person speaking. The ordinary SDK updates remain available. A repeated timestamp, a counter reset, a single positive value or a new stream cannot by itself establish progress. The phone resets the baseline when the track or stream changes. It performs a read-only check of permission and the disabled input state while the receiver is being verified. A pending rejoin still needs current call authorization and a usable peer before the microphone can restart. The app verifies that the same remote microphone track is still present after input is enabled and before unmuting the publication.

At hangup, the app submits a local publication mute and begins disabling the audio device without waiting for a network reply. **Local mute operation** measures the SDK operation. **Engine switch** measures the device availability call. These intervals can overlap. The app still waits for the in-flight worker, disconnects and checks engine and publication status. None of these timestamps identifies the last audible sound at the other phone.

The Mac now samples process CPU independently while an accessibility check is outstanding. It starts at most one screen read per launch at once. Compare displays three distinct measurements for each initial and returning Live state.

* **Observed Live** is the elapsed time until the Mac received the first matching result. This remains comparable with older reports.
* **Live window** brackets the transition using the start of the preceding negative check and the end of the matching read. Without a preceding negative check the interval starts at the phase origin. This bound assumes the state persisted between observations.
* **Live screen read** is the duration of the final matching accessibility query. Subtracting that entire duration would assume the snapshot was taken at the very beginning of the query.

Compare labels a screen result **Delayed** if the final read took over one second or its uncertainty window exceeded 1.5 seconds. **Bounded** means the result stayed within those thresholds. **Unavailable** means there is no qualifying reading. A timeout is a missing observation. The collector backs off after failures and continues sampling process CPU. The labels measure observation quality and cannot establish audio latency.

At hangup, distinguish the update to the ended state, the enabled control for another call, confirmed audio shutdown and the Mac’s first observation of ready controls. These milestones can overlap. The first two require phone diagnostics. Compare also shows the ready window and final screen read. A query started after this call’s grant and completed after revocation can qualify across the boundary only with both ended and ready states and no active call or mic. Live still requires a query started after the relevant grant or rejoin request. Compare recalculates observations from retained samples without rewriting saved revisions.

### Which Start button should I use?

* **Start Test** opens a diagnostic session. Leave **Launch together** on to start the backend and launch the selected apps in one step. If Diagnostics already has a compatible backend running, it records from that point and labels earlier coverage partial. To capture a cold start, begin with the backend stopped and both apps closed.
* **Start Backend** runs the call services independently. Use it for enrollment, to make calls without recording, or to observe a backend already running when a test begins. You can use it before selecting either phone. The simulator profile starts both the local approval service and LiveKit. The signed profile starts the configured HTTPS approval service and uses your existing external media provider.
* **Stop Test** ends log collection and opens the report. **Stop Backend** asks for confirmation because it can interrupt a call. It shuts down only the service launched by Diagnostics. If pressed during recording, the phones continue recording and the report marks the early backend cutoff. Hang up on a phone first.
* Simulators use `http://127.0.0.1:8787`, TCP 7880 and UDP 7882, exactly as in Terminal. Only one instance can run at once. If you started it in Terminal, hang up and press Control-C there first. Diagnostics can stop only the process it starts. The previous lab profile on 18787 remains separate for disposable tests. No enrollment data is moved or merged.

### Simulator windows

Select two different iPhones in **Simulators**. Each entry shows the installed iOS runtime and a short device ID. With **Launch together** enabled, **Start Test** starts or joins the regular call backend, boots the selected simulators as needed, opens SecureCom and presents each device in a separate Device Hub window. Use **Show Both Phones** to bring the pair back. Only in existing Debug session mode, use **Logs → Join test now** if the app is already open.

For side-by-side placement and window closing, use **Allow window placement and closing…** and enable this build of SecureCom Diagnostics in macOS Accessibility. Window operations require two distinct simulator names. **Stop Test** keeps both windows. **Stop Test and Close Both Phones** requests the same log collection and closes only the selected Device Hub windows. If macOS denies access, collection still runs. After granting access use **Close Both Phones** in the stopped test. Neither action shuts down a simulator, hangs up, or stops the backend. End calls first.

### Simulator enrollment profiles

In **New Test → Simulators**, choose **Enrollment profile**. On this Mac, **iPhone 17 Pro Max pair** selects A as John and B as Mark. **iPhone 18 pair** selects the Pro as John and Pro Max as Mark. Selecting a saved simulator individually also selects its partner. The A and B labels can be reversed without changing identities.

Both profiles share the same server, ports and LiveKit configuration. Hang up, choose **Stop Test** if recording, then **Stop Backend** before starting the other pair. A running service never changes identities mid-call. **Start Test** with **Launch together** starts the selected profile. The other pair cannot use the service until you switch back. Stop any Terminal instance before using Diagnostics.

| Profile | Terminal equivalent | Enrollment directory |
|---|---|---|
| iPhone 18 pair | `npm --prefix Backend start` | `Backend/private/approval-v2` |
| iPhone 17 Pro Max pair | `SC_SIMULATOR_PROFILE=iphone17 npm --prefix Backend start` | `Backend/private/profiles/iphone17/approval-v2` |

The local file `simulator-pairs.json` in the private configuration folder maps simulator IDs to profiles. It is an array of objects with `id`, `name`, `john` and `mark`. Use `default` for the original pair and a unique lowercase slug for each additional pair. The last two fields must be different uppercase simulator UUIDs, each used once. The helper reads this file at startup. It contains no setup codes or keys. Keep the mapping local and preserve the simulator installations and enrollment directories. Renaming a simulator preserves its ID. Erasing or recreating one does not preserve enrollment.

Other simulator models are separate installations. They can test pre-enrollment startup on the default profile. Do not copy private keys, reuse spent codes or reset the enrolled pair to switch device models.

### Two-phone procedure for an authorized operator

1. Start with the [signed-device preflight](diagnostics-hardware.md#preflight-and-identity) and a private copy of the [blank worksheet](phone-results.csv). Use **Start Backend** alone for enrollment in Diagnostics. Keep recording off for the ordinary call baseline.
2. For **Standard**, use the signed archive and independent observations. Skip the Developer invitation workflow. For **Developer**, follow [consent and scope](#consent-and-scope) and the [ordinary run procedure](#ordinary-run). Keep separate results for each build.
3. End the call on a phone. Check local stops and [independent provider cleanup](diagnostics-hardware.md#provider-and-restart-checks). If logging, stop and reconcile both phone copies separately. Follow [retention and deletion](#retention-and-deletion).

### Consent and scope

Use **Start Backend** alone to enroll. Keep capture, screen recording and profiling off throughout setup. The approval logger skips registration exchanges, including failures and retries. Launch logging requires an already restored enrollment. Finishing setup or unlocking later cannot start a log automatically.

* **Signed iPhones running Debug** display the Developer interface. Confirm both participants agreed to backend logging on the Mac before Start Test. On each phone open **Logs**, check the test ID, destination, time limit and optional timing probes, then explicitly join. This applies to both fresh launches and running apps. The invitation must match the enrolled approval address. A phone that declines can still call. Its participation in calls may still appear in the backend and peer logs.
* **Simulators** retain operator-selected automatic launch for enrolled test installations. Only use instrumented Release for controlled simulator comparisons. Standard Release has no internal event logger.
* **Separate permission** is required for each screenshot, video and profiling session. The app cannot police external tools. Keep them off unless authorized. Confirm permission again before importing a reviewed clip or a manually recovered log.

### Ordinary run

* Select a maximum of 1–240 minutes. Confirm the destination, protected files and post-stop transfer scope. The description stays local. Probes are optional. Use **Launch together** for a cold run. For other orders turn it off, click **Start Test**, then launch each participant or explicitly attach. In staged mode use **Attach Backend** for a service already running or **Start Backend and Log Events** for a cold service. Attaching to an existing Debug app requires **Logs → Check for invitations → Join test now** on that device. Never treat earlier activity as covered. A locked or absent device may require a retry or explicit assignment. An expected launch is retained even when unsuccessful.
* **Control history** in **Participants** shows up to 60 recent setup, logging and transfer events. Read oldest first or switch the order. A prepared invitation does not prove a phone joined. App event logging begins only after enrollment and the applicable consent step. A stop request, acknowledgment, receipt and verification are separate steps. Saving a report means a local revision exists, even if some logs are missing.
* In **Participants**, check the logging state, connection, epoch, actual build, capacity and collection separately. Verify service readiness independently. A lost heartbeat is inconclusive. Enrollment, calls and capture have separate lifetimes. Press **Add marker** on the phone for local timing or **Mark** to request a mark at each source. The numbers can differ. With probes enabled, startup, a Mac mark and supported recovery callbacks request three unauthenticated calibration samples. Mark near the end if a final burst is needed. A stop never waits for a probe.
* Use SecureCom normally. To observe a whole call, wait for both phones to settle and any provider cleanup to finish. **Stop Test** durably requests independent cutoffs and automatic collection. It does not hang up, silence a microphone or stop a service. Check both phones separately when stopping early. The service can stay running for the next test. Use **Stop Backend** after calls and cleanup to end it separately. No service shutdown command is exposed to the phones.
* Reports open after receipts or an initial five-second wait. Check the coverage, warnings, last observations and outstanding work before drawing conclusions. Acknowledgement times in the inventory are Mac observations of acknowledgements. Local cutoff and footer timestamps use each source clock. Post-cutoff work is unknown. Possible transfer overlap is flagged and should be excluded from clean overhead measurements.

### Recovery and privacy

The controller keeps a private run-ID directory with an atomic index and an ever-increasing test number. A per-address development certificate is paired through the Debug container. The client checks the exact leaf digest, destination host, port and [platform trust evaluation](https://developer.apple.com/documentation/Foundation/performing-manual-server-trust-authentication). The operator's Mac listens on the selected address at TCP 18444. Only one long control request is outstanding per recording. Each ticket is scoped to one launch and expires 15 minutes after the agreed limit. Retry uses capped backoff. After sealing, up to eight transfer attempts reuse the same bytes. No background delivery guarantee is assumed.

* For normal collection use **Stop Test** on the Mac. On Developer builds, tap **Stop logging** in the top bar for immediate local stop, or choose **Logs → Stop logging on this phone… → Stop and keep on this phone**. This stops only that phone’s log. The call, the other phone and backend continue. **Cancel transfer** is available while the Mac stop is being finalized or uploaded. It prevents further retries. Already transmitted data cannot be recalled. Check the Mac receipt separately. At the duration cap the phone also keeps the file locally. Manual icon launch leaves recording off. A recovery invitation only authorizes transfer. When the phone returns, open the original test, stop if needed, select **Authorize recovery** on the correct epoch, then **Logs → Check for invitations → Allow transfer of this file** on the foreground device within 15 minutes. Keep it unlocked and reachable. Check the new receipt and revision. A separate explicit start is required for another recording.
* After a crash preserve the original. Rejoin within a still-open run using a fresh launch. The old epoch remains expected. A missing newline is excluded during recovery and an absent footer leaves the tail unknown. A complete malformed row fails validation. After a service exit capture a fresh Node epoch on explicit restart. Do not assume in-memory authority or cleanup survived. Use **Authorize recovery** for a prior Node epoch once the service exit or new process is confirmed. After a collector interruption reopen the Mac app to restore listeners, persisted commands and receipts. A changed address can require reconnecting to the original interface.
* If a transfer fails, check contact, storage, source and file status. Verify the sender retained the file. A different digest for an accepted identity is a conflict. Keep both originals private. No automatic replacement is allowed. As an exception import only the matching retained epoch with **Import saved log**. Manual imports are labeled. A missing file is never evidence of a crash. A later crash or memory report can be selected through **Advanced → Add evidence**. Only the process category, association confidence and time enter the revision. Verify build UUID, source and time privately. A close time alone is insufficient.

### Retention and deletion

Use encrypted, non-synced local storage for the private Mac library, device associations and all review copies. The storage page shows reminders. Deletion always requires a decision.

| Copy | Review for deletion |
| --- | --- |
| Each phone | 7 days after verified collection |
| Original Mac inputs | 7 days after successful processing |
| Reports and imported reviews | 30 days after release |
| Recordings | 7 days after review |
| Interrupted, missing or uncollected evidence | Retain until recovery or explicit deletion |

Verify removal separately in **Logs** on each phone. The Mac checklist records operator statements only. Deleting original Mac inputs ends recovery. Confirm report versions, recordings, exports, backups and recently deleted copies independently. Retain failed trials needed for Group H and record any extension privately. Keep enrollment, credentials and test configuration separate from evidence cleanup.

### Reading a saved test

**Report → Summary** shows the test duration, call outcomes, log coverage and a selection of timestamped events. Waiting time includes human approval. Access duration starts when the backend grants access and ends when it revokes access. Neither tells you how long someone spoke. Durations require unique decisions in order on one backend clock. Unknown times stay unknown. An earlier call restored by the app is excluded from the new call count.

**Timeline** shows key events from both phones and the backend in the original evidence order. Times are source clock readings in the Mac’s time zone. Clock differences can make neighboring timestamps appear out of order. The warnings filter highlights events worth investigating, including failed actions during shutdown. A warning by itself does not establish a failed call. Turn on **Technical details** for every event, the original timing uncertainty, filters by call and operation, request links and observation tools.

**Compare** aligns the selected version and the latest available report from another test. Check that the scenario, build, network and settings match before interpreting a difference. Calls are paired in order. **Advanced → Full technical report** and **Show files** preserve access to the complete reconstruction. Older versions remain intact. **Open Offline Revision** also accepts an earlier export.

**Stop Test** generates the report locally. Nothing is sent to an AI service automatically. Use **Show files** to open the selected revision. To find a test by number in `~/Library/Application Support/SecureCom Diagnostics/`, match the number in `run.json` and open the latest non-deleted revision. Share only the reviewed revision. Keep the library and private run record on the Mac.

**Advanced** also holds optional manual tools. Importing an observations file replaces the existing observations and anchors. Include all retained entries and supply `frameMs` for each anchor. Link reviewed clips at their markers. Playback is muted initially. Only a supported continuous segment offers an estimated synchronized seek. Recheck every trim, gap or redaction. Checking files for sharing records your own review and enables a local preview. The preview sends nothing. An independently written review can be imported under **Saved files** after that check. Imported reviews stay outside the evidence, linked to their original versions. Codex chat replies are never imported automatically.

**Saved files** shows what is stored locally. No cleanup is needed for a new test. The phone checklist records optional notes only. Use **Logs** on the phone for actual phone deletion. **Manage storage** contains permanent Mac cleanup actions. Removing private inputs ends recovery and clears private descriptions, assignments and annotations. Report versions and imported files are separate. Check backups, exports, originals and recently deleted files separately. Never remove service provisioning, keys or the app to clear logs.

See [the experimental record](diagnostics-experiments.md) and [the synthetic report](diagnostic-report-example/Report.md). The next section also supports older manual files.

## One command, offline

From the Git root, point the pinned Node runtime at **copies** of the epoch files in a restricted staging folder. Use a new output path. No service, packages or credentials are needed.

```sh
bash scripts/node.sh scripts/diagnostics.mjs "$work/review" "$work"/input/*.ndjson
```

Optionally append one reviewed JSON sidecar as the last argument. Exit 0 means no detected warnings, 2 means a usable export with warnings, and 1 means validation or output failed. On failure discard any partial output. The manifest is written last. Never ignore the warnings just to get a zero exit code. Try the deliberately incomplete synthetic example with `bash scripts/node.sh scripts/diagnostics.mjs "$(mktemp -d)/example" docs/diagnostic-example/*.ndjson`. Expect exit 2. A timed out, N accepted, B applied the result, and there is no A calibration sample.

Read [reviewer.md](reviewer.md) for the event vocabulary and limits. Every export contains that guide, normalized NDJSON per epoch, a versioned manifest, a readable timeline, a summary and separate derived intervals, offsets, operator notes and ordering in analysis.json. The example contains invented identifiers and fixture build digests. Never reuse its run ID.

**Reviewing an export**

Use only the reviewed folder and any approved recordings. Follow `reviewer.md` to reconstruct each call and retry, including successful attempts. Cite event references and frame timestamps (PTS). Distinguish intent, authority, effects and observations. Report delay bounds without adding overlapping intervals. Explain gaps, contradictions and alternative explanations, then identify the most useful follow-up test.

## Exceptional manual capture for an authorized operator

1. Finish enrollment privately before logging. Obtain permission for the backend and both device logs. Use dedicated signed Debug installs and an isolated test deployment. No capture runs by default. The following manual mode has no control channel, probes or automatic transfer. Managed capture is the normal path. Use an encrypted local operator account and a non-synced folder. Do not use a shared backend or personal enrollments. Check build provenance, paired device trust, clock settings, battery and free space. Keep a private inventory of expected launch counts, software versions, target device models, network conditions and participants mapped to A/B. Never put device IDs, addresses or names in the reviewed folder.
2. In a private shell set `work`, `phoneA`, `phoneB` and `server` locally. Use a **new** directory for work and the exact controlled HTTPS base URL used in enrollment, without credentials, query, fragment or a trailing slash. Use the existing phone profile described in README. Keep TLS files, LiveKit credentials, one-time codes, private service state and the entire Backend/private tree out of collection. Before starting a new process ensure no existing service is using the test port. Run the following only during an approved device session.

```sh
umask 077
mkdir -m 700 "$work" "$work/node" "$work/input"
run=$(openssl rand -hex 16)
printf '%s\n' "$run"
SC_RUN="$run" SC_OUTPUT="$work/node" npm --prefix Backend run phones
```

3. Check for an N begin record and the cloud profile in the new file. In another private shell set the same variables and run ID. Start each app from a stopped state. Do not force quit an active call. Use these one-shot arguments for every deliberate launch, including a relaunch mid-run. Avoid saved scheme arguments. A normal icon launch has no capture. Starting from launch covers the installation check before enrollment. Each backend restart also requires explicit variables and a new epoch. A server restart loses in-memory calls and pending cleanup.

```sh
xcrun devicectl device process launch --device "$phoneA" -- com.ymangt.SecureCom --sc-run "$run" A "$server"
xcrun devicectl device process launch --device "$phoneB" -- com.ymangt.SecureCom --sc-run "$run" B "$server"
```

4. On each phone open **Logs → Allow local logging for this run**. Check for **Logging app events** and the correct A or B label on each phone. **Starting log** means the writer is starting. Lost events are counted separately. A failure, wrong label, missing begin record or missing matching requests after normal polling calls for investigation before relying on the capture. A run and request nonce are sent only to the matching configured base URL, or simulator loopback. They cannot authenticate anything. If beginning offline, mark that uncertainty and check for linked A and B receipts when normal traffic resumes. Do not issue extra authenticated requests to calibrate. A request can trigger expiry.
5. Leave recordings **off** until separately authorized. Keep setup codes, passwords, biometrics, notifications, fingerprints, Full Trace, other apps, key material and operator terminals out of recordings. Use Focus and disable previews. Verify system capture settings and consent separately. Leave recording microphones off, avoid recording voices or confidential speech and check the resulting audio tracks. Observe audibility separately using harmless test phrases. Stop recording before any sensitive screen. Recordings can be interrupted or omit system UI.
6. For each safe clip, start recording, tap **Add marker** and wait until its new number is legible. Repeat after interruptions, near important boundaries and before ending recording. Keep source, epoch and segment mapping privately. Confirm the UI response independently. Run normal calls, denials and retries as planned. During recovery keep the same run ID and label. Do not infer that an app relaunch restores audio intent. Continue until both phones and the provider have settled, including earlier cleanup retries. A retry can outlive the call.
7. Mark near the end, stop recordings, then choose **Logs → Stop logging on this phone… → Stop and keep on this phone** on both phones for this manual run. Wait for Saved or note loss/failure. Quit only the isolated test service gracefully and verify its drain status and footer. Phones can keep polling after logging stops, leaving unlinked receipts in N. Collect only this run's directory, never a whole app container. The device commands below follow the installed CLI help. Verify signed-device access before a real test.

```sh
xcrun devicectl device copy from --device "$phoneA" --domain-type appDataContainer \
  --domain-identifier com.ymangt.SecureCom --source "Library/Application Support/Diagnostics/$run" --destination "$work/A"
xcrun devicectl device copy from --device "$phoneB" --domain-type appDataContainer \
  --domain-identifier com.ymangt.SecureCom --source "Library/Application Support/Diagnostics/$run" --destination "$work/B"
cp "$work"/A/*.ndjson "$work"/B/*.ndjson "$work"/node/*.ndjson "$work/input/"
bash scripts/node.sh scripts/diagnostics.mjs "$work/review" "$work"/input/*.ndjson
```

8. While both devices are available, reconcile the manifest with the private launch inventory. Check build hashes, closure, linked requests, authenticated slots, calibration samples, unexpected changes, gaps, drop counts, truncated records, pending work and all marker numbers. Inspect **every** file before sharing. The CLI accepts up to 64 epoch files from one run, 32 MB each, under 64 MB total. A malformed complete line fails closed. A final line without a newline is dropped with a warning. Preserve damaged originals privately and re-copy if possible. The standalone CLI has no expected-launch inventory. Only the managed controller can reconcile a completely absent expected launch. A clean footer alone cannot prove completeness.
9. For optional alignment, inspect decoded **presentation** timestamps, never frame index divided by nominal FPS. For example, with ffprobe use `ffprobe -v error -select_streams v:0 -show_entries frame=best_effort_timestamp_time -of csv=p=0 clip.mov` and independently read the marker from the corresponding displayed frame. Convert seconds to ms. Use the same visibility criterion throughout, record the segment number and validate an intermediate mark when possible. Break segments at pauses, trimming, missing frames or clock discontinuities. Recheck after redaction. Supply a sidecar like this with real references from timeline.txt, then rerun the command with a **new** destination and the sidecar path after the NDJSON paths.

```json
{"frames":[{"ref":"A/bc86b67eee/38","segment":1,"ptsMs":14250},{"ref":"A/bc86b67eee/278","segment":1,"ptsMs":38036.667}],"notes":[{"ref":"A/bc86b67eee/38","code":"systemUI"}]}
```

   Notes are independent operator reports anchored near an event. Supported codes are heard, silent, micIndicatorOn, micIndicatorOff, systemUI, gap, wifi, cellular, twoMicrophones, emptyRoom, accessRejected and accessAccepted. Do not include free text or media. Inspect offsets and residuals. With a single mark there is no drift check. A small residual cannot establish absolute display latency. Keep original and reviewed recordings separate from the log export. Review audio streams, background content, metadata and every frame before authorizing any release. No external sharing is automatic.
10. Once review and any authorized handoff are complete, use **Logs → Saved on this phone → Delete phone copy…** after stopping on each phone and confirm the run prefix. This removes all local epochs of that run only. After a crash use the Debug Logs screen to delete the selected retained run after recovery. Remove only that run's operator copies, exports, recordings, temporary transcodes and recently deleted copies when no longer authorized. Check backups and sync locations. Never uninstall, reset Keychain or remove service provisioning to clear logs.

## Implementation boundaries

Swift 5 mode, approachable concurrency and default MainActor isolation are set in project.xcproj. The Debug writer receives values through an oldest-first bounded AsyncStream. Disk work, encoding, build hashing and synchronization run off MainActor. Capture never waits for disk in a call task. Net path and audio notifications describe delivery to the app, not the instant the network or device changed. The existing 40-entry trace and its fingerprint remain separate. Clearing it does not clear this evidence. App files use owner permissions, complete protection unless open and backup exclusion. Protection unless open is requested. Locked-device behavior awaits hardware verification. Restrict access to the unlocked test devices and trusted development Mac.

The Node writer uses exclusive owner-only files in an existing owner-only output directory. Each process accepts at most 30,000 observations plus the footer. A full queue drops new records, never blocks the caller. Stop before saturation and inspect sequence gaps. Pending app data can include 128 queued observations plus one write. Node has a 128 KiB high-water mark plus the crossing record and footer. Additional drops, unflushed OS data, suspension or a missing file make the absolute crash tail unknown. A writer failure can leave no record at all.

Node build is SHA-256 over server.mjs, media.mjs, start.mjs, diagnostics.mjs, evidence.mjs, managed.mjs and package-lock.json in order. Phone build hashes the running bundle's Debug dylib or executable if the dylib is absent. The Node os field records the Node runtime version. The phone os field is the OS version. Mode distinguishes simulator, phone, node and fixture. Compare with local build records. File digests cover normalized output. Neither identities nor logs are digitally attested.

The offline analyzer uses monotonic coordinates. If the phone stamps are t1,t4 and the server stamps t2,t3, the server-minus-phone offset lies between t3−t4 and t2−t1 under nonnegative path delays. Add 1 ms slack and a **provisional** 200 ppm relative drift allowance. Intersect nearby samples within ten seconds, allowing for distance. Never span Node restarts. No usable intersection means no aligned estimate. Wall jumps over 25 ms relative to monotonic deltas are flagged. Node time is a separate axis per epoch. Local sequence and unique request edges constrain a topological ordering. Wall time only breaks ties between uncalibrated streams. Clock conflicts, missing responses and ambiguous order remain visible. Do not infer actual one-way transport time or precise human reaction time.

## Manual simulator fallback

Use the README verification commands with disposable state, devices and ports. To collect paired evidence, give the launcher `SC_RUN` and `SC_OUTPUT` as above, then supply that same `SC_RUN` to `bash scripts/simulator-smoke.sh "$A" "$B"`. The two copies appear under observations in the results folder. Merge them with the Node epoch after shutdown. Keep XCTest results private. See [historical baseline verification](diagnostic-verification.md) for limitations and measurements.
