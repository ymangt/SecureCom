# SecureCom v0.4 two-iPhone verification

**Prepared for after v0.4. All hardware cases are Not Tested.** Group G prepares this procedure. Group H verifies the simulator candidate and performance separately. The [simulator record](diagnostics-experiments.md) cannot establish device behavior.

[Blank results worksheet](phone-results.csv) · [Setup](#provision-the-phone-build-and-mac) · [Test cases](#call-and-recovery-campaign) · [Provider checks](#provider-and-restart-checks) · [Vancouver](#network-progression) · [Measurements](#measurements) · [Closeout](#closeout)

## How to run a session

1. Use two dedicated test phones, disposable identities and harmless phrases with both participants' agreement. Keep sensitive conversations out of this campaign. Start with logging, probes, profiling and recording off. Obtain separate authorization for deployment, device changes and each optional collection activity.
2. Copy the blank worksheet to encrypted, non-synced storage **outside the checkout**. Use a private run alias. Record the date, source revision, exact build or digest, backend revision, provider mode, A and B models and OS versions, network, route and capture mode. A is John and B is Mark for this sheet. Record any different mapping privately.
3. Run the preflight first, then the local call cases. Use a fresh call for each variation. Duplicate the row for each direction, condition or rerun and assign a distinct trial alias. Keep failures and link retests. Confirm cleanup between calls except for the deliberate overlap case. Use the same signed variant on both phones for each trial.
4. Record each phone's display, system mic indicator and what the other person heard separately. Record backend decisions, participant removal, room deletion, remaining media and credential invalidation independently. Use short, sanitized observations or private evidence aliases. Omit real names, device IDs, addresses, credentials, tokens, keys, raw logs and recordings.

| Result | When to use it |
| --- | --- |
| Not Tested | No attempt yet, including deferred or unavailable scenarios. Record why. |
| Inconclusive | Attempted but evidence is missing, ambiguous or from the wrong build, call or process. |
| Fail | A required outcome was contradicted. Retain the observation even if another check lacks evidence. |
| Pass | All required observations for **this row** agree. A later successful retry gets its own row. |

**Stop the affected run** for unexpected capture, continued speech after confirmed stop, a wrong identity or server, an unauthorized grant or transfer, or unresolved media after an interruption. Stop speaking, end the call, verify both local stops and reconcile the isolated provider before continuing. Preserve the evidence. A missing observation stays open. An unfinished optional recording check does not prevent ordinary calls with recording off.

### First session on local Wi-Fi

Start with the signed Standard build. Complete PRE-01 and PRE-02, then ID-01 on the dedicated pair. On the first successful call use CALL-04 and MED-01. End a fresh call from the opposite phone. Continue with CALL-01, CALL-02 and REC-03 before introducing network changes. Run PRE-03 separately on a disposable build. For all timing and failure cases see the full matrix. Keep Developer trials separate.

## Provision the phone build and Mac

Use a dedicated test environment. Leave the default and `iphone17` simulator profiles in place. The addresses below are examples only.

1. Choose a stable RFC 1918 IPv4 address assigned to the Mac. Verify that the private approval hostname resolves to that address from both phones. Install a server certificate that matches the hostname and passes ordinary iOS trust checks. Keep device and server clocks synchronized.
2. Choose **one** service store. Diagnostics uses `~/Library/Application Support/SecureCom Diagnostics/phones/`. The standalone `npm --prefix Backend run phones` launcher uses `Backend/private/phones/` and port 8788. These stores have independent keys, codes and enrollments. Keep the selected store outside synced folders and backups shared with others.
3. In that store, provide `deployment.json` using the shape below, `https-key.pem`, `https-cert.pem` and `livekit.json`. Give the service account ownership, directories mode `0700` and regular files mode `0600`. Avoid links. The service checks the store and existing `approval-v2` state before startup. It creates a new enrollment store on first use.
4. Set the `url` in `livekit.json` to the exact media origin. Supply `apiKey` and `apiSecret` for an isolated test project. Keep secrets in the private store. Never copy them into Xcode settings, logs or this repository.
5. Set the two public build settings in the SecureCom target for the phone configuration, or pass them as Xcode build settings when building. Use the same values for both phones. The app displays the approval origin read-only. Missing or malformed settings block enrollment. The signed archive check also requires both origins.
6. Restrict inbound traffic at the firewall to the test phones on this private network. Allow only the approval TCP port and, when collecting logs, TCP 18444. Disable public forwarding. Verify reachability from both intended phones and denial from outside the test network before entering any code. Binding an address alone cannot enforce these rules.
7. If using Diagnostics, in **Signed iPhones → Call backend**, choose the matching Mac interface and enter the exact HTTPS origin. Use **Start Backend** alone to enroll without starting a test. If using the standalone store, use only its launcher. An address change requires stopping the service and checking the profile, DNS and firewall again. Changing an origin also requires a matching phone build and an enrollment recovery decision.

Example `deployment.json`

```json
{
  "bind": "192.168.10.5",
  "approval": "https://calls.example.test:8788",
  "media": "wss://audio.example.test"
}
```

| Phone build setting | Example |
|---|---|
| `SC_APPROVAL_ORIGIN` | `https://calls.example.test:8788` |
| `SC_MEDIA_ORIGIN` | `wss://audio.example.test` |

Use lowercase hostnames, an explicit approval port above 1023 and no trailing slash, path, credentials, query or fragment. Omit the default WSS port. The app uses platform TLS and refuses HTTP redirects on approval requests. Only simulator builds include the local networking exception.

**Recovery.** Retry a lost response or correct a mistyped code on the same installation with the original participant and server. A different selection cannot reuse that session. If the original selection was wrong, an older unfinished registration lacks a binding, or the original deployment has changed, preserve the records and have the operator verify enrollment status before provisioning a fresh test installation. Never delete an existing pair to work around a failed setup.

## Before enrollment

**Standard** is the signed Release build for everyday calls and independent observation. Run the [archive check](testing.md#release-build-checks) and compare both embedded origins with the selected deployment. **Developer** is the signed Debug build for optional, consented phone diagnostics. Mac Diagnostics calls these builds **Production** and **Developer Debug**. **Production with Diagnostics** is simulator-only. Keep a separate record for each build. Preserve existing enrollments when changing builds and confirm compatibility before installation.

- [ ] Select two dedicated iPhones. Verify signed installation, supported OS, development trust and Developer Mode where applicable, correct developer team, battery, free space, clock settings, device class, accessibility settings and role assignment privately. Keep names, identifiers and build archives outside the export.
- [ ] For Developer diagnostics, check Xcode discovery and process state on both. Exercise connected and paired wireless operation. Verify `devicectl` results for devices, installed apps, processes, appDataContainer copy to tmp, launch and in-process attach. Confirm that opening the app never consumes a phone invitation without consent. Check the Developer label and make sure logging stays off during setup and after enrollment. Check locked, disconnected, unpaired, wrong build and missing app cases. No silent app replacement.
- [ ] Select the reachable private Mac IPv4 interface in **Signed iPhones**. Permit local inbound access only on the controlled network. For authorized collection only, test TCP 18444, local network permission grant, denial, later recovery and firewall behavior. Verify the pinned HTTPS collector accepts only the paired destination. Test an expired or changed invitation and trust renewal. No global trust change should be necessary for collection. The independent approval HTTPS certificate must satisfy normal iOS trust.
- [ ] Verify that the signed build, Mac profile and isolated media project agree. Confirm that the service rejects an unavailable address, mismatched selection and unsafe permissions before enrollment. Keep setup codes, identity data, notifications, provider logs and credentials off screen and out of the evidence.
- [ ] Use **Start Backend** alone for enrollment in Diagnostics, or the previously selected standalone service. Keep the encrypted Mac library outside synced storage. Obtain separate authorization for screenshots, video and profiling. Verify that setup, retries and failures produce no registration events.

## After enrollment

Make the first local call with the selected service and recording off. Follow the next two steps only for [authorized Developer sessions](diagnostics.md#two-phone-procedure-for-an-authorized-operator).

- [ ] Rehearse a staged test with explicit permission from both participants. Confirm the destination and probes separately on each phone in **Logs**. Verify the stopped and already running launch paths. Decline once and verify that no phone log or timing probe starts.
- [ ] Test the top-bar local stop while offline and during Mac Stop Test, including with large text and VoiceOver. Verify the call continues. Check withheld, cancelled and verified states separately. Reauthorize a retained file without starting a recording. Confirm independent deletion on each device and verify an older report remains readable after removing staging.

## Call and recovery campaign

Run [preflight](#preflight-and-identity) first. Use [network progression](#network-progression) to select the next environment. The cases below are a menu for each stage. Save ID-04 for the end on a spare installation.

**Both** has separate Standard and Developer worksheet rows. **Service** needs backend and provider evidence from the corresponding phone trial. Practice failures with a disposable fixture first. A fixture pass cannot fill a hardware or provider row. Only exercise a disruption in an isolated environment with explicit permission. If unavailable, document the gap.

Start one row per attempt. Enter the trial alias and condition, including which side initiated and ended the call. Use the same alias for related cases such as CALL-04 and MED-01. For multiple calls or separate outcomes, duplicate the row. Keep the initial result and add a new row for a retest. Freeze the first four worksheet columns and filter by build. Use the observation fields for ordinary calls and the measurement fields for timed trials.

### Preflight and identity

Use [the deployment instructions](#provision-the-phone-build-and-mac) and [initial checks](#before-enrollment). For key continuity, corroborate fresh successful approvals with the original enrollment and the signed device build’s key policy. A successful Face ID prompt on its own is insufficient. Never export keys or fingerprints into the worksheet. For a disposable installation with a known storage issue, check the blocked setup path separately from ordinary locked storage. Record unavailable optional signing separately. Optional ECDSA alone must never unlock the room.

| Case | Build | Setup and action | Required observations |
| --- | --- | --- | --- |
| PRE-01 · Build and device checks | Both | Before enrollment, compare both signed builds, supported OS (27+), passcodes, Face ID, private profile, clocks and role assignments. | Both phones match the intended revision and variant. Record the archive check for Standard and signing and installation outcomes separately. |
| PRE-02 · Network and trust | Both | Compare the embedded HTTPS and WSS origins, selected interface, deployment and provider settings. Check private reachability and certificate trust from both phones. | All values agree. Both devices can reach the intended services. Confirm the network boundary independently. No public forwarding or TLS exceptions. |
| PRE-03 · Missing configuration | Both | On a disposable test build, check missing or invalid server settings before entering any code. Record this separately from the configured candidate. | Setup is blocked with guidance. A valid build shows the correct read-only server. No registration occurs on the blocked build. |
| ID-01 · Enrollment continuity | Both | With capture off, enroll A and B separately. Relaunch and approve a fresh call. | Each role persists. Check key continuity against the original enrollment privately and confirm successful hardware-backed signing and required approval on each phone. Record optional ECDSA separately. |
| ID-02 · Interrupted enrollment | Developer | On a spare enrollment, interrupt the setup response after submission. Reopen, check a different participant, then retry the original selection. | A mismatch cannot consume the pending identity. The original binding recovers without new keys or a duplicate registration. No setup exchanges enter diagnostics. |
| ID-03 · Locked identity | Both | Try approval while locked or with Face ID unavailable, then unlock and retry. Include a lockout run when available. | No approval while unavailable. Unlocking alone cannot approve. A fresh successful Face ID approval is required. |
| ID-04 · Biometric change | Developer | Last, on a separately authorized disposable device, check the effect of a changed biometric set. Preserve existing records. | Old signing access fails closed. Record the controlled recovery decision and fresh test enrollment outcome separately. Never reset a working pair for this case. |

### Local calls and microphone

Use an enrolled pair on trusted Wi-Fi. Observe both sides concurrently. Separate the individual challenge lifetime from the window after the first required approval. Both are 60 seconds. Confirm the decision with the service when testing deadlines. During speech trials use different prompts each way and have the listener identify what they heard. A packet count cannot establish audibility.

| Case | Build | Setup and action | Required observations |
| --- | --- | --- | --- |
| CALL-01 · Approval expiry | Both | Approve on A only. Wait beyond the 60-second approval window, refresh and try a fresh call. | Room stays locked and microphones stay off. The countdown identifies B. The server expires the approval. Check an expired individual challenge separately. |
| CALL-02 · Canceled approval | Both | A approves. B cancels Face ID. Repeat with an interruption, a withdrawal and reversed roles. | No grant from a canceled approval. Reconcile any already submitted request with the backend. Confirm no old approval carries into a new call. |
| CALL-03 · Late responses | Both | End during Face ID or a microphone prompt. Repeat with nearly simultaneous approval and hangup. | Late callbacks cannot start audio for an ended or replaced call. Compare the final server decision, both screens and both indicators. |
| MIC-01 · Permission recovery | Both | Check Allow Microphone Access before calling. Separately defer to the first call, deny access, restore in Settings and use the offered audio action. | Permission alone never starts idle capture. The denied phone sends no audio. Check Open Settings, Join Audio or Retry Audio and the subsequent indicator. |
| MIC-02 · Permission withdrawal | Both | Withdraw microphone permission during a call. Return to the app and restore it for the next trial. | Record interruption or process exit. Confirm capture ceases and recovery respects current permission, authorization and relaunch intent. |
| CALL-04 · Two-way speech | Both | In separate rooms, both approve. Each says a different harmless phrase. End from A, then repeat from B. | Each side hears the correct phrase. Compare publication, both indicators, Live, local stops, last audible speech in each direction, revocation and provider cleanup. |
| MIC-03 · Publication and silence | Standard | Observe startup before the first incoming packets, a quiet interval and a confirmed loss of incoming progress separately. | An active microphone stays disclosed before Live. Verify actual capture and speech separately. Silence alone cannot establish packet loss. |
| MIC-04 · Local stop | Both | Observe hangup during startup and after Live. If local stop is unconfirmed, use Retry microphone stop. | Stopping and unconfirmed states remain visible until confirmation. A new audio session waits for local cleanup. Record remote cleanup independently. |
| ROUTE-01 · Audio routes | Both | During speech change between available speaker, Bluetooth and wired routes. Repeat after an audio interruption. | Record each route separately. Verify correct output, two-way speech after authorized recovery and actual microphone release on hangup. |

### Recovery and authorization

Start with a verified, audible call unless observing a pending action. Use the [call lifecycle](call-lifecycle.md#reading-the-call-screen) as the reference. Check user-visible outcomes on Standard. Use a separate consented Developer run for internal timestamps and request counts. Mark the relevant detail inconclusive if the evidence cannot resolve it.

- **Synchronization.** Compare approval-to-state delivery and request counts with the same call sequence. Check the seven-second refresh and one-second fallback. Flag additional blocking calls, repeated approval or token requests and delayed recovery for investigation.
- **Media.** The first packet count is a baseline. Allow four seconds for initial progress and check the two-second stall rule thereafter. Peer loss can pause sooner. For automatic recovery verify two fresh advances on the same stream and a foreground access check. The mic may be on while the service confirms recovery. During a recovery epoch, verify both check-ins before Live.
- **Authorization.** Check the earlier of the two 35-second lease deadlines using the last confirmed remaining time. Use the renewal request start as the time reference. An outage can start partway through the lease. Media, presence and plain reads cannot extend the window. Distinguish shutdown requested, confirmed off and actual speech cessation. Local expiry clears automatic resume. Server expiry ends the call.

| Case | Build | Setup and action | Required observations |
| --- | --- | --- | --- |
| REC-01 · Change notifications | Developer | Compare a normal call with a controlled interruption of change notifications while state requests remain available. | Fresh state follows notifications. Verify periodic refresh, fallback polling and return to normal waits from request timing. Compare counts with a matched control. |
| REC-02 · Automatic recovery | Both | Briefly interrupt peer audio in the same foreground session while approval stays valid. Restore the stream. | Observe mic pause and automatic-resume guidance. Check fresh progress and foreground access before resume. During a recovery epoch both check-ins precede Live. |
| REC-03 · Explicit rejoin | Both | Force quit A during Live. Reopen within the authorized window, wait, then select Join Audio. Repeat in reverse. | B parks its mic. A stays off until explicit rejoin. Measure rejoin separately from operator delay. If authority expired, repeat the short case. |
| REC-04 · Local expiry | Both | Interrupt approval connectivity while media remains available. Compare a brief outage with one spanning local authorization expiry. | Stale approvals are identified. Shutdown begins at local expiry even with packets. If still authorized on refresh, only Join Audio may resume. Verify backend expiry separately. |
| REC-05 · Server expiry | Both | Leave one participant disconnected beyond the server deadline and reopen both phones. | The expired call ends. No automatic rejoin or stale grant. A new call needs both approvals. |
| REC-06 · Offline hangup | Both | Go offline on A, hang up, relaunch and reconnect. Use Retry Ending Call if offered. | Local mic stops without waiting for the service. A never automatically rejoins. Record B’s last speech, server confirmation and final cleanup. |
| REC-07 · Foreground return | Both | Lock, background or switch apps during pending approval, pending join and established audio in separate runs. Return after short and long intervals. | Check fresh foreground state, cancellation of unsubmitted intent, late responses and elapsed authorization. Record any continued audio within the valid window and both indicators. |

### Provider and restart checks

Use a dedicated provider project and an independent observation of the old room, both participants and published microphone tracks. Record pre-call inventory and a new snapshot after each cleanup. Compare with [backend cleanup](call-lifecycle.md#media-cleanup). Report confirmed, absent, failed or unknown for each operation, including retries. Preserve the first outcome even if a retry succeeds.

**Credential evidence.** Record the actual deployment type. [LiveKit documents different invalidation behavior for Cloud and self-hosted deployments](https://docs.livekit.io/frontends/reference/tokens-grants/). The phone adapter issues a 60-second initial token and requests a shared cutoff covering the removal second. Record any provider refresh separately. In the isolated project, have the authorized operator use provider-side evidence or the provider’s supported verification facility to establish the outcome for each participant’s pre-removal access. Compare the acknowledgment time, issuance or refresh window, enforcement time and expiry. Include a normal and a same-second case. Record only the outcome and timing. Never copy credentials into the worksheet, scripts or logs. If the provider cannot establish invalidation separately from natural expiry, record Inconclusive.

**Interrupted service.** Compare ordinary shutdown (up to 12 seconds to drain) with loss of process memory. Cleanup retries start at one second and back off to 30 seconds while the process survives. Reconcile the last known call and unfinished work with an independent provider snapshot before resuming. A restarted service can show zero pending work while an old room still exists. Keep the old and replacement process records separate. If anything remains, stop the trial, have the authorized operator clean up the isolated resources, verify again and record manual intervention separately. Preserve the original failure.

| Case | Build | Setup and action | Required observations |
| --- | --- | --- | --- |
| MED-01 · Normal cleanup | Service | After a normal two-party hangup, compare both local stops, backend revocation and the isolated provider inventory. | New grants cease. Record each removal, deletion and independent final counts of rooms, participants and published microphones for this trial. All counts reach zero. |
| MED-02 · Absent participant | Service | Repeat with one participant already disconnected. Observe the provider’s response for that participant. | Distinguish absent, confirmed and failed. Record deletion and final counts independently. Leave credential invalidation to MED-03. |
| MED-03 · Credential invalidation | Service | Use the credential evidence procedure above for each participant, including a same-second removal and a refreshed session where available. | Independent provider evidence confirms prior access is invalidated while otherwise valid. Expiration, disconnection or an empty room alone leaves this inconclusive. |
| MED-04 · Provider interruption | Service | In an isolated provider fixture, exercise partial removal failure and deletion failure separately. Restore provider availability. | Deletion still runs after a removal error. Record outstanding targets, separate warnings, retries, final outcomes and elapsed time. |
| MED-05 · Overlapping calls | Service | Delay cleanup for a prior call in the fixture. Start a new approved call, then allow old cleanup to finish. | Retries remain tied to the old call. Confirm the new call retains its own approvals and media until ended. Reconcile both calls. |
| MED-06 · Graceful shutdown | Service | Rehearse graceful service shutdown during pending cleanup. Repeat with provider unavailability beyond the drain period. | New work stops. Record completed cleanup or explicit incomplete shutdown with outstanding count and failure status. Verify external inventory in both cases. |
| MED-07 · Process loss | Service | Model approval process loss during a call and during pending cleanup separately. Follow the restart procedure below. | Enrollment survives, old grants do not resume and replacement evidence starts separately. Verify both local stops and independent reconciliation before another trial. |

### Diagnostics and privacy

Use the [consent and retention procedures](diagnostics.md#two-phone-procedure-for-an-authorized-operator). Test Developer capture separately from ordinary calls. Standard requires external observations. Keep log collection off during enrollment in both builds. A phone declining logging may still appear in the other participant’s or backend’s authorized events.

| Case | Build | Setup and action | Required observations |
| --- | --- | --- | --- |
| LOG-01 · Device selection | Developer | Check discovery, launch and attachment on stopped and running devices. Repeat with an unavailable, locked or mismatched device. | Verify the chosen pair and build. No silent replacement, automatic join or setup capture. Preserve missing launch coverage. |
| LOG-02 · Per-phone consent | Developer | With backend consent, decline on one phone. Then authorize each phone separately, first without and then with optional timing probes. | Declining leaves that phone’s logging and probes off while calls remain possible. Check destination, consent, probe activity and invitation expiry. |
| LOG-03 · Stop and recovery | Developer | Exercise local stop offline and during Mac Stop Test. Check cancellation, verification and retained-file recovery with fresh consent. | Call continues independently. Distinguish withheld, already sent, interrupted and verified data. Check pinned destination, changed invitation and independent phone copies. |
| LOG-04 · Evidence retention | Developer | With permission, interrupt transfer, lock the phone and relaunch. Reconcile receipts, protected storage, dropped events and report revisions. | Missing evidence remains explicit. Original evidence survives recovery. Check each copy and review date independently under the retention procedure. |
| STD-01 · Release isolation | Standard | Use the verified signed archive. Observe fresh launch, setup, a call, recovery and hangup with the collector off. | No Developer UI, trace, capture, timing probes or collection traffic. Verify build, screen and separately authorized traffic evidence independently. |

For LOG-04, use separate trials for app or Mac termination, a lost receipt, and an interrupted transfer. Check protected writes during lock and reads after unlock. Keep old and replacement process evidence separate. For an observed crash or memory termination, verify the process association before attributing the event. Preserve the original evidence and any recovered revision.

For separately approved video under PERF-02, enable Focus, hide previews, turn off recording microphones and check audio tracks. Keep setup and identity screens out of recordings. Use at least three legible markers per continuous segment. Check the intermediate presentation times against the endpoint fit, repeat after edits and use independent playback if alignment fails.

### Accessibility and measurement

Record the affected screen, size, appearance and control. Check reachability by scrolling where needed. Use the [measurement definitions](#measurements) and compare the same device and build in each matched pair.

| Case | Build | Setup and action | Required observations |
| --- | --- | --- | --- |
| UI-01 · Accessibility | Both | Use VoiceOver, largest text and increased contrast on setup, approvals, pause, rejoin, cleanup and retry. Include a short viewport and supported keyboard navigation. | No obscured action or warning. Check reading order, focus, distinct announcements without repeated packet or countdown speech, and reachable controls. |
| UI-02 · Appearance and warnings | Both | Repeat with light and dark appearance, reduced motion and transparency. Inspect verification details, stale status and simultaneous cleanup warnings. | Required and optional approval results remain distinguishable. Mic, room and participant states remain separate. In Developer also check local log stop and trace. |
| PERF-01 · Device baseline | Both | Run matched ordinary calls and short recovery trials under the measurement procedure below. | Record comparable timings, resource observations and uncertainty. Separate device, build and network results. Keep failed and incomplete trials. |
| PERF-02 · Logging overhead | Developer | With separate consent compare logging off, local only, Mac control, transfer and optional recording or profiling, one condition at a time. | Identify each arm and its measurement interval. Report overhead separately from the ordinary baseline. Preserve gaps and calibration limits. |

### Network progression

Use a fresh worksheet for each environment. Progress from local Wi-Fi to separate rooms, controlled interruptions, cellular transitions and finally Vancouver. A failed local safety check pauses progression until resolved and repeated. Keep approvals and any collector on a private route restricted to the test participants. Confirm private DNS, trusted certificates, reachability and time synchronization independently at both sites. Verify the media service separately.

If the remote or cellular path cannot reach the Mac privately, defer the remote call. Do not expose the Mac publicly or weaken trust settings. Record an intentional loss of the private route as an outage trial. Remote diagnostics are optional and require separate reachability, pairing and permission.

| Case | Build | Setup and action | Required observations |
| --- | --- | --- | --- |
| NET-01 · Local baseline | Both | On the same trusted Wi-Fi establish a local call, then repeat in separate rooms. | Check CALL-04 and MED-01 in both directions before advancing. Record local performance and confirm independent closeout. |
| NET-02 · Controlled outages | Both | On the local setup exercise the controlled interruptions in REC-01 through REC-07 as applicable. | Record actual path loss and recovery for approval and media separately. Resolve unexpected capture or stale access before progressing. |
| NET-03 · Cellular transition | Both | With a verified private route, change from Wi-Fi to cellular and back during a call. Repeat for the other phone. | Record which services stayed reachable and both authorization deadlines. Compare recovery and expiry against REC-02 through REC-06. |
| NET-04 · Vancouver | Standard | With the Vancouver participant, repeat preflight at both sites, then separate-room speech, short recovery, rejoin and hangup in both directions. | Verify private reachability, audibility, local indicators, explicit rejoin and provider closeout for each trial. Record a separate remote baseline. |

## Measurements

Use the same phone pair, OS, build, route, permissions, power conditions and call duration within a comparison. Separate cold starts from warm starts. Alternate roles and repeat matched runs. Record trial count, individual results, median and range where available. Compare with [simulator measurements](diagnostics.md#repeatable-release-measurements) for context only. Establish hardware baselines from measured calls. Group H keeps its existing acceptance rules.

| Measure | Start and finish |
| --- | --- |
| Approval to audio | From the second accepted approval to each phone’s confirmed publication. Measure app startup and Face ID separately. |
| Both Live | From the same grant to the later of the two verified Live observations. Report each phone’s time too. |
| Audible speech | For each direction, compare a harmless phrase onset with the far listener’s observation. Record intelligibility alone if timing is unreliable. |
| Shutdown | From the end tap to local stop confirmation, indicator clearance and last audible speech separately. Record remote stop and provider cleanup separately. |
| Recovery | From disruption to pause, then from path restoration to publication, both Live and audible return. For explicit rejoin record operator wait separately and time from the returning phone’s token request when observable. |
| Resources | For equal idle, setup, steady call and recovery intervals record elapsed time, request counts, CPU, memory, battery change, thermal state, network and responsiveness where available. |

Use milliseconds for elapsed times. Record evidence source, clock alignment and uncertainty. Only subtract timestamps on the same clock or with verified calibration. For resources, note CPU percentage, memory in MiB, battery percentage points, thermal state, bytes transferred and elapsed seconds. Keep missing measurements distinct from zero. Leave unavailable numbers blank and explain the gap. Keep unprofiled runs separate and use [optional profiling](#optional-targeted-profiling) only for an approved follow-up. An unexplained slowdown requires a matched rerun. Preserve the original sample even when another check fails.

## Optional targeted profiling

Form a narrow CPU question from an unexplained repeated interval. Keep Instruments off during ordinary tests. Archive that exact instrumented binary and its dSYM privately. Compare `xcrun dwarfdump --uuid` for each loaded executable, Debug dylib and matching symbols. Match the executable to the begin imageUUID and the running code to its SHA-256. Do not substitute a later rebuild. Check [Apple Processor Trace](https://developer.apple.com/documentation/xcode/analyzing-cpu-usage-with-processor-trace) availability in Instruments for the selected hardware. When supported, use a short capture bracketing the reproducible operation with markers. Compare a matched unprofiled repetition, check symbol coverage, and record trace overhead separately. Keep traces, device metadata and the run-to-trace association in private storage. Do not import a trace into a review folder.

## Closeout

For each case, reconcile both phone observations and independent service evidence. Count Pass, Fail, Inconclusive and Not Tested separately per build. Hold a remote trial if the local authorization, microphone, privacy or cleanup checks for that path are unresolved. Assign follow-up and a review date. Keep failed trials alongside retests. A successful engineering run does not certify a public release.

For diagnostic runs, while both devices are present, reconcile expected launches, first and last sequences, build identities, local closures, lost events, final receipts, pending work, calibration coverage and marker numbers. Compare the report with UI observations, independent provider counts and the actual recordings. Open the reviewed revision offline. Record each discrepancy with observed references, expected behavior, competing explanations, a falsifying test and the matched rerun. Preserve prior evidence until the operator chooses deletion. Follow the [per-copy retention schedule](diagnostics.md#retention-and-deletion). Review phone copies seven days after verified collection, Mac inputs seven days after processing, recordings seven days after review and reports 30 days after release. Preserve interrupted or uncollected evidence until recovery or explicit deletion. Keep enrollment and service configuration separate.
