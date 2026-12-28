#!/bin/bash
# Compile just the policy file. No installations, phone sessions, or media.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/securecom-policy.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
check() {
    local sdk=$1 target=$2 expected=$3
    shift 3
    if xcrun --sdk "$sdk" swiftc -target "$target" -typecheck SecureCom/BuildPolicy.swift "$@" >"$work/output" 2>&1; then
        [[ "$expected" == pass ]] || { echo "Unexpectedly accepted $*" >&2; exit 1; }
    elif [[ "$expected" != reject ]] || ! grep -Eq 'error: (SecureCom|Unknown SecureCom|Missing or conflicting SecureCom)' "$work/output"; then
        cat "$work/output" >&2
        exit 1
    fi
    printf '%s %s %s\n' "$sdk" "$expected" "$*"
}
sim=(iphonesimulator "$(uname -m)-apple-ios27.0-simulator")
device=(iphoneos arm64-apple-ios27.0)
standard=(-D SC_CONFIG_Release -D SC_MODE_standard)
check "${device[@]}" pass "${standard[@]}"
check "${device[@]}" pass -D SC_CONFIG_Debug -D SC_MODE_developer -D DEBUG
check "${device[@]}" reject -D SC_CONFIG_Release -D SC_MODE_instrumented -D SC_CAPTURE
check "${device[@]}" reject -D SC_CONFIG_Release -D SC_MODE_optimizedDeveloper -D SC_CAPTURE -D SC_DEVELOPER_UI
check "${sim[@]}" pass "${standard[@]}"
for flag in DEBUG SC_CAPTURE SC_DEVELOPER_UI; do
    check "${sim[@]}" reject "${standard[@]}" -D "$flag"
done
check "${sim[@]}" reject -D SC_CONFIG_Release -D SC_MODE_instrumented -D SC_CAPTURE -D SC_DEVELOPER_UI
check "${sim[@]}" reject -D SC_CONFIG_Release -D SC_MODE_optimizedDeveloper -D SC_CAPTURE
check "${sim[@]}" reject -D SC_CONFIG_Release -D SC_MODE_unknown
check "${sim[@]}" reject -D SC_CAPTURE
status=0
SC_TEST_FLAGS='-D SC_CAPTURE' bash scripts/build-simulator-variant.sh standard >"$work/legacy" 2>&1 || status=$?
if [[ $status != 64 || $(cat "$work/legacy") != 'Expected one variant and no SC_TEST_FLAGS.' ]]; then
    cat "$work/legacy" >&2
    echo "Expected the legacy flag preflight rejection (64), got $status" >&2
    exit 1
fi
echo "Rejected legacy SC_TEST_FLAGS at preflight (64)"
