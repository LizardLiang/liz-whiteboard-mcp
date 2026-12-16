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

# Prints the response body of a GET and exits with curl's status (see below for 5xx and 4xx). run.sh uses
# curl; the tests replace it to ask from inside a container.
probe_fetch() { # <url>
  local out code
  out="$(curl -sS -m 2 -w '\n%{http_code}' "$1" 2>/dev/null)" || return $?
  code="${out##*$'\n'}"
  out="${out%$'\n'*}"
  # A 5xx is an edge in front of a stack that is not up yet: nothing answered
  # for the stack (56). Any other error status is an answer asking again will
  # not change (22).
  case "$code" in
    5??) return 56 ;;
    [1-3]??) ;;
    *) return 22 ;;
  esac
  printf '%s\n' "$out"
}

# True for a curl exit that means "nothing answered (yet)", so asking again can
# help: 6 no such host, 7 refused, 28 timeout, 52 empty reply, 56 connection
# reset (also what probe_fetch returns for a 5xx). Any other exit (60 untrusted
# certificate, 35 TLS handshake, 22 an HTTP error such as 404, 3 bad URL, ...)
# will not change by asking again.
probe_retryable() { # <curl exit>
  case "$1" in 6 | 7 | 28 | 52 | 56) return 0 ;; esac
  return 1
}

# Words for a curl exit the probe cannot get past.
probe_reason() { # <curl exit>
  case "$1" in
    35 | 51 | 58 | 59 | 60 | 64 | 66 | 77 | 80 | 82 | 83 | 90 | 91)
      echo "the TLS certificate of the edge is not trusted by this host, or the TLS handshake failed (curl exit $1)" ;;
    3) echo "the probe URL is malformed (curl exit 3)" ;;
    *) echo "curl exit $1" ;;
  esac
}

# Prints UNKNOWN and returns 3 when the subnet is not one Caddy can judge.
edge_check_subnet() { # <stack subnet>
  is_cidr "$1" && return 0
  echo "[run] edge probe: UNKNOWN, STACK_SUBNET '$1' is not an IPv4 subnet such as 10.89.0.0/24, so Caddy cannot judge"
  return 3
}

# Fetches <url> once into EDGE_BODY. Returns 0 when something answered, 2 when
# nothing did (asking again can help), 4 when the fetch failed in a way asking
# again will not fix (prints why the trust was not checked).
edge_fetch() { # <url>
  local status=0
  EDGE_BODY="$(probe_fetch "$1")" || status=$?
  if [ "$status" -ne 0 ]; then
    probe_retryable "$status" && return 2
    echo "[run] edge probe: trust not checked: $(probe_reason "$status"). Fetch $1 from this host with curl -v to see why."
    return 4
  fi
  [ -n "$EDGE_BODY" ] || return 2
}

# Judges the verdict in EDGE_BODY. Returns 0 when the edge is trusted, 1 when
# clients share one key, 3 when the answer cannot be judged (never printed as
# OK).
edge_judge() { # <url> <stack subnet> <trusted address(es)>
  case "$EDGE_BODY" in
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

# One-shot probe: asks <url> once and judges it. Returns 0 trusted, 1 shared,
# 2 nothing answered, 3 not judgeable, 4 trust not checked.
edge_probe() { # <url> <stack subnet> <trusted address(es)>
  local status=0
  edge_check_subnet "$2" || return 3
  edge_fetch "$1" || status=$?
  case "$status" in
    0) edge_judge "$1" "$2" "$3" ;;
    2)
      echo "[run] edge probe: no answer from $1 (is the stack up and the public URL reachable?)"
      return 2
      ;;
    *) return "$status" ;;
  esac
}

lower() { # <text>
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

# The addresses `host` resolves to, one per line (a literal address resolves to
# itself; a short or odd spelling such as 127.1 or 0 comes out normalised).
# Nothing printed means the name did not resolve. The tests replace this.
resolve_host() { # <host>
  if command -v getent >/dev/null 2>&1; then
    getent ahosts "$1" 2>/dev/null | awk '{print $1}' | sort -u
  elif command -v dscacheutil >/dev/null 2>&1; then
    dscacheutil -q host -a name "$1" 2>/dev/null | awk '/^(ip_address|ipv6_address):/ {print $2}' | sort -u
  fi
}

# The addresses of this machine's own interfaces, one per line. The tests
# replace this.
local_addresses() {
  if command -v ip >/dev/null 2>&1; then
    ip -o addr show 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}'
  elif command -v ifconfig >/dev/null 2>&1; then
    ifconfig 2>/dev/null | awk '/^[[:space:]]+inet6? / {print $2}'
  fi
}

# Words for what an address is on this machine, or nothing (returns 1) when it
# is not this machine: loopback (any 127.0.0.0/8 address, ::1, an IPv4-mapped
# one), unspecified (0.0.0.0, ::), or one of this machine's interface addresses.
address_is_here() { # <address>
  local a own
  a="$(lower "$1")"
  a="${a%%\%*}"
  a="${a#::ffff:}"
  case "$a" in
    127.* | ::1) echo "a loopback address"; return 0 ;;
    0.0.0.0 | :: | 0:0:0:0:0:0:0:0) echo "the unspecified address"; return 0 ;;
  esac
  while read -r own; do
    own="$(lower "$own")"
    own="${own%%\%*}"
    if [ -n "$own" ] && [ "$own" = "$a" ]; then
      echo "an interface address of this machine"
      return 0
    fi
  done < <(local_addresses)
  return 1
}

# Why the probe cannot run for a public origin, or nothing when it can. The
# host is RESOLVED and each address compared with loopback, the unspecified
# address and this machine's own interfaces, so no spelling of "this machine"
# gets past: a request that ends at this machine reaches Caddy through the
# published port, without the edge in between, and its verdict would say
# nothing about the edge. A host that does not resolve is left to the probe
# itself ("no answer").
probe_skip_reason() { # <public origin>
  local origin="${1%/}" host bare address why
  local origin_re='^https?://(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9._-]+)(:[0-9]+)?$'
  if [ -z "$origin" ]; then
    echo "PUBLIC_ORIGIN is unset"
    return 0
  fi
  if ! [[ "$origin" =~ $origin_re ]]; then
    echo "PUBLIC_ORIGIN ($origin) is not a plain http(s) origin of the edge (https://host[:port], no path or user)"
    return 0
  fi
  host="${BASH_REMATCH[1]}"
  host="${host#[}"
  host="${host%]}"
  # `localhost` and `*.localhost` are loopback by RFC 6761 whatever the local
  # resolver says, and a trailing dot or capitals do not change that.
  bare="$(lower "$host")"
  bare="${bare%.}"
  if [ "$bare" = localhost ] || [[ "$bare" == *.localhost ]]; then
    echo "PUBLIC_ORIGIN ($origin) names this machine (loopback), so there is no edge to test through"
    return 0
  fi
  # A literal address is judged as written, whatever the resolver tools of this
  # host are (Git Bash and minimal images have neither getent nor dscacheutil).
  if [[ "$bare" =~ ^[0-9]+$ ]] && [ "${#bare}" -le 10 ]; then
    # a bare number is an IPv4 address in one piece (0, 2130706433)
    local n=$((10#$bare))
    if [ "$n" -lt 16777216 ] || { [ "$n" -ge 2130706432 ] && [ "$n" -lt 2147483648 ]; }; then
      echo "PUBLIC_ORIGIN ($origin) is a loopback or unspecified address, so there is no edge to test through"
      return 0
    fi
  fi
  if [[ "$bare" =~ ^[0-9.]+$ || "$bare" == *:* ]] && why="$(address_is_here "$bare")"; then
    echo "PUBLIC_ORIGIN ($origin) is $why, so there is no edge to test through"
    return 0
  fi
  case "$bare" in
    127.* | 0.* ) echo "PUBLIC_ORIGIN ($origin) is a loopback or unspecified address, so there is no edge to test through"; return 0 ;;
  esac
  while read -r address; do
    [ -n "$address" ] || continue
    if why="$(address_is_here "$address")"; then
      echo "PUBLIC_ORIGIN ($origin) resolves to $address, $why, so there is no edge to test through"
      return 0
    fi
  done < <(resolve_host "$host")
  return 0
}

# The probe URL for the public origin, or nothing when `probe_skip_reason` says
# the probe cannot run.
probe_url() { # <public origin>
  [ -z "$(probe_skip_reason "$1")" ] || return 0
  echo "${1%/}/__edge-probe"
}
