# SPDX-License-Identifier: GPL-3.0-or-later
# A Debian 13 test machine with systemd as PID 1, for the tests that install the packages
# (package-test.sh, nginx-test.sh, publish-test.sh). The packages pull MariaDB themselves;
# nginx is preinstalled (Recommends of mempool-frontend) so that its default site can be made
# to work on a kernel without IPv6; the other tools are the tests' own.
# Run it privileged, e.g.
#   docker build -t mempool-deb-test -f tests/debian13-systemd.Dockerfile tests
#   docker run -d --name mpt --privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
#     -v "$PWD:/kit" mempool-deb-test
#   until docker exec mpt systemctl is-system-running | grep -qE 'running|degraded'; do sleep 1; done
#   docker exec -w /kit mpt bash tests/package-test.sh /kit/dist
FROM debian:trixie
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      systemd systemd-sysv dbus sudo adduser procps util-linux ca-certificates curl \
      openssl jq gnupg gpg-agent gpgv dpkg-dev apt-utils file man-db iproute2 nginx \
    # (lists are kept: the tests install the packages, which pull MariaDB, with apt)
    # Debian's container images forbid package scripts to start services (policy-rc.d
    # exit 101); a real machine has no such file, and the tests check that the packages'
    # scripts start and restart the services.
    && rm -f /usr/sbin/policy-rc.d \
    # On a kernel without IPv6 (ipv6.disable=1, as on some Raspberry Pi setups) Debian's own
    # default site ("listen [::]:80") stops nginx from starting at all; the packages' site
    # adapts itself, Debian's default does not.
    && { [ -e /proc/net/if_inet6 ] || sed -i '/listen \[::\]/d' /etc/nginx/sites-available/default; } \
    && systemctl mask systemd-logind.service getty.target console-getty.service \
         systemd-networkd-wait-online.service
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
