#!/usr/bin/env bash
# Proves, with the real caddy:2 image and deploy/Caddyfile, that an
# X-Forwarded-For written by the client never reaches the app as the client's
# address, whether the edge nginx overwrites the header or only appends to it.
#
#   client (203.0.113.10, a public address) --> edge nginx --> Caddy --> stub app
#
# The stub app is a second Caddy that answers with the X-Forwarded-For it
# received. The app (TRUST_PROXY=1) uses the last entry as its rate-limit key,
# so the test checks that the header holds exactly the client's real address.
#
# Needs Docker and the images caddy:2 and nginx:alpine. CADDYFILE=<path> checks
# another Caddyfile (used to show the test fails against the one before
# trusted_proxies_strict). Exit status is 0 only when every check passes.
set -euo pipefail
cd "$(dirname "$0")/.."

CADDYFILE="${CADDYFILE:-deploy/Caddyfile}"
P="lizchain-$$"
EDGE_NET="$P-edge"
INNER_NET="$P-inner"
EDGE_SUBNET="${EDGE_SUBNET:-203.0.113.0/24}" # TEST-NET-3: not a private range
CLIENT_IP="${CLIENT_IP:-203.0.113.10}"
FAILS=0

cleanup() {
  docker rm -f "$P-client" "$P-edge-overwrite" "$P-edge-append" "$P-proxy" "$P-app" >/dev/null 2>&1 || true
  docker network rm "$EDGE_NET" "$INNER_NET" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker network create "$INNER_NET" >/dev/null
docker network create --subnet "$EDGE_SUBNET" "$EDGE_NET" >/dev/null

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
docker create --name "$P-proxy" --network "$INNER_NET" caddy:2 >/dev/null
docker cp "$CADDYFILE" "$P-proxy:/etc/caddy/Caddyfile"
docker start "$P-proxy" >/dev/null

# Edge nginx in two configurations; each is reachable from the client network.
edge() { # <name> <the X-Forwarded-For lines>
  local conf
  conf="server {
  listen 80;
  location / {
    proxy_pass http://$P-proxy:8080;
    proxy_set_header Host \$host;
    $2
  }
}"
  docker run -d --name "$1" --network "$INNER_NET" -e CONF="$conf" nginx:alpine \
    sh -c 'printf "%s\n" "$CONF" > /etc/nginx/conf.d/default.conf; exec nginx -g "daemon off;"' >/dev/null
  docker network connect "$EDGE_NET" "$1"
}
# What README.md "Edge nginx" tells the operator to use.
edge "$P-edge-overwrite" 'proxy_set_header X-Forwarded-For $remote_addr; proxy_set_header X-Real-IP $remote_addr;'
# The common default, which appends the peer to what the client sent.
edge "$P-edge-append" 'proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;'

docker run -d --name "$P-client" --network "$EDGE_NET" --ip "$CLIENT_IP" nginx:alpine sleep 600 >/dev/null

# probe <edge container> [X-Forwarded-For value the client sends]
probe() {
  local args=()
  [ -n "${2:-}" ] && args=(--header "X-Forwarded-For: $2")
  docker exec "$P-client" wget -q -O- -T 5 "${args[@]}" "http://$1/probe" 2>/dev/null || true
}

for _ in $(seq 1 30); do
  [ -n "$(probe "$P-edge-overwrite")" ] && [ -n "$(probe "$P-edge-append")" ] && break
  sleep 1
done

check() { # <name> <edge> <sent header or empty>
  local got last
  got="$(probe "$2" "$3")"
  last="${got##*,}"
  last="${last# }"
  if [ "$last" = "$CLIENT_IP" ] && [[ "$got" != *6.6.6.6* ]]; then
    echo "PASS  $1"
  else
    echo "FAIL  $1"
    FAILS=$((FAILS + 1))
  fi
  printf '        client sent: %-26s app received X-Forwarded-For: "%s" -> rate-limit key "%s"\n' \
    "${3:-<nothing>}" "$got" "$last"
}

echo "== Caddyfile under test: $CADDYFILE (client address $CLIENT_IP)"
check "edge overwrites X-Forwarded-For, client spoofs 6.6.6.6" "$P-edge-overwrite" "6.6.6.6, 1.2.3.4"
check "edge overwrites X-Forwarded-For, client sends nothing" "$P-edge-overwrite" ""
check "edge APPENDS (misconfigured), client spoofs 6.6.6.6" "$P-edge-append" "6.6.6.6, 1.2.3.4"
check "edge APPENDS (misconfigured), client spoofs one entry" "$P-edge-append" "6.6.6.6"
check "edge APPENDS (misconfigured), client sends nothing" "$P-edge-append" ""

if [ "$FAILS" -eq 0 ]; then
  echo "ALL PASSED"
else
  echo "$FAILS FAILED"
  exit 1
fi