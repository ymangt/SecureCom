# Reconstructing a SecureCom test

See the [simulator comparison for Tests 0004–0009](diagnostics-performance-followup.md) for measured latency, request counts and limitations.

| Question | Minimum observations | Independent check | Limit |
|---|---|---|---|
| Was the installation usable? | Eligibility, storage, submitted slot, bind/retry and save | Reopen and challenge | Key continuity needs hardware |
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

1. Use a local encrypted, non-synced operator account. Install Xcode and its iOS components, Node 24.6 or newer in /opt/homebrew/bin or /usr/local/bin and OpenSSL. Run `npm ci --prefix Backend` if dependencies are absent, then `bash scripts/build-diagnostics-mac.sh` in the Git root. Open **build/Current/SecureCom Diagnostics.app**. Bookmark this path. Each successful rebuild updates it in place. Quit and reopen the app after rebuilding to load the new version. The local ad-hoc signature is for development. The bundle contains the native viewer, local helpers and installed Node dependencies. It excludes service state, certificates, credentials, recordings and the media server. The helper starts automatically. Keep this app version in place through recovery.
2. Install compatible Debug apps. For simulators, select your existing enrolled pair and grant microphone permissions when needed. If the installed SecureCom predates managed diagnostics, install the current Debug build over it with the same bundle ID. Do not uninstall or erase the simulator. The local Mac build remembers the project Backend directory so it can run the same `node start.mjs` as `npm --prefix Backend start`. Rebuild Diagnostics if you move the checkout. Choose a local livekit-server executable if it is outside the standard install paths. The controller never resets a device, silently replaces a running app or edits an existing enrollment.
3. **Show private configuration folder** opens `~/Library/Application Support/SecureCom Diagnostics`. This is the diagnostics library. The default simulator enrollment stays in `Backend/private/approval-v2`. Named profiles have separate directories as described below. Existing simulators enrolled there need no new codes. Only for a fresh installation, provision privately with `setup-codes.json` outside any recording or report. For an authorized signed profile use the [hardware checklist](diagnostics-hardware.md) and separate `phones` subtree. Keep all private state outside the review folders. Never reuse a production deployment. Readiness and pairing before enrollment do not require a call session.
4. In New Test select the environment and two different participants. Refresh devices and use **Check build**. Simulator preflight checks the installed Debug dylib. For a signed installation, verify the intended Debug build privately. Paired discovery checks the bundle and process state. The client reports the actual hash on first contact. Confirm free storage and permissions on both devices, check the selected Mac interface, approval origin and backend build. The first authenticated connection tests reachability and certificate trust. An unassigned device remains expected.

### Which Start button should I use?

* **Start Test** opens a diagnostic session. Leave **Launch together** on to start the backend and launch the selected apps in one step. If Diagnostics already has a compatible backend running, it records from that point and labels earlier coverage partial. To capture a cold start, begin with the backend stopped and both apps closed.
* **Start Backend** runs the call services independently. Use it for enrollment, to make calls without recording, or to observe a backend already running when a test begins. You can use it before selecting either phone. The simulator profile starts both the local approval service and LiveKit. The signed profile starts the configured HTTPS approval service and uses your existing external media provider.
* **Stop Test** ends log collection and opens the report. **Stop Backend** asks for confirmation because it can interrupt a call. It shuts down only the service launched by Diagnostics. If pressed during recording, the phones continue recording and the report marks the early backend cutoff. Hang up on a phone first.
* Simulators use `http://127.0.0.1:8787`, TCP 7880 and UDP 7882, exactly as in Terminal. Only one instance can run at once. If you started it in Terminal, hang up and press Control-C there first. Diagnostics can stop only the process it starts. The previous lab profile on 18787 remains separate for disposable tests. No enrollment data is moved or merged.

### Simulator windows

Select two different iPhones in **Simulators**. Each entry shows the installed iOS runtime and a short device ID. With **Launch together** enabled, **Start Test** starts or joins the regular call backend, boots the selected simulators as needed, opens SecureCom and presents each device in a separate Device Hub window. Use **Show Both Phones** to bring the pair back. If SecureCom was already open, accept the invitation under **Logs → Join test now** on that simulator. Existing apps are never force-quit.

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

### Ordinary run

* Select a maximum of 1–240 minutes. Confirm the destination, protected files and post-stop transfer scope. The description stays local. Probes are optional. Use **Launch together** for a cold run. For other orders turn it off, click **Start Test**, then launch each participant or explicitly attach. In staged mode use **Attach Backend** for a service already running or **Start Backend and Log Events** for a cold service. An existing app requires **Logs → Check for invitations → Join test now** on that device. Never treat earlier activity as covered. A locked or absent device may require a retry or explicit assignment. An expected launch is retained even when unsuccessful.
* **Control history** in **Participants** shows up to 60 recent setup, logging and transfer events. Read oldest first or switch the order. A prepared invitation does not prove a phone joined. App event logging can begin during setup, before enrollment or any call. A stop request, acknowledgment, receipt and verification are separate steps. Saving a report means a local revision exists, even if some logs are missing.
* In **Participants**, check the logging state, connection, epoch, actual build, capacity and collection separately. Verify service readiness independently. A lost heartbeat is inconclusive. Enrollment, calls and capture have separate lifetimes. Press **Add marker** on the phone for local timing or **Mark** to request a mark at each source. The numbers can differ. With probes enabled, startup, a Mac mark and supported recovery callbacks request three unauthenticated calibration samples. Mark near the end if a final burst is needed. A stop never waits for a probe.
* Use SecureCom normally. To observe a whole call, wait for both phones to settle and any provider cleanup to finish. **Stop Test** durably requests independent cutoffs and automatic collection. It does not hang up, silence a microphone or stop a service. Check both phones separately when stopping early. The service can stay running for the next test. Use **Stop Backend** after calls and cleanup to end it separately. No service shutdown command is exposed to the phones.
* Reports open after receipts or an initial five-second wait. Check the coverage, warnings, last observations and outstanding work before drawing conclusions. Acknowledgement times in the inventory are Mac observations of acknowledgements. Local cutoff and footer timestamps use each source clock. Post-cutoff work is unknown. Possible transfer overlap is flagged and should be excluded from clean overhead measurements.

### Recovery and privacy

The controller keeps a private run-ID directory with an atomic index and an ever-increasing test number. A per-address development certificate is paired through the Debug container. The client checks the exact leaf digest, destination host, port and [platform trust evaluation](https://developer.apple.com/documentation/Foundation/performing-manual-server-trust-authentication). The operator's Mac listens on the selected address at TCP 18444. Only one long control request is outstanding per recording. Each ticket is scoped to one launch and expires 15 minutes after the agreed limit. Retry uses capped backoff. After sealing, up to eight transfer attempts reuse the same bytes. No background delivery guarantee is assumed.

* For normal collection use **Stop Test** on the Mac. To keep a log private on one phone choose **Logs → Stop logging on this phone… → Stop and keep on this phone**. This stops only that phone’s log and cancels automatic transfer for it. At the duration cap the phone also keeps the file locally. Manual icon launch leaves recording off. A recovery invitation only authorizes transfer. When the phone returns, open the original test, stop if needed, select **Authorize recovery** on the correct epoch, then **Logs → Check for invitations → Allow transfer of this file** on the foreground device within 15 minutes. Keep it unlocked and reachable. Check the new receipt and revision. A separate explicit start is required for another recording.
* After a crash preserve the original. Rejoin within a still-open run using a fresh launch. The old epoch remains expected. A missing newline is excluded during recovery and an absent footer leaves the tail unknown. A complete malformed row fails validation. After a service exit capture a fresh Node epoch on explicit restart. Do not assume in-memory authority or cleanup survived. Use **Authorize recovery** for a prior Node epoch once the service exit or new process is confirmed. After a collector interruption reopen the Mac app to restore listeners, persisted commands and receipts. A changed address can require reconnecting to the original interface.
* If a transfer fails, check contact, storage, source and file status. Verify the sender retained the file. A different digest for an accepted identity is a conflict. Keep both originals private. No automatic replacement is allowed. As an exception import only the matching retained epoch with **Import saved log**. Manual imports are labeled. A missing file is never evidence of a crash. A later crash or memory report can be selected through **Advanced → Add evidence**. Only the process category, association confidence and time enter the revision. Verify build UUID, source and time privately. A close time alone is insufficient.
### Reading a saved test

**Report → Summary** shows the test duration, call outcomes, log coverage and a selection of timestamped events. Waiting time includes human approval. Access duration starts when the backend grants access and ends when it revokes access. Neither tells you how long someone spoke. Durations require unique decisions in order on one backend clock. Unknown times stay unknown. An earlier call restored by the app is excluded from the new call count.

**Timeline** shows key events from both phones and the backend in the original evidence order. Times are source clock readings in the Mac’s time zone. Clock differences can make neighboring timestamps appear out of order. The warnings filter highlights events worth investigating, including failed actions during shutdown. A warning by itself does not establish a failed call. Turn on **Technical details** for every event, the original timing uncertainty, filters by call and operation, request links and observation tools.

**Compare** aligns the selected version and the latest available report from another test. Check that the scenario, build, network and settings match before interpreting a difference. Calls are paired in order. **Advanced → Full technical report** and **Show files** preserve access to the complete reconstruction. Older versions remain intact. **Open Offline Revision** also accepts an earlier export.

**Stop Test** generates the report locally. There is no automatic AI submission. A new Codex chat in this workspace can look up a test by number on this Mac. The default library is `~/Library/Application Support/SecureCom Diagnostics/`. Match the number in the run’s `run.json` to find its latest non-deleted revision and use that revision’s folder. Avoid sharing the whole library or the private run record. **Show files** opens the selected revision directly.

**Advanced** also holds optional manual tools. Importing an observations file replaces the existing observations and anchors. Include all retained entries and supply `frameMs` for each anchor. Link reviewed clips at their markers. Playback is muted initially. Only a supported continuous segment offers an estimated synchronized seek. Recheck every trim, gap or redaction. Checking files for sharing records your own review and enables a local preview. The preview sends nothing. An independently written review can be imported under **Saved files** after that check. Imported reviews stay outside the evidence, linked to their original versions. Codex chat replies are never imported automatically.

**Saved files** shows what is stored locally. No cleanup is needed for a new test. The phone checklist records optional notes only. Use **Logs** on the phone for actual phone deletion. **Manage storage** contains permanent Mac cleanup actions. Removing private inputs ends recovery and clears private descriptions, assignments and annotations. Report versions and imported files are separate. Check backups, exports, originals and recently deleted files separately. Never remove service provisioning, keys or the app to clear logs.

See [the experimental record](diagnostics-experiments.md) and [the synthetic report](diagnostic-report-example/Report.md). The next section also supports older manual files.

## One command, offline

From the Git root, point Node 25.9 at **copies** of the epoch files in a restricted staging folder. Use a new output path. No service, packages or credentials are needed.

```sh
node scripts/diagnostics.mjs "$work/review" "$work"/input/*.ndjson
```

Optionally append one reviewed JSON sidecar as the last argument. Exit 0 means no detected warnings, 2 means a usable export with warnings, and 1 means validation or output failed. On failure discard any partial output. The manifest is written last. Never ignore the warnings just to get a zero exit code. Try the deliberately incomplete synthetic example with `node scripts/diagnostics.mjs "$(mktemp -d)/example" docs/diagnostic-example/*.ndjson`. Expect exit 2. A timed out, N accepted, B applied the result, and there is no A calibration sample.

Read [reviewer.md](reviewer.md) for the event vocabulary and limits. Every export contains that guide, normalized NDJSON per epoch, a versioned manifest, a readable timeline, a summary and separate derived intervals, offsets, operator notes and ordering in analysis.json. The example contains invented identifiers and fixture build digests. Never reuse its run ID.

**Prompt for a new Codex conversation**

> Use only the reviewed folder and optional reviewed recordings. Start with reviewer.md. Reconstruct every call and retry, including successful paths. Cite event references and frame PTS. Separate intent, authority, effects and observation. Bound delays without adding overlapping intervals. Explain contradictions, gaps, alternative explanations and the most useful follow-up test.

## Exceptional manual capture for an authorized operator

1. Use dedicated signed Debug installs and an isolated test deployment. No capture runs by default. The following manual mode has no control channel, probes or automatic transfer. Managed capture is the normal path. Use an encrypted local operator account and a non-synced folder. Do not use a shared backend or personal enrollments. Check build provenance, paired device trust, clock settings, battery and free space. Keep a private inventory of expected launch counts, software versions, target device models, network conditions and participants mapped to A/B. Never put device IDs, addresses or names in the reviewed folder.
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

4. Check for **Logging app events** and the correct A or B label on each phone. **Starting log** means the writer is starting. Lost events are counted separately. A failure, wrong label, missing begin record or missing matching requests after normal polling calls for investigation before relying on the capture. A run and request nonce are sent only to the matching configured base URL, or simulator loopback. They cannot authenticate anything. If beginning offline, mark that uncertainty and check for linked A and B receipts when normal traffic resumes. Do not issue extra authenticated requests to calibrate. A request can trigger expiry.
5. Provision privately with recordings **off**. Keep setup codes, passwords, biometrics, notifications, fingerprints, Full Trace, other apps, key material and operator terminals out of recordings. Use Focus and disable previews. Verify system capture settings and consent separately. Leave recording microphones off, avoid recording voices or confidential speech and check the resulting audio tracks. Observe audibility separately using harmless test phrases. Stop recording before any sensitive screen. Recordings can be interrupted or omit system UI.
6. For each safe clip, start recording, tap **Add marker** and wait until its new number is legible. Repeat after interruptions, near important boundaries and before ending recording. Keep source, epoch and segment mapping privately. Confirm the UI response independently. Run normal calls, denials and retries as planned. During recovery keep the same run ID and label. Do not infer that an app relaunch restores audio intent. Continue until both phones and the provider have settled, including earlier cleanup retries. A retry can outlive the call.
7. Mark near the end, stop recordings, then choose **Logs → Stop logging on this phone… → Stop and keep on this phone** on both phones for this manual run. Wait for Saved or note loss/failure. Quit only the isolated test service gracefully and verify its drain status and footer. Phones can keep polling after logging stops, leaving unlinked receipts in N. Collect only this run's directory, never a whole app container. The device commands below follow the installed CLI help. Verify signed-device access before a real test.

```sh
xcrun devicectl device copy from --device "$phoneA" --domain-type appDataContainer \
  --domain-identifier com.ymangt.SecureCom --source "Library/Application Support/Diagnostics/$run" --destination "$work/A"
xcrun devicectl device copy from --device "$phoneB" --domain-type appDataContainer \
  --domain-identifier com.ymangt.SecureCom --source "Library/Application Support/Diagnostics/$run" --destination "$work/B"
cp "$work"/A/*.ndjson "$work"/B/*.ndjson "$work"/node/*.ndjson "$work/input/"
node scripts/diagnostics.mjs "$work/review" "$work"/input/*.ndjson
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
