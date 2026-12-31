#!/bin/bash
# Isolated Phase 1A dependency. No system install, app target, or shared keyring.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
source scripts/build-workers.sh
root="$PWD/build/PeerTLS"
output="$root"
production=0
if [[ ${1:-} == --protected ]]; then
    output=${2:?pass a new private output root}
    [[ $output = /* && $output != "$root" ]] || exit 2
    mkdir -p "$output"
    production=1
    shift 2
fi
version=3.5.10
src="openssl-$version"
sha=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
primary=B146647E45A7B33947AB226B2A2C87D161692D40
mkdir -p "$root"
cd "$root"
fetch() {
    if [[ ! -s "$2" ]]; then
        curl --proto '=https' --proto-redir '=https' -fLsS --retry 2 "$1" -o "$2.partial"
        mv "$2.partial" "$2"
    fi
}
url="https://github.com/openssl/openssl/releases/download/$src/$src.tar.gz"
fetch "$url" "$src.tar.gz"
fetch "$url.asc" source.asc
fetch https://openssl-library.org/source/pubkeys.asc pubkeys.asc
printf '%s  %s\n' "$sha" "$src.tar.gz" | shasum -a 256 -c -
keyring=$(mktemp -d "$root/keyring.XXXXXX")
verify=(gpg --no-options --homedir "$keyring" --no-autostart --batch)
"${verify[@]}" --import pubkeys.asc >"$keyring/import.log" 2>&1
"${verify[@]}" --status-fd 1 --verify source.asc "$src.tar.gz" 2>"$keyring/verify.log" |
    awk -v pin="$primary" '$2=="VALIDSIG" && $NF==pin {valid=1} END{exit !valid}'
# Extract into a fresh directory. An older build's source must never enter this build.
work=$(mktemp -d "$output/source.XXXXXX")
tar -xzf "$src.tar.gz" -C "$work"
unset OPENSSL_CONF OPENSSL_MODULES OPENSSL_ENGINES SDKROOT ARCHFLAGS CFLAGS CPPFLAGS LDFLAGS
if (($# == 0)); then set -- macosx iphonesimulator iphoneos; fi
for sdk in "$@"; do
    case "$sdk" in
        macosx) target=darwin64-arm64-cc; flags=() ;;
        iphonesimulator) target=iossimulator-arm64-xcrun; flags=(-mios-simulator-version-min=27.0 no-tests no-apps no-sock) ;;
        iphoneos) target=ios64-xcrun; flags=(-miphoneos-version-min=27.0 no-tests no-apps no-sock) ;;
        *) echo "Unsupported SDK" >&2; exit 2 ;;
    esac
    dest="$work/$sdk"
    mkdir -p "$dest"
    prefix="$dest/install"
    if ((production)); then
        # Reproducible, non-installing prefix. No host username, config load,
        # TLS tracing, key log feature, console or runtime module lookup.
        prefix=/SecureCom/OpenSSL
        export ZERO_AR_DATE=1 SOURCE_DATE_EPOCH=1798156800
        flags+=(--openssldir=/SecureCom/OpenSSL/etc no-filenames no-ssl-trace no-ui-console
                -fvisibility=hidden)
    fi
    (
        cd "$dest"
        perl "../$src/Configure" "$target" no-shared no-module no-dso no-engine no-autoload-config \
            no-legacy no-comp no-zlib no-dtls no-ssl3 no-tls1 no-tls1_1 --prefix="$prefix" ${flags[@]+"${flags[@]}"}
        make -j"${SC_BUILD_JOBS:-8}" build_libs
        mkdir -p public/openssl
        cp -L ../"$src"/include/openssl/*.h public/openssl/
        cp -L include/openssl/*.h public/openssl/
        cp "../$src/LICENSE.txt" .
        shasum -a 256 libssl.a libcrypto.a > archives.sha256
    ) >"$dest/build.log" 2>&1
    test -s "$dest/libssl.a" && test -s "$dest/libcrypto.a" && test -f "$dest/public/openssl/ssl.h" || exit 1
    ln -sfn "$dest" "$output/$sdk"
    echo "$sdk $target"
    cat "$dest/archives.sha256"
done
