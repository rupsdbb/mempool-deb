#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Tests of publish-mempool-deb.sh against a throw-away repository and apt keyring (in a
# temporary directory) with small stand-in packages: what it accepts, what it refuses (and
# that a refusal leaves the repository as it was), pruning, and that apt accepts the result.
#
#   tests/publish-test.sh
#
# Uses the signing key REPO_KEY of config.env (run publish-mempool-deb.sh --init once first)
# and sudo, as the publish script does. The real repository is not touched.
set -u
KIT=$(cd "$(dirname "$0")/.." && pwd)
PUB=$KIT/publish-mempool-deb.sh
# shellcheck source=../config.env.example
. "$KIT/config.env"
[ -n "${REPO_KEY:-}" ] || { echo "no REPO_KEY in config.env: run publish-mempool-deb.sh --init first" >&2; exit 2; }
P=0 F=0 FAILS=()
pass() { echo "PASS: $*"; P=$((P + 1)); }
fail() { echo "FAIL: $*"; F=$((F + 1)); FAILS+=("$*"); }
t() { local what=$1; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }
section() { printf '\n########## %s\n' "$*"; }

T=$(mktemp -d); trap 'sudo rm -rf "$T"' EXIT
R=$T/repo K=$T/keyring.gpg OUT=$T/out.log
mkdir -p "$T/debs"
pub() { "$PUB" --repo "$R" --keyring "$K" --dist trixie "$@" > "$OUT" 2>&1; }
said() { grep -q -- "$1" "$OUT"; }
state() { sha256sum "$R/dists/trixie/InRelease" | cut -d' ' -f1; find "$R/pool" -type f | sort; }
# fake <package> <version> <arch> [variant]: a small package with the real packages' relations
fake() {
  local p=$1 v=$2 a=$3 d=$T/b/$1-$2-$3 u=${2%-*} other
  [ "$p" = mempool ] && other=mempool-frontend || other=mempool
  rm -rf "$d"; mkdir -p "$d/DEBIAN" "$d/usr/share/doc/$p"
  printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: Test <test@example.invalid>\nRecommends: %s (>= %s), %s (<< %s.)\nDescription: stand-in for %s\n test package\n' \
    "$p" "$v" "$a" "$other" "$u" "$other" "$u" "$p" > "$d/DEBIAN/control"
  echo "${4:-}" > "$d/usr/share/doc/$p/variant"
  local f=$T/debs/${p}_${v}_$a.deb
  dpkg-deb --root-owner-group -b "$d" "$f" >/dev/null
  (cd "$T/debs" && sha256sum "$(basename "$f")") > "$f.sha256"
  echo "$f"
}
# apt as an ordinary user, with this repository as its only source
APTD=$T/apt
apt_read() {
  rm -rf "$APTD"; mkdir -p "$APTD"/{lists/partial,cache/archives/partial,etc/preferences.d,etc/apt.conf.d}
  printf 'Types: deb\nURIs: file://%s\nSuites: trixie\nComponents: main\nSigned-By: %s\n' "$R" "$K" > "$APTD/etc/test.sources"
  local o=(-o Dir::Etc::sourcelist=/dev/null -o Dir::Etc::sourceparts="$APTD/etc" -o Dir::State::Lists="$APTD/lists"
           -o Dir::Cache="$APTD/cache" -o Dir::State::status=/dev/null -o Debug::NoLocking=1
           -o Dir::Etc::preferencesparts="$APTD/etc/preferences.d" -o Dir::Etc::parts="$APTD/etc/apt.conf.d")
  # as root, apt fetches as the _apt user, who cannot read this root-only temporary directory
  # (and says so with a warning); the repository here is a local file:// one
  [ "$(id -u)" != 0 ] || o+=(-o APT::Sandbox::User=root)
  # the stand-in packages are amd64 (and all): read that index on any host (arm64 runners too)
  o+=(-o APT::Architecture=amd64 -o APT::Architectures::=amd64)
  apt-get "${o[@]}" update > "$T/apt-update.log" 2>&1 || return 1
  ! grep -qE '^(W|E):' "$T/apt-update.log" || return 1
  apt-cache "${o[@]}" madison "$@"
}

section "1. --init"
pub --init --url "file://$R"; rc=$?
t "--init creates a repository" [ "$rc" = 0 ]
t "pool/ and dists/ for amd64 and arm64" bash -c "[ -d '$R/pool/main' ] && [ -d '$R/dists/trixie/main/binary-amd64' ] && [ -d '$R/dists/trixie/main/binary-arm64' ]"
t "keyring installed at --keyring" gpg --batch --show-keys "$K"
t "client keyring published (under the --keyring name)" cmp -s "$K" "$R/keyring.gpg"
t "mempool.sources names the URL and keyring" bash -c "grep -qx 'URIs: file://$R' '$R/mempool.sources' && grep -qx 'Signed-By: $K' '$R/mempool.sources'"
t "an empty repository is signed" gpgv --keyring "$K" "$R/dists/trixie/InRelease"
pub --init; rc=$?
t "--init again (no --url) succeeds and keeps the URL" bash -c "[ $rc = 0 ] && grep -qx 'URIs: file://$R' '$R/mempool.sources'"
gpg --batch --yes --pinentry-mode loopback --passphrase '' --quick-generate-key "other test key" ed25519 sign 1d >/dev/null 2>&1
gpg --batch --export "other test key" > "$T/other.gpg"
"$PUB" --repo "$R" --keyring "$T/other.gpg" --dist trixie --init > "$OUT" 2>&1; rc=$?
t "--init refuses a keyring holding another key" bash -c "[ $rc != 0 ] && grep -q 'does not contain' '$OUT'"
fpr=$(gpg --batch --with-colons --list-secret-keys "other test key" | awk -F: '/^fpr/{print $10; exit}')
gpg --batch --yes --delete-secret-and-public-key "$fpr" >/dev/null 2>&1

section "2. Publishing a matching pair"
B1=$(fake mempool 1.0-1 amd64); F1=$(fake mempool-frontend 1.0-1 all)
pub "$B1" "$F1"; rc=$?
t "publish mempool + mempool-frontend 1.0-1" [ "$rc" = 0 ]
t "pool holds both" bash -c "[ -f '$R/pool/main/m/mempool_1.0-1_amd64.deb' ] && [ -f '$R/pool/main/m/mempool-frontend_1.0-1_all.deb' ]"
t "InRelease verifies" gpgv --keyring "$K" "$R/dists/trixie/InRelease"
t "Release.gpg verifies" gpgv --keyring "$K" "$R/dists/trixie/Release.gpg" "$R/dists/trixie/Release"
t "Release has Acquire-By-Hash" grep -qx 'Acquire-By-Hash: yes' "$R/dists/trixie/Release"
t "by-hash copy of Packages" bash -c "[ -f '$R/dists/trixie/main/binary-amd64/by-hash/SHA256/'\$(sha256sum '$R/dists/trixie/main/binary-amd64/Packages' | cut -d' ' -f1) ]"
t "by-hash SHA512 copy of Packages (what apt asks for)" bash -c "[ -f '$R/dists/trixie/main/binary-amd64/by-hash/SHA512/'\$(sha512sum '$R/dists/trixie/main/binary-amd64/Packages' | cut -d' ' -f1) ]"
t "arm64 index lists the architecture-independent frontend" grep -qx 'Package: mempool-frontend' "$R/dists/trixie/main/binary-arm64/Packages"
t "pool files are root-owned 0644" bash -c "[ \"\$(stat -c '%U %a' '$R/pool/main/m/mempool_1.0-1_amd64.deb')\" = 'root 644' ]"
m=$(apt_read mempool mempool-frontend)
t "apt accepts the signed repository and sees both packages" bash -c "echo '$m' | grep -qE '^ *mempool +\| +1.0-1 ' && echo '$m' | grep -qE '^ *mempool-frontend +\| +1.0-1 '"
pub "$B1" "$F1"; rc=$?
t "publishing the same files again is a no-op" bash -c "[ $rc = 0 ] && grep -q 'already in pool (identical)' '$OUT'"
pub; rc=$?
t "without packages: only re-signs" bash -c "[ $rc = 0 ] && gpgv --keyring '$K' '$R/dists/trixie/InRelease'"

section "3. Refusals leave the repository unchanged"
S0=$(state)
refused() {  # what grep-pattern publish-args...
  local what=$1 pat=$2; shift 2
  pub "$@"; local rc=$?
  if [ "$rc" != 0 ] && said "$pat" && [ "$(state)" = "$S0" ]; then pass "$what"; else fail "$what (rc $rc: $(grep -m1 -E 'ERROR|error' "$OUT"))"; fi
}
B2=$(fake mempool 1.1-1 amd64); rm "$B2.sha256"
refused "a package without its .sha256" "has no .*sha256" "$B2"
B2=$(fake mempool 1.1-1 amd64); echo "0000000000000000000000000000000000000000000000000000000000000000  x" > "$B2.sha256"
refused "a package that does not match its .sha256" "does not match" "$B2"
B2=$(fake mempool 1.1-1 amd64); head -c 600 "$B2" > "$T/debs/trunc.deb"; cp "$B2.sha256" "$T/debs/trunc.deb.sha256"
refused "a truncated package" "truncated\|not a valid" "$T/debs/trunc.deb"
X=$(fake mempool 1.1-1 i386)
refused "an architecture the repository does not index" "not indexed" "$X"
C=$(fake mempool 1.0-1 amd64 changed)
refused "different content under a published name" "different content" "$C"
B2=$(fake mempool 1.1-1 amd64)
refused "mempool 1.1-1 without mempool-frontend 1.1" "would only have" "$B2"
refused "a missing file" "not found" "$T/debs/nonexistent.deb"
# names that become directories under the repository: one plain name each, nothing written
# elsewhere (a unique name, looked for here and in the directory above)
F2=$(fake mempool-frontend 1.1-1 all); ESC=publish-test-escape-$$
refused "a --dist that is a path (../)" "must be one name" --dist "../../$ESC" "$B2" "$F2"
refused "a --component with a slash" "must be one name" --component "main/../../$ESC" "$B2" "$F2"
refused "an --arches entry that is a path" "not an architecture name" --arches "amd64 ../../$ESC" "$B2" "$F2"
t "  ...and nothing was written outside the repository" bash -c "[ -z \"\$(sudo find '$T' '$(dirname "$T")' -maxdepth 4 -name '$ESC*' 2>/dev/null)\" ]"
t "--prune-pool 1 is refused" bash -c "! '$PUB' --repo '$R' --keyring '$K' --prune-pool 1 >/dev/null 2>&1"
exec 7<"/run/lock/mempool-publish-$(printf '%s' "$(realpath -m "$R")" | sha256sum | cut -c1-16).lock"
flock 7
refused "a second publish while one runs" "another publish" "$B2" "$(fake mempool-frontend 1.1-1 all)"
exec 7<&-

section "4. Overrides"
pub --replace "$C"; rc=$?
t "--replace replaces a file under the same name" bash -c "[ $rc = 0 ] && cmp -s '$C' '$R/pool/main/m/mempool_1.0-1_amd64.deb'"
U=$(fake mempool-frontend 1.0-2 all); rm "$U.sha256"; B=$(fake mempool 1.0-2 amd64)
pub --unchecked "$U" "$B"; rc=$?
t "--unchecked publishes a package without .sha256 (and warns)" bash -c "[ $rc = 0 ] && grep -q 'publishing it unchecked' '$OUT'"
sudo touch "$R/dists/trixie/Release.new" "$R/pool/main/m/stale.deb.new"
pub; rc=$?
t "leftovers of an interrupted publish are removed" bash -c "[ $rc = 0 ] && [ ! -e '$R/dists/trixie/Release.new' ] && [ ! -e '$R/pool/main/m/stale.deb.new' ]"

section "5. Pruning"
for v in 1.1-1 1.2-1 1.3-1; do pub --prune-pool 2 "$(fake mempool $v amd64)" "$(fake mempool-frontend $v all)" || fail "publish $v"; done
n=$(find "$R/pool" -name 'mempool_*.deb' | wc -l); nf=$(find "$R/pool" -name 'mempool-frontend_*.deb' | wc -l)
t "--prune-pool 2 keeps two versions of mempool ($n)" [ "$n" = 2 ]
t "and two of mempool-frontend ($nf)" [ "$nf" = 2 ]
t "the newest two (1.3-1, 1.2-1)" bash -c "ls '$R/pool/main/m/' | grep -q 'mempool_1.3-1_amd64.deb' && ls '$R/pool/main/m/' | grep -q 'mempool_1.2-1_amd64.deb'"
t "indexes list only what is in the pool" bash -c "[ \$(grep -c '^Package: mempool$' '$R/dists/trixie/main/binary-amd64/Packages') = 2 ]"
t "by-hash keeps at most 6 files" bash -c "[ \$(ls '$R/dists/trixie/main/binary-amd64/by-hash/SHA256' | wc -l) -le 6 ]"
t "by-hash keeps at most 6 SHA512 files" bash -c "[ \$(ls '$R/dists/trixie/main/binary-amd64/by-hash/SHA512' | wc -l) -le 6 ]"
m=$(apt_read mempool)
t "apt sees 1.3-1 as the newest" bash -c "echo '$m' | head -1 | grep -q '1.3-1'"

section "6. Pruning leaves files other indexes still list"
# a second distribution sharing the pool lists what is in it now (1.2-1 and 1.3-1)
pub --dist bookworm; rc=$?
t "a second distribution (bookworm) is published from the same pool" bash -c "[ $rc = 0 ] && grep -q 'mempool_1.2-1_amd64.deb' '$R/dists/bookworm/main/binary-amd64/Packages'"
pub --prune-pool 2 "$(fake mempool 1.4-1 amd64)" "$(fake mempool-frontend 1.4-1 all)"; rc=$?
t "trixie with --prune-pool 2 succeeds" [ "$rc" = 0 ]
t "  ...and keeps 1.2-1, which bookworm still lists" bash -c "[ -f '$R/pool/main/m/mempool_1.2-1_amd64.deb' ] && grep -q 'keeping pool/main/m/mempool_1.2-1_amd64.deb' '$OUT'"
t "  ...so every file bookworm lists is still in the pool" bash -c "sed -n 's/^Filename: //p' '$R'/dists/bookworm/main/binary-*/Packages | sort -u | while read -r f; do [ -f '$R/'\"\$f\" ] || exit 1; done"

printf '\n########## %s passed, %s failed\n' "$P" "$F"
for f in "${FAILS[@]}"; do echo "  FAILED: $f"; done
[ "$F" = 0 ]
