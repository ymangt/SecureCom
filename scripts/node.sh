#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
version=$(cat "$root/.node-version")
bin="$root/build/Toolchain/node-$version/bin"
[[ -x "$bin/node" && "$("$bin/node" -v)" == "v$version" ]] || {
  echo "Run bash scripts/install-node.sh in the SecureCom project to install Node $version." >&2
  exit 1
}
export PATH="$bin:$PATH"
if [[ "${1-}" == npm ]]; then shift; exec "$bin/npm" "$@"; fi
exec "$bin/node" "$@"
