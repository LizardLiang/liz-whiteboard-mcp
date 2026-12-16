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

# The probe resolves the host and compares addresses (S6), so the tests fix both
# lookups: the names below resolve through this table, and this machine owns the
# addresses in OWN_ADDRESSES.
OWN_ADDRESSES="192.168.1.5 fe80::1%eth0 10.0.0.7"
local_addresses() { printf '%s\n' $OWN_ADDRESSES; }
resolve_host() {
  case "$1" in
    board.example.com) echo 203.0.113.10 ;;
    dual.example.com) printf '%s\n' 203.0.113.11 192.168.1.5 ;;
    mylaptop.lan) echo 192.168.1.5 ;;
    loopback.example.com) echo 127.3.4.5 ;;
    zero.example.com) echo 0.0.0.0 ;;
    v6.example.com) echo 2001:db8::1 ;;
    v6own.example.com) echo FE80::1 ;;
    mapped.example.com) echo ::ffff:127.0.0.1 ;;
    0 | 0.0.0.0 | '::' ) echo 0.0.0.0 ;;
    127.1 | 127.0.0.1 | 2130706433) echo 127.0.0.1 ;;
    *.*.*.* | *:*) echo "$1" ;; # an address literal resolves to itself
    *) return 0 ;;
  esac
}
eq "a public origin gets the probe path" "$(probe_url https://board.example.com/)" "https://board.example.com/__edge-probe"
eq "a port is kept" "$(probe_url http://192.168.1.9:8443)" "http://192.168.1.9:8443/__edge-probe"
eq "a host that does not resolve is left to the probe" "$(probe_url https://nowhere.example)" "https://nowhere.example/__edge-probe"
eq "a public IPv6 literal is probed" "$(probe_url 'http://[2001:db8::1]:8443')" "http://[2001:db8::1]:8443/__edge-probe"
for origin in "" not-a-url "https://u:p@host" "http://a/b" "ftp://x" "http://[::1" "http://a b"; do
  eq "no probe for [$origin]" "$(probe_url "$origin")" ""
done

echo "== no probe for any spelling of this machine (S6)"
for origin in \
  http://localhost:8080 http://LOCALHOST:8080 http://Localhost.:8080 http://localhost.:8080 \
  http://app.localhost:8080 http://127.0.0.1:8080 http://127.1:8080 http://127.9.9.9 \
  http://2130706433:8080 http://0:8080 http://0.0.0.0:8080 'http://[::1]:8080' 'http://[::]:8080' \
  http://loopback.example.com http://zero.example.com http://mapped.example.com; do
  eq "no probe for [$origin]" "$(probe_url "$origin")" ""
  case "$(probe_skip_reason "$origin")" in
    *"PUBLIC_ORIGIN ($origin)"*"no edge to test through"*) r=reason ;;
    *) r="[$(probe_skip_reason "$origin")]" ;;
  esac
  eq "  and the reason names it [$origin]" "$r" reason
done
echo "== no probe for an address of this machine's own interfaces (S6)"
for origin in http://192.168.1.5:8080 https://192.168.1.5 http://mylaptop.lan http://dual.example.com 'http://[fe80::1]:8080' http://v6own.example.com; do
  eq "no probe for [$origin]" "$(probe_url "$origin")" ""
done
case "$(probe_skip_reason http://mylaptop.lan)" in
  *"resolves to 192.168.1.5"*"interface address"*) r=says-why ;;
  *) r="$(probe_skip_reason http://mylaptop.lan)" ;;
esac
eq "the reason says which address and why" "$r" says-why
eq "another host in the same LAN is probed" "$(probe_url http://192.168.1.9:8080)" "http://192.168.1.9:8080/__edge-probe"


echo "== a loopback literal is skipped even when the host cannot resolve anything"
resolve_host() { return 0; }
local_addresses() { return 0; }
for origin in http://127.0.0.1:8080 http://127.1:8080 http://127.9.9.9 http://0:8080 http://0.0.0.0 http://2130706433 'http://[::1]:8080' 'http://[::]:8080'; do
  eq "no probe for [$origin] with no resolver" "$(probe_url "$origin")" ""
done
eq "a public literal is still probed" "$(probe_url http://203.0.113.9:8080)" "http://203.0.113.9:8080/__edge-probe"
echo "== the real lookups agree on loopback"
unset -f resolve_host local_addresses
. ./edge-probe.sh
for origin in http://localhost:8080 http://LOCALHOST:8080 http://localhost.:8080 http://127.0.0.1:8080 http://127.1:8080 http://0:8080 'http://[::1]:8080'; do
  eq "real lookup: no probe for [$origin]" "$(probe_url "$origin")" ""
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
probe_fetch() { return 56; }
edge_probe http://edge/__edge-probe 10.89.0.0/24 10.89.0.1/32 >/dev/null 2>&1; eq "no answer returns 2" "$?" 2
echo "== which failures are retried (N-1)"
for code in 6 7 28 52 56; do
  probe_fetch() { return "$code"; }
  edge_probe http://edge/__edge-probe 10.89.0.0/24 10.89.0.1/32 >/dev/null 2>&1; eq "curl exit $code is retried (return 2)" "$?" 2
done
for code in 1 3 22 35 60 77; do
  probe_fetch() { return "$code"; }
  out="$(edge_probe https://edge/__edge-probe 10.89.0.0/24 10.89.0.1/32 2>&1)"; r=$?
  eq "curl exit $code stops the probe (return 4)" "$r" 4
  case "$out" in *"trust not checked"*"curl exit $code"*) r=says-why ;; *) r="$out" ;; esac
  eq "  and says the trust was not checked, with the exit" "$r" says-why
  case "$out" in *"no answer"* | *OK*) r="misleading: $out" ;; *) r=clean ;; esac
  eq "  without blaming reachability or printing OK" "$r" clean
done
probe_fetch() { return 60; }
case "$(edge_probe https://edge/__edge-probe 10.89.0.0/24 10.89.0.1/32 2>&1)" in *"certificate"*) r=names-cert ;; *) r=missing ;; esac
eq "an untrusted certificate is named" "$r" names-cert
probe_fetch() { :; }
edge_probe http://edge/__edge-probe 10.89.0.0/24 10.89.0.1/32 >/dev/null 2>&1; eq "an empty answer is no answer (return 2)" "$?" 2

echo "== one fetch per try (N-2)"
FETCHES="$(mktemp)"
probe_fetch() { echo x >>"$FETCHES"; echo ok; }
edge_probe http://edge/__edge-probe 10.89.0.0/24 10.89.0.1/32 >/dev/null 2>&1
eq "edge_probe fetches once and judges that answer" "$(wc -l <"$FETCHES" | tr -d ' ')" 1
: >"$FETCHES"
edge_fetch http://edge/__edge-probe; edge_judge http://edge/__edge-probe 10.89.0.0/24 10.89.0.1/32 >/dev/null
eq "fetch then judge asks once" "$(wc -l <"$FETCHES" | tr -d ' ')" 1
rm -f "$FETCHES"

if [ "$FAILS" -eq 0 ]; then echo "ALL PASSED"; else echo "$FAILS FAILED"; exit 1; fi
