#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Test of mempool-nginx: the plain HTTP site, HTTPS with a certificate of your own and from
# setup-tls (a throw-away CA, also intermediates with the root key offline), renewal and its
# timer, the certificate layout and renewal failures that must keep the pair in use, foreign
# site files, the move from the site that earlier versions shipped as a configuration file,
# and purge.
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
[ "$(id -u)" = 0 ] || t "without sudo: says to run as root" bash -c "! /usr/sbin/mempool-nginx status > '$T/nonroot.log' 2>&1 && grep -q 'run as root: sudo mempool-nginx status' '$T/nonroot.log'"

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
c=(curl -fsS -k -m 5 --resolve mempool.test:8443:127.0.0.1)
# (nginx's reload is asynchronous: the old workers answer for a moment)
t "HTTPS: the web interface" bash -c "for _ in 1 2 3 4 5 6; do ${c[*]} https://mempool.test:8443/ | grep -qi '<html' && exit 0; sleep 1; done; exit 1"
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
# our site file, but the enabled link points to another site of the administrator's
OTHER=/etc/nginx/sites-available/mempool-mine
echo "# the administrator's own mempool site" | sudo tee $OTHER >/dev/null
sudo ln -sfn ../sites-available/mempool-mine $LINK
t "enable refuses a link to another site, link unchanged" bash -c "! sudo mempool-nginx enable 2> '$T/fl.log' && grep -q 'points to ../sites-available/mempool-mine' '$T/fl.log' && [ \"\$(readlink $LINK)\" = ../sites-available/mempool-mine ]"
t "disable leaves a link to another site alone" bash -c "! sudo mempool-nginx disable && [ \"\$(readlink $LINK)\" = ../sites-available/mempool-mine ]"
t "status says that link is not managed" bash -c "sudo mempool-nginx status | grep -q '^not managed: $LINK points to ../sites-available/mempool-mine'"
inst --reinstall "$FE" >/dev/null 2>&1
t "an upgrade leaves that link alone (nginx -t valid)" bash -c "sudo nginx -t -q && [ \"\$(readlink $LINK)\" = ../sites-available/mempool-mine ]"
sudo ln -sfn ../sites-available/mempool $LINK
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
t "a client trusting only the CA connects (no -k)" bash -c "for _ in 1 2 3 4 5 6; do ${cc[*]} https://mempool.test:8443$API | grep -q gitCommit && exit 0; sleep 1; done; exit 1"
t "certificate: issued by the CA, for mempool.test, server auth" bash -c "sudo openssl verify -CAfile $CA/rootCA.pem $TLS/fullchain.pem && sudo openssl x509 -in $TLS/fullchain.pem -noout -checkhost mempool.test | grep -q 'does match' && sudo openssl x509 -in $TLS/fullchain.pem -noout -ext extendedKeyUsage | grep -q 'Server Authentication'"
t "key and renewal settings root-only" bash -c "[ \"\$(sudo stat -L -c %a $TLS/privkey.pem $TLS/renew.env | sort -u)\" = 600 ] && [ \"\$(sudo stat -c %a $TLS)\" = 750 ]"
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
section "3b. Certificate pair switched in one step; failures keep the pair in use"
cur() { sudo readlink $TLS/current; }
nver() { sudo find $TLS/versions -mindepth 1 -maxdepth 1 -type d | wc -l; }
t "fullchain.pem and privkey.pem are links into current/" bash -c "[ \"\$(sudo readlink $TLS/fullchain.pem)\" = current/fullchain.pem ] && [ \"\$(sudo readlink $TLS/privkey.pem)\" = current/privkey.pem ]"
t "current points to one pair in versions/" bash -c "sudo readlink $TLS/current | grep -q '^versions/' && sudo test -f $TLS/current/privkey.pem"
t "only the pair in use is kept" [ "$(nver)" = 1 ]
t "pair directory 0750 and key 0600" bash -c "[ \"\$(sudo find $TLS/versions -mindepth 1 \( -type d -o -name privkey.pem \) -printf '%m\n' | sort -u | tr '\n' ' ')\" = '600 750 ' ]"
s3=$(serial) c3=$(cur)
sudo sed -i "s|^CA_KEY=.*|CA_KEY=$CA/other-key.pem|" $TLS/renew.env
t "renew with the wrong CA key fails" bash -c "! sudo mempool-nginx renew --force"
t "  ...and the pair in use is unchanged and served" bash -c "[ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" = '$s3' ] && [ \"\$(sudo readlink $TLS/current)\" = '$c3' ] && ${cc[*]} https://mempool.test:8443/"
sudo sed -i "s|^CA_KEY=.*|CA_KEY=$CA/rootCA-key.pem|" $TLS/renew.env
echo 'this is not nginx syntax;' | sudo tee /etc/nginx/conf.d/zz-mempool-broken.conf >/dev/null
t "renew when nginx -t fails is refused" bash -c "! sudo mempool-nginx renew --force"
t "  ...the previous pair is switched back, the new one removed" bash -c "[ \"\$(sudo readlink $TLS/current)\" = '$c3' ] && [ \"\$(sudo find $TLS/versions -mindepth 1 -maxdepth 1 -type d | wc -l)\" = 1 ] && [ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" = '$s3' ]"
sudo rm -f /etc/nginx/conf.d/zz-mempool-broken.conf
t "  ...and still served once nginx is fixed" bash -c "sudo nginx -t && ${cc[*]} https://mempool.test:8443/"
t "renew refuses an unknown option" bash -c "! sudo mempool-nginx renew --forse 2>&1 | grep -q renewed && sudo mempool-nginx renew --forse 2>&1 | grep -q 'unknown option'"
t "renew refuses extra arguments" bash -c "! sudo mempool-nginx renew --force extra 2>&1 | grep -q renewed && [ \"\$(sudo readlink $TLS/current)\" = '$c3' ]"
# without openssl, enable must refuse rather than skip the certificate checks
sudo mv /usr/bin/openssl /usr/bin/openssl.mempool-test
sudo cp -p $SITE "$T/site.before"
sudo mempool-nginx enable > "$T/noossl.log" 2>&1; rc=$?
sudo mv /usr/bin/openssl.mempool-test /usr/bin/openssl
t "enable without openssl refuses clearly" bash -c "[ $rc != 0 ] && grep -q 'openssl is needed' '$T/noossl.log'"
t "  ...and leaves the site unchanged" sudo cmp -s "$T/site.before" $SITE
sudo flock $TLS/.lock sleep 6 & lp=$!; sleep 1
t "a second renewal while one runs is refused (lock)" bash -c "! sudo mempool-nginx renew --force 2>&1 | grep -q renewed && [ \"\$(sudo readlink $TLS/current)\" = '$c3' ]"
wait $lp
sudo install -d -m 0750 $TLS/versions/.new.crashed; sudo ln -sfn versions/nowhere $TLS/current.tmp
t "renew after an interrupted run succeeds" sudo mempool-nginx renew --force
t "  ...leftovers cleaned, one pair, served" bash -c "! sudo test -e $TLS/versions/.new.crashed && ! sudo test -L $TLS/current.tmp && [ \"\$(sudo find $TLS/versions -mindepth 1 -maxdepth 1 -type d | wc -l)\" = 1 ] && sleep 2 && ${cc[*]} https://mempool.test:8443/"
# plain files as older package versions wrote them
sudo cp -L $TLS/fullchain.pem "$T/flat-cert"; sudo cp -L $TLS/privkey.pem "$T/flat-key"
sudo rm -rf $TLS/fullchain.pem $TLS/privkey.pem $TLS/current $TLS/versions
sudo install -m 0644 "$T/flat-cert" $TLS/fullchain.pem; sudo install -m 0600 "$T/flat-key" $TLS/privkey.pem; sudo rm -f "$T/flat-key"
t "the old flat layout still serves" bash -c "sudo mempool-nginx enable && sleep 2 && ${cc[*]} https://mempool.test:8443/"
inst --reinstall "$FE" >/dev/null 2>&1
t "the package upgrade leaves the flat files as they are" bash -c "! sudo test -L $TLS/fullchain.pem && ! sudo test -e $TLS/versions && sleep 2 && ${cc[*]} https://mempool.test:8443/"
s4=$(serial)
t "renew moves the flat files into the new layout" bash -c "sudo mempool-nginx renew --force && [ \"\$(sudo readlink $TLS/fullchain.pem)\" = current/fullchain.pem ] && [ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" != '$s4' ] && [ \"\$(sudo find $TLS/versions -mindepth 1 -maxdepth 1 -type d | wc -l)\" = 1 ]"
sleep 2
t "  ...and the renewed pair is served" "${cc[@]}" https://mempool.test:8443/

section "3c. Intermediate CA (root key offline)"
ica() {  # ica NAME ISSUER [PATHLEN]: an intermediate CA signed by ISSUER
    printf '%s\n' "basicConstraints=critical,CA:TRUE${3:+,pathlen:$3}" "keyUsage=critical,keyCertSign,cRLSign" > "$T/ica.cnf"
    sudo openssl req -new -newkey rsa:2048 -nodes -subj "/CN=$1" -keyout $CA/$1-key.pem -out "$T/$1.csr" >/dev/null 2>&1
    sudo openssl x509 -req -in "$T/$1.csr" -CA $CA/$2.pem -CAkey $CA/$2-key.pem -set_serial 0x$RANDOM$RANDOM \
        -days 3000 -sha256 -extfile "$T/ica.cnf" -out $CA/$1.pem >/dev/null 2>&1
}
ica mempool-int rootCA 0
sudo mv $CA/rootCA-key.pem $CA/offline-root-key.pem
s5=$(serial)
t "an intermediate without --root is refused, pair unchanged" bash -c "! sudo mempool-nginx setup-tls --name mempool.test --ca $CA/mempool-int.pem --ca-key $CA/mempool-int-key.pem 2>&1 | grep -q issued && [ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" = '$s5' ]"
t "--root that is not the intermediate's root is refused" bash -c "! sudo mempool-nginx setup-tls --name mempool.test --ca $CA/mempool-int.pem --ca-key $CA/mempool-int-key.pem --root $CA/leaf.pem && [ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" = '$s5' ]"
st --name mempool.test --ca $CA/mempool-int.pem --ca-key $CA/mempool-int-key.pem --root $CA/rootCA.pem; rc=$?
t "setup-tls from an intermediate, root key offline" [ "$rc" = 0 ]
t "renew.env records the root" sudo grep -qx "ROOT=$CA/rootCA.pem" $TLS/renew.env
t "served chain: certificate + intermediate" bash -c "[ \"\$(sudo grep -c 'BEGIN CERTIFICATE' $TLS/current/fullchain.pem)\" = 2 ]"
t "a client trusting only the root connects" bash -c "for _ in 1 2 3 4 5; do ${cc[*]} https://mempool.test:8443/ >/dev/null && exit 0; sleep 1; done; exit 1"
t "renewal from the intermediate (root key still offline)" bash -c "sudo mempool-nginx renew --force && sleep 2 && ${cc[*]} https://mempool.test:8443/"
sudo mv $CA/offline-root-key.pem $CA/rootCA-key.pem
ica mempool-int1 rootCA 1; ica mempool-int2 mempool-int1 0
t "a CA not issued by --chain is refused" bash -c "! sudo mempool-nginx setup-tls --name mempool.test --ca $CA/mempool-int2.pem --ca-key $CA/mempool-int2-key.pem --root $CA/rootCA.pem --chain $CA/mempool-int.pem"
st --name mempool.test --ca $CA/mempool-int2.pem --ca-key $CA/mempool-int2-key.pem --root $CA/rootCA.pem --chain $CA/mempool-int1.pem; rc=$?
t "setup-tls from a second-level intermediate with --chain" bash -c "[ $rc = 0 ] && [ \"\$(sudo grep -c 'BEGIN CERTIFICATE' $TLS/current/fullchain.pem)\" = 3 ] && sleep 2 && ${cc[*]} https://mempool.test:8443/"
t "renew.env records the chain" sudo grep -qx "CHAIN=$CA/mempool-int1.pem" $TLS/renew.env
t "status shows days left and the pair in use" bash -c "sudo mempool-nginx status > '$T/status3' && grep -q 'days left' '$T/status3' && grep -q 'pair in use: $TLS/versions/' '$T/status3'"
# a root that may sign only server certificates (pathlen:0, as mkcert makes its root): an
# intermediate under it is rejected by every device, so setup-tls must refuse it
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=mempool-root-pathlen0 \
    -addext basicConstraints=critical,CA:TRUE,pathlen:0 -addext keyUsage=critical,keyCertSign,cRLSign \
    -keyout $CA/root0-key.pem -out $CA/root0.pem >/dev/null 2>&1
ica mempool-int0 root0 0
s6=$(serial) c6=$(cur)
sudo mempool-nginx setup-tls --name mempool.test --ca $CA/mempool-int0.pem --ca-key $CA/mempool-int0-key.pem --root $CA/root0.pem > "$T/p0.log" 2>&1; rc=$?
t "an intermediate under a pathlen:0 root is refused (path length)" bash -c "[ $rc != 0 ] && grep -q 'path length constraint exceeded' '$T/p0.log'"
t "  ...and the pair in use is unchanged and served" bash -c "[ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" = '$s6' ] && [ \"\$(sudo readlink $TLS/current)\" = '$c6' ] && [ \"\$(sudo find $TLS/versions -mindepth 1 -maxdepth 1 -type d | wc -l)\" = 1 ] && ${cc[*]} https://mempool.test:8443/"
t "a root given as --ca with a different --root is refused" bash -c "! sudo mempool-nginx setup-tls --name mempool.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem --root $CA/root0.pem"
sudo sed -i '/^ROOT=/d' $TLS/renew.env
t "renewal from an intermediate without ROOT in renew.env is refused" bash -c "! sudo mempool-nginx renew --force 2>&1 | grep -q renewed && [ \"\$(sudo readlink $TLS/current)\" = '$c6' ]"
st --name mempool.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem
t "back to the root CA: chain is the certificate alone, ROOT empty" bash -c "[ \"\$(sudo grep -c 'BEGIN CERTIFICATE' $TLS/current/fullchain.pem)\" = 1 ] && sudo grep -qx 'ROOT=' $TLS/renew.env"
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
sudo ln -sfn ../sites-available/mempool-mine $LINK; sudo systemctl reload nginx
sudo apt-get purge -y -q mempool-frontend > "$T/purge3.log" 2>&1
t "purge removes its site but not a link to another site" bash -c "! test -e $SITE && [ \"\$(readlink $LINK)\" = ../sites-available/mempool-mine ] && sudo nginx -t -q"
sudo rm -f $LINK $OTHER; sudo systemctl reload nginx
inst "$FE" >/dev/null 2>&1
t "installed again: plain HTTP on 4080" bash -c "sleep 2; [ \"\$(code /)\" = 200 ]"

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
