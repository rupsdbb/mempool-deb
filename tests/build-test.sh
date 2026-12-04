#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Tests of build-mempool-deb.sh: argument checks, versioning (revision reuse and bumps),
# reproducibility, and the guards that stop a build (upstream drift, obsolete or failing
# patches, a failed check leaving no publishable package). Runs on copies of the kit and of a
# workspace that already holds a successful build of the commit (the cached builds make each
# test build take a few minutes, not the ~10 of a cold build). Needs network (git ls-remote).
#
#   tests/build-test.sh [workspace]       (default: WORKSPACE of config.env)
#
# Disk: a copy of the workspace (~2 GB) in a temporary directory next to it.
set -u
KIT=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=../config.env.example
. "$KIT/config.env"
SRC_WS=$(readlink -f "${1:-$WORKSPACE}")
[ -f "$SRC_WS/state/last.env" ] || { echo "$SRC_WS has no successful build (state/last.env)" >&2; exit 2; }
P=0 F=0 FAILS=()
pass() { echo "PASS: $*"; P=$((P + 1)); }
fail() { echo "FAIL: $*"; F=$((F + 1)); FAILS+=("$*"); }
t() { local what=$1; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }
section() { printf '\n########## %s\n' "$*"; }

T=$(mktemp -d "$(dirname "$SRC_WS")/mempool-build-test.XXXXXX"); trap 'rm -rf "$T"' EXIT
K=$T/kit WS=$T/ws OUT=$T/out.log
echo "copying the kit and the workspace into $T"
rsync -a --exclude .git "$KIT/" "$K/"
rsync -a --exclude logs --exclude tmp "$SRC_WS/" "$WS/"
build() { "$K/build-mempool-deb.sh" --workspace "$WS" "$@" > "$OUT" 2>&1; }
said() { grep -q -- "$1" "$OUT"; }
last() { (. "$WS/state/last.env"; echo "$LAST_UPSTREAM-$LAST_REVISION"); }
debs() { ls -1 "$WS/out/"*.deb 2>/dev/null | sort; }
V0=$(last); UP=${V0%-*}; R0=${V0##*-}
echo "last build in the copy: $V0"

section "1. Arguments"
for a in "--only foo" "--revision 0" "--revision x" "--prune x" "bad;ref" "--nonsense"; do
  # shellcheck disable=SC2086
  "$K/build-mempool-deb.sh" --workspace "$WS" $a > "$OUT" 2>&1; rc=$?
  t "rejects '$a' (exit 2)" [ "$rc" = 2 ]
done
t "--help prints the usage" bash -c "'$K/build-mempool-deb.sh' --help | grep -q 'build-mempool-deb.sh \[REF\]'"
sed -i 's/^MAINTAINER=.*/MAINTAINER="Your Name <you@example.org>"/' "$K/config.env"
build --check; rc=$?
t "refuses the example MAINTAINER" bash -c "[ $rc = 2 ] && grep -q 'set MAINTAINER' '$OUT'"
cp "$KIT/config.env" "$K/config.env"

section "2. Preflight"
build --check; rc=$?
t "--check passes" bash -c "[ $rc = 0 ] && grep -q 'Preflight passed' '$OUT'"
t "--check builds nothing" [ "$(last)" = "$V0" ]

section "3. Unchanged inputs: same version, identical packages"
before=$(cd "$WS/out" && sha256sum $(ls -1 *_"$V0"_*.deb))
build; rc=$?
t "rebuild succeeds" [ "$rc" = 0 ]
t "same version $V0" [ "$(last)" = "$V0" ]
after=$(cd "$WS/out" && sha256sum $(ls -1 *_"$V0"_*.deb))
t "byte-identical packages (reproducible)" [ "$before" = "$after" ]
t "uses the cached builds" bash -c "grep -q 'Backend build: cached' '$OUT' && grep -q 'Frontend build: cached' '$OUT'"
echo "# a comment line added by build-test.sh" >> "$K/build-mempool-deb.sh"
build --no-lintian; rc=$?
t "a comment-only change keeps the version" bash -c "[ $rc = 0 ] && [ \"\$(. '$WS/state/last.env'; echo \$LAST_REVISION)\" = $R0 ]"
build --message "nothing changed"; rc=$?
t "--message without a change is refused" bash -c "[ $rc != 0 ] && grep -q 'needs a new changelog entry' '$OUT'"
build --revision $((R0 > 1 ? R0 - 1 : 1)); rc=$?
if [ "$R0" -gt 1 ]; then
  t "a lower --revision is refused" bash -c "[ $rc != 0 ] && grep -q 'is older than the last build' '$OUT'"
fi

section "4. Changed packaging: next revision"
echo "# changed by build-test.sh" >> "$K/packaging/mempool/DEBIAN/postrm"
build --no-lintian; rc=$?
R1=$((R0 + 1))
t "build succeeds" [ "$rc" = 0 ]
t "revision $R1" [ "$(last)" = "$UP-$R1" ]
t "both packages $UP-$R1 in out/ with .sha256" bash -c "ls '$WS/out/mempool_$UP-${R1}_'*.deb.sha256 '$WS/out/mempool-frontend_$UP-${R1}_all.deb.sha256'"
t "changelog says rebuild" bash -c "dpkg-deb --fsys-tarfile '$WS'/out/mempool_$UP-${R1}_*.deb | tar -xO ./usr/share/doc/mempool/changelog.Debian.gz | gzip -dc | sed -n 3p | grep -q 'Rebuild of'"
t "the changelog keeps the older entries" bash -c "dpkg-deb --fsys-tarfile '$WS'/out/mempool_$UP-${R1}_*.deb | tar -xO ./usr/share/doc/mempool/changelog.Debian.gz | gzip -dc | grep -q '^mempool ($V0)'"
t "the same change without --revision but an explicit equal one is refused" bash -c "echo '# again' >> '$K/packaging/mempool/DEBIAN/postrm'; ! '$K/build-mempool-deb.sh' --workspace '$WS' --no-lintian --revision $R1 >/dev/null 2>&1"
sed -i '$d' "$K/packaging/mempool/DEBIAN/postrm"

section "5. --only backend"
rm -f "$WS"/out/*"$UP"-$((R1 + 1))_*
echo "# only-backend change" >> "$K/packaging/mempool/DEBIAN/postrm"
build --no-lintian --only backend; rc=$?
t "--only backend builds" [ "$rc" = 0 ]
t "only the mempool package" bash -c "ls '$WS'/out/mempool_*-$((R1 + 1))_*.deb && ! ls '$WS'/out/mempool-frontend_*-$((R1 + 1))_all.deb"
sed -i '$d' "$K/packaging/mempool/DEBIAN/postrm"

section "6. Guards"
n0=$(debs | wc -l); V1=$(last)
f=$(ls "$K/upstream-reviewed/" | grep -v -e NOTICE -e LICENSE | head -1)
cp -a "$K/upstream-reviewed" "$T/reviewed.bak"
echo "changed by build-test.sh" >> "$K/upstream-reviewed/$f"
build --check; rc=$?
t "upstream drift stops the build" bash -c "[ $rc != 0 ] && grep -q 'upstream build recipes changed' '$OUT'"
t "and shows the diff" grep -q 'changed by build-test.sh' "$OUT"
build --check --accept-upstream; rc=$?
t "--accept-upstream records the source's recipes" bash -c "[ $rc = 0 ] && ! grep -rq 'changed by build-test.sh' '$K/upstream-reviewed'"
t "which then match the kit's snapshot again" diff -r "$T/reviewed.bak" "$K/upstream-reviewed"

S=$(ls -d "$WS"/src/mempool-* | head -1)
# a patch whose result is already in the pristine source: the reverse of a change to README.md
sed -i '1s/.*/changed by build-test.sh/' "$S/README.md"
git -C "$S" diff -R > "$K/patches/0000-already-in-source.patch"; git -C "$S" checkout -q -- .
build --no-lintian --only backend; rc=$?
t "a patch already in the source stops the build" bash -c "[ $rc != 0 ] && grep -q '0000-already-in-source.patch is already in the source' '$OUT'"
rm "$K/patches/0000-already-in-source.patch"
# a patch with lines that are not in the source: applies neither way
printf '%s\n' '--- a/README.md' '+++ b/README.md' '@@ -1 +1 @@' '-a line that is not in the source' \
  '+nor is this one' > "$K/patches/0000-does-not-apply.patch"
build --no-lintian --only backend; rc=$?
t "a patch that no longer applies stops the build" bash -c "[ $rc != 0 ] && grep -q '0000-does-not-apply.patch no longer applies' '$OUT'"
rm "$K/patches/0000-does-not-apply.patch"
t "failed builds left no new package" [ "$(debs | wc -l)" = "$n0" ]
t "failed builds left the state alone" [ "$(last)" = "$V1" ]

section "7. A failing check leaves nothing publishable"
cp "$K/lib/smoke-test.sh" "$T/smoke.bak"
sed -i '/^ok() {/a [ "$part" = frontend ] \&\& fail "forced by build-test.sh"' "$K/lib/smoke-test.sh"
build --no-lintian; rc=$?
t "a failing smoke test stops the build" bash -c "[ $rc != 0 ] && grep -q 'forced by build-test.sh' '$OUT'"
t "no new package in out/" [ "$(debs | wc -l)" = "$n0" ]
t "state unchanged" [ "$(last)" = "$V1" ]
cp "$T/smoke.bak" "$K/lib/smoke-test.sh"
# Priority "extra" is deprecated: a Lintian warning
sed -i 's/^Priority: optional/Priority: extra/' "$K/packaging/mempool/DEBIAN/control.in"
build; rc=$?
t "a Lintian warning or error stops the build" bash -c "[ $rc != 0 ] && grep -q 'Lintian reported errors/warnings' '$OUT'"
t "nothing publishable: no package without its report" bash -c "! ls '$WS'/out/.incoming/*.deb 2>/dev/null; [ \"\$(ls -1 '$WS'/out/*.deb | wc -l)\" = $n0 ]"
t "state unchanged" [ "$(last)" = "$V1" ]

printf '\n########## %s passed, %s failed\n' "$P" "$F"
for f in "${FAILS[@]}"; do echo "  FAILED: $f"; done
[ "$F" = 0 ]
