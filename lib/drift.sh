#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Upstream drift guard. The build script re-implements mempool's Docker build recipes and its
# nginx and frontend-config logic, so the files those recipes live in are compared with a
# reviewed copy in upstream-reviewed/. Version numbers are normalised out (the build reads
# them itself; IPv4 addresses are not); any other change stops the build until the kit is
# checked against it.
#
#   drift.sh snapshot <source-dir> <reviewed-dir>   record the source's files as reviewed
#   drift.sh compare  <reviewed-dir> <source-dir>   exit 1 and print a diff if they differ
set -euo pipefail

# file in the source tree -> how to read it ("file" or a jq filter for JSON)
RECIPES=(
  "docker/backend/Dockerfile|file"
  "docker/frontend/Dockerfile|file"
  "docker/frontend/entrypoint.sh|file"
  "nginx.conf|file"
  "nginx-mempool.conf|file"
  "backend/npm_package.sh|file"
  "backend/npm_package_rm_build_deps.sh|file"
  "backend/package.json|{scripts, dependencies: (.dependencies // {} | with_entries(select(.value | test(\"^(file|link|workspace):\")))), optionalDependencies: (.optionalDependencies // {} | keys)}"
  "frontend/package.json|{scripts, optionalDependencies: (.optionalDependencies // {} | keys)}"
  "frontend/generate-config.js|file"
  "rust/gbt/package.json|{scripts, napi}"
)

# IPv4 addresses (four numbers) are not versions: a changed address in a recipe (proxy_pass,
# listen, a default host) must stop the build. Their dots are hidden while the versions are
# normalised (twice: two addresses one character apart share that character).
IPV4_HIDE='s/(^|[^0-9.])([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})($|[^0-9.])/\1\2\x01\3\x01\4\x01\5\6/g'

normalise() {  # <source-dir> <entry> -> normalised text
  local src=$1 path=${2%%|*} how=${2#*|}
  [ -e "$src/$path" ] || { echo "(missing)"; return; }
  if [ "$how" = file ]; then cat "$src/$path"; else jq -S "$how" "$src/$path"; fi \
    | sed -E -e "$IPV4_HIDE" -e "$IPV4_HIDE" -e 's/[0-9]+(\.[0-9]+)+(-[0-9a-z]+)?/<VERSION>/g' -e 's/\x01/./g'
}

render() {  # <source-dir> <out-dir>
  local e
  mkdir -p "$2"
  for e in "${RECIPES[@]}"; do
    normalise "$1" "$e" > "$2/$(printf '%s' "${e%%|*}" | tr '/' '_')"
  done
}

case ${1:-} in
  snapshot)
    find "$3" -maxdepth 1 -type f -name '*_*' -delete 2>/dev/null || true
    render "$2" "$3" ;;
  compare)
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    render "$3" "$tmp"
    rc=0
    for e in "${RECIPES[@]}"; do
      f=$(printf '%s' "${e%%|*}" | tr '/' '_')
      if [ ! -f "$2/$f" ]; then
        echo "--- not yet reviewed: ${e%%|*}"; rc=1
      elif ! diff -u --label "reviewed/${e%%|*}" --label "source/${e%%|*}" "$2/$f" "$tmp/$f"; then
        rc=1
      fi
    done
    exit $rc ;;
  *) echo "usage: drift.sh snapshot <source> <reviewed> | compare <reviewed> <source>" >&2; exit 2 ;;
esac
