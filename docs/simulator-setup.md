# Set up a two-simulator call

> **v0.5 · Approval and peer verification.** The regular controls keep audio off and never request microphone permission. The [paired test](testing.md#two-simulator-smoke-test) uses disposable simulators. Separate app tests exercise [brief system input](testing.md#initial-protected-audio) and [sustained synthetic audio](testing.md#sustained-protected-audio).

[SecureCom](../README.md) · [Diagnostics controls](diagnostics.md#managed-workflow) · [Automated tests](testing.md)

Run commands from the repository root. If you already have an enrolled pair, keep the installations and use the profile that enrolled them. Update the app in place on both simulators.

## Prerequisites

Use a Mac with Xcode 27 and two iPhone simulators running iOS 27 or later. The reviewed package was built with Xcode 27.3. [Prepare the matching private archive](approval-service.md#prepare-the-app) before building the app. Install the pinned Node.js runtime locally before starting the backend or building Diagnostics. The installer verifies the archive checksum and leaves your global installation unchanged.

[Check the local LiveKit build](livekit-server.md) before starting either launcher. The launcher starts the media service even though the regular controls make no media requests. For Terminal, set `SECURECOM_LIVEKIT_BIN` to the verified executable. Keep the services on loopback and leave TCP ports 8787 and 7880 and UDP port 7882 free.

```sh
bash scripts/install-node.sh
bash scripts/node.sh npm --prefix Backend ci --ignore-scripts
```

## Pick the enrollment profile

Each pair has its own John and Mark. A profile selects their enrollment records. Both profiles use the same backend, LiveKit and ports. Only one can run at a time.

| Profile | Example pair on the development Mac | Directory relative to the repository |
| --- | --- | --- |
| Default | John on iPhone 18 Pro, Mark on iPhone 18 Pro Max | `Backend/private/approval-v2` |
| `iphone17` | John and Mark on separate iPhone 17 Pro Max simulators | `Backend/private/profiles/iphone17/approval-v2` |

For a new checkout, start with the default profile. The model name alone does not select a profile. Diagnostics reads simulator IDs from a [local mapping file](diagnostics.md#simulator-enrollment-profiles). A new simulator of the same model is a different installation.

## Start the services

Choose one of the following launchers. Before switching launchers or profiles, hang up and wait for cleanup. In Diagnostics, stop any test and choose **Stop Backend**. In Terminal, press Control-C in the service tab.

### Terminal

Start the default pair’s services from the repository root in a dedicated Terminal tab. Leave that tab open during the call.

```sh
bash scripts/node.sh npm --prefix Backend start
```

For the example second pair, use this command in place of the default command.

```sh
SC_SIMULATOR_PROFILE=iphone17 bash scripts/node.sh npm --prefix Backend start
```

### SecureCom Diagnostics

Diagnostics uses the project-local Node runtime installed above. Make OpenSSL available and keep TCP port 18444 free for collection. Build and open the Mac controller.

```sh
bash scripts/build-diagnostics-mac.sh
open "build/Current/SecureCom Diagnostics.app"
```

Under **New Test → Simulators**, choose the enrollment profile and the verified LiveKit executable. Use **Start Backend** for initial setup without recording. The Mac app uses the checkout’s backend. Keep the checkout in place and rebuild the controller if you move it.

## Install SecureCom and make a call

The steps below build **Standard Release** (Production) once and install the same app on both simulators. If you already enrolled the pair, finish any call and close SecureCom on both simulators. Keep both installations in place.

### Install Standard Release

In Xcode, choose **Xcode → Open Developer Tool → Device Hub** and start the first iPhone simulator. In Device Hub, choose **File → New Window** and start the second. Leave the backend running. In a new Terminal tab at the repository root, find the two simulator IDs.

```sh
xcrun simctl list devices booted
```

Replace the two placeholders below with the distinct IDs in parentheses next to the iPhone names. The first build can take several minutes.

```sh
FIRST_SIMULATOR_ID='first-simulator-id'
SECOND_SIMULATOR_ID='second-simulator-id'
APP="$(bash scripts/build-simulator-variant.sh standard)" &&
xcrun simctl install "$FIRST_SIMULATOR_ID" "$APP" &&
xcrun simctl install "$SECOND_SIMULATOR_ID" "$APP" &&
xcrun simctl launch "$FIRST_SIMULATOR_ID" com.ymangt.SecureCom &&
xcrun simctl launch "$SECOND_SIMULATOR_ID" com.ymangt.SecureCom
```

After pulling changes, repeat the installation on **both** simulators. Restarting the backend leaves the installed apps unchanged. To reopen this build later, tap **SecureCom** on each Home Screen.

### Make a call

1. **First use only.** Select John on one simulator and Mark on the other. Leave the approval server at `http://127.0.0.1:8787`. The service creates `setup-codes.json` in the [selected profile directory](#pick-the-enrollment-profile) on first start. Enter each person’s private code and tap **Complete Setup**. Installations from v0.1 need to enroll once under the current approval protocol. Earlier enrollment files are kept separately.
2. Wait until both people have enrolled. Open **Verify Mark’s phone** or **Verify John’s phone**. [Compare all 16 groups](pairing.md#before-approval) independently. Tap **All groups match** on each phone only after confirming the complete comparison. Stop if any group differs.
3. Tap **Start call with Mark** on John’s phone. Approve on either phone within two minutes. An unanswered invitation expires automatically and either person can start a new call. After the first approval the other person has up to 60 seconds to approve. The room should remain locked while a signature is missing.
4. Approve on the other phone. Check **Both approved** and then **Peer acceptance verified** on each phone. The microphone should remain off throughout. **Securing call** means verification is still in progress.
5. Tap **End Call** on either phone. Both should return to **Locked** and **Approvals revoked**. With no End tap, approval expires after at most 35 seconds from the second approval. See [the service guide](approval-service.md) for interrupted calls.

## Record a call

[Choose the build](diagnostics.md#choosing-a-simulator-build) for both simulators. **Production with Diagnostics** is selected when you open the Mac app. It adds phone logs during the test. **Production** collects only backend events and Mac observations. **Advanced tools → Developer Debug** offers the on-device Logs screen or lets you use Debug apps already installed from Xcode.

Stop the Terminal services before switching to Diagnostics. Select the enrolled pair and use **Check build**. With **Launch together** on, click **Start Test**. If you chose **Use installed apps** for an already-open Debug app, join the invitation from Logs. Check **Participants** for both phones and the backend before placing the call. End the call and wait for revocation and local shutdown before **Stop Test**. Follow the [v2 reader guide](reviewer.md#reading-v2) for this phase.

## Keep setup codes and enrollments private

The operator controls `setup-codes.json`. The service creates it with owner-only permissions. Keep it out of source control, logs and screenshots. Share each code only with its intended tester. Enrollment replaces the code hash in `state.json` with public keys and a session hash. The original code file remains on disk, but the spent code cannot enroll another installation. Retain it privately until enrollment and any retries are confirmed, then retire it under the test environment’s retention policy. Preserve `state.json` and both simulator installations.

The [signed phone workflow](diagnostics-hardware.md) uses separate records. The Terminal phone service uses `Backend/private/phones/approval-v2`. The managed phone service uses `~/Library/Application Support/SecureCom Diagnostics/phones/approval-v2`.

### Recover a registration

If secure storage is unavailable, unlock the device and return to SecureCom or tap **Retry**. Setup stays hidden while the app cannot verify the installation. If the registration response was lost, retry with the original participant, server and setup code on the same installation. The app reuses its key and session. If the saved binding is damaged, the installation identifier is missing, or a biometric change invalidated the required key, preserve the existing records and ask the test operator to restore the original test environment or provision a fresh disposable enrollment. The app does not reset keys automatically.
