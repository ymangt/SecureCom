# Set up a two-simulator call

[SecureCom](../README.md) · [Diagnostics controls](diagnostics.md#managed-workflow) · [Automated tests](testing.md)

Run commands from the repository root. If you already have an enrolled pair, keep the installations and use the profile that enrolled them. Update the app in place on both simulators.

## Prerequisites

Use a Mac with Xcode 27.2 or later and two iPhone simulators running iOS 27.0 or later. The latest checks used Xcode 27.3 and Node.js 25.9.0. Run `node --version` in the Terminal tab that will start the backend. The backend requires Node.js 24.6.0 or later.

For Terminal, install LiveKit with `brew install livekit` or set `SECURECOM_LIVEKIT_BIN` to the server executable. The [local launcher](../Backend/start.mjs) uses that override first, then `Backend/private/bin/livekit-server` if present, then `livekit-server` on your path. Keep TCP ports 8787 and 7880 and UDP port 7882 free.

```sh
node --version
npm --prefix Backend ci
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
npm --prefix Backend start
```

For the example second pair, use this command in place of the default command.

```sh
SC_SIMULATOR_PROFILE=iphone17 npm --prefix Backend start
```

### SecureCom Diagnostics

Install Node in `/opt/homebrew/bin` or `/usr/local/bin` and make OpenSSL available. Keep TCP port 18444 free for collection. Build and open the Mac controller.

```sh
bash scripts/build-diagnostics-mac.sh
open "build/Current/SecureCom Diagnostics.app"
```

Under **New Test → Simulators**, choose the enrollment profile. Use **Start Backend** for initial setup without recording. If LiveKit is outside the usual search paths, choose its executable in Diagnostics. The Mac app uses the checkout’s backend. Keep the checkout in place and rebuild the controller if you move it.

## Install SecureCom and make a call

1. Open `SecureCom.xcodeproj` in Xcode. Run the **SecureCom** scheme in Debug on the first iPhone simulator. Open **Xcode → Open Developer Tool → Device Hub**, then open a second window using **File → New Window** in Device Hub. Select the second simulator in that window.
2. Install and launch SecureCom on the second simulator. If Xcode asks to replace the first instance, cancel and use the steps below. Keep both SecureCom windows open.
3. On first use, register John on one simulator and Mark on the other. Leave the approval server at `http://127.0.0.1:8787`. Enter each person’s code from `setup-codes.json` in the selected profile directory. The service creates it on first start. Existing enrollments skip this step. Installations from v0.1 need to enroll once under the current approval protocol. Earlier enrollment files are kept separately.
4. On both devices, choose **Enable Microphone** now or grant permission during the first approved call. Start a call and approve on each phone. Check for **Live** on both, then hang up and confirm that both show revoked approvals and a locked room. [Read the call screen and Debug trace](call-lifecycle.md#reading-the-call-screen).

After pulling changes, rebuild and install the app on **both** simulators. Restarting the backend leaves the installed apps unchanged. Open **SecureCom** on each Home Screen for manual testing. If you see **SecureComSmokeTests-Runner**, Xcode installed a helper for the [automated smoke test](testing.md#two-simulator-smoke-test). Start that test from Terminal.

### Install on the second simulator without replacing the first run

From the repository root, use `xcrun simctl list devices booted` to find both simulator IDs. Substitute them below.

```sh
FIRST_SIMULATOR_ID='first-simulator-id'
SECOND_SIMULATOR_ID='second-simulator-id'
xcodebuild -project SecureCom.xcodeproj -scheme SecureCom -configuration Debug \
  -destination "id=$FIRST_SIMULATOR_ID" -derivedDataPath /tmp/SecureComBuild build
xcrun simctl install "$SECOND_SIMULATOR_ID" \
  /tmp/SecureComBuild/Build/Products/Debug-iphonesimulator/SecureCom.app
xcrun simctl launch "$SECOND_SIMULATOR_ID" com.ymangt.SecureCom
```

## Record a call

If you started services in Terminal, stop them before switching to Diagnostics. Select the enrolled pair and use **Check build**. With **Launch together** on, click **Start Test**. Join the invitation on any already-open app. Check **Participants** for both phones and the backend before placing the call. Hang up and wait for cleanup before **Stop Test**. See the [operator guide](diagnostics.md#ordinary-run) for window controls, partial coverage and recovery.

## Keep setup codes and enrollments private

The operator controls `setup-codes.json`. The service creates it with owner-only permissions. Keep it out of source control, logs and screenshots. Share each code only with its intended tester. Enrollment replaces the code hash in `state.json` with public keys and a session hash. The original code file remains on disk, but the spent code cannot enroll another installation. Retain it privately until enrollment and any retries are confirmed, then retire it under the test environment’s retention policy. Preserve `state.json` and both simulator installations.

The [signed phone workflow](diagnostics-hardware.md) uses separate records. The Terminal phone service uses `Backend/private/phones/approval-v2`. The managed phone service uses `~/Library/Application Support/SecureCom Diagnostics/phones/approval-v2`.

### Recover a registration

If secure storage is unavailable, unlock the device and return to SecureCom or tap **Retry**. Setup stays hidden while the app cannot verify the installation. If the registration response was lost, retry with the original participant, server and setup code on the same installation. The app reuses its key and session. If the saved binding is damaged, the installation identifier is missing, or a biometric change invalidated the required key, preserve the existing records and ask the test operator to restore the original test environment or provision a fresh disposable enrollment. The app does not reset keys automatically.
