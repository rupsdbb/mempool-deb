#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Test of mempool-nginx: the plain HTTP site, HTTPS with a certificate of your own and from
# setup-tls (a throw-away CA), renewal and its timer, foreign site files, the move from the
# site that earlier versions shipped as a configuration file, and purge.
# TEST MACHINE ONLY: it reinstalls and purges mempool-frontend and changes
# /etc/mempool/nginx.env and the nginx configuration. Run it after tests/package-test.sh, with
# mempool installed and running.
#
#   tests/nginx-test.sh <dir with mempool-frontend_*.deb> [<mempool-frontend .deb before mempool-nginx>]
#
# The second package, an earlier build whose site was a configuration file, enables the
# section about the move from it. Needs: sudo without a password, curl, openssl.
set -u
DIR=$(readlink -f "${1:?usage: $0 <dir with mempool-frontend_*.deb> [<older mempool-frontend .deb>]}")
OLD=${2:+$(readlink -f "$2")}
P=0 F=0 FAILS=()
pass() { echo "PASS: $*"; P=$((P + 1)); }
fail() { echo "FAIL: $*"; F=$((F + 1)); FAILS+=("$*"); }
t() { local what=$1; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }
section() { printf '\n########## %s\n' "$*"; }
inst() { sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -q --allow-downgrades \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"; }
code() { curl -s -o /dev/null -w '%{http_code}' -m 5 "http://127.0.0.1:${2:-4080}$1"; }
export -f code
FE=$(ls -1 "$DIR"/mempool-frontend_*_all.deb | sort -V | tail -1)
[ -f "$FE" ] || { echo "no mempool-frontend .deb in $DIR" >&2; exit 2; }
T=$(mktemp -d); trap 'sudo rm -rf "$T"' EXIT
NG=/etc/mempool/nginx.env
TLS=/etc/mempool/tls
CA=/root/mempool-test-ca
SITE=/etc/nginx/sites-available/mempool
LINK=/etc/nginx/sites-enabled/mempool
API=/api/v1/backend-info
ours() { sudo head -n 1 $SITE 2>/dev/null | grep -qF '# Written by mempool-nginx'; }
export -f ours; export SITE LINK

section "1. Installation: plain HTTP"
sudo apt-get install -y -q curl openssl >/dev/null 2>&1
sudo systemctl disable --now mempool-tls-renew.timer >/dev/null 2>&1
sudo rm -f /etc/systemd/system/timers.target.wants/mempool-tls-renew.timer
sudo rm -rf $TLS $CA; sudo rm -f $NG
inst --reinstall "$FE" > "$T/install.log" 2>&1; rc=$?
t "apt installs mempool-frontend" [ "$rc" = 0 ]
t "nginx.env written again by postinst" sudo test -f $NG
t "renewal timer installed but not enabled" bash -c "systemctl cat mempool-tls-renew.timer && ! systemctl is-enabled mempool-tls-renew.timer"
t "manual page installed" man -w 8 mempool-nginx
t "IPv6 listen values only on a machine with IPv6" bash -c "if [ -e /proc/net/if_inet6 ]; then grep -qx 'LISTEN_HTTP=4080,\[::\]:4080' $NG; else grep -qx 'LISTEN_HTTP=4080' $NG; fi"
t "the site is enabled and plain HTTP" bash -c "ours && [ -L $LINK ] && ! grep -q ssl $SITE"
t "web interface on 4080" [ "$(code /)" = 200 ]
t "API on 4080" bash -c "curl -fsS -m 5 http://127.0.0.1:4080$API | grep -q gitCommit"
t "status reports plain HTTP" bash -c "sudo mempool-nginx status | grep -q '^plain HTTP: http://'"
t "render prints the site without changing it" bash -c "[ \"\$(sudo mempool-nginx render)\" = \"\$(cat $SITE)\" ]"
t "without sudo: says to run as root" bash -c "! /usr/sbin/mempool-nginx status > '$T/nonroot.log' 2>&1 && grep -q 'run as root: sudo mempool-nginx status' '$T/nonroot.log'"

section "2. HTTPS with a certificate of your own"
sudo cp -p $NG "$T/nginx.env.orig"
sudo sed -i -e 's/^SERVER_NAME=.*/SERVER_NAME=mempool.test/' -e 's/^LISTEN_HTTPS=.*/LISTEN_HTTPS=127.0.0.1:8443/' \
    -e 's/^LISTEN_HTTP=.*/LISTEN_HTTP=127.0.0.1:8080/' -e "s|^TLS_CERT=.*|TLS_CERT=$TLS/fullchain.pem|" \
    -e "s|^TLS_KEY=.*|TLS_KEY=$TLS/privkey.pem|" $NG
sudo cp -p $SITE "$T/site.http"
t "enable refuses without a certificate, site unchanged" bash -c "! sudo mempool-nginx enable && sudo cmp -s $SITE '$T/site.http' && [ -L $LINK ]"
sudo install -d -m 0750 $TLS
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 90 -subj /CN=other.test -addext subjectAltName=DNS:other.test \
    -keyout $TLS/privkey.pem -out $TLS/fullchain.pem >/dev/null 2>&1
t "enable refuses a certificate for another name" bash -c "! sudo mempool-nginx enable && sudo cmp -s $SITE '$T/site.http'"
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 90 -subj /CN=mempool.test -addext subjectAltName=DNS:mempool.test \
    -keyout $TLS/privkey.pem -out $TLS/fullchain.pem >/dev/null 2>&1
sudo mempool-nginx enable > "$T/enable.log" 2>&1; rc=$?
t "enable with a matching certificate" [ "$rc" = 0 ]
t "enable says the HTTPS address" grep -q 'enabled https://mempool.test:8443/' "$T/enable.log"
sleep 2
c=(curl -fsS -k -m 5 --resolve mempool.test:8443:127.0.0.1)
t "HTTPS: the web interface" bash -c "${c[*]} https://mempool.test:8443/ | grep -qi '<html'"
t "HTTPS: a language page" bash -c "[ \"\$(curl -s -k -o /dev/null -w '%{http_code}' --resolve mempool.test:8443:127.0.0.1 https://mempool.test:8443/de/)\" = 200 ]"
t "HTTPS: the API reaches the backend" bash -c "${c[*]} https://mempool.test:8443$API | grep -q gitCommit"
t "HTTPS: the WebSocket reaches the backend (101)" bash -c "curl -sS -k -m 5 -o /dev/null -w '%{http_code}' --http1.1 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' --resolve mempool.test:8443:127.0.0.1 https://mempool.test:8443/api/v1/ws | grep -qx 101"
t "HTTPS: /api/v1/services stays 404" bash -c "[ \"\$(curl -s -k -o /dev/null -w '%{http_code}' --resolve mempool.test:8443:127.0.0.1 https://mempool.test:8443/api/v1/services/x)\" = 404 ]"
t "HSTS header on pages and API" bash -c "for u in / $API; do curl -sS -k -D - -o /dev/null --resolve mempool.test:8443:127.0.0.1 https://mempool.test:8443\$u | grep -qi '^strict-transport-security: max-age=31536000' || exit 1; done"
t "upstream's Cache-Control header still sent" bash -c "curl -sS -k -D - -o /dev/null --resolve mempool.test:8443:127.0.0.1 https://mempool.test:8443/ | grep -qi '^cache-control: public, no-transform'"
t "HTTP redirects to HTTPS, with the port" bash -c "curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' --resolve mempool.test:8080:127.0.0.1 http://mempool.test:8080/tx/x | grep -qx '301 https://mempool.test:8443/tx/x'"
t "port 4080 no longer serves" bash -c "[ \"\$(code /)\" = 000 ]"
cp_site=$(sudo cat $SITE); export cp_site
sudo sed -i 's/^HSTS_MAX_AGE=.*/HSTS_MAX_AGE=a year/' $NG
t "invalid settings refused, site unchanged" bash -c "! sudo mempool-nginx enable && [ \"\$(sudo cat $SITE)\" = \"\$cp_site\" ]"
sudo sed -i 's/^HSTS_MAX_AGE=.*/HSTS_MAX_AGE=31536000/' $NG
inst --reinstall "$FE" >/dev/null 2>&1
t "reinstall keeps the HTTPS site enabled and working" bash -c "sleep 2; ${c[*]} https://mempool.test:8443$API | grep -q gitCommit"
t "status reports HTTPS and no renewal" bash -c "sudo mempool-nginx status > '$T/status' && grep -q '^enabled' '$T/status' && grep -q '^HTTPS: https://mempool.test:8443/' '$T/status' && grep -q 'renewal: none' '$T/status'"
sudo mempool-nginx disable >/dev/null 2>&1
t "disable removes the link and the site stops answering" bash -c "! test -e $LINK && for i in \$(seq 10); do curl -fsS -k -m 3 --resolve mempool.test:8443:127.0.0.1 https://mempool.test:8443/ >/dev/null 2>&1 || exit 0; sleep 1; done; exit 1"
inst --reinstall "$FE" >/dev/null 2>&1
t "an upgrade keeps it disabled" bash -c "! test -e $LINK"
sudo mempool-nginx enable >/dev/null 2>&1
sudo mv $SITE "$T/ours"; echo "# someone else's" | sudo tee $SITE >/dev/null
t "enable refuses to overwrite a foreign site file" bash -c "! sudo mempool-nginx enable && sudo grep -qx \"# someone else's\" $SITE"
t "disable leaves a foreign site's link alone" bash -c "! sudo mempool-nginx disable && [ -L $LINK ]"
t "status says it is not managed" bash -c "sudo mempool-nginx status | grep -q '^not managed'"
sudo mv -f "$T/ours" $SITE
sudo mempool-nginx disable >/dev/null 2>&1
sudo rm -rf $TLS   # test certificate (purge leaves files it did not create)
sudo sed -i -e 's/^SERVER_NAME=.*/SERVER_NAME=/' -e 's/^TLS_CERT=.*/TLS_CERT=/' -e 's/^TLS_KEY=.*/TLS_KEY=/' $NG

section "3. setup-tls from your own CA, renewal (manual by default, --timer)"
# A throw-away CA under /root, like mkcert's CAROOT in a home directory (the renewal service
# reads it through ProtectHome=read-only).
sudo rm -rf $CA; sudo install -d -m 0700 $CA
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=mempool-test-ca \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
    -keyout $CA/rootCA-key.pem -out $CA/rootCA.pem >/dev/null 2>&1
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=not-a-ca \
    -addext basicConstraints=critical,CA:FALSE -keyout $CA/leaf-key.pem -out $CA/leaf.pem >/dev/null 2>&1
sudo openssl genpkey -algorithm RSA -out $CA/other-key.pem >/dev/null 2>&1
sudo cat $CA/rootCA.pem > "$T/ca.pem"
st() { sudo mempool-nginx setup-tls "$@" > "$T/st.log" 2>&1; }
serial() { sudo openssl x509 -in $TLS/fullchain.pem -noout -serial; }
cc=(curl -fsS -m 5 --cacert "$T/ca.pem" --resolve mempool.test:8443:127.0.0.1)
t "without --name or SERVER_NAME: asks for --name" bash -c "sudo mempool-nginx setup-tls --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem 2>&1 | grep -q -- '--name'; ! sudo test -e $TLS/fullchain.pem"
t "refuses a certificate that is not a CA" bash -c "! sudo mempool-nginx setup-tls --name mempool.test --ca $CA/leaf.pem --ca-key $CA/leaf-key.pem; ! sudo test -e $TLS/fullchain.pem"
t "refuses a key that is not the CA's" bash -c "! sudo mempool-nginx setup-tls --name mempool.test --ca $CA/rootCA.pem --ca-key $CA/other-key.pem; ! sudo test -e $TLS/fullchain.pem"
sudo install -d -m 0750 $TLS; echo mine | sudo tee $TLS/fullchain.pem >/dev/null
t "refuses to replace a certificate it did not issue" bash -c "! sudo mempool-nginx setup-tls --name mempool.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem && sudo grep -qx mine $TLS/fullchain.pem"
sudo rm -rf $TLS
sudo sed -i 's|^TLS_CERT=.*|TLS_CERT=/etc/ssl/elsewhere.pem|' $NG
t "refuses while TLS_CERT points to your own certificate" bash -c "! sudo mempool-nginx setup-tls --name mempool.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem"
sudo sed -i 's|^TLS_CERT=.*|TLS_CERT=|' $NG
sudo mv $SITE "$T/ours"; echo "# someone else's" | sudo tee $SITE >/dev/null
t "refuses before issuing anything while the site file is foreign" bash -c "! sudo mempool-nginx setup-tls --name mempool.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem && ! sudo test -e $TLS/fullchain.pem"
sudo mv -f "$T/ours" $SITE
st --name mempool.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem; rc=$?
t "setup-tls issues and enables" [ "$rc" = 0 ]
t "setup-tls wrote SERVER_NAME, TLS_CERT and TLS_KEY" bash -c "sudo grep -qx 'SERVER_NAME=mempool.test' $NG && sudo grep -qx 'TLS_CERT=$TLS/fullchain.pem' $NG && sudo grep -qx 'TLS_KEY=$TLS/privkey.pem' $NG"
sleep 2
t "a client trusting only the CA connects (no -k)" bash -c "${cc[*]} https://mempool.test:8443$API | grep -q gitCommit"
t "certificate: issued by the CA, for mempool.test, server auth" bash -c "sudo openssl verify -CAfile $CA/rootCA.pem $TLS/fullchain.pem && sudo openssl x509 -in $TLS/fullchain.pem -noout -checkhost mempool.test | grep -q 'does match' && sudo openssl x509 -in $TLS/fullchain.pem -noout -ext extendedKeyUsage | grep -q 'Server Authentication'"
t "key and renewal settings root-only" bash -c "[ \"\$(sudo stat -c %a $TLS/privkey.pem $TLS/renew.env | sort -u)\" = 600 ] && [ \"\$(sudo stat -c %a $TLS)\" = 750 ]"
t "the mempool and www-data users cannot read the key" bash -c "! sudo -u mempool cat $TLS/privkey.pem && ! sudo -u www-data cat $TLS/privkey.pem"
t "the CA key was not copied" bash -c "! sudo grep -rl 'PRIVATE KEY' $TLS | grep -v privkey.pem"
t "renewal timer stays off by default" bash -c "! systemctl is-enabled mempool-tls-renew.timer"
t "status says renewal is manual" bash -c "sudo mempool-nginx status | grep -q '^renewal: manual'"
s0=$(serial)
t "manual renew when not due: unchanged" bash -c "sudo mempool-nginx renew && [ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" = '$s0' ]"
t "manual renew --force reissues, still trusted" bash -c "sudo mempool-nginx renew --force && [ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" != '$s0' ] && sleep 2 && ${cc[*]} https://mempool.test:8443/"
st --name 127.0.0.1 --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem; rc=$?
t "setup-tls for an IPv4 address" [ "$rc" = 0 ]
sleep 2   # (nginx's reload is asynchronous: the old workers answer for a moment)
t "an IP-address certificate is trusted for that address" bash -c "curl -fsS -m 5 --cacert '$T/ca.pem' https://127.0.0.1:8443$API | grep -q gitCommit"
st --name mempool.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem --timer; rc=$?
t "setup-tls --timer (back to mempool.test)" [ "$rc" = 0 ]
t "renewal timer enabled and active with --timer" bash -c "systemctl is-enabled mempool-tls-renew.timer && systemctl is-active mempool-tls-renew.timer"
t "status says renewal is automatic, from the CA" bash -c "sudo mempool-nginx status | grep -q 'renewal: automatic (mempool-tls-renew.timer), from $CA/rootCA.pem'"
s1=$(serial)
sudo systemctl start mempool-tls-renew.service
t "renewal when not due: certificate unchanged" bash -c "[ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" = '$s1' ]"
sudo sed -i 's/^RENEW_BEFORE=.*/RENEW_BEFORE=400/' $TLS/renew.env
sudo systemctl start mempool-tls-renew.service; rc=$?
t "renewal service (sandboxed) reissues when due" bash -c "[ $rc = 0 ] && [ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" != '$s1' ]"
sleep 2
t "the renewed certificate is served and trusted" bash -c "${cc[*]} https://mempool.test:8443/ | grep -qi '<html'"
s2=$(serial)
sudo mv $CA/rootCA-key.pem $CA/moved-key.pem
sudo systemctl start mempool-tls-renew.service 2>/dev/null; rc=$?
t "renewal fails visibly when the CA key is gone" [ "$rc" != 0 ]
t "status warns about the unreadable CA key" bash -c "sudo mempool-nginx status | grep -q 'WARNING: the CA key'"
t "after the failed renewal the old certificate still serves" bash -c "[ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" = '$s2' ] && ${cc[*]} https://mempool.test:8443/"
sudo mv $CA/moved-key.pem $CA/rootCA-key.pem; sudo systemctl reset-failed mempool-tls-renew.service 2>/dev/null
sudo sed -i 's/^RENEW_BEFORE=.*/RENEW_BEFORE=30/' $TLS/renew.env
inst --reinstall "$FE" >/dev/null 2>&1
t "reinstall keeps the certificate, the site and the timer" bash -c "sleep 2; ${cc[*]} https://mempool.test:8443/ && systemctl is-enabled mempool-tls-renew.timer"

section "4. Purge, then reinstall"
sudo apt-get purge -y -q mempool-frontend > "$T/purge.log" 2>&1
t "purge removes the certificates setup-tls issued" bash -c "! sudo test -e $TLS"
t "purge removes nginx.env" bash -c "! sudo test -e $NG"
t "purge leaves no renewal timer enabled" bash -c "! test -L /etc/systemd/system/timers.target.wants/mempool-tls-renew.timer"
t "purge removes the nginx site and its link" bash -c "! test -e $SITE && ! test -L $LINK"
t "nginx still valid after the purge" sudo nginx -t -q
inst "$FE" > "$T/reinstall.log" 2>&1; rc=$?
t "reinstall after the purge" [ "$rc" = 0 ]
t "a fresh nginx.env again, plain HTTP on 4080" bash -c "sudo grep -qx 'TLS_CERT=' $NG && sleep 2 && [ \"\$(code /)\" = 200 ]"

if [ -n "$OLD" ]; then
    section "5. From the site that was a configuration file ($(dpkg-deb -f "$OLD" Version))"
    sudo apt-get purge -y -q mempool-frontend >/dev/null 2>&1
    inst "$OLD" > "$T/old.log" 2>&1
    t "the earlier package ships the site as a configuration file" bash -c "dpkg-query -W -f='\${Conffiles}' mempool-frontend | grep -q sites-available/mempool"
    inst "$FE" > "$T/up1.log" 2>&1; rc=$?
    t "upgrade from an unchanged site" [ "$rc" = 0 ]
    t "the site is now mempool-nginx's, enabled, and serves 4080" bash -c "ours && [ -L $LINK ] && sleep 2 && [ \"\$(code /)\" = 200 ]"
    t "nginx.env written" sudo test -f $NG
    t "setup-tls works on the moved site" bash -c "sudo mempool-nginx setup-tls --name mempool.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem && sleep 2 && ${cc[*]/8443/443} https://mempool.test/ >/dev/null"
    sudo apt-get purge -y -q mempool-frontend >/dev/null 2>&1
    inst "$OLD" > "$T/old.log" 2>&1
    sudo rm /etc/nginx/sites-enabled/mempool; sudo systemctl reload nginx
    inst "$FE" > "$T/up2.log" 2>&1
    t "an unchanged but disabled site: replaced, stays disabled" bash -c "! test -e $SITE && ! test -L $LINK"
    sudo apt-get purge -y -q mempool-frontend >/dev/null 2>&1
    inst "$OLD" > "$T/old.log" 2>&1
    sudo sed -i '1i # my own TLS site' $SITE; sudo systemctl reload nginx
    sudo cp -p $SITE "$T/own"
    inst "$FE" > "$T/up3.log" 2>&1; rc=$?
    t "upgrade from a changed site" [ "$rc" = 0 ]
    t "the changed site is kept as it is, still enabled" bash -c "sudo cmp -s $SITE '$T/own' && [ -L $LINK ] && [ \"\$(code /)\" = 200 ]"
    t "and the upgrade says so" grep -q 'is your own (changed) site: kept as it is' "$T/up3.log"
    inst --reinstall "$FE" > "$T/up4.log" 2>&1
    t "it says so once only" bash -c "! grep -q 'is your own' '$T/up4.log'"
    t "mempool-nginx enable refuses to overwrite it" bash -c "! sudo mempool-nginx enable && sudo cmp -s $SITE '$T/own'"
    sudo apt-get purge -y -q mempool-frontend > "$T/purge2.log" 2>&1
    t "purge: dpkg removes the old configuration file, the package its link; nginx valid" bash -c "! test -e $SITE && ! test -L $LINK && sudo nginx -t -q"
    inst "$FE" >/dev/null 2>&1
    t "fresh installation again: plain HTTP on 4080" bash -c "sleep 2; [ \"\$(code /)\" = 200 ]"
fi
sudo rm -rf $CA

printf '\n########## %s passed, %s failed\n' "$P" "$F"
for f in "${FAILS[@]}"; do echo "  FAILED: $f"; done
[ "$F" = 0 ]
