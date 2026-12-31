# Reporting a security issue

[Report a vulnerability privately on GitHub](https://github.com/ymangt/SecureCom/security/advisories/new). Sign in and choose **Security → Report a vulnerability** on the [SecureCom repository](https://github.com/ymangt/SecureCom/security) if you prefer to start there. Keep vulnerability details out of public issues, pull requests and discussions.

If the private form is unavailable, [open an issue](https://github.com/ymangt/SecureCom/issues/new) asking the maintainer for a private contact method. Leave out the affected component, reproduction steps and evidence until you have a private channel.

## What to include

- The version, branch or commit and the affected component, such as the iOS client, approval service, media package or Mac Diagnostics.
- The OS, build configuration and whether the behavior occurred on a simulator or a physical device.
- What you expected, what happened, the potential impact and the smallest steps that reproduce it with disposable test data.

Keep setup codes, comparison values, session and room tokens, keys, enrollment stores, recordings, raw diagnostic exports and private build archives out of the report. Replace names, device identifiers and addresses with invented examples. If a real credential was exposed, revoke or rotate it through its issuer.

## Scope

SecureCom is an experimental two-person calling project. Please identify whether your report concerns the [v0.4.0 simulator release](docs/release-v0.4.md) or [v0.5 development](docs/release-v0.5.md). Include the original revision for older findings. There is no published maintenance window or guaranteed response time.

In v0.4.0, LiveKit can access audio. In v0.5, ordinary controls stop at peer verification with audio off. The protected audio results cover opt-in simulator tests. Physical-device behavior, deployment on real networks and an independent professional security audit remain outstanding. Avoid using the prototype for sensitive conversations.
