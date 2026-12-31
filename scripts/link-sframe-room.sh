#!/bin/bash
# Link only the standalone fixture, never the app.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
w="$PWD/build/Phase1B/mandatory"
h=ProtectedMediaHarness/Mandatory
variant=room
framework=instrumented
if [[ ${1:-} == --rebuilt ]]; then variant=rebuilt; framework=rebuilt; shift; fi
if [[ ${1:-} == --instrumented ]]; then variant=strict; shift; fi
if [[ ${1:-} == --clear-control ]]; then variant=clear; shift; fi
if [[ ${1:-} == --gcm-control ]]; then variant=gcm; shift; fi
[[ $# -gt 0 ]] || exit 2
for platform in "$@"; do
    case "$platform" in
        iphoneos) target=arm64-apple-ios27.0 ;;
        iphonesimulator) target=arm64-apple-ios27.0-simulator ;;
        *) exit 2 ;;
    esac
    p="$w/DD/Build/Products/Release-$platform"
    maps="$w/DD/Build/Intermediates.noindex/GeneratedModuleMaps-$platform"
    obj="$w/objects/$platform"
    tls="$PWD/build/PeerTLS/$platform"
    paths=(-F"$p" -Xlinker -rpath -Xlinker "$p")
    if [[ $variant != room ]]; then
        rtc="$w/$framework/$platform"
        [[ "$(shasum -a 256 "$h/boundaries.py" "$h/QueueScope.hpp" | cut -d' ' -f1)" == "$(cat "$rtc/overlay.sha256")" ]]
        (cd "$rtc"; shasum -a 256 -c framework.sha256 >/dev/null)
        paths=(-F"$rtc" -Xlinker -rpath -Xlinker "$rtc" "${paths[@]}")
    fi
    (cd "$obj"; shasum -a 256 -c compiled.sha256 >/dev/null)
    adapter=("$obj/gate.o")
    if [[ $variant == clear ]]; then adapter=("$obj/clear.o" -D SC_CLEAR_CONTROL); fi
    if [[ $variant == gcm ]]; then
        (cd "$PWD/build/Phase1B/$platform"; shasum -a 256 -c libraries.sha256 >/dev/null)
        adapter=("$obj/gcm.o" "$obj/reference.o" "$PWD/build/Phase1B/$platform/libopus.a" -D SC_GCM_REFERENCE)
    fi
    (cd "$tls"; shasum -a 256 -c archives.sha256 >/dev/null)
    xcrun --sdk "$platform" swiftc -sdk "$(xcrun --sdk "$platform" --show-sdk-path)" \
        -target "$target" -swift-version 6 -parse-as-library -O -I"$p" "${paths[@]}" \
        -module-cache-path "$w/modules" -import-objc-header "$h/NativeGate.h" \
        -Xcc -fmodule-map-file="$maps/LKObjCHelpers.modulemap" -Xcc -fmodule-map-file="$maps/CLiveKitProto.modulemap" \
        -framework LiveKitWebRTC -framework RustLiveKitFFI \
        "$p"/{LKObjCHelpers,LiveKit,LiveKitFFI,CLiveKitProto,LiveKitNanopb}.o \
        "${adapter[@]}" "$obj/libsframe.a" "$tls/libcrypto.a" -lc++ "$h/Room.swift" -o "$w/$variant-$platform"
    for marker in SCNativeGate scSetAudioFixture:invoke:generation: fixtureRejectObsoleteTrack takeReceipts; do
        LC_ALL=C grep -qF "$marker" "$w/$variant-$platform" || {
            echo 'Missing fixture exclusion control' >&2
            exit 1
        }
    done
    echo "Linked SFrame experiment ($variant) for $platform"
done
