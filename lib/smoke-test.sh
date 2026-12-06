#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Functional checks of a staged package tree, run by the build before packaging.
#
#   smoke-test.sh backend  <staging-root> <short-commit>
#   smoke-test.sh frontend <staging-root> <short-commit>
#
# backend:  every ELF object resolves its libraries; the bundled node runs; the Rust
#           block-template module loads; the backend starts (in a network namespace with only
#           loopback, without database or Bitcoin node) and answers /api/v1/backend-info with
#           this commit.
# frontend: the English and other language builds, the runtime-configuration link and the
#           downloaded assets are present, and the nginx site file is complete.
set -euo pipefail

part=$1 st=$2 short=$3
fail() { echo "SMOKE TEST FAILED: $*" >&2; exit 1; }
ok() { echo "  ok: $*"; }

if [ "$part" = backend ]; then
  O=$st/opt/mempool
  NODE=$O/runtime/node/bin/node
  while IFS= read -r f; do
    if ldd "$f" 2>/dev/null | grep -q 'not found'; then fail "$f: $(ldd "$f" | grep 'not found' | head -3)"; fi
  done < <(find "$O" -type f -exec file {} + | grep -E ': +ELF' | cut -d: -f1)
  ok "all ELF objects resolve their libraries"
  "$NODE" --version >/dev/null || fail "node does not run"
  ok "node $("$NODE" --version)"
  "$NODE" -e '
    const g = require(process.argv[1]);
    if (typeof g.GbtGenerator !== "function") { console.error("exports:", Object.keys(g)); process.exit(1); }' \
    "$O/backend/node_modules/rust-gbt" || fail "rust-gbt does not load"
  ok "rust-gbt loads (GbtGenerator)"

  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
  port=18999
  jq --argjson port "$port" --arg cache "$tmp/cache" '
      .MEMPOOL.HTTP_PORT = $port | .MEMPOOL.BACKEND = "none" | .MEMPOOL.CACHE_DIR = $cache
    | .MEMPOOL.CACHE_ENABLED = false | .MEMPOOL.AUTOMATIC_POOLS_UPDATE = false
    | .MEMPOOL.STDOUT_LOG_MIN_PRIORITY = "info"
    | .CORE_RPC.HOST = "127.0.0.1" | .CORE_RPC.PORT = 1 | .CORE_RPC.TIMEOUT = 2000
    | .DATABASE.ENABLED = false | .SYSLOG.ENABLED = false | .STATISTICS.ENABLED = false
    | .FIAT_PRICE.ENABLED = false' "$st/usr/share/mempool/mempool-config.sample.json" > "$tmp/config.json"
  mkdir -p "$tmp/cache"
  # Only loopback: the backend cannot reach the internet during the test.
  unshare -rn bash -c '
    ip link set lo up
    cd "$1"
    MEMPOOL_CONFIG_FILE=$2/config.json NODE_ENV=production timeout 120 "$3" "$4" > "$2/backend.log" 2>&1 &
    pid=$!
    for i in $(seq 1 90); do
      if curl -fsS -m 3 "http://127.0.0.1:$5/api/v1/backend-info" > "$2/info.json" 2>/dev/null; then
        kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; exit 0
      fi
      kill -0 "$pid" 2>/dev/null || { wait "$pid"; echo "backend exited with $?" >&2; exit 1; }
      sleep 1
    done
    kill "$pid" 2>/dev/null; exit 1' bash "$tmp" "$tmp" "$NODE" "$O/backend/index.js" "$port" \
    || { tail -30 "$tmp/backend.log" >&2; fail "the backend did not answer /api/v1/backend-info"; }
  commit=$(jq -r .gitCommit "$tmp/info.json")
  [ "$commit" = "$short" ] || fail "backend-info reports commit '$commit', expected $short"
  ok "backend starts and answers backend-info: $(jq -c . "$tmp/info.json")"
  exit 0
fi

if [ "$part" = frontend ]; then
  W=$st/opt/mempool/frontend/browser
  [ -f "$W/en-US/index.html" ] || fail "no en-US/index.html"
  n=$(find "$W" -mindepth 2 -maxdepth 2 -name index.html | wc -l)
  [ "$n" -ge 10 ] || fail "only $n language builds"
  ok "$n language builds"
  [ "$(readlink "$W/resources/config.js")" = /var/lib/mempool-frontend/config.js ] || fail "resources/config.js is not the runtime-configuration link"
  grep -q 'resources/config.js' "$W/en-US/index.html" || fail "index.html does not load resources/config.js"
  ok "runtime configuration link"
  logos=$(find "$W/resources/mining-pools" -type f | wc -l)
  [ "$logos" -ge 20 ] || fail "only $logos mining pool logos"
  ok "$logos mining pool logos"
  # The nginx site, as mempool-nginx renders it from the template: plain HTTP (the default
  # settings) and HTTPS with a redirect.
  tpl=$st/usr/share/mempool-frontend/nginx-site.conf.in
  head -n 1 "$tpl" | grep -qF '# Written by mempool-nginx (mempool-frontend package)' || fail "the site template does not start with mempool-nginx's mark"
  grep -q '^map \$cookie_lang \$lang' "$tpl" || fail "nginx site has no \$lang map"
  grep -q 'proxy_pass http://127.0.0.1:8999' "$tpl" || fail "nginx site does not proxy to the backend"
  ! grep -E '^[[:space:]]*proxy_pass' "$tpl" | grep -vqE 'proxy_pass[[:space:]]+http://127\.0\.0\.1:' \
    || fail "nginx site passes requests to a host other than this machine"
  [ "$(grep -c '{' "$tpl")" = "$(grep -c '}' "$tpl")" ] || fail "nginx site has unbalanced braces"
  n=$(mktemp -d); mkdir -p "$n/logs" "$n/tmp"
  sed -e "s#^SETTINGS=.*#SETTINGS=$n/nginx.env#" -e "s#^TEMPLATE=.*#TEMPLATE=$tpl#" \
    "$st/usr/sbin/mempool-nginx" > "$n/mempool-nginx"
  cp "$st/usr/share/mempool-frontend/nginx.env" "$n/nginx.env"
  grep -qx 'LISTEN_HTTP=[0-9]*' "$n/nginx.env" && grep -qx 'TLS_CERT=' "$n/nginx.env" || fail "default nginx.env is not plain HTTP on one port"
  bash "$n/mempool-nginx" render > "$n/site-http" || fail "mempool-nginx cannot render the site from the default settings"
  ! grep -qE 'ssl|%[A-Z_]+%' "$n/site-http" || fail "the plain HTTP site has TLS lines or placeholders"
  grep -q 'server_name _;' "$n/site-http" || fail "the plain HTTP site does not answer any name"
  sites=(http)
  if command -v openssl >/dev/null; then
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=mempool.test -keyout "$n/key.pem" -out "$n/cert.pem" >/dev/null 2>&1
    printf '%s\n' SERVER_NAME=mempool.test LISTEN_HTTP=8080 LISTEN_HTTPS=8443 "TLS_CERT=$n/cert.pem" "TLS_KEY=$n/key.pem" \
      HSTS_MAX_AGE=600 > "$n/nginx.env"
    bash "$n/mempool-nginx" render > "$n/site-https" || fail "mempool-nginx cannot render the HTTPS site"
    grep -q 'listen 8443 ssl;' "$n/site-https" && grep -qF 'return 301 https://$host:8443$request_uri;' "$n/site-https" \
      && grep -q 'max-age=600' "$n/site-https" || fail "the HTTPS site lacks its listen, redirect or HSTS lines"
    sites+=(https)
  fi
  # Full syntax check when the build machine has nginx (not a build dependency).
  if [ -x /usr/sbin/nginx ]; then
    for s in "${sites[@]}"; do
      sed -i "s#/var/log/nginx/#$n/logs/#" "$n/site-$s"
      # "user root": nginx runs as root of a user namespace below (the build user outside it),
      # and would otherwise chown its temporary directories to "nobody", unmapped there.
      printf '%s\n' "user root root;" "pid $n/nginx.pid;" "error_log $n/logs/error.log;" "events {}" "http {" \
        "  include /etc/nginx/mime.types;" "  access_log $n/logs/access.log;" \
        "  client_body_temp_path $n/tmp; proxy_temp_path $n/tmp; fastcgi_temp_path $n/tmp;" \
        "  uwsgi_temp_path $n/tmp; scgi_temp_path $n/tmp;" "  include $n/site-$s;" "}" > "$n/nginx.conf"
      # Without network, as at boot before DNS works: a host name in the site would stop nginx.
      unshare -rn /usr/sbin/nginx -t -q -c "$n/nginx.conf" -p "$n" -e "$n/logs/error.log" \
        || { rm -rf "$n"; fail "nginx -t (without network) rejects the $s site"; }
    done
    ok "nginx site rendered by mempool-nginx: ${sites[*]} (nginx -t without network)"
  else
    ok "nginx site rendered by mempool-nginx: ${sites[*]} (nginx not installed here: syntax not checked)"
  fi
  rm -rf "$n"
  # render-config produces the same window.__env keys as upstream's generate-config.js did.
  d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
  sed -e "s#/etc/mempool/frontend-config.json#$st/etc/mempool/frontend-config.json#" \
      -e "s#^DIR=.*#DIR=$d#" "$st/usr/lib/mempool-frontend/render-config" > "$d/render"
  sh "$d/render"
  for k in $(jq -r 'keys[]' "$st/etc/mempool/frontend-config.json"); do
    grep -q "window.__env.$k = " "$d/config.js" || fail "rendered config.js lacks $k"
  done
  grep -q "GIT_COMMIT_HASH = \"$short\"" "$d/config.js" || fail "rendered config.js lacks the commit"
  ok "render-config"
  exit 0
fi
echo "usage: smoke-test.sh backend|frontend <staging-root> <short-commit>" >&2; exit 2
