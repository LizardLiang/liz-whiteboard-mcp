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

echo "== project name: the name compose resolved, wherever it was set"
parse_stack_config "$(config from-dotenv '      EDGE_TRUSTED_PROXY: 10.89.0.1/32' 10.89.0.0/24 10.89.0.1)"
eq "project name from the resolved config" "$PROJECT" "from-dotenv"

echo "== the whole trusted value"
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

echo "== a gateway or subnet with a line break"
parse_stack_config "$(printf 'name: p\nservices: {}\nnetworks:\n  default:\n    ipam:\n      config:\n        - subnet: 10.89.0.0/24\n          gateway: |-\n            10.89.0.1\n            extra\n')"
eq "a block-scalar gateway is joined, never the literal |-" "$WANT_GATEWAY" "10.89.0.1 extra"
eq "the subnet beside it is still read" "$WANT_SUBNET" "10.89.0.0/24"

echo "== the public origin"
parse_stack_config "$(printf 'name: p\nservices:\n  app:\n    environment:\n      OAUTH_ISSUER: https://board.example.com\n')"
eq "the public origin is the app's issuer" "$PUBLIC_URL" "https://board.example.com"

# The probe resolves the host and compares addresses, so the tests fix the
# lookup: the names below resolve through this table. This machine owns
# 192.168.1.5 (the probe does not look at interface addresses: a request to one
# on the edge port still crosses the edge).
resolve_host() {
  case "$1" in
    board.example.com) echo 203.0.113.10 ;;
    dual.example.com) printf '%s\n' 203.0.113.11 192.168.1.5 ;;
    mylaptop.lan) echo 192.168.1.5 ;;
    loopback.example.com) echo 127.3.4.5 ;;
    zero.example.com) echo 0.0.0.0 ;;
    v6.example.com) echo 2001:db8::1 ;;
    v6loop.example.com) echo 0:0:0:0:0:0:0:1 ;;
    mapped.example.com) echo ::ffff:127.0.0.1 ;;
    *) return 0 ;;
  esac
}
# What run.sh does: the probe URL, or nothing when the probe is skipped.
probed() { # <origin>
  [ -z "$(probe_skip_reason "$1")" ] || return 0
  probe_url "$1"
}
eq "a public origin gets the probe path" "$(probed https://board.example.com/)" "https://board.example.com/__edge-probe"
eq "a port is kept" "$(probed http://203.0.113.9:8443)" "http://203.0.113.9:8443/__edge-probe"
eq "a host that does not resolve is left to the probe" "$(probed https://nowhere.example)" "https://nowhere.example/__edge-probe"
eq "a public IPv6 literal is probed" "$(probed 'http://[2001:db8::1]:8443')" "http://[2001:db8::1]:8443/__edge-probe"
for origin in "" not-a-url "https://u:p@host" "http://a/b" "ftp://x" "http://[::1" "http://a b"; do
  eq "no probe for [$origin]" "$(probed "$origin")" ""
done

echo "== no probe for any spelling of loopback or unspecified, whatever the spelling"
for origin in \
  http://localhost:9000 http://LOCALHOST:9000 http://Localhost.:9000 http://localhost.:9000 \
  http://app.localhost:9000 http://127.0.0.1:9000 http://127.1:9000 http://127.9.9.9 \
  http://2130706433:9000 http://0:9000 http://0.0.0.0:9000 'http://[::1]:9000' 'http://[::]:9000' \
  http://0x7f000001 http://0177.0.0.1 http://0x7f.1 http://0x7f.0.1 http://017700000001 http://127.0.1 \
  http://0x0 http://00 http://0x7F.0X0.0.1 \
  'http://[0:0:0:0:0:0:0:1]' 'http://[0000:0000:0000:0000:0000:0000:0000:0001]' 'http://[::0:1]' \
  'http://[::ffff:127.0.0.1]' 'http://[::ffff:7f00:1]' 'http://[0:0:0:0:0:ffff:7f00:1]' \
  'http://[0:0:0:0:0:0:0:0]' 'http://[::ffff:0.0.0.0]' \
  http://loopback.example.com http://zero.example.com http://mapped.example.com http://v6loop.example.com; do
  eq "no probe for [$origin]" "$(probed "$origin")" ""
  case "$(probe_skip_reason "$origin")" in
    *"PUBLIC_ORIGIN ($origin)"*"no edge to test through"*) r=reason ;;
    *) r="[$(probe_skip_reason "$origin")]" ;;
  esac
  eq "  and the reason names it [$origin]" "$r" reason
done
echo "== a number that is no address is not probed, and says so"
for origin in http://256.0.0.1 http://0x http://09.1.1.1 http://1.2.3.4.5 http://4294967296 http://0x1ffffffff; do
  eq "no probe for [$origin]" "$(probed "$origin")" ""
  case "$(probe_skip_reason "$origin")" in *"not a valid address"*) r=says-why ;; *) r="[$(probe_skip_reason "$origin")]" ;; esac
  eq "  and says it is not a valid address [$origin]" "$r" says-why
done
echo "== public numbers in other spellings are still probed"
eq "hex" "$(probed http://0xcb00710a)" "http://0xcb00710a/__edge-probe"
eq "octal" "$(probed http://0313.0.0161.012)" "http://0313.0.0161.012/__edge-probe"
eq "a name that starts with numbers" "$(probed https://1.2.3.4.5.example.com)" "https://1.2.3.4.5.example.com/__edge-probe"
eq "::2 and 0.1.2.3 are not loopback or unspecified" "$(probed 'http://[::2]')$(probed http://0.1.2.3)" "http://[::2]/__edge-probe""http://0.1.2.3/__edge-probe"
eq "mapped public IPv6" "$(probed 'http://[::ffff:cb00:710a]')" "http://[::ffff:cb00:710a]/__edge-probe"

echo "== the published port comes from docker compose config"
published() { # <host_ip line or empty> <published>
  printf 'name: p\nservices:\n  app:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 3000\n        published: "3000"\n  proxy:\n    image: caddy:2\n    ports:\n      - mode: ingress\n%s        target: 8080\n        published: "%s"\n        protocol: tcp\n  mcp:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.2\n        target: 1\n        published: "1"\n' "$1" "$2"
}
parse_stack_config "$(published '        host_ip: 127.0.0.1
' 8080)"
eq "loopback binding, host_ip" "$CADDY_PUBLISHED_HOST_IP" "127.0.0.1"
eq "loopback binding, port" "$CADDY_PUBLISHED_PORT" "8080"
parse_stack_config "$(published '        host_ip: 127.0.0.1
' 18080)"
eq "the e2e override moves the port" "$CADDY_PUBLISHED_PORT" "18080"
parse_stack_config "$(published '' 8443)"
eq "no host_ip means every interface" "$CADDY_PUBLISHED_HOST_IP" "*"
eq "  and the port is read" "$CADDY_PUBLISHED_PORT" "8443"
parse_stack_config "$(printf 'name: p\nservices:\n  app:\n    environment:\n      X: y\n')"
eq "no published port: the compose default host_ip" "$CADDY_PUBLISHED_HOST_IP" "127.0.0.1"
eq "  and port" "$CADDY_PUBLISHED_PORT" "8080"

echo "== the port Caddy publishes on 127.0.0.1 skips nothing the loopback skip does not"
parse_stack_config "$(published '        host_ip: 127.0.0.1
' 8080)"
for origin in http://203.0.113.9:8080 https://board.example.com:8080 http://192.168.1.5:8080 http://mylaptop.lan:08080; do
  eq "probe for [$origin]" "$(probed "$origin")" "${origin%/}/__edge-probe"
done
parse_stack_config "$(published '        host_ip: 127.0.0.1
' 18080)"
eq "the e2e port is probed too" "$(probed http://203.0.113.9:18080)" "http://203.0.113.9:18080/__edge-probe"

echo "== only the address Caddy is published on, on its port, is skipped"
parse_stack_config "$(published '        host_ip: 192.168.1.5
' 8080)"
for origin in http://192.168.1.5:8080 http://192.168.1.5:08080 http://mylaptop.lan:8080 https://dual.example.com:8080; do
  eq "no probe for [$origin] on 192.168.1.5" "$(probed "$origin")" ""
  case "$(probe_skip_reason "$origin")" in *"where docker-compose publishes Caddy"*) r=says-why ;; *) r="[$(probe_skip_reason "$origin")]" ;; esac
  eq "  and says why [$origin]" "$r" says-why
done
for origin in http://192.168.1.9:8080 http://203.0.113.9:8080 https://board.example.com:8080 http://192.168.1.5:8443 http://192.168.1.5; do
  eq "another host or port is probed [$origin]" "$(probed "$origin")" "${origin%/}/__edge-probe"
done
for ip in "" "        host_ip: 0.0.0.0
"; do
  parse_stack_config "$(published "$ip" 8080)"
  for origin in http://203.0.113.9:8080 https://edge.example.com:8080 http://192.168.1.5:8080; do
    eq "a binding to every interface skips no named host [$origin]" "$(probed "$origin")" "${origin%/}/__edge-probe"
  done
  eq "  but loopback is still skipped" "$(probed http://localhost:8080)" ""
done
parse_stack_config "$(published '        host_ip: "2001:db8::6"
' 8080)"
eq "a quoted IPv6 host_ip is the address" "$CADDY_PUBLISHED_HOST_IP" "2001:db8::6"
eq "  and its origin is skipped" "$(probed 'http://[2001:db8:0:0:0:0:0:6]:8080')" ""
eq "another port is still probed beyond loopback" "$(probed http://203.0.113.9:8443)" "http://203.0.113.9:8443/__edge-probe"
parse_stack_config "$(published '        host_ip: 127.0.0.1
' 8080)"
echo "== an address of this machine on the edge port is probed: it crosses the edge"
for origin in http://192.168.1.5 https://192.168.1.5 http://mylaptop.lan https://dual.example.com http://192.168.1.5:8443; do
  eq "probe for [$origin]" "$(probed "$origin")" "${origin%/}/__edge-probe"
done
eq "another host in the same LAN is probed" "$(probed http://192.168.1.9:8443)" "http://192.168.1.9:8443/__edge-probe"
case "$(probe_skip_reason http://loopback.example.com)" in
  *"resolves to 127.3.4.5"*"loopback"*) r=says-why ;;
  *) r="$(probe_skip_reason http://loopback.example.com)" ;;
esac
eq "the reason says which address and why" "$r" says-why

echo "== no resolver tool on this host: literals are still judged"
resolve_host() { return 0; }
for origin in http://127.0.0.1:9000 http://127.1 http://127.9.9.9 http://0:9000 http://0.0.0.0 http://2130706433 'http://[::1]:9000' 'http://[::]:9000' http://0x7f000001 http://0177.0.0.1 http://0x7f.1 'http://[0:0:0:0:0:0:0:1]' 'http://[::ffff:7f00:1]'; do
  eq "no probe for [$origin] with no resolver" "$(probed "$origin")" ""
done
eq "a public literal is still probed" "$(probed http://203.0.113.9:9000)" "http://203.0.113.9:9000/__edge-probe"
echo "== the address parsers"
v4() { local out rc=0; out="$(edge_ipv4_literal "$1" 2>/dev/null)" || rc=$?; echo "$out/$rc"; }
eq "decimal"  "$(v4 203.0.113.9)" "203.0.113.9/0"
eq "hex whole" "$(v4 0x7f000001)" "127.0.0.1/0"
eq "octal parts" "$(v4 0177.0.0.1)" "127.0.0.1/0"
eq "short 127.1" "$(v4 127.1)" "127.0.0.1/0"
eq "mixed bases" "$(v4 0x7f.0.1)" "127.0.0.1/0"
eq "a name is not numeric" "$(v4 board.example.com)" "/1"
eq "hex letters without 0x are a name" "$(v4 deadbeef)" "/1"
eq "a part over 255 before the last" "$(v4 256.0.0.1)" "/2"
eq "last part too large for its room" "$(v4 1.2.65536)" "/2"
eq "a bad octal digit" "$(v4 08.1.1.1)" "/2"
eq "five parts" "$(v4 1.2.3.4.5)" "/2"
v6() { local out rc=0; out="$(edge_ipv6_expand "$1" 2>/dev/null)" || rc=$?; echo "$out/$rc"; }
eq "::1" "$(v6 ::1)" "0:0:0:0:0:0:0:1/0"
eq "::" "$(v6 ::)" "0:0:0:0:0:0:0:0/0"
eq "padded groups" "$(v6 0000:0000:0000:0000:0000:0000:0000:0001)" "0:0:0:0:0:0:0:1/0"
eq "mapped dotted tail" "$(v6 ::ffff:127.0.0.1)" "0:0:0:0:0:ffff:7f00:1/0"
eq "upper case and a zone" "$(v6 'FE80::1%eth0')" "fe80:0:0:0:0:0:0:1/0"
eq "two :: is not an address" "$(v6 1::2::3)" "/1"
eq "a trailing colon is not a eighth group" "$(v6 1:2:3:4:5:6:7:)" "/1"
eq "seven groups is not an address" "$(v6 1:2:3:4:5:6:7)" "/1"
eq "eight groups is" "$(v6 1:2:3:4:5:6:7:8)" "1:2:3:4:5:6:7:8/0"
eq "too many groups" "$(v6 1:2:3:4:5:6:7:8:9)" "/1"
eq "not hex" "$(v6 ::g)" "/1"
echo "== the real lookups agree on loopback"
unset -f resolve_host
. ./edge-probe.sh
for origin in http://localhost:9000 http://LOCALHOST:9000 http://localhost.:9000 http://127.0.0.1:9000 http://127.1:9000 http://0:9000 'http://[::1]:9000' http://0x7f000001; do
  eq "real lookup: no probe for [$origin]" "$(probed "$origin")" ""
done
echo "== a redirect from the edge is a reason, not a verdict"
curl() { printf 'moved\n%s' "$CURL_CODE"; }
CURL_CODE=200; probe_fetch http://edge/__edge-probe >/dev/null; eq "a 2xx is an answer" "$?" 0
CURL_CODE=301; probe_fetch http://edge/__edge-probe >/dev/null; eq "a 3xx returns 47" "$?" 47
CURL_CODE=404; probe_fetch http://edge/__edge-probe >/dev/null; eq "a 4xx returns 22" "$?" 22
CURL_CODE=503; probe_fetch http://edge/__edge-probe >/dev/null; eq "a 5xx returns 56 (retried)" "$?" 56
CURL_CODE=301
out="$(edge_probe http://edge/__edge-probe 10.89.0.0/24 10.89.0.1/32 2>&1)"; r=$?
eq "a redirecting edge stops the probe (return 4)" "$r" 4
case "$out" in *"trust not checked"*"redirect"*"PUBLIC_ORIGIN"*) r=says-why ;; *) r="$out" ;; esac
eq "  and says to fix PUBLIC_ORIGIN" "$r" says-why
unset -f curl
echo "== CIDR syntax"
for v in 10.89.0.0/24 0.0.0.0/0 1.2.3.4/32; do
  is_cidr "$v" && r=cidr || r=no
  eq "$v is a CIDR" "$r" cidr
done
for v in 10.89.0.0 10.89.0.0/33 10.89.0.0/ garbage 300.1.1.1/24 fd00::/64 "10.0.0.0/8 10.1.0.0/16"; do
  is_cidr "$v" && r=cidr || r=no
  eq "[$v] is not" "$r" no
done

echo "== the probe's verdict"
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
echo "== which failures are retried"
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

echo "== one fetch per try"
FETCHES="$(mktemp)"
probe_fetch() { echo x >>"$FETCHES"; echo ok; }
edge_probe http://edge/__edge-probe 10.89.0.0/24 10.89.0.1/32 >/dev/null 2>&1
eq "edge_probe fetches once and judges that answer" "$(wc -l <"$FETCHES" | tr -d ' ')" 1
: >"$FETCHES"
edge_fetch http://edge/__edge-probe; edge_judge http://edge/__edge-probe 10.89.0.0/24 10.89.0.1/32 >/dev/null
eq "fetch then judge asks once" "$(wc -l <"$FETCHES" | tr -d ' ')" 1
rm -f "$FETCHES"

echo "== every published port is read, quotes dropped, a range expanded"
parse_stack_config "$(printf 'name: p\nservices:\n  proxy:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 8080\n        published: "8080"\n      - mode: ingress\n        host_ip: "0:0:0:0:0:0:0:1"\n        target: 8080\n        published: "8081-8082"\n')"
eq "the pairs" "$(tr '\n' ',' <<<"$CADDY_PUBLISHED_PAIRS")" "127.0.0.1 8080,0:0:0:0:0:0:0:1 8081,0:0:0:0:0:0:0:1 8082,"
eq "the first pair keeps its names" "$CADDY_PUBLISHED_HOST_IP $CADDY_PUBLISHED_PORT" "127.0.0.1 8080"

echo "== Caddy published beyond loopback is refused unless ALLOW_LAN_PROXY=1"
gate() { # <host_ip line or empty> -> exit status of lan_publish_gate
  parse_stack_config "$(published "$1" 8080)"
  lan_publish_gate >/dev/null 2>&1
}
for ip in '        host_ip: 127.0.0.1
' '        host_ip: "127.0.0.1"
' '        host_ip: 127.8.9.1
' '        host_ip: ::1
' '        host_ip: "0:0:0:0:0:0:0:1"
' '        host_ip: "::ffff:127.0.0.1"
'; do
  unset ALLOW_LAN_PROXY
  gate "$ip"; rc=$?; eq "loopback binding passes: $(tr -d '\n ' <<<"$ip")" "$rc" 0
done
for ip in '' '        host_ip: 0.0.0.0
' '        host_ip: "::"
' '        host_ip: 192.168.1.5
' '        host_ip: 203.0.113.9
' '        host_ip: not-an-address
'; do
  unset ALLOW_LAN_PROXY
  gate "$ip"; rc=$?; eq "beyond loopback is refused: [$(tr -d '\n ' <<<"$ip")]" "$rc" 1
  ALLOW_LAN_PROXY=1 gate "$ip"; rc=$?; eq "  and passes with ALLOW_LAN_PROXY=1" "$rc" 0
done
unset ALLOW_LAN_PROXY
parse_stack_config "$(printf 'name: p\nservices:\n  proxy:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 8080\n        published: "8080"\n      - mode: ingress\n        target: 8080\n        published: "9090"\n')"
lan_publish_gate >/dev/null 2>&1; eq "one loopback port and one published on every interface is refused" "$?" 1
parse_stack_config "$(published '' 8080)"
out="$(lan_publish_gate 2>&1 || true)"
case "$out" in *ERROR*"every interface:8080"*"X-Forwarded-For"*"ALLOW_LAN_PROXY=1"*) r=says-why ;; *) r="[$out]" ;; esac
eq "the refusal names where Caddy is published, the spoofing risk and the opt-in" "$r" says-why
out="$(ALLOW_LAN_PROXY=1 lan_publish_gate 2>&1 || true)"
case "$out" in *WARNING*"X-Forwarded-For"*) r=warns ;; *) r="[$out]" ;; esac
eq "the opt-in still warns loudly" "$r" warns
parse_stack_config "$(published '        host_ip: 127.0.0.1
' 8080)"
eq "a loopback binding prints nothing" "$(lan_publish_gate 2>&1)" ""
echo "== a port entry the parser cannot misread (every entry starts at its own dash)"
named_then_bare="$(printf 'name: p\nservices:\n  proxy:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 8080\n        published: "4601"\n      - name: lan\n        mode: ingress\n        target: 8080\n        published: "4602"\n')"
parse_stack_config "$named_then_bare"
eq "a named entry without host_ip is every interface, not the previous loopback" "$(tr '\n' ',' <<<"$CADDY_PUBLISHED_PAIRS")" "127.0.0.1 4601,* 4602,"
unset ALLOW_LAN_PROXY
lan_publish_gate >/dev/null 2>&1; eq "a named port entry cannot ride on the previous loopback entry" "$?" 1
no_published="$(printf 'name: p\nservices:\n  proxy:\n    ports:\n      - mode: ingress\n        host_ip: 0.0.0.0\n        target: 8080\n        protocol: tcp\n')"
parse_stack_config "$no_published"
eq "an entry without published keeps its host and gets port ?" "$(tr '\n' ',' <<<"$CADDY_PUBLISHED_PAIRS")" "0.0.0.0 ?,"
lan_publish_gate >/dev/null 2>&1; eq "a random host port on 0.0.0.0 is refused" "$?" 1
random_all="$(printf 'name: p\nservices:\n  proxy:\n    ports:\n      - mode: ingress\n        target: 8080\n        protocol: tcp\n')"
parse_stack_config "$random_all"
lan_publish_gate >/dev/null 2>&1; eq "a random host port with no host_ip is refused" "$?" 1
parse_stack_config "$(printf 'name: p\nservices:\n  proxy:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 8080\n        protocol: tcp\n')"
lan_publish_gate >/dev/null 2>&1; eq "a random host port on loopback passes" "$?" 0
parse_stack_config "$(printf 'name: p\nservices:\n  proxy:\n    ports:\n      - "8080:8080"\n')"
eq "a ports entry that is not key: value reads as unknown" "$(tr '\n' ',' <<<"$CADDY_PUBLISHED_PAIRS")" "? ?,"
lan_publish_gate >/dev/null 2>&1; eq "an entry the parser cannot read is refused" "$?" 1
parse_stack_config "$(printf 'name: p\nservices:\n  proxy:\n    ports: []\n')"
lan_publish_gate >/dev/null 2>&1; eq "a ports block with nothing parsed is refused" "$?" 1
parse_stack_config "$(printf 'name: p\nservices:\n  app:\n    ports:\n      - mode: ingress\n        target: 3000\n        published: "3000"\n  proxy:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 8080\n        published: "8080"\n')"
lan_publish_gate >/dev/null 2>&1; eq "the app published on every interface is refused too" "$?" 1
ALLOW_LAN_PROXY=1 lan_publish_gate >/dev/null 2>&1; eq "  and passes with ALLOW_LAN_PROXY=1" "$?" 0
out="$(lan_publish_gate 2>&1 || true)"
case "$out" in *"app every interface:3000"*) r=names-app ;; *) r="[$out]" ;; esac
eq "the refusal names the service" "$r" names-app
parse_stack_config "$(published '        host_ip: "::"
' 4601)"
out="$(lan_publish_gate 2>&1 || true)"
case "$out" in *"proxy [::]:4601"*) r=bracketed ;; *) r="[$out]" ;; esac
eq "an IPv6 host is bracketed in the refusal" "$r" bracketed
echo "== a host_ip nested under another key of the entry is not the entry's own"
nested="$(printf 'name: p\nservices:\n  proxy:\n    ports:\n      - mode: ingress\n        target: 8080\n        published: "4777"\n        x-note:\n          host_ip: 127.0.0.1\n')"
parse_stack_config "$nested"
eq "a nested host_ip does not narrow the entry" "$(tr '\n' ',' <<<"$CADDY_PUBLISHED_PAIRS")" "* 4777,"
unset ALLOW_LAN_PROXY
lan_publish_gate >/dev/null 2>&1; eq "so the gate refuses it" "$?" 1
parse_stack_config "$(printf 'name: p\nservices:\n  proxy:\n    ports:\n      - mode: ingress\n        target: 8080\n        x-note: {host_ip: 127.0.0.1}\n        published: "4777"\n')"
eq "an inline x-note flow map is not read either" "$(tr '\n' ',' <<<"$CADDY_PUBLISHED_PAIRS")" "* 4777,"
parse_stack_config "$(printf 'name: p\nservices:\n  proxy:\n    ports:\n      - mode: ingress\n        x-note:\n          published: "1"\n          host_ip: 127.0.0.1\n        host_ip: 127.0.0.1\n        target: 8080\n        published: "4778"\n')"
eq "the entry's own keys still win after a nested block" "$(tr '\n' ',' <<<"$CADDY_PUBLISHED_PAIRS")" "127.0.0.1 4778,"
lan_publish_gate >/dev/null 2>&1; eq "and a real loopback entry passes" "$?" 0
parse_stack_config "$(printf 'name: p\nservices:\n  proxy:\n    ports:\n      - host_ip: 127.0.0.1\n        target: 8080\n        published: "4779"\n')"
eq "host_ip on the dash line itself is the entry's" "$(tr '\n' ',' <<<"$CADDY_PUBLISHED_PAIRS")" "127.0.0.1 4779,"

echo "== every service's ports are judged, not only proxy and app"
svc_cfg() { # <service name> <host_ip line or empty>
  printf 'name: p\nservices:\n  proxy:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 8080\n        published: "8080"\n  %s:\n    ports:\n      - mode: ingress\n%s        target: 8080\n        published: "9090"\n' "$1" "$2"
}
unset ALLOW_LAN_PROXY
parse_stack_config "$(svc_cfg edge '')"
lan_publish_gate >/dev/null 2>&1; eq "a renamed proxy on every interface is refused" "$?" 1
out="$(lan_publish_gate 2>&1 || true)"
case "$out" in *"edge every interface:9090"*) r=names-edge ;; *) r="[$out]" ;; esac
eq "the refusal names that service" "$r" names-edge
parse_stack_config "$(svc_cfg proxy2 '        host_ip: 0.0.0.0
')"
lan_publish_gate >/dev/null 2>&1; eq "an extends copy of the proxy on 0.0.0.0 is refused" "$?" 1
ALLOW_LAN_PROXY=1 lan_publish_gate >/dev/null 2>&1; eq "  and passes with ALLOW_LAN_PROXY=1" "$?" 0
unset ALLOW_LAN_PROXY
parse_stack_config "$(svc_cfg edge '        host_ip: 127.0.0.1
')"
lan_publish_gate >/dev/null 2>&1; eq "a second service on loopback passes" "$?" 0
parse_stack_config "$(printf 'name: p\nservices:\n  proxy:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 8080\n        published: "8080"\n  worker:\n    image: x\n  db:\n    ports: []\n')"
lan_publish_gate >/dev/null 2>&1; eq "a service whose ports: block holds nothing is refused" "$?" 1
parse_stack_config "$(printf 'name: p\nservices:\n  proxy:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 8080\n        published: "8080"\n  worker:\n    image: x\nnetworks:\n  default:\n    ipam:\n      config:\n        - subnet: 10.89.0.0/24\n')"
lan_publish_gate >/dev/null 2>&1; eq "services without ports, and the networks block after them, are not judged" "$?" 0
eq "the pairs of every service carry the service name" "$(tr '\n' ',' <<<"$ALL_PUBLISHED_PAIRS")" "proxy 127.0.0.1 8080,"

echo "== a dash nested under an x- extension is not a ports entry"
parse_stack_config "$(printf 'name: p\nservices:\n  proxy:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 8080\n        published: "4780"\n        x-note:\n          - host_ip: 0.0.0.0\n          - published: "9"\n')"
eq "a nested list inside an entry adds no phantom entry" "$(tr '\n' ',' <<<"$CADDY_PUBLISHED_PAIRS")" "127.0.0.1 4780,"

echo "== a service under an inactive profile is judged, and run.sh -d <it> is refused"
# A stand-in for docker: the config lists the profiled service only when every
# profile is asked for, the way `docker compose config` does; `up` records that it ran.
STUB_DIR="$(mktemp -d)"
cat >"$STUB_DIR/docker" <<'STUB'
#!/bin/sh
case "$*" in
  "compose --profile * config --no-env-resolution")
    printf 'name: p\nservices:\n  proxy:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 8080\n        published: "8080"\n  lanproxy:\n    profiles:\n      - lan\n    ports:\n      - mode: ingress\n        host_ip: 0.0.0.0\n        target: 8080\n        published: "4877"\n'
    ;;
  "compose up"*) echo "UP-RAN" >>"$STUB_UP_LOG" ;;
esac
exit 0
STUB
chmod +x "$STUB_DIR/docker"
export STUB_UP_LOG="$STUB_DIR/up.log"
PATH="$STUB_DIR:$PATH" parse_stack_config "$(PATH="$STUB_DIR:$PATH" stack_compose_config)"
unset ALLOW_LAN_PROXY
lan_publish_gate >/dev/null 2>&1; eq "the gate refuses a profiled service published on 0.0.0.0" "$?" 1
out="$(lan_publish_gate 2>&1 || true)"
case "$out" in *"lanproxy 0.0.0.0:4877"*) r=names-lanproxy ;; *) r="[$out]" ;; esac
eq "and names it" "$r" names-lanproxy
# The real script, in a copy of the repo layout, with the stub for docker.
RUN_DIR="$(mktemp -d)"
mkdir -p "$RUN_DIR/deploy"
cp "$PWD/run.sh" "$PWD/stack-config.sh" "$PWD/edge-probe.sh" "$RUN_DIR/deploy/"
: >"$RUN_DIR/deploy/oauth-private.pem"
printf 'MCP_CLIENT_SECRET=x\n' >"$RUN_DIR/.env"
: >"$STUB_UP_LOG"
out="$(cd "$RUN_DIR" && PATH="$STUB_DIR:$PATH" ALLOW_EXEC_ATTACHMENTS=1 ATTACHMENTS_HOST_DIR="$RUN_DIR/att" bash deploy/run.sh -d lanproxy 2>&1)"; rc=$?
eq "run.sh -d lanproxy exits 1" "$rc" 1
case "$out" in *ERROR*"lanproxy 0.0.0.0:4877"*) r=refused ;; *) r="[$out]" ;; esac
eq "with the reason" "$r" refused
eq "and never reaches docker compose up" "$(cat "$STUB_UP_LOG")" ""
rm -rf "$STUB_DIR" "$RUN_DIR"
unset STUB_UP_LOG

echo "== the gate reads one config, and refuses when it cannot be built"
# Compose's view of this stack: `--profile '*' config --no-env-resolution` is the
# only read. A plain `config` (what the old fallback judged) lists the default
# service only, so a profiled service on every interface would pass it. STUB_MODE
# picks what the one read does; the plain `config` stub is always loopback only,
# so a fallback to it would let the leak through.
STUB_DIR="$(mktemp -d)"
cat >"$STUB_DIR/docker" <<'STUB'
#!/bin/sh
case "$*" in
  "compose --profile * config --no-env-resolution")
    case "$STUB_MODE" in
      lanproxy) printf 'name: p\nservices:\n  web:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 8080\n        published: "4944"\n  lanproxy:\n    profiles:\n      - lan\n    ports:\n      - mode: ingress\n        target: 8080\n        published: "4945"\n  prof:\n    profiles:\n      - other\n    image: x\n' ;;
      loopback) printf 'name: p\nservices:\n  proxy:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 8080\n        published: "8080"\n' ;;
      hostnet) printf 'name: p\nservices:\n  web:\n    network_mode: host\n    image: x\n' ;;
      containernet) printf 'name: p\nservices:\n  web:\n    network_mode: "container:other"\n    image: x\n' ;;
      servicenet) printf 'name: p\nservices:\n  web:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 8080\n        published: "4944"\n  side:\n    network_mode: service:web\n    image: x\n' ;;
      noflag) echo 'unknown flag: --no-env-resolution' >&2; exit 1 ;;
      envfile) echo 'env file /srv/nope.env not found: stat /srv/nope.env: no such file or directory' >&2; exit 1 ;;
      envtype) echo 'services.web.env_file must be a string' >&2; exit 1 ;;
      empty) ;;
      fail) echo 'yaml: line 3: mapping values are not allowed here' >&2; exit 1 ;;
    esac
    ;;
  # Tripwires: the gate reads only the one config above. A plain `config`
  # (the old fallback's view) or a read without --no-env-resolution would
  # let the leak through, so these two answer with a loopback-only stack
  # or a failure that no longer matters.
  "compose --profile * config")
    echo 'env file /srv/nope.env not found' >&2
    exit 1
    ;;
  "compose config")
    printf 'name: p\nservices:\n  web:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 8080\n        published: "4944"\n'
    ;;
  "compose up"*)
    echo "UP-RAN $*" >>"$STUB_UP_LOG"
    # An attached `up` stays until the project is stopped (SIGTERM).
    case " $* " in *" -d "*) ;; *) exec sleep "${STUB_UP_SECS:-20}" ;; esac
    ;;
  "compose -p p --profile * stop") echo "STOPPED" >>"$STUB_UP_LOG" ;;
  "ps -q"*)
    [ -z "$STUB_LIVE" ] || printf 'aaa111\nbbb222\n'
    ;;
  "inspect "*)
    # The live state: what `docker inspect` says about the project's containers.
    case "$STUB_LIVE" in
      clean) printf 'aaa111 /p-web-1 p_default 127.0.0.1|4944/8080/tcp\nbbb222 /p-db-1 p_default\n' ;;
      orphan) printf 'aaa111 /p-web-1 p_default 127.0.0.1|4944/8080/tcp\nbbb222 /p-extra-1 p_default 0.0.0.0|4993/9000/tcp\n' ;;
      keepold) printf 'aaa111 /p-web-1 p_default 0.0.0.0|4944/8080/tcp ::|4944/8080/tcp\n' ;;
      emptyhostip) printf 'aaa111 /p-web-1 p_default |4944/8080/tcp\n' ;;
      hostnet) printf 'aaa111 /p-web-1 host\n' ;;
      insidecontainer) printf 'aaa111 /p-web-1 p_default 127.0.0.1|4944/8080/tcp\nbbb222 /p-side-1 container:p-web-1\n' ;;
      outsidecontainer) printf 'aaa111 /p-web-1 p_default 127.0.0.1|4944/8080/tcp\nbbb222 /p-side-1 container:elsewhere\n' ;;
      unreadable) exit 1 ;;
    esac
    ;;
esac
exit 0
STUB
chmod +x "$STUB_DIR/docker"
export STUB_UP_LOG="$STUB_DIR/up.log"
RUN_DIR="$(mktemp -d)"
mkdir -p "$RUN_DIR/deploy"
cp "$PWD/run.sh" "$PWD/stack-config.sh" "$PWD/edge-probe.sh" "$RUN_DIR/deploy/"
: >"$RUN_DIR/deploy/oauth-private.pem"
printf 'MCP_CLIENT_SECRET=x\n' >"$RUN_DIR/.env"
run_with_mode() { # <what the one read does> [run.sh args]; LIVE = what docker inspect reports after up
  local mode="$1"; shift
  : >"$STUB_UP_LOG"
  out="$(cd "$RUN_DIR" && PATH="$STUB_DIR:$PATH" STUB_MODE="$mode" STUB_LIVE="${LIVE:-}" RUN_WATCH_INTERVAL=1 ALLOW_EXEC_ATTACHMENTS=1 ATTACHMENTS_HOST_DIR="$RUN_DIR/att" bash deploy/run.sh -d "$@" 2>&1)"; rc=$?
}
run_attached() { # <read mode> : run.sh without -d
  : >"$STUB_UP_LOG"
  out="$(cd "$RUN_DIR" && PATH="$STUB_DIR:$PATH" STUB_MODE="$1" STUB_LIVE="${LIVE:-}" STUB_UP_SECS=4 RUN_WATCH_INTERVAL=1 ALLOW_EXEC_ATTACHMENTS=1 ATTACHMENTS_HOST_DIR="$RUN_DIR/att" bash deploy/run.sh 2>&1)"; rc=$?
}
run_with_mode lanproxy lanproxy # the second word is the service name run.sh forwards to `up`
eq "a profiled service on every interface, another profile with a missing env_file: run.sh -d lanproxy exits 1" "$rc" 1
case "$out" in *ERROR*"lanproxy every interface:4945"*|*ERROR*"lanproxy 0.0.0.0:4945"*) r=judged ;; *) r="[$out]" ;; esac
eq "lanproxy is judged and named" "$r" judged
eq "and never reaches docker compose up" "$(cat "$STUB_UP_LOG")" ""
run_with_mode loopback
eq "a loopback-only stack: run.sh exits 0" "$rc" 0
case "$(cat "$STUB_UP_LOG")" in "UP-RAN "*) r=ran ;; *) r="[$(cat "$STUB_UP_LOG")]" ;; esac
eq "and up ran" "$r" ran
for mode in noflag empty fail; do
  run_with_mode "$mode"
  eq "the read fails ($mode): run.sh exits 1, though plain config is loopback only" "$rc" 1
  case "$out" in *"unknown flag: --no-env-resolution"*"v2.35.0"*|*"mapping values are not allowed"*|*"no services in the config"*|*"env file /srv/nope.env not found"*"create the missing env_file"*) r=prints-compose-error ;; *) r="[$out]" ;; esac
  eq "and prints compose's error ($mode)" "$r" prints-compose-error
  eq "and never reaches docker compose up ($mode)" "$(cat "$STUB_UP_LOG")" ""
  case "$mode" in
    noflag) case "$out" in *"v2.24"*) r="[still says v2.24]" ;; *"v2.35.0"*) r=hint ;; *) r="[$out]" ;; esac ;;
    *) case "$out" in *"v2.35"*|*"v5.0.0"*) r="[hint on an unrelated failure: $out]" ;; *) r=no-hint ;; esac ;;
  esac
  case "$mode" in noflag) eq "the version hint names v2.35.0, not v2.24 ($mode)" "$r" hint ;; *) eq "no version hint over a different failure ($mode)" "$r" no-hint ;; esac
done
run_with_mode envtype
case "$out" in *"create the missing env_file"*) r="[wrong remedy for a type error]" ;; *) r=no-create-hint ;; esac
eq "an env_file error that is not a missing file gets no create-the-file hint" "$r" no-create-hint
run_with_mode envfile
eq "a missing env_file fails the read: run.sh exits 1" "$rc" 1
case "$out" in *"env file /srv/nope.env not found"*"create the missing env_file (it can be empty)"*) r=says-create ;; *) r="[$out]" ;; esac
eq "and the message says to create the file" "$r" says-create
case "$out" in *"needs Compose v2.35.0"*) r="[version hint]" ;; *) r=no-version-hint ;; esac
eq "without a version hint" "$r" no-version-hint
eq "and never reaches up" "$(cat "$STUB_UP_LOG")" ""

echo "== network_mode host or an outside container is refused before up"
unset ALLOW_LAN_PROXY
run_with_mode hostnet
eq "a service on network_mode: host: run.sh exits 1" "$rc" 1
case "$out" in *ERROR*"web network_mode: host"*) r=names-web ;; *) r="[$out]" ;; esac
eq "and names the service" "$r" names-web
eq "before up runs" "$(cat "$STUB_UP_LOG")" ""
run_with_mode containernet
eq "network_mode: container:<name> exits 1" "$rc" 1
case "$out" in *ERROR*"web network_mode: container:other"*) r=names-web ;; *) r="[$out]" ;; esac
eq "and names it" "$r" names-web
eq "before up runs" "$(cat "$STUB_UP_LOG")" ""
run_with_mode servicenet
eq "network_mode: service:web inside the stack passes" "$rc" 0
ALLOW_LAN_PROXY=1 run_with_mode hostnet
eq "network_mode: host with ALLOW_LAN_PROXY=1 passes" "$rc" 0
case "$out" in *WARNING*"web network_mode: host"*) r=warns ;; *) r="[$out]" ;; esac
eq "and warns" "$r" warns

echo "== after up, what is listening is judged, whatever started it"
for live in orphan keepold emptyhostip hostnet outsidecontainer unreadable; do
  LIVE="$live" run_with_mode loopback
  eq "live $live: run.sh -d exits 1" "$rc" 1
  eq "live $live: the project is stopped, not removed" "$(grep -c '^STOPPED$' "$STUB_UP_LOG")" 1
  case "$out" in *ERROR*"after start"*) r=refused ;; *) r="[$out]" ;; esac
  eq "live $live: with the reason" "$r" refused
done
LIVE=orphan run_with_mode loopback
case "$out" in *"p-extra-1 0.0.0.0:4993"*) r=names-binding ;; *) r="[$out]" ;; esac
eq "an orphan on 0.0.0.0 is named with its binding" "$r" names-binding
case "$out" in *"p-web-1"*) r="[named a loopback container]" ;; *) r=only-offender ;; esac
eq "and the loopback container is not named" "$r" only-offender
LIVE=keepold run_with_mode loopback --no-recreate
case "$out" in *"p-web-1 0.0.0.0:4944"*"p-web-1 [::]:4944"*) r=names-both ;; *) r="[$out]" ;; esac
eq "--no-recreate keeping an old 0.0.0.0 and :: binding: both named" "$r" names-both
case "$(cat "$STUB_UP_LOG")" in *"--no-recreate"*"STOPPED"*) r=ran-then-stopped ;; *) r="[$(cat "$STUB_UP_LOG")]" ;; esac
eq "and up ran before the stop" "$r" ran-then-stopped
case "$(cat "$STUB_UP_LOG")" in *"--remove-orphans"*) r=removes-orphans ;; *) r=no ;; esac
eq "up always gets --remove-orphans" "$r" removes-orphans
LIVE=clean run_with_mode loopback
eq "a loopback-only stack passes the live check" "$rc" 0
eq "and is not stopped" "$(grep -c '^STOPPED$' "$STUB_UP_LOG")" 0
LIVE=insidecontainer run_with_mode loopback
eq "container:<id> naming a container of the project passes" "$rc" 0
LIVE=orphan ALLOW_LAN_PROXY=1 run_with_mode loopback
eq "ALLOW_LAN_PROXY=1 skips the live check: a 0.0.0.0 orphan passes" "$rc" 0
eq "and nothing is stopped" "$(grep -c '^STOPPED$' "$STUB_UP_LOG")" 0

echo "== attached: the live check polls while up runs"
LIVE=orphan run_attached loopback
eq "run.sh without -d, an orphan on 0.0.0.0: exits 1" "$rc" 1
eq "the project is stopped" "$(grep -c '^STOPPED$' "$STUB_UP_LOG")" 1
case "$out" in *"p-extra-1 0.0.0.0:4993"*) r=names-binding ;; *) r="[$out]" ;; esac
eq "naming the binding" "$r" names-binding
LIVE=clean run_attached loopback
eq "without -d, a loopback-only stack: up runs to its end and run.sh exits 0" "$rc" 0
eq "and nothing is stopped" "$(grep -c '^STOPPED$' "$STUB_UP_LOG")" 0
unset LIVE

echo "== a SIGTERM during the config read removes the temporary file"
SIG_TMP="$(mktemp -d)"
SIG_STUB="$(mktemp -d)"
printf '#!/bin/sh\nsleep 2\necho "name: p"; echo "services:"\n' >"$SIG_STUB/docker"
chmod +x "$SIG_STUB/docker"
( PATH="$SIG_STUB:$PATH" TMPDIR="$SIG_TMP" stack_compose_config >/dev/null 2>&1 ) &
sig_pid=$!
sleep 1
kill -TERM "$sig_pid" 2>/dev/null
wait "$sig_pid" 2>/dev/null
eq "stack_compose_config exits 130 on SIGTERM" "$?" 130
eq "and leaves no temporary file" "$(ls -A "$SIG_TMP" | wc -l | tr -d ' ')" 0
rm -rf "$SIG_TMP" "$SIG_STUB"
PATH="$STUB_DIR:$PATH" STUB_MODE=empty stack_compose_config >/dev/null 2>&1; eq "stack_compose_config returns 1 for an empty config" "$?" 1
rm -rf "$STUB_DIR" "$RUN_DIR"
unset STUB_UP_LOG
echo "== the project name and issuer are read without a pipe that can take SIGPIPE"
parse_stack_config "$(printf 'name: first\nname: second\nservices:\n  app:\n    environment:\n      OAUTH_ISSUER: "http://a"\n      OAUTH_ISSUER: http://b\n')"
eq "first name wins" "$PROJECT" "first"
eq "first issuer wins, quotes dropped" "$PUBLIC_URL" "http://a"
# The scripts run under `set -euo pipefail` (run.sh). A config with many
# matching lines (a duplicated name and issuer) makes `sed -n ...p | head -n 1`
# write more than a pipe holds after `head` has exited: the unguarded pipe takes
# SIGPIPE and pipefail turns it into rc 141. A few lines never do.
BIG_FILE="$(mktemp)"
{
  printf 'name: first\nname: second\nservices:\n  app:\n    environment:\n      OAUTH_ISSUER: "http://a"\n      OAUTH_ISSUER: http://b\n'
  for i in $(seq 1 30000); do printf 'name: dup%s\n      OAUTH_ISSUER: http://dup%s\n' "$i" "$i"; done
} >"$BIG_FILE"
bash -c 'set -euo pipefail; cd "$1"; . ./stack-config.sh; . ./edge-probe.sh; parse_stack_config "$(cat "$2")"; [ "$PROJECT" = first ] && [ "$PUBLIC_URL" = "http://a" ]' _ "$PWD" "$BIG_FILE" >/dev/null 2>&1 && r=0 || r=$?
rm -f "$BIG_FILE"
eq "parse_stack_config of a large config under set -euo pipefail exits 0 (no SIGPIPE, rc 141)" "$r" 0
if [ "$FAILS" -eq 0 ]; then echo "ALL PASSED"; else echo "$FAILS FAILED"; exit 1; fi
