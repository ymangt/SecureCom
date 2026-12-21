# Local media server for v0.4

[Simulator setup](simulator-setup.md) · [Candidate results](release-v0.4.md)

Use a trusted Mac and keep the simulator services on loopback. SecureCom starts a separate LiveKit server. The Swift client and the Node server SDK do not supply that executable.

## Check an existing build

The reviewed macOS arm64 binary reports **LiveKit 1.14.1**. Its WebRTC dependency differs from the [upstream 1.14.1 module file](https://github.com/livekit/livekit/blob/v1.14.1/go.mod). A version string or package manager installation alone cannot identify the reviewed build.

From the repository root, check the file you intend to use. If it lives elsewhere, replace the first line with its absolute path.

```sh
server="$PWD/Backend/private/bin/livekit-server"
shasum -a 256 "$server"
codesign --verify --strict "$server"
```

Expected SHA-256 on the review Mac is `ab94922d3e452d7fec79e44ebfa9d84d77e3fdcf1b4326d57e4b15eccca4f94c`. A local signature checks integrity. Verify provenance separately. If the file is missing, build it below. If the digest differs, stop and review the source, toolchain and embedded modules before use.

For Terminal, run `export SECURECOM_LIVEKIT_BIN="$server"` in the same tab as the [startup commands](simulator-setup.md#terminal). In Diagnostics, select that same executable. The [Terminal launcher](../Backend/start.mjs) checks the override first, then the private project binary, then the system path.

## Build in a separate directory

The candidate used Go 1.27.5 on Apple silicon with Xcode command line tools. Native CPU statistics require CGO. Run this in a new Terminal tab. It leaves the project and existing server untouched. The final line prints the absolute path for the checks above.

```sh
(
  set -eu
  umask 077
  export GOENV=off GOWORK=off GOTOOLCHAIN=local
  export GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org
  test "$(go env GOVERSION)" = go1.27.5
  test "$(go env GOOS)/$(go env GOARCH)" = darwin/arm64
  work="$(mktemp -d)"
  cd "$work"
  export GOMODCACHE="$PWD/modules"
  go mod download -json github.com/livekit/livekit-server@v1.14.1 > upstream.json
  cp -R "$GOMODCACHE/github.com/livekit/livekit-server@v1.14.1" server
  cd server
  chmod u+w . go.mod go.sum
  go mod edit -replace=github.com/pion/webrtc/v4=github.com/livekit/webrtc-pion/v4@v4.2.29-warp.1
  go mod download github.com/pion/webrtc/v4
  CGO_ENABLED=1 go build -mod=readonly -trimpath -buildvcs=false -o ../livekit-server ./cmd/server
  go mod verify
  go version -m ../livekit-server
  shasum -a 256 ../livekit-server
  printf '%s\n' "$work/livekit-server"
)
```

Keep a verified copy outside source control. Temporary directories can disappear after a restart.

## What to compare

| Component | Reviewed source or embedded version |
| --- | --- |
| [LiveKit server](https://github.com/livekit/livekit/commit/8a74bad9688b94282ffb8f511a1f6645738886d1) | `v1.14.1` at `8a74bad9688b94282ffb8f511a1f6645738886d1` |
| [DTLS peer authentication](https://github.com/pion/dtls/security/advisories/GHSA-7c2r-jhm9-43vf) | `github.com/pion/dtls/v4 v4.0.2` and `github.com/pion/dtls/v3 v3.1.16` |
| [WebRTC memory disclosure](https://github.com/pion/webrtc/security/advisories/GHSA-9pr8-85xc-qhv7) | The replacement line for `github.com/pion/webrtc/v4` must point to [LiveKit’s fork](https://github.com/livekit/webrtc-pion/commit/d3316bc6758e4b7d00d722302849ff689adbcd8a) at `v4.2.29-warp.1`. |
| ICE | `github.com/livekit/ice/v4 v4.4.8-warp.5` |

The earlier **1.13.11** binary was affected by [both advisories](https://github.com/livekit/livekit/issues/5303). Keep it out of use. The candidate review covered the two fixes in this local build. A networked deployment needs its own dependency review and validation.
