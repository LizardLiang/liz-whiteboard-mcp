#!/usr/bin/env bash
# Helpers for deploy/run.sh, deploy/test-proxy-chain.sh and\n# deploy/test-run-helpers.sh (sourced, not run).
#
# A real client never has an address inside the compose network. When the
# address Caddy hands the app as the client lies inside STACK_SUBNET, a proxy
# hop was not recognised as trusted and every client behind it shares one
# rate-limit bucket. This holds for any edge topology, so it is checked by
# address instead of by listing the topologies.

ip_to_int() { # <dotted IPv4>
  local IFS=.
  # shellcheck disable=SC2086
  set -- $1
  echo $(( ($1 << 24) + ($2 << 16) + ($3 << 8) + $4 ))
}

int_to_ip() { # <integer>
  echo "$(( $1 >> 24 & 255 )).$(( $1 >> 16 & 255 )).$(( $1 >> 8 & 255 )).$(( $1 & 255 ))"
}

cidr_mask() { # <prefix length>
  echo $(( $1 == 0 ? 0 : (0xFFFFFFFF << (32 - $1)) & 0xFFFFFFFF ))
}

is_ipv4() { [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] &&
  (( BASH_REMATCH[1] < 256 && BASH_REMATCH[2] < 256 && BASH_REMATCH[3] < 256 && BASH_REMATCH[4] < 256 )); }

# 0 when the address lies inside the CIDR; 1 otherwise, or when either is not IPv4.
in_subnet() { # <address> <cidr>
  local net="${2%/*}" bits="${2#*/}"
  is_ipv4 "$1" && is_ipv4 "$net" && [[ "$bits" =~ ^[0-9]{1,2}$ ]] && (( bits <= 32 )) || return 1
  local mask
  mask="$(cidr_mask "$bits")"
  (( ($(ip_to_int "$1") & mask) == ($(ip_to_int "$net") & mask) ))
}

# The CIDR with its host bits cleared, the way Docker stores it (10.89.0.5/24 -> 10.89.0.0/24).
normalize_cidr() { # <cidr>
  local net="${1%/*}" bits="${1#*/}"
  is_ipv4 "$net" && [[ "$bits" =~ ^[0-9]{1,2}$ ]] && (( bits <= 32 )) || { echo "$1"; return; }
  local network
  network="$(int_to_ip $(( $(ip_to_int "$net") & $(cidr_mask "$bits") )))"
  echo "$network/$bits"
}

# probe_fetch <url> <X-Forwarded-For value> prints the response body. run.sh
# uses curl; the proxy-chain test replaces it to ask from inside a container.
probe_fetch() {
  curl -fsS -m 5 -H "X-Edge-Probe: 1" -H "X-Forwarded-For: $2" "$1" 2>/dev/null
}

PROBE_AS="${PROBE_AS:-203.0.113.77}" # a documentation address (TEST-NET-3): never a real client

# Sends one request through the edge, as a client at $PROBE_AS, and prints the
# address Caddy keys it by (the value the app uses as its rate-limit key)
# next to the address Caddy trusts. Returns 1 when that key lies inside the
# stack network, 2 when the probe got no answer.
edge_probe() { # <url> <stack subnet> <trusted address(es)>
  local key
  if ! key="$(probe_fetch "$1" "$PROBE_AS")" || [ -z "$key" ]; then
    echo "[run] edge probe: no answer from $1 (is the proxy up?)"
    return 2
  fi
  if in_subnet "$key" "$2"; then
    echo "[run] WARNING: edge probe sent as $PROBE_AS was keyed by $key, an address inside the stack network $2 (Caddy trusts: $3)." >&2
    echo "[run] WARNING: every real client would share that one rate-limit key. Set EDGE_TRUSTED_PROXY to the address the edge connects from (README, \"Edge nginx\")." >&2
    return 1
  fi
  echo "[run] edge probe: sent as $PROBE_AS, keyed by $key (Caddy trusts: $3); OK"
}
# Reads what `docker compose config` resolved (shell environment and .env) from
# the lines where it puts them: the project name at column 0, the network under
# the top-level `networks:`, the variable at its own indent. A value that holds
# a line break becomes an indented block scalar, so it cannot add a line there.
# Sets PROJECT, WANT_SUBNET (host bits cleared), WANT_GATEWAY and WANT_EDGE, the
# last three falling back to the defaults of docker-compose.yml.
parse_stack_config() { # <compose config text>
  set -- "${1//$'\r'/}" # docker.exe prints CRLF
  config_network_field() { # <field>: the first value under the top-level `networks:`
    awk -v field="$1" '
      /^networks:/ { in_networks = 1; next }
      /^[^ ]/ { in_networks = 0 }
      in_networks && $0 ~ "^ +(- )?" field ":" { sub("^ +(- )?" field ": *", ""); print; exit }
    ' <<<"$2"
  }
  WANT_SUBNET="$(config_network_field subnet "$1")"
  WANT_GATEWAY="$(config_network_field gateway "$1")"
  # The whole value, spaces included. A value with a line break is a block
  # scalar (`|-`) whose lines are indented deeper: joined by spaces.
  WANT_EDGE="$(awk '
    /^      EDGE_TRUSTED_PROXY:/ {
      v = $0; sub(/^      EDGE_TRUSTED_PROXY: */, "", v)
      if (v ~ /^[|>]/) { blk = 1; v = ""; next }
      found = 1; print v; exit
    }
    blk && /^        / { sub(/^ +/, ""); v = (v == "" ? $0 : v " " $0); next }
    blk { found = 1; print v; exit }
    END { if (blk && !found) print v }
  ' <<<"$1" | tr -d "\"'")"
  PROJECT="$(sed -n 's/^name: *//p' <<<"$1" | head -n 1 | tr -d "\"'")"
  WANT_SUBNET="$(normalize_cidr "${WANT_SUBNET:-${STACK_SUBNET:-10.89.0.0/24}}")"
  WANT_GATEWAY="${WANT_GATEWAY:-${STACK_GATEWAY:-10.89.0.1}}"
  WANT_EDGE="${WANT_EDGE:-$WANT_GATEWAY/32}"
}

# 0 when one of the network's IPAM entries ("subnet gateway" per line) is the wanted one.
network_matches() { # <IPAM lines> <subnet> <gateway>
  grep -qxF "$2 $3" <<<"$1"
}