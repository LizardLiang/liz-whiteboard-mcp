#!/usr/bin/env bash
# Proves, with the real caddy:2 image and deploy/Caddyfile, that every client
# (public, LAN, VPN) reaches the app as its own address, and that an
# X-Forwarded-For written by the client never changes that, whether the edge
# nginx overwrites the header or only appends to it.
#
#   client (public / 10.x / 192.168.x / 100.64.x) --> edge nginx --> Caddy --> stub app
#
# The stub app is a second Caddy that answers with the X-Forwarded-For it
# received. The app (TRUSTED_PROXY_IPS = Caddy) keys a client by the first entry
# from the right that is not a trusted proxy, so each check compares that header
# with the client's real address (one entry).
# A last case talks to Caddy directly, as a peer that is NOT the edge, and must
# get its own address too whatever it writes.
#
# Needs Docker and the images caddy:2 and nginx:alpine. CADDYFILE=<path> checks
# another Caddyfile (used to show the test fails against the one that trusted
# every private range). Exit status is 0 only when every check passes.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=deploy/stack-config.sh
. deploy/stack-config.sh
# shellcheck source=deploy/edge-probe.sh
. deploy/edge-probe.sh

CADDYFILE="${CADDYFILE:-deploy/Caddyfile}"
P="lizchain-$$"
INNER_NET="$P-inner"
# The network Caddy and the edges share. Private, like a real compose network.
INNER_SUBNET="${INNER_SUBNET:-10.$((100 + RANDOM % 100)).$((1 + RANDOM % 250)).0/24}"
INNER_BASE="${INNER_SUBNET%.*}"
EDGE_OVERWRITE_IP="$INNER_BASE.201"
EDGE_APPEND_IP="$INNER_BASE.202"
EDGE_WRONG_IP="$INNER_BASE.50" # an nginx container whose address Caddy was NOT told to trust
DIRECT_IP="$INNER_BASE.203" # a peer that is not the edge
# What the Caddyfile trusts: the edges, exactly as docker-compose.yml trusts its gateway.
EDGE_TRUSTED_PROXY="$EDGE_OVERWRITE_IP/32 $EDGE_APPEND_IP/32"
# <name>:<client address>:<subnet of its own network>; public, LAN, LAN, VPN
CLIENTS="public:203.0.113.10:203.0.113.0/24 lan10:10.99.0.50:10.99.0.0/24 lan192:192.168.77.50:192.168.77.0/24 vpn100:100.64.1.50:100.64.1.0/24"
FAILS=0

cleanup() {
  local c
  docker rm -f "$P-proxy" "$P-proxy-wrong" "$P-app" "$P-edge-overwrite" "$P-edge-append" "$P-edge-wrong" "$P-direct" >/dev/null 2>&1 || true
  for c in $CLIENTS; do
    docker rm -f "$P-client-${c%%:*}" >/dev/null 2>&1 || true
    docker network rm "$P-net-${c%%:*}" >/dev/null 2>&1 || true
  done
  docker network rm "$INNER_NET" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker network create --subnet "$INNER_SUBNET" "$INNER_NET" >/dev/null

# Stub app: answers with the X-Forwarded-For it was given.
STUB_CONF='{
	admin off
	auto_https off
}
:3000 {
	respond "{http.request.header.X-Forwarded-For}"
}'
docker run -d --name "$P-app" --network "$INNER_NET" --network-alias app \
  -e CONF="$STUB_CONF" caddy:2 \
  sh -c 'printf "%s\n" "$CONF" > /tmp/Caddyfile; exec caddy run --config /tmp/Caddyfile --adapter caddyfile' >/dev/null

# The real proxy, with the real Caddyfile.
docker create --name "$P-proxy" --network "$INNER_NET" \
  -e "EDGE_TRUSTED_PROXY=$EDGE_TRUSTED_PROXY" -e "STACK_SUBNET=$INNER_SUBNET" caddy:2 >/dev/null
docker cp "$CADDYFILE" "$P-proxy:/etc/caddy/Caddyfile"
docker start "$P-proxy" >/dev/null

# The same Caddyfile with the wrong trust: it trusts an address that is not the
# edge's (the failure the app and run.sh must make visible).
docker create --name "$P-proxy-wrong" --network "$INNER_NET" \
  -e "EDGE_TRUSTED_PROXY=$INNER_BASE.250/32" -e "STACK_SUBNET=$INNER_SUBNET" caddy:2 >/dev/null
docker cp "$CADDYFILE" "$P-proxy-wrong:/etc/caddy/Caddyfile"
docker start "$P-proxy-wrong" >/dev/null

# Edge nginx in two configurations, at the addresses Caddy trusts.
edge() { # <name> <ip on the inner network> <the X-Forwarded-For lines> [upstream proxy container]
  local conf
  conf="server {
  listen 80;
  location / {
    proxy_pass http://${4:-$P-proxy}:8080;
    proxy_set_header Host \$host;
    $3
  }
}"
  docker run -d --name "$1" --network "$INNER_NET" --ip "$2" -e CONF="$conf" nginx:alpine \
    sh -c 'printf "%s\n" "$CONF" > /etc/nginx/conf.d/default.conf; exec nginx -g "daemon off;"' >/dev/null
}
# What README.md "Edge nginx" tells the operator to use.
edge "$P-edge-overwrite" "$EDGE_OVERWRITE_IP" 'proxy_set_header X-Forwarded-For $remote_addr; proxy_set_header X-Real-IP $remote_addr;'
# The common default, which appends the peer to what the client sent.
edge "$P-edge-append" "$EDGE_APPEND_IP" 'proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;'
# The correct config, in front of the proxy that does not trust it.
edge "$P-edge-wrong" "$EDGE_WRONG_IP" 'proxy_set_header X-Forwarded-For $remote_addr;' "$P-proxy-wrong"

# One client per address range, each on its own network, reaching both edges.
for c in $CLIENTS; do
  name="${c%%:*}"; rest="${c#*:}"; ip="${rest%%:*}"; subnet="${rest#*:}"
  docker network create --subnet "$subnet" "$P-net-$name" >/dev/null
  docker network connect "$P-net-$name" "$P-edge-overwrite"
  docker network connect "$P-net-$name" "$P-edge-append"
  docker network connect "$P-net-$name" "$P-edge-wrong"
  docker run -d --name "$P-client-$name" --network "$P-net-$name" --ip "$ip" nginx:alpine sleep 900 >/dev/null
done
docker run -d --name "$P-direct" --network "$INNER_NET" --ip "$DIRECT_IP" nginx:alpine sleep 900 >/dev/null

# probe <client container> <host to ask> [X-Forwarded-For value the client sends] [path]
probe() {
  local args=()
  [ -n "${3:-}" ] && args=(--header "X-Forwarded-For: $3")
  docker exec "$1" wget -q -O- -T 5 ${args[@]+"${args[@]}"} "http://$2${4:-/probe}" 2>/dev/null || true
}

READY=0
for _ in $(seq 1 30); do
  if [ -n "$(probe "$P-direct" "$P-proxy:8080")" ] &&
     [ -n "$(probe "$P-client-public" "$P-edge-overwrite")" ] &&
     [ -n "$(probe "$P-client-public" "$P-edge-append")" ]; then
    READY=1
    break
  fi
  sleep 1
done
if [ "$READY" -ne 1 ]; then
  echo "FAIL  the chain never answered within 30 s (Caddyfile $CADDYFILE); proxy log:" >&2
  docker logs "$P-proxy" 2>&1 | tail -n 20 >&2 || true
  exit 1
fi

check() { # <name> <client container> <host to ask> <sent header or empty> <expected address>
  local got last
  got="$(probe "$2" "$3" "$4")"
  last="${got##*,}"
  last="${last# }"
  if [ "$got" = "$5" ]; then
    echo "PASS  $1"
  else
    echo "FAIL  $1"
    FAILS=$((FAILS + 1))
  fi
  printf '        client sent: %-26s app received X-Forwarded-For: "%s" -> rate-limit key "%s" (want "%s")\n' \
    "${4:-<nothing>}" "$got" "$last" "$5"
}

echo "== Caddyfile under test: $CADDYFILE (trusted edge: $EDGE_TRUSTED_PROXY)"
for c in $CLIENTS; do
  name="${c%%:*}"; rest="${c#*:}"; ip="${rest%%:*}"
  cl="$P-client-$name"
  echo "-- $name client $ip"
  check "$name: edge overwrites, client spoofs 6.6.6.6" "$cl" "$P-edge-overwrite" "6.6.6.6, 1.2.3.4" "$ip"
  check "$name: edge overwrites, client sends nothing" "$cl" "$P-edge-overwrite" "" "$ip"
  check "$name: edge APPENDS (misconfigured), client spoofs 6.6.6.6" "$cl" "$P-edge-append" "6.6.6.6, 1.2.3.4" "$ip"
  check "$name: edge APPENDS (misconfigured), client spoofs one entry" "$cl" "$P-edge-append" "6.6.6.6" "$ip"
  check "$name: edge APPENDS (misconfigured), client sends nothing" "$cl" "$P-edge-append" "" "$ip"
done
echo "-- a peer that is not the edge, straight to Caddy"
check "direct peer spoofs 6.6.6.6 (its own address wins)" "$P-direct" "$P-proxy:8080" "6.6.6.6, 1.2.3.4" "$DIRECT_IP"
check "direct peer sends nothing" "$P-direct" "$P-proxy:8080" "" "$DIRECT_IP"


# The probe deploy/run.sh sends after start, through the public URL, asked here
# from the client containers. Caddy answers it itself with a verdict, "ok" or
# "shared": whether it keys the request by an address inside the stack network.
echo "-- the edge probe (run.sh): right trust, then wrong trust with the edge at $EDGE_WRONG_IP"
probe_via() { # <client container>
  PROBE_CLIENT="$1"
  probe_fetch() {
    docker exec "$PROBE_CLIENT" wget -q -O- -T 5 "$1" 2>/dev/null
  }
}
probe_via "$P-client-public"
out="$(edge_probe "http://$P-edge-overwrite/__edge-probe" "$INNER_SUBNET" "$EDGE_TRUSTED_PROXY" 2>&1)" && r=ok || r=warned
if [ "$r" = ok ]; then echo "PASS  right trust: no warning"; else echo "FAIL  right trust warned: $out"; FAILS=$((FAILS + 1)); fi
echo "        $out"
probe_via "$P-client-lan10"
out="$(edge_probe "http://$P-edge-overwrite/__edge-probe" "$INNER_SUBNET" "$EDGE_TRUSTED_PROXY" 2>&1)" && r=ok || r=warned
if [ "$r" = ok ]; then echo "PASS  right trust, LAN client: no warning"; else echo "FAIL  right trust warned for a LAN client: $out"; FAILS=$((FAILS + 1)); fi

probe_via "$P-client-public"
out="$(edge_probe "http://$P-edge-wrong/__edge-probe" "$INNER_SUBNET" "$INNER_BASE.250/32" 2>&1)" && r=ok || r=warned
if [ "$r" = warned ] && [[ "$out" == *WARNING* ]]; then
  echo "PASS  wrong trust: the probe through the edge warns"
else
  echo "FAIL  wrong trust was not reported: $out"
  FAILS=$((FAILS + 1))
fi
echo "        $out" | head -n 2
# A peer inside the stack asking Caddy directly is not the edge's view: it is
# keyed by its own address, which is inside the stack network, so Caddy says
# "shared". That is why run.sh never judges from such a request
# (probe_skip_reason skips the port Caddy publishes).
body="$(probe "$P-direct" "$P-proxy:8080" "" /__edge-probe)"
if [ "$body" = shared ]; then echo "PASS  a direct peer inside the stack gets 'shared' (it is not the edge)"; else echo "FAIL  a direct peer inside the stack got [$body], want shared"; FAILS=$((FAILS + 1)); fi

echo "-- the probe answers a verdict, never an address, and only on its exact path"
body="$(probe "$P-client-public" "$P-edge-wrong" "" /__edge-probe)"
if [ "$body" = shared ]; then echo "PASS  wrong trust answers exactly 'shared'"; else echo "FAIL  wrong trust answered [$body]"; FAILS=$((FAILS + 1)); fi
body="$(probe "$P-client-public" "$P-edge-overwrite" "" /__edge-probe)"
if [ "$body" = ok ]; then echo "PASS  right trust answers exactly 'ok'"; else echo "FAIL  right trust answered [$body]"; FAILS=$((FAILS + 1)); fi
for path in //__edge-probe /__edge-probe/ /__edge-probe/x /__EDGE-PROBE /x/../__edge-probe/y; do
  body="$(probe "$P-client-public" "$P-edge-wrong" "" "$path")"
  case "$body" in
    shared | ok) echo "FAIL  $path answered the verdict [$body]"; FAILS=$((FAILS + 1)) ;;
    *) echo "PASS  $path is not the probe (answered [$body])" ;;
  esac
done
body="$(docker exec "$P-client-public" wget -q -O- -T 5 --post-data=x "http://$P-edge-wrong/__edge-probe" 2>/dev/null || true)"
case "$body" in
  shared | ok) echo "FAIL  a POST answered the verdict [$body]"; FAILS=$((FAILS + 1)) ;;
  *) echo "PASS  a POST is not the probe (answered [$body])" ;;
esac
if [[ "$(probe "$P-client-public" "$P-edge-wrong" "" /__edge-probe)" == *"$EDGE_WRONG_IP"* ]]; then
  echo "FAIL  the probe disclosed the edge's address"; FAILS=$((FAILS + 1))
else
  echo "PASS  the probe does not disclose the edge's address $EDGE_WRONG_IP"
fi
# Why it matters: with the wrong trust two different clients get one key.
k1="$(probe "$P-client-public" "$P-edge-wrong")"
k2="$(probe "$P-client-lan10" "$P-edge-wrong")"
if [ -n "$k1" ] && [ "$k1" = "$k2" ] && [ "$k1" = "$EDGE_WRONG_IP" ]; then
  echo "PASS  wrong trust puts a public and a LAN client in one bucket ($k1), the case the warning is for"
else
  echo "FAIL  expected both clients keyed $EDGE_WRONG_IP, got [$k1] [$k2]"
  FAILS=$((FAILS + 1))
fi

if [ "$FAILS" -eq 0 ]; then
  echo "ALL PASSED"
else
  echo "$FAILS FAILED"
  exit 1
fi
