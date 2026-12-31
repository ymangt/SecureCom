#!/bin/bash
# Optional private SFU observer. The installed server stays untouched.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
root="$PWD/build/Phase1B"
w="$root/mandatory"
patcher="$PWD/ProtectedMediaHarness/Mandatory/relay.py"
if [[ ${1:-} == --integrated && $# == 2 && $2 == /* ]]; then
    w="$2/receipts"
    patcher="$PWD/ProtectedMediaHarness/Integrated/relay.py"
elif [[ $# -ne 0 ]]; then exit 2
fi
mkdir -p "$w"
area=$(mktemp -d "$w/relay.XXXXXXXX")
export GOENV=off GOWORK=off GOTOOLCHAIN=local CGO_ENABLED=1
export GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org
export GOPATH="$root/gopath" GOCACHE="$root/go-cache" GOROOT="$root/go"
export PATH="$GOROOT/bin:$PATH"
test "$(go env GOVERSION)" = go1.27.5
server=github.com/livekit/livekit-server@v1.14.1
go mod download -json "$server" >"$area/source.json"
grep -Fq 'h1:UuU2WK68ponc0LPBgeTQtwX1clbmyeSHFevI3Dm9ffM=' "$area/source.json"
cp -R "$GOPATH/pkg/mod/$server" "$area/src"
cd "$area/src"
chmod u+w . go.mod go.sum pkg/sfu/pacer/base.go pkg/sfu/downtrack.go pkg/sfu/forwarder.go pkg/sfu/receiver_base.go pkg/sfu/buffer/buffer.go
go mod edit -replace=github.com/pion/webrtc/v4=github.com/livekit/webrtc-pion/v4@v4.2.29-warp.1
go mod download github.com/pion/webrtc/v4
grep -Fq 'github.com/livekit/webrtc-pion/v4 v4.2.29-warp.1 h1:PRRC/kXgIgMFQdQMWBjDo22SIspO7DyS9jAW/RR22MY=' go.sum
go list -mod=mod -deps ./cmd/server >../deps
echo '2a18429882c26082d53e69a18b4003dcc56865ac336112c195ee87b7a079ae21  go.mod' | shasum -a 256 -c -
go build -mod=readonly -trimpath -buildvcs=false -o ../original ./cmd/server
go mod verify
echo 'ab94922d3e452d7fec79e44ebfa9d84d77e3fdcf1b4326d57e4b15eccca4f94c  ../original' | shasum -a 256 -c -
ice="$GOPATH/pkg/mod/github.com/livekit/ice/v4@v4.4.8-warp.5"
cp -R "$ice" ../ice
echo '95127c2d9ebb1fbffc3e53f0c1ba9cb9ef1210a1e00989464b15c271542eab76  ../ice/udp_mux.go' | shasum -a 256 -c -
chmod u+w ../ice/udp_mux.go
go mod edit -replace=github.com/pion/ice/v4=../ice
if [[ ${1:-} == --integrated ]]; then chmod u+w pkg/rtc/room.go; fi
python3 -B "$patcher"
go build -mod=readonly -trimpath -buildvcs=false -o ../observed ./cmd/server
codesign --verify --strict ../observed
mv ../observed "$w/receipt-server"
shasum -a 256 "$w/receipt-server" "$patcher" | cut -d' ' -f1 >"$w/receipt-server.sha256"
echo 'Verified original server and built test-only observer.'
