#!/usr/bin/env bash
# The edge probe of deploy/run.sh and deploy/test-proxy-chain.sh (sourced, not
# run). Needs deploy/stack-config.sh for is_cidr.
#
# A real client never has an address inside the compose network. When Caddy
# keys a request by an address inside the stack network (STACK_SUBNET), a proxy
# hop was not recognised as trusted and every client behind it shares one
# rate-limit bucket. Caddy judges this itself and answers the probe URL with a
# verdict, "shared" or "ok", never with an address. The probe has to go through
# the public URL, the way a client reaches the stack: a request from the host to
# 127.0.0.1:8080 skips the edge and says nothing about it.

# Prints the response body of a GET. run.sh uses curl; the tests replace it to
# ask from inside a container.
probe_fetch() { # <url>
  curl -fsS -m 2 "$1" 2>/dev/null
}

# Asks <url> for the verdict. Returns 0 when the edge is trusted, 1 when
# clients share one key, 2 when nothing answered, 3 when the answer cannot be
# judged (it is never printed as OK).
edge_probe() { # <url> <stack subnet> <trusted address(es)>
  local verdict
  if ! is_cidr "$2"; then
    echo "[run] edge probe: UNKNOWN, STACK_SUBNET '$2' is not an IPv4 subnet such as 10.89.0.0/24, so Caddy cannot judge"
    return 3
  fi
  if ! verdict="$(probe_fetch "$1")" || [ -z "$verdict" ]; then
    echo "[run] edge probe: no answer from $1 (is the stack up and the public URL reachable?)"
    return 2
  fi
  case "$verdict" in
    ok)
      echo "[run] edge probe through $1: OK, clients are keyed by their own address (Caddy trusts: $3)"
      ;;
    shared)
      echo "[run] WARNING: the edge probe through $1 was keyed by an address inside the stack network $2 (Caddy trusts: $3)." >&2
      echo "[run] WARNING: every real client would share one rate-limit key. Set EDGE_TRUSTED_PROXY to the address the edge connects from (README, \"Edge nginx\")." >&2
      return 1
      ;;
    *)
      echo "[run] edge probe: UNKNOWN, $1 answered something that is not a verdict (is another service answering there?)"
      return 3
      ;;
  esac
}

# The probe URL for the public origin, or nothing when the origin is not an
# http(s) URL or names this machine: a request to localhost reaches Caddy
# without an edge in between, so its verdict would say nothing about the edge.
probe_url() { # <public origin>
  local origin="${1%/}" host
  [[ "$origin" =~ ^https?://([^/:@]+)(:[0-9]+)?$ ]] || return 0
  host="${BASH_REMATCH[1]}"
  case "$host" in
    localhost | 127.* | 0.0.0.0 | ::1) return 0 ;;
  esac
  echo "$origin/__edge-probe"
}
