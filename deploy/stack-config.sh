#!/usr/bin/env bash
# Reading the stack's network settings, for deploy/run.sh, deploy/edge-probe.sh
# and the deploy/test-*.sh scripts (sourced, not run): IPv4 and CIDR helpers,
# the values `docker compose config` resolved, and the comparison with the
# network Docker already has.

# Where docker-compose.yml publishes Caddy when `docker compose config` shows no
# port for the proxy service. The one place these defaults are written.
CADDY_DEFAULT_HOST_IP=127.0.0.1
CADDY_DEFAULT_PORT=8080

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

# 0 when the value is `a.b.c.d/n` with n from 0 to 32.
is_cidr() { # <value>
  [[ "$1" == */* ]] && is_ipv4 "${1%/*}" && [[ "${1#*/}" =~ ^[0-9]{1,2}$ ]] && (( ${1#*/} <= 32 ))
}

# The CIDR with its host bits cleared, the way Docker stores it (10.89.0.5/24 -> 10.89.0.0/24).
normalize_cidr() { # <cidr>
  is_cidr "$1" || { echo "$1"; return; }
  local network
  network="$(int_to_ip $(( $(ip_to_int "${1%/*}") & $(cidr_mask "${1#*/}") )))"
  echo "$network/${1#*/}"
}

# The first value of <field> under the top-level `networks:` of a compose
# config. A value with a line break is a block scalar (`|-`) whose lines are
# indented deeper than the key: they are joined by spaces, so it never reads as
# the literal `|-`.
config_network_field() { # <field> <compose config text>
  awk -v field="$1" '
    function lead(s) { match(s, /^ */); return RLENGTH }
    /^networks:/ { in_networks = 1; next }
    /^[^ ]/ { in_networks = 0 }
    in_networks && blk {
      if (lead($0) > keycol) { s = $0; sub(/^ +/, "", s); v = (v == "" ? s : v " " s); next }
      print v; done = 1; exit
    }
    in_networks && $0 ~ "^ +(- )?" field ":" {
      keycol = index($0, field ":") - 1
      v = $0; sub("^ +(- )?" field ": *", "", v)
      if (v ~ /^[|>]/) { blk = 1; v = ""; next }
      print v; done = 1; exit
    }
    END { if (blk && !done) print v }
  ' <<<"$2"
}

# Reads what `docker compose config` resolved (shell environment and .env) from
# the lines where it puts them: the project name at column 0, the network under
# the top-level `networks:`, the variable at its own indent. A value that holds
# a line break becomes an indented block scalar, so it cannot add a line there.
# Sets PROJECT, PUBLIC_URL (the public origin, empty when the config has none),
# WANT_SUBNET (host bits cleared), WANT_GATEWAY and WANT_EDGE, the last three
# falling back to the defaults of docker-compose.yml, and CADDY_PUBLISHED_PAIRS:
# one "host port" line for every port the proxy service publishes (a range is
# expanded; * for every interface), the default pair when the config shows none.
# CADDY_PUBLISHED_HOST_IP and CADDY_PUBLISHED_PORT are the first pair.
parse_stack_config() { # <compose config text>
  set -- "${1//$'\r'/}" # docker.exe prints CRLF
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
  # The app's OAUTH_ISSUER is compose's PUBLIC_ORIGIN.
  PUBLIC_URL="$(sed -n 's/^      OAUTH_ISSUER: *//p' <<<"$1" | head -n 1 | tr -d "\"'")"
  # Every port the proxy service publishes: host_ip (absent = every interface,
  # quotes dropped) and published, which compose prints in that order.
  CADDY_PUBLISHED_PAIRS="$(awk -v dhost="$CADDY_DEFAULT_HOST_IP" -v dport="$CADDY_DEFAULT_PORT" '
    BEGIN { host = "*" }
    /^  proxy:/ { in_proxy = 1; next }
    /^[^ ]|^  [^ ]/ { in_proxy = 0 }
    in_proxy && /^ +- mode:/ { host = "*" }
    in_proxy && /^ +host_ip:/ { host = $2; gsub(/["\047]/, "", host) }
    in_proxy && /^ +published:/ {
      v = $2; gsub(/["\047]/, "", v)
      n = split(v, r, "-"); lo = r[1] + 0; hi = (n > 1 ? r[2] + 0 : lo)
      for (p = lo; p <= hi && p - lo < 1024; p++) print host, p
      found = 1
    }
    END { if (!found) print dhost, dport }
  ' <<<"$1")"
  read -r CADDY_PUBLISHED_HOST_IP CADDY_PUBLISHED_PORT <<<"$CADDY_PUBLISHED_PAIRS"
  # These defaults must agree with docker-compose.yml and deploy/Caddyfile.
  WANT_SUBNET="$(normalize_cidr "${WANT_SUBNET:-${STACK_SUBNET:-10.89.0.0/24}}")"
  WANT_GATEWAY="${WANT_GATEWAY:-${STACK_GATEWAY:-10.89.0.1}}"
  WANT_EDGE="${WANT_EDGE:-$WANT_GATEWAY/32}"
}

# 0 when one of the network's IPAM entries ("subnet gateway" per line) is the wanted one.
network_matches() { # <IPAM lines> <subnet> <gateway>
  grep -qxF "$2 $3" <<<"$1"
}
