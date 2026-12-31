#!/bin/bash
# Build either host-side test peer using checksum-pinned modules and archives.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
case "${1:-}" in
    Observer) module=Observer; binary=observe ;;
    Forwarding) module=Forwarding; binary=forward ;;
    *) echo 'Pass Observer or Forwarding.' >&2; exit 2 ;;
esac
root="$PWD/build/Phase1B"
export GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org
(cd "$root/macosx" && shasum -a 256 -c libraries.sha256)
export GOROOT="$root/go" GOPATH="$root/gopath" GOCACHE="$root/go-cache" GOTOOLCHAIN=local GOENV=off GOWORK=off
if [[ ! -f "$root/go.tar.gz" ]]; then
    curl --proto '=https' --proto-redir '=https' --retry 2 -fLsS https://go.dev/dl/go1.27.5.darwin-arm64.tar.gz -o "$root/go.tar.gz.partial"
    mv "$root/go.tar.gz.partial" "$root/go.tar.gz"
fi
(cd "$root" && echo 'fc3e42ad253316ca380b8c79650e5949a2070035240bcba14020400eef19d2b0  go.tar.gz' | shasum -a 256 -c -)
if [[ ! -x "$GOROOT/bin/go" ]]; then tar xzf "$root/go.tar.gz" -C "$root"; fi
export PATH="$GOROOT/bin:$PATH"
test "$(go env GOVERSION)" = go1.27.5
tls="$PWD/build/PeerTLS/macosx"
(cd "$tls" && shasum -a 256 -c archives.sha256)
xcrun clang++ -std=c++17 -O2 -Wall -Wextra -Werror -isystem "$root/macosx/include" -I"$tls/public" \
    -c ProtectedMediaHarness/FrameBridge.cpp -o "$root/compare.o"
export CGO_CFLAGS="-I$root/macosx/include"
# Pass the test archives to the final linker exactly once. Rebuild after any pin change.
libs="$root/compare.o $root/macosx/libsframe.a $tls/libcrypto.a $root/macosx/libopus.a -lc++"
(
    cd "ProtectedMediaHarness/$module"
    go list -deps -mod=readonly . >/dev/null
    go mod verify
    go build -mod=readonly -trimpath -ldflags "-linkmode=external -extldflags '$libs'" -o "$root/$binary" .
)
