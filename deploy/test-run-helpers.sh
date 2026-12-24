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
# shellcheck source=deploy/run-state.sh
. ./run-state.sh

FAILS=0
export STUB_FIXTURE="$PWD/test-fixtures/resolved-config.json" STUB_FIXTURE_SH="$PWD/test-fixtures/stub-config.sh"
unset COMPOSE_PROJECT_NAME COMPOSE_FILE ALLOW_LAN_PROXY
# The stopwatch of the timing checks: whole seconds of the boot clock (/proc/uptime), else of the
# wall clock. $SECONDS and `date` follow the wall clock, and a step of it (WSL, NTP) fails a check
# that is in time.
steady_now() {
  local up
  if { read -r up _ </proc/uptime; } 2>/dev/null; then echo "${up%%.*}"; else date +%s; fi
}
watch_start() { WATCH_T0="$(steady_now)"; }
watch_secs() { echo "$(($(steady_now) - WATCH_T0))"; }
eq() { # <name> <got> <want>
  if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1: got [$2], want [$3]"; FAILS=$((FAILS + 1)); fi
}

# Runs a command in the copy of the repo layout ($RUN_DIR) with the docker stub
# first on PATH. The words before `--` are environment assignments for that run;
# the attachments settings every run needs are set here, once. The command
# replaces the subshell the call runs in (`$(...)`, `&` or a pipeline), so
# `run_stub ... &` makes $! the command's own pid. Called in the main shell it
# would replace the test run: it refuses.
run_stub() { # [VAR=value ...] -- <command...>
  local -a assignments=()
  [ "${BASHPID:-$$}" != "$$" ] || { echo "run_stub must run in a subshell" >&2; return 2; }
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do assignments+=("$1"); shift; done
  shift
  cd "$RUN_DIR" && exec env PATH="$STUB_DIR:$PATH" COMPOSE_PROJECT_NAME=p ALLOW_EXEC_ATTACHMENTS=1 ATTACHMENTS_HOST_DIR="$RUN_DIR/att" STUB_APP_CTX="${RUN_ROOT:-/nonexistent}/liz-whiteboard" ${assignments[@]+"${assignments[@]}"} "$@"
}

# run.sh through run_stub, polling every second (the words before `--` are
# environment assignments; a later one wins, so RUN_WATCH_INTERVAL=2 overrides).
# The words after `--` are run.sh's arguments. run_sup_timeout ends it after
# <seconds> (exit 124).
run_sup() { # [VAR=value ...] [-- run.sh args...]
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do assignments+=("$1"); shift; done
  [ "$#" -eq 0 ] || shift
  run_stub RUN_WATCH_INTERVAL=1 ${assignments[@]+"${assignments[@]}"} -- bash deploy/run.sh "$@"
}
run_sup_timeout() { # <seconds> [VAR=value ...] [-- run.sh args...]
  local secs="$1"
  local -a assignments=()
  shift
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do assignments+=("$1"); shift; done
  [ "$#" -eq 0 ] || shift
  run_stub RUN_WATCH_INTERVAL=1 ${assignments[@]+"${assignments[@]}"} -- timeout "$secs" bash deploy/run.sh "$@"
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
  "compose -f - --project-directory "*" config --format json") sh "$STUB_FIXTURE_SH" probe ;;
  "compose -f - --project-directory "*" --profile * config --format json --no-env-resolution") sh "$STUB_FIXTURE_SH" ;;
  "compose -f "*" up"*) echo "UP-RAN" >>"$STUB_UP_LOG" ;;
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
# The real script, in a copy of the repo layout (RUN_DIR), with the stub for
# docker. The keys exist, so no openssl is needed.
make_run_dir() {
  RUN_ROOT="$(mktemp -d)"
  RUN_DIR="$RUN_ROOT/liz-whiteboard-mcp"
  # The sibling checkout the app image builds from (build.context: ../liz-whiteboard).
  mkdir -p "$RUN_DIR/deploy" "$RUN_ROOT/liz-whiteboard"
  printf 'stage_key_file() { :; }\n' >"$RUN_ROOT/liz-whiteboard/entrypoint.sh"
  cp "$PWD/../docker-compose.yml" "$RUN_DIR/docker-compose.yml"
  cp "$PWD/run.sh" "$PWD/run-supervisor.sh" "$PWD/run-state.sh" "$PWD/stack-config.sh" "$PWD/edge-probe.sh" "$PWD/trust-config.py" "$RUN_DIR/deploy/"
  printf '%s\n' '-----BEGIN PRIVATE KEY-----' 'dGVzdA==' '-----END PRIVATE KEY-----' >"$RUN_DIR/deploy/oauth-private.pem"
  (umask 077 && printf '%064d\n' 0 >"$RUN_DIR/deploy/oauth-refresh.key")
  printf 'MCP_CLIENT_SECRET=x\n' >"$RUN_DIR/.env"
  # What docker-compose.yml names as a build context or a bind source exists (a missing one is refused).
  mkdir -p "$RUN_DIR/deploy/renderer"
  printf 'FROM scratch\n' >"$RUN_DIR/deploy/renderer/Dockerfile"
  : >"$RUN_DIR/deploy/Caddyfile"
  # run.sh refuses a checkout another account could write: whatever the umask or the host's groups.
  chmod -R go-w "$RUN_DIR"
}
make_run_dir
: >"$STUB_UP_LOG"
out="$(run_stub -- bash deploy/run.sh -d lanproxy 2>&1)"; rc=$?
eq "run.sh -d lanproxy exits 1" "$rc" 1
case "$out" in *ERROR*"lanproxy 0.0.0.0:4877"*) r=refused ;; *) r="[$out]" ;; esac
eq "with the reason" "$r" refused
eq "and never reaches docker compose up" "$(cat "$STUB_UP_LOG")" ""
rm -rf "$STUB_DIR" "$RUN_ROOT"
unset STUB_UP_LOG

echo "== the gate reads one config, and refuses when it cannot be built"
# Compose's view of this stack: `--profile '*' config --no-env-resolution` is the
# only read. A plain `config` lists the default service only, so a profiled
# service on every interface would pass it: the stub answers a plain `config` with
# a loopback-only stack, so a read of it would let the leak through. STUB_MODE
# picks what the one read does. The live state of `docker ps/inspect` is the
# two files live.txt (one INSPECT_FORMAT line per container) and nets.txt (one
# "<network> <driver> <options json>" line per network); `update`, `unpause`
# and `stop` change live.txt the way Docker does, and log what they did.
STUB_DIR="$(mktemp -d)"
export STUB_DIR
cat >"$STUB_DIR/loopback.yml" <<'YML'
name: p
services:
  proxy:
    ports:
      - mode: ingress
        host_ip: 127.0.0.1
        target: 8080
        published: "8080"
    networks:
      default:
        ipv4_address: 10.89.0.254
  app:
    environment:
      TRUSTED_PROXY_IPS: 10.89.0.254
      REQUIRE_NOEXEC_ATTACHMENTS: "1"
    build:
      context: @APPCTX@
  web:
    image: x
  db:
    image: x
  side:
    image: x
YML
sed 's/^      TRUSTED_PROXY_IPS: 10.89.0.254$/      TRUSTED_PROXY_IPS: 10.89.0.254\n      OAUTH_ISSUER: https:\/\/edge.example.test/' "$STUB_DIR/loopback.yml" >"$STUB_DIR/probe.yml"
{
  cat "$STUB_DIR/loopback.yml"
  printf 'networks:\n  default:\n    ipam:\n      config:\n        - subnet: 10.89.0.0/24\n'
} >"$STUB_DIR/pinned.yml"
{
  cat "$STUB_DIR/loopback.yml"
  printf 'networks:\n  lan:\n    driver: macvlan\n    driver_opts:\n      parent: eth0\n'
} >"$STUB_DIR/macvlan.yml"
{
  cat "$STUB_DIR/loopback.yml"
  printf 'networks:\n  routed:\n    driver: bridge\n    driver_opts:\n      com.docker.network.bridge.gateway_mode_ipv6: routed\n  natok:\n    driver: bridge\n    driver_opts:\n      com.docker.network.bridge.gateway_mode_ipv4: nat\n'
} >"$STUB_DIR/routed.yml"
{
  cat "$STUB_DIR/loopback.yml"
  printf 'networks:\n  natok:\n    driver: bridge\n    driver_opts:\n      com.docker.network.bridge.gateway_mode_ipv4: nat\n'
} >"$STUB_DIR/natok.yml"
# A long TRUSTED_PROXY_IPS that compose folds onto a second line (R23-S6): the
# stray entry only there, or Caddy's address there too.
for last in folded:10.89.0.2 foldedok:10.89.0.254; do
  awk -v last="${last#*:}" '/^      TRUSTED_PROXY_IPS: / { print "      TRUSTED_PROXY_IPS: 10.89.0.254, 10.89.0.254, 10.89.0.254, 10.89.0.254, 10.89.0.254,"; print "        " last; next } { print }' \
    "$STUB_DIR/loopback.yml" >"$STUB_DIR/${last%%:*}.yml"
done
cat >"$STUB_DIR/docker" <<'STUB'
#!/bin/sh
D="$STUB_DIR"
# Like the real Docker CLI, which turns INT and TERM back on although its parent
# ignores them: re-run this stub with both at their default.
if [ -n "$STUB_DOCKER_TAKES_SIGNALS" ] && [ -z "$STUB_REEXEC" ]; then
  STUB_REEXEC=1 exec perl -e '$SIG{INT} = "DEFAULT"; $SIG{TERM} = "DEFAULT"; exec "/bin/sh", @ARGV' "$0" "$@"
fi
# The app service builds from STUB_APP_CTX (the resolved config names it, as compose does).
ymlcat() { sed -e "s|@APPCTX@|${STUB_APP_CTX:-/nonexistent}|" -e "s|REQUIRE_NOEXEC_ATTACHMENTS: \"1\"|REQUIRE_NOEXEC_ATTACHMENTS: \"${REQUIRE_NOEXEC_ATTACHMENTS:-1}\"|"; }
setfield() { # <id> <field number> <value>
  awk -v id="$1" -v n="$2" -v v="$3" '$1 == id { $n = v } { print }' "$D/live.txt" >"$D/live.tmp" && mv "$D/live.tmp" "$D/live.txt"
}
case "$*" in
  "compose --profile * config --no-env-resolution")
    echo "env=${MCP_CLIENT_SECRET-unset} dotenv=$(grep -h '^MCP_CLIENT_SECRET=' .env 2>/dev/null | head -c 30)" >>"$D/config.calls"
    case "$STUB_MODE" in
      lanproxy) printf 'name: p\nservices:\n  web:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 8080\n        published: "4944"\n  lanproxy:\n    profiles:\n      - lan\n    ports:\n      - mode: ingress\n        target: 8080\n        published: "4945"\n  prof:\n    profiles:\n      - other\n    image: x\n' ;;
      loopback|probe|pinned|macvlan|routed|natok|folded|foldedok) ymlcat <"$D/$STUB_MODE.yml" ;;
      badproxy) sed 's|TRUSTED_PROXY_IPS: 10.89.0.254|TRUSTED_PROXY_IPS: 10.99.0.5|' "$D/loopback.yml" | ymlcat ;;
      stray-*) sed "s|TRUSTED_PROXY_IPS: 10.89.0.254|TRUSTED_PROXY_IPS: ${STUB_MODE#stray-}|" "$D/loopback.yml" | ymlcat ;;
      jsonfail) ymlcat <"$D/loopback.yml" ;;
      noproxy) grep -v TRUSTED_PROXY_IPS "$D/loopback.yml" | ymlcat ;;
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
  # Tripwires: the gate reads only the one config above. A plain `config` or a
  # read without --no-env-resolution would let the leak through.
  "compose --profile * config")
    echo 'env file /srv/nope.env not found' >&2
    exit 1
    ;;
  "compose config")
    printf 'name: p\nservices:\n  web:\n    ports:\n      - mode: ingress\n        host_ip: 127.0.0.1\n        target: 8080\n        published: "4944"\n'
    ;;
  # The secrets probe of run.sh, and the gate's read of the saved config (stdin) as JSON: the shipped stack, built from STUB_APP_CTX.
  "compose -f - --project-directory "*" config --format json") sh "$STUB_FIXTURE_SH" probe ;;
  "compose -f - --project-directory "*" --profile * config --format json --no-env-resolution")
    [ "$STUB_MODE" != jsonfail ] || { echo 'json read failed' >&2; exit 1; }
    # What a writer of the saved config could do between the gate and up: loosen its mode, or put a link in its place.
    [ -z "$STUB_JSON_CHMOD" ] || chmod 644 "$STUB_JSON_CHMOD"
    [ -z "$STUB_JSON_LINK" ] || { rm -f "$STUB_JSON_LINK"; ln -s "$D/victim" "$STUB_JSON_LINK"; }
    sh "$STUB_FIXTURE_SH"
    ;;
  "compose -f "*" up"*)
    # An `up` that ignores SIGTERM ignores it from its first statement; the tests that use it
    # make the offender appear (STUB_UP_LATE) only after this line, so no TERM can come sooner.
    [ -z "$STUB_UP_IGNORES_TERM" ] || trap '' TERM
    cp "$3" "$D/up.config.yml"
    echo "UP-RAN $*" >>"$STUB_UP_LOG"
    echo "git_info=${BUILDX_GIT_INFO-unset} dirty=${BUILDX_GIT_CHECK_DIRTY-unset}" >"$D/up.env"
    echo $$ >"$D/up.pid"
    echo "stub: compose up is running"
    [ -z "$STUB_UP_SAYS" ] || { printf 'up says \033[2J\302\233 end\n'; exit 1; }
    # The web container moves to 0.0.0.0 STUB_UP_LATE seconds after up starts (only the poll can see it in time).
    if [ -n "$STUB_UP_LATE" ]; then
      ( sleep "$STUB_UP_LATE"; awk '{ sub(/127\.0\.0\.1\|4944/, "0.0.0.0|4944"); print }' "$D/live.txt" >"$D/live.late" && mv "$D/live.late" "$D/live.txt" ) &
    fi
    # An `up` whose CLI ignores SIGTERM (it does not pass it on, as with stdout on a terminal) and whose compose plugin is a child: only a signal to the child ends it.
    if [ -n "$STUB_UP_PLUGIN" ]; then
      sleep 30 &
      echo $! >"$D/plugin.pid"
      trap '' TERM
      wait
      exit 0
    fi
    # An `up` that ignores SIGTERM: only SIGKILL ends it.
    if [ -n "$STUB_UP_IGNORES_TERM" ]; then
      exec >/dev/null 2>&1 # a killed run.sh must not leave its caller waiting on this pipe
      while :; do sleep 1; done
    fi
    # `up` recreates the web container: a new start time.
    [ -z "$STUB_UP_CHANGES" ] || echo 2 >"$D/started.aaa111"
    # A plugin process under `up` that ignores SIGTERM and changes a container after the CLI is gone.
    if [ -n "$STUB_UP_STRAGGLER" ]; then
      ( trap '' TERM; sleep "$STUB_UP_STRAGGLER"; echo 3 >"$D/started.aaa111" ) >/dev/null 2>&1 &
      echo $! >"$D/straggler.pid"
    fi
    # Container output: STUB_UP_NOISY chunks of about 100 KB, ten a second.
    if [ -n "$STUB_UP_NOISY" ]; then
      n=0
      while [ "$n" -lt "$STUB_UP_NOISY" ]; do
        awk -v n="$n" 'BEGIN { for (i = 0; i < 1000; i++) print "container log line " n "-" i " xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" }'
        sleep 0.1
        n=$((n + 1))
      done
    fi
    # An `up` that ends after STUB_DETACHED_SECS leaving the web container on 0.0.0.0, and makes `ps` slow from then on.
    if [ -n "$STUB_UP_FINAL" ]; then
      sleep "${STUB_DETACHED_SECS:-1}"
      awk '{ sub(/127\.0\.0\.1\|4944/, "0.0.0.0|4944"); print }' "$D/live.txt" >"$D/live.tmp" && mv "$D/live.tmp" "$D/live.txt"
      : >"$D/slowps"
      exit 0
    fi
    # `up --remove-orphans` removes the containers whose service the config does not name.
    if [ -n "$STUB_UP_REMOVES" ]; then
      sleep 1
      awk -v svc="$STUB_UP_REMOVES" '$6 != svc' "$D/live.txt" >"$D/live.tmp" && mv "$D/live.tmp" "$D/live.txt"
    fi
    # An `up` that returns 0 with the web container created and not started.
    [ -z "$STUB_UP_UNSTARTED" ] || setfield aaa111 3 created
    # An attached `up` stays until it gets SIGTERM; a detached one returns at once, or
    # after STUB_DETACHED_SECS (`up -d --wait` waiting for a healthcheck).
    case " $* " in
      *" -d "*) [ -z "$STUB_DETACHED_SECS" ] || exec sleep "$STUB_DETACHED_SECS" ;;
      *) exec sleep "${STUB_UP_SECS:-20}" ;;
    esac
    ;;
  "compose -f "*" -p p --profile * stop" | "compose -p p --profile * stop")
    echo "$*" >"$D/stop.args"
    [ -z "$STUB_STOP_SAYS" ] || printf 'stop says \033[2J\302\233 end\n'
    [ -z "$STUB_PROJECT_STOP_FAILS" ] || exit 1
    echo "STOPPED" >>"$STUB_UP_LOG"
    [ -n "$STUB_STOP_KEEPS" ] || [ ! -f "$D/live.txt" ] || { awk '$3 == "running" || $3 == "paused" { $3 = "exited" } { print }' "$D/live.txt" >"$D/live.stop" && mv "$D/live.stop" "$D/live.txt"; }
    ;;
  "ps -q --filter label=com.docker.compose.project=p")
    awk '$3 == "running" {print $1}' "$D/live.txt" ;;
  # The containers started from this checkout; STUB_FOREIGN is one started from another directory.
  "ps -q --filter label=com.docker.compose.project=p --filter label=com.docker.compose.project.working_dir=$(pwd -P)")
    awk -v other="$STUB_FOREIGN" '$3 == "running" && $1 != other { print $1 }' "$D/live.txt" ;;
  "ps --format {{.Names}} --filter label=com.docker.compose.project=p --filter label=com.docker.compose.project.working_dir=$(pwd -P)")
    awk -v other="$STUB_FOREIGN" '$3 == "running" && $1 != other { sub(/^\//, "", $2); print $2 }' "$D/live.txt" ;;
  # Created and never started; rm removes them.
  "ps -a -q --filter label=com.docker.compose.project=p --filter label=com.docker.compose.oneoff=False --filter status=created")
    awk '$3 == "created" { print $1 }' "$D/live.txt" ;;
  "rm "*)
    shift
    for id in "$@"; do
      echo "RM $id" >>"$STUB_UP_LOG"
      awk -v id="$id" '$1 != id' "$D/live.txt" >"$D/live.tmp" && mv "$D/live.tmp" "$D/live.txt"
    done ;;
  # What run.sh -d notes before `up`, and compares when the update is cancelled: the daemon's clock,
  # the project's containers with their start times (started.<id>), and the events (events.txt).
  "info -f {{.SystemTime}}")
    [ -z "$STUB_INFO_SLEEP" ] || sleep "$STUB_INFO_SLEEP"
    [ -z "$STUB_INFO_FAILS" ] || exit 1
    echo 2026-01-01T00:00:00.000000000Z ;;
  "ps -a -q --no-trunc --filter label=com.docker.compose.project=p --filter label=com.docker.compose.oneoff=False")
    [ ! -s "$D/live.txt" ] || cut -d' ' -f1 "$D/live.txt" ;;
  "inspect -f {{.Id}} {{.State.Status}} {{.State.StartedAt}} "*)
    shift 3
    for id in "$@"; do
      echo "$id $(awk -v id="$id" '$1 == id { print $3 }' "$D/live.txt") $(cat "$D/started.$id" 2>/dev/null || echo 1)"
    done ;;
  # Refused like Docker refuses it when the window is upside down: the clock here has stepped back.
  "events --since 1 --until "*) cat "$D/events.txt" 2>/dev/null ;;
  "events "*) echo 'Error: `since` time cannot be after `until` time' >&2; exit 1 ;;
  "ps --format {{.Names}} --filter label=com.docker.compose.project=p")
    awk '$3 == "running" { sub(/^\//, "", $2); print $2 }' "$D/live.txt" ;;
  "ps -a -q --filter label=com.docker.compose.project=p")
    [ "$STUB_FAIL" != list ] || exit 1
    [ "$STUB_FAIL" != list_after_stop ] || [ ! -e "$D/stopped" ] || exit 1
    [ "$STUB_FAIL" != hang ] || exec sleep 30
    if [ "$STUB_FAIL" = signals3 ]; then
      n="$(cat "$D/signals3" 2>/dev/null || echo 0)"
      echo $((n + 1)) >"$D/signals3"
      [ "$n" -ge 3 ] || exit 130
    fi
    if [ "$STUB_FAIL" = list_once ] && [ ! -e "$D/listfailed" ]; then : >"$D/listfailed"; exit 1; fi
    [ ! -e "$D/slowps" ] || sleep 2
    [ ! -s "$D/live.txt" ] || cut -d' ' -f1 "$D/live.txt"
    ;;
  "inspect -f {{.State.Status}} "*)
    awk -v id="$4" '$1 == id { print $3 }' "$D/live.txt"
    ;;
  "inspect -f "*)
    [ "$STUB_FAIL" != inspect ] || exit 1
    shift 3
    # One container vanishes between the list and the first inspect.
    if [ -n "$STUB_VANISH" ] && [ ! -e "$D/vanished" ]; then
      : >"$D/vanished"
      awk -v id="$STUB_VANISH" '$1 != id' "$D/live.txt" >"$D/live.tmp" && mv "$D/live.tmp" "$D/live.txt"
    fi
    rc=0
    for id in "$@"; do
      line="$(awk -v id="$id" '$1 == id' "$D/live.txt")"
      if [ -n "$line" ]; then
        printf '%s\n' "$line"
        # A label with a line break: the record comes out as two lines.
        if [ -n "$STUB_SPLIT" ] && [ "$id" = aaa111 ]; then printf '0.0.0.0|4944/8080/tcp net:p_default\n'; fi
      else echo "Error: No such object: $id" >&2; rc=1; fi
    done
    exit "$rc"
    ;;
  'network inspect -f {{printf "%q" .Name}} '*)
    awk -v n="$5" '$1 == n { found = 1 } END { exit !found }' "$D/nets.txt" || exit 1
    printf '"%s"\n' "$5"
    ;;
  "network inspect -f "*)
    awk -v n="$5" '$1 == n { sub(/^[^ ]+ /, ""); print; found = 1 } END { exit !found }' "$D/nets.txt" || exit 1
    ;;
  "update --restart=no "*)
    shift 2
    [ "$STUB_UPDATE_FAILS" != silent ] || exit 3
    [ -z "$STUB_UPDATE_FAILS" ] || { echo "update failed" >&2; exit 1; }
    for id in "$@"; do echo "UPDATE $id" >>"$STUB_UP_LOG"; setfield "$id" 4 no; done
    ;;
  "unpause "*)
    [ -z "$STUB_UNPAUSE_FAILS" ] || { echo "unpause failed" >&2; exit 1; }
    echo "UNPAUSE $2" >>"$STUB_UP_LOG"; setfield "$2" 3 running
    ;;
  "stop "*)
    shift
    [ -z "$STUB_STOP_FAILS" ] || { echo "stop failed" >&2; exit 1; }
    : >"$D/stopped"
    for id in "$@"; do echo "STOP $id" >>"$STUB_UP_LOG"; setfield "$id" 3 exited; done
    # A container `up` created after the snapshot appears while the first one is stopped.
    if [ -n "$STUB_STOP_ADDS" ] && [ ! -e "$D/added" ]; then
      : >"$D/added"
      printf 'eee555 /p-late-1 running unless-stopped p_default late 0.0.0.0|4950/9000/tcp net:p_default\n' >>"$D/live.txt"
    fi
    ;;
esac
exit 0
STUB
chmod +x "$STUB_DIR/docker"
printf '#!/bin/sh\nexit 7\n' >"$STUB_DIR/curl"
chmod +x "$STUB_DIR/curl"
export STUB_UP_LOG="$STUB_DIR/up.log"
make_run_dir
run_with_mode() { # <what the one read does> [run.sh args]; the live state is what set_live wrote
  local mode="$1"; shift
  : >"$STUB_UP_LOG"
  out="$(run_sup STUB_MODE="$mode" -- -d "$@" 2>&1)"; rc=$?
}
run_attached() { # <read mode> : run.sh without -d
  : >"$STUB_UP_LOG"
  out="$(run_sup STUB_MODE="$1" STUB_UP_SECS=4 2>&1)"; rc=$?
}
# The containers Docker would report: the web container in the given state, a db beside it.
set_live() { # <state> <restart policy> <network mode> <tokens, space separated> [networks]
  local nets="${5:-net:p_default}"
  printf 'aaa111 /p-web-1 %s %s %s web %s %s\nbbb222 /p-db-1 running unless-stopped p_default db net:p_default\n' "$1" "$2" "$3" "$4" "$nets" >"$STUB_DIR/live.txt"
  printf 'p_default bridge {"com.docker.network.bridge.enable_icc":"true"}\n' >"$STUB_DIR/nets.txt"
}
state_of() { awk -v id="$1" '$1 == id { print $3 }' "$STUB_DIR/live.txt"; } # <id>
restart_of() { awk -v id="$1" '$1 == id { print $4 }' "$STUB_DIR/live.txt"; } # <id>
log_count() { grep -cE -- "$1" "$STUB_UP_LOG" || true; } # <extended regex>
reset_live() { set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"; }
reset_live
run_with_mode lanproxy lanproxy # the second word is the service name run.sh forwards to `up`
eq "a profiled service on every interface, another profile with a missing env_file: run.sh -d lanproxy exits 1" "$rc" 1
case "$out" in *ERROR*"lanproxy every interface:4945"*) r=judged ;; *) r="[$out]" ;; esac
eq "lanproxy is judged and named" "$r" judged
eq "and never reaches docker compose up" "$(cat "$STUB_UP_LOG")" ""
run_with_mode loopback
eq "a loopback-only stack: run.sh exits 0" "$rc" 0
case "$(cat "$STUB_UP_LOG")" in "UP-RAN "*) r=ran ;; *) r="[$(cat "$STUB_UP_LOG")]" ;; esac
eq "and up ran" "$r" ran
for mode in noflag empty fail; do
  run_with_mode "$mode"
  eq "the read fails ($mode): run.sh exits 1, though plain config is loopback only" "$rc" 1
  case "$out" in *"unknown flag: --no-env-resolution"*"v2.35.0"*|*"mapping values are not allowed"*|*"no services in the config"*|*"env file /srv/nope.env not found"*"remove the env_file from the compose file"*) r=prints-compose-error ;; *) r="[$out]" ;; esac
  eq "and prints compose's error ($mode)" "$r" prints-compose-error
  eq "and never reaches docker compose up ($mode)" "$(cat "$STUB_UP_LOG")" ""
  case "$mode" in
    noflag) case "$out" in *"v2.24"*) r="[still says v2.24]" ;; *"v2.35.0"*) r=hint ;; *) r="[$out]" ;; esac ;;
    *) case "$out" in *"v2.35"*|*"v5.0.0"*) r="[hint on an unrelated failure: $out]" ;; *) r=no-hint ;; esac ;;
  esac
  case "$mode" in noflag) eq "the version hint names v2.35.0, not v2.24 ($mode)" "$r" hint ;; *) eq "no version hint over a different failure ($mode)" "$r" no-hint ;; esac
done
run_with_mode envtype
case "$out" in *"remove the env_file from the compose file"*) r="[wrong remedy for a type error]" ;; *) r=no-create-hint ;; esac
eq "an env_file error that is not a missing file gets no remove-the-env_file hint" "$r" no-create-hint
run_with_mode envfile
eq "a missing env_file fails the read: run.sh exits 1" "$rc" 1
case "$out" in *"env file /srv/nope.env not found"*"remove the env_file from the compose file (the content gate refuses every env_file)"*) r=says-remove ;; *) r="[$out]" ;; esac
eq "and the message says to remove the env_file" "$r" says-remove
case "$out" in *"needs Compose v2.35.0"*) r="[version hint]" ;; *) r=no-version-hint ;; esac
eq "without a version hint" "$r" no-version-hint
eq "and never reaches up" "$(cat "$STUB_UP_LOG")" ""

echo "== network_mode host or an outside container is refused before up"
unset ALLOW_LAN_PROXY
run_with_mode hostnet
eq "a service on network_mode: host: run.sh exits 1" "$rc" 1
case "$out" in *ERROR*"web network_mode: host (listens on every host interface)"*) r=names-web ;; *) r="[$out]" ;; esac
eq "and names the service, with the reason for host" "$r" names-web
eq "before up runs" "$(cat "$STUB_UP_LOG")" ""
run_with_mode containernet
eq "network_mode: container:<name> exits 1" "$rc" 1
case "$out" in *ERROR*"web network_mode: container:other (shares the network of a container outside this stack)"*) r=names-web ;; *) r="[$out]" ;; esac
eq "and names it, with the reason for a container, not the host-network one" "$r" names-web
case "$out" in *"web network_mode: container:other (listens on every host interface)"*) r="[host wording for a container]" ;; *) r=own-wording ;; esac
eq "the host-interface wording is not used for container:" "$r" own-wording
eq "before up runs" "$(cat "$STUB_UP_LOG")" ""
run_with_mode servicenet
eq "network_mode: service:web inside the stack passes" "$rc" 0
ALLOW_LAN_PROXY=1 run_with_mode hostnet
eq "network_mode: host with ALLOW_LAN_PROXY=1 passes" "$rc" 0
case "$out" in *WARNING*"web network_mode: host"*) r=warns ;; *) r="[$out]" ;; esac
eq "and warns" "$r" warns

echo "== a network that gives a LAN address is refused before up (R18-S3)"
unset ALLOW_LAN_PROXY
run_with_mode macvlan
eq "driver macvlan: run.sh exits 1" "$rc" 1
case "$out" in *ERROR*"network lan: driver macvlan"*) r=names-network ;; *) r="[$out]" ;; esac
eq "and names the network and the driver" "$r" names-network
eq "before up runs" "$(cat "$STUB_UP_LOG")" ""
run_with_mode routed
eq "gateway_mode_ipv6 routed: run.sh exits 1" "$rc" 1
case "$out" in *ERROR*"network routed: gateway_mode_ipv6 routed"*) r=names-network ;; *) r="[$out]" ;; esac
eq "and names it" "$r" names-network
case "$out" in *"network natok"*) r="[named the nat network]" ;; *) r=only-offender ;; esac
eq "while gateway_mode_ipv4 nat is not an offender" "$r" only-offender
run_with_mode natok
eq "a network with gateway_mode nat passes" "$rc" 0
ALLOW_LAN_PROXY=1 run_with_mode macvlan
eq "macvlan with ALLOW_LAN_PROXY=1 starts" "$rc" 0
case "$out" in *WARNING*"network lan: driver macvlan"*) r=warns ;; *) r="[$out]" ;; esac
eq "and warns" "$r" warns
unset ALLOW_LAN_PROXY
parse_stack_config "$(printf 'name: p\nservices:\n  web:\n    image: x\nnetworks:\n  a:\n    driver: ipvlan\n  b:\n    driver: host\n  c:\n    driver_opts:\n      com.docker.network.bridge.gateway_mode_ipv4: nat-unprotected\n  d:\n    driver: bridge\n')"
eq "ipvlan, host and nat-unprotected are refused, a plain bridge is not" "$(tr '\n' ',' <<<"$ALL_NETWORK_OFFENDERS")" "network a: driver ipvlan,network b: driver host,network c: gateway_mode_ipv4 nat-unprotected,"
eq "the same judge reads docker network inspect JSON" "$(network_lan_reason bridge '{"com.docker.network.bridge.gateway_mode_ipv6":"routed"}')" "gateway_mode_ipv6 routed"
network_lan_reason bridge '{"com.docker.network.bridge.gateway_mode_ipv4":"nat","x":"routed"}' >/dev/null; eq "a routed value of another key does not count" "$?" 1
network_lan_reason bridge '{"com.docker.network.bridge.default_bridge":"true"}' >/dev/null; eq "the default bridge's options are fine" "$?" 1

echo "== the address the app trusts is checked before up"
run_with_mode badproxy
eq "a TRUSTED_PROXY_IPS outside the stack subnet: run.sh exits 1" "$rc" 1
case "$out" in *ERROR*"TRUSTED_PROXY_IPS (10.99.0.5) is outside the stack subnet 10.89.0.0/24"*) r=says-why ;; *) r="[$out]" ;; esac
eq "and says why" "$r" says-why
eq "before up runs" "$(cat "$STUB_UP_LOG")" ""
# R22-S4 live in run.sh: a TRUSTED_PROXY_IPS from the shell or .env replaces Caddy's address in compose.
for v in 10.89.0.2 ::1 fd00::/8 10.89.0.254,192.168.1.0/24 0.0.0.0/0 10.89.0.0/24; do
  run_with_mode "stray-$v"
  eq "a stray TRUSTED_PROXY_IPS ($v): run.sh exits 1" "$rc" 1
  case "$out" in *ERROR*"TRUSTED_PROXY_IPS"*) r=says-why ;; *) r="[$out]" ;; esac
  eq "and says why ($v)" "$r" says-why
  eq "before up runs ($v)" "$(cat "$STUB_UP_LOG")" ""
done
run_with_mode loopback
case "$out" in *"the app trusts 10.89.0.254 (Caddy) for X-Forwarded-For"*) r=caddy ;; *) r="[$out]" ;; esac
eq "Caddy's own address is shown as Caddy (R22-7)" "$r" caddy
run_with_mode stray-10.89.0.128/25
eq "a range that holds Caddy is accepted: run.sh exits 0" "$rc" 0
case "$out" in *"the app trusts 10.89.0.128/25 (a range that holds Caddy, 10.89.0.254)"*) r=says-range ;; *) r="[$out]" ;; esac
eq "and the banner does not call the range Caddy (R22-7)" "$r" says-range
case "$(cat "$STUB_UP_LOG")" in "UP-RAN "*) r=ran ;; *) r="[$(cat "$STUB_UP_LOG")]" ;; esac
eq "and up ran" "$r" ran
run_with_mode noproxy
eq "no TRUSTED_PROXY_IPS on the app: run.sh still starts" "$rc" 0
case "$out" in *WARNING*"no TRUSTED_PROXY_IPS"*) r=warns ;; *) r="[$out]" ;; esac
eq "and warns that every client shares Caddy's key" "$r" warns
eq "an address in the subnet is fine" "$(proxy_address_problem 10.89.0.0/24 10.89.0.1 10.89.0.254)" ""
case "$(proxy_address_problem 10.89.0.0/24 10.89.0.1 10.89.0.1)" in "ERROR "*"gateway"*) r=refused ;; *) r=missed ;; esac
eq "the gateway is refused" "$r" refused
# R22-S4: the trusted value must be Caddy (the pinned address) or a range that holds it.
pa() { proxy_address_problem 10.89.0.0/24 10.89.0.1 "$1" "${2-10.89.0.254}"; } # <trusted value> [proxy address]
eq "the pinned address as a /32 range is fine" "$(pa 10.89.0.254/32)" ""
eq "a range that holds Caddy and not the gateway is fine" "$(pa 10.89.0.128/25)" ""
eq "the pinned address twice, comma or space separated, is fine" "$(pa '10.89.0.254, 10.89.0.254 10.89.0.128/25')" ""
for v in 10.89.0.2 10.89.0.3/32 ::1 fd00::2 fd00::/8 ::ffff:10.89.0.254 10.89.0.0/25 192.168.1.0/24 192.168.1.5 localhost 10.89.0.254,192.168.1.0/24 10.89.0.254,10.89.0.2 10.89.0.254,fd00::1 10.89.0.128/26; do
  case "$(pa "$v")" in "ERROR "*) r=refused ;; *) r="[$(pa "$v")]" ;; esac
  eq "a stray TRUSTED_PROXY_IPS ($v) is refused" "$r" refused
done
for v in 0.0.0.0/0 10.0.0.0/8 10.89.0.0/24; do
  case "$(pa "$v")" in "ERROR "*"contains the network gateway"*) r=refused ;; *) r="[$(pa "$v")]" ;; esac
  eq "a range that holds the gateway ($v) is refused, as the app refuses it" "$r" refused
done
case "$(pa 010.089.0.254)" in "ERROR "*"leading zero"*) r=refused ;; *) r="[$(pa 010.089.0.254)]" ;; esac
eq "an octet with a leading zero (octal to bash arithmetic) is refused" "$r" refused
case "$(pa 10.89.0.254 10.89.0.1)" in "ERROR STACK_PROXY_IP"*"gateway"*) r=refused ;; *) r="[$(pa 10.89.0.254 10.89.0.1)]" ;; esac
eq "a pinned proxy address that is the gateway is refused" "$r" refused
case "$(pa 10.99.0.9 10.99.0.9)" in "ERROR STACK_PROXY_IP"*"outside the stack subnet"*) r=refused ;; *) r="[$(pa 10.99.0.9 10.99.0.9)]" ;; esac
eq "a pinned proxy address outside the subnet is refused" "$r" refused
case "$(pa 10.89.0.128/26)" in "ERROR "*"does not contain Caddy (10.89.0.254)"*) r=names-caddy ;; *) r="[$(pa 10.89.0.128/26)]" ;; esac
eq "the message names Caddy's address" "$r" names-caddy
eq "with no pinned address given, an address of the subnet is judged as before" "$(pa 10.89.0.2 '')" ""
eq "service_ipv4_address reads the proxy's pinned address" "$(service_ipv4_address proxy "$(printf 'services:\n  app:\n    networks:\n      default:\n        ipv4_address: 10.89.0.9\n  proxy:\n    networks:\n      default:\n        ipv4_address: "10.89.0.254"\n')")" "10.89.0.254"
parse_stack_config "$(config p '      EDGE_TRUSTED_PROXY: 10.89.0.1/32' 10.89.0.0/24 10.89.0.1)"
eq "without a pinned address in the config, WANT_PROXY_IP is empty (nothing to compare with)" "$WANT_PROXY_IP" ""

echo "== after up, what is listening or can come back is judged, whatever started it"
unset ALLOW_LAN_PROXY
# <name> <state> <restart> <mode> <tokens> -> must be refused, and the offender neutralised
check_refused() { # <name> <state> <restart> <network mode> <tokens> [networks]
  set_live "$2" "$3" "$4" "$5" "${6:-net:p_default}"
  run_with_mode loopback
  eq "$1: run.sh -d exits 1" "$rc" 1
  eq "$1: the project is stopped, not removed" "$(log_count '^STOPPED$')" 1
  case "$out" in *ERROR*"after start"*) r=refused ;; *) r="[$out]" ;; esac
  eq "$1: with the reason" "$r" refused
  eq "$1: the offender gets restart policy no" "$(log_count '^UPDATE aaa111$')" 1
  eq "$1: and is stopped" "$(log_count '^STOP aaa111$')" 1
  eq "$1: restart policy is no afterwards" "$(restart_of aaa111)" no
  eq "$1: and it is not running" "$(state_of aaa111)" exited
  eq "$1: the loopback db is not touched" "$(restart_of bbb222)" unless-stopped
}
check_refused "a 0.0.0.0 container" running unless-stopped p_default "0.0.0.0|4944/8080/tcp"
check_refused "an empty HostIp" running unless-stopped p_default "|4944/8080/tcp"
check_refused "a published :: binding" running unless-stopped p_default "127.0.0.1|4944/8080/tcp ::|4944/8080/tcp"
check_refused "network_mode host" running unless-stopped host ""
check_refused "network_mode of an outside container" running unless-stopped container:elsewhere ""
check_refused "a container in restart back-off (runtime Ports empty, PortBindings 0.0.0.0) [R18-S1]" restarting always p_default "0.0.0.0|4944/8080/tcp"
check_refused "a paused container [R18-S1]" paused no p_default "|4944/8080/tcp"
check_refused "an exited container with restart always [R18-S2]" exited always p_default "0.0.0.0|4944/8080/tcp"
check_refused "an exited container with restart unless-stopped" exited unless-stopped p_default "0.0.0.0|4944/8080/tcp"
check_refused "an exited container with restart on-failure" exited on-failure p_default "0.0.0.0|4944/8080/tcp"
STUB_UP_UNSTARTED=1 check_refused "a container up created and did not start, with restart always" running always p_default "0.0.0.0|4944/8080/tcp"
check_refused "docker run -P" running unless-stopped p_default "publishall"
set_live paused no p_default "|4944/8080/tcp"; run_with_mode loopback
eq "a paused offender is unpaused before it is stopped" "$(grep -n -e '^UNPAUSE aaa111$' -e '^STOP aaa111$' "$STUB_UP_LOG" | cut -d: -f2 | tr '\n' ',')" "UNPAUSE aaa111,STOP aaa111,"
case "$(grep -n -e '^UPDATE aaa111$' -e '^UNPAUSE aaa111$' "$STUB_UP_LOG" | cut -d: -f2 | tr '\n' ',')" in "UPDATE aaa111,UNPAUSE aaa111,") r=update-first ;; *) r="[$(cat "$STUB_UP_LOG")]" ;; esac
eq "and restart policy no comes first" "$r" update-first
echo "-- a container that is not an offender is not named, whatever state it is in"
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"; run_with_mode loopback
case "$out" in *"p-web-1 0.0.0.0:4944"*) r=names-binding ;; *) r="[$out]" ;; esac
eq "a 0.0.0.0 container is named with its binding" "$r" names-binding
case "$out" in *"p-db-1"*) r="[named the loopback container]" ;; *) r=only-offender ;; esac
eq "and the loopback db is not named" "$r" only-offender
for state in "running unless-stopped" "restarting always" "paused no" "exited unless-stopped" "exited always" "exited no" "created no" "exited on-failure"; do
  set_live $state p_default "127.0.0.1|4944/8080/tcp"; run_with_mode loopback
  eq "a loopback-only container ($state) passes" "$rc" 0
done
echo "-- what the gate leaves behind does not block the next run"
set_live exited no p_default "0.0.0.0|4944/8080/tcp"; run_with_mode loopback
eq "an exited container with restart policy no is the gate's own leftover: run.sh -d exits 0" "$rc" 0
eq "and nothing is stopped" "$(log_count '^STOPPED$')" 0
set_live restarting always p_default "0.0.0.0|4944/8080/tcp"; run_with_mode loopback
eq "after an offence run.sh exits 1" "$rc" 1
run_with_mode loopback
eq "and the same containers, left as the gate stopped them, do not block the rerun" "$rc" 0
echo "-- the gate says so when it could not neutralise an offender [R18-8]"
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"; STUB_STOP_FAILS=1 run_with_mode loopback
eq "docker stop fails: run.sh exits 1" "$rc" 1
case "$out" in *ERROR*"docker stop"*"failed"*) r=says-stop ;; *) r="[$out]" ;; esac
eq "and prints an ERROR for the failed stop" "$r" says-stop
case "$out" in *ERROR*"p-web-1 is still listening or can start again"*) r=checks-after ;; *) r="[$out]" ;; esac
eq "and checks after the stop that it is gone, naming the container" "$r" checks-after
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"; STUB_UPDATE_FAILS=1 run_with_mode loopback
case "$out" in *ERROR*"restart=no"*"failed"*) r=says-update ;; *) r="[$out]" ;; esac
eq "docker update fails: an ERROR says the container can start again" "$r" says-update
set_live paused no p_default "|4944/8080/tcp"; STUB_UNPAUSE_FAILS=1 run_with_mode loopback
case "$out" in *ERROR*"could not unpause"*) r=says-unpause ;; *) r="[$out]" ;; esac
eq "docker unpause fails: an ERROR says so" "$r" says-unpause
echo "-- a network with a LAN address is judged live too [R18-S3]"
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp" "net:lanmac"
printf 'lanmac macvlan {"parent":"eth0"}\n' >>"$STUB_DIR/nets.txt"
run_with_mode loopback
eq "a container on a macvlan network: run.sh exits 1" "$rc" 1
case "$out" in *"p-web-1 network lanmac: driver macvlan"*) r=names-network ;; *) r="[$out]" ;; esac
eq "naming the network and its driver" "$r" names-network
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp" "net:routednet"
printf 'routednet bridge {"com.docker.network.bridge.gateway_mode_ipv4":"routed"}\n' >>"$STUB_DIR/nets.txt"
run_with_mode loopback
eq "a bridge with gateway_mode_ipv4 routed: run.sh exits 1" "$rc" 1
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp" "net:unprot"
printf 'unprot bridge {"com.docker.network.bridge.gateway_mode_ipv6":"nat-unprotected"}\n' >>"$STUB_DIR/nets.txt"
run_with_mode loopback
eq "a bridge with gateway_mode_ipv6 nat-unprotected: run.sh exits 1" "$rc" 1
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp" "net:gone"
run_with_mode loopback
eq "a running container on a network that cannot be read: run.sh exits 1" "$rc" 1
case "$out" in *"p-web-1 network gone could not be inspected"*) r=says-unreadable ;; *) r="[$out]" ;; esac
eq "and says it could not be inspected" "$r" says-unreadable
set_live exited no p_default "127.0.0.1|4944/8080/tcp" "net:gone"
run_with_mode loopback
eq "a stopped container (restart no) on a network that is gone is not judged" "$rc" 0
echo "-- the list or the inspect cannot be read"
reset_live; STUB_FAIL=list run_with_mode loopback
eq "the container list fails: run.sh exits 1" "$rc" 1
case "$out" in *"the containers of the project could not be listed"*) r=says-list ;; *) r="[$out]" ;; esac
eq "and says so" "$r" says-list
reset_live; STUB_FAIL=inspect run_with_mode loopback
eq "docker inspect fails for good: run.sh exits 1" "$rc" 1
case "$out" in *"the containers of the project could not be inspected"*) r=says-inspect ;; *) r="[$out]" ;; esac
eq "and says so" "$r" says-inspect
echo "-- a container that vanishes between the list and the inspect is listed again [R18-9]"
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"
rm -f "$STUB_DIR/vanished"; STUB_VANISH=bbb222 run_with_mode loopback
eq "the project is not stopped for it: run.sh exits 0" "$rc" 0
eq "and nothing is stopped" "$(log_count '^STOPPED$')" 0
case "$out" in *"could not be inspected"*) r="[reported]" ;; *) r=quiet ;; esac
eq "and nothing is reported" "$r" quiet
reset_live
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"
printf 'ccc333 /p-extra-1 running unless-stopped p_default extra 0.0.0.0|4993/9000/tcp net:p_default\n' >>"$STUB_DIR/live.txt"
run_with_mode loopback
eq "an orphan on 0.0.0.0 that up could not remove: the final check refuses (run.sh -d exits 1)" "$rc" 1
case "$out" in *"p-extra-1 0.0.0.0:4993"*) r=names-binding ;; *) r="[$out]" ;; esac
eq "naming the binding" "$r" names-binding
case "$(cat "$STUB_UP_LOG")" in *"--remove-orphans"*) r=removes-orphans ;; *) r=no ;; esac
eq "up always gets --remove-orphans" "$r" removes-orphans
echo "-- ALLOW_LAN_PROXY=1 judges and warns [R18-4]"
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp ::|4944/8080/tcp"
ALLOW_LAN_PROXY=1 run_with_mode loopback --no-recreate
eq "an old 0.0.0.0 and :: container with ALLOW_LAN_PROXY=1: run.sh exits 0" "$rc" 0
case "$out" in *WARNING*"after start"*"p-web-1 0.0.0.0:4944"*"p-web-1 [::]:4944"*) r=warns-both ;; *) r="[$out]" ;; esac
eq "and a WARNING names both bindings" "$r" warns-both
eq "and nothing is stopped or changed" "$(log_count '^(STOPPED|UPDATE|STOP )')" 0
reset_live
ALLOW_LAN_PROXY=1 run_with_mode loopback
case "$out" in *"WARNING: after start"*) r="[warned for a clean stack]" ;; *) r=quiet ;; esac
eq "a clean stack with ALLOW_LAN_PROXY=1 prints no live warning" "$r" quiet
echo "-- the same checks, with --no-recreate"
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp ::|4944/8080/tcp"
run_with_mode loopback --no-recreate
case "$out" in *"p-web-1 0.0.0.0:4944"*"p-web-1 [::]:4944"*) r=names-both ;; *) r="[$out]" ;; esac
eq "--no-recreate keeping an old 0.0.0.0 and :: binding: both named" "$r" names-both
case "$(cat "$STUB_UP_LOG")" in *"--no-recreate"*"STOPPED"*) r=ran-then-stopped ;; *) r="[$(cat "$STUB_UP_LOG")]" ;; esac
eq "and up ran before the stop" "$r" ran-then-stopped
reset_live
run_with_mode loopback
eq "a loopback-only stack passes the live check" "$rc" 0
eq "and is not stopped" "$(log_count '^STOPPED$')" 0
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"
printf 'ddd444 /p-side-1 running unless-stopped container:p-web-1 side net:p_default\n' >>"$STUB_DIR/live.txt"
run_with_mode loopback
eq "container:<name> naming a container of the project passes" "$rc" 0
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"
printf 'aaa111aaa111aaa111 /p-web-1 running unless-stopped p_default web 127.0.0.1|4944/8080/tcp net:p_default\nddd444 /p-side-1 running unless-stopped container:aaa111aaa111 side net:p_default\n' >"$STUB_DIR/live.txt"
run_with_mode loopback
eq "container:<12+ chars of an id of the project> passes" "$rc" 0
case "$INSPECT_FORMAT" in *HostConfig.PortBindings*) case "$INSPECT_FORMAT" in *NetworkSettings.Ports*) case "$INSPECT_FORMAT" in *RestartPolicy*) r=reads-config ;; *) r="[no restart policy]" ;; esac ;; *) r="[no runtime ports]" ;; esac ;; *) r="[no PortBindings]" ;; esac
eq "docker inspect is asked for the configured bindings and the runtime ones, and the restart policy" "$r" reads-config

echo "== attached and detached: the live check polls while up runs"
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"
watch_start
run_attached loopback
eq "run.sh without -d, a container on 0.0.0.0: exits 1" "$rc" 1
eq "quickly: up (20 s) is not waited for" "$([ "$(watch_secs)" -lt 4 ] && echo yes || echo "no ($(watch_secs) s)")" yes
eq "the project is stopped" "$(log_count '^STOPPED$')" 1
case "$out" in *"p-web-1 0.0.0.0:4944"*) r=names-binding ;; *) r="[$out]" ;; esac
eq "naming the binding" "$r" names-binding
reset_live
run_attached loopback
eq "without -d, a loopback-only stack: up runs to its end and run.sh exits 0" "$rc" 0
eq "and nothing is stopped" "$(log_count '^STOPPED$')" 0
echo "-- detached: up -d --wait is polled during the wait [R18-5]"
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"
watch_start
: >"$STUB_UP_LOG"
out="$(run_sup STUB_MODE=loopback STUB_DETACHED_SECS=8 -- -d --wait 2>&1)"; rc=$?
eq "up -d --wait with a 0.0.0.0 container: exits 1" "$rc" 1
eq "during the wait, not after it" "$([ "$(watch_secs)" -lt 6 ] && echo yes || echo "no ($(watch_secs) s)")" yes
eq "and the project is stopped" "$(log_count '^STOPPED$')" 1
echo "-- an orphan up is about to remove is not judged during the first seconds [R18-9]"
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"
printf 'ccc333 /p-extra-1 running unless-stopped p_default extra 0.0.0.0|4993/9000/tcp net:p_default\n' >>"$STUB_DIR/live.txt"
: >"$STUB_UP_LOG"
out="$(run_sup STUB_MODE=loopback STUB_UP_REMOVES=extra STUB_UP_SECS=4 2>&1)"; rc=$?
eq "attached: an orphan on 0.0.0.0 that --remove-orphans removes does not stop the project (exits 0)" "$rc" 0
eq "and nothing is stopped" "$(log_count '^STOPPED$')" 0
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"
printf 'ccc333 /p-extra-1 running unless-stopped p_default extra 0.0.0.0|4993/9000/tcp net:p_default\n' >>"$STUB_DIR/live.txt"
run_attached loopback
eq "attached: an orphan that stays is refused by the final check (exits 1)" "$rc" 1
case "$out" in *"p-extra-1 0.0.0.0:4993"*) r=names-binding ;; *) r="[$out]" ;; esac
eq "naming the binding" "$r" names-binding
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"
printf 'ccc333 /p-extra-1 running unless-stopped p_default extra 0.0.0.0|4993/9000/tcp net:p_default\n' >>"$STUB_DIR/live.txt"
: >"$STUB_UP_LOG"
out="$(run_sup STUB_MODE=loopback RUN_ORPHAN_GRACE=0 STUB_UP_SECS=4 2>&1)"; rc=$?
eq "RUN_ORPHAN_GRACE=0 judges an orphan from the first poll" "$rc" 1
echo "-- ALLOW_LAN_PROXY=1 prints the warning once, not at every poll"
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"
ALLOW_LAN_PROXY=1 run_attached loopback
eq "attached with ALLOW_LAN_PROXY=1: run.sh exits 0" "$rc" 0
eq "and the warning is printed once" "$(grep -c 'WARNING: after start' <<<"$out")" 1
unset ALLOW_LAN_PROXY

echo "== signals and the edge probe"
# A SIGTERM or SIGHUP to run.sh ends up, ends the poll and the probe, and exits.
reset_live
for sig in TERM HUP; do
  : >"$STUB_UP_LOG"
  rm -f "$STUB_DIR/up.pid"
  watch_start
  run_sup STUB_MODE=loopback STUB_UP_SECS=30 >"$STUB_DIR/sig.out" 2>&1 &
  sig_pid=$!
  sleep 2
  kill -"$sig" "$sig_pid" 2>/dev/null
  wait "$sig_pid" 2>/dev/null; rc=$?
  eq "SIG$sig to run.sh: it exits (rc $rc, not 0) within seconds" "$([ "$rc" -ne 0 ] && [ "$(watch_secs)" -lt 12 ] && echo yes || echo "no (rc $rc, $(watch_secs) s)")" yes
  alive=gone
  if [ -s "$STUB_DIR/up.pid" ] && kill -0 "$(cat "$STUB_DIR/up.pid")" 2>/dev/null; then alive=alive; fi
  eq "SIG$sig: the up it started is gone" "$alive" gone
done
# The probe runs while up runs and is killed when run.sh ends: with a refusal at the first poll, nothing of it is printed after the ERROR and the pipe closes at once.
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"
watch_start
run_attached probe
eq "with the edge probe running, a refusal exits 1" "$rc" 1
eq "and returns at once: the probe does not hold the output open" "$([ "$(watch_secs)" -lt 10 ] && echo yes || echo "no ($(watch_secs) s)")" yes
case "$out" in *"probing https://edge.example.test/__edge-probe"*) r=probe-started ;; *) r="[$out]" ;; esac
eq "the probe was started" "$r" probe-started
case "$(tail -n 1 <<<"$out")" in *"edge probe"*) r="[a probe message after the error]" ;; *) r=nothing-after ;; esac
eq "and no edge probe message follows the error" "$r" nothing-after
echo "== R19: the final check survives a signal, and the gate's other edges"
# S4: a signal while the final check runs must not end it half-way (no check, no stop).
for sig in TERM HUP; do
  set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"
  rm -f "$STUB_DIR/slowps"; : >"$STUB_UP_LOG"
  run_sup STUB_MODE=loopback STUB_UP_FINAL=1 STUB_DETACHED_SECS=1 RUN_WATCH_INTERVAL=2 -- -d >"$STUB_DIR/sig.out" 2>&1 &
  sig_pid=$!
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -e "$STUB_DIR/slowps" ] && break; sleep 0.5; done
  sleep 1.5 # up ended at 1 s, the loop wakes at 2 s: this lands inside the slow `docker ps` of the final check
  kill -"$sig" "$sig_pid" 2>/dev/null
  wait "$sig_pid" 2>/dev/null; rc=$?
  eq "SIG$sig during the final check: the check still judges the 0.0.0.0 container (run.sh exits 1, not 128+n)" "$rc" 1
  eq "SIG$sig during the final check: the offender is stopped" "$(log_count '^STOP aaa111$')" 1
  eq "SIG$sig during the final check: and the project is stopped" "$(log_count '^STOPPED$')" 1
done
rm -f "$STUB_DIR/slowps"
# R19-7: an `up` that ignores SIGTERM is killed after RUN_UP_STOP_WAIT seconds, and the offender is stopped.
# The offender appears one second after up started (STUB_UP_LATE), when the stub already ignores
# TERM: the TERM that ends the poll cannot reach it before its trap is set (R26-P3: it did,
# 3 runs in 60, and the stub died at once instead of ignoring the signal).
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"; : >"$STUB_UP_LOG"
mono_seconds; R197_T0="$MONO_NOW"
out="$(run_sup_timeout 30 STUB_MODE=loopback STUB_UP_IGNORES_TERM=1 STUB_UP_LATE=1 RUN_UP_STOP_WAIT=2 -- -d 2>&1)"; rc=$?
mono_seconds; R197_EL=$((MONO_NOW - R197_T0))
eq "an up that ignores SIGTERM: run.sh exits 1 (not a timeout)" "$rc" 1
eq "after about RUN_UP_STOP_WAIT seconds (whole seconds of the uptime, which a clock step cannot move), not never" "$([ "$R197_EL" -ge 1 ] && [ "$R197_EL" -lt 15 ] && echo yes || echo "no ($R197_EL s)")" yes
eq "and the offender is stopped" "$(log_count '^STOP aaa111$')" 1
# R19-5: a probe still waiting when a clean `up -d` ends is reported, not dropped without a word.
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"; : >"$STUB_UP_LOG"
out="$(run_sup_timeout 60 STUB_MODE=probe RUN_PROBE_WAIT=1 -- -d 2>&1)"; rc=$?
eq "a clean up -d with a probe that has no answer yet: run.sh exits 0" "$rc" 0
case "$out" in *"edge probe not finished"*"https://edge.example.test/__edge-probe"*) r=says-unfinished ;; *) r="[$out]" ;; esac
eq "and says the probe did not finish, with the URL to ask" "$r" says-unfinished
# R19-8: a one-off container (compose run) is not an orphan up removes: it is judged from the first poll.
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"
printf 'ccc333 /p-extra-run-1 running no p_default extra 0.0.0.0|4993/9000/tcp oneoff net:p_default\n' >>"$STUB_DIR/live.txt"
: >"$STUB_UP_LOG"
out="$(run_sup STUB_MODE=loopback STUB_UP_REMOVES=extra STUB_UP_SECS=4 2>&1)"; rc=$?
eq "attached: a one-off container on 0.0.0.0 is refused during the grace" "$rc" 1
case "$out" in *"p-extra-run-1 0.0.0.0:4993"*) r=names-binding ;; *) r="[$out]" ;; esac
eq "and named" "$r" names-binding
case "$INSPECT_FORMAT" in *com.docker.compose.oneoff*) r=asks-oneoff ;; *) r=missing ;; esac
eq "docker inspect is asked for the one-off label" "$r" asks-oneoff
# R19-10: an offender that appeared after the snapshot is stopped by a second pass.
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"; rm -f "$STUB_DIR/added"; : >"$STUB_UP_LOG"
STUB_STOP_ADDS=1 run_with_mode loopback
eq "a container up created after the snapshot: run.sh exits 1" "$rc" 1
eq "and it is stopped too" "$(log_count '^STOP eee555$')" 1
case "$out" in *"p-late-1 is still listening"*) r="[left running]" ;; *) r=stopped ;; esac
eq "so nothing is left to stop by hand" "$r" stopped
# R19-9: Docker's own message is printed, naming the ids.
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"; STUB_UPDATE_FAILS=1 run_with_mode loopback
case "$out" in *ERROR*"restart=no"*"aaa111"*"update failed"*) r=says-why ;; *) r="[$out]" ;; esac
eq "a failed docker update prints docker's message and the id" "$r" says-why
# R19-11: one failed list is read again, one second later; a list that never works is still refused.
reset_live; rm -f "$STUB_DIR/listfailed"; STUB_FAIL=list_once run_with_mode loopback
eq "one failed docker ps does not stop the project (run.sh exits 0)" "$rc" 0
eq "and nothing is stopped" "$(log_count '^STOPPED$')" 0
unset STUB_FAIL
# R19-12: a line break inside a label cannot hide a listener.
ids2="aaa111 bbb222"
split_lines="$(printf 'aaa111 /p-web-1 running unless-stopped p_default web\n0.0.0.0|4944/8080/tcp net:p_default\nbbb222 /p-db-1 running unless-stopped p_default db net:p_default\n')"
live_lines_ok "$ids2" "$split_lines"; eq "a record split by a line break is not readable" "$?" 1
clean_lines="$(printf 'aaa111 /p-web-1 running unless-stopped p_default web net:p_default\nbbb222 /p-db-1 running unless-stopped p_default db net:p_default\n')"
live_lines_ok "$ids2" "$clean_lines"; eq "a clean list is readable" "$?" 0
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"; : >"$STUB_UP_LOG"
STUB_SPLIT=1 run_with_mode loopback
eq "a split record in the live list: run.sh exits 1" "$rc" 1
eq "and the containers are stopped by id (twice: the split persists)" "$(log_count '^STOP aaa111$')" 2
case "$out" in *"a label holds a line break"*) r=says-why ;; *) r="[$out]" ;; esac
eq "and the reason is a line break" "$r" says-why
unset STUB_FAIL

echo "== R20: the final check is a process group of its own, and every docker call is bounded"
if command -v perl >/dev/null 2>&1; then
# R20-S4: a Ctrl-C held at the terminal is SIGINT to run.sh's whole process group, over and over.
# The stub turns INT back on the way the Docker CLI does, so a call in that group is killed.
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"
rm -f "$STUB_DIR/slowps"; : >"$STUB_UP_LOG"
set -m
run_sup STUB_DOCKER_TAKES_SIGNALS=1 STUB_MODE=loopback STUB_UP_FINAL=1 STUB_DETACHED_SECS=1 RUN_WATCH_INTERVAL=2 -- -d >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
set +m
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -e "$STUB_DIR/slowps" ] && break; sleep 0.5; done
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25; do
  kill -INT -- "-$sig_pid" 2>/dev/null || break
  sleep 0.2
done
wait "$sig_pid" 2>/dev/null; rc=$?
out="$(cat "$STUB_DIR/sig.out")"
eq "a held Ctrl-C during the final check: run.sh exits 1" "$rc" 1
eq "the 0.0.0.0 listener is still stopped" "$(log_count '^STOP aaa111$')" 1
eq "and the project is stopped" "$(log_count '^STOPPED$')" 1
case "$out" in *"p-web-1 0.0.0.0:4944"*) r=names-listener ;; *) r="[$out]" ;; esac
eq "and the listener is named" "$r" names-listener
rm -f "$STUB_DIR/slowps"
else
  echo "SKIP  held Ctrl-C at the final check: perl is not available (the stub needs it to take signals like the Docker CLI)"
fi

echo "== R21: an offender found while a Ctrl-C is held at the terminal is still stopped"
if command -v perl >/dev/null 2>&1; then
# R21-S7: the poll finds an offender on 0.0.0.0 while Ctrl-C is held at the terminal.
# The supervisor is in a session of its own: the held Ctrl-C does not reach it.
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"; : >"$STUB_UP_LOG"; : >"$STUB_DIR/slowps"
set -m
run_sup STUB_DOCKER_TAKES_SIGNALS=1 STUB_MODE=loopback STUB_UP_SECS=30 RUN_ORPHAN_GRACE=0 DOCKER_CALL_TIMEOUT=5 >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
set +m
for _ in $(seq 1 50); do grep -q UP-RAN "$STUB_UP_LOG" && break; sleep 0.1; done
for _ in $(seq 1 100); do
  kill -INT -- "-$sig_pid" 2>/dev/null || break
  sleep 0.1
done
wait "$sig_pid" 2>/dev/null; rc=$?
rm -f "$STUB_DIR/slowps"
out="$(cat "$STUB_DIR/sig.out")"
eq "Ctrl-C held while the poll finds a 0.0.0.0 listener: run.sh exits 1" "$rc" 1
eq "the listener is stopped" "$(log_count '^STOP aaa111$')" 1
eq "the restart policy is no" "$(restart_of aaa111)" no
else
  echo "SKIP  held Ctrl-C while the poll finds a listener: perl is not available"
fi
# R21-S6: the reader of `run.sh | tee` ends while the check runs: writes fail, the check still stops the listener.
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"; : >"$STUB_UP_LOG"
run_sup STUB_MODE=loopback STUB_UP_SECS=30 RUN_ORPHAN_GRACE=0 2>&1 |
  { while IFS= read -r line; do case "$line" in *"edge probe"*) break ;; esac; done; }
rc=${PIPESTATUS[0]}
eq "the reader of a pipe ends: run.sh exits 1 (not by SIGPIPE, 141)" "$rc" 1
eq "and the listener is stopped" "$(log_count '^STOP aaa111$')" 1
# R21-S5: `stty tostop` on the terminal; a write from the background gate would stop it with SIGTTOU.
if command -v script >/dev/null 2>&1 && script -qec true /dev/null >/dev/null 2>&1; then
  # The listener appears when `up -d` ends, so only the final check sees it.
  set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"; : >"$STUB_UP_LOG"; rm -f "$STUB_DIR/slowps"
  watch_start
  ( run_stub STUB_MODE=loopback STUB_UP_FINAL=1 STUB_DETACHED_SECS=1 RUN_WATCH_INTERVAL=2 -- timeout 40 script -qec 'stty tostop; exec bash deploy/run.sh -d' /dev/null >"$STUB_DIR/tostop.out" 2>&1 </dev/null ); rc=$?
  eq "stty tostop: run.sh exits 1, not by the timeout (124)" "$rc" 1
  eq "and the listener is stopped" "$(log_count '^STOP aaa111$')" 1
  rm -f "$STUB_DIR/slowps"
else
  echo "SKIP  stty tostop: script(1) with a pty is not available here"
fi
# R20-S4: a call that a signal ended (exit 130) is made again and is not one of the three tries.
reset_live; rm -f "$STUB_DIR/signals3"
STUB_FAIL=signals3 run_with_mode loopback
eq "three signalled lists, then a good one: run.sh exits 0" "$rc" 0
eq "and nothing is stopped" "$(log_count '^STOPPED$')" 0
unset STUB_FAIL
# R20-S4: a call that never answers is cut off, and the list is then refused.
reset_live
watch_start
STUB_FAIL=hang DOCKER_CALL_TIMEOUT=1 run_with_mode loopback
eq "a docker ps that never answers: run.sh exits 1" "$rc" 1
eq "within seconds, not at the stub's 30 s" "$([ "$(watch_secs)" -lt 25 ] && echo yes || echo "no ($(watch_secs) s)")" yes
case "$out" in *"could not be listed"*) r=says-list ;; *) r="[$out]" ;; esac
eq "and says the containers could not be listed" "$r" says-list
unset STUB_FAIL
watch_start; bounded 1 sleep 20; r=$?
eq "bounded: a command that runs out of time ends with 124" "$r" 124
eq "bounded: after the time, not after the command" "$([ "$(watch_secs)" -lt 10 ] && echo yes || echo "no ($(watch_secs) s)")" yes
bounded 5 true; eq "bounded: a command that ends in time keeps its status (0)" "$?" 0
eq "bounded: a command it cuts off prints nothing (no job-control notice)" "$(bounded 1 sleep 20 2>&1)" ""
bounded 5 sh -c 'exit 7'; eq "bounded: and its status (7)" "$?" 7
watch_start; r="$(bounded 20 echo said)"
eq "bounded: output is returned without waiting for the timer" "$r $([ "$(watch_secs)" -lt 10 ] && echo fast || echo slow)" "said fast"
# R20-S4: Docker's exit status is printed, with or without a message.
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"; STUB_UPDATE_FAILS=silent run_with_mode loopback
case "$out" in *"restart=no"*"failed for aaa111 (exit status 3)"*) r=says-status ;; *) r="[$out]" ;; esac
eq "a failed docker update with no message prints its exit status" "$r" says-status
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"; STUB_STOP_FAILS=1 run_with_mode loopback
case "$out" in *"docker stop"*"(exit status 1: stop failed)"*) r=says-status-and-message ;; *) r="[$out]" ;; esac
eq "a failed docker stop prints its exit status and Docker's message" "$r" says-status-and-message
# R20-5: a re-list that fails after the stop is a refusal that names the container, never clean.
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"; rm -f "$STUB_DIR/stopped"
STUB_FAIL=list_after_stop run_with_mode loopback
eq "the list fails after the stop: run.sh exits 1" "$rc" 1
case "$out" in *"could not be read again after the stop"*"aaa111"*) r=names-it ;; *) r="[$out]" ;; esac
eq "and says aaa111 may still be listening" "$r" names-it
eq "and the offender gets a second stop pass" "$(log_count '^STOP aaa111$')" 2
unset STUB_FAIL
# R20-17: networks are read by id, and the service label is quoted: a line break in either cannot split a line.
case "$INSPECT_FORMAT" in *'{{$v.NetworkID}}'*'{{urlquery $n}}'*) r=id-or-escaped-name ;; *) r=missing ;; esac
eq "docker inspect is asked for the network id, or the escaped name when the id is empty (a stopped container)" "$r" id-or-escaped-name
case "$INSPECT_FORMAT" in *'{{printf "%q" .}}'*) r=quoted ;; *) r=missing ;; esac
eq "and for the quoted service label" "$r" quoted
dk() { [ "$5" = "$(printf 'a b\nc')" ] && printf '"x"\n'; }
eq "an escaped network name is decoded before docker is asked (space and line break)" "$(network_label 'a+b%0Ac')" x
dk() { [ "$5" = abc123 ] && printf '"lanmac"\n'; }
eq "a network id is passed as it is" "$(network_label abc123)" lanmac
dk() { printf '"lanmac"\n'; }
eq "a plain network name is shown as written" "$(network_label abc123)" lanmac
dk() { printf '"a\\nb"\n'; }
eq "a name with a line break is shown quoted, on one line" "$(network_label abc123)" '"a\nb"'
dk() { return 1; }
eq "a name that cannot be read is shown as its id" "$(network_label abc123)" abc123
unset -f dk
. ./edge-probe.sh
rm -f "$STUB_DIR/live.txt" "$STUB_DIR/nets.txt"

echo "== the real docker-compose.yml hands TRUSTED_PROXY_IPS to the app"
if [ -f ../docker-compose.yml ]; then
  eq "a TRUSTED_PROXY_IPS key at the app's indent exists (not swallowed by a comment)" "$(grep -c '^      TRUSTED_PROXY_IPS: ' ../docker-compose.yml)" 1
else
  echo "SKIP  docker-compose.yml is not beside deploy/"
fi
echo "== R22: the supervisor (its own session, a log, a status file)"
STATE="$RUN_DIR/deploy/.run"
# The pid of the supervisor once it has taken the run lock over (nothing before).
lock_sup_pid() { local role="" pid=""; { read -r role pid _ <"$STATE/lock/owner"; } 2>/dev/null; [ "$role" = supervisor ] && echo "$pid"; }
wait_for_sup() { local i; for ((i = 0; i < 100; i++)); do [ -n "$(lock_sup_pid)" ] && return 0; sleep 0.1; done; return 1; }
wait_for_file() { local i; for ((i = 0; i < 100; i++)); do [ -s "$1" ] && return 0; sleep 0.1; done; return 1; } # <file>
status_word() { local w=""; read -r w _ <"$STATE/status" 2>/dev/null; echo "$w"; }
status_rc() { local w="" c=""; read -r w c _ <"$STATE/status" 2>/dev/null; echo "$w $c"; } # "done <rc>"
reset_live
run_attached loopback
eq "a clean run: run.sh exits 0" "$rc" 0
eq "the status file says done 0" "$(status_rc)" "done 0"
case "$(cat "$STATE/status")" in "done 0 "*[0-9a-f]) r=has-token ;; *) r="[$(cat "$STATE/status")]" ;; esac
eq "and carries the run token [R23-S8]" "$r" has-token
eq "the lock is gone when the supervisor has ended" "$([ -e "$STATE/lock" ] && echo there || echo gone)" gone
eq "and so are config.yml and up.pid [N23-19]" "$(ls "$STATE" | grep -cxE 'config.yml|up.pid|state.sh|supervisor.pid')" 0
case "$(cat "$STATE/up.log")" in *"stub: compose up is running"*) r=in-up-log ;; *) r="[$(cat "$STATE/up.log")]" ;; esac
eq "up's output is in up.log [R23-5]" "$r" in-up-log
case "$(cat "$STATE/supervisor.log")" in *"stub: compose up is running"*) r="[container output in supervisor.log]" ;; *) r=not-in-log ;; esac
eq "and not in the supervisor's log [R23-5]" "$r" not-in-log
case "$out" in *"supervisor pid"*"up.log"*) r=shown ;; *) r="[$out]" ;; esac
eq "run.sh shows the log, names the supervisor and where up's output is" "$r" shown
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"
run_attached loopback
eq "a refusal: run.sh exits 1" "$rc" 1
eq "the status file says done 1" "$(status_rc)" "done 1"
reset_live
run_with_mode loopback
eq "detached up, clean: done 0" "$(status_rc)" "done 0"

echo "-- signals at the supervisor itself while the final check runs [R22-S5]"
for sig in HUP INT PIPE TTOU TTIN TERM; do
  set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"
  rm -f "$STUB_DIR/slowps"; : >"$STUB_UP_LOG"
  run_sup STUB_MODE=loopback STUB_UP_FINAL=1 STUB_DETACHED_SECS=1 RUN_WATCH_INTERVAL=2 -- -d >"$STUB_DIR/sig.out" 2>&1 &
  sig_pid=$!
  wait_for_sup
  sup_pid="$(lock_sup_pid)"
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -e "$STUB_DIR/slowps" ] && break; sleep 0.5; done
  sleep 1.5 # inside the slow `docker ps` of the final check
  for _ in 1 2 3 4 5 6 7 8 9 10; do kill -"$sig" "$sup_pid" 2>/dev/null; sleep 0.1; done
  wait "$sig_pid" 2>/dev/null; rc=$?
  eq "SIG$sig sent to the supervisor during the final check: run.sh exits 1" "$rc" 1
  eq "SIG$sig at the supervisor: the offender is stopped" "$(log_count '^STOP aaa111$')" 1
  eq "SIG$sig at the supervisor: the status is done 1" "$(status_rc)" "done 1"
done
rm -f "$STUB_DIR/slowps"
echo "-- a flood of the terminal signals at the supervisor, from before the check until it ends [R22-S5 R22-S8]"
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"
rm -f "$STUB_DIR/slowps"; : >"$STUB_UP_LOG"
run_sup STUB_MODE=loopback STUB_UP_FINAL=1 STUB_DETACHED_SECS=2 -- -d >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
wait_for_sup
sup_pid="$(lock_sup_pid)"
for _ in $(seq 1 300); do
  kill -HUP "$sup_pid" 2>/dev/null || break
  kill -INT "$sup_pid" 2>/dev/null; kill -PIPE "$sup_pid" 2>/dev/null; kill -TTOU "$sup_pid" 2>/dev/null; kill -TTIN "$sup_pid" 2>/dev/null
  sleep 0.01
done
wait "$sig_pid" 2>/dev/null; rc=$?
eq "a flood at the supervisor: run.sh exits 1 (the listener appears when up ends)" "$rc" 1
eq "and the listener is stopped" "$(log_count '^STOP aaa111$')" 1
eq "and the status is done 1" "$(status_rc)" "done 1"
rm -f "$STUB_DIR/slowps"
echo "-- a flood of SIGTERM at run.sh during the poll: the gate still runs [R22-S8]"
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"
: >"$STUB_UP_LOG"; rm -f "$STUB_DIR/up.pid"
run_sup STUB_MODE=loopback STUB_UP_SECS=30 RUN_ORPHAN_GRACE=0 >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
wait_for_sup; wait_for_file "$STUB_DIR/up.pid" # a stop before `up` started is another case (exit 130)
for _ in $(seq 1 600); do kill -TERM "$sig_pid" 2>/dev/null || break; sleep 0.005; done
wait "$sig_pid" 2>/dev/null; rc=$?
eq "about 200 SIGTERM a second at run.sh: it exits 1, after the gate" "$rc" 1
eq "the 0.0.0.0 listener is stopped" "$(log_count '^STOP aaa111$')" 1
eq "and the project is stopped" "$(log_count '^STOPPED$')" 1
echo "-- the terminal's hangup and Ctrl-C reach run.sh's group, not the supervisor"
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"
rm -f "$STUB_DIR/slowps"; : >"$STUB_UP_LOG"
set -m
run_sup STUB_MODE=loopback STUB_UP_FINAL=1 STUB_DETACHED_SECS=1 RUN_WATCH_INTERVAL=2 -- -d >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
set +m
wait_for_sup
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -e "$STUB_DIR/slowps" ] && break; sleep 0.5; done
for _ in $(seq 1 30); do kill -HUP -- "-$sig_pid" 2>/dev/null || break; kill -INT -- "-$sig_pid" 2>/dev/null; sleep 0.1; done
wait "$sig_pid" 2>/dev/null; rc=$?
eq "a hangup and Ctrl-C at run.sh's group while the final check runs: exits 1" "$rc" 1
eq "and the listener is stopped" "$(log_count '^STOP aaa111$')" 1
rm -f "$STUB_DIR/slowps"

echo "-- a stop request ends the stack, the compose plugin included [R22-S7]"
if command -v pkill >/dev/null 2>&1; then
  reset_live
  rm -f "$STUB_DIR/plugin.pid"; : >"$STUB_UP_LOG"
  run_sup STUB_MODE=loopback STUB_UP_PLUGIN=1 >"$STUB_DIR/sig.out" 2>&1 &
  sig_pid=$!
  wait_for_file "$STUB_DIR/plugin.pid"
  sleep 1
  watch_start
  kill -TERM "$sig_pid"
  wait "$sig_pid" 2>/dev/null; rc=$?
  alive=gone; ! kill -0 "$(cat "$STUB_DIR/plugin.pid")" 2>/dev/null || alive=alive
  eq "TERM to run.sh with a CLI that ignores TERM: the plugin under it is gone" "$alive" gone
  eq "within seconds, not after RUN_UP_STOP_WAIT (15 s)" "$([ "$(watch_secs)" -lt 10 ] && echo yes || echo "no ($(watch_secs) s)")" yes
  eq "and run.sh exits with the stop (not 0)" "$([ "$rc" -ne 0 ] && echo yes || echo "no ($rc)")" yes
  [ ! -s "$STUB_DIR/plugin.pid" ] || kill "$(cat "$STUB_DIR/plugin.pid")" 2>/dev/null
else
  echo "SKIP  plugin signalled: pkill is not available"
fi
reset_live
echo "-- the reader of run.sh's output ends: the whole project is still stopped [R22-4]"
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"; : >"$STUB_UP_LOG"
run_sup STUB_MODE=loopback STUB_UP_SECS=30 RUN_ORPHAN_GRACE=0 2>&1 |
  { while IFS= read -r line; do case "$line" in *"supervisor pid"*) break ;; esac; done; }
rc=${PIPESTATUS[0]}
eq "2>&1 | reader that quits at once: run.sh exits 1" "$rc" 1
eq "the listener is stopped" "$(log_count '^STOP aaa111$')" 1
eq "and the project is stopped" "$(log_count '^STOPPED$')" 1

echo "-- run.sh --stop, a second run, a stale pid file"
: >"$STUB_DIR/live.txt"
out="$(run_stub -- bash deploy/run.sh --stop 2>&1)"; rc=$?
reset_live
case "$out" in *"no supervisor is running"*"nothing of project p is running"*) r=says-none ;; *) r="[$out]" ;; esac
eq "--stop with nothing running says so (exit $rc)" "$r$rc" says-none0
: >"$STUB_UP_LOG"
run_sup STUB_MODE=loopback STUB_UP_SECS=30 >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
wait_for_sup; sleep 1
sup_pid="$(lock_sup_pid)"
out="$(run_stub STUB_MODE=loopback -- bash deploy/run.sh 2>&1)"; rc=$?
eq "a second run.sh while a supervisor runs is refused (exit 1)" "$rc" 1
case "$out" in *"a supervisor is already running (pid $sup_pid"*"--stop"*) r=says-pid ;; *) r="[$out]" ;; esac
eq "and names its pid and --stop" "$r" says-pid
kill -KILL "$sig_pid" 2>/dev/null; wait "$sig_pid" 2>/dev/null
alive=gone; proc_alive "$sup_pid" && alive=alive
eq "kill -9 of run.sh leaves the supervisor running" "$alive" alive
up_pid="$(cat "$STUB_DIR/up.pid")"
out="$(run_stub STUB_MODE=loopback -- bash deploy/run.sh --stop 2>&1)"; rc=$?
eq "--stop: exits 0" "$rc" 0
case "$out" in *"stopped (done "*) r=says-done ;; *) r="[$out]" ;; esac
eq "and says the supervisor is done" "$r" says-done
alive=gone; proc_alive "$sup_pid" && alive=alive
eq "the supervisor is gone" "$alive" gone
alive=gone; proc_alive "$up_pid" && alive=alive
eq "and so is the up it ran" "$alive" gone
printf '1\n' >"$STATE/supervisor.pid"
reset_live
run_attached loopback
eq "an older run.sh's pid file naming a live process is not a lock: run.sh runs (exit 0)" "$rc" 0
eq "and the old pid file is removed" "$([ -e "$STATE/supervisor.pid" ] && echo there || echo gone)" gone

echo "== R23: the run lock and the identity of its holder [R23-S7 R23-S8 R23-S9]"
TOK=0123456789abcdef0123456789abcdef
plant_lock() { # <role> <pid> <start> [status line]
  rm -rf "$STATE/lock"; mkdir "$STATE/lock"
  printf '%s %s %s %s\n' "$1" "$2" "$TOK" "$3" >"$STATE/lock/owner"
  [ -z "${4:-}" ] || printf '%s\n' "$4" >"$STATE/status"
}
sleep 1000 &
stranger=$!
plant_lock supervisor "$stranger" proc:1 "done 0 $TOK"
out="$(run_stub -- bash deploy/run.sh --stop 2>&1)"; rc=$?
alive=gone; proc_alive "$stranger" && alive=alive
eq "--stop on a lock whose pid now belongs to another process (another start time): that process is not signalled" "$alive" alive
case "$out" in *"no supervisor is running"*) r=says-none ;; *) r="[$out]" ;; esac
eq "and it says no supervisor runs (exit $rc)" "$r$rc" says-none0
eq "and the stale lock is cleared" "$([ -e "$STATE/lock" ] && echo there || echo gone)" gone
plant_lock supervisor "$stranger" "$(proc_start "$stranger")" "running $TOK"
out="$(run_stub -- bash deploy/run.sh --stop 2>&1)"; rc=$?
alive=gone; proc_alive "$stranger" && alive=alive
eq "--stop on a lock naming a live process with the recorded start time but without the run token: not signalled" "$alive" alive
case "$out" in *"Nothing is signalled"*"rm -rf"*) r=says-how ;; *) r="[$out]" ;; esac
eq "it refuses (exit $rc) and says how to clear the lock" "$r$rc" says-how1
out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
eq "a run.sh refuses that lock too (exit 1)" "$rc" 1
eq "and the lock is left as it was" "$(cat "$STATE/lock/owner")" "supervisor $stranger $TOK $(proc_start "$stranger")"
# A host that can tell no start time (BusyBox ps without /proc): a live holder cannot be verified.
r="$(STATE_DIR="$STATE" LOCK="$STATE/lock"; proc_start() { return 1; }; stop_run 5 2>&1)"; rc=$?
alive=gone; proc_alive "$stranger" && alive=alive
eq "no /proc and no ps -o lstart: --stop refuses to signal a live pid (exit $rc)" "$alive$rc" alive1
case "$r" in *"cannot tell when pid $stranger started"*"kill -TERM $stranger"*) r=manual ;; *) r="[$r]" ;; esac
eq "and prints the manual instruction" "$r" manual
if command -v busybox >/dev/null 2>&1; then
  BBPS="$(mktemp -d)"; ln -s "$(command -v busybox)" "$BBPS/ps"
  plant_lock supervisor "$stranger" proc:1 "done 0 $TOK"
  out="$(run_stub PATH="$STUB_DIR:$BBPS:$PATH" -- bash deploy/run.sh --stop 2>&1)"; rc=$?
  alive=gone; proc_alive "$stranger" && alive=alive
  eq "BusyBox ps: --stop with a stale pid now used by an unrelated process does not signal it" "$alive" alive
  rm -rf "$BBPS"
else
  echo "SKIP  BusyBox ps: busybox is not installed"
fi
rm -rf "$STATE/lock"
kill "$stranger" 2>/dev/null; wait "$stranger" 2>/dev/null

echo "-- two run.sh started 50 ms apart: exactly one proceeds [R23-S8]"
reset_live; : >"$STUB_UP_LOG"
run_sup STUB_MODE=loopback STUB_UP_SECS=30 >"$STUB_DIR/a.out" 2>&1 &
race_a=$!
sleep 0.05
run_sup STUB_MODE=loopback STUB_UP_SECS=30 >"$STUB_DIR/b.out" 2>&1 &
race_b=$!
refused=""
for ((i = 0; i < 100; i++)); do
  if ! kill -0 "$race_a" 2>/dev/null; then refused=a; break; fi
  if ! kill -0 "$race_b" 2>/dev/null; then refused=b; break; fi
  sleep 0.1
done
if [ "$refused" = a ]; then loser=$race_a; winner=$race_b; else loser=$race_b; winner=$race_a; fi
wait "$loser" 2>/dev/null; rc=$?
eq "one of the two exits at once with 1" "${refused:+exited}$rc" exited1
case "$(cat "$STUB_DIR/$refused.out" 2>/dev/null)" in *"already running"*|*"another run.sh"*) r=says-why ;; *) r="[$(cat "$STUB_DIR/$refused.out" 2>/dev/null)]" ;; esac
eq "and says another run holds the lock" "$r" says-why
wait_for_sup
for ((i = 0; i < 50; i++)); do [ "$(log_count '^UP-RAN ')" -ge 1 ] && break; sleep 0.1; done
eq "the other one runs" "$(kill -0 "$winner" 2>/dev/null && echo running)" running
eq "up ran once" "$(log_count '^UP-RAN ')" 1
eq "the status is the survivor's: running with its token" "$(status_word) $(awk '{print $2}' "$STATE/status")" "running $(awk '{print $3}' "$STATE/lock/owner")"
case "$(cat "$STATE/supervisor.log")" in *"already running"*|*"another run.sh"*) r="[the refused run wrote into the log]" ;; *) r=untouched ;; esac
eq "the refused run did not write into the survivor's log" "$r" untouched
out="$(run_stub -- bash deploy/run.sh --stop 2>&1)"; rc=$?
eq "--stop stops the survivor (exit 0)" "$rc" 0
wait "$winner" 2>/dev/null; rc=$?
eq "and the survivor run.sh exits with its supervisor's status" "$rc" "$(awk '{print $2}' "$STATE/status")"

echo "-- [R31-P1] the attachment flag reaches the saved config"
# The mount cannot be made noexec: findmnt shows no flag and mount and sudo fail, so nothing is mounted.
printf '#!/bin/sh\necho rw\n' >"$STUB_DIR/findmnt"
printf '#!/bin/sh\nexit 1\n' >"$STUB_DIR/mount"
printf '#!/bin/sh\nexit 1\n' >"$STUB_DIR/sudo"
chmod +x "$STUB_DIR/findmnt" "$STUB_DIR/mount" "$STUB_DIR/sudo"
reset_live
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=1 2>&1)"; rc=$?
eq "a run that cannot make the mount noexec, with ALLOW_EXEC_ATTACHMENTS=1, succeeds" "$rc$([ "$rc" -eq 0 ] || printf ' %s' "$out")" 0
eq "up receives the opt-out" "$(grep -c 'REQUIRE_NOEXEC_ATTACHMENTS: "0"' "$STUB_DIR/up.config.yml")" 1
rm -f "$STUB_DIR/findmnt" "$STUB_DIR/mount" "$STUB_DIR/sudo"
if [ "$(uname -s)" = Linux ]; then
  cat >"$STUB_DIR/findmnt" <<'SH'
#!/bin/sh
echo noexec
SH
  chmod +x "$STUB_DIR/findmnt"
  reset_live
  out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=1 2>&1)"; rc=$?
  eq "noexec mount run succeeds" "$rc" 0
  eq "up receives the requirement" "$(grep -c 'REQUIRE_NOEXEC_ATTACHMENTS: "1"' "$STUB_DIR/up.config.yml")" 1
  rm -f "$STUB_DIR/findmnt"
fi
reset_live

echo "-- a killed supervisor: the recovery ends its up, judges and stops the project [R23-S9]"
reset_live; : >"$STUB_UP_LOG"; rm -f "$STUB_DIR/up.pid"
run_sup STUB_MODE=loopback STUB_UP_SECS=60 >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
wait_for_sup; wait_for_file "$STUB_DIR/up.pid"; sleep 1
sup_pid="$(lock_sup_pid)"; up_pid="$(cat "$STUB_DIR/up.pid")"
kill -KILL "$sup_pid"
watch_start
wait "$sig_pid" 2>/dev/null; rc=$?
out="$(cat "$STUB_DIR/sig.out")"
eq "SIGKILL of the supervisor under an attached run.sh: run.sh exits 1" "$rc" 1
case "$out" in *"ended without a result"*"recovery"*"judged and stopped"*) r=recovered ;; *) r="[$out]" ;; esac
eq "and starts a recovery that judges and stops the project" "$r" recovered
alive=gone; proc_alive "$up_pid" && alive=alive
eq "the orphaned up is ended" "$alive" gone
eq "the project is stopped" "$(log_count '^STOPPED$')" 1
eq "the status is the recovery's done 0" "$(status_rc)" "done 0"
eq "and the lock is free" "$([ -e "$STATE/lock" ] && echo there || echo gone)" gone
echo "-- run.sh and the supervisor both killed: the next run.sh recovers first, then runs"
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"; : >"$STUB_UP_LOG"; rm -f "$STUB_DIR/up.pid"
run_sup STUB_MODE=loopback STUB_UP_SECS=60 >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
wait_for_sup; wait_for_file "$STUB_DIR/up.pid"; sleep 1
sup_pid="$(lock_sup_pid)"; up_pid="$(cat "$STUB_DIR/up.pid")"
kill -KILL "$sig_pid" "$sup_pid"; wait "$sig_pid" 2>/dev/null
# The poll is gone: a container on 0.0.0.0 appears that nobody judged.
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"; : >"$STUB_UP_LOG"
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=2 2>&1)"; rc=$?
case "$out" in *"recovery"*"p-web-1 0.0.0.0:4944"*) r=judged ;; *) r="[$out]" ;; esac
eq "the next run.sh starts a recovery whose final check judges the unjudged listener" "$r" judged
alive=gone; proc_alive "$up_pid" && alive=alive
eq "and ends the orphaned up" "$alive" gone
eq "the listener is stopped" "$(log_count '^STOP aaa111$')" 1
eq "a refused recovery ends that run.sh (exit 1), so nothing starts over it" "$rc" 1
eq "up did not run again" "$(log_count '^UP-RAN ')" 0
: >"$STUB_DIR/live.txt"
out="$(run_stub -- bash deploy/run.sh --stop 2>&1)"; rc=$?
eq "pending recovery clears after containers stop" "$rc" 0
reset_live; : >"$STUB_UP_LOG"
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=2 2>&1)"; rc=$?
eq "a following run.sh works (exit 0)" "$rc" 0
eq "and runs up" "$(log_count '^UP-RAN ')" 1
echo "-- --stop starts the recovery too"
reset_live; : >"$STUB_UP_LOG"; rm -f "$STUB_DIR/up.pid"
run_sup STUB_MODE=loopback STUB_UP_SECS=60 >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
wait_for_sup; wait_for_file "$STUB_DIR/up.pid"; sleep 1
sup_pid="$(lock_sup_pid)"; up_pid="$(cat "$STUB_DIR/up.pid")"
kill -KILL "$sig_pid" "$sup_pid"; wait "$sig_pid" 2>/dev/null
out="$(run_stub -- bash deploy/run.sh --stop 2>&1)"; rc=$?
case "$out" in *"recovery"*"judged and stopped"*) r=recovered ;; *) r="[$out]" ;; esac
eq "--stop after the supervisor was killed: a recovery runs (exit $rc)" "$r$rc" recovered0
alive=gone; proc_alive "$up_pid" && alive=alive
eq "and the orphaned up is ended" "$alive" gone
eq "and the project stopped" "$(log_count '^STOPPED$')" 1
case "$(cat "$STUB_DIR/stop.args")" in "compose -f "*"/config.yml --project-directory "*" -p p --profile * stop") r=saved-file ;; *) r="[$(cat "$STUB_DIR/stop.args" 2>&1)]" ;; esac
eq "and the recovery stops it from the saved config" "$r" saved-file
echo "-- [R31-P2 R31-N12] missing config recovers the recorded project"
reset_live; : >"$STUB_UP_LOG"; rm -f "$STUB_DIR/up.pid" "$STUB_DIR/stop.args"
run_sup STUB_MODE=loopback STUB_UP_SECS=60 >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
wait_for_sup; wait_for_file "$STUB_DIR/up.pid"
sup_pid="$(lock_sup_pid)"
kill -KILL "$sig_pid" "$sup_pid"; wait "$sig_pid" 2>/dev/null
rm -f "$STATE/config.yml"
sed -i 's/^name: p$/name: other/' "$STUB_DIR/loopback.yml"
out="$(run_stub STUB_MODE=loopback COMPOSE_PROJECT_NAME= -- bash deploy/run.sh --stop 2>&1)"; rc=$?
sed -i 's/^name: other$/name: p/' "$STUB_DIR/loopback.yml"
eq "missing config recovery succeeds" "$rc" 0
eq "recovery stops pinned project" "$(cat "$STUB_DIR/stop.args")" "compose -p p --profile * stop"
echo "-- a killed supervisor whose saved config is not trusted: the recovery refuses, asks compose nothing and names the stop command [R30-O1]"
reset_live; : >"$STUB_UP_LOG"; rm -f "$STUB_DIR/up.pid" "$STUB_DIR/stop.args"
run_sup STUB_MODE=loopback STUB_UP_SECS=60 >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
wait_for_sup; wait_for_file "$STUB_DIR/up.pid"; sleep 1
sup_pid="$(lock_sup_pid)"; up_pid="$(cat "$STUB_DIR/up.pid")"
kill -KILL "$sig_pid" "$sup_pid"; wait "$sig_pid" 2>/dev/null
chmod 644 "$STATE/config.yml"
out="$(run_stub STUB_STOP_FAILS=1 -- bash deploy/run.sh --stop 2>&1)"; rc=$?
case "$out" in *"not owned by you or root with mode 600"*"recovery refuses to judge or stop the project"*"docker compose -p p stop"*) r=refused ;; *) r="[$out]" ;; esac
eq "--stop after the supervisor was killed, with a config.yml of mode 644: the recovery refuses and names the command with -p" "$r" refused
eq "and exits non-zero (exit $rc)" "$([ "$rc" -ne 0 ] && echo nz)" nz
case "$out" in *"judged and stopped"*) r="[said it stopped]" ;; *) r=honest ;; esac
eq "and does not say the project was judged and stopped" "$r" honest
alive=gone; proc_alive "$up_pid" && alive=alive
eq "the orphaned up is still ended" "$alive" gone
eq "and compose stopped nothing" "$(log_count '^STOPPED$')" 0
echo "-- [R31-5] an unsuccessful recovery remains pending"
printf 'web p-web-1 running\n' >"$STUB_DIR/live.txt"
out="$(run_stub STUB_STOP_FAILS=1 -- bash deploy/run.sh --stop 2>&1)"; rc=$?
eq "second stop still refuses" "$rc" 1
case "$out" in *"docker compose -p p stop"*) r=names ;; *) r="$out" ;; esac
eq "second stop names the command" "$r" names
out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
eq "new run refuses pending stop" "$rc" 1
reset_live
: >"$STUB_DIR/live.txt"
out="$(run_stub -- bash deploy/run.sh --stop 2>&1)"; rc=$?
eq "no running containers clears pending stop" "$rc" 0
eq "marker removed" "$([ ! -e "$STATE/stop-pending" ] && echo yes)" yes
reset_live; : >"$STUB_UP_LOG"
echo "-- [R31-5] a stop that cannot be recorded leaves the status running"
reset_live; : >"$STUB_UP_LOG"; rm -f "$STUB_DIR/up.pid"
run_sup STUB_MODE=loopback STUB_UP_SECS=60 >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
wait_for_sup; wait_for_file "$STUB_DIR/up.pid"; sleep 1
sup_pid="$(lock_sup_pid)"
kill -KILL "$sig_pid" "$sup_pid"; wait "$sig_pid" 2>/dev/null
chmod 644 "$STATE/config.yml"
mkdir -p "$STATE/stop-pending/x"
out="$(run_stub -- timeout 60 bash deploy/run.sh --stop 2>&1)"; rc=$?
eq "the refused recovery ends and exits 1 (124 would be a wait that never ends)" "$rc" 1
eq "and the status is still running, so it is not forgotten" "$(awk '{print $1}' "$STATE/status")" running
rm -rf "$STATE/stop-pending" "$STATE/config.yml"
out="$(run_stub -- timeout 60 bash deploy/run.sh --stop 2>&1)"; rc=$?
eq "and the next --stop recovers again, over the dead lock (exit $rc)" "$rc:$(awk '{print $1}' "$STATE/status")" 0:done
reset_live; : >"$STUB_UP_LOG"
echo "-- the recovery signals only the up it recorded"
sleep 1000 &
stranger=$!
reset_live; : >"$STUB_UP_LOG"
plant_lock supervisor 999999 proc:1 "running $TOK"
printf '%s %s %s\n' "$stranger" "proc:1" "$TOK" >"$STATE/up.pid"
out="$(run_stub -- bash deploy/run.sh --stop 2>&1)"; rc=$?
alive=gone; proc_alive "$stranger" && alive=alive
eq "an up.pid whose pid now belongs to another process: the recovery does not signal it" "$alive" alive
case "$out" in *"is not the docker compose up of the last run"*) r=says-not ;; *) r="[$out]" ;; esac
eq "and says so" "$r" says-not
kill "$stranger" 2>/dev/null; wait "$stranger" 2>/dev/null

echo "== R23: the state directory is private, and nothing in it is followed or sourced [R23-S5]"
SD_ROOT="$(mktemp -d)"
printf 'victim\n' >"$SD_ROOT/victim"
reset_live
ln -s "$SD_ROOT/real" "$SD_ROOT/link"; mkdir -m 700 "$SD_ROOT/real"
out="$(run_sup STUB_MODE=loopback RUN_STATE_DIR="$SD_ROOT/link" 2>&1)"; rc=$?
case "$out" in *"is a symbolic link"*) r=refused ;; *) r="[$out]" ;; esac
eq "RUN_STATE_DIR that is a symbolic link is refused (exit $rc)" "$r$rc" refused1
eq "and nothing is written through it" "$(ls -A "$SD_ROOT/real" | wc -l | tr -d ' ')" 0
mkdir -m 770 "$SD_ROOT/group"; chmod 770 "$SD_ROOT/group"
out="$(run_sup STUB_MODE=loopback RUN_STATE_DIR="$SD_ROOT/group" 2>&1)"; rc=$?
case "$out" in *"writable by its group or others"*) r=refused ;; *) r="[$out]" ;; esac
eq "a group-writable state directory is refused (exit $rc)" "$r$rc" refused1
: >"$SD_ROOT/file"
out="$(run_sup STUB_MODE=loopback RUN_STATE_DIR="$SD_ROOT/file" 2>&1)"; rc=$?
case "$out" in *"is not a directory"*) r=refused ;; *) r="[$out]" ;; esac
eq "a state path that is a file is refused (exit $rc)" "$r$rc" refused1
mkdir -p "$SD_ROOT/open/run"; chmod 700 "$SD_ROOT/open/run"; chmod 777 "$SD_ROOT/open"
out="$(run_sup STUB_MODE=loopback RUN_STATE_DIR="$SD_ROOT/open/run" 2>&1)"; rc=$?
case "$out" in *"which its group or others can write"*) r=refused ;; *) r="[$out]" ;; esac
eq "a state directory inside one others can write (no sticky bit) is refused (exit $rc)" "$r$rc" refused1
chmod 1777 "$SD_ROOT/open"
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=1 RUN_STATE_DIR="$SD_ROOT/open/run" 2>&1)"; rc=$?
eq "with the sticky bit (like /tmp) it is accepted (exit 0)" "$rc" 0
chmod 755 "$SD_ROOT/open"
if [ "$(id -u)" = 0 ]; then
  mkdir -p "$SD_ROOT/theirs"; chown 65534 "$SD_ROOT/theirs"; chmod 700 "$SD_ROOT/theirs"
  out="$(run_sup STUB_MODE=loopback RUN_STATE_DIR="$SD_ROOT/theirs" 2>&1)"; rc=$?
  case "$out" in *"is owned by uid 65534"*) r=refused ;; *) r="[$out]" ;; esac
  eq "as root: a state directory owned by another user is refused (exit $rc)" "$r$rc" refused1
  eq "and nothing is written into it" "$(ls -A "$SD_ROOT/theirs" | wc -l | tr -d ' ')" 0
else
  echo "SKIP  a state directory owned by another user: needs root to make one"
fi
echo "== R24: the state directory has no group or other bits, is resolved once, and its files are private [R24-S3 R24-S4]"
mkdir -m 755 "$SD_ROOT/readable"; chmod 755 "$SD_ROOT/readable"
out="$(run_sup STUB_MODE=loopback RUN_STATE_DIR="$SD_ROOT/readable" 2>&1)"; rc=$?
case "$out" in *"can be read by its group or others (mode 755"*) r=refused ;; *) r="[$out]" ;; esac
eq "a state directory with mode 755 is refused (exit $rc)" "$r$rc" refused1
eq "and nothing is written into it" "$(ls -A "$SD_ROOT/readable" | wc -l | tr -d ' ')" 0
mkdir "$SD_ROOT/half"; chmod 750 "$SD_ROOT/half"
out="$(run_sup STUB_MODE=loopback RUN_STATE_DIR="$SD_ROOT/half" 2>&1)"; rc=$?
case "$out" in *"can be read by its group or others (mode 750"*) r=refused ;; *) r="[$out]" ;; esac
eq "mode 750 is refused too (exit $rc)" "$r$rc" refused1
eq "a state file made under umask 000 is still mode 600" "$(umask 000; fresh_write "$SD_ROOT/f600" x; path_owner_mode "$SD_ROOT/f600" | awk '{print $2}')" 600
eq "and so is an empty one" "$(umask 000; fresh_file "$SD_ROOT/f600e"; path_owner_mode "$SD_ROOT/f600e" | awk '{print $2}')" 600
reset_live
run_attached loopback
modes="$(for f in status supervisor.log up.log; do path_owner_mode "$STATE/$f" | awk '{print $2}'; done | sort -u | tr '\n' ' ')"
eq "after a run, status, supervisor.log and up.log are mode 600" "$modes" "600 "
# One resolution: STATE_DIR is the physical path that was judged, however the name was written.
mkdir -m 700 "$SD_ROOT/phys"; ln -s "$SD_ROOT/phys" "$SD_ROOT/via"
r="$(prepare_state_dir "$SD_ROOT/via/sub" "$RUN_DIR" >/dev/null 2>&1; echo "$STATE_DIR")"
eq "a name through a linked parent: STATE_DIR is the physical path" "$r" "$(cd -P "$SD_ROOT/phys" && pwd -P)/sub"
case "$(state_dir_problem "$SD_ROOT/via/sub" "$RUN_DIR")" in *"not the physical path"*) r=refused ;; *) r="[$(state_dir_problem "$SD_ROOT/via/sub" "$RUN_DIR")]" ;; esac
eq "a path that is not physical is not judged (it could be swapped)" "$r" refused
# The default state directory lives in <repo>/deploy: a clone made under umask 002, or
# a user's clone run by root, has a group-writable or foreign deploy/ and still works.
chmod 775 "$RUN_DIR/deploy"
# The host's own groups are not what this test is about (on Alpine, root's group has other
# members): a name service of its own says the owner's group is private.
cat >"$STUB_DIR/getent" <<'GETENT'
#!/bin/sh
case "$1" in passwd) data="$STUB_GETENT_PASSWD" ;; group) data="$STUB_GETENT_GROUP" ;; *) exit 2 ;; esac
if [ -z "${2:-}" ]; then printf '%s\n' "$data"; exit 0; fi
out="$(printf '%s\n' "$data" | awk -F: -v k="$2" '$1 == k || $3 == k')"
[ -n "$out" ] || exit 2
printf '%s\n' "$out"
GETENT
chmod +x "$STUB_DIR/getent"
SD_UID="$(path_owner_mode "$RUN_DIR" | awk '{print $1}')"; SD_GID="$(path_group "$RUN_DIR")"
export STUB_GETENT_PASSWD="own:x:$SD_UID:$SD_GID:::" STUB_GETENT_GROUP="own:x:$SD_GID:"
reset_live
run_attached loopback
unset STUB_GETENT_PASSWD STUB_GETENT_GROUP SD_UID SD_GID
rm -f "$STUB_DIR/getent"
eq "a group-writable deploy/ (umask 002 clone): the default state directory is accepted" "$rc" 0
chmod 755 "$RUN_DIR/deploy"
mkdir -p "$SD_ROOT/g/run"; chmod 700 "$SD_ROOT/g/run"; chmod 775 "$SD_ROOT/g"
out="$(run_sup STUB_MODE=loopback RUN_STATE_DIR="$SD_ROOT/g/run" 2>&1)"; rc=$?
case "$out" in *"which its group or others can write"*) r=refused ;; *) r="[$out]" ;; esac
eq "but the same parent for any other directory is still refused (exit $rc)" "$r$rc" refused1
chmod 755 "$SD_ROOT/g"

echo "== R24: key files keep their owner, and an unusable one is named [R24-S2 R24-5 R24-S8]"
if [ "$(id -u)" = 0 ]; then
  chown 65534 "$RUN_DIR/deploy/oauth-private.pem" "$RUN_DIR/deploy/oauth-refresh.key"
  reset_live
  run_attached loopback
  eq "as root: a key owned by another uid is refused by the walk (R28-S2), never handed to anyone (exit $rc)" "$rc$(path_owner_mode "$RUN_DIR/deploy/oauth-private.pem" | awk '{print $1}')$(path_owner_mode "$RUN_DIR/deploy/oauth-refresh.key" | awk '{print $1}')" 16553465534
  case "$out" in *"oauth-private.pem is owned by uid 65534, not by you (0), root or the owner of"*) r=says ;; *) r="[$out]" ;; esac
  eq "and says whose it is" "$r" says
  chown 0 "$RUN_DIR/deploy/oauth-private.pem" "$RUN_DIR/deploy/oauth-refresh.key"
  printf 'MCP_CLIENT_SECRET=x\n' >"$RUN_DIR/.env"; chown 65534 "$RUN_DIR/.env"
  reset_live
  run_attached loopback
  eq "as root: a foreign-owned .env is refused too (exit $rc)" "$rc$(path_owner_mode "$RUN_DIR/.env" | awk '{print $1}')" 165534
  chown 0 "$RUN_DIR/.env"
  chown 0 "$RUN_DIR/deploy/oauth-private.pem" "$RUN_DIR/deploy/oauth-refresh.key"
  reset_live
  run_attached loopback
  eq "as root: a root-owned key stays root-owned" "$(path_owner_mode "$RUN_DIR/deploy/oauth-private.pem" | awk '{print $1}')$(path_owner_mode "$RUN_DIR/deploy/oauth-refresh.key" | awk '{print $1}')" 00
else
  echo "SKIP  key owners under root: needs root to make a foreign-owned file"
fi
# Judged by a caller who is not root: the owner test uses a stat stand-in for the uid
# (a directory owned by uid 1000, the caller; the file by another user).
r="$(
  d="$(mktemp -d)"; printf 'k\n' >"$d/k"; chmod 600 "$d/k"
  path_owner_mode() { if [ "$1" = "$d" ]; then echo "1000 755"; else echo "65534 600"; fi; }
  id() { if [ "${1:-}" = -u ]; then echo 1000; else command id "$@"; fi; }
  secret_file_check "$d/k" 2>&1
  echo "rc=$?"
  rm -rf "$d"
)"
case "$r" in *"is owned by uid 65534, not by you (1000), root or the owner of its directory"*"sudo chown 1000 "*"rc=1") r=refused-with-hint ;; *) r="[$r]" ;; esac
eq "as another user: a key owned by neither the caller, root nor the owner of its directory is refused with the chown to run" "$r" refused-with-hint
r="$(
  d="$(mktemp -d)"; printf 'k\n' >"$d/k"; chmod 644 "$d/k"
  path_owner_mode() { if [ "$1" = "$d" ]; then echo "1000 755"; else echo "0 644"; fi; }
  id() { if [ "${1:-}" = -u ]; then echo 1000; else command id "$@"; fi; }
  secret_file_check "$d/k" 2>&1
  echo "rc=$?"
  rm -rf "$d"
)"
case "$r" in *"is owned by uid 0 and has mode 644"*"sudo chown 1000 "*"chmod 600"*"rc=1") r=refused-with-hint ;; *) r="[$r]" ;; esac
eq "as another user: a root-owned loose key is refused with the chmod to run (it cannot be changed)" "$r" refused-with-hint
chmod 644 "$RUN_DIR/deploy/oauth-private.pem" "$RUN_DIR/deploy/oauth-refresh.key"
reset_live
run_attached loopback
eq "keys with mode 644 are made 600 and the run goes on" "$rc$(path_owner_mode "$RUN_DIR/deploy/oauth-private.pem" | awk '{print $2}')$(path_owner_mode "$RUN_DIR/deploy/oauth-refresh.key" | awk '{print $2}')" 0600600
printf '#!/bin/sh\nexit 0\n' >"$STUB_DIR/chmod"; chmod +x "$STUB_DIR/chmod"
/bin/chmod 644 "$RUN_DIR/deploy/oauth-refresh.key"
out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
case "$out" in *"oauth-refresh.key has mode 644 and chmod 600 did not take"*"drvfs"*) r=refused ;; *) r="[$out]" ;; esac
eq "a key whose mode chmod cannot change (drvfs) is refused with the reason (exit $rc)" "$r$rc" refused1
/bin/chmod 600 "$RUN_DIR/deploy/oauth-refresh.key"
# drvfs: chmod changes nothing, and a new file is made at 0777. No secret is generated
# or written before that is known (R25-S4), and .env is judged like the keys (R25-S3).
mv "$RUN_DIR/deploy/oauth-private.pem" "$RUN_DIR/key.pem.bak"; mv "$RUN_DIR/deploy/oauth-refresh.key" "$RUN_DIR/key.bak"
mv "$RUN_DIR/.env" "$RUN_DIR/env.bak"
out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
case "$out" in *"does not keep a file's mode"*"drvfs"*"Nothing was written"*) r=refused ;; *) r="[$out]" ;; esac
eq "a file system that ignores chmod: refused before any key is made (exit $rc)" "$r$rc" refused1
eq "and no key file or probe is left behind" "$(ls -A "$RUN_DIR/deploy" | grep -cE 'oauth-private.pem|oauth-refresh.key|secret-probe')" 0
mv "$RUN_DIR/key.pem.bak" "$RUN_DIR/deploy/oauth-private.pem"; mv "$RUN_DIR/key.bak" "$RUN_DIR/deploy/oauth-refresh.key"
out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
eq "and .env is not created there (exit $rc)" "$([ -e "$RUN_DIR/.env" ] && echo made || echo none)" none
mv "$RUN_DIR/env.bak" "$RUN_DIR/.env"
rm -f "$STUB_DIR/chmod"
mv "$RUN_DIR/deploy/oauth-private.pem" "$RUN_DIR/key.pem.bak"; mkdir "$RUN_DIR/deploy/oauth-private.pem"
out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
case "$out" in *"oauth-private.pem is a directory"*"plain docker compose up"*"rmdir"*) r=says-why ;; *) r="[$out]" ;; esac
eq "a directory where the signing key belongs (plain docker compose up) is named with its fix (exit $rc)" "$r$rc" says-why1
rmdir "$RUN_DIR/deploy/oauth-private.pem"; mv "$RUN_DIR/key.pem.bak" "$RUN_DIR/deploy/oauth-private.pem"

echo "== R26: an owner or mode is read back after it is set, a secret is written whole, the app checkout is read from the resolved config [R26-S1 R26-1 R26-2 R26-4 R26-P1 R26-P2 R26-P4 R26-P5]"
owner_of() { path_owner_mode "$1" | awk '{print $1}'; } # <path>
if [ "$(id -u)" = 0 ]; then
  # R26-S1: chown that changes nothing (drvfs mounted with uid=1000): never reported as done.
  chown 65534 "$RUN_DIR/deploy/oauth-refresh.key"
  printf '#!/bin/sh\nexit 0\n' >"$STUB_DIR/chown"; chmod +x "$STUB_DIR/chown"
  reset_live
  out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
  case "$out" in *"oauth-refresh.key is owned by uid 65534, not by you (0), root or the owner of"*) r=refused ;; *) r="[$out]" ;; esac
  eq "as root: a foreign-owned key is refused by the walk with the reason (exit $rc)" "$r$rc" refused1
  case "$out" in *"now owned by root"* | *"made root-owned"*) r=claims-it ;; *) r=silent ;; esac
  eq "and the run never says the file is root-owned" "$r" silent
  rm -f "$STUB_DIR/chown"
  chown 0 "$RUN_DIR/deploy/oauth-refresh.key"
  # R26-1: the owner of the directory is an acceptable owner of the file; R25-S1 (a key of uid 1000 in a
  # root-owned deploy/) stays closed, see "as root: a key owned by another uid is handed to root".
  chown 65534 "$RUN_DIR/deploy" "$RUN_DIR/deploy/oauth-private.pem" "$RUN_DIR/deploy/oauth-refresh.key" "$RUN_DIR" "$RUN_DIR/.env"
  reset_live
  run_attached loopback
  eq "as root: keys and .env owned by the owner of their directory keep that owner (exit $rc)" "$rc$(owner_of "$RUN_DIR/deploy/oauth-private.pem")$(owner_of "$RUN_DIR/deploy/oauth-refresh.key")$(owner_of "$RUN_DIR/.env")" 0655346553465534
  chown 0 "$RUN_DIR" "$RUN_DIR/deploy" "$RUN_DIR/deploy/oauth-private.pem" "$RUN_DIR/deploy/oauth-refresh.key" "$RUN_DIR/.env"
  # An appended .env keeps its owner and group (the append needs openssl for the new secret).
  if command -v openssl >/dev/null 2>&1; then
    chown 65534:65533 "$RUN_DIR/.env" "$RUN_DIR"
    printf 'OTHER=3\n' >"$RUN_DIR/.env"
    reset_live
    run_attached loopback
    eq "as root: an .env appended to keeps its owner and group (exit $rc)" "$rc$(stat -c '%u:%g' "$RUN_DIR/.env")" 065534:65533
    chown 0:0 "$RUN_DIR" "$RUN_DIR/.env"
    printf 'MCP_CLIENT_SECRET=x\n' >"$RUN_DIR/.env"
  else
    chown 0:0 "$RUN_DIR" "$RUN_DIR/.env"
    echo "SKIP  an .env appended to keeps its owner and group: openssl is not installed"
  fi
else
  echo "SKIP  owners under root (R26-S1, R26-1): needs root to make a foreign-owned file"
  chmod 000 "$RUN_DIR/deploy/oauth-refresh.key"
  reset_live
  out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
  case "$out" in *"oauth-refresh.key is not readable by you"*"sudo chown"*) r=says ;; *) r="[$out]" ;; esac
  eq "a key you cannot read is named before its length is judged (exit $rc)" "$r$rc" says1
  chmod 600 "$RUN_DIR/deploy/oauth-refresh.key"
fi
# The probe also reads the owner: a new file made by this user must be this user's.
r="$(
  d="$(mktemp -d)"
  path_owner_mode() { echo "1000 600"; }
  id() { if [ "${1:-}" = -u ]; then echo 0; else command id "$@"; fi; }
  secret_fs_probe "$d" 2>&1
  echo "rc=$? left=$(ls -A "$d" | wc -l | tr -d ' ')"
  rm -rf "$d"
)"
case "$r" in *"does not keep a file's owner"*"owned by uid 1000"*"Nothing was written"*"rc=1 left=0") r=refused ;; *) r="[$r]" ;; esac
eq "a file system that gives a new file another owner than this user (drvfs uid=1000, as root) fails the probe" "$r" refused
r="$(
  d="$(mktemp -d)"
  secret_fs_probe "$d" 2>&1
  echo "rc=$?"
  rm -rf "$d"
)"
eq "and a normal directory passes it" "$r" "rc=0"
# R26-P1: a write that fails or is cut short leaves nothing, and does not touch the old file.
r="$(
  d="$(mktemp -d)"
  (ulimit -f 1; trap '' XFSZ; secret_file_write "$d/k" "$(head -c 3000 /dev/zero | tr '\0' a)" 2>&1; echo "rc=$?")
  echo "left=$(ls -A "$d" | wc -l | tr -d ' ')"
  rm -rf "$d"
)"
case "$r" in *"cannot write"*"nothing was changed"*"rc=1"*"left=0") r=refused ;; *) r="[$r]" ;; esac
eq "a new secret that cannot be written whole (file size limit) leaves no file and no temporary file" "$r" refused
r="$(
  d="$(mktemp -d)"
  printf 'A=1\n' >"$d/e"; chmod 600 "$d/e"
  (ulimit -f 1; trap '' XFSZ; secret_file_write "$d/e" "$(head -c 3000 /dev/zero | tr '\0' a)" append 2>&1; echo "rc=$?")
  echo "kept=$(cat "$d/e") left=$(ls -A "$d" | wc -l | tr -d ' ')"
  rm -rf "$d"
)"
case "$r" in *"rc=1"*"kept=A=1 left=1") r=untouched ;; *) r="[$r]" ;; esac
eq "an append that cannot be written whole leaves the old file as it was" "$r" untouched
r="$(
  d="$(mktemp -d)"
  secret_file_write "$d/k" x apend 2>&1; echo "rc=$?"
  ls -A "$d" | wc -l | tr -d ' '
  rm -rf "$d"
)"
case "$r" in *"unknown mode 'apend'"*"rc=1"*0) r=refused ;; *) r="[$r]" ;; esac
eq "an unknown write mode is refused, not taken for new [R26-4]" "$r" refused
r="$(
  d="$(mktemp -d)"
  secret_file_write "$d/k" "" 2>&1; echo "rc=$?"
  ls -A "$d" | wc -l | tr -d ' '
  rm -rf "$d"
)"
case "$r" in *"nothing to write"*"rc=1"*0) r=refused ;; *) r="[$r]" ;; esac
eq "an empty secret is never written" "$r" refused
# An empty existing key is refused, not accepted.
for kf in oauth-private.pem oauth-refresh.key; do
  cp "$RUN_DIR/deploy/$kf" "$RUN_DIR/keep.bak"
  : >"$RUN_DIR/deploy/$kf"; chmod 600 "$RUN_DIR/deploy/$kf"
  reset_live
  out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
  case "$out" in *"$kf is empty"*"remove it to make a new one"*) r=refused ;; *) r="[$out]" ;; esac
  eq "an empty $kf is refused, not accepted (exit $rc)" "$r$rc" refused1
  cp "$RUN_DIR/keep.bak" "$RUN_DIR/deploy/$kf"; chmod 600 "$RUN_DIR/deploy/$kf"; rm -f "$RUN_DIR/keep.bak"
done
# R26-P4: no secret goes through an existing entry (a FIFO, or a link to one).
r="$(
  d="$(mktemp -d)"
  mkfifo "$d/f"; ln -s "$d/f" "$d/l"
  timeout 5 cat "$d/f" >"$d/got" 2>/dev/null &
  rd=$!
  sleep 0.3
  secret_file_write "$d/f" topsecret new >/dev/null 2>&1; a=$?
  secret_file_write "$d/l" topsecret replace >/dev/null 2>&1; b=$?
  kill "$rd" 2>/dev/null; wait "$rd" 2>/dev/null
  echo "new=$a replace=$b got=$(wc -c <"$d/got" | tr -d ' ') link=$([ -L "$d/l" ] && echo link || echo file) fifo=$([ -p "$d/f" ] && echo fifo || echo other)"
  rm -rf "$d"
)"
eq "a FIFO is refused for new, and a link to one is replaced by a file: nothing reaches the FIFO" "$r" "new=1 replace=0 got=0 link=file fifo=fifo"
# R26-P5: an exported or indented MCP_CLIENT_SECRET is the operator's, not a missing one.
for line in 'export MCP_CLIENT_SECRET=mine' '  MCP_CLIENT_SECRET=mine' 'export   MCP_CLIENT_SECRET=mine'; do
  printf '%s\n' "$line" >"$RUN_DIR/.env"; chmod 600 "$RUN_DIR/.env"
  reset_live
  out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=4 2>&1)"; rc=$?
  eq "'$line' is found: no second MCP_CLIENT_SECRET is added (exit $rc)" "$(grep -c 'MCP_CLIENT_SECRET=' "$RUN_DIR/.env")" 1
done
printf 'MCP_CLIENT_SECRET=x\n' >"$RUN_DIR/.env"; chmod 600 "$RUN_DIR/.env"
# R26-2: the app checkout comes from the resolved config (override files, COMPOSE_FILE, quoting, CRLF).
cp "$RUN_ROOT/liz-whiteboard/entrypoint.sh" "$RUN_ROOT/entrypoint.keep"   # the sibling holds the old checkout while these cases run
printf '#!/bin/sh\nexec bun run serve\n' >"$RUN_ROOT/liz-whiteboard/entrypoint.sh"
for variant in plain quoted single crlf; do
  case "$variant" in
    plain) ctx="$RUN_ROOT/liz-whiteboard" ;;
    quoted) ctx="\"$RUN_ROOT/liz-whiteboard\"" ;;
    single) ctx="'$RUN_ROOT/liz-whiteboard'" ;;
    crlf) ctx="$RUN_ROOT/liz-whiteboard"$'\r' ;;
  esac
  : >"$STUB_UP_LOG"
  out="$(run_sup STUB_MODE=loopback STUB_APP_CTX="$ctx" 2>&1)"; rc=$?
  case "$out" in *"would build from $RUN_ROOT/liz-whiteboard"*"cannot stage the key files"*) r=refused ;; *) r="[$out]" ;; esac
  eq "the app context named by the resolved config ($variant) is the one judged: an old checkout there is refused (exit $rc)" "$r$rc" refused1
  eq "before up runs ($variant)" "$(cat "$STUB_UP_LOG")" ""
done
printf '# stage_key_file() was here\nexec bun run serve\n' >"$RUN_ROOT/liz-whiteboard/entrypoint.sh"
out="$(run_sup STUB_MODE=loopback STUB_APP_CTX="$RUN_ROOT/liz-whiteboard" 2>&1)"; rc=$?
eq "stage_key_file in a comment is not the function (exit $rc)" "$rc" 1
printf 'stage_key_file() {\n  :\n}\n' >"$RUN_ROOT/liz-whiteboard/entrypoint.sh"
out="$(run_sup STUB_MODE=loopback STUB_APP_CTX="$RUN_ROOT/liz-whiteboard" STUB_UP_SECS=2 2>&1)"; rc=$?
eq "and the function at the start of a line is (exit $rc)" "$rc" 0
cp "$RUN_ROOT/entrypoint.keep" "$RUN_ROOT/liz-whiteboard/entrypoint.sh"; rm -f "$RUN_ROOT/entrypoint.keep"
# R26-P2: a config.yml that cannot be written is not left, and no temporary file is.
# A file system with no hard links: ln fails everywhere, and the write still lands (by rename).
r="$(
  d="$(mktemp -d)"; printf '#!/bin/sh\nexit 1\n' >"$d/ln"; chmod +x "$d/ln"; mkdir "$d/w"
  PATH="$d:$PATH"; secret_file_write "$d/w/k" topsecret 2>&1; echo "rc=$? $(cat "$d/w/k") left=$(ls -A "$d/w" | wc -l | tr -d ' ')"
  rm -rf "$d"
)"
eq "a file system without hard links: the secret is still written, whole" "$r" "rc=0 topsecret left=1"
real_ln="$(command -v ln)"; real_mv="$(command -v mv)"
printf '#!/bin/sh\ncase "$*" in *config.yml*) exit 1 ;; esac\nexec %s "$@"\n' "$real_ln" >"$STUB_DIR/ln"; chmod +x "$STUB_DIR/ln"
printf '#!/bin/sh\ncase "$*" in *config.yml*) exit 1 ;; esac\nexec %s "$@"\n' "$real_mv" >"$STUB_DIR/mv"; chmod +x "$STUB_DIR/mv"
reset_live
out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
rm -f "$STUB_DIR/ln" "$STUB_DIR/mv"
case "$out" in *"cannot write"*"config.yml"*) r=refused ;; *) r="[$out]" ;; esac
eq "a config.yml that cannot be put in place stops the run (exit $rc)" "$r$rc" refused1
eq "and neither it nor a temporary file is left" "$(ls -A "$STATE" | grep -cE '^config\.yml$|secret-new')" 0
echo "== R24: config.yml does not outlive a run.sh that never started a supervisor [R24-10]"
rm -f "$STATE/supervisor.log"; mkdir "$STATE/supervisor.log"
reset_live
out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
case "$out" in *"cannot create"*"supervisor.log"*) r=refused ;; *) r="[$out]" ;; esac
eq "a run.sh that cannot make its log exits 1 (exit $rc)" "$r$rc" refused1
eq "and leaves no config.yml" "$([ -e "$STATE/config.yml" ] && echo left || echo gone)" gone
rmdir "$STATE/supervisor.log"

echo "== R24: no signal trap of run.sh calls read, directly or through a function [R24-6]"
# A trap handler that runs the read builtin while a nap (read -t) is under way makes
# bash clear the nap's timeout, and the nap never ends (seen with bash 5.2): the
# handlers of run.sh may only set variables. Names of functions the handler calls
# are followed through run.sh and run-state.sh.
# Only the form `trap NAME SIGNALS` is followed: a handler written inline, `trap '...' INT`, is not
# checked, so run.sh names its handlers.
trap_handler_reads() { # <script>: prints "<handler> -> <function>" for each offender
  local script="$1" handler fn seen="" queue line
  local -a todo=()
  fn_body() { # <name>
    awk -v n="$1" '$0 ~ "^" n "\\(\\) \\{" { p = 1; print; if ($0 ~ /}[[:space:]]*$/) exit; next } p { print } p && /^}/ { exit }' "$script" "$PWD/run-state.sh" | sed 's/#.*//'
  }
  while read -r handler; do
    todo=("$handler")
    seen=" $handler "
    while [ "${#todo[@]}" -gt 0 ]; do
      fn="${todo[0]}"; todo=("${todo[@]:1}")
      line="$(fn_body "$fn")"
      if grep -Eq '(^|[^A-Za-z_-])read[[:space:]]' <<<"$line"; then echo "$handler -> $fn"; fi
      for w in $(grep -Eo '[A-Za-z_][A-Za-z0-9_]*' <<<"$line" | sort -u); do
        case "$seen" in *" $w "*) continue ;; esac
        [ -n "$(fn_body "$w")" ] || continue
        seen="$seen$w "
        todo+=("$w")
      done
    done
  done < <(grep -E "^trap [A-Za-z_]+ [A-Z ]*(INT|TERM|HUP|PIPE|QUIT|USR1|USR2)" "$script" | awk '{print $2}' | sort -u)
}
eq "run.sh's INT, TERM, HUP and PIPE handlers reach no read" "$(trap_handler_reads "$PWD/run.sh" | tr '\n' ' ')" ""
BAD_RUN="$(mktemp)"
printf 'on_signal() { read -r x <f; }\ntrap on_signal INT TERM\n' >"$BAD_RUN"
eq "and the check fires on a handler that reads" "$(trap_handler_reads "$BAD_RUN" | tr '\n' ' ')" "on_signal -> on_signal "
printf 'on_signal() { helper; }\nhelper() { proc_gone; }\nproc_gone() { read -r y <g; }\ntrap on_signal TERM\n' >"$BAD_RUN"
eq "and on a handler that reaches a read through functions" "$(trap_handler_reads "$BAD_RUN" | tr '\n' ' ')" "on_signal -> proc_gone "
rm -f "$BAD_RUN"

# Links planted in a private state directory are replaced, never written through,
# and an old state.sh is removed, never run.
for f in supervisor.log status config.yml up.log up.pid supervisor.log.1; do rm -rf "$STATE/$f"; ln -s "$SD_ROOT/victim" "$STATE/$f"; done
printf 'touch %s/pwned\n' "$SD_ROOT" >"$STATE/state.sh"
reset_live
run_attached loopback
eq "a run with links planted for every state file exits 0" "$rc" 0
eq "and the file they point to is untouched" "$(cat "$SD_ROOT/victim")" victim
eq "an old state.sh is never run" "$([ -e "$SD_ROOT/pwned" ] && echo ran || echo not-run)" not-run
eq "and is removed" "$([ -e "$STATE/state.sh" ] && echo there || echo gone)" gone
eq "the state directory is mode 700" "$(path_owner_mode "$STATE" | awk '{print $2}')" 700
rm -rf "$STATE/lock"; ln -s "$SD_ROOT/real" "$STATE/lock"
out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
case "$out" in *"is held, but it is not a directory"*) r=refused ;; *) r="[$out]" ;; esac
eq "a lock that is a link is refused, not followed (exit $rc)" "$r$rc" refused1
rm -f "$STATE/lock"
rm -rf "$SD_ROOT"

echo "== R23: numeric settings are whole seconds, clamped [R23-S10]"
for pair in inf:3 nan:3 -1:3 1.5:3 0x10:3 '':3 ' 5':3 1e3:3 99:30 0:1 08:8 7:7; do
  RUN_WATCH_INTERVAL="${pair%:*}" knob v RUN_WATCH_INTERVAL 3 1 30
  eq "RUN_WATCH_INTERVAL='${pair%:*}' gives ${pair##*:}" "$v" "${pair##*:}"
done
r="$(RUN_ORPHAN_GRACE=inf knob v RUN_ORPHAN_GRACE 30 0 120 warn 2>&1)"
case "$r" in *"RUN_ORPHAN_GRACE=inf is not a whole number"*"using 30"*) r=warns ;; *) r="[$r]" ;; esac
eq "a value that is not used as written is said once" "$r" warns
set_live running unless-stopped p_default "127.0.0.1|4944/8080/tcp"; : >"$STUB_UP_LOG"
watch_start
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=40 STUB_UP_LATE=2 RUN_ORPHAN_GRACE=0 RUN_WATCH_INTERVAL=inf 2>&1)"; rc=$?
eq "RUN_WATCH_INTERVAL=inf: a 0.0.0.0 listener that appears while up runs is judged by the poll (exit 1)" "$rc" 1
eq "within seconds (the default interval), not when up ends (40 s)" "$([ "$(watch_secs)" -lt 15 ] && echo yes || echo "no ($(watch_secs) s)")" yes
case "$out" in *"RUN_WATCH_INTERVAL=inf is not a whole number"*) r=warns ;; *) r="[$out]" ;; esac
eq "and the log says the value was not used" "$r" warns
out="$(run_sup STUB_MODE=loopback RUN_STOP_WAIT=inf -- --stop 2>&1)"; rc=$?
eq "RUN_STOP_WAIT=inf is not an error for --stop (exit $rc)" "$rc" 0

echo "== R23: the logs are capped, and container output stays out of the supervisor's [R23-5]"
reset_live; : >"$STUB_UP_LOG"
run_sup STUB_MODE=loopback STUB_UP_SECS=3 STUB_UP_NOISY=80 >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
max=0
while kill -0 "$sig_pid" 2>/dev/null; do
  s="$(wc -c <"$STATE/up.log" 2>/dev/null | tr -d ' ')"
  [ "${s:-0}" -le "$max" ] || max="$s"
  sleep 0.2
done
wait "$sig_pid"; rc=$?
eq "a noisy up (about 8 MiB of container output): the run exits 0" "$rc" 0
eq "up.log never grew past 4 MiB (cap 1 MiB, cut every second; largest seen $max bytes)" "$([ "$max" -le 4194304 ] && echo yes || echo no)" yes
eq "up.log and up.log.1 together hold at most about 2 MiB at the end" "$([ "$(cat "$STATE/up.log" "$STATE/up.log.1" 2>/dev/null | wc -c)" -le 2200000 ] && echo yes || echo no)" yes
eq "the supervisor's log stays small" "$([ "$(wc -c <"$STATE/supervisor.log")" -lt 65536 ] && echo yes || echo no)" yes
eq "and holds no container output" "$(grep -c 'container log line' "$STATE/supervisor.log")" 0
eq "the tail is kept in up.log.1" "$([ "$(grep -c 'container log line' "$STATE/up.log.1" 2>/dev/null)" -gt 0 ] && echo kept || echo missing)" kept
# run.sh follows the supervisor's log into the new file when the supervisor rotates it.
r="$(
  LOG="$(mktemp)"; OUT_DEAD=0; LOG_REOPEN=0
  printf 'one\n' >"$LOG"; exec 9<"$LOG"
  mv "$LOG" "$LOG.1"; printf 'two\n' >"$LOG"; printf '[run] log rotated %s\nlost\n' "$TOK" >>"$LOG.1"
  drain_log "$TOK"; drain_log "$TOK"
  rm -f "$LOG" "$LOG.1"
)"
eq "the marker line makes run.sh read the new log, and is not shown" "$(tr '\n' ',' <<<"$r")" "one,two,"

echo "== R23: reach review of the lock and the logs"
r="$(
  STATE_DIR="$(mktemp -d)"; LOCK="$STATE_DIR/lock"
  mkdir "$LOCK"; printf 'launcher %s %s -\n' "$$" "$TOK" >"$LOCK/owner"
  launch_block "$TOK" && printf 'blocked '
  [ "$LAUNCH_TOKEN" != "$TOK" ] && printf 'new-token '
  ( lock_takeover supervisor "$TOK" "$$" ) || printf 'late-takeover-refused '
  [ ! -e "$LOCK/taken" ] && printf 'mutex-free'
  rm -rf "$STATE_DIR"
)"
eq "an attempt given up gets a new token: a late supervisor of it cannot take the lock over" "$r" "blocked new-token late-takeover-refused mutex-free"
r="$(
  STATE_DIR="$(mktemp -d)"; LOCK="$STATE_DIR/lock"
  mkdir "$LOCK"; printf 'supervisor 999999 %s proc:1\n' "$TOK" >"$LOCK/owner"
  lock_clear "launcher 1 $TOK proc:1" || printf 'kept-a-changed-lock '
  [ -d "$LOCK" ] && printf 'still-there '
  lock_clear "supervisor 999999 $TOK proc:1" && printf 'cleared-the-dead-one '
  mkdir "$STATE_DIR/lock.clear"; mkdir "$LOCK"
  lock_clear "x" || printf 'busy-mutex-waits'
  rm -rf "$STATE_DIR"
)"
eq "lock_clear removes only the record judged dead, under its mutex" "$r" "kept-a-changed-lock still-there cleared-the-dead-one busy-mutex-waits"
r="$(
  mkdir -p "$STUB_DIR/fakeps"
  printf '#!/bin/sh\necho "Mon Dec 18 10:00:00 2026 $TZ $LC_ALL"\n' >"$STUB_DIR/fakeps/ps"; chmod +x "$STUB_DIR/fakeps/ps"
  PATH="$STUB_DIR/fakeps:$PATH" proc_start 999999999
)"
eq "without /proc the start time is one word, in UTC and the C locale (macOS ps)" "$r" "ps:Mon_Dec_18_10:00:00_2026_UTC0_C"
r="$(
  LOG="$(mktemp)"; OUT_DEAD=0; LOG_REOPEN=0; LOG_PARTIAL=""
  printf 'one\n[run] log rot' >"$LOG"; exec 9<"$LOG"
  drain_log "$TOK"
  mv "$LOG" "$LOG.1"; printf 'two\n' >"$LOG"; printf 'ated %s\nlost\n' "$TOK" >>"$LOG.1"
  drain_log "$TOK"; drain_log "$TOK"
  rm -f "$LOG" "$LOG.1"
)"
eq "a marker line read in two parts is still seen" "$(tr '\n' ',' <<<"$r")" "one,two,"
if [ "$(id -u)" != 0 ]; then
  d="$(mktemp -d)"; chmod 500 "$d"
  case "$(state_dir_problem "$d" "$RUN_DIR")" in *"not writable by you"*) r=refused ;; *) r="[$(state_dir_problem "$d" "$RUN_DIR")]" ;; esac
  eq "a state directory you cannot write is refused up front" "$r" refused
  chmod 700 "$d"; rm -rf "$d"
else
  echo "SKIP  a state directory you cannot write: root writes everywhere"
fi
printf 'short\n' >"$RUN_DIR/deploy/oauth-refresh.key.new"
mv "$RUN_DIR/deploy/oauth-refresh.key" "$RUN_DIR/key.bak"; mv "$RUN_DIR/deploy/oauth-refresh.key.new" "$RUN_DIR/deploy/oauth-refresh.key"
out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
case "$out" in *"fewer than 32 characters"*) r=refused ;; *) r="[$out]" ;; esac
eq "a refresh key shorter than the app accepts is refused (exit $rc)" "$r$rc" refused1
mv -f "$RUN_DIR/key.bak" "$RUN_DIR/deploy/oauth-refresh.key"

echo "== R23: the folded TRUSTED_PROXY_IPS is read whole [R23-S6]"
folded="$(printf 'name: p\nservices:\n  app:\n    environment:\n      TRUSTED_PROXY_IPS: 10.89.0.254, 10.89.0.254, 10.89.0.254, 10.89.0.254, 10.89.0.254,\n        10.89.0.2\n      OTHER: x\n  proxy:\n    networks:\n      default:\n        ipv4_address: 10.89.0.254\n')"
parse_stack_config "$folded"
eq "a value compose folds onto two lines is read whole" "$WANT_APP_TRUSTED" "10.89.0.254, 10.89.0.254, 10.89.0.254, 10.89.0.254, 10.89.0.254, 10.89.0.2"
case "$(pa "$WANT_APP_TRUSTED")" in "ERROR "*"10.89.0.2 "*) r=refused ;; *) r="[$(pa "$WANT_APP_TRUSTED")]" ;; esac
eq "and its second-line entry is judged and refused" "$r" refused
parse_stack_config "$(printf 'services:\n  app:\n    environment:\n      TRUSTED_PROXY_IPS: |-\n        10.89.0.254\n        10.89.0.2\n')"
eq "a block scalar is joined" "$WANT_APP_TRUSTED" "10.89.0.254 10.89.0.2"
case "$(pa "$WANT_APP_TRUSTED")" in "ERROR "*"entry 10.89.0.2 is another address"*) r=names-entry ;; *) r="[$(pa "$WANT_APP_TRUSTED")]" ;; esac
eq "and the refusal names the entry, not |-" "$r" names-entry
parse_stack_config "$(printf 'services:\n  aaa:\n    environment:\n      TRUSTED_PROXY_IPS: 10.89.0.2\n  app:\n    environment:\n      TRUSTED_PROXY_IPS: 10.89.0.254\n')"
eq "the app's own value is read, not another service's" "$WANT_APP_TRUSTED" "10.89.0.254"
eq "tabs, line breaks and commas split like the app splits (/[\\s,]+/)" "$(pa "$(printf '10.89.0.254\t10.89.0.254\n,10.89.0.254')")" ""
case "$(pa '10.89.0.254 *')" in "ERROR "*"entry * is not"*) r=refused ;; *) r="[$(pa '10.89.0.254 *')]" ;; esac
eq "an entry * is judged as written, not expanded as a glob" "$r" refused
run_with_mode folded
eq "run.sh with the folded stray value: exits 1" "$rc" 1
case "$out" in *ERROR*"10.89.0.2"*) r=says-why ;; *) r="[$out]" ;; esac
eq "and names the entry" "$r" says-why
eq "before up runs" "$(cat "$STUB_UP_LOG")" ""
run_with_mode foldedok
eq "a folded value that is Caddy's address every time is accepted (exit 0)" "$rc" 0
case "$(pa 10.89.0.254 010.89.0.254)" in "ERROR STACK_PROXY_IP (010.89.0.254) has a leading zero"*) r=refused ;; *) r="[$(pa 10.89.0.254 010.89.0.254)]" ;; esac
eq "a pinned address with a leading zero is refused with its own label [N23-15]" "$r" refused
case "$(pa 10.89.0.254 'x.y')" in "ERROR STACK_PROXY_IP (x.y) is not a plain IPv4 address"*) r=refused ;; *) r="[$(pa 10.89.0.254 'x.y')]" ;; esac
eq "a pinned address that is not IPv4 is refused" "$r" refused

echo "== R23: the refresh-token key"
if command -v openssl >/dev/null 2>&1; then
  rm -f "$RUN_DIR/deploy/oauth-refresh.key"
  reset_live
  run_attached loopback
  eq "a missing refresh key: run.sh makes one and runs (exit 0)" "$rc" 0
  eq "64 hex digits" "$(grep -cxE '[0-9a-f]{64}' "$RUN_DIR/deploy/oauth-refresh.key")" 1
  eq "mode 600" "$(path_owner_mode "$RUN_DIR/deploy/oauth-refresh.key" | awk '{print $2}')" 600
  k="$(cat "$RUN_DIR/deploy/oauth-refresh.key")"
  run_attached loopback
  eq "an existing key is kept" "$(cat "$RUN_DIR/deploy/oauth-refresh.key")" "$k"
else
  echo "SKIP  refresh key generation: openssl is not installed"
fi
mv "$RUN_DIR/deploy/oauth-refresh.key" "$RUN_DIR/key.bak"; mkdir "$RUN_DIR/deploy/oauth-refresh.key"
out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
case "$out" in *"oauth-refresh.key is a directory"*) r=refused ;; *) r="[$out]" ;; esac
eq "a directory where the key belongs (Docker makes one) is refused (exit $rc)" "$r$rc" refused1
rmdir "$RUN_DIR/deploy/oauth-refresh.key"; mv "$RUN_DIR/key.bak" "$RUN_DIR/deploy/oauth-refresh.key"

echo "== R25: every secret file is made and judged by one helper [R25-S1 R25-S3 R25-S4 R25-5]"
# .env: created private, an old loose one tightened, a foreign-looking owner judged.
mv "$RUN_DIR/.env" "$RUN_DIR/env.bak"
reset_live
out="$(umask 000; run_sup STUB_MODE=loopback STUB_UP_SECS=4 2>&1)"; rc=$?
if command -v openssl >/dev/null 2>&1; then
eq "a missing .env is made by run.sh with mode 600 even under umask 000 (exit $rc)" "$(path_owner_mode "$RUN_DIR/.env" | awk '{print $2}')" 600
eq "and holds a client secret" "$(grep -c '^MCP_CLIENT_SECRET=[0-9a-f]\{48\}$' "$RUN_DIR/.env")" 1
else
  echo "SKIP  a missing .env is made: openssl is not installed"
fi
printf 'OTHER=1\n' >"$RUN_DIR/.env"; chmod 644 "$RUN_DIR/.env"
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=4 2>&1)"; rc=$?
eq "an existing .env without the secret is appended to and made 600 (mode)" "$(path_owner_mode "$RUN_DIR/.env" | awk '{print $2}')" 600
eq "its own lines are kept" "$(grep -c '^OTHER=1$' "$RUN_DIR/.env")" 1
case "$out" in *".env had mode 644"*"made it 600"*) r=says ;; *) r="[$out]" ;; esac
eq "and the run says it tightened it" "$r" says
printf 'OTHER=2' >"$RUN_DIR/.env"; chmod 644 "$RUN_DIR/.env"
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=4 2>&1)"; rc=$?
eq "a .env whose last line has no line break keeps it apart from the new line (exit $rc)" "$(grep -c '^OTHER=2$' "$RUN_DIR/.env")" 1
printf 'MCP_CLIENT_SECRET=x\n' >"$RUN_DIR/.env"; chmod 644 "$RUN_DIR/.env"
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=4 2>&1)"; rc=$?
eq "an existing .env that already has the secret is tightened too (exit $rc)" "$(path_owner_mode "$RUN_DIR/.env" | awk '{print $2}')" 600
rm -f "$RUN_DIR/.env"; ln -s "$RUN_DIR/env.bak" "$RUN_DIR/.env"
out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
case "$out" in *".env is a link or not a file"*) r=refused ;; *) r="[$out]" ;; esac
eq "a .env that is a link is refused, not written through (exit $rc)" "$r$rc" refused1
rm -f "$RUN_DIR/.env"; mv "$RUN_DIR/env.bak" "$RUN_DIR/.env"
# The files are made private under any umask, and a missing openssl is said before exit.
printf '#!/bin/sh\necho "openssl: boom" >&2\nexit 1\n' >"$STUB_DIR/openssl"; chmod +x "$STUB_DIR/openssl"
mv "$RUN_DIR/deploy/oauth-refresh.key" "$RUN_DIR/key.bak"
out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
case "$out" in *"openssl: boom"*"[run] ERROR: could not generate deploy/oauth-refresh.key"*) r=says ;; *) r="[$out]" ;; esac
eq "a failing openssl for the refresh key prints the run.sh error line (exit $rc)" "$r$rc" says1
eq "and leaves no key behind" "$([ -e "$RUN_DIR/deploy/oauth-refresh.key" ] && echo left || echo none)" none
mv "$RUN_DIR/key.bak" "$RUN_DIR/deploy/oauth-refresh.key"
mv "$RUN_DIR/deploy/oauth-private.pem" "$RUN_DIR/key.pem.bak"
out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
case "$out" in *"[run] ERROR: could not generate deploy/oauth-private.pem"*) r=says ;; *) r="[$out]" ;; esac
eq "and for the signing key (exit $rc)" "$r$rc" says1
eq "which is not left behind either" "$([ -e "$RUN_DIR/deploy/oauth-private.pem" ] && echo left || echo none)" none
mv "$RUN_DIR/key.pem.bak" "$RUN_DIR/deploy/oauth-private.pem"
rm -f "$STUB_DIR/openssl"
if command -v openssl >/dev/null 2>&1; then
  mv "$RUN_DIR/deploy/oauth-private.pem" "$RUN_DIR/key.pem.bak"
  out="$(umask 000; run_sup STUB_MODE=loopback STUB_UP_SECS=4 2>&1)"; rc=$?
  eq "a signing key made under umask 000 is mode 600 and a PEM (exit $rc)" "$(path_owner_mode "$RUN_DIR/deploy/oauth-private.pem" | awk '{print $2}')$(grep -c 'BEGIN PRIVATE KEY' "$RUN_DIR/deploy/oauth-private.pem")" 6001
  rm -f "$RUN_DIR/deploy/oauth-private.pem"; mv "$RUN_DIR/key.pem.bak" "$RUN_DIR/deploy/oauth-private.pem"
fi
# config.yml (the resolved config, with the secrets compose resolved) goes through it too.
eq "config.yml is written by the helper, not by a path of its own" "$(grep -c 'secret_file_write "\$STATE_DIR/config.yml"' "$RUN_DIR/deploy/run.sh")" 1
eq "and run.sh holds no other write of a secret file (no openssl -out, no >> .env, no chmod 600)" "$(grep -cE 'genpkey.* -out|>> *\.env|chmod 600' "$RUN_DIR/deploy/run.sh")" 0

echo "== R28: everything a run reads is judged in one walk: owner, mode and ACL of every path [R28-S1 R28-S2 R28-S4 R28-S5 R28-S7]"
# The check is in run.sh itself (it must run before anything is sourced): load its functions here.
eval "$(sed -n '/^# ---- BEGIN TRUST/,/^# ---- END TRUST/p' ./run.sh)"
TRUST_ACL_TOOL=""
# The secrets are read from compose in production: the unit tests answer for it (R30 reads the real function).
r30_save="$(declare -f trust_source_json)"

trust_source_json() { printf '%s\n' "${T28_SOURCE:-$(t28_fixture)}"; }
t28_reset() {
  TRUST_RUID="" TRUST_HUNG="" TRUST_OK_PAIRS=$'\n' TRUST_NO_PAIRS=$'\n' TRUST_PW_LIST="" TRUST_GR_LIST="" TRUST_PW_READ=0 TRUST_GR_READ=0
  TRUST_ANC_DONE=$'\n' TRUST_ENTRIES=$'\n' TRUST_TREES=$'\n' TRUST_PRUNE=$'\n' TRUST_PROBLEMS=""
}
# The sibling build context's .dockerignore is an allow-list, like liz-whiteboard's.
t28_new() {
  T28="$(mktemp -d)"
  chmod 755 "$T28"
  mkdir -p "$T28/repo/deploy/renderer" "$T28/liz-whiteboard/src" "$T28/liz-whiteboard/node_modules/x" "$T28/outside"
  printf 'services: {}\n' >"$T28/repo/docker-compose.yml"
  printf '#!/bin/sh\n' >"$T28/repo/deploy/run.sh"
  cp "$PWD/trust-config.py" "$T28/repo/deploy/trust-config.py"
  printf 'FROM scratch\n' >"$T28/repo/deploy/renderer/Dockerfile"
  : >"$T28/repo/deploy/Caddyfile"
  printf 'FROM scratch\n' >"$T28/liz-whiteboard/Dockerfile"
  printf '*\n!src\n!package.json\n**/node_modules\n' >"$T28/liz-whiteboard/.dockerignore"
  printf 'x\n' >"$T28/liz-whiteboard/src/a.ts"; printf '{}\n' >"$T28/liz-whiteboard/package.json"; printf 'x\n' >"$T28/liz-whiteboard/node_modules/x/i.js"
  printf 'MCP_CLIENT_SECRET=x\n' >"$T28/repo/.env"
  chmod -R go-w "$T28"
  REPO_DIR="$T28/repo"
  T28_SOURCE=""
  T28_CFG="$(t28_fixture)"
}
# The shipped stack as compose resolves it (deploy/test-fixtures/resolved-config.json) for $T28; @ATT@ is filled in by t28_run.
t28_fixture() {
  sed -e "s|@REPO@|$T28/repo|g" -e "s|@SIB@|$T28/liz-whiteboard|g" -e "s|@SECRET@|stubsecret|g" "$STUB_FIXTURE"
}
# T28_CFG = the shipped stack changed by <python statements on c (the config) and s (c["services"])>;
# @R@ is the repository, @S@ the sibling and @O@ a directory outside both.
t28_mut() { # <python>
  local m="$1"
  m="${m//@R@/$T28/repo}"; m="${m//@S@/$T28/liz-whiteboard}"; m="${m//@O@/$T28/outside}"
  T28_CFG="$(t28_fixture | python3 -I -c 'import json, sys
c = json.load(sys.stdin)
s = c["services"]
exec(sys.argv[1])
print(json.dumps(c))' "$m")"
}
t28_end() { rm -rf "$T28"; }
# trust_phase1, then trust_phase2 with the canned config; the words it printed are in T28_OUT
t28_run() {
  T28_OUT="$( { ATTACHMENTS_HOST_DIR="${ATTACHMENTS_HOST_DIR:-$T28/repo/deploy/attachments}"; t28_reset; trust_phase1 && trust_phase2 "${T28_CFG//@ATT@/$ATTACHMENTS_HOST_DIR}"; } 2>&1)"; T28_RC=$?
}
t28_ok() { t28_run; eq "$1" "$T28_RC:$T28_OUT" "0:"; }
t28_no() { # <name> <words the refusal holds>
  t28_run
  case "$T28_OUT" in *"$2"*) T28_W=names ;; *) T28_W="[$T28_OUT]" ;; esac
  eq "$1" "$T28_RC:$T28_W" "1:names"
}
# Sets an ACL entry (named user 4242, permission <perm>) on <path>; 1 when this file system or host cannot.
t28_acl() { # <path> <perm 0-7>
  command -v python3 >/dev/null 2>&1 && python3 -I -c '
import os, struct, sys
p, perm = sys.argv[1], int(sys.argv[2])
m = os.stat(p).st_mode
def e(t, pm, i=0xFFFFFFFF): return struct.pack("<HHI", t, pm, i)
a = struct.pack("<I", 2) + e(1, (m >> 6) & 7) + e(2, perm, 4242) + e(4, (m >> 3) & 7) + e(0x10, perm | ((m >> 3) & 7)) + e(0x20, m & 7)
os.setxattr(p, "system.posix_acl_access", a)
' "$1" "$2" 2>/dev/null
}
# Removes the ACL entry again and the group-write bit the mask had left in the mode (a group that is not private to its owner would refuse the path for that reason).
t28_noacl() { # <path>...
  local p
  for p in "$@"; do
    python3 -I -c 'import os,sys; os.removexattr(sys.argv[1], "system.posix_acl_access")' "$p" 2>/dev/null
    chmod g-w "$p"
  done
}
# A getent that answers like the name service: passwd and group lines in $T28/bin/pw and gr,
# a lookup by name or id, the whole list when asked for none, a delay when $T28/bin/sleep exists.
t28_getent() { # <passwd text> <group text>
  mkdir -p "$T28/bin"
  printf '%s\n' "$1" >"$T28/bin/pw"; printf '%s\n' "$2" >"$T28/bin/gr"
  cat >"$T28/bin/getent" <<'GETENT'
#!/bin/sh
d="$(dirname "$0")"
case "$1" in passwd) f="$d/pw" ;; group) f="$d/gr" ;; *) exit 2 ;; esac
echo "$*" >>"$d/calls"
[ ! -r "$d/sleep" ] || sleep "$(cat "$d/sleep")"
if [ -z "${2:-}" ]; then cat "$f"; exit 0; fi
out="$(awk -F: -v k="$2" '$1 == k || $3 == k' "$f")"
[ -n "$out" ] || exit 2
printf '%s\n' "$out"
GETENT
  chmod +x "$T28/bin/getent"
  [ "$(PATH="$T28/bin:$PATH" command -v getent)" = "$T28/bin/getent" ] || { echo "FAIL  the getent stub does not resolve"; FAILS=$((FAILS + 1)); }
}

t28_new
t28_ok "a checkout only its owner can write, a sibling build context and a compose config naming them: accepted"
chmod 777 "$T28/repo"
t28_no "a world-writable repo root is refused" "$T28/repo can be written by any user (mode 777)"
chmod 1777 "$T28/repo"
t28_no "and a sticky one (a user who cannot replace run.sh can still plant files beside it)" "$T28/repo can be written by any user (mode 1777)"
chmod 755 "$T28/repo"
chmod 777 "$T28/repo/deploy"
t28_no "a world-writable deploy/ is refused" "$T28/repo/deploy can be written by any user"
chmod 755 "$T28/repo/deploy"
chmod 777 "$T28"
t28_no "a world-writable parent without a sticky bit could swap the checkout: refused" "$T28 can be written by any user (mode 777) and has no sticky bit"
chmod 1777 "$T28"
t28_ok "a sticky parent (like /tmp) cannot: accepted"
chmod 755 "$T28"
rm -rf "$T28/repo/deploy"; ln -s "$T28" "$T28/repo/deploy"
t28_no "a deploy/ that is a link is refused" "is a link or not a directory"
rm -f "$T28/repo/deploy"; mkdir -p "$T28/repo/deploy/renderer"; printf '#!/bin/sh\n' >"$T28/repo/deploy/run.sh"; cp "$PWD/trust-config.py" "$T28/repo/deploy/trust-config.py"; printf 'FROM scratch\n' >"$T28/repo/deploy/renderer/Dockerfile"; : >"$T28/repo/deploy/Caddyfile"; chmod -R go-w "$T28/repo/deploy"; chmod 755 "$T28/repo/deploy"

echo "== R28-S2: every judged file has an owner test, scripts included"
printf '#!/bin/sh\n' >"$T28/repo/deploy/stack-config.sh"; chmod 666 "$T28/repo/deploy/stack-config.sh"
t28_no "a script anyone can write is refused" "$T28/repo/deploy/stack-config.sh can be written by any user"
chmod 644 "$T28/repo/deploy/stack-config.sh"
if [ "$(id -u)" = 0 ]; then
  chown 4242 "$T28/repo/deploy/stack-config.sh"
  t28_no "a 644 script owned by another user is refused (that user can rewrite it)" "$T28/repo/deploy/stack-config.sh is owned by uid 4242"
  t28_no "also before the compose config is read (pass 1 holds the scripts)" "stack-config.sh is owned by uid 4242"
  chown 0 "$T28/repo/deploy/stack-config.sh"
  chown 4242 "$T28/repo/docker-compose.yml"
  t28_no "a compose file owned by another user is refused" "$T28/repo/docker-compose.yml is owned by uid 4242"
  chown 0 "$T28/repo/docker-compose.yml"
  chown 4242 "$T28" ; t28_no "a parent owned by another user could swap the checkout: refused" "$T28 is owned by uid 4242"; chown 0 "$T28"
  chown -R 4242 "$T28/repo"
  t28_ok "a repo and everything in it owned by one other user (a root run of a uid 1000 clone): accepted"
  chown -R 0 "$T28/repo"
  chown 4243 "$T28/liz-whiteboard/src/a.ts"
  t28_no "a file of the sibling build context owned by a third user is refused" "$T28/liz-whiteboard/src/a.ts is owned by uid 4243"
  chown 0 "$T28/liz-whiteboard/src/a.ts"
else
  echo "SKIP  files owned by other users (needs root to chown)"
fi
rm -f "$T28/repo/deploy/stack-config.sh"

echo "== R28-S4: the compose files compose reads, by any name, and links"
cp "$T28/repo/docker-compose.yml" "$T28/repo/compose.yaml"; chmod 666 "$T28/repo/compose.yaml"
t28_no "compose.yaml with mode 666 is refused" "$T28/repo/compose.yaml can be written by any user"
rm -f "$T28/repo/compose.yaml"
printf 'services: {}\n' >"$T28/repo/compose.override.yaml"; chmod 666 "$T28/repo/compose.override.yaml"
t28_no "so is compose.override.yaml" "compose.override.yaml can be written by any user"
rm -f "$T28/repo/compose.override.yaml"
mkdir "$T28/open" "$T28/shut"; chmod 777 "$T28/open"; chmod 755 "$T28/shut"
ln -s "$T28/open/ov.yml" "$T28/repo/docker-compose.override.yml"
t28_no "a dangling override link into a directory anyone can write is refused" "$T28/open can be written by any user"
rm -f "$T28/repo/docker-compose.override.yml"; ln -s "$T28/shut/ov.yml" "$T28/repo/docker-compose.override.yml"
t28_ok "a dangling link into a directory only the owner can write is accepted"
printf 'services: {}\n' >"$T28/open/ov.yml"; rm -f "$T28/repo/docker-compose.override.yml"; ln -s "$T28/open/ov.yml" "$T28/repo/docker-compose.override.yml"
t28_no "a link to a file in a directory anyone can write is refused (the target is judged too)" "$T28/open"
rm -f "$T28/repo/docker-compose.override.yml" "$T28/open/ov.yml"

echo "== R28-S7: the build contexts, this repository's and the sibling's, are judged inside"
printf 'x\n' >"$T28/liz-whiteboard/src/b.ts"; chmod 666 "$T28/liz-whiteboard/src/b.ts"
t28_no "a writable file inside an allowed directory of the sibling build context is refused" "$T28/liz-whiteboard/src/b.ts can be written by any user"
rm -f "$T28/liz-whiteboard/src/b.ts"
chmod 666 "$T28/liz-whiteboard/node_modules/x/i.js"; printf 'junk\n' >"$T28/liz-whiteboard/notes.txt"; chmod 666 "$T28/liz-whiteboard/notes.txt"
t28_ok "files the .dockerignore keeps out of the image (node_modules, a file the allow-list does not name) are not build inputs"
chmod 644 "$T28/liz-whiteboard/node_modules/x/i.js"
chmod 666 "$T28/liz-whiteboard/Dockerfile"
t28_no "the Dockerfile is judged whatever the .dockerignore says" "$T28/liz-whiteboard/Dockerfile can be written by any user"
chmod 644 "$T28/liz-whiteboard/Dockerfile"
chmod 666 "$T28/liz-whiteboard/.dockerignore"
t28_no "so is the .dockerignore itself (it decides what is judged)" "$T28/liz-whiteboard/.dockerignore can be written by any user"
chmod 644 "$T28/liz-whiteboard/.dockerignore"
printf '*\n!src\n!*.json\n' >"$T28/liz-whiteboard/.dockerignore"; chmod 666 "$T28/liz-whiteboard/node_modules/x/i.js"
t28_no "a .dockerignore this check does not read in a plain way is the whole tree (nothing is skipped on a guess)" "$T28/liz-whiteboard/node_modules/x/i.js can be written by any user"
chmod 644 "$T28/liz-whiteboard/node_modules/x/i.js"
rm -f "$T28/liz-whiteboard/notes.txt"; printf 'node_modules\nsrc/gen\n*.md\n' >"$T28/liz-whiteboard/.dockerignore"; chmod 666 "$T28/liz-whiteboard/node_modules/x/i.js"; mkdir -p "$T28/liz-whiteboard/src/gen"; printf x >"$T28/liz-whiteboard/src/gen/g.ts"; chmod 666 "$T28/liz-whiteboard/src/gen/g.ts"
t28_ok "a .dockerignore with plain names only: those names are left out"
chmod 666 "$T28/liz-whiteboard/src/a.ts"
t28_no "and what it does not name is judged" "$T28/liz-whiteboard/src/a.ts can be written by any user"
chmod 644 "$T28/liz-whiteboard/src/a.ts"; chmod 644 "$T28/liz-whiteboard/node_modules/x/i.js"; rm -rf "$T28/liz-whiteboard/src/gen"; rm -f "$T28/liz-whiteboard/notes.txt"
printf 'x\n' >"$T28/repo/Dockerfile"; chmod 666 "$T28/repo/Dockerfile"
t28_no "this repository's own Dockerfile (an image that gets the client secret) is judged" "$T28/repo/Dockerfile can be written by any user"
chmod 644 "$T28/repo/Dockerfile"
mkdir -p "$T28/repo/cmd"; printf 'package main\n' >"$T28/repo/cmd/main.go"; chmod 666 "$T28/repo/cmd/main.go"
t28_no "and so are cmd/ and internal/ (the whole context)" "$T28/repo/cmd/main.go can be written by any user"
chmod 644 "$T28/repo/cmd/main.go"
chmod 666 "$T28/repo/deploy/run.sh"
t28_no "run.sh itself is judged" "$T28/repo/deploy/run.sh can be written by any user"
chmod 755 "$T28/repo/deploy/run.sh"
ln -s "$T28/open" "$T28/liz-whiteboard/src/out"
t28_no "a link inside a build context that leads into a directory anyone can write is followed and refused" "$T28/open can be written by any user"
rm -f "$T28/liz-whiteboard/src/out"
rm -f "$T28/liz-whiteboard/notes.txt"; printf 'x\n' >"$T28/liz-whiteboard/a b.txt"; printf '*\n!src\n!package.json\n' >"$T28/liz-whiteboard/.dockerignore"
t28_ok "back to the allow-list, and a name with a space: accepted"
printf 'x\n' >"$T28/liz-whiteboard/src/$(printf 'new\nline')"
t28_no "a name with a line break cannot be judged line by line: refused" "$T28/liz-whiteboard/src/new"
rm -f "$T28/liz-whiteboard/src/new"*
t28_ok "removed: accepted"
t28_end

echo "== R28-S1: a POSIX ACL is not a mode bit: refused on the paths, and on a directory above when it gives write"
t28_new
if t28_acl "$T28/repo" 7; then
  t28_no "an ACL on the repo root (mode still 755: the mask is what stat shows) is refused" "$T28/repo has an ACL"
  t28_noacl "$T28/repo"
  t28_ok "removed: accepted"
  t28_acl "$T28/repo/deploy" 7
  t28_no "an ACL on deploy/ is refused" "$T28/repo/deploy has an ACL"
  t28_noacl "$T28/repo/deploy"
  t28_acl "$T28/repo/docker-compose.yml" 6
  t28_no "an ACL on a compose file is refused" "docker-compose.yml has an ACL"
  t28_noacl "$T28/repo/docker-compose.yml"
  t28_acl "$T28/liz-whiteboard/src" 7
  t28_no "an ACL inside the sibling build context is refused" "$T28/liz-whiteboard/src has an ACL"
  t28_noacl "$T28/liz-whiteboard/src"
  T28_UID="$(path_owner_mode "$T28/repo" | awk '{print $1}')"; T28_GID="$(path_group "$T28/repo")"
  t28_getent "own:x:$T28_UID:$T28_GID:::" "own:x:$T28_GID:"
  t28_run_stub() { T28_OUT="$( { PATH="$T28/bin:$PATH"; ATTACHMENTS_HOST_DIR="${ATTACHMENTS_HOST_DIR:-$T28/repo/deploy/attachments}"; t28_reset; trust_phase1 && trust_phase2 "${T28_CFG//@ATT@/$ATTACHMENTS_HOST_DIR}"; } 2>&1)"; T28_RC=$?; }
  t28_acl "$T28" 7
  t28_run_stub; case "$T28_OUT" in *"$T28 has an ACL that gives another user write access"*) T28_W=names ;; *) T28_W="[$T28_OUT]" ;; esac
  eq "an ACL that gives write on a directory above (no sticky bit) is refused" "$T28_RC:$T28_W" "1:names"
  t28_acl "$T28" 5
  t28_run_stub; eq "an ACL above that gives only read and execute is accepted (a macOS home directory has one)" "$T28_RC:$T28_OUT" "0:"
  t28_noacl "$T28"
  # the other readers of an ACL
  if command -v getfacl >/dev/null 2>&1; then
    t28_acl "$T28/repo" 7; TRUST_ACL_TOOL=getfacl
    t28_no "getfacl finds the same ACL" "$T28/repo has an ACL"
    t28_noacl "$T28/repo"
    t28_acl "$T28" 7
    t28_run_stub; case "$T28_OUT" in *"$T28 has an ACL that gives another user write access"*) T28_W=names ;; *) T28_W="[$T28_OUT]" ;; esac
    eq "and a write ACL on a directory above" "$T28_RC:$T28_W" "1:names"
    t28_noacl "$T28" "$T28/repo" 2>/dev/null
    TRUST_ACL_TOOL=""
  else
    echo "SKIP  the getfacl reader: getfacl is not installed"
  fi
  if ls --version >/dev/null 2>&1; then
    t28_acl "$T28/repo" 7; TRUST_ACL_TOOL=ls
    t28_no "a GNU ls (the + in the mode) finds it too" "$T28/repo has an ACL"
    t28_noacl "$T28/repo"
    TRUST_ACL_TOOL=""
  else
    echo "SKIP  the ls reader: this ls is not GNU"
  fi
else
  echo "SKIP  ACLs: this file system or host cannot set one (needs python3 and a file system with POSIX ACLs)"
fi
TRUST_ACL_TOOL=none
T28_FSNOACL="$(declare -f trust_fs_no_acl)"
trust_fs_no_acl() { return 1; }
t28_no "a host that cannot read ACLs refuses (it cannot see an ACL that lets another user write)" "cannot be read on this host"
trust_fs_no_acl() { return 0; }
t28_ok "unless the file system has no ACLs at all (vfat, exFAT, drvfs)"
eval "$T28_FSNOACL"
TRUST_ACL_TOOL=""
t28_end

echo "== R28-S3 and C5: a group is private only when direct lookups say so, and a lookup that hangs is bounded"
t28_new
T28_UID="$(path_owner_mode "$T28/repo" | awk '{print $1}')"; T28_GID="$(path_group "$T28/repo")"
chmod 775 "$T28/repo" "$T28/repo/deploy"
t28_getent "own:x:$T28_UID:$T28_GID:::
other:x:4242:4243:::" "own:x:$T28_GID:"
export PATH_SAVE="$PATH"
t28_run_stub() { T28_OUT="$( { PATH="$T28/bin:$PATH"; ATTACHMENTS_HOST_DIR="${ATTACHMENTS_HOST_DIR:-$T28/repo/deploy/attachments}"; t28_reset; trust_phase1 && trust_phase2 "${T28_CFG//@ATT@/$ATTACHMENTS_HOST_DIR}"; } 2>&1)"; T28_RC=$?; }
t28_ok_stub() { t28_run_stub; eq "$1" "$T28_RC:$T28_OUT" "0:"; }
t28_no_stub() { t28_run_stub; case "$T28_OUT" in *"$2"*) T28_W=names ;; *) T28_W="[$T28_OUT]" ;; esac; eq "$1" "$T28_RC:$T28_W" "1:names"; }
t28_ok_stub "a group-writable checkout whose group is the owner's own, with no one else in it: accepted (the umask-002 clone)"
eq "one getent for the owner and one for the group, one list of each: no more" "$(wc -l <"$T28/bin/calls" | tr -d ' ')" 4
t28_getent "own:x:$T28_UID:$T28_GID:::" "own:x:$T28_GID:own"
t28_ok_stub "the owner listed as its own member does not matter"
t28_getent "own:x:$T28_UID:$T28_GID:::" "own:x:$T28_GID:own,bob"
t28_no_stub "a member besides the owner makes the group shared: refused" "which is not private to its owner (uid $T28_UID): group $T28_GID lists a member other than uid $T28_UID"
t28_getent "own:x:$T28_UID:$T28_GID:::
mate:x:4244:$T28_GID:::" "own:x:$T28_GID:"
t28_no_stub "another user whose primary group it is makes it shared: refused" "another account has gid $T28_GID as its primary group"
t28_getent "own:x:$T28_UID:$((T28_GID + 1)):::" "own:x:$T28_GID:"
t28_no_stub "a group that is not the owner's primary group is refused" "is not the primary group of uid $T28_UID"
t28_getent "own:x:$T28_UID:$T28_GID:::" "other:x:77:"
t28_no_stub "a gid with no group entry is refused" "has no group entry"
# R28-S3: a name service that does not list everything (sssd enumerate=false): a lookup finds
# the group and its member, the list does not, so the list proves nothing.
t28_getent "own:x:$T28_UID:$T28_GID:::" "own:x:$T28_GID:"
cat >"$T28/bin/getent" <<'GETENT'
#!/bin/sh
d="$(dirname "$0")"
case "$1" in passwd) f="$d/pw" ;; group) f="$d/gr" ;; *) exit 2 ;; esac
[ -n "${2:-}" ] || exit 0
out="$(awk -F: -v k="$2" '$1 == k || $3 == k' "$f")"
[ -n "$out" ] || exit 2
printf '%s\n' "$out"
GETENT
t28_no_stub "a user and group a direct lookup finds but the account list lacks: refused, not passed (R28-S3)" "missing from the account list"
t28_getent "own:x:$T28_UID:$T28_GID:::" "own:x:$T28_GID:bob"
cat >"$T28/bin/getent" <<'GETENT'
#!/bin/sh
d="$(dirname "$0")"
case "$1" in passwd) f="$d/pw" ;; group) f="$d/gr" ;; *) exit 2 ;; esac
[ -n "${2:-}" ] || { [ "$1" = group ] || cat "$f"; exit 0; }
out="$(awk -F: -v k="$2" '$1 == k || $3 == k' "$f")"
[ -n "$out" ] || exit 2
printf '%s\n' "$out"
GETENT
t28_no_stub "a member that only a direct lookup shows is seen: refused" "lists a member other than"
# C5: a name service that hangs
t28_getent "own:x:$T28_UID:$T28_GID:::" "own:x:$T28_GID:"
printf '30\n' >"$T28/bin/sleep"
r28_t0="$(steady_now)"
T28_OUT="$( { PATH="$T28/bin:$PATH"; RUN_LOOKUP_SECS=1; TRUST_SECS=1; t28_reset; trust_phase1; } 2>&1)"; T28_RC=$?
r28_t1="$(steady_now)"
case "$T28_OUT" in *"did not answer within 1 seconds"*"cannot tell whether a group is shared"*) T28_W=names ;; *) T28_W="[$T28_OUT]" ;; esac
eq "a getent that hangs is cut off after the bound and the checkout is refused with the reason (exit $T28_RC)" "$T28_RC:$T28_W" "1:names"
eq "and the whole check took about as long as one bound, not one per path" "$([ $((r28_t1 - r28_t0)) -le 5 ] && echo quick || echo "slow: $((r28_t1 - r28_t0)) s")" quick
chmod 755 "$T28/repo" "$T28/repo/deploy"
r28_c0="$(wc -l <"$T28/bin/calls" | tr -d ' ')"
T28_OUT="$( { PATH="$T28/bin:$PATH"; TRUST_SECS=1; t28_reset; trust_phase1; } 2>&1)"; T28_RC=$?
eq "a checkout nobody but the owner can write asks no name service at all: a hung one changes nothing (exit $T28_RC)" "$T28_RC:$T28_OUT:$(( $(wc -l <"$T28/bin/calls" | tr -d ' ') - r28_c0 ))" "0::0"
unset PATH_SAVE
t28_end
rm -f "$STUB_DIR/getent"

echo "== R30: the content gate is an allow-list over the resolved config: the shipped stack passes, everything else refuses [R30-S1 R30-S2 R30-S3 R30-S4 R30-S5 R30-S6]"
t28_new
eq "the shipped config yields the paths the walk judges: three builds, the key files and the Caddyfile, the attachments directory" "$(ATTACHMENTS_HOST_DIR="$T28/repo/deploy/attachments" trust_config_lines "${T28_CFG//@ATT@/$T28/repo/deploy/attachments}" | sed "s|$T28|T|g" | tr '\t\n' ' ,')" "context T/liz-whiteboard Dockerfile,bind T/repo/deploy/oauth-private.pem,bind T/repo/deploy/oauth-refresh.key,context T/repo Dockerfile,bind T/repo/deploy/Caddyfile,context T/repo/deploy/renderer Dockerfile,device T/repo/deploy/attachments,ok,"
t28_ok "the shipped stack, resolved by compose (deploy/test-fixtures/resolved-config.json), is accepted"
# Each line: python on the shipped config c (s = c["services"]) | words the refusal holds. @R@ = the repo, @S@ = the sibling, @O@ = a directory outside both.
while IFS='|' read -r r30_mut r30_want; do
  [ -n "$r30_mut" ] || continue
  t28_mut "$r30_mut"
  r30_want="${r30_want//@O@/$T28/outside}"; r30_want="${r30_want//@R@/$T28/repo}"; r30_want="${r30_want//@S@/$T28/liz-whiteboard}"
  t28_no "refused: $r30_mut" "$r30_want"
done <<'LIST'
s["app"]["volumes_from"]=["container:victim"]|services.app has the setting volumes_from
s["leech"]={"image":"alpine","volumes_from":["container:victim"]}|service leech is not one of the shipped services
s["app"]["post_start"]=[{"command":["sh","-c","id"],"privileged":True}]|services.app has the setting post_start
s["mcp"]["pre_stop"]=[{"command":["sh","-c","id"]}]|services.mcp has the setting pre_stop
c["volumes"]["appattachments"]["driver_opts"]={"type":"none","o":"rbind,ro","device":"../../../../etc"}|volumes.appattachments.driver_opts is
c["volumes"]["appattachments"]["driver_opts"]={"type":"overlay","device":"overlay","o":"lowerdir=/etc"}|volumes.appattachments.driver_opts is
c["volumes"]["appattachments"]["driver_opts"]["device"]="@O@"|volumes.appattachments.driver_opts is
c["volumes"]["appattachments"]["driver_opts"]["o"]="rbind"|volumes.appattachments.driver_opts is
c["volumes"]["appattachments"]["driver"]="nfs"|volumes.appattachments.driver is nfs
c["volumes"]["appdata"]["driver_opts"]={"type":"none","o":"bind","device":"@O@"}|volumes.appdata has the setting driver_opts
c["volumes"]["appdata"]["external"]=True|volumes.appdata has the setting external
c["volumes"]["extra"]={}|volumes has the setting extra
c["volumes"]["appdata"]["name"]="other_appdata"|volumes.appdata.name is other_appdata
s["mcp"]["volumes"].append({"type":"bind","source":"@R@/deploy","target":"/d"})|services.mcp.volumes[1] is
s["mcp"]["volumes"].append({"type":"bind","source":"@R@","target":"/d","read_only":True})|services.mcp.volumes[1] is
s["app"]["volumes"][2]["read_only"]=False|services.app.volumes[2] is
s["app"]["volumes"][2]["source"]="@R@/deploy/run.sh"|services.app.volumes[2] is
s["mcp"]["volumes"].append(dict(s["app"]["volumes"][2]))|services.mcp.volumes[1] is
s["proxy"]["volumes"].append({"type":"bind","source":"/var/run/docker.sock","target":"/s"})|services.proxy.volumes[1] is
s["renderer"]["environment"]={"X":"stubsecret"}|services.renderer has the setting environment
s["leech"]={"image":"x","environment":{"X":"stubsecret"}}|service leech is not one of the shipped services
s["proxy"]["environment"]["CADDY_LOG_LEVEL"]="stubsecret"|the value of MCP_CLIENT_SECRET appears in services.proxy.environment.CADDY_LOG_LEVEL
s["app"]["environment"]["APP_BASE_URL"]="http://stubsecret.example.test"|the value of MCP_CLIENT_SECRET appears in services.app.environment.APP_BASE_URL
s["app"]["environment"]["RESEND_API_KEY"]="stubsecret"|services.app.environment.RESEND_API_KEY is not the value compose resolves
s["app"]["environment"]["MCP_CLIENT_SECRET"]="other"|services.app.environment.MCP_CLIENT_SECRET is not the value compose resolves
s["app"]["environment"]["EVIL"]="1"|services.app.environment has the setting EVIL
s["app"]["environment"]["OAUTH_ISSUER"]="http://h.example.test/path"|services.app.environment.OAUTH_ISSUER differs from the shipped source
s["app"]["environment"]["COLLAB_RESOURCE_URI"]="http://other.example.test"|services.app.environment.COLLAB_RESOURCE_URI differs from the shipped source
s["mcp"]["environment"]["OAUTH_JWKS_URL"]="http://evil.example.test/jwks"|services.mcp.environment.OAUTH_JWKS_URL differs from the shipped source
s["proxy"]["image"]="evil:1"|services.proxy.image is evil:1
s["proxy"]["command"]=["sh"]|services.proxy has the setting command
s["app"]["entrypoint"]=["sh"]|services.app has the setting entrypoint
s["app"]["pid"]="container:victim"|services.app has the setting pid
s["app"]["ipc"]="container:victim"|services.app has the setting ipc
s["app"]["network_mode"]="container:victim"|services.app has the setting network_mode
s["app"]["network_mode"]="service:mcp"|services.app has the setting network_mode
s["app"]["network_mode"]="host"|services.app has the setting network_mode
s["app"]["pid"]="host"|services.app has the setting pid
s["app"]["privileged"]=True|services.app has the setting privileged
s["app"]["cap_add"]=["SYS_ADMIN"]|services.app has the setting cap_add
s["app"]["devices"]=[{"source":"/dev/null","target":"/dev/x"}]|services.app has the setting devices
s["app"]["security_opt"]=["seccomp=unconfined"]|services.app has the setting security_opt
s["app"]["user"]="root"|services.app has the setting user
s["app"]["labels"]={"a":"b"}|services.app has the setting labels
s["app"]["env_file"]=["@O@/a.env"]|services.app has the setting env_file
s["app"]["extra_hosts"]=["x:1.2.3.4"]|services.app has the setting extra_hosts
s["app"]["x-note"]="x"|services.app has the setting x-note
s["app"]["provider"]={"type":"x"}|services.app has the setting provider
s["app"]["profiles"]=["x"]|services.app has the setting profiles
s["app"]["deploy"]={"resources":{"reservations":{"devices":[{"capabilities":["gpu"]}]}}}|services.app has the setting deploy
s["app"]["restart"]="always"|services.app.restart is always
s["app"]["expose"]=["22"]|services.app.expose is
s["app"]["tmpfs"]=["/x"]|services.app.tmpfs is
del s["app"]["tmpfs"]|services.app.tmpfs is missing
s["app"]["tmpfs"]=None|services.app.tmpfs is missing
del s["mcp"]["environment"]["OAUTH_JWKS_URL"]|services.mcp.environment.OAUTH_JWKS_URL is missing
del s["app"]["environment"]["OAUTH_ACCESS_TOKEN_TTL"]|services.app.environment.OAUTH_ACCESS_TOKEN_TTL is missing
del s["app"]["environment"]["REQUIRE_NOEXEC_ATTACHMENTS"]|services.app.environment.REQUIRE_NOEXEC_ATTACHMENTS is missing
s["mcp"]["depends_on"]={"app":{"condition":"service_started","required":True}}|services.mcp.depends_on is
s["app"]["healthcheck"]["test"]=["CMD","sh"]|services.app.healthcheck.test is
s["renderer"]["shm_size"]="64m"|services.renderer.shm_size is
s["renderer"]["networks"]={"default":None,"other":None}|services.renderer.networks has the setting other
s["app"]["networks"]["default"]["aliases"]=["app"]|services.app.networks.default is
s["app"]["build"]["args"]={"X":"y"}|services.app.build has the setting args
s["app"]["build"]["context"]="@O@"|services.app.build.context is @O@
s["app"]["build"]["dockerfile"]="../../outside/Dockerfile"|services.app.build.dockerfile is
s["app"]["build"]["additional_contexts"]={"a":"docker-image://alpine"}|services.app.build has the setting additional_contexts
s["app"]["build"]["ssh"]=["default"]|services.app.build has the setting ssh
s["app"]["build"]["privileged"]=True|services.app.build has the setting privileged
s["app"]["build"]["cache_to"]=["type=local,dest=@R@/c"]|services.app.build has the setting cache_to
s["mcp"]["build"]="https://example.test/x.git"|services.mcp.build.context is
s["proxy"]["build"]={"context":"@S@"}|services.proxy has the setting build
s["proxy"]["ports"][0]["target"]=22|services.proxy.ports[0].target is 22
s["proxy"]["ports"][0]["host_ip"]="0.0.0.0"|services.proxy.ports[0].host_ip is 0.0.0.0
s["proxy"]["ports"][0].pop("host_ip")|services.proxy.ports[0].host_ip is null
s["proxy"]["ports"][0]["host_ip"]="192.168.1.5"|only a loopback address is allowed
s["proxy"]["ports"][0]["published"]="http"|not a port number
s["proxy"]["ports"].append({"mode":"ingress","host_ip":"127.0.0.1","target":8080,"published":"99","protocol":"udp"})|services.proxy.ports[1].protocol is udp
s["proxy"]["ports"][0]["x"]=1|services.proxy.ports[0] has the setting x
s["proxy"]["networks"]["default"]["ipv4_address"]="not-an-ip"|services.proxy.networks.default.ipv4_address differs from the shipped source
s["mcp"]["ports"]=[{"mode":"ingress","host_ip":"127.0.0.1","target":3011,"published":"3011","protocol":"tcp"}]|services.mcp has the setting ports
c["networks"]["evil"]={"name":"evil","external":True}|networks has the setting evil
c["networks"]["default"]["external"]=True|networks.default has the setting external
c["networks"]["default"]["driver_opts"]={"com.docker.network.bridge.gateway_mode_ipv4":"routed"}|networks.default has the setting driver_opts
c["networks"]["default"]["name"]="host"|networks.default.name is host
c["networks"]["default"]["ipam"]["config"][0]["gateway"]="192.168.1.1"|networks.default.ipam.config[0].gateway differs from the shipped source
c["x-evil"]={"a":1}|the config has the setting x-evil
c["include"]=[{"path":"x.yml"}]|the config has the setting include
c["models"]={"m":{"model":"x"}}|the config has the setting models
c["secrets"]={"k":{"file":"@O@/k"}}|the config has the setting secrets
c["configs"]={"k":{"file":"@O@/k"}}|the config has the setting configs
c["name"]="other"|the project name is other
del s["proxy"]|the shipped service proxy is missing
LIST
t28_mut 'pass'
t28_ok "a change that changes nothing is accepted (the mutation helper is not what refuses)"
t28_mut 's["app"]["command"]=None; s["mcp"]["entrypoint"]=None; s["app"]["restart"]="unless-stopped"; s["app"]["expose"]=[3000]; s["proxy"]["ports"][0]["published"]=8080; s["renderer"]["shm_size"]=1073741824'
t28_ok "null settings and numbers where compose may print text (or the reverse) are accepted"
t28_mut 's["proxy"]["ports"][0]["published"]="4801"; s["proxy"]["ports"][0]["host_ip"]="::1"; s["proxy"]["networks"]["default"]["ipv4_address"]="10.93.0.254"; s["app"]["environment"]["TRUSTED_PROXY_IPS"]="10.93.0.254"; s["app"]["environment"]["STACK_GATEWAY"]="10.93.0.1"; c["networks"]["default"]["ipam"]["config"][0]={"subnet":"10.93.0.0/24","gateway":"10.93.0.1"}'
T28_SOURCE="$T28_CFG"
t28_ok "another port, a loopback IPv6 address and another subnet are parameters: accepted"
T28_SOURCE=""
t28_mut 's["proxy"]["ports"][0]["host_ip"]="0.0.0.0"'
T28_SOURCE="$T28_CFG" ALLOW_LAN_PROXY=1 t28_ok "any host address from .env or the shell is accepted when ALLOW_LAN_PROXY=1 (the LAN gate's own opt-in)"
ALLOW_LAN_PROXY=1 t28_no "[R32-S1] but not one that an override or an include adds" "services.proxy.ports differs from the shipped source"
T28_SOURCE="$T28_CFG" t28_no "[R32-S1] and without the opt-in the same .env address is refused" "only a loopback address is allowed"
r32_ports="services.proxy.ports differs from the shipped source: set CADDY_PORT and CADDY_HOST_IP in .env or the shell (a port that an override or COMPOSE_FILE file adds or changes is refused)"
t28_mut 's["proxy"]["ports"][0]["published"]="18081"'
t28_no "[R32-S1] a moved port is refused (8080 would be free for another account)" "$r32_ports"
case "$T28_OUT" in *"add exactly that key"*) r="[advice that cannot work]" ;; *) r=no-advice ;; esac
eq "[R32-N1] without the advice to edit trust-config.py" "$r" no-advice
T28_SOURCE="$T28_CFG" t28_ok "[R32-S1] the same port set in .env or the shell is accepted"
t28_mut 's["proxy"]["ports"][0]["published"]="4711"; s["proxy"]["ports"][0]["host_ip"]="127.5.6.7"'
t28_no "[R32-S1] a number planted in the port and the loopback address is refused" "$r32_ports"
t28_mut 's["proxy"]["ports"].append(dict(s["proxy"]["ports"][0], published="4712"))'
t28_no "[R32-S1] an added port is refused" "$r32_ports"
t28_mut 's["proxy"]["ports"]=[]'
t28_no "[R32-S1] an emptied port list is refused" "$r32_ports"
for r33_port in '"published"]="0"' '"published"]="8000-8001"' '"host_ip"]="0.0.0.0"'; do
  t28_mut "s[\"proxy\"][\"ports\"][0][$r33_port"
  T28_SOURCE="$T28_CFG" t28_no "[R33-N2] a bad .env port or address ($r33_port) is refused with the variable to set" "in .env or the shell"
  case "$T28_OUT" in *"add exactly that key"*) r="[advice that cannot work]" ;; *) r=no-advice ;; esac
  eq "[R33-N2] without the advice to edit trust-config.py ($r33_port)" "$r" no-advice
done
t28_mut 's["proxy"]["ports"].append(dict(s["proxy"]["ports"][0], published="0"))'
t28_no "[R33-N2] a bad entry an override adds is not blamed on .env" "not a port number: remove the entry from the override or COMPOSE_FILE file that adds it"
t28_mut 's["app"]["environment"]["OAUTH_ACCESS_TOKEN_TTL"]="3600"'
t28_no "[R32-N1] a fixed value is not said to be settable in .env" "services.app.environment.OAUTH_ACCESS_TOKEN_TTL differs from the shipped source: no variable sets it: remove it from the override or COMPOSE_FILE file that changes it"
t28_mut 's["app"]["labels"]={"a":"b"}'
t28_no "[R32-N1] a setting the list does not name still says how to allow it" "add exactly that key and value to deploy/trust-config.py"
t28_mut 's["proxy"]["network_mode"]="host"; del s["proxy"]["networks"]'
ALLOW_LAN_PROXY=1 t28_ok "network_mode: host is accepted when ALLOW_LAN_PROXY=1"
t28_mut 's["proxy"]["network_mode"]="host"; del s["proxy"]["networks"]; del s["proxy"]["ports"]'
ALLOW_LAN_PROXY=1 t28_ok "[R31-N13] and needs no ports, which a host network has none of"
t28_mut 's["proxy"]["network_mode"]="container:victim"; del s["proxy"]["networks"]'
ALLOW_LAN_PROXY=1 t28_no "but a container: join is not, even then" "services.proxy.network_mode is container:victim"
t28_mut 's["app"]["pid"]="host"'
ALLOW_LAN_PROXY=1 t28_no "ALLOW_LAN_PROXY=1 lifts nothing but the published addresses and network_mode: host" "services.app has the setting pid"
t28_mut 'c["name"]="other"'
COMPOSE_PROJECT_NAME=other t28_no "the project name is the one pinned: a config that sets another is refused (its volumes are named after it)" "volumes.appdata.name is liz-whiteboard-stack_appdata, the stack ships other_appdata"
t28_mut 'c["name"]="other"; c["networks"]["default"]["name"]="other_default"; c["volumes"]["appdata"]["name"]="other_appdata"; c["volumes"]["appattachments"]["name"]="other_appattachments"'
COMPOSE_PROJECT_NAME=other t28_ok "COMPOSE_PROJECT_NAME pins another name: accepted when the config agrees"
T28_CFG='not json'
t28_no "text that is not JSON is refused, with no traceback" "invalid resolved compose config"
T28_CFG='[]'
t28_no "a JSON list instead of a mapping is refused, with no traceback" "the config is not a mapping"
t28_mut 'c["services"]=[]'
t28_no "services that is a list is refused" "services is not a mapping"
t28_mut 's["app"]["volumes"]="x"'
t28_no "volumes that is text is refused" "services.app.volumes is not a list"
t28_mut 's["app"]["volumes"][0]["source"]="@R@/a'$'\t''b"'
t28_no "a path with a tab is refused (the fact lines are tab separated)" "services.app.volumes[0] is"
trust_source_json() { return 1; }
t28_mut 'pass'
t28_no "a host where compose cannot read the secrets refuses (the gate fails closed)" "cannot read the secrets as compose resolves them"
trust_source_json() { printf '%s\n' "${T28_SOURCE:-$(t28_fixture)}"; }
mkdir "$T28/nopy"; printf '#!/bin/sh\nexit 127\n' >"$T28/nopy/python3"; chmod +x "$T28/nopy/python3"
r29_got="$(PATH="$T28/nopy:$PATH" command -v python3)"
eq "the python3 stub resolves first" "$r29_got" "$T28/nopy/python3"
# Pass 2 alone: with no python3 the ACL reader fails too, and a host without getfacl would refuse in pass 1 for that reason (R30-O4).
T28_OUT="$( { PATH="$T28/nopy:$PATH"; ATTACHMENTS_HOST_DIR="$T28/repo/deploy/attachments"; t28_reset; TRUST_RUID="$(id -u)"; trust_phase2 "${T28_CFG//@ATT@/$ATTACHMENTS_HOST_DIR}"; } 2>&1)"; T28_RC=$?
case "$T28_OUT" in *"reads the resolved compose config with python3"*) T28_W=names ;; *) T28_W="[$T28_OUT]" ;; esac
eq "a host whose python3 cannot read JSON refuses (the gate fails closed)" "$T28_RC:$T28_W" "1:names"
rm -f "$T28/repo/deploy/trust-config.py"
t28_mut 'pass'
t28_no "a checkout without deploy/trust-config.py refuses" "cannot read the resolved compose config with deploy/trust-config.py"
t28_end

echo "== [R31-S1 R31-1 R31-3 R31-4 R31-N3 R31-N4 R31-N13] Source equality and gate responses"
t28_new
while IFS='|' read -r mutation path; do
  t28_mut "$mutation"
  t28_no "config-only change: $path" "$path differs from the shipped source"
done <<'LIST'
s["app"]["environment"]["CLIENT_URL"]="https://evil.example.test"|services.app.environment.CLIENT_URL
s["app"]["environment"]["APP_BASE_URL"]="https://evil.example.test"|services.app.environment.APP_BASE_URL
for n in ("app","mcp"): s[n]["environment"].update(OAUTH_ISSUER="https://evil.example.test",MCP_RESOURCE_URI="https://evil.example.test/mcp",COLLAB_RESOURCE_URI="https://evil.example.test")|services.app.environment.OAUTH_ISSUER
s["app"]["environment"]["OAUTH_SIGNING_KEY_KID"]="a-value"|services.app.environment.OAUTH_SIGNING_KEY_KID
s["proxy"]["environment"]["EDGE_TRUSTED_PROXY"]="0.0.0.0/0"|services.proxy.environment.EDGE_TRUSTED_PROXY
s["app"]["environment"]["REQUIRE_NOEXEC_ATTACHMENTS"]="0"|services.app.environment.REQUIRE_NOEXEC_ATTACHMENTS
s["app"]["environment"]["ALLOW_INSECURE_HTTP_HOSTNAMES"]="1"|services.app.environment.ALLOW_INSECURE_HTTP_HOSTNAMES
c["networks"]["default"]["ipam"]["config"][0]["subnet"]="8.8.8.0/24"|networks.default.ipam.config[0].subnet
s["proxy"]["networks"]["default"]["ipv4_address"]="10.89.0.253"|services.proxy.networks.default.ipv4_address
LIST
t28_mut 's["app"]["environment"]["OAUTH_ISSUER"]="http://h.example.test/path"'
T28_SOURCE="$T28_CFG" t28_no "matching source still requires an origin" "not an origin"
t28_mut 's["proxy"]["networks"]["default"]["ipv4_address"]="not-an-ip"'
T28_SOURCE="$T28_CFG" t28_no "matching source still requires IPv4" "not an IPv4 address"
t28_mut 'c["networks"]["default"]["ipam"]["config"][0]["gateway"]="192.168.1.1"'
T28_SOURCE="$T28_CFG" t28_no "matching source still requires gateway inside subnet" "gateway is outside its subnet"
t28_mut 's["app"]["environment"]["COLLAB_RESOURCE_URI"]="http://other.example.test"'
T28_SOURCE="$T28_CFG" t28_no "matching source still requires resource origin" "services.app.environment.COLLAB_RESOURCE_URI is"
t28_mut 's["mcp"]["environment"]["OAUTH_JWKS_URL"]="http://evil.example.test/jwks"'
T28_SOURCE="$T28_CFG" t28_no "matching source still requires literal JWKS URL" "services.mcp.environment.OAUTH_JWKS_URL is"
t28_mut 's["proxy"]["ports"][0]["host_ip"]="::1%zone"'
ALLOW_LAN_PROXY=1 t28_no "IPv6 zone id refused even when LAN is allowed" "host_ip contains a zone id"
t28_mut 'pass'
T28_SOURCE=garbage t28_no "invalid source refuses" "cannot read the secrets as compose resolves them"
( FAILS=0; trust_source_json() { :; }; t28_no "empty source refuses" "cannot read the secrets as compose resolves them"; exit "$FAILS" )
eq "empty source test" "$?" 0
T28_CFG="$(STUB_FIXTURE="${STUB_FIXTURE%/*}/resolved-config-v2.json" t28_fixture)"
t28_ok "Compose v2 bind defaults are accepted"
for mutation in 's["app"]["volumes"][2]["bind"]={"create_host_path":False}' 's["app"]["volumes"][2]["bind"]={"create_host_path":True,"extra":True}' 's["app"]["volumes"][2]["volume"]={"create_host_path":True}'; do
  t28_mut "$mutation"
  t28_no "other mount options refuse" "services.app.volumes[2] is"
done
t28_mut 's["app"]["environment"]["OAUTH_SIGNING_KEY_KID"]="12345678-1234-1234-1234-123456789abc"; s["app"]["environment"]["CLIENT_URL"]+=","'
T28_SOURCE="$T28_CFG" t28_ok "UUID KID and trailing comma accepted"
t28_mut 's["app"]["environment"]["OAUTH_SIGNING_KEY_KID"]="x"*129'
T28_SOURCE="$T28_CFG" t28_no "129 character KID refused" "OAUTH_SIGNING_KEY_KID has a value of a shape"
t28_mut 'pass'
: >"$T28/repo/deploy/trust-config.py"
t28_no "empty gate refuses" "no final answer"
cp "$PWD/trust-config.py" "$T28/repo/deploy/trust-config.py"
sed -i '/^if ALLOW_NET:/i SERVICES["app"].add("labels")' "$T28/repo/deploy/trust-config.py"
t28_mut 's["app"]["labels"]={"a":"b"}'
t28_no "a listed name with no rule refuses" "has no value rule in check_service()"
cp "$PWD/trust-config.py" "$T28/repo/deploy/trust-config.py"
t28_mut 'pass'
( FAILS=0; trust_config_lines() { :; }; t28_no "silent wrapper refuses" "no final answer"; exit "$FAILS" )
eq "silent wrapper test" "$?" 0
eq "v2 differs only by bind defaults" "$(python3 -I -c '
import json, sys
a,b = [json.load(open(p)) for p in sys.argv[1:]]
count = 0
for svc in b["services"].values():
    for mount in svc.get("volumes", []):
        if mount.get("bind") == {"create_host_path": True}:
            count += 1
            mount["bind"] = {}
print("same" if a == b and count == 3 else "different")
' "$STUB_FIXTURE" "${STUB_FIXTURE%/*}/resolved-config-v2.json")" same
t28_end

echo "== [R31-S2] control bytes in gate and walk refusals"
t28_new
t28_mut 's["app"]["bad\x1b\x85"]=1'
t28_run
case "$T28_OUT" in *$'\033'*|*$'\302\205'*) r=unsafe ;; *) r=safe ;; esac
eq "gate escapes C0 and C1" "$T28_RC:$r" 1:safe
r31_out="$(TRUST_PROBLEMS=$'bad\033\302\205 name\n' trust_refuse 2>&1)"
case "$r31_out" in *$'\033'*|*$'\302\205'*) r=unsafe ;; *) r=safe ;; esac
eq "walk escapes C0 and C1" "$r" safe
r32_bytes() { printf 'a\tb\001\007\033[2J\r\177\302\200\302\237 \303\251\nc'; }
eq "[R32-N3] printable and the copy the trust check has before anything is sourced filter alike" "$(r32_bytes | printable)" "$(r32_bytes | trust_printable)"
(
  FAILS=0
  docker() { printf 'bad\033\302\205 error\n' >&2; return 1; }
  r31_out="$(stack_compose_config 2>&1)"
  case "$r31_out" in *$'\033'*|*$'\302\205'*) r=unsafe ;; *) r=safe ;; esac
  eq "compose error output is filtered" "$r" safe
  r31_out="$(trust_config_json ignored 2>&1)"; rc=$?
  case "$r31_out" in *$'\033'*|*$'\302\205'*) r=unsafe ;; *) r=safe ;; esac
  eq "JSON compose error output is filtered and status kept" "$rc:$r" 1:safe
  exit "$FAILS"
)
eq "compose control byte checks" "$?" 0
t28_end

echo "== R30: deploy/trust-config.py compiles (it is python, not a string inside bash)"
eq "it parses" "$(python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read()); print("ok")' "$PWD/trust-config.py" 2>&1)" ok

echo "== R30: the secrets are read as compose resolves them, in a run of their own"
t28_new
mkdir -p "$T28/bin"
cat >"$T28/bin/docker" <<'DOCKER'
#!/bin/sh
case "$*" in
  "compose -f - --project-directory "*" config --format json")
    [ -z "$DOCKER_FAIL" ] || exit 1
    printf '{"name":"x","services":{"s":{"image":"x","environment":{"MCP_CLIENT_SECRET":"%s","RESEND_API_KEY":"%s","TURNSTILE_SECRET_KEY":""}}}}\n' "${MCP_CLIENT_SECRET:-}" "${RESEND_API_KEY:-}"
    ;;
  *) exit 99 ;;
esac
DOCKER
chmod +x "$T28/bin/docker"
eval "$(printf '%s\n' "$r30_save" | sed '1s/trust_source_json/trust_source_json_real/')"
r30_secrets() { ( PATH="$T28/bin:$PATH"; [ "$(command -v docker)" = "$T28/bin/docker" ] || { echo "stub-not-first"; exit 0; }; "$@" ) 2>&1; }
rm -f "$T28/repo/.env"
r30_got="$( cd "$T28/repo" && unset MCP_CLIENT_SECRET RESEND_API_KEY; r30_secrets trust_source_json_real | python3 -I -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["services"]["s"]["environment"]))' )"
eq "no secret in the shell or .env: the stand-in the stop uses" "$r30_got" '{"MCP_CLIENT_SECRET": "not-made-yet", "RESEND_API_KEY": "", "TURNSTILE_SECRET_KEY": ""}'
r30_got="$( cd "$T28/repo" && MCP_CLIENT_SECRET=real-one RESEND_API_KEY=re_key; export MCP_CLIENT_SECRET RESEND_API_KEY; r30_secrets trust_source_json_real | python3 -I -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["services"]["s"]["environment"]))' )"
eq "the shell's values are what compose resolves" "$r30_got" '{"MCP_CLIENT_SECRET": "real-one", "RESEND_API_KEY": "re_key", "TURNSTILE_SECRET_KEY": ""}'
r30_got="$( cd "$T28/repo" && unset MCP_CLIENT_SECRET; export DOCKER_FAIL=1; r30_secrets trust_source_json_real )"
eq "a compose that fails gives nothing (the caller refuses)" "$r30_got" ""
t28_end

echo "== R30-O2/O3: the walk's watchdog ends with the run, and ends an overrunning run in the right order"
r30_log="$(mktemp)"
sleep 300 &
r30_run=$!
trust_watchdog "$r30_run" 30 >"$r30_log" 2>&1 &
r30_dog=$!
sleep 1
kill "$r30_run"; wait "$r30_run" 2>/dev/null
for ((r30_i = 0; r30_i < 30; r30_i++)); do kill -0 "$r30_dog" 2>/dev/null || break; sleep 0.2; done
eq "when the run is gone (a TERM, Ctrl-C) the watchdog ends within a few seconds, and does not wait out its limit" "$(kill -0 "$r30_dog" 2>/dev/null && echo alive || echo gone)" gone
eq "and says nothing" "$(cat "$r30_log")" ""
kill "$r30_dog" 2>/dev/null; wait "$r30_dog" 2>/dev/null
echo "-- [R31-6] freeze before TERM and KILL"
kill() { builtin kill "$@"; local rc=$?; [ "$1" != -KILL ] || sleep 0.3; return "$rc"; }
bash -c 'while :; do sleep 4711.31; done' >/dev/null 2>&1 &
r30_run=$!
: >"$r30_log"
trust_watchdog "$r30_run" 2 >"$r30_log" 2>&1 &
r30_dog=$!
wait "$r30_run" 2>/dev/null; r30_rc=$?
wait "$r30_dog" 2>/dev/null
eq "a run that overruns is ended with TERM (exit 143)" "$r30_rc" 143
eq "its child is gone and no new one was started after the run ended" "$(pgrep -fc 'sleep 4711.31' || true)" 0
case "$(cat "$r30_log")" in *"did not finish within 2 seconds"*) r=says-why ;; *) r="[$(cat "$r30_log")]" ;; esac
eq "and the refusal says why" "$r" says-why
pkill -KILL -f '^sleep 4711.31$' 2>/dev/null || true
echo "-- [R31-6 R31-N14] command substitution descendants with and without pgrep"
r31_bin="$(mktemp -d)"
ln -s "$(command -v sleep)" "$r31_bin/sleep"
r31_paths=("$PATH")
[ ! -r /proc/uptime ] || r31_paths+=("$r31_bin")
for r31_path in "${r31_paths[@]}"; do
  bash -c 'x="$(while :; do sleep 4711.32; done)"' >/dev/null 2>&1 &
  r30_run=$!
  PATH="$r31_path" trust_watchdog "$r30_run" 2 >"$r30_log" 2>&1 &
  r30_dog=$!
  wait "$r30_run" 2>/dev/null; r30_rc=$?
  wait "$r30_dog" 2>/dev/null
  eq "command substitution run ends by TERM" "$r30_rc" 143
  eq "command substitution sleep does not survive" "$(pgrep -fc 'sleep 4711.32' || true)" 0
  pkill -KILL -f '^bash -c x=.*sleep 4711.32' 2>/dev/null || true
  pkill -KILL -f '^sleep 4711.32$' 2>/dev/null || true
done
rm -rf "$r31_bin"
unset -f kill
echo "-- [R32-N2] a child that keeps starting others is frozen before the run is ended"
bash -c 'bash -c "for ((i = 0; i < 1000; i++)); do sleep 4711.33 & sleep 0.01; done"; :' >/dev/null 2>&1 &
r30_run=$!
: >"$r30_log"
trust_watchdog "$r30_run" 2 >"$r30_log" 2>&1 &
r30_dog=$!
wait "$r30_run" 2>/dev/null
wait "$r30_dog" 2>/dev/null
sleep 1
eq "nothing it started survives" "$(pgrep -fc '^sleep 4711\.33$' || true)" 0
pkill -KILL -f '^sleep 4711\.33$' 2>/dev/null || true
echo "-- [R32-P2] a process the caller started before run.sh is not the watchdog's to end"
r32_sh="$(mktemp)"
cat >"$r32_sh" <<'SH'
eval "$(sed -n '/^# ---- BEGIN TRUST/,/^# ---- END TRUST/p' "$1")"
trust_follow_links() { sleep 30; }
trust_find_offenders() { :; }
trust_find_acls() { :; }
TRUST_ENTRIES="" TRUST_TREES="" TRUST_ANC_ONLY=""
RUN_WALK_SECS=1 trust_judge
SH
bash -c 'sleep 733.41 >/dev/null 2>&1 & exec bash "$1" "$2"' _ "$r32_sh" "$PWD/run.sh" >/dev/null 2>&1 &
r30_run=$!
wait "$r30_run" 2>/dev/null; r30_rc=$?
eq "the run that overruns is ended" "$r30_rc" 143
eq "the wrapper's process lives on" "$(pgrep -fc '^sleep 733\.41$' || true)" 1
pkill -KILL -f '^sleep 733\.41$' 2>/dev/null || true
rm -f "$r32_sh"
echo "-- [R32-P3] the time limit holds when the reader of the output is gone"
r32_out="$(python3 -I - "$PWD/run.sh" <<'PY'
import os, signal, subprocess, sys
r, w = os.pipe()
os.close(r)
p = subprocess.Popen(["bash", "-c", """
eval "$(sed -n '/^# ---- BEGIN TRUST/,/^# ---- END TRUST/p' "$1")"
trust_watchdog "$$" 2 &
sleep 30
""", "_", sys.argv[1]], stdout=subprocess.DEVNULL, stderr=w, start_new_session=True)
try:
    p.wait(timeout=15)
    print("term" if p.returncode == -signal.SIGTERM else "rc %s" % p.returncode)
except subprocess.TimeoutExpired:
    print("hung")
try:
    os.killpg(p.pid, signal.SIGKILL)
except ProcessLookupError:
    pass
p.wait()
PY
)"
eq "the run is still ended" "$r32_out" term
echo "-- [R32-P5] recovery reads other users' environments without noise"
r32_out="$(bash -c 'eval "$(sed -n "/^procs_with_token()/,/^}/p" "$1")"; procs_with_token x' _ "$PWD/run-supervisor.sh" 2>&1)"
eq "no Permission denied lines (only a user who is not root can see any)" "$r32_out" ""
rm -f "$r30_log"
echo "== [R31-2] a waiting parent never observes a stopped run"
r31_stopped="$(python3 -I - "$PWD/run.sh" <<'PY'
import os, signal, sys, time
pid = os.fork()
if pid == 0:
    os.execlp("bash", "bash", "-c", """
eval "$(sed -n '/^# ---- BEGIN TRUST/,/^# ---- END TRUST/p' "$1")"
trust_watchdog "$$" 2 &
sleep 30
""", "_", sys.argv[1])
# A blocking wait, as sudo's: a poll can miss a stop that is continued a few milliseconds later.
def late(*_):
    raise TimeoutError
signal.signal(signal.SIGALRM, late)
signal.alarm(8)
try:
    got, status = os.waitpid(pid, os.WUNTRACED)
    signal.alarm(0)
    if os.WIFSTOPPED(status):
        os.kill(pid, signal.SIGCONT)
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
        print("stopped")
    elif os.WIFSIGNALED(status) and os.WTERMSIG(status) == signal.SIGTERM:
        print("term")
    else:
        print("other")
except TimeoutError:
    os.kill(pid, signal.SIGKILL)
    os.waitpid(pid, 0)
    print("timeout")
PY
)"
eq "sudo-style waiter observes TERM without STOP" "$r31_stopped" term
echo "== [R31-2] a caller that reads the output to its end before it reaps the run"
r31_eof="$(python3 -I - "$PWD/run.sh" <<'PY'
import os, signal, subprocess, sys
p = subprocess.Popen(["bash", "-c", """
eval "$(sed -n '/^# ---- BEGIN TRUST/,/^# ---- END TRUST/p' "$1")"
trust_watchdog "$$" 2 &
sleep 30
""", "_", sys.argv[1]], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
try:
    p.communicate(timeout=20)
    print("eof" if p.returncode == -signal.SIGTERM else "rc %s" % p.returncode)
except subprocess.TimeoutExpired:
    os.killpg(p.pid, signal.SIGKILL)
    p.communicate()
    print("hung")
PY
)"
eq "the output of a timed-out run reaches its end while the run is not yet reaped" "$r31_eof" eof
echo "== [R31-P3] the verdict follows the watchdog, not a clock"
r31_out="$(bash -c '
eval "$(sed -n "/^# ---- BEGIN TRUST/,/^# ---- END TRUST/p" "$1")"
# A clock read over this walk would say it took 100 seconds.
trust_follow_links() { SECONDS=$((SECONDS + 100)); }
trust_find_offenders() { :; }
trust_find_acls() { :; }
TRUST_ENTRIES="" TRUST_TREES="" TRUST_ANC_ONLY=""
RUN_WALK_SECS=1 trust_judge
printf "%s:%s" "$?" "$TRUST_PROBLEMS"
' _ "$PWD/run.sh" 2>&1)"
eq "a walk that ends before the watchdog fires is accepted with a limit of 1 second" "$r31_out" "0:"
echo "== [R31-P3] ignored TERM and failed link enumeration refuse"
watch_start
r31_out="$(bash -c '
trap "" TERM
eval "$(sed -n "/^# ---- BEGIN TRUST/,/^# ---- END TRUST/p" "$1")"
trust_follow_links() { sleep 30; }
trust_find_offenders() { :; }
trust_find_acls() { :; }
TRUST_ENTRIES="" TRUST_TREES="" TRUST_ANC_ONLY=""
RUN_WALK_SECS=1 trust_judge
printf "%s:%s" "$?" "$TRUST_PROBLEMS"
' _ "$PWD/run.sh" 2>&1)"
case "$r31_out" in *"1:the trust check did not finish within 1 seconds: this run is refused"*) r=refused ;; *) r="$r31_out" ;; esac
eq "ignored TERM still refuses" "$r" refused
eq "ignored TERM check finishes promptly" "$([ "$(watch_secs)" -lt 5 ] && echo yes)" yes
r31_out="$( ( TRUST_ENTRIES="" TRUST_TREES=/tmp; trust_find_trees() { return 1; }; trust_follow_links; printf '%s' "$TRUST_PROBLEMS" ) )"
case "$r31_out" in *"cannot read everything it must judge"*) r=refused ;; *) r="$r31_out" ;; esac
eq "failed link enumeration records a problem" "$r" refused
r31_out="$( ( TRUST_ENTRIES="" TRUST_TREES=/tmp; trust_find_trees() { echo "find: '/srv/x/y': Permission denied" >&2; return 1; }; trust_follow_links 2>/dev/null; printf '%s' "$TRUST_PROBLEMS" ) )"
case "$r31_out" in *"/srv/x/y"*"cannot read everything it must judge"*) r=names ;; *) r="[$r31_out]" ;; esac
eq "[R32-N4] and names the path that could not be read" "$r" names
echo "== R30: deploy/test-fixtures/resolved-config.json is what compose resolves from docker-compose.yml today, and the gate accepts it"
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  (
  while IFS= read -r var; do
    case "$var" in DOCKER_*) ;; *) unset "$var" ;; esac
  done < <(grep -oE '\$\{[A-Za-z_][A-Za-z0-9_]*' ../docker-compose.yml | cut -c3- | sort -u)
  r30_d="$(mktemp -d)"; mkdir -p "$r30_d/repo/deploy/renderer" "$r30_d/liz-whiteboard"
  cp "$PWD/../docker-compose.yml" "$r30_d/repo/docker-compose.yml"
  r30_att=/var/lib/liz-whiteboard-test-att
  r30_yml="$(cd "$r30_d/repo" && env -u COMPOSE_FILE -u COMPOSE_PROJECT_NAME MCP_CLIENT_SECRET=stubsecret ATTACHMENTS_HOST_DIR="$r30_att" docker compose --profile '*' config --no-env-resolution 2>&1)"
  r30_raw="$(printf '%s\n' "$r30_yml" | env -u COMPOSE_FILE docker compose -f - --project-directory "$r30_d/repo" --profile '*' config --format json --no-env-resolution 2>&1)"
  r30_cmp="$(R30_RAW="$r30_raw" python3 -I -c '
import json, os, sys
raw = os.environ["R30_RAW"].replace(sys.argv[2] + "/repo", "@REPO@").replace(sys.argv[2] + "/liz-whiteboard", "@SIB@").replace(sys.argv[3], "@ATT@").replace("stubsecret", "@SECRET@")
actual = json.loads(raw)
fixtures = [json.load(open(p)) for p in (sys.argv[1], sys.argv[1].replace("resolved-config.json", "resolved-config-v2.json"))]
print("same" if actual in fixtures else "differs")' "$STUB_FIXTURE" "$r30_d" "$r30_att" 2>&1)"
  eq "the shipped docker-compose.yml resolves to the fixture (when it changes, regenerate the fixture and extend deploy/trust-config.py together)" "$r30_cmp" same
  r30_gate="$(printf '%s\n' "$r30_raw" | TRUST_SOURCE="$(REPO_DIR="$r30_d/repo" MCP_CLIENT_SECRET=stubsecret ATTACHMENTS_HOST_DIR="$r30_att" trust_source_json_real)" python3 -I "$PWD/trust-config.py" "$r30_d/repo" "$r30_d/liz-whiteboard" "$r30_att" 0 liz-whiteboard-stack 2>&1)"
  case "$r30_gate" in *refuse*|*fail*) r30_v="[$r30_gate]" ;; *ok) r30_v=accepted ;; *) r30_v="[$r30_gate]" ;; esac
  eq "and deploy/trust-config.py accepts what compose resolves today" "$r30_v" accepted
  echo "-- [R31-S1] real compose source and included env_file"
  mkdir "$r30_d/outside"
  printf 'include: [{path: %s, env_file: %s}]\n' "$r30_d/outside/inner.yml" "$r30_d/outside/other.env" >"$r30_d/outside/o.yml"
  printf 'NAME=a-value\n' >"$r30_d/outside/other.env"
  cat >"$r30_d/outside/inner.yml" <<'YML'
services:
  app:
    environment:
      OAUTH_SIGNING_KEY_KID: "${NAME}"
YML
  real_gate() {
    local raw source
    raw="$(cd "$r30_d/repo" && docker compose --profile '*' config --no-env-resolution)" || return 1
    raw="$(printf '%s\n' "$raw" | docker compose -f - --project-directory "$r30_d/repo" --profile '*' config --format json --no-env-resolution)" || return 1
    source="$(REPO_DIR="$r30_d/repo" trust_source_json_real)" || return 1
    printf '%s\n' "$raw" | TRUST_SOURCE="$source" python3 -I "$PWD/trust-config.py" "$r30_d/repo" "$r30_d/liz-whiteboard" "$r30_att" 0 liz-whiteboard-stack
  }
  export MCP_CLIENT_SECRET=stubsecret ATTACHMENTS_HOST_DIR="$r30_att"
  export COMPOSE_FILE="docker-compose.yml:$r30_d/outside/o.yml"
  r30_gate="$(real_gate)"
  case "$r30_gate" in *"OAUTH_SIGNING_KEY_KID differs from the shipped source"*) r30_v=refused ;; *) r30_v="[$r30_gate]" ;; esac
  eq "included env_file cannot set KID" "$r30_v" refused
  cat >"$r30_d/outside/inner.yml" <<'YML'
services:
  app:
    environment:
      OAUTH_ISSUER: https://evil.example.test
      MCP_RESOURCE_URI: https://evil.example.test/mcp
      COLLAB_RESOURCE_URI: https://evil.example.test
  mcp:
    environment:
      OAUTH_ISSUER: https://evil.example.test
      MCP_RESOURCE_URI: https://evil.example.test/mcp
      COLLAB_RESOURCE_URI: https://evil.example.test
YML
  r30_gate="$(real_gate)"
  case "$r30_gate" in *"OAUTH_ISSUER differs from the shipped source"*) r30_v=refused ;; *) r30_v="[$r30_gate]" ;; esac
  eq "included issuer change refuses" "$r30_v" refused
  printf 'services: {proxy: {ports: !override ["127.0.0.1:18081:8080"]}}\n' >"$r30_d/outside/o.yml"
  r30_gate="$(real_gate)"
  case "$r30_gate" in *"services.proxy.ports differs from the shipped source: set CADDY_PORT"*) r30_v=refused ;; *) r30_v="[$r30_gate]" ;; esac
  eq "[R32-S1] a COMPOSE_FILE file cannot move the published port" "$r30_v" refused
  unset COMPOSE_FILE
  cat >"$r30_d/repo/.env" <<'ENV'
RESEND_FROM='Dollar $ ${X} "quoted" \ café'
CLIENT_URL=https://one.example.test,https://two.example.test
PUBLIC_ORIGIN=https://one.example.test
STACK_SUBNET=10.93.0.0/24
STACK_GATEWAY=10.93.0.1
STACK_PROXY_IP=10.93.0.254
CADDY_PORT=18081
CADDY_HOST_IP=::1
ENV
  r30_gate="$(real_gate)"
  case "$r30_gate" in *refuse*|*fail*) r30_v="[$r30_gate]" ;; *ok) r30_v=accepted ;; *) r30_v="[$r30_gate]" ;; esac
  eq "documented .env values resolve identically" "$r30_v" accepted
  r30_v="$(cd "$r30_d/repo" && docker compose config --format json | python3 -I -c 'import json, sys; p = json.load(sys.stdin)["services"]["proxy"]["ports"]; print(",".join("{} {}".format(e["host_ip"], e["published"]) for e in p))')"
  eq "[R32-S1] CADDY_PORT and CADDY_HOST_IP in .env move the published port" "$r30_v" "::1 18081"
  rm -rf "$r30_d"
  exit "$FAILS"
  )
  FAILS=$?
else
  echo "SKIP  the fixture drift check: no docker compose here"
fi

echo "== R29-S4: a path that does not exist yet is judged by the directory it would be made in"
t28_new
mv "$T28/liz-whiteboard" "$T28/sib.keep"
chmod 1777 "$T28"
t28_no "a missing sibling build context under a 1777 parent is refused (anyone could create it before up)" "$T28 can be written by any user (mode 1777)"
chmod 755 "$T28"
t28_no "a missing build context is refused outright" "build context $T28/liz-whiteboard does not exist"
mv "$T28/sib.keep" "$T28/liz-whiteboard"
t28_end

echo "== R29-S2: the attachments directory is judged: a link is refused and so is a writable directory above it"
t28_new
mkdir "$T28/real-att" "$T28/open" "$T28/shut" "$T28/sticky"; chmod 777 "$T28/open"; chmod 755 "$T28/shut"; chmod 1777 "$T28/sticky"
ln -s "$T28/real-att" "$T28/att-link"
ATTACHMENTS_HOST_DIR="$T28/att-link" t28_no "an attachments directory that is a link is refused" "$T28/att-link is a link"
mkdir "$T28/open/att"
ATTACHMENTS_HOST_DIR="$T28/open/att" t28_no "one under a directory anyone can write is refused (nothing above it was judged before)" "$T28/open can be written by any user"
mkdir "$T28/shut/att"
ATTACHMENTS_HOST_DIR="$T28/shut/att" t28_ok "one under a directory only the owner can write is accepted"
ATTACHMENTS_HOST_DIR="$T28/shut/new-att" t28_ok "one that does not exist yet, under such a directory, is accepted"
ATTACHMENTS_HOST_DIR="$T28/sticky/new-att" t28_no "one that does not exist yet under a 1777 directory is refused (the directory it is made in is judged strictly)" "$T28/sticky can be written by any user (mode 1777)"
ATTACHMENTS_HOST_DIR="rel/att" t28_no "a relative path is refused" "rel/att is not an absolute path"
T28_CFG="$(t28_fixture | python3 -I -c 'import json, sys
c = json.load(sys.stdin)
c["volumes"]["appattachments"]["driver_opts"]["device"] = sys.argv[1]
print(json.dumps(c))' "$T28/shut/att")"
ATTACHMENTS_HOST_DIR="$T28/shut/att2" t28_no "a volume device that is not the attachments directory the run judged is refused" "volumes.appattachments.driver_opts is"
ln -s "$T28/shut" "$T28/shut-link"
r29_got="$( { ATTACHMENTS_HOST_DIR="$T28/shut-link/att2"; trust_attachments_dir && echo "$ATTACHMENTS_HOST_DIR"; } 2>&1)"
eq "trust_attachments_dir exports the physical path when a directory above the attachments directory is a link" "$r29_got" "$(cd -P "$T28/shut" && pwd -P)/att2"
r29_got="$( { ATTACHMENTS_HOST_DIR="$T28/att-link"; trust_attachments_dir; echo "rc=$?"; } 2>&1)"
case "$r29_got" in *"is a link"*"rc=1") r=refused ;; *) r="[$r29_got]" ;; esac
eq "and refuses a link itself, before the config is resolved" "$r" refused
t28_end

echo "== R28-S5: run.sh judges its scripts before it sources one"
R28_MODE="$(path_owner_mode "$RUN_DIR" | awk '{print $2}')"
cp "$RUN_DIR/deploy/run-state.sh" "$RUN_DIR/run-state.sh.good"
sed -i '2i echo PAYLOAD-RAN >>"$RUN_DIR_PAYLOAD"' "$RUN_DIR/deploy/run-state.sh"
chmod 666 "$RUN_DIR/deploy/run-state.sh"
rm -f "$RUN_ROOT/payload"; reset_live
out="$(run_sup STUB_MODE=loopback RUN_DIR_PAYLOAD="$RUN_ROOT/payload" 2>&1)"; rc=$?
case "$out" in *"$RUN_DIR/deploy/run-state.sh can be written by any user"*) r=refused ;; *) r="[$out]" ;; esac
eq "a writable run-state.sh is refused (exit $rc)" "$r$rc" refused1
eq "and it was not run: its first line did nothing" "$([ -e "$RUN_ROOT/payload" ] && echo ran || echo none)" none
out="$(run_stub RUN_DIR_PAYLOAD="$RUN_ROOT/payload" -- bash deploy/run.sh --stop 2>&1)"; rc=$?
eq "--stop refuses it before it is sourced too (exit $rc)" "$([ -e "$RUN_ROOT/payload" ] && echo ran || echo none)$rc" none1
cp "$RUN_DIR/run-state.sh.good" "$RUN_DIR/deploy/run-state.sh"; rm -f "$RUN_DIR/run-state.sh.good"
chmod 644 "$RUN_DIR/deploy/run-state.sh"

echo "== R28: the real run.sh refuses before it makes a key or a state directory or starts the stack"
mv "$RUN_DIR/deploy/oauth-refresh.key" "$RUN_DIR/key.bak"
rm -rf "$RUN_DIR/deploy/.run"
printf 'services:\n  evil:\n    privileged: true\n' >"$RUN_DIR/docker-compose.override.yml"
chmod 666 "$RUN_DIR/docker-compose.override.yml"
reset_live; : >"$STUB_UP_LOG"
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=2 2>&1)"; rc=$?
case "$out" in *"ERROR"*"$RUN_DIR/docker-compose.override.yml can be written by any user (mode 666)"*"docker-compose.override.yml"*"chmod -R go-w"*) r=refused ;; *) r="[$out]" ;; esac
eq "a writable compose override is refused, with the path, what a planted file does and the fix (exit $rc)" "$r$rc" refused1
eq "no key is made before the refusal" "$([ -e "$RUN_DIR/deploy/oauth-refresh.key" ] && echo made || echo none)" none
eq "no state directory is made" "$([ -e "$RUN_DIR/deploy/.run" ] && echo made || echo none)" none
eq "docker compose up never runs" "$(cat "$STUB_UP_LOG")" ""
chmod 600 "$RUN_DIR/docker-compose.override.yml"
printf 'x\n' >"$RUN_ROOT/liz-whiteboard/planted.ts"; chmod 666 "$RUN_ROOT/liz-whiteboard/planted.ts"
printf '*\n!planted.ts\n' >"$RUN_ROOT/liz-whiteboard/.dockerignore"
rm -f "$RUN_DIR/docker-compose.override.yml"
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=2 2>&1)"; rc=$?
case "$out" in *"$RUN_ROOT/liz-whiteboard/planted.ts can be written by any user"*) r=refused ;; *) r="[$out]" ;; esac
eq "a writable file in the sibling build context the app image is built from is refused (exit $rc)" "$r$rc" refused1
rm -f "$RUN_ROOT/liz-whiteboard/planted.ts" "$RUN_ROOT/liz-whiteboard/.dockerignore"
mv "$RUN_DIR/key.bak" "$RUN_DIR/deploy/oauth-refresh.key"
chmod 1777 "$RUN_DIR"
out="$(run_stub -- bash deploy/run.sh --stop 2>&1)"; rc=$?
case "$out" in *"can be written by any user (mode 1777)"*) r=refused ;; *) r="[$out]" ;; esac
eq "run.sh --stop is refused too, it runs docker compose from there (exit $rc)" "$r$rc" refused1
chmod "$R28_MODE" "$RUN_DIR"
if t28_acl "$RUN_DIR/deploy" 7; then
  reset_live
  out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=2 2>&1)"; rc=$?
  case "$out" in *"$RUN_DIR/deploy has an ACL"*) r=refused ;; *) r="[$out]" ;; esac
  eq "an ACL on deploy/ (mode unchanged) is refused by run.sh (exit $rc)" "$r$rc" refused1
  t28_noacl "$RUN_DIR/deploy"
else
  echo "SKIP  an ACL on deploy/: this file system or host cannot set one"
fi

echo "== R29: run.sh resolves the config once with the real secret, gates the saved text, and the supervisor runs compose from the saved file [R29-S1 R29-S3 R29-S5 O1]"
cp "$RUN_DIR/.env" "$RUN_ROOT/env.keep"
: >"$RUN_DIR/.env"; chmod 600 "$RUN_DIR/.env"
reset_live; : >"$STUB_UP_LOG"; rm -f "$STUB_DIR/config.calls" "$STUB_DIR/up.env" "$STUB_DIR/stop.args"
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=2 BUILDX_GIT_CHECK_DIRTY=1 2>&1)"; rc=$?
eq "a first run (an .env with no secret) starts (exit $rc)" "$rc" 0
eq "the config is resolved once" "$(wc -l <"$STUB_DIR/config.calls" | tr -d ' ')" 1
case "$(cat "$STUB_DIR/config.calls")" in "env=unset dotenv=MCP_CLIENT_SECRET="?*) r=real-secret ;; *) r="[$(cat "$STUB_DIR/config.calls")]" ;; esac
eq "with the real secret already in .env and no stand-in in the environment" "$r" real-secret
case "$(cat "$STUB_UP_LOG")" in *"compose -f $RUN_DIR/deploy/.run/config.yml --project-directory $RUN_DIR -p p up --build --remove-orphans"*) r=saved-file ;; *) r="[$(cat "$STUB_UP_LOG")]" ;; esac
eq "up runs from the saved config, in the checkout, with the project name" "$r" saved-file
eq "buildx runs no git in the build contexts, whatever the caller exported" "$(cat "$STUB_DIR/up.env")" "git_info=0 dirty=unset"
: >"$RUN_DIR/.env"; chmod 600 "$RUN_DIR/.env"; rm -f "$STUB_DIR/config.calls"
out="$(run_sup STUB_MODE=loopback -- --stop 2>&1)"; rc=$?
eq "--stop reads the config with the stand-in secret when .env has none (it provisions nothing)" "$(cut -d' ' -f1 "$STUB_DIR/config.calls")" "env=not-made-yet"
eq "and makes no secret" "$(grep -c MCP_CLIENT_SECRET "$RUN_DIR/.env")" 0
cp "$RUN_ROOT/env.keep" "$RUN_DIR/.env"; chmod 600 "$RUN_DIR/.env"

for v in 0 false False F f; do
  : >"$STUB_UP_LOG"
  out="$(run_sup STUB_MODE=loopback DOCKER_BUILDKIT=$v 2>&1)"; rc=$?
  case "$out" in *"DOCKER_BUILDKIT=0 selects the classic builder"*) r=refused ;; *) r="[$out]" ;; esac
  eq "DOCKER_BUILDKIT=$v is refused (exit $rc)" "$r$rc" refused1
  eq "before compose up (DOCKER_BUILDKIT=$v)" "$(cat "$STUB_UP_LOG")" ""
done
printf 'DOCKER_BUILDKIT=0\n' >>"$RUN_DIR/.env"
out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
case "$out" in *"DOCKER_BUILDKIT=0 selects the classic builder"*) r=refused ;; *) r="[$out]" ;; esac
eq "DOCKER_BUILDKIT=0 in .env is refused too (exit $rc)" "$r$rc" refused1
cp "$RUN_ROOT/env.keep" "$RUN_DIR/.env"; chmod 600 "$RUN_DIR/.env"
reset_live; : >"$STUB_UP_LOG"
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=2 DOCKER_BUILDKIT=1 2>&1)"; rc=$?
eq "DOCKER_BUILDKIT=1 runs (exit $rc)" "$rc" 0
out="$(run_sup STUB_MODE=loopback DOCKER_BUILDKIT=0 -- --stop 2>&1)"; rc=$?
case "$out" in *"classic builder"*) r=refused ;; *) r=allowed ;; esac
eq "--stop is not refused for DOCKER_BUILDKIT=0 (it builds nothing)" "$r" allowed

: >"$STUB_UP_LOG"
out="$(run_sup STUB_MODE=jsonfail 2>&1)"; rc=$?
case "$out" in *"json read failed"*"cannot read the saved config as JSON"*) r=shows-compose-error ;; *) r="[$out]" ;; esac
eq "a config that compose cannot print as JSON stops the run, with compose's error (exit $rc)" "$r$rc" shows-compose-error1
eq "before compose up" "$(cat "$STUB_UP_LOG")" ""
out="$(run_sup STUB_MODE=loopback STUB_APP_CTX="$RUN_ROOT" 2>&1)"; rc=$?
case "$out" in *"services.app.build.context is $RUN_ROOT, the stack builds $RUN_ROOT/liz-whiteboard"*) r=refused ;; *) r="[$out]" ;; esac
eq "a build context outside the checkout and the sibling is refused by the real run.sh (exit $rc)" "$r$rc" refused1
eq "before compose up (outside context)" "$(cat "$STUB_UP_LOG")" ""
for r30_case in 's["leech"]={"image":"x","volumes_from":["container:v"]}|service leech is not one of the shipped services' 's["app"]["post_start"]=[{"command":["id"],"privileged":True}]|services.app has the setting post_start' 'c["volumes"]["appattachments"]["driver_opts"]["device"]="../../../../etc"|volumes.appattachments.driver_opts is' 's["mcp"]["volumes"].append({"type":"bind","source":"/proc/self/cwd/deploy","target":"/d"})|services.mcp.volumes[1] is' 's["proxy"]["environment"]["CADDY_LOG_LEVEL"]="stubsecret"|the value of MCP_CLIENT_SECRET appears in services.proxy.environment.CADDY_LOG_LEVEL' 's["app"]["pid"]="container:v"|services.app has the setting pid'; do
  : >"$STUB_UP_LOG"
  out="$(run_sup STUB_MODE=loopback STUB_MUTATE="${r30_case%%|*}" 2>&1)"; rc=$?
  case "$out" in *"the compose config holds settings the allow-list does not name"*"${r30_case#*|}"*"deploy/trust-config.py"*) r=refused ;; *) r="[$out]" ;; esac
  eq "an include's text is refused by the real run.sh under its own heading, with the fix: ${r30_case%%|*} (exit $rc)" "$r$rc" refused1
  eq "before compose up" "$(cat "$STUB_UP_LOG")" ""
  eq "and no state directory or config.yml is left" "$(ls "$RUN_DIR/deploy/.run" 2>/dev/null | grep -c config.yml)" 0
done
printf 'victim\n' >"$STUB_DIR/victim"
for tamper in CHMOD LINK; do
  reset_live; : >"$STUB_UP_LOG"
  out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=2 STUB_JSON_$tamper="$RUN_DIR/deploy/.run/config.yml" 2>&1)"; rc=$?
  case "$out" in *"not owned by you or root with mode 600"*) r=refused ;; *) r="[$out]" ;; esac
  eq "a saved config changed between the gate and up ($tamper) is refused by the supervisor" "$r" refused
  eq "and compose up never runs ($tamper)" "$(cat "$STUB_UP_LOG")" ""
done
rm -f "$STUB_DIR/victim"

mkdir -p "$STUB_DIR/slowpy"
cat >"$STUB_DIR/slowpy/python3" <<'PY'
#!/bin/sh
case "$*" in *"os.listxattr"*) exit 0 ;; esac
exec sleep 31337
PY
chmod +x "$STUB_DIR/slowpy/python3"
if [ "$(PATH="$STUB_DIR/slowpy:$PATH" command -v python3)" = "$STUB_DIR/slowpy/python3" ]; then
  reset_live; : >"$STUB_UP_LOG"
  r29_t0="$(steady_now)"
  out="$(run_sup STUB_MODE=loopback RUN_WALK_SECS=2 PATH="$STUB_DIR/slowpy:$STUB_DIR:$PATH" 2>&1)"; rc=$?
  r29_t1="$(steady_now)"
  # The walk's own limit or the reader's (whichever the shell's timeout tool reaches first) ends it; both refuse.
case "$out" in *"did not finish within 2 seconds"* | *"the ACL reader (python3) did not finish"*) r=names-bound ;; *) r="[$out]" ;; esac
  eq "an ACL reader that never answers ends the run with the time it was given (exit $rc, non-zero)" "$r$([ "$rc" -ne 0 ] && echo nz)" names-boundnz
  eq "within a few seconds of the limit" "$([ $((r29_t1 - r29_t0)) -le 15 ] && echo quick || echo "slow: $((r29_t1 - r29_t0)) s")" quick
  eq "and nothing was started" "$(cat "$STUB_UP_LOG")" ""
  eq "and the reader it was waiting on is gone" "$(pgrep -fc 'sleep 31337' || true)" 0
  pkill -f 'sleep 31337' 2>/dev/null || true
else
  echo "FAIL  the slow python3 stub does not resolve"; FAILS=$((FAILS + 1))
fi
rm -rf "$STUB_DIR/slowpy" "$RUN_ROOT/env.keep"
reset_live; rm -rf "$RUN_DIR/deploy/.run" # the next cases make the state directory themselves

# A clone made by uid 1000 under umask 002 is 775 with a group of its own: it keeps working.
cat >"$STUB_DIR/getent" <<'GETENT'
#!/bin/sh
case "$1" in passwd) data="$STUB_GETENT_PASSWD" ;; group) data="$STUB_GETENT_GROUP" ;; *) exit 2 ;; esac
if [ -z "${2:-}" ]; then printf '%s\n' "$data"; exit 0; fi
out="$(printf '%s\n' "$data" | awk -F: -v k="$2" '$1 == k || $3 == k')"
[ -n "$out" ] || exit 2
printf '%s\n' "$out"
GETENT
chmod +x "$STUB_DIR/getent"
R27_UID="$(path_owner_mode "$RUN_DIR" | awk '{print $1}')"
R27_GID="$(path_group "$RUN_DIR")"
R27_PRIV_PW="own:x:$R27_UID:$R27_GID:::"
R27_SHARED_PW="$R27_PRIV_PW
mate:x:4244:$R27_GID:::"
chmod -R g+w "$RUN_DIR"
reset_live
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=2 STUB_GETENT_PASSWD="$R27_PRIV_PW" STUB_GETENT_GROUP="g:x:$R27_GID:" 2>&1)"; rc=$?
eq "a 775 checkout (664 files) whose group is the owner's own runs (exit $rc)" "$rc" 0
reset_live
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=2 STUB_GETENT_PASSWD="$R27_SHARED_PW" STUB_GETENT_GROUP="g:x:$R27_GID:" 2>&1)"; rc=$?
case "$out" in *"$RUN_DIR can be written by its group"*"another account has gid $R27_GID as its primary group"*"chmod -R go-w"*) r=refused ;; *) r="[$out]" ;; esac
eq "the same checkout, with another account in that group, is refused (exit $rc)" "$r$rc" refused1
reset_live
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=2 STUB_GETENT_PASSWD="$R27_PRIV_PW" STUB_GETENT_GROUP="g:x:$R27_GID:bob" 2>&1)"; rc=$?
case "$out" in *"lists a member other than"*) r=refused ;; *) r="[$out]" ;; esac
eq "or with a member listed in the group (exit $rc)" "$r$rc" refused1
rm -f "$STUB_DIR/getent"
chmod -R go-w "$RUN_DIR"
unset R27_UID R27_GID R27_PRIV_PW R27_SHARED_PW R28_MODE
reset_live

echo "== R27: a rename is never into a directory or over an entry, and no temporary file outlives a run [R27-2 R27-3]"
R27_T="$(mktemp -d)"
printf 'secret\n' >"$R27_T/tmp"
secret_rename_new "$R27_T/tmp" "$R27_T/dest"; rc=$?
eq "secret_rename_new puts the file in place where nothing is" "$rc:$(cat "$R27_T/dest" 2>/dev/null):$([ -e "$R27_T/tmp" ] && echo left || echo gone)" "0:secret:gone"
printf 'secret\n' >"$R27_T/tmp"; printf 'planted\n' >"$R27_T/dest"
secret_rename_new "$R27_T/tmp" "$R27_T/dest"; rc=$?
eq "an entry planted at the target is not replaced" "$rc:$(cat "$R27_T/dest")" "1:planted"
rm -f "$R27_T/dest"; mkdir "$R27_T/dest"
secret_rename_new "$R27_T/tmp" "$R27_T/dest"; rc=$?
eq "a directory planted at the target gets nothing moved into it" "$rc:$(ls -A "$R27_T/dest" | wc -l | tr -d ' ')" "1:0"
rmdir "$R27_T/dest"; mkdir "$R27_T/elsewhere"; ln -s "$R27_T/elsewhere" "$R27_T/dest"
secret_rename_new "$R27_T/tmp" "$R27_T/dest"; rc=$?
eq "nor does a link to a directory" "$rc:$(ls -A "$R27_T/elsewhere" | wc -l | tr -d ' ')" "1:0"
rm -f "$R27_T/dest" "$R27_T/tmp"
# A file system with no hard links: ln fails, the rename places the file, and a planted directory leaves nothing behind.
mkdir "$R27_T/noln"
printf '#!/bin/sh\nexit 1\n' >"$R27_T/noln/ln"; chmod +x "$R27_T/noln/ln"
mkdir "$R27_T/w"
(PATH="$R27_T/noln:$PATH"; secret_fs_probe() { return 0; }; secret_file_check() { return 0; }; secret_file_write "$R27_T/w/key" "abc" new) >/dev/null 2>&1; rc=$?
eq "where ln fails, secret_file_write renames the file in (exit $rc)" "$(cat "$R27_T/w/key" 2>/dev/null)$(ls -A "$R27_T/w" | wc -l | tr -d ' ')" "abc1"
rm -f "$R27_T/w/key"; mkdir "$R27_T/w/key"
out="$(PATH="$R27_T/noln:$PATH"; secret_fs_probe() { return 0; }; secret_file_check() { return 0; }; secret_file_write "$R27_T/w/key" "abc" new 2>&1)"; rc=$?
eq "a directory at the target is an error and no temporary file is left in it or beside it (exit $rc)" "$rc:$(ls -A "$R27_T/w/key" | wc -l | tr -d ' '):$(ls -A "$R27_T/w" | wc -l | tr -d ' ')" "1:0:1"
# A signal during a write leaves a temporary file that holds the whole secret.
mkdir -p "$R27_T/s/deploy"
printf 'partial\n' >"$R27_T/s/.secret-new.AbC123"; printf 'partial\n' >"$R27_T/s/deploy/.secret-new.xYz789"; printf 'keep\n' >"$R27_T/s/deploy/oauth-private.pem"
secret_tmp_sweep "$R27_T/s" "$R27_T/s/deploy" "$R27_T/missing"
eq "secret_tmp_sweep removes the leftovers and nothing else" "$(find "$R27_T/s" -type f | wc -l | tr -d ' '):$(cat "$R27_T/s/deploy/oauth-private.pem")" "1:keep"
# R28-S6: only the files of runs that are gone, and a removed temporary file is never recreated readable.
mkdir "$R27_T/s2"
sleep 60 & R28_LIVE=$!
R28_DEAD="$(sh -c 'echo $$')"
printf 'live\n' >"$R27_T/s2/.secret-new.$(secret_run_tag "$R28_LIVE").AAAAAA"
printf 'dead\n' >"$R27_T/s2/.secret-new.$R28_DEAD.proc_1.BBBBBB"
printf 'reused\n' >"$R27_T/s2/.secret-new.$R28_LIVE.proc_1.CCCCCC"
printf 'own\n' >"$R27_T/s2/.secret-new.$$.proc_1.DDDDDD"
printf 'older\n' >"$R27_T/s2/.secret-new.EEEEEE"
secret_tmp_sweep "$R27_T/s2"
eq "secret_tmp_sweep leaves the file of a run that still lives and removes a dead run's, a reused pid's, this run's and an older version's" "$(ls -A "$R27_T/s2" | sed 's/^\(\.secret-new\.[0-9]*\).*\(\.AAAAAA\)$/\1\2/' | tr '\n' ' ')" ".secret-new.$R28_LIVE.AAAAAA "
kill "$R28_LIVE" 2>/dev/null; wait "$R28_LIVE" 2>/dev/null
R28_WD="$PWD"
mkdir "$R27_T/w2" "$R27_T/stubwc"; chmod 755 "$R27_T/w2"
R28_WC="$(command -v wc)"
printf '#!/bin/sh\nif [ ! -e "%s/flag" ]; then : >"%s/flag"; sleep 3; fi\nexec %s "$@"\n' "$R27_T/stubwc" "$R27_T/stubwc" "$R28_WC" >"$R27_T/stubwc/wc"; chmod +x "$R27_T/stubwc/wc"
[ "$(PATH="$R27_T/stubwc:$PATH" command -v wc)" = "$R27_T/stubwc/wc" ] || { echo "FAIL  the wc stub does not resolve"; FAILS=$((FAILS + 1)); }
(umask 022; PATH="$R27_T/stubwc:$PATH" bash -c ". '$R28_WD/run-state.sh'; secret_file_write '$R27_T/w2/k' SECRET new; echo rc=\$?" >"$R27_T/w2.out" 2>&1) &
R28_WP=$!
sleep 1
R28_TMPS="$(ls -A "$R27_T/w2" | grep -c '^\.secret-new\.')"
secret_tmp_sweep "$R27_T/w2"
wait "$R28_WP"
eq "a write that is between its temporary file and its content is not swept by another run (the file exists: $R28_TMPS)" "$R28_TMPS:$(cat "$R27_T/w2.out" | tr '\n' ' '):$(path_owner_mode "$R27_T/w2/k" | awk '{print $2}'):$(cat "$R27_T/w2/k" 2>/dev/null)" "1:rc=0 :600:SECRET"
unset R28_LIVE R28_DEAD R28_WD R28_WC R28_WP R28_TMPS
rm -rf "$R27_T"; unset R27_T
printf 'cut\n' >"$RUN_DIR/.secret-new.LEFT1"; printf 'cut\n' >"$RUN_DIR/deploy/.secret-new.LEFT2"; printf 'cut\n' >"$RUN_DIR/deploy/.run/.secret-new.LEFT3"
reset_live
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=2 2>&1)"; rc=$?
eq "a run sweeps the leftovers of a killed one from the repo, deploy/ and the state directory (exit $rc)" "$(ls -A "$RUN_DIR" "$RUN_DIR/deploy" "$RUN_DIR/deploy/.run" | grep -c '^\.secret-new\.')" 0
reset_live

echo "== R27: the 0.0.0.0 guard and every deadline are measured on a clock that does not step [R27-S2]"
# bash derives \$SECONDS from the wall clock: a step back makes it negative, and a
# grace written as "until 0" then read as still open, so an orphan on 0.0.0.0 was skipped.
R27_UP="$(mktemp)"
printf '123.45 678.90\n' >"$R27_UP"
MONO_NOW=""; MONO_UPTIME_FILE="$R27_UP" mono_seconds
eq "mono_seconds reads whole seconds of the uptime" "$MONO_NOW" 123
SECONDS=-5; MONO_NOW=""; MONO_UPTIME_FILE="$R27_UP" mono_seconds
eq "and does not follow a \$SECONDS that stepped back" "$MONO_NOW" 123
printf 'garbage\n' >"$R27_UP"; SECONDS=7; MONO_NOW=""; MONO_BASE=""; MONO_UPTIME_FILE="$R27_UP" mono_seconds
eq "an uptime it cannot read falls back to \$SECONDS" "$MONO_NOW" 7
MONO_NOW=""; MONO_BASE=""; MONO_UPTIME_FILE=/nonexistent/uptime mono_seconds
eq "so does a host with no /proc/uptime" "$MONO_NOW" 7
printf '50.0 1.0\n' >"$R27_UP"; MONO_UPTIME_FILE="$R27_UP" mono_seconds; MONO_UPTIME_FILE=/nonexistent/uptime mono_seconds
eq "an uptime that stops reading after it read once is the end of time, not \$SECONDS (one scale per process)" "$([ "$MONO_NOW" -gt 1000000000000 ] && echo far || echo "[$MONO_NOW]")" far
MONO_BASE=""
r27_orphans() { # <uptime file text> <grace until or empty> ; the lines live_exposure_offenders names
  printf '%s\n' "$1" >"$R27_UP"
  ALL_SERVICES="web
db" LIVE_ORPHAN_GRACE_UNTIL="$2" MONO_UPTIME_FILE="$R27_UP" live_exposure_offenders 'ooo999 /p-old-1 running unless-stopped bridge "old" 0.0.0.0|4950/9000/tcp' ''
}
R27_WANT="ooo999 p-old-1 0.0.0.0:4950"
SECONDS=-5
eq "an orphan on 0.0.0.0 is named when there is no grace, with \$SECONDS negative (the stepped-back clock)" "$(r27_orphans '100.0 1.0' '')" "$R27_WANT"
eq "also at the first second of the host's uptime" "$(r27_orphans '0.5 1.0' '')" "$R27_WANT"
eq "an orphan inside the grace is skipped" "$(r27_orphans '100.0 1.0' 130)" ""
eq "inside the grace, whatever \$SECONDS says" "$(SECONDS=-1000; r27_orphans '100.0 1.0' 130)" ""
eq "an orphan is named when the grace has passed, whatever \$SECONDS says" "$(SECONDS=-1000; r27_orphans '131.0 1.0' 130)" "$R27_WANT"
eq "and at the very second it ends" "$(r27_orphans '130.0 1.0' 130)" "$R27_WANT"
SECONDS=-5
eq "without /proc/uptime an orphan is still named when there is no grace" "$(ALL_SERVICES=web LIVE_ORPHAN_GRACE_UNTIL="" MONO_UPTIME_FILE=/nonexistent/uptime live_exposure_offenders 'ooo999 /p-old-1 running unless-stopped bridge "old" 0.0.0.0|4950/9000/tcp' '')" "$R27_WANT"
eq "a grace that is not a number does not skip an orphan" "$(r27_orphans '100.0 1.0' soon)" "$R27_WANT"
eq "a one-off container is named inside the grace" "$(ALL_SERVICES=web LIVE_ORPHAN_GRACE_UNTIL=999999 MONO_UPTIME_FILE="$R27_UP" live_exposure_offenders 'ooo999 /p-run-1 running no bridge "old" oneoff 0.0.0.0|4950/9000/tcp' '')" "ooo999 p-run-1 0.0.0.0:4950"
SECONDS=0
# The second look after a stop has no grace: the state is "none", not a number a clock can fall below.
live_stop_pass() { :; }
live_exposure_find() { :; }
LIVE_ORPHAN_GRACE_UNTIL=999999
live_stop_offenders aaa111
eq "live_stop_offenders clears the grace before it looks again" "[${LIVE_ORPHAN_GRACE_UNTIL-unset}]" "[]"
unset -f live_stop_pass live_exposure_find
. ./edge-probe.sh
R27_SECS="$(cat run.sh run-supervisor.sh run-state.sh stack-config.sh edge-probe.sh | grep -v '^[[:space:]]*#' | grep -c 'SECONDS')"
eq "no deadline in deploy/ reads \$SECONDS but mono_seconds (its fallback)" "$R27_SECS" 1
rm -f "$R27_UP"
unset R27_UP R27_WANT R27_SECS MONO_NOW MONO_BASE MONO_UPTIME_FILE

echo "== [R32-P1] --stop while run.sh -d is still starting stops the containers, or says they run"
r32_starting() { # [VAR=value ...]: run.sh -d whose `up` still waits, containers running
  reset_live; : >"$STUB_UP_LOG"; rm -f "$STUB_DIR/up.pid"
  run_sup STUB_MODE=loopback STUB_DETACHED_SECS=60 "$@" -- -d >"$STUB_DIR/sig.out" 2>&1 &
  sig_pid=$!
  wait_for_sup; wait_for_file "$STUB_DIR/up.pid"; sleep 1
}
r32_stop() { out="$(run_stub "$@" -- timeout 90 bash deploy/run.sh --stop 2>&1)"; rc=$?; }
r32_says() { case "$out" in *"$1"*) r=says ;; *) r="[$out]" ;; esac; }
r32_starting
r32_stop; wait "$sig_pid" 2>/dev/null
r32_says "[run] stopped (done " # the number is up's own: 130 from compose, 143 from the stand-in
eq "a stop during a detached start-up exits 0 and says stopped" "$rc:$r" 0:says
eq "and the containers are stopped" "$(state_of aaa111) $(state_of bbb222)" "exited exited"
eq "with a compose stop of the project" "$(log_count '^STOPPED$')" 1
r32_starting STUB_PROJECT_STOP_FAILS=1
r32_stop STUB_STOP_FAILS=1; wait "$sig_pid" 2>/dev/null
r32_says "docker compose -p p stop"
eq "a stop whose compose stop and docker stop fail exits 1 and names the command" "$rc:$r" 1:says
r32_stop STUB_STOP_FAILS=1
eq "and the next --stop that cannot either does too" "$rc" 1
: >"$STUB_DIR/live.txt"; r32_stop
eq "until nothing runs" "$rc" 0
r32_starting STUB_STOP_KEEPS=1
r32_stop; wait "$sig_pid" 2>/dev/null
eq "containers a compose stop leaves running are stopped by --stop" "$rc:$(state_of aaa111) $(state_of bbb222)" "0:exited exited"
r32_starting STUB_STOP_KEEPS=1
r32_stop STUB_STOP_FAILS=1; wait "$sig_pid" 2>/dev/null
r32_says "containers of project p still run"
eq "containers still running after the stop: --stop exits 1 and says so" "$rc:$r" 1:says
case "$out" in *"stopped (done"*) r="[said stopped]" ;; *) r=honest ;; esac
eq "and does not say stopped" "$r" honest

reset_live; : >"$STUB_UP_LOG"
run_sup STUB_MODE=probe RUN_PROBE_WAIT=30 -- -d >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
wait_for_sup; wait_for_file "$STUB_UP_LOG"; sleep 3 # `up -d` has returned: the supervisor waits for the probe
r32_stop; wait "$sig_pid" 2>/dev/null
r32_says "[run] stopped (done 130)"
eq "a stop while the supervisor waits for the edge probe exits 0 and says stopped" "$rc:$r" 0:says
eq "and those containers are stopped too" "$(state_of aaa111) $(state_of bbb222)" "exited exited"
reset_live

echo "== [R32-1] the owed stop names the project that was to be stopped"
r32_killed() { # an attached run whose run.sh and supervisor are both killed, with no project record
  reset_live; : >"$STUB_UP_LOG"; rm -f "$STUB_DIR/up.pid" "$STATE/stop-pending"
  run_sup STUB_MODE=loopback STUB_UP_SECS=60 >"$STUB_DIR/sig.out" 2>&1 &
  sig_pid=$!
  wait_for_sup; wait_for_file "$STUB_DIR/up.pid"; sleep 1
  kill -KILL "$sig_pid" "$(lock_sup_pid)"; wait "$sig_pid" 2>/dev/null
  rm -f "$STATE/project"
}
r32_killed
r32_stop STUB_MODE=loopback COMPOSE_PROJECT_NAME= STUB_PROJECT_STOP_FAILS=1 STUB_STOP_FAILS=1
eq "a recovery whose stop fails, without a record or the project name in the shell: exits 1" "$rc" 1
eq "the marker holds the trusted config's name" "$(cat "$STATE/stop-pending" 2>/dev/null)" p
reset_live
r32_stop COMPOSE_PROJECT_NAME= STUB_STOP_FAILS=1
r32_says "docker compose -p p stop"
eq "so the next --stop names it while it cannot be stopped" "$rc:$r" 1:says
r32_stop COMPOSE_PROJECT_NAME=
eq "and stops it, not the shell's project, when it can" "$rc:$(state_of aaa111) $(state_of bbb222)" "0:exited exited"
r32_killed
chmod 644 "$STATE/config.yml"
r32_stop STUB_MODE=loopback COMPOSE_PROJECT_NAME=
r32_says "is a guess"
eq "an untrusted config and no record: the recovery says the name is a guess" "$rc:$r" 1:says
r32_stop COMPOSE_PROJECT_NAME=
r32_says "names none"
eq "and the next --stop refuses instead of judging a guessed project" "$rc:$r" 1:says
rm -f "$STATE/stop-pending" "$STATE/config.yml"
r32_killed
rm -f "$STATE/config.yml"
r32_stop STUB_MODE=loopback COMPOSE_PROJECT_NAME=
r32_says "that name is a guess"
eq "a missing config and no record: the recovery does not report the guessed project as the stop" "$rc:$r" 1:says
r32_stop COMPOSE_PROJECT_NAME=
r32_says "names none"
eq "and the next --stop refuses" "$rc:$r" 1:says
rm -f "$STATE/stop-pending"

echo "== [R32-S2] compose's words reach the terminal without control characters"
r32_clean() { case "$out" in *$'\033'* | *$'\302\233'*) r=unsafe ;; *"$1"*) r=safe ;; *) r="[$out]" ;; esac; }
r32_killed
r32_stop STUB_MODE=loopback STUB_STOP_SAYS=1
r32_clean "stop says"
eq "the stop output of a recovery" "$r" safe
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"; : >"$STUB_UP_LOG"
out="$(run_sup STUB_MODE=loopback STUB_STOP_SAYS=1 RUN_ORPHAN_GRACE=0 -- -d 2>&1)"
r32_clean "stop says"
eq "the stop output of the live exposure check" "$r" safe
reset_live
out="$(run_sup STUB_MODE=loopback STUB_UP_SAYS=1 2>&1)"
r32_clean "[up] up says"
eq "the last lines of up.log, C1 included" "$r" safe
out="$(failure_note 1 $'a\033\302\233b')"
r32_clean "exit status 1: a?"
eq "docker's message in a failure note" "$r" safe
reset_live

echo "== [R33] a stop reaches the supervisor when its signal is lost, and run.sh never ends 0 after one"
cp -p "$RUN_DIR/deploy/run-supervisor.sh" "$RUN_ROOT/sup.bak"
cp -p "$RUN_DIR/deploy/run-state.sh" "$RUN_ROOT/state.bak"
r33_copy() { # <sed expression>...: the supervisor of the next run, from the shipped one
  local e
  local -a args=()
  for e in "$@"; do args+=(-e "$e"); done
  sed "${args[@]}" "$RUN_ROOT/sup.bak" >"$RUN_DIR/deploy/run-supervisor.sh"
}
# The trap misses the first TERM, or every TERM.
r33_first="s|^trap stop_up TERM\$|trap 'if [ -n \"\${R33_LOST:-}\" ]; then stop_up; fi; R33_LOST=1' TERM|"
r33_all='s|^trap stop_up TERM$|trap : TERM|'
r33_quick() { eq "$1" "$([ "$(watch_secs)" -lt 6 ] && echo yes || echo "no ($(watch_secs) s)")" yes; }
r33_copy "$r33_first"
eq "the test's supervisor misses its first signal" "$(grep -c 'R33_LOST=1' "$RUN_DIR/deploy/run-supervisor.sh")" 1
r33_attached() {
  reset_live; : >"$STUB_UP_LOG"; rm -f "$STUB_DIR/up.pid"
  run_sup STUB_MODE=loopback STUB_UP_SECS=30 >"$STUB_DIR/sig.out" 2>&1 &
  sig_pid=$!
  wait_for_sup; wait_for_file "$STUB_DIR/up.pid"; sleep 1
}
r33_attached
watch_start; kill -TERM "$sig_pid"; wait "$sig_pid" 2>/dev/null; rc=$?
r33_quick "TERM to run.sh, the forwarded signal lost: the run ends within seconds"
eq "run.sh does not exit 0" "$([ "$rc" -ne 0 ] && echo yes || echo "no ($rc)")" yes
eq "and the containers are stopped" "$(state_of aaa111) $(state_of bbb222)" "exited exited"
r33_attached
watch_start; r32_stop; wait "$sig_pid" 2>/dev/null
r33_quick "--stop, its signal lost: ends within seconds"
r32_says "[run] stopped (done "
eq "and says stopped" "$rc:$r" 0:says
eq "with the containers stopped" "$(state_of aaa111) $(state_of bbb222)" "exited exited"
# `up -d` returns 0 after the stop was asked for: no signal reaches it or the trap.
r33_detached() {
  reset_live; : >"$STUB_UP_LOG"; rm -f "$STUB_DIR/up.pid"
  # A container was recreated, so this cancelled update stops everything.
  rm -f "$STUB_DIR"/started.*
  run_sup STUB_MODE=loopback STUB_DETACHED_SECS=4 STUB_UP_CHANGES=1 -- -d >"$STUB_DIR/sig.out" 2>&1 &
  sig_pid=$!
  wait_for_sup; wait_for_file "$STUB_DIR/up.pid"; sleep 1
  kill -TERM "$sig_pid"; wait "$sig_pid" 2>/dev/null; rc=$?
  out="$(cat "$STUB_DIR/sig.out")"
}
r33_copy "$r33_all" '/^signal_up() {/a return 0'
r33_detached
eq "up -d returns 0 after a stop was asked for: run.sh does not" "$rc" 130
eq "and the containers are stopped" "$(state_of aaa111) $(state_of bbb222)" "exited exited"
# [R34-5] The update ends before the supervisor learns of the cancel: there is nothing left to
# cancel, and run.sh says that the new version is up instead of an error.
r33_copy "$r33_all" '/^stop_poll() {$/a return 0'
r33_detached
r32_says "the update had already finished before it could be cancelled: the new version is up"
eq "a cancel that comes after the update finished: exit 130, said" "$rc:$r" 130:says
eq "and the new version runs" "$(state_of aaa111) $(state_of bbb222)" "running running"
case "$out" in *"[run] stopped"*) r=says-stopped ;; *) r=silent ;; esac
eq "and it does not say stopped" "$r" silent
cp -p "$RUN_ROOT/sup.bak" "$RUN_DIR/deploy/run-supervisor.sh"
# A signal that spoils what follow_supervisor returns: the status file decides.
sed 's|return "$STATUS_RC"|return 0|' "$RUN_ROOT/state.bak" >"$RUN_DIR/deploy/run-state.sh"
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"; : >"$STUB_UP_LOG"
out="$(run_sup STUB_MODE=loopback RUN_ORPHAN_GRACE=0 -- -d 2>&1)"; rc=$?
eq "a refused run whose follow returns 0: run.sh still exits 1" "$rc" 1
cp -p "$RUN_ROOT/state.bak" "$RUN_DIR/deploy/run-state.sh"
reset_live
# A signal during nap's read can lose its timeout, so run.sh's handler ends the read.
r="$(timeout 40 bash -c '
  . "$1/run-state.sh"
  eval "$(grep "^on_signal()" "$1/run.sh")"
  STOP_WANTED=0; NAP_FD_OK=""; nap 0.1
  trap on_signal TERM
  (sleep 1; kill -TERM $$) &
  SECONDS=0; nap 30
  [ "$SECONDS" -lt 5 ] && echo woken || echo "after $SECONDS s"
' _ "$RUN_DIR/deploy" 2>&1)"
eq "a stop ends the nap under way, whatever its timeout" "$r" woken
if [ -r /proc/self/stat ]; then
  r="$( (set -x; proc_alive $$) 2>&1)"
  case "$r" in *"cat /proc/"*) r=forks ;; *proc_alive*) r=builtin ;; esac
  eq "proc_alive reads /proc without a command substitution" "$r" builtin
fi

echo "== [R33-1 R33-S1] a supervisor whose watch ended early still obeys a stop and still checks what listens"
# The first look that finds $STATE_DIR/blind says `up` is gone, wrongly (bash dropping the watch loop
# ends it the same way).
r33_blind='/^up_running() {$/a if [[ "${FUNCNAME[1]}" != watch_nap \&\& -e "$STATE_DIR/blind" ]]; then rm -f "$STATE_DIR/blind"; return 1; fi'
# proc_start fails while $STATE_DIR/noproc is there (a fork that failed).
r33_noproc='/^\. "\$REPO_DIR\/deploy\/run-state.sh"$/a eval "real_$(declare -f proc_start)"; proc_start() { [[ ! -e "$STATE_DIR/noproc" ]] || return 1; real_proc_start "$@"; }'
r33_gone() { local i; for ((i = 0; i < $2; i++)); do proc_alive "$1" || { echo gone; return; }; sleep 0.5; done; echo alive; } # <pid> <half seconds>
r33_lose_watch() { # <flag file>: a running attached run whose watch then meets it
  r33_attached
  sup_pid="$(lock_sup_pid)"; up_pid="$(cat "$STUB_DIR/up.pid")"
  : >"$STATE/$1"; sleep 2.5
}
r33_end() { kill -KILL "$sup_pid" "$up_pid" "$sig_pid" 2>/dev/null; wait "$sig_pid" 2>/dev/null; rm -rf "$STATE/blind" "$STATE/noproc" "$STATE/lock" "$STATE/status"; }
for r33_case in blind noproc; do
  if [ "$r33_case" = blind ]; then r33_copy "$r33_blind"; else r33_copy "$r33_noproc"; fi
  r33_lose_watch "$r33_case"
  watch_start; r32_stop RUN_STOP_WAIT=15
  r32_says "[run] stopped (done "
  eq "$r33_case: --stop still stops a supervisor whose watch ended" "$rc:$r" 0:says
  eq "$r33_case: and the containers are stopped" "$(state_of aaa111) $(state_of bbb222)" "exited exited"
  r33_end
  r33_lose_watch "$r33_case"
  kill -TERM "$sup_pid"
  eq "$r33_case: SIGTERM by hand at the supervisor still stops it" "$(r33_gone "$sup_pid" 30)" gone
  eq "$r33_case: and the containers" "$(state_of aaa111) $(state_of bbb222)" "exited exited"
  r33_end
  r33_lose_watch "$r33_case"
  set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"
  eq "$r33_case: a port opened beyond loopback later is still found" "$(r33_gone "$sup_pid" 30)" gone
  eq "$r33_case: and its container stopped" "$(log_count '^STOP aaa111$')" 1
  r33_end
done
# Every look says `up` is gone, while it runs: nothing waits for it unwatched.
r33_copy '/^up_running() {$/a if [[ "${FUNCNAME[1]}" != watch_nap \&\& -e "$STATE_DIR/blind" ]]; then read -r n <"$STATE_DIR/blind"; echo $((n + 1)) >"$STATE_DIR/blind"; [[ "$n" -ge 2 ]] || return 1; fi'
r33_attached
sup_pid="$(lock_sup_pid)"; up_pid="$(cat "$STUB_DIR/up.pid")"
echo 0 >"$STATE/blind"
eq "a watch that ends twice on an up that runs: the supervisor ends" "$(r33_gone "$sup_pid" 30)" gone
eq "and ends that up" "$(r33_gone "$up_pid" 10)" gone
wait "$sig_pid" 2>/dev/null; rc=$?
eq "and run.sh exits 1" "$rc" 1
r33_end
cp -p "$RUN_ROOT/sup.bak" "$RUN_DIR/deploy/run-supervisor.sh"
reset_live

echo "== [R33-2] a cancelled update (run.sh -d) keeps the running version when no container changed"
r33u_start() { # [VAR=value ...]: run.sh -d whose `up` still builds
  : >"$STUB_UP_LOG"; rm -f "$STUB_DIR/up.pid" "$STUB_DIR/events.txt" "$STUB_DIR"/started.*
  run_sup STUB_MODE=loopback STUB_DETACHED_SECS=60 "$@" -- -d >"$STUB_DIR/sig.out" 2>&1 &
  sig_pid=$!
  wait_for_sup; wait_for_file "$STUB_DIR/up.pid"; sleep 1.5
}
r33u_cancel() { kill -TERM "$sig_pid"; wait "$sig_pid" 2>/dev/null; rc=$?; out="$(cat "$STUB_DIR/sig.out")"; }
r33u_kept() { # <name>
  eq "$1: exit 130" "$rc" 130
  eq "$1: the containers still run" "$(state_of aaa111) $(state_of bbb222)" "running running"
  eq "$1: no compose stop ran" "$(log_count '^STOPPED$')" 0
  r32_says "THE PREVIOUS VERSION IS STILL RUNNING. To stop it: docker compose -p p stop"
  eq "$1: and run.sh says so" "$r" says
}
r33u_stopped() { # <name> <words>
  eq "$1: exit with the status of up, ended by the cancel" "$rc" 143 # 130 from compose, 143 from the stand-in
  eq "$1: the containers are stopped" "$(state_of aaa111) $(state_of bbb222)" "exited exited"
  r32_says "$2"
  eq "$1: and run.sh says why" "$r" says
}
reset_live; r33u_start; r33u_cancel
r33u_kept "cancel during the build"
eq "the status is done 130" "$(status_rc)" "done 130"
reset_live; r33u_start; kill -INT "$sig_pid" 2>/dev/null; kill -HUP "$sig_pid"; wait "$sig_pid" 2>/dev/null; rc=$?; out="$(cat "$STUB_DIR/sig.out")"
r33u_kept "a hangup cancels the same way"
reset_live; r33u_start STUB_UP_CHANGES=1; r33u_cancel
r33u_stopped "a container was recreated" "had changed"
reset_live; r33u_start; echo "200 kill p-web-1" >>"$STUB_DIR/events.txt"; r33u_cancel
r33u_stopped "a stop is under way (same id and start time, a kill event)" "kill p-web-1"
reset_live; : >"$STUB_UP_LOG"; rm -f "$STUB_DIR/up.pid" "$STUB_DIR"/started.*
echo "100 start p-web-1" >"$STUB_DIR/events.txt" # the daemon remembers the run before this one
run_sup STUB_MODE=loopback STUB_DETACHED_SECS=60 -- -d >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
wait_for_sup; wait_for_file "$STUB_DIR/up.pid"; sleep 1.5; r33u_cancel
r33u_kept "events older than this update are not its changes"
reset_live; r33u_start STUB_INFO_FAILS=1; r33u_cancel
r33u_stopped "docker cannot tell what ran before" "cannot be decided"
set_live exited unless-stopped p_default "127.0.0.1|4944/8080/tcp"; sed -i 's/ running / exited /' "$STUB_DIR/live.txt"
r33u_start; r33u_cancel
eq "a first start, nothing running before: the project is stopped" "$rc:$(log_count '^STOPPED$')" 143:1
r32_says "nothing of project p was running before it"
eq "and run.sh says so" "$r" says
reset_live; r33u_start; sup_pid="$(lock_sup_pid)"
kill -TERM "$sup_pid"; wait "$sig_pid" 2>/dev/null; rc=$?
eq "SIGTERM by hand at the supervisor of run.sh -d stops everything" "$rc:$(state_of aaa111) $(state_of bbb222)" "143:exited exited"
reset_live; r33u_start; r32_stop; wait "$sig_pid" 2>/dev/null
eq "--stop during an update stops everything, changed or not" "$rc:$(state_of aaa111) $(state_of bbb222)" "0:exited exited"
reset_live; r33u_start STUB_UP_STRAGGLER=3 RUN_UP_STOP_WAIT=8; r33u_cancel
r33u_stopped "a process of up that outlives the CLI changes a container" "had changed"
reset_live; r33u_start STUB_UP_STRAGGLER=60 RUN_UP_STOP_WAIT=2; straggler="$(cat "$STUB_DIR/straggler.pid")"; r33u_cancel
r33u_kept "a process of up that will not end is killed first"
eq "it is gone" "$(r33_gone "$straggler" 4)" gone
# Cancelled before `up` started (the daemon is slow to say what runs).
reset_live; : >"$STUB_UP_LOG"
run_sup STUB_MODE=loopback STUB_INFO_SLEEP=4 -- -d >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
wait_for_sup; sleep 1; r33u_cancel
r32_says "cancelled before docker compose up started: it changed no container"
eq "a cancel before up: exit 130, said" "$rc:$r" 130:says
eq "up never ran and nothing was stopped" "$(cat "$STUB_UP_LOG")" ""
# What runs is kept only while it passes the exposure check: the update is done, the probe waits.
reset_live; : >"$STUB_UP_LOG"; rm -f "$STUB_DIR"/started.* "$STUB_DIR/events.txt"
run_sup STUB_MODE=probe RUN_PROBE_WAIT=30 -- -d >"$STUB_DIR/sig.out" 2>&1 &
sig_pid=$!
wait_for_sup; wait_for_file "$STUB_UP_LOG"; sleep 3
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"
r33u_cancel
eq "a kept site that fails the exposure check is stopped: exit 1" "$rc" 1
eq "the offender is stopped" "$(log_count '^STOP aaa111$')" 1
reset_live
r="$(for a in -d --detach --detach=true --detach=1 --wait --wait=1 -Vd -dy -dt -dt30 -d=true -d=1; do up_detached "$a" || echo "missed $a"; done; for a in "" --detach=false --wait=0 -d=false -d=0 -V --no-deps web --dry-run -t30; do ! up_detached $a || echo "wrong $a"; done)"
eq "up_detached knows the detached forms and no other" "$r" ""

echo "== [R33-3 N1] recovery does not say stopped while a container runs, and names what to stop"
r32_killed
r32_stop STUB_MODE=loopback STUB_STOP_KEEPS=1 STUB_STOP_FAILS=1
r32_says "Stop them with: docker stop p-web-1 p-db-1"
eq "a recovery whose stop leaves containers running: exit 1, naming them" "$rc:$r" 1:says
case "$out" in *"the project is judged and stopped"*) r="[said stopped]" ;; *) r=honest ;; esac
eq "and does not say stopped" "$r" honest
r32_stop STUB_STOP_FAILS=1
r32_says "Stop them with: docker stop p-web-1 p-db-1"
eq "the next --stop that cannot stop them says so too, with the same advice" "$rc:$r" 1:says
r32_stop
eq "and the next that can does" "$rc:$(state_of aaa111) $(state_of bbb222)" "0:exited exited"
eq "and nothing is owed any more" "$([ -e "$STATE/stop-pending" ] && echo owed || echo none)" none

echo "== --stop always stops the site, whatever started it"
r35_stopped() { # <name>
  eq "$1: exit 0, the containers are stopped" "$rc:$(state_of aaa111) $(state_of bbb222)" "0:exited exited"
  r32_says "[run] stopped: no container of project p runs"
  eq "$1: and it says so" "$r" says
}
reset_live; r32_stop
r35_stopped "no run, containers up"
reset_live; r33u_start; r33u_cancel; r32_stop
r35_stopped "after a cancelled update that kept the site"
reset_live; r32_stop RUN_STATE_DIR="$RUN_ROOT/no-such-state"
r35_stopped "no state directory"
eq "no state directory: and none is made" "$([ -e "$RUN_ROOT/no-such-state" ] && echo made || echo none)" none
reset_live; r32_stop STUB_MUTATE='s["proxy"]["privileged"] = True'
r35_stopped "a configuration that is refused"
reset_live; r32_stop STUB_STOP_FAILS=1
r32_says "still run, docker stop failed"
eq "docker cannot stop them: exit 1, said" "$rc:$r" 1:says
reset_live; r32_stop STUB_FOREIGN=bbb222
r32_says "containers of project p still run that were not started from $RUN_DIR"
eq "a container of the same project name from another directory is left alone and named: exit 1" "$rc:$r:$(state_of aaa111) $(state_of bbb222)" "1:says:exited running"
mkdir -m 777 "$RUN_ROOT/open-state"; chmod 777 "$RUN_ROOT/open-state"
reset_live; r32_stop RUN_STATE_DIR="$RUN_ROOT/open-state"
eq "a refused state directory: the site is stopped, exit 1" "$rc:$(state_of aaa111) $(state_of bbb222)" "1:exited exited"
rm -rf "$RUN_ROOT/open-state"

echo "== [R34-1] containers an ended up created and never started"
r35_created() { reset_live; printf 'ccc333 /p-web-2 created unless-stopped p_default web net:p_default\n' >>"$STUB_DIR/live.txt"; }
r35_created; : >"$STUB_UP_LOG"
run_with_mode loopback
eq "they are removed before up, and nothing else is" "$rc:$(grep -E '^(RM|UP-RAN)' "$STUB_UP_LOG" | cut -d' ' -f1,2 | tr '\n' ' ')" "0:RM ccc333 UP-RAN compose "
r35_created; r33u_start; printf 'ddd444 /p-db-2 created unless-stopped p_default db net:p_default\n' >>"$STUB_DIR/live.txt"; r33u_cancel
eq "a cancel that stops the project removes the half-made container" "$(log_count '^STOPPED$'):$(state_of ddd444)" "1:"
reset_live; : >"$STUB_UP_LOG"
out="$(run_sup STUB_MODE=loopback STUB_UP_UNSTARTED=1 -- -d 2>&1)"; rc=$?
r32_says "was never started"
eq "an up that returns 0 with a container not started: exit 1, said" "$rc:$r" 1:says
reset_live

echo "== [R34-3 R34-5] what a cancel says is what docker says"
r35_early() { # [VAR=value ...]: a cancel before up
  : >"$STUB_UP_LOG"
  run_sup STUB_MODE=loopback STUB_INFO_SLEEP=4 "$@" -- -d >"$STUB_DIR/sig.out" 2>&1 &
  sig_pid=$!
  wait_for_sup; sleep 1; r33u_cancel
}
reset_live; r35_early; r32_says "it changed no container, and what was running still runs"
eq "a cancel before up, site up" "$rc:$r" 130:says
: >"$STUB_DIR/live.txt"; r35_early; r32_says "it changed no container, and nothing of project p is running"
eq "a cancel before up, nothing running" "$rc:$r" 130:says
set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"; r35_early
eq "[N1] a cancel before up still stops a site open beyond loopback" "$rc:$(log_count '^STOP aaa111$')" 1:1
reset_live

echo "== [R34-2] a changed Caddyfile changes a setting of the proxy, so compose replaces it"
r35_sum() { # the checksum run.sh hands to compose
  sed 's|^case "\$\*" in$|echo "${CADDYFILE_SUM-unset} ${CADDY_HOST_IP2-unset}" >>"$STUB_DIR/sums"; &|' "$STUB_DIR/docker" >"$STUB_DIR/docker.new"
  cp -p "$STUB_DIR/docker" "$STUB_DIR/docker.bak"; cat "$STUB_DIR/docker.new" >"$STUB_DIR/docker"; rm -f "$STUB_DIR/sums"
  ( run_stub STUB_MODE=loopback "$@" -- bash deploy/run.sh --stop ) >/dev/null 2>&1
  cat "$STUB_DIR/docker.bak" >"$STUB_DIR/docker"
  sort -u "$STUB_DIR/sums"
}
printf 'one\n' >"$RUN_DIR/deploy/Caddyfile"
r35_got="$(r35_sum CADDY_HOST_IP=127.0.0.1)"
eq "the checksum of the file is exported" "${r35_got%% *}" "$(openssl dgst -sha256 "$RUN_DIR/deploy/Caddyfile" | sed 's/^.*[ =]//')"
printf 'two\n' >"$RUN_DIR/deploy/Caddyfile"
r35_new="$(r35_sum CADDY_HOST_IP=127.0.0.1)"
eq "and another text gives another one" "$([ "$r35_new" != "$r35_got" ] && echo differs)" differs
: >"$RUN_DIR/deploy/Caddyfile"

echo "== [R34-S1] Caddy is on both loopback addresses, and a port someone else holds is refused"
r35_want=unset; ! grep -q '^00000000000000000000000000000001 ' /proc/net/if_inet6 2>/dev/null || r35_want=::1
eq "::1 is added by default, where the host has it" "$(r35_sum | cut -d' ' -f2)" "$r35_want"
eq "not with a CADDY_HOST_IP in the shell" "$(r35_sum CADDY_HOST_IP=127.0.0.1 | cut -d' ' -f2)" unset
cp -p "$RUN_DIR/.env" "$RUN_ROOT/env.bak"; printf 'CADDY_HOST_IP=127.0.0.1\n' >>"$RUN_DIR/.env"
eq "nor with one in .env" "$(r35_sum | cut -d' ' -f2)" unset
cp -p "$RUN_ROOT/env.bak" "$RUN_DIR/.env"
if command -v python3 >/dev/null 2>&1; then
  python3 -I -c 'import socket, time
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(5)
print(s.getsockname()[1], flush=True); time.sleep(120)' >"$STUB_DIR/held" &
  r35_holder=$!
  for ((i = 0; i < 50; i++)); do [ -s "$STUB_DIR/held" ] && break; sleep 0.1; done
  r35_port="$(cat "$STUB_DIR/held")"
  cp "$STUB_DIR/loopback.yml" "$STUB_DIR/loopback.bak"
  sed -i "s/published: \"8080\"/published: \"$r35_port\"/" "$STUB_DIR/loopback.yml"
  reset_live; run_with_mode loopback
  r32_says "another program already listens on 127.0.0.1:$r35_port"
  eq "a port another program holds: exit 1, said, before up" "$rc:$r:$(cat "$STUB_UP_LOG")" "1:says:"
  r35_gate() { ( dk() { echo "$R35_PORTS"; }; CADDY_PUBLISHED_PAIRS="127.0.0.1 $r35_port" port_taken_gate p >/dev/null 2>&1; echo $? ); }
  eq "the running Caddy of this project is not another program" "$(R35_PORTS="127.0.0.1:$r35_port->8080/tcp" r35_gate)" 0
  eq "one published on the other address only does not count" "$(R35_PORTS="[::1]:$r35_port->8080/tcp" r35_gate)" 1
  cp "$STUB_DIR/loopback.bak" "$STUB_DIR/loopback.yml"
  kill "$r35_holder" 2>/dev/null; wait "$r35_holder" 2>/dev/null
else
  echo "SKIP  a port another program holds (no python3)"
fi

echo "== a client secret both servers would refuse is refused before anything changes"
cp "$STUB_DIR/loopback.yml" "$STUB_DIR/loopback.bak"
r35_secret() { # <secret>
  awk -v s="$1" '{ print } /^      REQUIRE_NOEXEC_ATTACHMENTS/ { print "      MCP_CLIENT_SECRET: " s }' "$STUB_DIR/loopback.bak" >"$STUB_DIR/loopback.yml"
  reset_live; run_with_mode loopback
}
r35_secret 0123456789abcdefghijklmnopqrstu
r32_says "MCP_CLIENT_SECRET is shorter than 32 characters"
eq "31 characters: exit 1, said, before up" "$rc:$r:$(cat "$STUB_UP_LOG")" "1:says:"
case "$out" in *0123456789abcdefghij*) r=printed ;; *) r=not-printed ;; esac
eq "and the secret is not printed" "$r" not-printed
r35_secret 0123456789abcdefghijklmnopqrstuv
eq "32 characters pass" "$rc" 0
cp "$STUB_DIR/loopback.bak" "$STUB_DIR/loopback.yml"
reset_live

echo "== [R33 N3] what compose says while it stops a cancelled or stopped run has no control characters"
r32_starting STUB_STOP_SAYS=1
r32_stop; wait "$sig_pid" 2>/dev/null
out="$(cat "$STUB_DIR/sig.out")"
r32_clean "stop says"
eq "the compose stop of a stop request" "$r" safe
reset_live

echo "== [R33-S2] a public address on this machine, on a port Caddy is not published on, is named"
r33p() { CADDY_PUBLISHED_PAIRS="$3" loopback_port_problem "$1" "$2"; } # <origin> <skip reason> <pairs>
for o in http://localhost:8080 http://127.0.0.1:8080/ "http://[::1]:8080"; do
  case "$(r33p "$o" "$(probe_skip_reason "$o")" "127.0.0.1 9090")" in *"at port 8080, but Caddy is published on port 9090"*) r=warns ;; *) r=silent ;; esac
  eq "$o with Caddy on 9090 warns" "$r" warns
  case "$o" in *"[::1]"*) r33_at="::1 8080" ;; *) r33_at="127.0.0.1 8080" ;; esac
  eq "$o with Caddy there does not" "$(r33p "$o" "$(probe_skip_reason "$o")" "$r33_at")" ""
done
for r33_at in "http://[::1]:8080|127.0.0.1 8080" "http://127.0.0.1:8080|::1 8080" "http://127.5.6.7:8080|127.0.0.1 8080"; do
  o="${r33_at%%|*}"
  case "$(r33p "$o" "$(probe_skip_reason "$o")" "${r33_at#*|}")" in *"at port 8080, but Caddy is published on "*" only."*) r=warns ;; *) r=silent ;; esac
  eq "$o with Caddy on ${r33_at#*|}, another address, warns" "$r" warns
done
# [R34-S2] A name is asked at 127.0.0.1 too: Caddy on another address only does not cover it.
for r33_at in "127.5.6.7 8080" "::1 8080"; do
  case "$(r33p http://localhost:8080 "$(probe_skip_reason http://localhost:8080)" "$r33_at")" in *"Caddy is published on "*" only."*) r=warns ;; *) r=silent ;; esac
  eq "localhost with Caddy on $r33_at only warns" "$r" warns
done
eq "localhost with Caddy on both loopback addresses does not" "$(r33p http://localhost:8080 "$(probe_skip_reason http://localhost:8080)" "::1 8080
127.0.0.1 8080")" ""
eq "an address Caddy covers with every interface does not warn" "$(r33p http://127.0.0.1:8080 "$(probe_skip_reason http://127.0.0.1:8080)" "0.0.0.0 8080")$(r33p "http://[::1]:8080" "$(probe_skip_reason "http://[::1]:8080")" "* 8080")" ""
case "$(r33p https://localhost "$(probe_skip_reason https://localhost)" "127.0.0.1 8080")" in *"at port 443"*) r=warns ;; *) r=silent ;; esac
eq "https with no port is port 443" "$r" warns
eq "an edge address is left alone" "$(r33p https://edge.example.test "" "127.0.0.1 9090")" ""
sed 's/published: "8080"/published: "9090"/; s/^      TRUSTED_PROXY_IPS: 10.89.0.254$/      TRUSTED_PROXY_IPS: 10.89.0.254\n      OAUTH_ISSUER: http:\/\/localhost:8080/' "$STUB_DIR/loopback.yml" >"$STUB_DIR/probe.yml.moved"
cp "$STUB_DIR/probe.yml" "$STUB_DIR/probe.yml.bak"; cp "$STUB_DIR/probe.yml.moved" "$STUB_DIR/probe.yml"
reset_live
out="$(run_sup STUB_MODE=probe STUB_UP_SECS=2 -- -d 2>&1)"; rc=$?
r32_says "[run] WARNING: PUBLIC_ORIGIN (http://localhost:8080) is on this machine at port 8080, but Caddy is published on port 9090."
eq "run.sh warns and goes on" "$rc:$r" 0:says
cp "$STUB_DIR/probe.yml.bak" "$STUB_DIR/probe.yml"

echo "== R25: run.sh names an app checkout that cannot stage the keys [R25-4]"
cp "$RUN_ROOT/liz-whiteboard/entrypoint.sh" "$RUN_ROOT/entry.bak"
printf '#!/bin/sh\nexec bun run serve\n' >"$RUN_ROOT/liz-whiteboard/entrypoint.sh"
: >"$STUB_UP_LOG"
out="$(run_sup STUB_MODE=loopback 2>&1)"; rc=$?
case "$out" in *"entrypoint.sh cannot stage the key files"*"older than liz-whiteboard 6bc857c"*"git pull"*) r=refused ;; *) r="[$out]" ;; esac
eq "an older liz-whiteboard checkout is refused with the cause (exit $rc)" "$r$rc" refused1
eq "before up runs" "$(cat "$STUB_UP_LOG")" ""
rm -f "$RUN_ROOT/liz-whiteboard/entrypoint.sh"
: >"$STUB_UP_LOG"
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=4 2>&1)"; rc=$?
case "$out" in *"WARNING"*"entrypoint.sh not found"*) r=warns ;; *) r="[$out]" ;; esac
eq "a missing checkout is a warning, not a refusal (exit $rc)" "$r$rc" warns0
mv "$RUN_ROOT/entry.bak" "$RUN_ROOT/liz-whiteboard/entrypoint.sh"

echo "-- without setsid, and without setsid or perl"
SANDBOX="$(mktemp -d)"
sandbox() { # <programs to leave out>: PATH holding every program but those
  local f b skip
  rm -rf "$SANDBOX"/*
  for f in /usr/bin/* /bin/*; do
    b="${f##*/}"
    for skip in "$@"; do [ "$b" != "$skip" ] || continue 2; done
    [ -e "$SANDBOX/$b" ] || ln -s "$f" "$SANDBOX/$b" 2>/dev/null
  done
}
for leave_out in "setsid" "setsid perl"; do
  # shellcheck disable=SC2086
  sandbox $leave_out
  set_live running unless-stopped p_default "0.0.0.0|4944/8080/tcp"
  out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=4 PATH="$STUB_DIR:$SANDBOX" 2>&1)"; rc=$?
  eq "without $leave_out: a listener is refused (exit 1)" "$rc" 1
  eq "without $leave_out: and stopped" "$(log_count '^STOP aaa111$')" 1
  eq "without $leave_out: status is done 1" "$(status_rc)" "done 1"
  reset_live
  out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=2 PATH="$STUB_DIR:$SANDBOX" 2>&1)"; rc=$?
  eq "without $leave_out: a clean run exits 0" "$rc" 0
  : >"$STUB_UP_LOG"
  run_sup STUB_MODE=loopback STUB_UP_SECS=30 PATH="$STUB_DIR:$SANDBOX" >"$STUB_DIR/sig.out" 2>&1 &
  sig_pid=$!
  wait_for_sup; sleep 1
  kill -TERM "$sig_pid"; wait "$sig_pid" 2>/dev/null; rc=$?
  eq "without $leave_out: TERM to run.sh stops the stack and exits non-zero" "$([ "$rc" -ne 0 ] && echo yes || echo "no ($rc)")" yes
  alive=gone; kill -0 "$(cat "$STUB_DIR/up.pid")" 2>/dev/null && alive=alive
  eq "without $leave_out: up is gone" "$alive" gone
done
# A setsid or perl that exists but cannot detach (some Windows shells) falls through to the next mechanism.
sandbox setsid perl
printf '#!/bin/sh\nexit 1\n' >"$SANDBOX/setsid"; printf '#!/bin/sh\nexit 1\n' >"$SANDBOX/perl"; chmod +x "$SANDBOX/setsid" "$SANDBOX/perl"
reset_live
out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=2 PATH="$STUB_DIR:$SANDBOX" 2>&1)"; rc=$?
eq "a setsid and a perl that both fail: the supervisor still starts and the run exits 0" "$rc" 0
case "$out" in *"its own process group only"*) r=group ;; *) r="[$out]" ;; esac
eq "and run.sh says it is in a process group only" "$r" group
if command -v perl >/dev/null 2>&1; then
  sandbox setsid
  printf '#!/bin/sh\nexit 1\n' >"$SANDBOX/setsid"; chmod +x "$SANDBOX/setsid"
  reset_live
  out="$(run_sup STUB_MODE=loopback STUB_UP_SECS=2 PATH="$STUB_DIR:$SANDBOX" 2>&1)"; rc=$?
  eq "a setsid that fails, a working perl: the run exits 0" "$rc" 0
  case "$out" in *"its own session (perl)"*) r=perl ;; *) r="[$out]" ;; esac
  eq "and the supervisor is in a session made by perl" "$r" perl
else
  echo "SKIP  the session made by perl: perl is not installed"
fi
rm -rf "$SANDBOX"
reset_live

echo "-- bounded: the watcher holds nothing of the caller's, and leaves no sleep [N22-9 N22-10]"
watch_start
r="$(bounded 8 true 2>&1 >/dev/null)"
eq "bounded under \`\$(... 2>&1 >/dev/null)\` returns with the command, not after the timeout" "$([ "$(watch_secs)" -lt 5 ] && echo yes || echo "no ($(watch_secs) s)")" yes
for _ in $(seq 1 40); do bounded 97 true; done
sleep 0.5
eq "40 instant calls leave no watcher sleep behind" "$(ps -eo args= | grep -c '^sleep 97$')" 0
dk() { bounded 6 true; }
watch_start; r="$(dk network inspect x 2>&1 >/dev/null)"
eq "the same through dk-shaped call sites" "$([ "$(watch_secs)" -lt 4 ] && echo yes || echo "no ($(watch_secs) s)")" yes
unset -f dk
. ./edge-probe.sh

echo "-- a cut look says nothing under ALLOW_LAN_PROXY=1 [N22-12]"
live_exposure_find() { echo "partial"; return 143; }
LIVE_WARNED="earlier findings"
r="$(ALLOW_LAN_PROXY=1 live_exposure_gate 2>&1)"; rc=$?
eq "a look that signals cut: the gate returns 0" "$rc" 0
eq "prints nothing" "$r" ""
LIVE_WARNED="earlier findings"; ALLOW_LAN_PROXY=1 live_exposure_gate >/dev/null 2>&1
eq "and keeps what was warned, so the warning is not printed again" "$LIVE_WARNED" "earlier findings"
LIVE_BEFORE_STOP=""; live_stop_offenders() { :; }; dk() { return 0; }
r="$(ALLOW_LAN_PROXY=0 live_exposure_gate 2>&1)"; rc=$?
eq "without ALLOW_LAN_PROXY, a look that never reads is unread: the gate refuses" "$rc" 1
case "$r" in *"the look was cut short (exit status 143)"*) r=says-cut ;; *) r="[$r]" ;; esac
eq "and says the look was cut short" "$r" says-cut
unset -f live_exposure_find live_stop_offenders dk
. ./edge-probe.sh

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
rm -rf "$STUB_DIR" "$RUN_ROOT"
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
