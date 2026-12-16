#!/usr/bin/env bash
# Checks the helpers deploy/run.sh uses to read `docker compose config`, compare
# the stack network and judge the edge probe. Pure bash, no Docker needed:
#
#   bash deploy/test-run-helpers.sh
set -u
cd "$(dirname "$0")"
# shellcheck source=deploy/stack-config.sh
. ./stack-config.sh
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

echo "== a gateway or subnet with a line break (R7-7)"
parse_stack_config "$(printf 'name: p\nservices: {}\nnetworks:\n  default:\n    ipam:\n      config:\n        - subnet: 10.89.0.0/24\n          gateway: |-\n            10.89.0.1\n            extra\n')"
eq "a block-scalar gateway is joined, never the literal |-" "$WANT_GATEWAY" "10.89.0.1 extra"
eq "the subnet beside it is still read" "$WANT_SUBNET" "10.89.0.0/24"

echo "== the public origin"
parse_stack_config "$(printf 'name: p\nservices:\n  app:\n    environment:\n      OAUTH_ISSUER: https://board.example.com\n')"
eq "the public origin is the app's issuer" "$PUBLIC_URL" "https://board.example.com"
eq "a public origin gets the probe path" "$(probe_url https://board.example.com/)" "https://board.example.com/__edge-probe"
eq "a port is kept" "$(probe_url http://192.168.1.5:8443)" "http://192.168.1.5:8443/__edge-probe"
for origin in http://localhost:8080 http://127.0.0.1:8080 "" not-a-url "https://u:p@host" "http://a/b"; do
  eq "no probe for [$origin]" "$(probe_url "$origin")" ""
done

echo "== CIDR syntax"
for v in 10.89.0.0/24 0.0.0.0/0 1.2.3.4/32; do
  is_cidr "$v" && r=cidr || r=no
  eq "$v is a CIDR" "$r" cidr
done
for v in 10.89.0.0 10.89.0.0/33 10.89.0.0/ garbage 300.1.1.1/24 fd00::/64 "10.0.0.0/8 10.1.0.0/16"; do
  is_cidr "$v" && r=cidr || r=no
  eq "[$v] is not" "$r" no
done

echo "== the probe's verdict (R7-3, R7-5)"
probe_fetch() { echo shared; }
out="$(edge_probe http://edge/__edge-probe 10.89.0.0/24 10.89.0.1/32 2>&1)" && r=ok || r=$?
eq "shared is a warning (return 1)" "$r" 1
case "$out" in *"WARNING"*"10.89.0.0/24"*"10.89.0.1/32"*) r=names-both ;; *) r="$out" ;; esac
eq "it names the subnet and the trusted address" "$r" names-both
probe_fetch() { echo ok; }
out="$(edge_probe http://edge/__edge-probe 10.89.0.0/24 10.89.0.1/32 2>&1)" && r=ok || r=$?
eq "ok is fine" "$r" ok
case "$out" in *"OK"*"10.89.0.1/32"*) r=names-trust ;; *) r="$out" ;; esac
eq "and prints the trusted address" "$r" names-trust
probe_fetch() { echo "10.89.0.50"; }
out="$(edge_probe http://edge/__edge-probe 10.89.0.0/24 10.89.0.1/32 2>&1)" && r=ok || r=$?
eq "an address as an answer is not a verdict (return 3)" "$r" 3
case "$out" in *OK*) r="printed OK: $out" ;; *UNKNOWN*) r=unknown ;; *) r="$out" ;; esac
eq "and is never reported as OK" "$r" unknown
probe_fetch() { echo "<html>hello</html>"; }
edge_probe http://edge/__edge-probe 10.89.0.0/24 10.89.0.1/32 >/dev/null 2>&1; eq "another service answering 200 is not a verdict" "$?" 3
probe_fetch() { echo ok; }
out="$(edge_probe http://edge/__edge-probe garbage 10.89.0.1/32 2>&1)" && r=ok || r=$?
eq "an unusable subnet is not judged (return 3)" "$r" 3
case "$out" in *OK*) r="printed OK: $out" ;; *UNKNOWN*) r=unknown ;; *) r="$out" ;; esac
eq "and says so" "$r" unknown
probe_fetch() { return 22; }
edge_probe http://edge/__edge-probe 10.89.0.0/24 10.89.0.1/32 >/dev/null 2>&1; eq "no answer returns 2" "$?" 2

if [ "$FAILS" -eq 0 ]; then echo "ALL PASSED"; else echo "$FAILS FAILED"; exit 1; fi