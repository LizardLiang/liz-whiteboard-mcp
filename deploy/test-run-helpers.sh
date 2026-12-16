#!/usr/bin/env bash
# Checks the helpers deploy/run.sh uses to read `docker compose config`, compare
# the stack network and judge the edge probe. Pure bash, no Docker needed:
#
#   bash deploy/test-run-helpers.sh
set -u
cd "$(dirname "$0")"
# shellcheck source=deploy/edge-probe.sh
. ./edge-probe.sh

FAILS=0
eq() { # <name> <got> <want>
  if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1: got [$2], want [$3]"; FAILS=$((FAILS + 1)); fi
}

config() { # <project name> <trusted value lines> <subnet> <gateway>
  printf 'name: %s\nservices:\n  proxy:\n    environment:\n%s\nnetworks:\n  default:\n    name: %s_default\n    ipam:\n      config:\n        - subnet: %s\n          gateway: %s\n' \
    "$1" "$2" "$1" "$3" "$4"
}

echo "== project name (R6-3): the name compose resolved, wherever it was set"
parse_stack_config "$(config from-dotenv '      EDGE_TRUSTED_PROXY: 10.89.0.1/32' 10.89.0.0/24 10.89.0.1)"
eq "project name from the resolved config" "$PROJECT" "from-dotenv"

echo "== the whole trusted value (R6-4)"
parse_stack_config "$(config p '      EDGE_TRUSTED_PROXY: 10.0.0.1/32 10.0.0.2/32' 10.89.0.0/24 10.89.0.1)"
eq "two trusted addresses are printed in full" "$WANT_EDGE" "10.0.0.1/32 10.0.0.2/32"
parse_stack_config "$(config p '      EDGE_TRUSTED_PROXY: "10.0.0.1/32"' 10.89.0.0/24 10.89.0.1)"
eq "quotes are removed" "$WANT_EDGE" "10.0.0.1/32"
parse_stack_config "$(config p '      EDGE_TRUSTED_PROXY: |-
        10.0.0.1/32
        gateway: 6.6.6.6' 10.89.0.0/24 10.89.0.1)"
eq "a value with a line break is joined, not read as the first line" "$WANT_EDGE" "10.0.0.1/32 gateway: 6.6.6.6"
eq "a line injected through that value is not read as the gateway" "$WANT_GATEWAY" "10.89.0.1"
eq "nor as the subnet" "$WANT_SUBNET" "10.89.0.0/24"
parse_stack_config "$(config p '' 10.90.0.0/24 10.90.0.1)"
eq "no trusted variable falls back to the gateway" "$WANT_EDGE" "10.90.0.1/32"

echo "== the network comparison (T-5)"
parse_stack_config "$(config p '      EDGE_TRUSTED_PROXY: 10.89.0.1/32' 10.89.0.5/24 10.89.0.1)"
eq "a subnet written with host bits is the network address" "$WANT_SUBNET" "10.89.0.0/24"
network_matches "10.89.0.0/24 10.89.0.1" "$WANT_SUBNET" "$WANT_GATEWAY" && r=match || r=differ
eq "that network matches Docker's record of it" "$r" match
network_matches "10.89.0.0/24 10.89.0.1
fd00:dead::/64 fd00:dead::1" "$WANT_SUBNET" "$WANT_GATEWAY" && r=match || r=differ
eq "an extra IPv6 entry does not make it differ" "$r" match
network_matches "172.18.0.0/16 172.18.0.1" "$WANT_SUBNET" "$WANT_GATEWAY" && r=match || r=differ
eq "an auto-assigned subnet differs" "$r" differ

echo "== inside the stack network (R6-2)"
for ip in 10.89.0.1 10.89.0.50 10.89.0.254; do
  in_subnet "$ip" 10.89.0.0/24 && r=in || r=out
  eq "$ip is inside 10.89.0.0/24" "$r" in
done
for ip in 203.0.113.9 10.89.1.1 10.88.0.255 not-an-ip 10.89.0.300; do
  in_subnet "$ip" 10.89.0.0/24 && r=in || r=out
  eq "$ip is outside" "$r" out
done

echo "== the probe's verdict"
probe_fetch() { echo "10.89.0.50"; } # Caddy keyed the probe by an nginx container at .50
out="$(edge_probe http://x 10.89.0.0/24 10.89.0.1/32 2>&1)" && r=ok || r=warned
eq "a key inside the stack is a warning (return 1)" "$r" warned
case "$out" in *"WARNING"*"10.89.0.50"*"10.89.0.0/24"*"10.89.0.1/32"*) r=names-all ;; *) r="$out" ;; esac
eq "it names the key, the subnet and the trusted address" "$r" names-all
probe_fetch() { echo "$2"; } # Caddy believed the forwarded address
out="$(edge_probe http://x 10.89.0.0/24 10.89.0.1/32 2>&1)" && r=ok || r=warned
eq "a real client address is fine" "$r" ok
case "$out" in *"keyed by 203.0.113.77"*"10.89.0.1/32"*) r=names-both ;; *) r="$out" ;; esac
eq "it prints the key next to the trusted address" "$r" names-both
probe_fetch() { return 22; }
edge_probe http://x 10.89.0.0/24 10.89.0.1/32 >/dev/null 2>&1; eq "no answer returns 2" "$?" 2

if [ "$FAILS" -eq 0 ]; then echo "ALL PASSED"; else echo "$FAILS FAILED"; exit 1; fi