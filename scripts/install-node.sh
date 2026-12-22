#!/bin/bash
# No global installs, shell configuration or enrollment changes.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
version=$(cat .node-version)
arch=$(uname -m)
[[ "$arch" != x86_64 ]] || arch=x64
name="node-v$version-darwin-$arch"
# https://nodejs.org/dist/v26.15.1/SHASUMS256.txt
case "$name" in
  node-v26.15.1-darwin-arm64) hash=61736b6519adcc3142aba5a7cffe0763cd750f96b58a27ea4c95f109d9fe6515 ;;
  node-v26.15.1-darwin-x64) hash=e03baed9ebdf74d98987bff133984d3546458ace517fe6669c6e995ff0c61a32 ;;
  *) echo 'No pinned Node archive for this version and platform.' >&2; exit 1 ;;
esac
mkdir -p build/Toolchain
dest="$PWD/build/Toolchain/node-$version"
if [[ ! -d "$dest" ]]; then
  work=$(mktemp -d "$PWD/build/Toolchain/.node.XXXXXXXX")
  trap 'rm -rf "$work"' EXIT
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    "https://nodejs.org/dist/v$version/$name.tar.gz" -o "$work/runtime.tar.gz"
  (cd "$work" && echo "$hash  runtime.tar.gz" | shasum -a 256 -c - && tar -xzf runtime.tar.gz)
  [[ "$("$work/$name/bin/node" -v)" == "v$version" ]]
  mv "$work/$name" "$dest"
fi
bash scripts/node.sh --version
