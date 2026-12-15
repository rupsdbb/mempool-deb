#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Do the services come up on their own after a reboot? In two halves around the reboot:
#
#   tests/reboot-test.sh prepare <dir with the .debs>   a fresh installation, nothing started by hand
#   (reboot the machine, or restart the test container)
#   tests/reboot-test.sh check                          after the reboot
#
# TEST MACHINE ONLY: "prepare" purges and reinstalls mempool and mempool-frontend. In a
# container, a restart boots systemd again but the network is already up; the boot-order case
# (nginx starting before the network) needs a real machine.
set -u
P=0 F=0 FAILS=()
pass() { echo "PASS: $*"; P=$((P + 1)); }
fail() { echo "FAIL: $*"; F=$((F + 1)); FAILS+=("$*"); }
t() { local what=$1; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }
wait_for() {  # wait_for SECONDS cmd...: until cmd succeeds
  local n=$1 _; shift; for _ in $(seq "$n"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
STATE=/var/tmp/mempool-reboot-test     # survives the reboot
RUNMARK=/run/mempool-reboot-test        # /run is emptied by every boot (also a container restart)

case ${1:-} in
  prepare)
    DIR=$(readlink -f "${2:?usage: $0 prepare <dir with the .debs>}")
    BE=$(ls -1 "$DIR"/mempool_*.deb | sort -V | tail -1); FE=$(ls -1 "$DIR"/mempool-frontend_*_all.deb | sort -V | tail -1)
    sudo apt-get purge -y -q mempool mempool-frontend >/dev/null 2>&1
    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$BE" "$FE" >/dev/null 2>&1 \
      || { echo "cannot install the packages" >&2; exit 1; }
    t "installed and answering before the reboot" wait_for 120 sh -c 'curl -fsS -m 5 http://127.0.0.1:4080/api/v1/backend-info | grep -q gitCommit'
    sudo touch "$STATE" "$RUNMARK"
    echo "now reboot (or restart the container), then: $0 check" ;;
  check)
    sudo test -f "$STATE" || { echo "run '$0 prepare' first" >&2; exit 2; }
    t "this is a new boot (/run emptied)" bash -c "! test -e $RUNMARK"
    for u in mariadb nginx mempool mempool-frontend-config.path; do
      t "$u started by itself" wait_for 120 systemctl is-active --quiet "$u"
    done
    t "no failed units" bash -c "[ -z \"\$(systemctl list-units --state=failed --no-legend --plain | grep -E 'mempool|mariadb|nginx')\" ]"
    t "the web interface answers on 4080" wait_for 60 sh -c '[ "$(curl -s -o /dev/null -w "%{http_code}" -m 5 http://127.0.0.1:4080/)" = 200 ]'
    t "the backend answers through nginx" wait_for 120 sh -c 'curl -fsS -m 5 http://127.0.0.1:4080/api/v1/backend-info | grep -q gitCommit'
    sudo rm -f "$STATE" ;;
  *) echo "usage: $0 prepare <dir with the .debs> | check" >&2; exit 2 ;;
esac
printf '\n########## %s passed, %s failed\n' "$P" "$F"
for f in "${FAILS[@]}"; do echo "  FAILED: $f"; done
[ "$F" = 0 ]
