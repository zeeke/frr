#!/usr/bin/env bash
#
# Minimal reproducer for a bgpd crash on "show running-config" after a BGP
# instance is removed and re-created with the same AS number.
#
# Operator's sequence (one container, one bgpd, no zebra, no peers):
#
#   router bgp 65000
#    address-family ipv4 vpn
#     network 10.0.0.0/24 rd 65000:1 label 100
#   no router bgp 65000
#   router bgp 65000
#   show running-config          <- bgpd segfaults here
#
# The ipv4-vpn route matters: while vpn routes exist, "no router bgp 65000"
# cannot fully remove the default instance (bgpd logs "Marking the deleting
# default bgp instance as hidden"), and "router bgp 65000" then brings that
# same instance back. Afterwards any "show running-config" - e.g. from
# frr-reload.py, monitoring, or an operator - kills bgpd.
#
# Usage:
#   ./bgpd-crash-repro-single.sh            # quay.io/frrouting/frr:10.7.1
#   ./bgpd-crash-repro-single.sh <image>    # e.g. quay.io/frrouting/frr:master
#
# Expected outcome: the container exits with code 139 (SIGSEGV) and bgpd's
# log ends with "BGP: Received signal 11 ...".

set -uo pipefail

IMAGE=${1:-${IMAGE:-quay.io/frrouting/frr:10.7.1}}
NAME=bgpd-single-crash-repro

step() { echo; echo "=== $* ==="; }
fail() { echo "FAILED: $*"; docker logs "$NAME" 2>&1 | tail -25; exit 1; }

docker rm -f "$NAME" >/dev/null 2>&1 || true

# Start one standalone bgpd. Everything below is applied live via vtysh,
# the same way frr-reload.py applies configuration.
step "starting a standalone bgpd from $IMAGE (no zebra, no peers)"
docker run -d --name "$NAME" --privileged \
	--entrypoint /bin/bash "$IMAGE" -c '
	mkdir -p /run/frr /var/log/frr /etc/frr
	chown -R frr:frr /run/frr /var/log/frr
	touch /etc/frr/vtysh.conf
	exec /usr/lib/frr/bgpd -u frr -g frr --log stdout --log-level debug
' >/dev/null || fail "could not start container"
sleep 2

v() { docker exec "$NAME" vtysh -d bgpd "$@"; }

step "1. 'router bgp 65000' with one ipv4-vpn network route"
# "debug bgp zebra" is enabled only so that bgpd logs what happens on
# removal in step 2.
v -c 'debug bgp zebra' || fail "enabling debug bgp zebra"
v -c 'configure terminal' \
  -c 'router bgp 65000' \
  -c 'address-family ipv4 vpn' \
  -c 'network 10.0.0.0/24 rd 65000:1 label 100' \
  || fail "configuring the instance"

echo "--- ipv4 vpn RIB (these routes are what keeps the instance around on removal):"
v -c 'show bgp ipv4 vpn' | tail -4

step "2. 'no router bgp 65000'"
v -c 'configure terminal' -c 'no router bgp 65000' \
  || fail "removing the instance"

sleep 1
echo "--- bgpd did not remove the instance, it hid it:"
docker logs "$NAME" 2>&1 | grep "Marking the deleting" | tail -1

step "3. 'router bgp 65000' (same ASN) brings the instance back"
v -c 'configure terminal' -c 'router bgp 65000' \
  || fail "re-creating the instance"

step "4. 'show running-config' -> bgpd segfaults"
v -c 'show running-config' >/dev/null
echo "vtysh exit code: $?"
sleep 1

state=$(docker inspect "$NAME" --format '{{.State.Status}}:{{.State.ExitCode}}')
echo "container state: $state"
echo
echo "=== bgpd log (last lines) ==="
#docker logs "$NAME" 2>&1 | grep -E "signal 11|in thread" | tail -3
docker logs "$NAME" 2>&1 | tail -25

if [ "${state%%:*}" = "exited" ] && [ "${state##*:}" = "139" ]; then
	echo
	echo "REPRODUCED: bgpd died with SIGSEGV on 'show running-config'."
	exit 0
fi

echo
echo "NOT reproduced (bgpd survived)."
exit 1
