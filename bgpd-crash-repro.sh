#!/usr/bin/env bash
#
# Minimal reproducer for the bgpd SIGSEGV in bgp_config_write_evpn_info()
# when a hidden default instance is resurrected by "router bgp <same ASN>".
#
# One container, no zebra, no kernel/network setup. Two bgpd processes in the
# same network namespace emulate the production setup: BGP "fabric leaf" B
# advertises an ipv4-vpn route to the victim instance A, so A's
# rib[AFI_IP][SAFI_MPLS_VPN] is non-empty (this is what makes "no router bgp"
# hide the instance instead of freeing it).
#
# Sequence applied to A (the victim, default instance):
#   1. "router bgp 65000"          -> default instance, becomes EVPN owner,
#                                     bgp_evpn_init() allocates evpn_info
#                                     and vnihash
#   2. B advertises 10.0.0.0/24    -> peer-learned vpnv4 route in A's
#                                      rib[AFI_IP][SAFI_MPLS_VPN]
#   3. "no router bgp 65000"       -> bgp_delete(): VPN RIB non-empty, so the
#                                      instance is marked
#                                      BGP_FLAG_INSTANCE_HIDDEN instead of
#                                      being freed; bgp_evpn_cleanup() frees
#                                      bgp->evpn_info AND bgp->vnihash
#   4. "router bgp 65000"          -> bgp_lookup_by_as_name_type() resurrects
#                                      the hidden instance through
#                                      bgp_create(hidden=true), which skips
#                                      bgp_evpn_init(); the vty layer clears
#                                      the hidden flag -> live instance with
#                                      evpn_info == NULL, vnihash == NULL
#   5. "show running-config"       -> bgp_config_write() ->
#                                      bgp_config_write_evpn_info() ->
#                                      hashcount(bgp->vnihash) -> SIGSEGV
#                                      (fault at vnihash + 0x20 = struct
#                                      hash::count)
#
# Expected result: the container exits with code 139 (SIGSEGV) and bgpd logs
#   "BGP: Received signal 11 ... (si_addr 0x20 ...)". This matches the
# production crash (FRR 10.7.1, si_addr 0x20, PC bgp_config_write_evpn_info).
# A gdb backtrace of this exact repro (FRR 10.7.1) is:
#
#   #0 bgp_config_write_evpn_info () at bgpd/bgp_evpn_vty.c:7622   [hashcount(bgp->vnihash)]
#   #1 bgp_config_write_family (AFI_L2VPN, SAFI_EVPN) at bgpd/bgp_vty.c:21873
#   #2 bgp_config_write () at bgpd/bgp_vty.c:22523
#   #3 vty_write_config () at lib/command.c:1684
#   ... cmd_execute -> vtysh_read ("show running-config" from vtysh)
#
# Usage:
#   ./bgpd-crash-repro.sh                  # quay.io/frrouting/frr:10.7.1
#   ./bgpd-crash-repro.sh <image>          # e.g. quay.io/frrouting/frr:master
#   SINGLE=1 ./bgpd-crash-repro.sh         # single-daemon variant, see below
#
# SINGLE=1 variant: no second bgpd; A's VPN RIB is populated with a local
#   "network ... rd ..." instead of a peer route (bgp_static_update() inserts
#   it at config time, no peer needed). Same delete/resurrect trigger, but the
#   crash surfaces earlier, in bgp_config_write_network_vpn()
#   (bgpd/bgp_route.c:18764): bgp_static_delete() during bgp_delete() frees
#   the per-RD static-route table but leaves the RD node pointing at it, so
#   the resurrected instance walks a stale table. Same root cause, one more
#   piece of state the resurrection fails to rebuild.

set -uo pipefail

IMAGE=${1:-${IMAGE:-quay.io/frrouting/frr:10.7.1}}
NAME=bgpd-evpn-crash-repro
SINGLE=${SINGLE:-0}

step() { echo; echo "=== $* ==="; }
fail() { echo "FAILED: $*"; docker logs "$NAME" 2>&1 | tail -25; exit 1; }

docker rm -f "$NAME" >/dev/null 2>&1 || true

if [ "$SINGLE" = 1 ]; then
	step "starting single bgpd (no zebra) from $IMAGE"
	docker run -d --name "$NAME" --privileged \
		--entrypoint /bin/bash "$IMAGE" -c '
		mkdir -p /run/frr /var/log/frr /etc/frr
		chown -R frr:frr /run/frr /var/log/frr
		touch /etc/frr/vtysh.conf
		exec /usr/lib/frr/bgpd -u frr -g frr --log stdout --log-level warn
	' >/dev/null || fail "could not start container"
	sleep 2

	v() { docker exec "$NAME" vtysh -d bgpd "$@"; }

	step "1. create default instance + a local vpnv4 network route"
	v -c 'configure terminal' -c 'router bgp 65000' \
	  -c 'address-family ipv4 vpn' \
	  -c 'network 10.0.0.0/24 rd 65000:1 label 100' \
	  || fail "configuring instance"
	v -c 'show bgp ipv4 vpn' | grep -q 10.0.0.0 || fail "vpn route missing"
else
	step "starting two bgpd instances from $IMAGE (A=victim, B=fabric leaf)"
	docker run -d --name "$NAME" --privileged \
		--entrypoint /bin/bash "$IMAGE" -c '
		mkdir -p /run/frr/peer /var/log/frr /etc/frr/peer /var/lib/frr/peer
		chown -R frr:frr /run/frr /var/log/frr
		touch /etc/frr/vtysh.conf /etc/frr/peer/vtysh.conf
		/usr/lib/frr/bgpd -N peer -u frr -g frr -p 1179 \
			--log stdout --log-level warn &
		sleep 1
		exec /usr/lib/frr/bgpd -u frr -g frr --log stdout --log-level warn
	' >/dev/null || fail "could not start container"
	sleep 2

	a() { docker exec "$NAME" vtysh -d bgpd "$@"; }
	b() { docker exec "$NAME" vtysh -N peer -d bgpd "$@"; }

	step "1. create the victim default instance (becomes EVPN owner)"
	a -c 'configure terminal' -c 'router bgp 65000' \
	  -c 'bgp router-id 1.1.1.1' \
	  -c 'no bgp ebgp-requires-policy' \
	  -c 'bgp allow-martian-nexthop' \
	  -c 'neighbor 127.0.0.1 remote-as 65001' \
	  -c 'neighbor 127.0.0.1 passive' \
	  -c 'address-family ipv4 vpn' \
	  -c 'neighbor 127.0.0.1 activate' \
	  || fail "configuring victim instance"

	step "2. peer B advertises a vpnv4 route to A"
	b -c 'configure terminal' -c 'router bgp 65001' \
	  -c 'bgp router-id 2.2.2.2' \
	  -c 'no bgp ebgp-requires-policy' \
	  -c 'neighbor 127.0.0.1 remote-as 65000' \
	  -c 'address-family ipv4 vpn' \
	  -c 'neighbor 127.0.0.1 activate' \
	  -c 'network 10.0.0.0/24 rd 65001:1 label 100' \
	  || fail "configuring peer instance"

	# wait (with retries) until A has the vpnv4 route in its RIB
	ok=0
	for i in $(seq 1 10); do
		b -c 'clear bgp *' >/dev/null 2>&1
		for j in $(seq 1 5); do
			if a -c 'show bgp ipv4 vpn' 2>/dev/null | grep -q 10.0.0.0; then
				ok=1; break
			fi
			sleep 3
		done
		[ $ok = 1 ] && break
	done
	[ $ok = 1 ] || fail "vpnv4 route never arrived at A"
	a -c 'show bgp ipv4 vpn' | tail -4
fi

v() { docker exec "$NAME" vtysh -d bgpd "$@"; }

step "3. 'no router bgp 65000': instance hidden (VPN RIB non-empty), evpn_info+vnihash freed"
v -c 'configure terminal' -c 'no router bgp 65000' \
	|| fail "deleting instance"

step "4. 'router bgp 65000': resurrect the hidden instance (bgp_evpn_init skipped)"
v -c 'configure terminal' -c 'router bgp 65000' \
	|| fail "resurrecting instance"

step "5. 'show running-config': expect SIGSEGV in bgp_config_write_evpn_info"
v -c 'show running-config' >/dev/null
rc=$?
sleep 1

state=$(docker inspect "$NAME" --format '{{.State.Status}}:{{.State.ExitCode}}')
echo "vtysh exit code: $rc"
echo "container state: $state"

echo
echo "=== bgpd crash output ==="
docker logs "$NAME" 2>&1 | grep -E "signal 11|in thread" | tail -5

if [ "${state%%:*}" = "exited" ] && [ "${state##*:}" = "139" ]; then
	echo
	echo "REPRODUCED: bgpd died with SIGSEGV (139) on 'show running-config'."
	exit 0
fi

echo
echo "NOT reproduced (bgpd survived)."
exit 1
