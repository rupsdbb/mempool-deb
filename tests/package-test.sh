#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Lifecycle test of the installed mempool packages: maintainer scripts, upgrades, the
# pre-upgrade dump (also one that fails part-way), the downgrade guard, the deferred check, configuration files, removal and
# purge. TEST MACHINE ONLY: it reinstalls, removes and purges the packages, stops and starts
# MariaDB and nginx and rewrites mempool's schema version in the database.
#
#   tests/package-test.sh <dir with mempool_*.deb and mempool-frontend_*.deb>
#
# The packages in <dir> (with the same version as installed, or newer) are installed first.
# Upgrades are tested with copies of them under a higher version ("+t<N>" appended), one with
# a higher database schema; those copies are made in a temporary directory, never published.
# Needs: sudo without a password, the packages' dependencies available from apt.
set -u
DIR=$(readlink -f "${1:?usage: $0 <dir with the .deb files>}")
P=0 F=0 FAILS=()
pass() { echo "PASS: $*"; P=$((P + 1)); }
fail() { echo "FAIL: $*"; F=$((F + 1)); FAILS+=("$*"); }
t() { local what=$1; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }
section() { printf '\n########## %s\n' "$*"; }
q() { sudo mariadb -N -B -e "$1" mempool 2>/dev/null; }
schema() { q "SELECT number FROM state WHERE name = 'schema_version'"; }
info() { curl -fsS -m 5 http://127.0.0.1:4080/api/v1/backend-info 2>/dev/null; }
up() {  # backend answers through nginx within 2 minutes
  for _ in $(seq 60); do info | grep -q '"gitCommit"' && return 0; sleep 2; done; return 1; }
code() { curl -s -o /dev/null -w '%{http_code}' -m 5 "http://127.0.0.1:${2:-4080}$1"; }
ver() { dpkg-query -W -f='${Version}' "$1" 2>/dev/null; }
status() { dpkg-query -W -f='${db:Status-Abbrev}' "$1" 2>/dev/null | tr -d ' '; }
installed() { [ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)" = installed ]; }
gone() { case $(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null) in ''|not-installed) return 0 ;; esac; return 1; }
audit_clean() { [ -z "$(sudo dpkg --audit 2>&1)" ]; }
dumps() { sudo sh -c 'ls -1 /var/backups/mempool/mempool-schema*.sql.gz 2>/dev/null' | wc -l; }
newest_dump() { sudo sh -c 'ls -1t /var/backups/mempool/mempool-schema*.sql.gz 2>/dev/null | head -1'; }
conf_sha() { sudo sha256sum /etc/mempool/mempool-config.json 2>/dev/null | cut -d' ' -f1; }
inst() { local e=(); while [[ ${1:-} == *=* ]]; do e+=("$1"); shift; done
  sudo env DEBIAN_FRONTEND=noninteractive "${e[@]}" apt-get install -y -q --allow-downgrades \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"; }

# the sample's placeholders that mempool would use and fail on (COOKIE_PATH is read only with COOKIE)
no_placeholders() { sudo jq -e '(.FIAT_PRICE.API_KEY | test("^your-") | not) and (.CORE_RPC.DEBUG_LOG_PATH | startswith("/path/to/") | not)' /etc/mempool/mempool-config.json; }
export -f q schema info up code installed gone no_placeholders
BE=$(ls -1 "$DIR"/mempool_*.deb | sort -V | tail -1)
FE=$(ls -1 "$DIR"/mempool-frontend_*_all.deb | sort -V | tail -1)
[ -f "$BE" ] && [ -f "$FE" ] || { echo "no mempool/mempool-frontend .deb in $DIR" >&2; exit 2; }
V=$(dpkg-deb -f "$BE" Version)
SCHEMA=$(dpkg-deb -I "$BE" preinst | sed -n 's/^PACKAGE_SCHEMA=//p')
TMP=$(mktemp -d); trap 'sudo rm -rf "$TMP"' EXIT
LOG=$TMP/apt.log

# repack <deb> <suffix> [schema]: the same package as version <V><suffix> (with another
# database schema in its maintainer scripts if given).
repack() {
  local deb=$1 suf=$2 sch=${3:-} d=$TMP/r out
  rm -rf "$d"; dpkg-deb -R "$deb" "$d"
  sed -i "s/^Version: .*/&$suf/" "$d/DEBIAN/control"
  if [ -n "$sch" ]; then
    sed -i "s/^PACKAGE_SCHEMA=.*/PACKAGE_SCHEMA=$sch/" "$d/DEBIAN/preinst"
    [ -f "$d/usr/lib/mempool/pre-upgrade-check" ] && sed -i "s/pre_upgrade_check \"\$opts\" [0-9]*/pre_upgrade_check \"\$opts\" $sch/" "$d/usr/lib/mempool/pre-upgrade-check"
  fi
  out=$TMP/$(dpkg-deb -f "$deb" Package)_$(dpkg-deb -f "$deb" Version)${suf}_$(dpkg-deb -f "$deb" Architecture).deb
  dpkg-deb --root-owner-group -Zgzip -z1 -b "$d" "$out" >/dev/null && rm -rf "$d" && echo "$out"
}

section "Preparation: $V (schema $SCHEMA) from $DIR"
for u in immich postgresql valkey-server; do
  systemctl is-active --quiet "$u" && { echo "stopping $u (this machine also runs it)"; sudo systemctl stop "$u"; }
done
inst "$BE" "$FE" > "$LOG" 2>&1 || { tail -20 "$LOG"; echo "cannot install the packages under test" >&2; exit 1; }
t "mempool $V installed" [ "$(ver mempool)" = "$V" ]
t "mempool-frontend $V installed" [ "$(ver mempool-frontend)" = "$V" ]
echo "making the upgrade copies (+t1 .. +t4, +t2 with schema $((SCHEMA + 1)))"
B1=$(repack "$BE" +t1); F1=$(repack "$FE" +t1)
B2=$(repack "$BE" +t2 $((SCHEMA + 1)))
B3=$(repack "$BE" +t3); B4=$(repack "$BE" +t4)
for f in "$B1" "$F1" "$B2" "$B3" "$B4"; do [ -f "$f" ] || { echo "repack failed" >&2; exit 1; }; done

section "1. Installed state"
t "mempool.service active" systemctl is-active --quiet mempool
t "mempool.service enabled" systemctl is-enabled --quiet mempool
t "mempool-frontend-config.path active" systemctl is-active --quiet mempool-frontend-config.path
t "nginx active" systemctl is-active --quiet nginx
t "mariadb active" systemctl is-active --quiet mariadb
t "user mempool is a system user without login shell" bash -c '[ "$(getent passwd mempool | cut -d: -f3)" -lt 1000 ] && getent passwd mempool | grep -qE ":/usr/sbin/nologin$|:/bin/false$"'
t "mempool-config.json is root:mempool 0640" [ "$(sudo stat -c '%U:%G %a' /etc/mempool/mempool-config.json)" = "root:mempool 640" ]
t "configuration has a 36-character generated password" [ "$(sudo jq -r '.DATABASE.PASSWORD | length' /etc/mempool/mempool-config.json)" = 36 ]
t "the backend reaches the database with it" bash -c "sudo jq -r '\"[client]\nuser=\" + .DATABASE.USERNAME + \"\npassword=\" + .DATABASE.PASSWORD' /etc/mempool/mempool-config.json > $TMP/my.cnf && sudo mariadb --defaults-extra-file=$TMP/my.cnf -e 'SELECT 1' mempool"
t "the backend answers through nginx" up
t "backend-info reports the package's commit" bash -c "info | jq -e --arg c \"\$(dpkg-deb -f '$BE' Description | grep -o 'commit [0-9a-f]*' | cut -d' ' -f2)\" '.gitCommit == \$c'"
t "database schema is $SCHEMA" [ "$(schema)" = "$SCHEMA" ]
t "web interface: / is 200" [ "$(code /)" = 200 ]
t "web interface: /en-US/ is 200" [ "$(code /en-US/)" = 200 ]
t "web interface: /resources/config.js is 200" [ "$(code /resources/config.js)" = 200 ]
t "web interface: /api/v1/services is 404 (not passed to mempool.space)" [ "$(code /api/v1/services/accelerator/accelerations)" = 404 ]
t "nginx -t" sudo nginx -t -q
t "nginx -t without network (as at boot)" sudo unshare -n nginx -t -q
t "mempool site enabled" [ "$(readlink /etc/nginx/sites-enabled/mempool)" = ../sites-available/mempool ]
t "the site is written by mempool-nginx" bash -c "head -n 1 /etc/nginx/sites-available/mempool | grep -qF '# Written by mempool-nginx'"
t "nginx.env created, plain HTTP on 4080" bash -c "grep -q '^LISTEN_HTTP=4080' /etc/mempool/nginx.env && grep -qx 'TLS_CERT=' /etc/mempool/nginx.env"
t "the site is not a configuration file of the package" bash -c "! dpkg-query -W -f='\${Conffiles}' mempool-frontend | grep sites-available | grep -qv obsolete"
exp=$(systemd-analyze security mempool.service 2>/dev/null | sed -n 's/.*exposure level for mempool.service: \([0-9.]*\).*/\1/p')
t "systemd-analyze exposure $exp is below 2.5" awk -v e="$exp" 'BEGIN { exit !(e != "" && e < 2.5) }'
pid=$(systemctl show -p MainPID --value mempool)
t "mempool.service stops mempool with SIGINT (saves the disk cache)" [ "$(systemctl show -p KillSignal --value mempool)" = 2 ]
t "backend runs as user mempool" [ "$(ps -o user= -p "$pid")" = mempool ]
t "backend has no capabilities" bash -c "grep -q '^CapEff:[[:space:]]*0*$' /proc/$pid/status"
t "the backend's /opt is read-only" sudo nsenter -t "$pid" -m sh -c '! touch /opt/mempool/x 2>/dev/null'
t "the backend's cache directory is writable" sudo nsenter -t "$pid" -m -S "$(id -u mempool)" -G "$(id -g mempool)" sh -c 'touch /var/cache/mempool/.t && rm /var/cache/mempool/.t'

section "2. MariaDB restart while mempool runs"
r0=$(systemctl show -p NRestarts --value mempool)
sudo systemctl restart mariadb
sleep 15
t "mempool still (or again) active after a MariaDB restart" systemctl is-active --quiet mempool
t "backend answers after the MariaDB restart" up
echo "  NRestarts $r0 -> $(systemctl show -p NRestarts --value mempool)"

section "3. Reinstalling the same version"
c0=$(conf_sha); d0=$(dumps)
inst --reinstall "$BE" "$FE" > "$LOG" 2>&1; rc=$?
t "reinstall succeeds" [ "$rc" = 0 ]
t "no dump (schema unchanged)" [ "$(dumps)" = "$d0" ]
t "mempool-config.json unchanged" [ "$(conf_sha)" = "$c0" ]
t "backend answers after the reinstall" up

section "4. Upgrade without schema change (+t1, both packages)"
inst "$B1" "$F1" > "$LOG" 2>&1; rc=$?
t "upgrade to $V+t1 succeeds" [ "$rc" = 0 ]
t "mempool is $V+t1" [ "$(ver mempool)" = "$V+t1" ]
t "no dump (schema unchanged)" [ "$(dumps)" = "$d0" ]
t "mempool-config.json unchanged" [ "$(conf_sha)" = "$c0" ]
t "backend answers after the upgrade" up
t "dpkg --audit clean" audit_clean

section "5. Upgrade to a higher schema (+t2, schema $((SCHEMA + 1))): dump first"
# A dump that fails after part of its output (the server gone mid-dump, a full disk): gzip
# still succeeds on what it got, so the dump's own status must stop the upgrade.
DUMPBIN=$(command -v mariadb-dump || command -v mysqldump)
dump_breaks() {
  sudo mv "$DUMPBIN" "$DUMPBIN.pkgtest"
  printf '#!/bin/sh\n"%s.pkgtest" "$@" | head -c 4096\nexit 2\n' "$DUMPBIN" | sudo tee "$DUMPBIN" >/dev/null
  sudo chmod 0755 "$DUMPBIN"
}
dump_works() { sudo mv -f "$DUMPBIN.pkgtest" "$DUMPBIN"; }
dump_breaks
inst "$B2" > "$LOG" 2>&1; rc=$?
dump_works
t "a dump failing after partial output stops the upgrade" [ "$rc" != 0 ]
t "  ...and says so" grep -q "the database dump failed" "$LOG"
t "  ...$V+t1 stays installed and configured (ii)" bash -c "[ \"\$(dpkg-query -W -f='\${Version}' mempool)\" = '$V+t1' ] && [ \"\$(dpkg-query -W -f='\${db:Status-Abbrev}' mempool | tr -d ' ')\" = ii ]"
t "  ...no dump accepted, no .part or .rc left" bash -c "[ \"\$(sudo sh -c 'ls -1 /var/backups/mempool/mempool-schema*.sql.gz 2>/dev/null' | wc -l)\" = '$d0' ] && ! sudo sh -c 'ls /var/backups/mempool/*.part /var/backups/mempool/*.rc' 2>/dev/null"
t "  ...dpkg --audit clean" audit_clean
t "  ...mempool runs again" up
inst "$B2" > "$LOG" 2>&1; rc=$?
t "upgrade to $V+t2 succeeds" [ "$rc" = 0 ]
grep -q "dumping the database (schema $SCHEMA, upgrading to $((SCHEMA + 1)))" "$LOG" && pass "preinst reports the dump" || fail "preinst reports the dump"
DUMP=$(newest_dump)
t "dump file mempool-schema$SCHEMA-to-$((SCHEMA + 1))-*.sql.gz" bash -c "echo '$DUMP' | grep -q '/mempool-schema$SCHEMA-to-$((SCHEMA + 1))-'"
t "dump is a complete gzip file" sudo gzip -t "$DUMP"
t "dump holds the state table" bash -c "sudo gzip -dc '$DUMP' | grep -q 'CREATE TABLE \`state\`'"
t "/var/backups/mempool is root 0700" [ "$(sudo stat -c '%U %a' /var/backups/mempool)" = "root 700" ]
t "no .part file left" bash -c '! sudo sh -c "ls /var/backups/mempool/*.part" 2>/dev/null'
t "backend answers after the upgrade" up
d1=$(dumps)
inst MEMPOOL_SKIP_PREUPGRADE_DUMP=1 --reinstall "$B2" > "$LOG" 2>&1
# the database is still at $SCHEMA (the copy only claims a newer schema), so this would dump
t "MEMPOOL_SKIP_PREUPGRADE_DUMP=1: no dump" [ "$(dumps)" = "$d1" ]
for i in 1 2 3; do inst --reinstall "$B2" > "$LOG" 2>&1; done
t "MEMPOOL_PREUPGRADE_KEEP default: at most 3 dumps kept" [ "$(dumps)" -le 3 ]
inst MEMPOOL_PREUPGRADE_KEEP=1 --reinstall "$B2" > "$LOG" 2>&1
t "MEMPOOL_PREUPGRADE_KEEP=1: one dump kept" [ "$(dumps)" = 1 ]
inst MEMPOOL_PREUPGRADE_KEEP=0 --reinstall "$B2" > "$LOG" 2>&1
t "MEMPOOL_PREUPGRADE_KEEP=0: the dump just taken is kept (as 1)" [ "$(dumps)" = 1 ]
t "MEMPOOL_PREUPGRADE_KEEP=0: says so" grep -q "would delete the dump just taken" "$LOG"
inst MEMPOOL_PREUPGRADE_KEEP=all --reinstall "$B2" > "$LOG" 2>&1
t "MEMPOOL_PREUPGRADE_KEEP=all (not a number): falls back to 3, nothing deleted" [ "$(dumps)" = 2 ]
t "MEMPOOL_PREUPGRADE_KEEP=all: says so" grep -q "is not a number; keeping the newest 3" "$LOG"
inst MEMPOOL_PREUPGRADE_KEEP=01 --reinstall "$B2" > "$LOG" 2>&1
t "MEMPOOL_PREUPGRADE_KEEP=01 (leading zero): one dump kept" [ "$(dumps)" = 1 ]
DUMP=$(newest_dump)

section "6. restore-dump"
out=$(sudo /usr/lib/mempool/restore-dump "$DUMP" < /dev/null 2>&1); rc=$?
t "without --yes and no answer: refuses, nothing changed" bash -c "[ $rc != 0 ] && echo \"\$1\" | grep -q 'nothing changed'" _ "$out"
t "mempool still active after the refusal" systemctl is-active --quiet mempool
q "INSERT INTO state (name, number) VALUES ('package_test', 1)"
# the safety copy is taken before the database is dropped: if it fails, nothing may change
rd() { sudo sh -c 'ls -1 /var/backups/mempool/mempool-schema*-to-restore-*.sql.gz 2>/dev/null' | wc -l; }
r0=$(rd)
dump_breaks
sudo /usr/lib/mempool/restore-dump --yes "$DUMP" > "$LOG" 2>&1; rc=$?
dump_works
t "restore-dump whose safety dump fails part-way: refused" bash -c "[ $rc != 0 ] && grep -q 'safety dump failed: nothing changed' '$LOG'"
t "  ...the database is untouched (row added after the dump still there)" [ "$(q "SELECT number FROM state WHERE name = 'package_test'")" = 1 ]
t "  ...no restore dump accepted" [ "$(rd)" = "$r0" ]
t "  ...mempool active again" bash -c "for _ in \$(seq 15); do systemctl is-active --quiet mempool && exit 0; sleep 1; done; exit 1"
sudo /usr/lib/mempool/restore-dump --yes "$DUMP" > "$LOG" 2>&1; rc=$?
t "restore-dump --yes succeeds" [ "$rc" = 0 ]
t "mempool is stopped after the restore" bash -c '! systemctl is-active --quiet mempool'
t "mempool is runtime-masked" [ "$(systemctl is-enabled mempool 2>/dev/null)" = masked-runtime ]
t "the restored database lacks the row added after the dump" [ -z "$(q "SELECT number FROM state WHERE name = 'package_test'")" ]
t "the restored database has schema $SCHEMA" [ "$(schema)" = "$SCHEMA" ]
t "a safety dump of the replaced database was taken" bash -c "sudo sh -c 'ls /var/backups/mempool/mempool-schema*-to-restore-*.sql.gz' >/dev/null 2>&1"
inst --reinstall "$B2" > "$LOG" 2>&1
t "installing a version lifts the mask" [ "$(systemctl is-enabled mempool 2>/dev/null)" = enabled ]
t "and starts mempool" up

section "7. Downgrade guard"
sudo systemctl stop mempool
q "UPDATE state SET number = 999 WHERE name = 'schema_version'"
sudo systemctl start mempool
inst "$B3" > "$LOG" 2>&1; rc=$?
t "installing schema $SCHEMA over a schema-999 database is refused" [ "$rc" != 0 ]
t "the refusal explains itself" grep -q "newer than this package's" "$LOG"
t "the old version stays installed ($V+t2)" [ "$(ver mempool)" = "$V+t2" ]
t "and configured (ii)" [ "$(status mempool)" = ii ]
t "dpkg --audit clean after the refusal" audit_clean
t "mempool runs again after the refused upgrade" up
inst MEMPOOL_ALLOW_DOWNGRADE=1 "$B3" > "$LOG" 2>&1; rc=$?
t "MEMPOOL_ALLOW_DOWNGRADE=1 installs it anyway" bash -c "[ $rc = 0 ] && [ \"\$(dpkg-query -W -f='\${Version}' mempool)\" = '$V+t3' ]"
sudo systemctl stop mempool
q "UPDATE state SET number = $SCHEMA WHERE name = 'schema_version'"
sudo systemctl start mempool
up >/dev/null

section "8. Database down during the upgrade (deferred check)"
sudo systemctl stop mariadb
inst "$B4" > "$LOG" 2>&1; rc=$?
t "with MariaDB stopped the upgrade still completes" [ "$rc" = 0 ]
t "preinst deferred the check" grep -q "mempool.service checks it" "$LOG"
t "mempool $V+t4 configured" bash -c "[ \"\$(dpkg-query -W -f='\${Version} \${db:Status-Abbrev}' mempool | tr -d ' ')\" = '$V+t4ii' ]"
t "dpkg --audit clean" audit_clean
t "pending-check marker written" sudo test -f /var/lib/mempool-package/pending-check
sleep 12
t "mempool does not run while the check cannot be done" bash -c '! systemctl is-active --quiet mempool'
t "the journal says why" bash -c "sudo journalctl -u mempool --since '-2 min' --no-pager | grep -q 'cannot be checked'"
sudo systemctl start mariadb
t "once MariaDB is up, mempool starts by itself (retry)" up
t "pending-check marker removed" sudo test ! -e /var/lib/mempool-package/pending-check
echo "  the same with a schema change: the dump is taken when the database is back"
sudo systemctl stop mariadb
inst --reinstall "$B2" > "$LOG" 2>&1; rc=$?
t "upgrade to a higher schema with MariaDB stopped completes" [ "$rc" = 0 ]
sudo systemctl start mariadb
t "mempool starts once MariaDB is up" up
t "and the deferred dump was taken first" bash -c "sudo journalctl -u mempool --since '-3 min' --no-pager | grep -q 'dumping the database' && [ \"\$(sudo sh -c 'ls -1 /var/backups/mempool/mempool-schema*.sql.gz' | wc -l)\" -ge 1 ]"
echo "  the same, in one apt run that reinstalls MariaDB itself"
inst --reinstall mariadb-server "$B4" > "$LOG" 2>&1; rc=$?
t "apt run reinstalling mariadb-server and mempool together succeeds" [ "$rc" = 0 ]
t "dpkg --audit clean" audit_clean
t "backend answers" up
t "no pending-check left" sudo test ! -e /var/lib/mempool-package/pending-check
echo "  a deferred downgrade refusal keeps mempool stopped"
sudo systemctl stop mempool
q "UPDATE state SET number = 999 WHERE name = 'schema_version'"
sudo systemctl stop mariadb
inst --reinstall "$B4" > "$LOG" 2>&1
sudo systemctl start mariadb
sleep 25
t "mempool refuses to start on the newer schema" bash -c '! systemctl is-active --quiet mempool'
t "the journal names the reason" bash -c "sudo journalctl -u mempool --since '-2 min' --no-pager | grep -q \"newer than this package's\""
sudo systemctl stop mempool
q "UPDATE state SET number = $SCHEMA WHERE name = 'schema_version'"
sudo rm -f /var/lib/mempool-package/pending-check
sudo systemctl reset-failed mempool; sudo systemctl start mempool
t "after resolving it, mempool starts" up

section "9. Configuration files across upgrades (mempool-frontend)"
sudo cp -a /etc/mempool/frontend-config.json "$TMP/fc.json"
sudo cp -a /etc/mempool/nginx.env "$TMP/ng.env"
sudo sh -c "jq '.TESTNET_ENABLED = true' '$TMP/fc.json' > /etc/mempool/frontend-config.json"
sudo sed -i 's/^LISTEN_HTTP=.*/LISTEN_HTTP=4081/' /etc/mempool/nginx.env
t "mempool-nginx enable moves the site to port 4081" sudo mempool-nginx enable
sudo sh -c 'echo "# not the package template" >> /etc/nginx/sites-available/mempool'
sleep 2
t "an edit of frontend-config.json is rendered at once" grep -q 'TESTNET_ENABLED = true' /var/lib/mempool-frontend/config.js
inst --reinstall "$FE" > "$LOG" 2>&1; rc=$?
t "downgrade of mempool-frontend to $V (edited conffiles) succeeds" [ "$rc" = 0 ]
t "edited frontend-config.json kept" grep -q '"TESTNET_ENABLED": true' /etc/mempool/frontend-config.json
t "edited nginx.env (port 4081) kept" grep -qx 'LISTEN_HTTP=4081' /etc/mempool/nginx.env
t "the upgrade wrote the site again from the template, on port 4081" bash -c "grep -q 'listen 4081;' /etc/nginx/sites-available/mempool && ! grep -q 'not the package template' /etc/nginx/sites-available/mempool"
t "config.js still has the edit" grep -q 'TESTNET_ENABLED = true' /var/lib/mempool-frontend/config.js
t "nginx serves the site on 4081" [ "$(code / 4081)" = 200 ]
echo '{ not json' | sudo tee /etc/mempool/frontend-config.json >/dev/null
sleep 2
t "invalid JSON leaves config.js as it was" grep -q 'TESTNET_ENABLED = true' /var/lib/mempool-frontend/config.js
t "and the render service reports the failure" systemctl is-failed --quiet mempool-frontend-config.service
sudo cp -a "$TMP/fc.json" /etc/mempool/frontend-config.json
sudo cp -a "$TMP/ng.env" /etc/mempool/nginx.env
sudo systemctl reset-failed mempool-frontend-config.service
sudo mempool-nginx enable >/dev/null; sleep 2
t "restored settings rendered" grep -q 'TESTNET_ENABLED = false' /var/lib/mempool-frontend/config.js
sudo mempool-nginx disable >/dev/null
inst "$F1" > "$LOG" 2>&1
t "a site disabled by the administrator stays disabled on upgrade" [ ! -e /etc/nginx/sites-enabled/mempool ]
sudo mempool-nginx enable >/dev/null; sleep 2
t "site back on 4080" [ "$(code /)" = 200 ]

section "10. Removal, purge and reinstallation"
c0=$(conf_sha); tables=$(q "SHOW TABLES" | wc -l)
inst "$BE" "$FE" > "$LOG" 2>&1
sudo apt-get remove -y -q mempool-frontend > "$LOG" 2>&1
t "remove mempool-frontend" [ "$(status mempool-frontend)" = rc ]
t "nginx still active and its configuration valid" bash -c 'systemctl is-active --quiet nginx && sudo nginx -t -q'
sudo apt-get remove -y -q mempool > "$LOG" 2>&1
t "remove mempool" [ "$(status mempool)" = rc ]
t "the service is gone" bash -c '! systemctl cat mempool.service >/dev/null 2>&1 || [ "$(systemctl show -p LoadState --value mempool)" = not-found ]'
t "configuration kept" [ "$(conf_sha)" = "$c0" ]
t "database kept" [ "$(q "SHOW TABLES" | wc -l)" = "$tables" ]
inst "$BE" "$FE" > "$LOG" 2>&1; rc=$?
t "reinstall after removal" [ "$rc" = 0 ]
t "the kept configuration is used (not rewritten)" [ "$(conf_sha)" = "$c0" ]
t "backend answers" up
t "web interface 200" [ "$(code /)" = 200 ]
sudo apt-get purge -y -q mempool mempool-frontend > "$LOG" 2>&1
t "purge both" bash -c "gone mempool && gone mempool-frontend"
t "/etc/mempool removed" [ ! -e /etc/mempool ]
t "/var/lib/mempool-frontend removed" [ ! -e /var/lib/mempool-frontend ]
t "/var/cache/mempool and /var/lib/mempool removed" bash -c '[ ! -e /var/cache/mempool ] && [ ! -e /var/lib/mempool ]'
t "site link removed" bash -c '[ ! -e /etc/nginx/sites-enabled/mempool ] && [ ! -L /etc/nginx/sites-enabled/mempool ]'
t "site file removed" [ ! -e /etc/nginx/sites-available/mempool ]
t "nginx still active and valid" bash -c 'systemctl is-active --quiet nginx && sudo nginx -t -q'
t "database kept after purge" [ "$(q "SHOW TABLES" | wc -l)" = "$tables" ]
t "dumps kept after purge" [ "$(dumps)" -ge 1 ]
inst --no-install-recommends "$BE" > "$LOG" 2>&1; rc=$?
t "install mempool alone (--no-install-recommends)" bash -c "[ $rc = 0 ] && installed mempool && gone mempool-frontend"
t "the new configuration has no failing sample placeholders" no_placeholders
t "a new configuration with a new password" bash -c "[ \"\$(sudo sha256sum /etc/mempool/mempool-config.json | cut -d' ' -f1)\" != '$c0' ]"
t "the existing database is reused (same tables)" [ "$(q "SHOW TABLES" | wc -l)" = "$tables" ]
t "backend runs on it" bash -c 'for i in $(seq 60); do curl -fsS -m 3 http://127.0.0.1:8999/api/v1/backend-info >/dev/null 2>&1 && exit 0; sleep 2; done; exit 1'

section "11. First installation of the site while nginx's configuration is broken"
echo 'this is not nginx syntax' | sudo tee /etc/nginx/conf.d/zz-package-test.conf >/dev/null
inst "$FE" > "$LOG" 2>&1; rc=$?
t "mempool-frontend installs anyway" [ "$rc" = 0 ]
t "it does not enable its site then" bash -c '[ ! -e /etc/nginx/sites-enabled/mempool ] && [ ! -L /etc/nginx/sites-enabled/mempool ] && [ ! -e /etc/nginx/sites-available/mempool ]'
t "and says why" bash -c "grep -q 'the nginx site was not enabled' '$LOG' && grep -q 'nginx rejected the site' '$LOG'"
sudo rm /etc/nginx/conf.d/zz-package-test.conf
sudo mempool-nginx enable >/dev/null; sleep 2
t "enabled by hand: web interface 200" [ "$(code /)" = 200 ]
t "backend answers through nginx" up
t "dpkg --audit clean at the end" audit_clean

printf '\n########## %s passed, %s failed\n' "$P" "$F"
for f in "${FAILS[@]}"; do echo "  FAILED: $f"; done
[ "$F" = 0 ]
