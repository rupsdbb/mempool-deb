#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Upgrade from an earlier build of the kit to this one, with the state a user has: the
# database with data in it, a certificate from setup-tls (HTTPS site), changed settings. What
# package-test.sh cannot cover with its relabelled copies of one build: the old packaging's
# maintainer scripts and files followed by the new ones.
# TEST MACHINE ONLY: it purges and reinstalls mempool and mempool-frontend.
#
#   tests/upgrade-test.sh <dir with the earlier .debs> <dir with the new .debs>
#
# Needs: sudo without a password, curl, openssl.
set -u
OLD=$(readlink -f "${1:?usage: $0 <earlier .deb dir> <new .deb dir>}")
NEW=$(readlink -f "${2:?usage: $0 <earlier .deb dir> <new .deb dir>}")
P=0 F=0 FAILS=()
pass() { echo "PASS: $*"; P=$((P + 1)); }
fail() { echo "FAIL: $*"; F=$((F + 1)); FAILS+=("$*"); }
t() { local what=$1; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }
section() { printf '\n########## %s\n' "$*"; }
inst() { sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -q --allow-downgrades \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"; }
deb() { ls -1 "$1"/"$2"_*.deb 2>/dev/null | sort -V | tail -1; }
OB=$(deb "$OLD" mempool) OF=$(deb "$OLD" mempool-frontend) NB=$(deb "$NEW" mempool) NF=$(deb "$NEW" mempool-frontend)
for f in "$OB" "$OF" "$NB" "$NF"; do [ -f "$f" ] || { echo "missing packages in $OLD or $NEW" >&2; exit 2; }; done
OV=$(dpkg-deb -f "$OB" Version) NV=$(dpkg-deb -f "$NB" Version)
dpkg --compare-versions "$NV" gt "$OV" || { echo "$NV is not newer than $OV: nothing to upgrade" >&2; exit 2; }
NG=/etc/mempool/nginx.env TLS=/etc/mempool/tls CA=/root/mempool-upgrade-test-ca LINK=/etc/nginx/sites-enabled/mempool
T=$(mktemp -d); trap 'sudo rm -rf "$T" "$CA"' EXIT
q() { sudo mariadb -N -B -e "$1" mempool 2>/dev/null; }
serial() { sudo openssl x509 -in $TLS/fullchain.pem -noout -serial; }
up() {  # the API answers over HTTPS through nginx, trusted through the test CA (2 minutes)
  local _; for _ in $(seq 60); do
    curl -fsS -m 5 --cacert "$T/ca.pem" --resolve mempool.test:8443:127.0.0.1 \
      https://mempool.test:8443/api/v1/backend-info 2>/dev/null | grep -q gitCommit && return 0; sleep 2
  done; return 1; }

section "1. The earlier build $OV, in use"
sudo apt-get purge -y -q mempool mempool-frontend >/dev/null 2>&1; sudo rm -rf $TLS "$CA"
inst "$OB" "$OF" > "$T/old.log" 2>&1; rc=$?
t "installs" bash -c "[ $rc = 0 ] && [ \"\$(dpkg-query -W -f='\${Version}' mempool)\" = '$OV' ] && [ \"\$(dpkg-query -W -f='\${Version}' mempool-frontend)\" = '$OV' ]"
sudo sed -i -e 's/^LISTEN_HTTPS=.*/LISTEN_HTTPS=127.0.0.1:8443/' -e 's/^LISTEN_HTTP=.*/LISTEN_HTTP=127.0.0.1:8080/' \
    -e 's/^HSTS_MAX_AGE=.*/HSTS_MAX_AGE=600/' $NG
sudo install -d -m 0700 "$CA"
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=mempool-upgrade-test-ca \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
    -keyout "$CA/rootCA-key.pem" -out "$CA/rootCA.pem" >/dev/null 2>&1
sudo cat "$CA/rootCA.pem" > "$T/ca.pem"
t "setup-tls (HTTPS site, certificate from a CA)" sudo mempool-nginx setup-tls --name mempool.test --ca "$CA/rootCA.pem" --ca-key "$CA/rootCA-key.pem"
t "HTTPS: the API answers through nginx" up
q "INSERT INTO state (name, number) VALUES ('upgrade_test', 42)"
t "a row of data in the database" [ "$(q "SELECT number FROM state WHERE name = 'upgrade_test'")" = 42 ]
s0=$(serial) c0=$(sudo sha256sum /etc/mempool/mempool-config.json) n0=$(sudo sha256sum $NG)

section "2. Upgrade to $NV"
inst "$NB" "$NF" > "$T/new.log" 2>&1; rc=$?
t "both packages upgrade" bash -c "[ $rc = 0 ] && [ \"\$(dpkg-query -W -f='\${Version}' mempool)\" = '$NV' ] && [ \"\$(dpkg-query -W -f='\${Version}' mempool-frontend)\" = '$NV' ]"
t "no configuration file prompt" bash -c "! grep -q 'Configuration file' '$T/new.log'"
t "dpkg --audit clean" bash -c "[ -z \"\$(sudo dpkg --audit 2>&1)\" ]"
t "mempool-config.json and nginx.env kept" bash -c "[ \"\$(sudo sha256sum /etc/mempool/mempool-config.json)\" = '$c0' ] && [ \"\$(sudo sha256sum $NG)\" = '$n0' ]"
t "the data is still there" [ "$(q "SELECT number FROM state WHERE name = 'upgrade_test'")" = 42 ]
t "the certificate in use is kept" [ "$(serial)" = "$s0" ]
t "the site is still enabled" bash -c "[ \"\$(readlink $LINK)\" = ../sites-available/mempool ]"
t "mempool, MariaDB and nginx active" systemctl is-active --quiet mempool mariadb nginx
t "HTTPS: the API answers through nginx" up
t "the HSTS setting is kept in the site" bash -c "curl -sS -k -D - -o /dev/null --resolve mempool.test:8443:127.0.0.1 https://mempool.test:8443/ | grep -qi '^strict-transport-security: max-age=600'"
t "renew --force works with what the earlier build set up" bash -c "sudo mempool-nginx renew --force && [ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" != '$s0' ]"
t "  ...and the renewed certificate is served" up
q "DELETE FROM state WHERE name = 'upgrade_test'"

section "3. Removal after the upgrade"
sudo apt-get purge -y -q mempool-frontend > "$T/purge.log" 2>&1
t "purge of the frontend removes the certificates and the site" bash -c "! sudo test -e $TLS && ! test -e /etc/nginx/sites-available/mempool && ! test -L $LINK"
t "nginx still valid" sudo nginx -t -q
inst "$NF" > "$T/reinstall.log" 2>&1; rc=$?
t "the new frontend installs again" [ "$rc" = 0 ]

printf '\n########## %s passed, %s failed\n' "$P" "$F"
for f in "${FAILS[@]}"; do echo "  FAILED: $f"; done
[ "$F" = 0 ]
