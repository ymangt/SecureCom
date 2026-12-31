#!/bin/bash
# Sourced by build scripts. Only limit compiler work, never test timing or retries.
case ${SC_BUILD_JOBS:-} in
    ''|2|3|4) ;;
    *) echo 'SC_BUILD_JOBS must be 2, 3, 4 or unset.' >&2; exit 64 ;;
esac

sc_xcodebuild() {
    if [[ -n ${SC_BUILD_JOBS:-} ]]; then
        /usr/bin/xcodebuild -jobs "$SC_BUILD_JOBS" "$@"
    else
        /usr/bin/xcodebuild "$@"
    fi
}
