# SecureCom Diagnostics

Use the Mac app to align the two phones’ events with approval-service decisions. For the current controls, check the same call ID, both approval records, peer acceptance and local shutdown on each phone. Audio stays off. A service response or screenshot alone cannot establish that both phones verified the peer.

[Set up the pair](simulator-setup.md) · [Start a test](#managed-workflow) · [Read a report](#reading-a-saved-test) · [Try a synthetic example](#one-command-offline) · [Privacy and recovery](#recovery-and-privacy) · [Delete copies](#retention-and-deletion)

**Choose the right evidence.** Follow the [v2 reader guide](reviewer.md#reading-v2) for approval and End. [Brief system input](testing.md#initial-protected-audio) and [sustained synthetic calls](testing.md#sustained-protected-audio) have their own tests and [results](release-v0.5.md). The [earlier simulator comparison](diagnostics-performance-followup.md) and Live, rejoin and performance procedures below concern v0.4.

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

Distinguish a rejected request from an accepted one whose reply was lost. Require a unique match between the request and service route before attributing a decision. Mark missing evidence as unknown. See [the collection experiments](diagnostics-experiments.md) for the buffer, clock and video criteria.

## Managed workflow

### One-time setup

1. Use an encrypted local account outside cloud sync. Install Xcode with iOS support and OpenSSL, then follow [the Mac setup](simulator-setup.md#securecom-diagnostics). Run `bash scripts/build-diagnostics-mac.sh` from the repository root and open **build/Current/SecureCom Diagnostics.app**. Quit and reopen after rebuilding. Keep the same version during recovery.
2. Enroll privately **before** starting a test. Keep both installations and their [enrollment profile](#simulator-enrollment-profiles). Select the verified LiveKit executable. The Mac helper remembers the checkout’s backend path. Rebuild if you move the checkout.
3. **Show private configuration folder** opens `~/Library/Application Support/SecureCom Diagnostics`. The library, local service state, credentials and certificates stay outside the app bundle and review folders. Keep new setup codes private. Use an isolated test deployment.
4. In **New Test**, select the environment and two different participants. Refresh devices and choose **Check build**. Confirm the expected build, free space, permissions, Mac interface and service origin. The simulator preflight checks the executable or Debug dylib before and after installation. Each logging client reports its build on first contact. Check signed phones separately using the [hardware checklist](diagnostics-hardware.md).

### Choosing a simulator build

In **New Test → App on both phones**, select a [simulator build](testing.md#release-build-checks). The default is **Production with Diagnostics**. The Mac remembers your choice until you quit. Selecting a build starts no recording. Finish calls before **Start Test**. It checks both installations, closes SecureCom and updates the apps in place when needed. **Stop Test** leaves that build installed.

| Choice | Interface and compiler | Evidence |
| --- | --- | --- |
| Production | Release (`standard`, 40001) without capture flags or launch tickets | Backend and Mac observations only |
| Production with Diagnostics | Same Release interface and optimization (`instrumented`, 40002) with the app-only `SC_CAPTURE` flag | Phone logs during a managed test, backend and Mac observations. Recording can affect timing. |

For the on-device Logs screen or trace, open **Advanced tools → Developer Debug** (`developer`, 40003). **Build and install** updates both apps and enables Mac performance sampling. **Use installed apps** skips rebuilding, installation and performance sampling. Install Debug on both simulators first. Join any already-open app from Logs. If Check build reports that Developer Debug is required, use **Build and install** first. A failed installation check creates no invitation. Select **Off** to restore your previous production choice. In Xcode, Debug still runs Developer Debug and Release builds Production.

These choices apply to the regular local simulator service. Signed phones and custom lab ports retain their existing workflows. **Optimized Developer (retired)** identifies saved runs from build 40004. You can still stop an unfinished test and review, compare or export its results. Start new tests with one of the supported builds.

**Compare** loads two verified revisions. Choose **Third test** for three sets of performance measurements. Pair the same scenarios and roles. Match the order of calls when a test contains more than one. A dash indicates unavailable evidence. A SwiftUI update describes a state change and does not prove a frame reached the screen. Production has no internal timing, device log, diagnostic request tag or isolated timing probe.

The private revision includes `performance.json` with Mac observations per process launch, plus derived rows in `analysis.json`. The Mac samples cumulative process CPU time and resident memory. Totals depend on run length and include relaunched processes. Mac polling itself costs resources. For screen states install AXe locally and run `SC_AXE_BIN=/absolute/path/to/axe bash scripts/build-diagnostics-mac.sh` or put `axe` on PATH before building. The bundle pins the local executable digest. Rebuild if it moves or changes. Without AXe, CPU and memory collection still work. The helper retains only recognized states of the selected app, never accessibility text or screenshots. Launch timing begins with the Mac launch request, including invitation preparation when applicable. Observed timings include polling delay. Do not use them as frame times or as proof that logging adds no overhead.

After a deliberate app-switcher exit, use **Participants → Reopen and recover interrupted log** on a logging simulator, or **Launch** for Production. Keep each launch separate. A later clean end can resolve an old activity flag, but the interrupted log’s unwritten tail remains unknown. The current interface has no Join Audio action.

### Reconnect behavior

**Historical v0.4 only.** A missing peer or stalled packet counter triggered a pause. The returning participant tapped **Join Audio**. The surviving phone needed fresh progress and authorization before restarting input. **Mic on · Confirming recovery** meant the client was still waiting for both service confirmations. See [the v0.4 lifecycle](call-lifecycle.md) for the exact sequence.

The [v0.5 approval service](approval-service.md#established-audio) checks presence and renewals during opt-in audio tests. The public controls leave the microphone off. A restored End request cannot restart audio.

### Repeatable Release measurements

**Historical v0.4 protocol.** Use the [matching app, service and driver](https://github.com/ymangt/SecureCom/blob/e0fc1c8118c1079ba4e2ec822efebd282a3f7234/docs/diagnostics.md#repeatable-release-measurements). For v0.5, choose a [current test](testing.md#choose-a-check).

Compare the [renewal study](release-renewal-benchmark.md), [pause and CPU study](release-pause-benchmark.md), [recovery study](release-recovery-benchmark.md) and [earlier paired measurements](release-call-comparison.md). The driver updates the enrolled pair in place, **uses the microphone** and saves private revisions. Use the dedicated iPhone 17 Pro Max pair in portrait. Confirm permission and stop existing calls, tests and the managed backend. A is a normal call, B a force quit and deliberate rejoin.

```sh
export SC_TEST_A='<John simulator UDID>'
export SC_TEST_B='<Mark simulator UDID>'
export SC_AXE_BIN='/absolute/path/to/axe'
python3 scripts/release-regression.py --variant standard --scenario both --repeat 1 --seed 42
```

See [campaign commands](call-test-strategy.md#historical-live-and-recovery-campaigns) and the [eight-call case list](expanded-campaign.md#what-runs). The optional `--fresh` baseline restarts the selected simulators. Finish work on them first. Leave Device Hub visible unless measuring the [windowless comparison](call-test-strategy.md#device-hub-comparison).

**Resume.** The driver stops on failure. `--retries 2` can retry setup twice before the first call action if enrollment is unchanged. Use `--resume /private/tmp/sc-trials.…` with the original scenario, seed, repeat count, variant and window mode. Omit `--fresh`. Never replace an attempted call with a fresh trial. The driver requires fresh screen observations before repeating a tap.

**Read results.** `bash scripts/node.sh scripts/release-results.mjs 11 12 13 14` checks the latest retained revisions of those example test numbers. Use your own numbers. Set `SC_SHOW_METRICS=1` for individual rows. This A/B command preserves reader 2. Use `--v3` for current checks or see [expanded reader versions](expanded-campaign.md#reader-versions). Reader 3 requires fresh progress, renewed approval, confirmed publication, correct event order and no outgoing progress during a pause. Unresolved clock overlap blocks acceptance.

Group distinct runs by scenario, build and image. Report medians for available values and nearest-rank p95 only with at least 20 usable trials per group. The [historical procedure](https://github.com/ymangt/SecureCom/blob/7169e29b776ff301341bcf339ca1558b6b18d52f/docs/diagnostics.md#repeatable-release-measurements) lists legacy options, process observations and per-trial limits.

**Release acceptance.** Each trial has independent `performance` and `security` results. Both must pass. Missing proof is inconclusive. Contradictory evidence such as an active engine after stop or remaining provider activity fails acceptance. The runner retains the trial output in its private `results.json` before checking the verdict. A missing or damaged revision, a failed controller check or a change during teardown also blocks the batch. Review the original attempt and start a new batch if needed. Never reuse a failed attempt as a clean trial.

* Before starting, the driver requires readable `state.json` and `setup-codes.json` files in both simulator profiles. It compares their hashes in memory after the call and again following teardown. Only a verdict enters the revision. This does not inspect the simulators’ Keychains.
* A Live observation requires the explicit Live heading. Receiving audio on its own is insufficient. Older observations keep their original classification. Compare timings across observer versions with care.
* After both screens return to idle and the four-second observation tail ends, the driver closes performance sampling. While the same simulator service and recording are still running, Diagnostics polls the local LiveKit status reader for up to 12 seconds plus service checks. It records only counts, timestamps and the recording epoch. A restarted backend or unavailable reader cannot certify cleanup.
* The reader verifies distinct authenticated approvals, hangup, final confirmed or already-absent room deletion for the same call and attempt, zero outstanding cleanup at cutoff, and zero remaining SecureCom rooms, participants and active microphone tracks. A pending response may be superseded by a proven successful retry. Both final launches must return to idle. Instrumented trials also require confirmed microphone, input and engine shutdown in each final process, with no later activation.
* Production has external simulator evidence only. Neither scope confirms physical microphone cutoff, audible silence or invalidation of old cloud credentials. Older revisions can still be read for performance without the strict flags. They cannot pass current release acceptance.

The first seven seconds after the backend grant include startup. Compare also isolates the first second of that interval. CPU estimates interpolate adjacent samples in a single process and reject gaps over two seconds. Seconds 4–7 are reported separately when both phones were observed Live by second four and stayed Live at the subsequent samples. Relaunch timings are separate from initial launch. Rejoin starts at the returning phone’s token request and excludes the operator’s delay before joining. Compare like scenarios on the same host. A single pair cannot estimate consistent overhead, battery use or physical-device behavior.

### Audio progress and measurement uncertainty

For historical Live and recovery measurements, track packet increases on the same stream. Resets, repeated timestamps and a single positive sample cannot establish progress. A changed stream needs a fresh baseline. The [v0.4 receiver](https://github.com/ymangt/SecureCom/blob/v0.4.0/docs/diagnostics.md#audio-progress-and-measurement-uncertainty) required two advances after a pause. The [protected audio checks](protected-audio.md#driving-one-call) also verify authenticated decoder progress.

At hangup, **Local mute operation** and **Engine switch** can overlap. Neither identifies the last audible sound on the other phone.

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

Choose **New Test → Simulators → Enrollment profile**. In the example profiles, **iPhone 17 Pro Max pair** assigns A to John and B to Mark. **iPhone 18 pair** assigns the Pro to John and Pro Max to Mark. Selecting a saved simulator also selects its partner. Changing the A/B labels preserves the enrolled identities.

Both profiles share the same server, ports and LiveKit configuration. Hang up, choose **Stop Test** if recording, then **Stop Backend** before starting the other pair. A running service never changes identities mid-call. **Start Test** with **Launch together** starts the selected profile. The other pair cannot use the service until you switch back. Stop any Terminal instance before using Diagnostics.

| Profile | Terminal equivalent | Enrollment directory |
|---|---|---|
| iPhone 18 pair | `npm --prefix Backend start` | `Backend/private/approval-v2` |
| iPhone 17 Pro Max pair | `SC_SIMULATOR_PROFILE=iphone17 npm --prefix Backend start` | `Backend/private/profiles/iphone17/approval-v2` |

The local file `simulator-pairs.json` in the private configuration folder maps simulator IDs to profiles. It is an array of objects with `id`, `name`, `john` and `mark`. Use `default` for the original pair and a unique lowercase slug for each additional pair. The last two fields must be different uppercase simulator UUIDs, each used once. The helper reads this file at startup. It contains no setup codes or keys. Keep the mapping local and preserve the simulator installations and enrollment directories. Renaming a simulator preserves its ID. Erasing or recreating one does not preserve enrollment.

Other simulator models are separate installations. They can test pre-enrollment startup on the default profile. Do not copy private keys, reuse spent codes or reset the enrolled pair to switch device models.

### Two-phone procedure for an authorized operator

The following signed-phone steps are a planned hardware procedure. No physical-device qualification has been completed. Follow the consent and retention rules for all environments.

1. Start with the [signed-device preflight](diagnostics-hardware.md#preflight-and-identity) and a private copy of the [blank worksheet](phone-results.csv). Use **Start Backend** alone for enrollment in Diagnostics. Keep recording off for the ordinary call baseline.
2. For **Standard**, use the signed archive and independent observations. Skip the Developer invitation workflow. For **Developer**, follow [consent and scope](#consent-and-scope) and the [ordinary run procedure](#ordinary-run). Keep separate results for each build.
3. End the call on a phone. Check local stops and [independent provider cleanup](diagnostics-hardware.md#provider-and-restart-checks). If logging, stop and reconcile both phone copies separately. Follow [retention and deletion](#retention-and-deletion).

### Consent and scope

Use **Start Backend** alone to enroll. Keep capture, screen recording and profiling off throughout setup. The approval logger skips registration exchanges, including failures and retries. Launch logging requires an already restored enrollment. Finishing setup or unlocking later cannot start a log automatically.

* **Signed iPhones running Debug** display the Developer interface. Confirm both participants agreed to backend logging on the Mac before Start Test. On each phone open **Logs**, check the test ID, destination, time limit and optional timing probes, then explicitly join. This applies to both fresh launches and running apps. The invitation must match the enrolled approval address. A phone that declines can still call. Its participation in calls may still appear in the backend and peer logs.
* **Simulators** support automatic launch for enrolled test installations. **Start Test** opts into phone logging for the managed diagnostics builds. **Start Backend** alone leaves it off. Production has no internal event logger.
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

**Show files** opens the selected revision. **Stop Test** generates it locally. Nothing goes to an AI service automatically. Find a test by its number in `run.json` under `~/Library/Application Support/SecureCom Diagnostics/`. Share only a reviewed revision. Keep the library and original run record private.

**Advanced** lets you import observations and link authorized clips. Import replaces all observations and anchors. Include all retained entries and supply `frameMs` for each anchor. Playback starts muted. Recheck gaps, cuts and redactions before relying on a synchronized seek. Checking files for sharing enables a local preview only.

**Saved files** keeps imported reviews separate from the evidence and linked to the reviewed revision. **Manage storage** controls permanent Mac deletion. Removing private inputs ends recovery and clears private descriptions, assignments and annotations. See [retention and deletion](#retention-and-deletion) before removing any copy.

See [the experimental record](diagnostics-experiments.md) and [the synthetic report](diagnostic-report-example/Report.md). The next section also supports older manual files.

## One command, offline

From the Git root, point the pinned Node runtime at **copies** of the epoch files in a restricted staging folder. Use a new output path. No service, packages or credentials are needed.

```sh
bash scripts/node.sh scripts/diagnostics.mjs "$work/review" "$work"/input/*.ndjson
```

The exit status is 0 for no detected warnings, 2 for a usable report with warnings and 1 for failure. The manifest is written last. Discard partial output after failure. To include reviewed observations, append one JSON sidecar after the log files.

### Try the synthetic example

```sh
bash scripts/node.sh scripts/diagnostics.mjs "$(mktemp -d)/example" docs/diagnostic-example/*.ndjson
```

**Expect exit 2.** Phone A recorded a timeout. The service accepted A’s approval and phone B applied the result. A has no clock calibration sample, and the records do not establish a grant. Compare the output with the [example report](diagnostic-report-example/Report.md).

Read [reviewer.md](reviewer.md) for the event vocabulary and limits. Every export contains that guide, normalized NDJSON per epoch, a versioned manifest, a readable timeline, a summary and separate derived intervals, offsets, operator notes and ordering in analysis.json. The example contains invented identifiers and fixture build digests. Never reuse its run ID.

**Reviewing an export**

Use only the reviewed folder and any approved recordings. Follow `reviewer.md` to reconstruct each call and retry, including successful attempts. Cite event references and frame timestamps (PTS). Distinguish intent, authority, effects and observations. Report delay bounds without adding overlapping intervals. Explain gaps, contradictions and alternative explanations, then identify the most useful follow-up test.

## Exceptional manual capture for an authorized operator

1. Finish enrollment privately before logging. Obtain permission for the backend and both device logs. Use dedicated signed Debug installs and an isolated test deployment. No capture runs by default. The following manual mode has no control channel, probes or automatic transfer. Managed capture is the normal path. Use an encrypted local operator account and a non-synced folder. Do not use a shared backend or personal enrollments. Check build provenance, paired device trust, clock settings, battery and free space. Keep a private inventory of expected launch counts, software versions, target device models, network conditions and participants mapped to A/B. Never put device IDs, addresses or names in the reviewed folder.
2. In a private shell set `work`, `phoneA`, `phoneB` and `server` locally. Use a **new** directory for work and the exact controlled HTTPS base URL used in enrollment, without credentials, query, fragment or a trailing slash. Use the [signed phone profile](diagnostics-hardware.md#provision-the-phone-build-and-mac). Keep TLS files, LiveKit credentials, one-time codes, private service state and the entire Backend/private tree out of collection. Before starting a new process ensure no existing service is using the test port. Run the following only during an approved device session.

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

[Backend build identity](../Backend/diagnostics.mjs) covers the sorted runtime paths and their file digests, including the collector’s private socket implementation. The service records its loaded identity. The phone hashes the running Debug dylib or the executable if no dylib is present. Compare those values with the build record. Export digests cover normalized output. Neither device identity nor logs carry independent attestation.

The offline analyzer uses monotonic coordinates. If the phone stamps are t1,t4 and the server stamps t2,t3, the server-minus-phone offset lies between t3−t4 and t2−t1 under nonnegative path delays. Add 1 ms slack and a **provisional** 200 ppm relative drift allowance. Intersect nearby samples within ten seconds, allowing for distance. Never span Node restarts. No usable intersection means no aligned estimate. Wall jumps over 25 ms relative to monotonic deltas are flagged. Node time is a separate axis per epoch. Local sequence and unique request edges constrain a topological ordering. Wall time only breaks ties between uncalibrated streams. Clock conflicts, missing responses and ambiguous order remain visible. Do not infer actual one-way transport time or precise human reaction time.

## Manual simulator fallback

Use a disposable pair that has already [enrolled and compared keys](simulator-setup.md#make-a-call). For a manual capture, give the launcher `SC_RUN` and `SC_OUTPUT` as above, then supply the same `SC_RUN` to `bash scripts/simulator-smoke.sh "$A" "$B"` with the two simulator IDs. Combine the two observation files with the service log after shutdown. Keep XCTest results private. See [historical baseline verification](diagnostic-verification.md) for measurement limits.
