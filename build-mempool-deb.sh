#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Build native Debian packages of mempool from a git branch, tag or commit.
#
#   build-mempool-deb.sh [REF] [options]
#
# REF is a branch, tag or full commit hash of SOURCE_URL (default: SOURCE_REF in config.env).
# Two packages come out of one build:
#   mempool           the backend, with its own Node.js and Rust block-template module
#                     (one per architecture: build on each architecture you install on)
#   mempool-frontend  the web interface and its nginx site (architecture "all")
#
# Everything is derived from the source at that commit:
#   .nvmrc                   Node.js version (official build, SHA-256 from nodejs.org)
#   rust/gbt/rust-toolchain  Rust channel (SHA-256 from the static.rust-lang.org manifest)
#   package-lock.json files  npm packages; rust/gbt/Cargo.lock: Rust crates
#   database-migration.ts    the database schema version (pre-upgrade dumps, downgrade guard)
#
# Options:
#   --workspace DIR   work directory (default: $MEMPOOL_DEB_WORKSPACE, else WORKSPACE in config.env)
#   --only PART       build only "backend" (e.g. on arm64, where the frontend's "all" package
#                     from amd64 is used) or only "frontend"
#   --revision N      Debian revision (default: automatic, see below)
#   --message TEXT    extra changelog bullet (repeatable)
#   --no-lintian      skip the Lintian check
#   --clean           rebuild this commit's backend and frontend instead of using the cache
#   --check           preflight only: resolve the source and toolchains, compare upstream recipes
#   --accept-upstream after reviewing a reported upstream recipe change, record it as reviewed
#   --prune N         afterwards keep only the N newest source commits in the workspace (their
#                     sources, builds and packages); older ones are deleted
#
# Version: <package.json version> for a commit tagged v<version>, else
# <version>+git<commit date UTC as YYYYMMDD.HHMMSS>.<commit>, which grows with every newer
# commit. Debian revision: 1 for a new upstream version; the previous revision again if
# nothing that goes into the packages changed; previous+1 if the same commit is rebuilt with
# different inputs (packaging, kit or toolchains).
set -euo pipefail

KIT=$(cd "$(dirname "$0")" && pwd)
ORIG_ARGS=("$@")
usage() { awk 'NR > 2 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit "${1:-0}"; }
for arg in "$@"; do case $arg in -h|--help) usage ;; esac; done
[ -f "$KIT/config.env" ] || { echo "missing $KIT/config.env: copy config.env.example to config.env and edit it" >&2; exit 2; }
# shellcheck source=config.env.example
. "$KIT/config.env"
case "${MAINTAINER:-}" in
  ""|*@example.org*) echo "set MAINTAINER in $KIT/config.env (it goes into the packages)" >&2; exit 2 ;;
esac
: "${SOURCE_URL:?set SOURCE_URL in config.env}"
FRONTEND_PORT=${FRONTEND_PORT:-4080}
[[ $FRONTEND_PORT =~ ^[0-9]+$ ]] || { echo "FRONTEND_PORT must be a port number" >&2; exit 2; }

REF=""; REVISION=""; MESSAGES=(); LINTIAN=1; CLEAN=0; CHECK_ONLY=0; ACCEPT=0; PRUNE=0; ONLY=all
WS=${MEMPOOL_DEB_WORKSPACE:-${WORKSPACE:-$HOME/mempool-deb-build}}
while [ $# -gt 0 ]; do
  case $1 in
    --workspace) WS=$2; shift 2 ;;
    --only) ONLY=$2; shift 2 ;;
    --revision) REVISION=$2; shift 2 ;;
    --message) MESSAGES+=("$2"); shift 2 ;;
    --no-lintian) LINTIAN=0; shift ;;
    --clean) CLEAN=1; shift ;;
    --check) CHECK_ONLY=1; shift ;;
    --accept-upstream) ACCEPT=1; shift ;;
    --prune) PRUNE=$2; shift 2 ;;
    -h|--help) usage ;;
    -*) echo "unknown option $1" >&2; usage 2 ;;
    *) [ -z "$REF" ] || usage 2; REF=$1; shift ;;
  esac
done
REF=${REF:-${SOURCE_REF:-}}
[ -n "$REF" ] || { echo "no REF given and no SOURCE_REF in config.env" >&2; exit 2; }
[[ $REF =~ ^[A-Za-z0-9._/-]+$ ]] || { echo "REF contains unsupported characters: $REF" >&2; exit 2; }
case $ONLY in all|backend|frontend) ;; *) echo "--only takes backend or frontend" >&2; exit 2 ;; esac
[[ -z $REVISION || $REVISION =~ ^[1-9][0-9]*$ ]] || { echo "--revision must be a positive integer" >&2; exit 2; }
[[ $PRUNE =~ ^[0-9]+$ ]] || { echo "--prune takes a number" >&2; exit 2; }
BUILD_BACKEND=0; BUILD_FRONTEND=0
[ "$ONLY" = frontend ] || BUILD_BACKEND=1
[ "$ONLY" = backend ] || BUILD_FRONTEND=1

DEB_ARCH=$(dpkg --print-architecture)
case $DEB_ARCH in
  amd64|arm64) ;;
  *) echo "unsupported architecture $DEB_ARCH (amd64 and arm64 are supported)" >&2; exit 2 ;;
esac
if [ -z "${DIST:-}" ]; then DIST=$(. /etc/os-release && echo "${VERSION_CODENAME:-}"); fi
[ -n "$DIST" ] || { echo "cannot tell the Debian release; set DIST in config.env" >&2; exit 2; }

# Build dependencies (Debian packages).
NEED=(git curl ca-certificates xz-utils gzip file binutils jq python3 build-essential pkg-config
      dpkg-dev lintian rsync util-linux iproute2)
missing_packages() {
  local p
  for p in "${NEED[@]}"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "install ok installed" || echo "$p"
  done
}

# Re-run in a clean environment and in a process group of our own, so the build cannot be
# influenced by the caller's environment (npm/node/cargo/git settings, proxies, NODE_OPTIONS)
# and an interrupt stops every child. Anything that may need the terminal (sudo asking for a
# password) happens before that.
if [ -z "${MEMPOOL_DEB_CLEAN_ENV:-}" ]; then
  mapfile -t missing < <(missing_packages)
  if [ ${#missing[@]} -gt 0 ]; then
    command -v sudo >/dev/null 2>&1 || {
      echo "missing build dependencies: ${missing[*]}" >&2
      echo "sudo is not available; install them as root (apt-get install ...) and re-run" >&2; exit 1; }
    echo "installing build dependencies: ${missing[*]}"
    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}" || {
      echo "could not install build dependencies (stale package lists? run: sudo apt-get update)" >&2; exit 1; }
  fi
  unshare -rn true 2>/dev/null || { echo "unprivileged user namespaces are required (unshare -rn)" >&2; exit 1; }
  exec env -i MEMPOOL_DEB_CLEAN_ENV=1 HOME="$HOME" USER="${USER:-$(id -un)}" LOGNAME="${LOGNAME:-$(id -un)}" \
    PATH=/usr/sbin:/usr/bin:/sbin:/bin LANG=C.UTF-8 TERM="${TERM:-dumb}" \
    ${MEMPOOL_DEB_WORKSPACE:+MEMPOOL_DEB_WORKSPACE="$MEMPOOL_DEB_WORKSPACE"} \
    setsid --wait bash "$KIT/$(basename "$0")" "${ORIG_ARGS[@]}"
fi
trap 'trap - INT TERM HUP; echo "interrupted; stopping all build processes" >&2; kill -TERM 0 2>/dev/null; exit 130' INT TERM HUP

mkdir -p "$WS"; WS=$(cd "$WS" && pwd -P)
mkdir -p "$WS"/{cache/dl,cache/npm,cache/cargo,tools,src,build,stage,out,state,logs}
exec 9>"$WS/.lock"; flock -n 9 || { echo "another build is running in $WS" >&2; exit 1; }
# Tools must not read or write the user's own configuration (git, npm, cargo).
export HOME=$WS/xdg/home XDG_CONFIG_HOME=$WS/xdg/config XDG_CACHE_HOME=$WS/xdg/cache \
       XDG_DATA_HOME=$WS/xdg/data XDG_STATE_HOME=$WS/xdg/state GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"
export npm_config_userconfig=$XDG_CONFIG_HOME/npmrc npm_config_globalconfig=$XDG_CONFIG_HOME/npmrc-global \
       npm_config_cache=$WS/cache/npm npm_config_update_notifier=false npm_config_fund=false npm_config_audit=false \
       CARGO_HOME=$WS/cache/cargo CARGO_TERM_COLOR=never CI=1
export TMPDIR=$WS/tmp; mkdir -p "$TMPDIR"; find "$TMPDIR" -mindepth 1 -maxdepth 1 -mmin +1440 -exec rm -rf {} +
printf '%s\n' 'connect-timeout = 20' 'speed-limit = 1024' 'speed-time = 60' 'retry = 3' 'retry-delay = 5' > "$HOME/.curlrc"
LOG=$WS/logs/build-$(date +%Y%m%d-%H%M%S).log
exec > >(tee -a "$LOG") 2>&1
T0=$(date +%s)
step() { printf '\n=== [%s +%ss] %s\n' "$(date +%T)" "$(( $(date +%s) - T0 ))" "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
py() { python3 -I "$@"; }
retry() {  # retry <attempts> cmd... : for network operations
  local n=$1 i=1; shift
  until "$@"; do
    [ "$i" -ge "$n" ] && return 1
    echo "retry $i/$n in $((i * 10))s: $*" >&2; sleep $((i * 10)); i=$((i + 1))
  done
}
fetch() {  # url sha256 -> prints the path of the verified download in the cache
  local url=$1 sum=$2 f
  [[ $sum =~ ^[0-9a-f]{64}$ ]] || die "no SHA-256 for $url"
  f=$WS/cache/dl/$sum-$(basename "${url%%\?*}")
  # checked on every use: a damaged or altered file in the cache is fetched again
  if [ -f "$f" ] && ! echo "$sum  $f" | sha256sum -c --quiet - >/dev/null 2>&1; then
    echo "cached $f does not match its SHA-256: fetching it again" >&2; rm -f "$f"
  fi
  if [ ! -f "$f" ]; then
    retry 3 curl -fsSL -o "$f.part" "$url" >&2
    echo "$sum  $f.part" | sha256sum -c --quiet - >&2 || { rm -f "$f.part"; die "checksum mismatch: $url"; }
    mv "$f.part" "$f"
  fi
  echo "$f"
}
# Hash of a part of this script (the commands between two marker lines), comment lines
# aside: a cached build is reused only if it was made by the same commands.
recipe() { sed -n "/^# >>> $1/,/^# <<< $1/p" "$KIT/build-mempool-deb.sh" | grep -v '^[[:space:]]*#' | sha256sum | cut -c1-16; }

step "Host prerequisites"
mapfile -t missing < <(missing_packages)
[ ${#missing[@]} -eq 0 ] || die "build dependencies still missing: ${missing[*]}"
echo "all ${#NEED[@]} build dependencies installed; building for $DEB_ARCH, $DIST"

# ----------------------------------------------------------------------------- source
step "Source: $REF from $SOURCE_URL"
if [[ $REF =~ ^[0-9a-f]{40}$ ]]; then
  COMMIT=$REF
else
  out=$(retry 3 git ls-remote "$SOURCE_URL" "refs/heads/$REF" "refs/tags/$REF" "refs/tags/$REF^{}") \
    || die "cannot reach $SOURCE_URL (network?)"
  COMMIT=$(awk -v r="$REF" '$2 == "refs/tags/" r "^{}" { p = $1 } $2 == "refs/tags/" r { t = $1 }
    $2 == "refs/heads/" r { h = $1 } END { print (p != "" ? p : (t != "" ? t : h)) }' <<<"$out")
  [ -n "$COMMIT" ] || die "$REF is neither a branch nor a tag of $SOURCE_URL"
fi
SHORT=${COMMIT:0:7}
SRC=$WS/src/mempool-${COMMIT:0:12}
if [ ! -d "$SRC/.git" ]; then
  rm -rf "$SRC.part"; git init -q "$SRC.part"
  git -C "$SRC.part" remote add origin "$SOURCE_URL"
  retry 3 git -C "$SRC.part" fetch -q --depth 1 origin "$COMMIT" || die "cannot fetch commit $COMMIT"
  git -C "$SRC.part" checkout -q --detach FETCH_HEAD
  mv "$SRC.part" "$SRC"
fi
[ "$(git -C "$SRC" rev-parse HEAD)" = "$COMMIT" ] || die "checkout $SRC is not at $COMMIT"
touch "$SRC"   # newest use, for --prune
PKG_JSON_VERSION=$(jq -r .version "$SRC/backend/package.json")
[[ $PKG_JSON_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || die "backend/package.json has an unusable version '$PKG_JSON_VERSION'"
[ "$(jq -r .version "$SRC/frontend/package.json")" = "$PKG_JSON_VERSION" ] || die "backend and frontend package.json versions differ"
SUBJECT=$(git -C "$SRC" log -1 --format=%s)
COMMIT_DATE=$(TZ=UTC git -C "$SRC" log -1 --format=%cd --date=format-local:%Y%m%d.%H%M%S)
# A commit tagged v<version> is that release; anything else is a snapshot after it. The
# upstream version may carry a pre-release suffix (3.4.0-dev): "-" becomes "~" for Debian.
DEB_PKG_VERSION=${PKG_JSON_VERSION/-/\~}
TAGGED=$(retry 3 git ls-remote "$SOURCE_URL" "refs/tags/v$PKG_JSON_VERSION" "refs/tags/v$PKG_JSON_VERSION^{}" | awk '{print $1}' || true)
if grep -qx "$COMMIT" <<<"$TAGGED"; then
  UPSTREAM=$DEB_PKG_VERSION
else
  UPSTREAM=$DEB_PKG_VERSION+git$COMMIT_DATE.$SHORT
fi
DB_SCHEMA=$(sed -n 's/.*private static currentVersion = \([0-9][0-9]*\);.*/\1/p' "$SRC/backend/src/api/database-migration.ts")
[[ $DB_SCHEMA =~ ^[0-9]+$ ]] || die "cannot read the database schema version (currentVersion in backend/src/api/database-migration.ts)"
HOMEPAGE=$(sed -E 's#^git@github.com:#https://github.com/#; s#\.git$##' <<<"$SOURCE_URL")
cat <<EOF
$REF = $COMMIT ($SUBJECT)
mempool $PKG_JSON_VERSION, package upstream version $UPSTREAM, database schema $DB_SCHEMA
EOF

step "Toolchains (.nvmrc, rust/gbt/rust-toolchain)"
TOOLCHAINS=$(py "$KIT/lib/toolchain.py" "$SRC" "$DEB_ARCH") || die "cannot resolve the toolchains (see above)"
eval "$TOOLCHAINS"
echo "Node.js $NODE_VERSION, Rust $RUST_VERSION (channel $RUST_CHANNEL, $RUST_TRIPLE)"

step "Preflight: upstream recipes and layout"
REVIEWED=$KIT/upstream-reviewed
if [ "$ACCEPT" = 1 ]; then
  bash "$KIT/lib/drift.sh" snapshot "$SRC" "$REVIEWED"
  echo "recorded the recipes of $SHORT as reviewed in $REVIEWED"
elif ! bash "$KIT/lib/drift.sh" compare "$REVIEWED" "$SRC" > "$WS/logs/upstream-drift.diff"; then
  cat "$WS/logs/upstream-drift.diff"
  die "upstream build recipes changed since they were last reviewed (diff above, also in
  $WS/logs/upstream-drift.diff). This script re-implements them: update it to match, then
  re-run with --accept-upstream to record the review."
else
  echo "upstream recipes match the reviewed snapshot"
fi
problems=()
for f in LICENSE .nvmrc rust/gbt/Cargo.lock rust/gbt/rust-toolchain backend/package-lock.json \
         frontend/package-lock.json backend/mempool-config.sample.json \
         frontend/mempool-frontend-config.sample.json nginx.conf nginx-mempool.conf; do
  [ -e "$SRC/$f" ] || problems+=("missing $f")
done
[ ${#problems[@]} -eq 0 ] || die "preflight: ${problems[*]}"
echo "layout OK"
if [ "$CHECK_ONLY" = 1 ]; then step "Preflight passed (--check)"; exit 0; fi

# ----------------------------------------------------------------------------- tools
step "Build tools"
cached() { [ -f "$1/.done" ] && [ "$(cat "$1/.done")" = "$2" ]; }   # dir id
NODE_DIR=$WS/tools/node-$NODE_VERSION
if ! cached "$NODE_DIR" "$NODE_URL $NODE_SHA256"; then
  rm -rf "$NODE_DIR"; mkdir -p "$NODE_DIR"
  tar -xJf "$(fetch "$NODE_URL" "$NODE_SHA256")" -C "$NODE_DIR" --strip-components=1
  echo "$NODE_URL $NODE_SHA256" > "$NODE_DIR/.done"
fi
RUST_DIR=$WS/tools/rust-$RUST_VERSION
RUST_ID="$RUSTC_SHA256 $CARGO_SHA256 $RUST_STD_SHA256"
if ! cached "$RUST_DIR" "$RUST_ID"; then
  rm -rf "$RUST_DIR" "$WS/tmp/rust-install"; mkdir -p "$RUST_DIR"
  for c in RUSTC CARGO RUST_STD; do
    u=${c}_URL; s=${c}_SHA256
    mkdir -p "$WS/tmp/rust-install"
    tar -xJf "$(fetch "${!u}" "${!s}")" -C "$WS/tmp/rust-install" --strip-components=1
    bash "$WS/tmp/rust-install/install.sh" --prefix="$RUST_DIR" --disable-ldconfig --without=rust-docs >/dev/null
    rm -rf "$WS/tmp/rust-install"
  done
  echo "$RUST_ID" > "$RUST_DIR/.done"
fi
BUILD_PATH=$NODE_DIR/bin:$RUST_DIR/bin:/usr/bin:/bin
NPM_VERSION=$(jq -r .version "$NODE_DIR/lib/node_modules/npm/package.json")
PATH=$BUILD_PATH node --version >/dev/null
PATH=$BUILD_PATH cargo --version
echo "node $(PATH=$BUILD_PATH node --version), npm $NPM_VERSION"

# The kit's own fixes to the source (patches/*.patch, applied in name order). A patch that no
# longer applies stops the build; one the source already contains is reported as obsolete.
PATCHES=()
for p in "$KIT"/patches/*.patch; do [ -e "$p" ] && PATCHES+=("$p"); done
apply_patches() {
  local p
  for p in "${PATCHES[@]}"; do
    if git -C "$SRC" apply --check "$p" 2>/dev/null; then
      git -C "$SRC" apply "$p"
    elif git -C "$SRC" apply -R --check "$p" 2>/dev/null; then
      die "patches/${p##*/} is already in the source: delete it from the kit"
    else
      die "patches/${p##*/} no longer applies to $COMMIT: update or delete it"
    fi
  done
}
# Back to the pristine checkout plus the kit's patches (the builds below run in it).
reset_source() {
  git -C "$SRC" checkout -q -- . && git -C "$SRC" clean -qfdx -- "$@" && apply_patches
}
[ ${#PATCHES[@]} -eq 0 ] || echo "source patches: ${PATCHES[*]##*/}"

# ----------------------------------------------------------------------------- backend
BEB=$WS/build/backend-${COMMIT:0:12}-$DEB_ARCH
if [ "$BUILD_BACKEND" = 1 ]; then
  # the commands, the kit's patches and the toolchains that ran them (a Rust channel such as
  # 1.84 can resolve to another release): a build by other tools is not reused
  BE_RECIPE=$(recipe backend)-$(printf '%s\n' "$(cat /dev/null "${PATCHES[@]}" | sha256sum)" \
    "$NODE_URL $NODE_SHA256" "$RUST_ID" | sha256sum | cut -c1-16)
  if [ "$CLEAN" = 1 ] || { [ -e "$BEB/.done" ] && [ "$(cat "$BEB/.done")" != "$BE_RECIPE" ]; }; then rm -rf "$BEB"; fi
  if [ ! -e "$BEB/.done" ]; then
# >>> backend
    step "Backend build (as in docker/backend/Dockerfile)"
    rm -rf "$BEB"; mkdir -p "$BEB"
    reset_source backend rust
    (
      set -e
      export PATH=$BUILD_PATH MEMPOOL_COMMIT_HASH=$SHORT
      cd "$SRC/rust/gbt"
      retry 3 cargo fetch --locked
      # npm ci runs the backend's preinstall script, which builds rust/gbt (napi build) and
      # copies the module into backend/rust-gbt.
      cd "$SRC/backend"
      retry 3 npm ci --omit=dev --omit=optional
      npm run package
      cd "$SRC/rust/gbt"
      cargo metadata --locked --format-version 1 \
        | jq -r '.packages[] | [.name, .version, (.license // "UNSPECIFIED"), (.repository // "-")] | @tsv' \
        | sort > "$BEB/rust-licenses.tsv"
      cd "$SRC/backend"
      npm query .prod | jq -r '.[] | select(.name != null) | [.name, .version, (.license // "UNSPECIFIED" | tostring), (.location // "-")] | @tsv' \
        | sort -u > "$BEB/js-licenses.tsv"
    ) || die "the backend build failed (see above)"
    git -C "$SRC" diff --quiet -- rust/gbt/Cargo.lock backend/package-lock.json \
      || die "the build changed rust/gbt/Cargo.lock or backend/package-lock.json (lock files out of date upstream)"
    [ -f "$SRC/backend/package/index.js" ] || die "backend/package/index.js was not built"
    ls "$SRC"/backend/package/node_modules/rust-gbt/*.node >/dev/null 2>&1 || die "rust-gbt has no native module"
    cp -a "$SRC/backend/package" "$BEB/package"
    install -m 0644 "$SRC/backend/mempool-config.sample.json" "$BEB/"
    echo "$BE_RECIPE" > "$BEB/.done"
# <<< backend
  else
    step "Backend build: cached ($BEB)"
  fi
fi

# ----------------------------------------------------------------------------- frontend
FEB=$WS/build/frontend-${COMMIT:0:12}
# The downloaded assets of the last frontend build (see below). Until it has the logos, it
# is filled from the newest frontend build still in the workspace (files already there stay).
ASSET_CACHE=$WS/cache/assets
ASSET_FILTER=(--include='mining-pools/***' --include='promo-video/' --include='promo-video/*.mp4'
              --include='promo-video/*.vtt' --exclude='*')
if [ -z "$(ls -A "$ASSET_CACHE/mining-pools" 2>/dev/null)" ]; then
  for d in $(ls -1dt "$WS"/build/frontend-*/browser/resources 2>/dev/null); do
    if [ -n "$(ls -A "$d/mining-pools" 2>/dev/null)" ]; then
      mkdir -p "$ASSET_CACHE" && rsync -a --ignore-existing "${ASSET_FILTER[@]}" "$d"/ "$ASSET_CACHE"/; break
    fi
  done
fi
if [ "$BUILD_FRONTEND" = 1 ]; then
  FE_RECIPE=$(recipe frontend)-$(printf '%s\n' "$(cat /dev/null "${PATCHES[@]}" | sha256sum)" \
    "$NODE_URL $NODE_SHA256" | sha256sum | cut -c1-16)
  if [ "$CLEAN" = 1 ] || { [ -e "$FEB/.done" ] && [ "$(cat "$FEB/.done")" != "$FE_RECIPE" ]; }; then rm -rf "$FEB"; fi
  if [ ! -e "$FEB/.done" ]; then
# >>> frontend
    step "Frontend build (as in docker/frontend/Dockerfile; about 4 GB of memory)"
    rm -rf "$FEB"; mkdir -p "$FEB"
    reset_source frontend
    (
      set -e
      export PATH=$BUILD_PATH DOCKER_COMMIT_HASH=$SHORT CYPRESS_INSTALL_BINARY=0
      [ -z "${GITHUB_TOKEN:-}" ] || export GITHUB_TOKEN
      cd "$SRC/frontend"
      cp mempool-frontend-config.sample.json mempool-frontend-config.json
      # npm install, as docker/frontend/Dockerfile does, not npm ci: upstream's lock file is
      # not always complete (npm ci refuses it then). What npm adds to it is recorded below.
      retry 3 npm install --omit=optional
      # npm run build ends with sync-assets.js, which downloads the mining pool logos and the
      # promo video from GitHub (not pinned upstream: their checksums are recorded below).
      # The copies from the last build are put in place first: sync-assets.js compares each
      # with GitHub's hash and downloads only what changed (raw.githubusercontent.com can be
      # slow enough to take hours for the 19 MB video). Files in the source are not replaced.
      if [ -d "$ASSET_CACHE" ]; then
        rsync -a --ignore-existing "$ASSET_CACHE"/ src/resources/
        echo "asset cache: $(find "$ASSET_CACHE" -type f | wc -l) files from the last build"
      fi
      retry 2 npm run build
      npm query .prod | jq -r '.[] | select(.name != null) | [.name, .version, (.license // "UNSPECIFIED" | tostring), (.location // "-")] | @tsv' \
        | sort -u > "$FEB/js-licenses.tsv"
    ) || die "the frontend build failed (see above)"
    git -C "$SRC" diff -- frontend/package-lock.json > "$FEB/package-lock.diff" || true
    if [ -s "$FEB/package-lock.diff" ]; then
      echo "note: npm completed upstream's frontend/package-lock.json ($(grep -c '^+ ' "$FEB/package-lock.diff") added lines; $FEB/package-lock.diff)"
    fi
    B=$SRC/frontend/dist/mempool/browser
    [ -f "$B/en-US/index.html" ] || die "frontend/dist/mempool/browser/en-US/index.html was not built"
    [ -n "$(ls -A "$B/resources/mining-pools" 2>/dev/null)" ] || die "the mining pool logos were not downloaded (GitHub API limit? set GITHUB_TOKEN)"
    cp -a "$B" "$FEB/browser"
    install -m 0644 "$SRC/frontend/mempool-frontend-config.sample.json" "$FEB/"
    ( cd "$FEB/browser/resources" && find mining-pools promo-video -type f -print0 2>/dev/null | sort -z | xargs -0 sha256sum ) > "$FEB/ASSETS-SHA256SUMS"
    rm -rf "$ASSET_CACHE.new" && rsync -a "${ASSET_FILTER[@]}" "$FEB/browser/resources"/ "$ASSET_CACHE.new"/ \
      && rm -rf "$ASSET_CACHE" && mv "$ASSET_CACHE.new" "$ASSET_CACHE"
    echo "$FE_RECIPE" > "$FEB/.done"
# <<< frontend
  else
    step "Frontend build: cached ($FEB)"
  fi
fi

# ----------------------------------------------------------------------------- revision & changelog
step "Version and changelog"
# Input fingerprint: only what can change the packages. Publishing settings (REPO_KEY), the
# publishing and drift helpers and comment lines of this script do not count.
FPR=$( { echo "$COMMIT $DEB_ARCH $DIST $FRONTEND_PORT"; echo "$TOOLCHAINS";
         printf '%s\n' "MAINTAINER=$MAINTAINER" "COPYRIGHT_YEARS=${COPYRIGHT_YEARS:-}" "SOURCE_URL=$SOURCE_URL" "SOURCE_REF=$REF"
         [ "$BUILD_FRONTEND" = 0 ] || cat "$FEB/ASSETS-SHA256SUMS" "$FEB/package-lock.diff"
         grep -v '^[[:space:]]*#' "$KIT/build-mempool-deb.sh"
         cd "$KIT" && find packaging patches lib/toolchain.py lib/nginx-site.py lib/smoke-test.sh -type f -print0 \
           | sort -z | xargs -0 sha256sum; } | sha256sum | cut -c1-16)
LAST_UPSTREAM=""; LAST_REVISION=""; LAST_FPR=""
[ -f "$WS/state/last.env" ] && . "$WS/state/last.env"
if [ -n "$REVISION" ]; then :
elif [ -z "$LAST_UPSTREAM" ] || [ "$UPSTREAM" != "$LAST_UPSTREAM" ]; then REVISION=1
elif [ "$FPR" = "$LAST_FPR" ]; then REVISION=$LAST_REVISION
else REVISION=$((LAST_REVISION + 1)); fi
DEB_VERSION=$UPSTREAM-$REVISION
if [ -n "$LAST_UPSTREAM" ] && dpkg --compare-versions "$DEB_VERSION" lt "$LAST_UPSTREAM-$LAST_REVISION"; then
  die "$DEB_VERSION is older than the last build $LAST_UPSTREAM-$LAST_REVISION in this workspace"
fi
if [ "$DEB_VERSION" = "$LAST_UPSTREAM-$LAST_REVISION" ] && [ "$FPR" != "$LAST_FPR" ]; then
  die "the inputs changed since $DEB_VERSION was built, so the packages would differ under the same
  version (apt and the publish script reject that); use --revision $((LAST_REVISION + 1)) or leave --revision out"
fi
if [ ${#MESSAGES[@]} -gt 0 ] && [ "$DEB_VERSION" = "$LAST_UPSTREAM-$LAST_REVISION" ]; then
  die "--message needs a new changelog entry, but nothing changed since $DEB_VERSION; add --revision $((REVISION + 1))"
fi
echo "package version $DEB_VERSION (inputs $FPR; last build ${LAST_UPSTREAM:-none}${LAST_REVISION:+-$LAST_REVISION})"

COMPONENTS="NODE_VERSION=$NODE_VERSION RUST_VERSION=$RUST_VERSION DB_SCHEMA=$DB_SCHEMA"
declare -A LABEL=([NODE_VERSION]="Node.js" [RUST_VERSION]="Rust" [DB_SCHEMA]="Database schema")
bullet() { printf '%s\n' "$*" | fold -s -w 74 | sed -e 's/ *$//' -e '1s/^/  * /' -e '2,$s/^/    /'; }
DATE=$(date -R)
CHANGELOG=$(mktemp)
if [ "$DEB_VERSION" = "$LAST_UPSTREAM-$LAST_REVISION" ]; then
  cp "$WS/state/changelog" "$CHANGELOG"        # identical inputs: unchanged changelog
else
  {
    echo "mempool ($DEB_VERSION) $DIST; urgency=medium"; echo
    if [ -z "$LAST_UPSTREAM" ]; then
      bullet "Initial package of mempool $PKG_JSON_VERSION ($REF, commit $COMMIT: $SUBJECT)."
      bullet "Node.js $NODE_VERSION and Rust $RUST_VERSION; database schema $DB_SCHEMA."
    elif [ "$UPSTREAM" != "$LAST_UPSTREAM" ]; then
      bullet "New upstream snapshot: $REF at $COMMIT ($SUBJECT)."
    else
      bullet "Rebuild of $SHORT with updated packaging or toolchains."
    fi
    LASTC=$(cat "$WS/state/components" 2>/dev/null || true)
    for kv in $COMPONENTS; do
      k=${kv%%=*}; new=${kv#*=}; old=$(tr ' ' '\n' <<<"$LASTC" | sed -n "s/^$k=//p")
      [ -n "$old" ] && [ "$old" != "$new" ] && bullet "${LABEL[$k]}: $old -> $new."
    done
    for p in "${PATCHES[@]}"; do bullet "Source patch: $(sed -n 1p "$p")."; done
    for m in "${MESSAGES[@]}"; do bullet "$m"; done
    echo; echo " -- $MAINTAINER  $DATE"
    if [ -f "$WS/state/changelog" ]; then echo; cat "$WS/state/changelog"; fi
  } > "$CHANGELOG"
fi
dpkg-parsechangelog -l "$CHANGELOG" -S Version | grep -qx "$DEB_VERSION" || die "changelog does not parse"
# Lintian limits the change lines, not the " -- maintainer  date" trailer (a long address is fine).
long=$(sed -n '1,/^ -- /p' "$CHANGELOG" | awk '!/^ -- / && length > 80 { print NR ": " $0 }')
[ -z "$long" ] || die "changelog lines longer than 80 characters (Lintian rejects them):
$long"
sed -n '1,/^ -- /p' "$CHANGELOG"

subst() {  # template -> stdout, failing on unresolved @PLACEHOLDERS@
  py - "$1" <<'PYEOF'
import os, re, sys
s = open(sys.argv[1]).read()
s = re.sub(r"@([A-Z][A-Z0-9_]*)@", lambda m: os.environ.get("TPL_" + m.group(1), m.group(0)), s)
left = sorted(set(re.findall(r"@[A-Z][A-Z0-9_]*@", s)))
if left:
    sys.exit(f"{sys.argv[1]}: unresolved {left}")
sys.stdout.write(s)
PYEOF
}
for v in DEB_VERSION UPSTREAM_VERSION COMMIT SHORT REF PKG_JSON_VERSION DB_SCHEMA NODE_VERSION RUST_VERSION \
         MAINTAINER DIST COPYRIGHT_YEARS DEB_ARCH HOMEPAGE SOURCE_URL FRONTEND_PORT DATE; do
  case $v in
    UPSTREAM_VERSION) export TPL_UPSTREAM_VERSION=$UPSTREAM ;;
    SHORT) export TPL_COMMIT_SHORT=$SHORT ;;
    REF) export TPL_SOURCE_REF=$REF
         # "<branch or tag> at commit <short>", or "commit <short>" when REF is the commit itself
         # (a 40-character hash would overflow the 80-column package description).
         if [ "$REF" = "$COMMIT" ]; then export TPL_SOURCE_DESC="commit $SHORT"
         else export TPL_SOURCE_DESC="$REF at commit $SHORT"; fi ;;
    *) export "TPL_$v=${!v:-}" ;;
  esac
done
TPL_DB_FUNCTIONS=$(cat "$KIT/packaging/mempool/db-functions.sh"); export TPL_DB_FUNCTIONS

# Shared by both packages: permissions, broken links, Installed-Size.
normalise_tree() {  # staging-root
  local st=$1 f
  find "$st" -type d -exec chmod 0755 {} +
  find "$st" -type f ! -perm -u+x -exec chmod 0644 {} +
  find "$st" -type f -perm -u+x -print0 | while IFS= read -r -d '' f; do
    if [ "$(head -c2 "$f" | tr -d '\000')" = '#!' ] || file -b "$f" | grep -q '^ELF .* executable'; then chmod 0755 "$f"; else chmod 0644 "$f"; fi
  done
  find "$st/DEBIAN" -type f -name '*inst' -exec chmod 0755 {} + ; find "$st/DEBIAN" -type f -name '*rm' -exec chmod 0755 {} +
}
installed_size() {  # as dpkg-gencontrol computes it
  find "$1" -path "$1/DEBIAN" -prune -o \( -type f -printf '%s\n' -o -printf '1\n' \) | awk '{ s += int(($1 + 1023) / 1024) } END { print s }'
}
docs() {  # staging-root package
  local d=$1/usr/share/doc/$2
  install -d -m 0755 "$d"
  TPL_PACKAGE=$2 subst "$KIT/packaging/doc/copyright.in" > "$d/copyright"
  subst "$KIT/packaging/doc/README.Debian-$2.in" > "$d/README.Debian"
  gzip -9n -c "$CHANGELOG" > "$d/changelog.Debian.gz"
  install -d -m 0755 "$1/usr/share/lintian/overrides"
  install -m 0644 "$KIT/packaging/doc/lintian-overrides-$2" "$1/usr/share/lintian/overrides/$2"
}

# ----------------------------------------------------------------------------- stage: backend
if [ "$BUILD_BACKEND" = 1 ]; then
  step "Assembling the mempool package"
  ST=$WS/stage/mempool
  rm -rf "$ST"; mkdir -p "$ST/opt/mempool/runtime/node/bin" "$ST/DEBIAN"
  O=$ST/opt/mempool
  cp -a "$BEB/package" "$O/backend"
  install -m 0644 "$SRC/LICENSE" "$O/backend/LICENSE"
  # Only the Node.js binary is needed at runtime (no npm, corepack, headers or man pages).
  install -m 0755 "$NODE_DIR/bin/node" "$O/runtime/node/bin/node"
  install -m 0644 "$NODE_DIR/LICENSE" "$O/runtime/node/LICENSE"
  find "$O/backend" -type d -name __pycache__ -prune -exec rm -rf {} +
  # npm_package_rm_build_deps.sh deletes the build-only packages (typescript, ...) but not
  # their links in node_modules/.bin.
  find "$O/backend" -path '*/node_modules/.bin/*' -xtype l -print -delete
  install -d -m 0755 "$ST/usr/lib/mempool" "$ST/usr/lib/systemd/system" "$ST/usr/share/mempool"
  install -m 0644 "$BEB/mempool-config.sample.json" "$ST/usr/share/mempool/mempool-config.sample.json"
  for f in "$KIT"/packaging/mempool/usr/lib/mempool/*; do
    subst "$f" > "$ST/usr/lib/mempool/${f##*/}"; chmod 0755 "$ST/usr/lib/mempool/${f##*/}"
  done
  subst "$KIT/packaging/mempool/mempool.service.in" > "$ST/usr/lib/systemd/system/mempool.service"
  install -m 0755 "$KIT"/packaging/mempool/DEBIAN/{postinst,prerm,postrm} "$ST/DEBIAN/"
  subst "$KIT/packaging/mempool/DEBIAN/preinst.in" > "$ST/DEBIAN/preinst"
  docs "$ST" mempool
  DOC=$ST/usr/share/doc/mempool
  install -m 0644 "$BEB/rust-licenses.tsv" "$DOC/third-party-rust-licenses.tsv"
  install -m 0644 "$BEB/js-licenses.tsv" "$DOC/third-party-js-licenses.tsv"
  normalise_tree "$ST"
  broken=$(find -L "$ST" -type l | wc -l); [ "$broken" = 0 ] || die "$broken broken symlinks in $ST"

  TD=$(mktemp -d); mkdir "$TD/debian"; printf 'Source: mempool\n\nPackage: mempool\nArchitecture: %s\n' "$DEB_ARCH" > "$TD/debian/control"
  mapfile -t ELFS < <(find "$O" -type f -exec file {} + | grep -E ': +ELF' | cut -d: -f1)
  SHLIBS=$(cd "$TD" && dpkg-shlibdeps -O "${ELFS[@]}" 2>"$WS/logs/shlibdeps-$DEB_VERSION.log" | sed -n 's/^shlibs:Depends=//p')
  rm -rf "$TD"
  [ -n "$SHLIBS" ] || die "dpkg-shlibdeps produced no dependencies"
  DEPENDS="adduser, jq, default-mysql-server | virtual-mysql-server, default-mysql-client | virtual-mysql-client, $SHLIBS"
  export TPL_DEPENDS=$DEPENDS TPL_INSTALLED_SIZE; TPL_INSTALLED_SIZE=$(installed_size "$ST")
  subst "$KIT/packaging/mempool/DEBIAN/control.in" > "$ST/DEBIAN/control"
  grep -E '^(Version|Installed-Size|Depends):' "$ST/DEBIAN/control"

  step "Smoke test: mempool"
  bash "$KIT/lib/smoke-test.sh" backend "$ST" "$SHORT" || die "smoke test of the backend failed"
fi

# ----------------------------------------------------------------------------- stage: frontend
if [ "$BUILD_FRONTEND" = 1 ]; then
  step "Assembling the mempool-frontend package"
  FST=$WS/stage/mempool-frontend
  rm -rf "$FST"; mkdir -p "$FST/opt/mempool/frontend" "$FST/DEBIAN"
  W=$FST/opt/mempool/frontend/browser
  cp -a "$FEB/browser" "$W"
  install -m 0644 "$SRC/LICENSE" "$FST/opt/mempool/frontend/LICENSE"
  # sync-assets.js copies every file of the logo repository, its own tooling (check_logos.js,
  # package.json, .gitignore) included: only the images are web content.
  find "$W/resources/mining-pools" -type f ! -iregex '.*\.\(svg\|png\|jpe?g\|webp\)' -print -delete
  # The runtime configuration (resources/config.js) is rendered from
  # /etc/mempool/frontend-config.json by render-config; the build's own copy (made from the
  # sample at build time) is replaced by a link to it, the build-only template removed.
  mapfile -t CFG < <(find "$W" -type f -name config.js -path '*/resources/*')
  [ ${#CFG[@]} -ge 1 ] || die "no resources/config.js in the frontend build"
  for c in "${CFG[@]}"; do rm -f "$c" "${c%config.js}config.template.js"; ln -s /var/lib/mempool-frontend/config.js "$c"; done
  install -d -m 0755 "$FST/etc/mempool" "$FST/usr/lib/mempool-frontend" "$FST/usr/lib/systemd/system" \
    "$FST/usr/sbin" "$FST/usr/share/mempool-frontend" "$FST/usr/share/man/man8"
  install -m 0644 "$FEB/mempool-frontend-config.sample.json" "$FST/etc/mempool/frontend-config.json"
  # The nginx site template: upstream's nginx-mempool.conf (the server) and the language maps
  # of its nginx.conf, with this package's web root. mempool-nginx writes the site from it and
  # /etc/mempool/nginx.env (default settings below, port FRONTEND_PORT).
  py "$KIT/lib/nginx-site.py" "$SRC/nginx.conf" "$SRC/nginx-mempool.conf" /opt/mempool/frontend/browser \
    "Written by mempool-nginx (mempool-frontend package) from /usr/share/mempool-frontend/nginx-site.conf.in
and /etc/mempool/nginx.env. Changes here are overwritten: edit nginx.env, then run
  mempool-nginx enable
The template comes from mempool's nginx-mempool.conf (the server) and the language maps of its
nginx.conf. The backend is expected on 127.0.0.1:8999 (MEMPOOL.HTTP_PORT)." \
    > "$FST/usr/share/mempool-frontend/nginx-site.conf.in" || die "cannot generate the nginx site template (see above)"
  subst "$KIT/packaging/mempool-frontend/usr/share/mempool-frontend/nginx.env" > "$FST/usr/share/mempool-frontend/nginx.env"
  install -m 0755 "$KIT/packaging/mempool-frontend/usr/sbin/mempool-nginx" "$FST/usr/sbin/mempool-nginx"
  bash -n "$FST/usr/sbin/mempool-nginx" || die "mempool-nginx has a syntax error"
  gzip -9n -c "$KIT/packaging/mempool-frontend/usr/share/man/man8/mempool-nginx.8" > "$FST/usr/share/man/man8/mempool-nginx.8.gz"
  subst "$KIT/packaging/mempool-frontend/usr/lib/mempool-frontend/render-config" > "$FST/usr/lib/mempool-frontend/render-config"
  chmod 0755 "$FST/usr/lib/mempool-frontend/render-config"
  install -m 0644 "$KIT"/packaging/mempool-frontend/usr/lib/systemd/system/* "$FST/usr/lib/systemd/system/"
  install -m 0755 "$KIT"/packaging/mempool-frontend/DEBIAN/{postinst,prerm,postrm} "$FST/DEBIAN/"
  install -m 0644 "$KIT/packaging/mempool-frontend/DEBIAN/conffiles" "$FST/DEBIAN/conffiles"
  docs "$FST" mempool-frontend
  install -m 0644 "$FEB/js-licenses.tsv" "$FST/usr/share/doc/mempool-frontend/third-party-js-licenses.tsv"
  install -m 0644 "$FEB/ASSETS-SHA256SUMS" "$FST/usr/share/doc/mempool-frontend/ASSETS-SHA256SUMS"
  [ ! -s "$FEB/package-lock.diff" ] || gzip -9n -c "$FEB/package-lock.diff" > "$FST/usr/share/doc/mempool-frontend/package-lock.diff.gz"
  normalise_tree "$FST"
  broken=$(find -L "$FST" -type l ! -name config.js | wc -l); [ "$broken" = 0 ] || die "$broken broken symlinks in $FST"
  export TPL_INSTALLED_SIZE; TPL_INSTALLED_SIZE=$(installed_size "$FST")
  subst "$KIT/packaging/mempool-frontend/DEBIAN/control.in" > "$FST/DEBIAN/control"
  grep -E '^(Version|Installed-Size):' "$FST/DEBIAN/control"

  step "Smoke test: mempool-frontend"
  bash "$KIT/lib/smoke-test.sh" frontend "$FST" "$SHORT" || die "smoke test of the frontend failed"
fi

# ----------------------------------------------------------------------------- build
step "Building the packages"
# Written and checked in out/.incoming/, moved into out/ only after every check passed: a
# package there without its .sha256 never passed them (publish refuses it).
INC=$WS/out/.incoming
rm -rf "$INC"; mkdir -p "$INC"
SOURCE_DATE_EPOCH=$(dpkg-parsechangelog -l "$CHANGELOG" -S Timestamp); export SOURCE_DATE_EPOCH
BUILT=()
for pair in "mempool:$DEB_ARCH" "mempool-frontend:all"; do
  pkg=${pair%%:*}; arch=${pair#*:}
  [ -d "$WS/stage/$pkg" ] || continue
  [ "$pkg" = mempool ] && [ "$BUILD_BACKEND" = 0 ] && continue
  [ "$pkg" = mempool-frontend ] && [ "$BUILD_FRONTEND" = 0 ] && continue
  st=$WS/stage/$pkg
  ideb=$INC/${pkg}_${DEB_VERSION}_$arch.deb
  # DEBIAN/md5sums, as dh_md5sums writes it (dpkg --verify, debsums): every file but the
  # conffiles, whose checksums dpkg keeps itself.
  ( cd "$st" && find . -path ./DEBIAN -prune -o -type f -printf '%P\0' | LC_ALL=C sort -z \
      | grep -zvxF -f <(sed 's#^/##' DEBIAN/conffiles 2>/dev/null; printf '\n') | xargs -0r md5sum ) > "$st/DEBIAN/md5sums"
  chmod 0644 "$st/DEBIAN/md5sums"
  # Reproducible: every timestamp is the changelog entry's date.
  find "$st" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
  dpkg-deb --root-owner-group -Zxz --build "$st" "$ideb" >/dev/null
  dpkg-deb --fsys-tarfile "$ideb" >/dev/null || die "$ideb does not read back completely"
  { echo "$pkg $DEB_VERSION"; echo "source $SOURCE_URL $REF $COMMIT"; echo "inputs $FPR"
    for kv in $COMPONENTS; do echo "${kv%%=*} ${kv#*=}"; done
    echo "node_url $NODE_URL $NODE_SHA256"
    echo "rust $RUSTC_URL $RUSTC_SHA256"
    [ "$pkg" = mempool ] || sed 's/^/asset /' "$FEB/ASSETS-SHA256SUMS"
    echo "built $(date -R) on $DIST"; } > "$ideb.buildinfo"
  if [ "$LINTIAN" = 1 ]; then
    step "Lintian: $pkg"
    # initial-upload-closes-no-bugs: the first build in a new workspace has a one-entry
    # changelog, which Lintian takes for a Debian upload that should close an ITP bug; these
    # packages are never uploaded to Debian. (Suppressed here rather than overridden in the
    # package, where every later build would report the override as unused.)
    rc=0; lintian --tag-display-limit 0 --suppress-tags initial-upload-closes-no-bugs "$ideb" > "$ideb.lintian" 2>&1 || rc=$?
    # Exit 1 or 2 with tags: it ran and found something (judged below); otherwise it failed.
    if [ "$rc" -gt 1 ] && ! grep -qE '^[EWIPXCO]: ' "$ideb.lintian"; then
      tail -5 "$ideb.lintian"; die "Lintian did not run (exit $rc); the package stays in $INC"
    fi
    if grep -qE '^[EW]: ' "$ideb.lintian"; then
      grep -E '^[EW]: ' "$ideb.lintian" | awk '{print $1, $3}' | sort | uniq -c
      cp "$ideb.lintian" "$WS/out/$(basename "$ideb").lintian"
      rm -rf "$INC"
      die "Lintian reported errors/warnings (see $WS/out/$(basename "$ideb").lintian); packages removed, state not updated"
    fi
    echo "Lintian: clean"
  fi
  BUILT+=("$ideb")
done
for ideb in "${BUILT[@]}"; do
  (cd "$INC" && sha256sum "$(basename "$ideb")") > "$ideb.sha256"
  for f in "$ideb".*; do mv -f "$f" "$WS/out/"; done
  mv -f "$ideb" "$WS/out/"
done
rmdir "$INC"

# ----------------------------------------------------------------------------- state
cp "$CHANGELOG" "$WS/state/changelog"; rm -f "$CHANGELOG"
echo "$COMPONENTS" > "$WS/state/components"
printf 'LAST_UPSTREAM=%s\nLAST_REVISION=%s\nLAST_FPR=%s\nLAST_COMMIT=%s\n' "$UPSTREAM" "$REVISION" "$FPR" "$COMMIT" > "$WS/state/last.env"
rm -rf "$WS/stage/mempool" "$WS/stage/mempool-frontend"
git -C "$SRC" checkout -q -- . && git -C "$SRC" clean -qfdx   # node_modules and build output (~2 GB) are not kept
if [ "$PRUNE" -gt 0 ]; then
  step "Pruning to the $PRUNE newest commits"
  mapfile -t OLD < <(ls -1dt "$WS"/src/mempool-* 2>/dev/null | tail -n +$((PRUNE + 1)))
  for s in "${OLD[@]}"; do
    c=${s##*/mempool-}
    echo "removing $c"
    rm -rf "$s" "$WS"/build/backend-"$c"-* "$WS/build/frontend-$c"
    for d in "$WS"/out/mempool*_*"$(cut -c1-7 <<<"$c")"-*; do [ -e "$d" ] && rm -f "$d"; done
  done
fi
step "Done"
for ideb in "${BUILT[@]}"; do echo "  $WS/out/$(basename "$ideb")"; done
