#!/usr/bin/env bash
# The edge probe of deploy/run.sh and deploy/test-proxy-chain.sh (sourced, not
# run). Needs deploy/stack-config.sh for is_cidr, is_ipv4, ip_to_int and int_to_ip.
#
# A real client never has an address inside the compose network. When Caddy
# keys a request by an address inside the stack network (STACK_SUBNET), a proxy
# hop was not recognised as trusted and every client behind it shares one
# rate-limit bucket. Caddy judges this itself and answers the probe URL with a
# verdict, "shared" or "ok", never with an address. The probe has to go through
# the public URL, the way a client reaches the stack: a request from the host to
# 127.0.0.1:8080 skips the edge and says nothing about it.

# Where docker-compose.yml publishes Caddy comes from docker compose config:
# parse_stack_config (deploy/stack-config.sh) sets CADDY_PUBLISHED_PAIRS, one
# "host port" line per published port (* for every interface).

[ -n "${COMPOSE_FILE_ARGS+x}" ] || COMPOSE_FILE_ARGS=()

# Prints the response body of a GET and exits with curl's status. run.sh uses
# curl; the tests replace it to ask from inside a container. A 2xx is an answer.
# A 5xx is an edge in front of a stack that is not up yet: nothing answered for
# the stack (56). A 3xx (47) or a 4xx (22) is an answer asking again will not
# change.
probe_fetch() { # <url>
  local out code
  out="$(curl -sS -m 2 -w '\n%{http_code}' "$1" 2>/dev/null)" || return $?
  code="${out##*$'\n'}"
  out="${out%$'\n'*}"
  case "$code" in
    5??) return 56 ;;
    2??) ;;
    3??) return 47 ;;
    *) return 22 ;;
  esac
  printf '%s\n' "$out"
}

# True for a curl exit that means "nothing answered (yet)", so asking again can
# help: 6 no such host, 7 refused, 28 timeout, 52 empty reply, 56 connection
# reset (also what probe_fetch returns for a 5xx). Any other exit (60 untrusted
# certificate, 35 TLS handshake, 22 an HTTP error such as 404, 47 a redirect,
# 3 bad URL, ...) will not change by asking again.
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
    47) echo "the edge answered with a redirect (HTTP 3xx): set PUBLIC_ORIGIN to the address the edge serves the stack on, usually https (curl exit 47)" ;;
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

# One try, the one place that turns a fetch into a verdict: asks <url> once and
# judges it. Returns 0 trusted, 1 shared, 2 nothing answered (silent: the caller
# decides whether to ask again), 3 not judgeable, 4 trust not checked.
edge_try() { # <url> <stack subnet> <trusted address(es)>
  local status=0
  edge_fetch "$1" || status=$?
  [ "$status" -eq 0 ] || return "$status"
  edge_judge "$1" "$2" "$3"
}

# One-shot probe: edge_try, and says so when nothing answered.
edge_probe() { # <url> <stack subnet> <trusted address(es)>
  local status=0
  edge_check_subnet "$2" || return 3
  edge_try "$1" "$2" "$3" || status=$?
  if [ "$status" -eq 2 ]; then
    echo "[run] edge probe: no answer from $1 (is the stack up and the public URL reachable?)"
  fi
  return "$status"
}

# Lower-cases <text>. tr, not ${v,,}, which bash 3.2 (macOS) does not have.
edge_lower() { # <text>
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

# The addresses `host` resolves to, one per line (a literal address resolves to
# itself). Nothing printed means the name did not resolve, or this host has no
# resolver tool. The tests replace this.
resolve_host() { # <host>
  if command -v getent >/dev/null 2>&1; then
    getent ahosts "$1" 2>/dev/null | awk '{print $1}' | sort -u
  elif command -v dscacheutil >/dev/null 2>&1; then
    dscacheutil -q host -a name "$1" 2>/dev/null | awk '/^(ip_address|ipv6_address):/ {print $2}' | sort -u
  fi
}

# An IPv4 literal in any spelling a URL parser accepts (inet_aton: one to four
# parts, each decimal, 0-octal or 0x-hex; the last part fills the remaining
# bytes) as a dotted quad. Returns 1 when <host> is not written as a number (a
# name), 2 when it is numeric but not a valid address.
edge_ipv4_literal() { # <host>
  local part rest="$1" count=0 value=0 n last room
  # A host is a number only when EVERY label is one (1.2.3.4.5.example.com is a name).
  [[ "$1" =~ ^(0[xX][0-9a-fA-F]*|[0-9]+)(\.(0[xX][0-9a-fA-F]*|[0-9]+))*$ ]] || return 1
  while :; do
    part="${rest%%.*}"
    [[ "$part" =~ ^(0[xX][0-9a-fA-F]*|[0-9]+)$ ]] || return 1
    count=$((count + 1))
    [ "$count" -le 4 ] || return 2
    [ "${#part}" -le 12 ] || return 2
    if [[ "$part" =~ ^0[xX] ]]; then
      [ "${#part}" -gt 2 ] || return 2
      n=$((16#${part:2}))
    elif [[ "$part" =~ ^0[0-9]+$ ]]; then
      [[ "$part" =~ ^0[0-7]+$ ]] || return 2
      n=$((8#$part))
    else
      n=$((10#$part))
    fi
    if [[ "$rest" == *.* ]]; then
      [ "$n" -le 255 ] || return 2
      value=$((value * 256 + n))
      rest="${rest#*.}"
      [ -n "$rest" ] || return 2
    else
      last="$n"
      break
    fi
  done
  # The last part fills the bytes the leading parts did not name.
  room=$((5 - count))
  [ "$last" -lt $((1 << (8 * room))) ] || return 2
  value=$((value * (1 << (8 * room)) + last))
  int_to_ip "$value"
}

# The eight groups of an IPv6 literal, lower case, no leading zeros, joined by
# colons (::1 becomes 0:0:0:0:0:0:0:1). Handles `::` and an IPv4 tail
# (::ffff:127.0.0.1). A zone (%eth0) is dropped. Returns 1 when <text> is not an
# IPv6 address.
edge_ipv6_expand() { # <text>
  local a v4 n head tail group out="" fill i groups=0
  a="$(edge_lower "${1%%\%*}")"
  [[ "$a" =~ ^[0-9a-f:.]+$ && "$a" == *:* ]] || return 1
  if [[ "$a" == *.* ]]; then
    v4="${a##*:}"
    is_ipv4 "$v4" || return 1
    n="$(ip_to_int "$v4")"
    a="${a%:*}:$(printf '%x:%x' $((n >> 16)) $((n & 65535)))"
  fi
  if [[ "$a" == *::* ]]; then
    [[ "${a#*::}" != *::* ]] || return 1
    head="${a%%::*}"
    tail="${a#*::}"
    local head_n=0 tail_n=0
    [ -z "$head" ] || { head_n="${head//[^:]/}"; head_n=$((${#head_n} + 1)); }
    [ -z "$tail" ] || { tail_n="${tail//[^:]/}"; tail_n=$((${#tail_n} + 1)); }
    fill=$((8 - head_n - tail_n))
    [ "$fill" -ge 1 ] || return 1
    a="$head"
    for ((i = 0; i < fill; i++)); do a="${a:+$a:}0"; done
    [ -z "$tail" ] || a="$a:$tail"
  fi
  n="${a//[^:]/}"
  [ "${#n}" -eq 7 ] || return 1
  local IFS=:
  for group in $a; do
    [[ "$group" =~ ^[0-9a-f]{1,4}$ ]] || return 1
    groups=$((groups + 1))
    out="${out:+$out:}$(printf '%x' $((16#$group)))"
  done
  # A trailing colon adds no field to the split above: 1:2:3:4:5:6:7: has seven.
  [ "$groups" -eq 8 ] || return 1
  echo "$out"
}

# Words for what a normalised address is, or nothing (returns 1) when it is not
# this machine. THE one decision about "loopback or unspecified": 127.0.0.0/8,
# 0.0.0.0, ::1, ::, and an IPv4-mapped IPv6 form of those.
# The address is a dotted quad or the output of edge_ipv6_expand. This machine's
# own interface addresses are NOT here: a request to one on the edge port still
# crosses the edge (see probe_skip_reason).
edge_address_is_here() { # <dotted quad or expanded IPv6>
  local a="$1" hi lo
  case "$a" in
    0:0:0:0:0:0:0:0) echo "the unspecified address"; return 0 ;;
    0:0:0:0:0:0:0:1) echo "a loopback address"; return 0 ;;
    0:0:0:0:0:ffff:*:*)
      lo="${a##*:}"
      hi="${a%:*}"
      hi="${hi##*:}"
      a="$(int_to_ip $(((16#$hi << 16) + 16#$lo)))"
      ;;
  esac
  case "$a" in
    *:*) return 1 ;;
    127.*) echo "a loopback address"; return 0 ;;
    0.0.0.0) echo "the unspecified address"; return 0 ;;
  esac
  return 1
}

# A host_ip as compose prints it (quotes, brackets, zone allowed) as a dotted
# quad or an expanded IPv6 address. Returns 1 for * and for anything that is not
# an address.
edge_published_address() { # <host_ip>
  local ip="${1//[\"\']/}" status=0 address
  ip="${ip#[}"
  ip="${ip%]}"
  [ "$ip" != "*" ] || return 1
  address="$(edge_ipv4_literal "$ip")" || status=$?
  if [ "$status" -ne 0 ]; then
    address="$(edge_ipv6_expand "$ip")" || return 1
  fi
  echo "$address"
}

# The proxy's published "host port" lines, the default pair when the caller has
# not read a config.
caddy_published_pairs() {
  caddy_pairs_or_default "${CADDY_PUBLISHED_PAIRS:-}"
}

# The address as written in a URL: IPv6 in brackets.
edge_bracket_host() { # <host>
  if [[ "$1" == *:* ]]; then echo "[$1]"; else echo "$1"; fi
}

# 0 when every "host port" line of <pairs> is bound to loopback only, and there
# is at least one line. A binding to every interface, to an unspecified address,
# to a LAN address or to something that is not an address (`?`) is beyond loopback.
published_on_loopback_only() { # <pairs>
  local host port address why seen=0
  while read -r host port; do
    [ -n "$host" ] || continue
    seen=1
    address="$(edge_published_address "$host")" || return 1
    why="$(edge_address_is_here "$address")" || return 1
    [[ "$why" == *loopback* ]] || return 1
  done <<<"$1"
  [ "$seen" -eq 1 ]
}

# 0 when every port any service publishes is bound to loopback only. Every
# service counts, not only Caddy: a published app port bypasses the proxy, and
# so does any other service a deployment adds (a second Caddy, a renamed proxy,
# an `extends` copy).
stack_published_on_loopback_only() {
  local service host port rest=""
  while read -r service host port; do
    [ -n "$service" ] || continue
    rest+="$host $port"$'\n'
  done <<<"${ALL_PUBLISHED_PAIRS:-}"
  # Every pair, the proxy's included, once; the default pair when nothing is published.
  published_on_loopback_only "${rest:-$(caddy_published_pairs)}"
}

# "service host:port, ..." for the refusal text: every service that publishes,
# the proxy's default pair when the config shows it publishing nothing.
published_where() {
  local service host port out=""
  while read -r service host port; do
    [ -n "$service" ] || continue
    [ "$host" != "*" ] || host="every interface"
    out="${out:+$out, }$service $(edge_bracket_host "$host"):$port"
  done <<<"${ALL_PUBLISHED_PAIRS:-$(caddy_published_pairs | sed 's/^/proxy /')}"
  echo "$out"
}

# The risk every refusal and warning below names, written once.
LAN_RISK="Something here listens beyond loopback (a published port, the host network, or a container with a LAN address), so a LAN client can reach the stack without the edge nginx. Through a published port it arrives at Caddy from the compose gateway (Docker's NAT), which Caddy trusts as its edge; either way it can send any X-Forwarded-For, and per-IP limits (login throttling) can be bypassed."
LAN_FIX="Publish Caddy on 127.0.0.1 and let the edge nginx listen on the LAN address (README, \"Edge nginx\"); do not publish the app. Set ALLOW_LAN_PROXY=1 only for a throwaway stack."

# Decides whether run.sh may publish the stack where compose says. Returns 1 (with
# the reason) unless ALLOW_LAN_PROXY=1, which prints a warning and returns 0.
# Judged: every published port, a service on the host network or sharing a
# container outside the stack, and every network whose driver or options give
# containers a LAN address (macvlan, ipvlan, gateway_mode routed or
# nat-unprotected).
lan_publish_gate() {
  local foreign where="" ports_ok=1 networks
  foreign="$(foreign_network_services)"
  networks="${ALL_NETWORK_OFFENDERS:-}"
  stack_published_on_loopback_only || ports_ok=0
  [ "$ports_ok" -eq 1 ] && [ -z "$foreign" ] && [ -z "$networks" ] && return 0
  [ "$ports_ok" -eq 1 ] || where="$(published_where)"
  [ -z "$foreign" ] || where="${where:+$where, }${foreign//$'\n'/, }"
  [ -z "$networks" ] || where="${where:+$where, }${networks//$'\n'/, }"
  if [ "${ALLOW_LAN_PROXY:-0}" = "1" ]; then
    echo "[run] WARNING: docker-compose exposes the stack beyond loopback ($where) and ALLOW_LAN_PROXY=1 lets it start. $LAN_RISK" >&2
    return 0
  fi
  echo "[run] ERROR: docker-compose publishes the stack beyond loopback, shares the host network or one outside the stack, gives a service a LAN address, or is in a form this script cannot read ($where). $LAN_RISK" >&2
  echo "[run] $LAN_FIX" >&2
  return 1
}

# Returns 1 (with the reason) when another program already answers on a loopback address and port
# Caddy is to be published on. Docker refuses that on Linux, after it stopped the old containers;
# Docker Desktop starts anyway, and the other program keeps receiving the sign-ins.
port_taken_gate() { # <project>
  local host port address ours
  ours="$(dk ps --filter "label=com.docker.compose.project=$1" --format '{{.Ports}}' 2>/dev/null)" || return 0
  while read -r host port; do
    [ -n "$host" ] || continue
    address="$(edge_published_address "$host")" || continue
    [[ "$(edge_address_is_here "$address")" == *loopback* ]] || continue
    host="${host//[\"\'\[\]]/}"
    [[ "$ours" != *"$(edge_bracket_host "$host"):$port->"* ]] || continue
    # shellcheck disable=SC2016
    bounded 3 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>/dev/null || continue
    echo "[run] ERROR: another program already listens on $(edge_bracket_host "$host"):$port, where Caddy is to be published, and would receive sign-ins meant for this stack. Stop it, or set another port (CADDY_PORT in .env; README, \"Published port\"). Nothing was changed" >&2
    return 1
  done <<<"$(caddy_published_pairs)"
}

# "service network_mode: <mode> (why)" for every service on the host network or
# sharing a container that is not a service of this config (`container:<name>`
# is never one). Nothing when none.
foreign_network_services() {
  local service mode
  while read -r service mode; do
    [ -n "$service" ] || continue
    case "$mode" in
      host) echo "$service network_mode: host (listens on every host interface)" ;;
      container:*) echo "$service network_mode: $mode (shares the network of a container outside this stack)" ;;
    esac
  done <<<"${ALL_NETWORK_MODES:-}"
}

# Runs a command for at most <seconds>, then kills it: the status is 124 when it
# ran out. Pure bash (macOS has no `timeout`). Its output goes where the caller's
# goes; a trapped signal in the caller does not end the wait.
bounded() { # <seconds> <command...>
  local secs="$1" pid watcher rc=0 me="${BASHPID:-}" had_m=0
  shift
  "$@" </dev/null &
  pid=$!
  # The watcher is a program of its own (sh, exec'd), not a subshell: a subshell
  # keeps a saved copy of every descriptor the caller redirected (the pipe of a
  # `$(... 2>&1 >/dev/null)`) and would hold it for the whole timeout, while an
  # exec'd one has none (stdin, stdout and stderr are /dev/null). It is a process
  # group of its own, so ending it is one signal to the group: its `sleep` ends
  # with it, whatever instant the signal lands (a trap in the watcher cannot
  # promise that). It kills only a process that is still this shell's child:
  # after the command has ended and its pid was reused, the KILL would hit a
  # stranger.
  case "$-" in *m*) had_m=1 ;; esac
  set -m
  sh -c 'sleep "$1"
    kill -0 "$2" 2>/dev/null || exit 0
    parent="$(ps -o ppid= -p "$2" 2>/dev/null)" || parent=""
    parent="$(echo $parent)"
    [ -z "$parent" ] || [ -z "$3" ] || [ "$parent" = "$3" ] || exit 0
    kill -KILL "$2" 2>/dev/null' _ "$secs" "$pid" "$me" </dev/null >/dev/null 2>&1 &
  watcher=$!
  [ "$had_m" -eq 1 ] || set +m
  while :; do
    { wait "$pid" && rc=0 || rc=$?; } 2>/dev/null
    kill -0 "$pid" 2>/dev/null || break
  done
  kill -TERM -- "-$watcher" 2>/dev/null || kill -TERM "$watcher" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  [ "$rc" -ne 137 ] || rc=124
  return "$rc"
}

# Sets <variable> to the numeric setting <name> (an environment variable): whole
# seconds, digits only, clamped to <min>..<max>. Anything else (empty, inf, nan,
# a sign, a fraction, hex) gives <default>. With `warn`, a value that was set but
# is not used as written is said on stderr.
knob() { # <variable> <setting name> <default> <min> <max> [warn]
  # Names of their own: printf -v must not land on a local of this function.
  local _knob_raw="${!2:-}" _knob_val="$3"
  if [[ "$_knob_raw" =~ ^[0-9]{1,9}$ ]]; then
    _knob_val=$((10#$_knob_raw))
    ((_knob_val >= $4)) || _knob_val=$4
    ((_knob_val <= $5)) || _knob_val=$5
  fi
  if [ "${6:-}" = warn ] && [ -n "$_knob_raw" ] && [ "$_knob_raw" != "$_knob_val" ]; then
    echo "[run] WARNING: $2=$_knob_raw is not a whole number of seconds from $4 to $5: using $_knob_val" >&2
  fi
  printf -v "$1" '%s' "$_knob_val"
}

# Every docker call of the live check goes through here. It is bounded
# (DOCKER_CALL_TIMEOUT seconds, default 60, 1 to 600). The Docker CLI turns INT
# and TERM back on even when the shell ignores them, so a call that a signal
# ended (exit 130 or 143) is made again; those calls do not count as a try of the
# caller (at most DK_SIGNAL_RETRIES in a row).
DK_SIGNAL_RETRIES=20
dk() { # <docker arguments>
  local rc signals=0 secs
  knob secs DOCKER_CALL_TIMEOUT 60 1 600
  while :; do
    rc=0
    bounded "$secs" docker "$@" || rc=$?
    case "$rc" in
      130|143) signals=$((signals + 1)); [ "$signals" -le "$DK_SIGNAL_RETRIES" ] || return "$rc" ;;
      *) return "$rc" ;;
    esac
  done
}

# Runs dk with the longer timeout of a stop (DOCKER_STOP_TIMEOUT seconds, default
# 120, 1 to 600): a stop waits for each container's own grace period.
dk_stop() { # <docker arguments>
  local DOCKER_CALL_TIMEOUT
  knob DOCKER_CALL_TIMEOUT DOCKER_STOP_TIMEOUT 120 1 600
  dk "$@"
}

# Sets MONO_NOW to whole seconds of a clock that does not step: the uptime in
# $MONO_UPTIME_FILE (/proc/uptime: CLOCK_BOOTTIME, read without a fork), else
# $SECONDS. Every deadline and grace in deploy/ is measured with it, never with
# $SECONDS alone: bash derives $SECONDS from the wall clock, so a step back (NTP, a
# resume) makes it negative, and a grace written as "until 0" then reads as still open.
# One scale per process: an uptime that stops reading after it read once counts as
# the end of time, never as $SECONDS.
mono_seconds() {
  local up=""
  { read -r up _ <"${MONO_UPTIME_FILE:-/proc/uptime}"; } 2>/dev/null || up=""
  up="${up%%.*}"
  if [[ "$up" =~ ^[0-9]+$ ]]; then
    MONO_NOW="$up"; MONO_BASE=uptime
  elif [ "${MONO_BASE:-}" = uptime ]; then
    # The uptime read before and cannot now: $SECONDS is a different scale, so every
    # deadline and grace stored earlier would be compared across scales. Time is taken
    # as far past them all, which ends a grace and a deadline.
    MONO_NOW=$((1 << 60))
  else
    MONO_NOW="$SECONDS"; MONO_BASE=seconds
  fi
}

# What `docker inspect` is asked for, one line per container:
#   <id> <name> <state> <restart policy> <network mode> <compose service or -> then
#   publishall (-P), <HostIp>|<HostPort>/<containerPort>/<proto> for every binding in
#   HostConfig.PortBindings (what was configured: it holds in every state) and in
#   NetworkSettings.Ports (what is bound now: empty while the container waits to
#   restart or is paused), `oneoff` for a `compose run` container, and net:<id>
#   for each attached network (its id; Docker leaves the id empty on a container that
#   was created and never started, then the name, URL-escaped). The network mode is
#   URL-escaped too (it can name a network), and the service label is quoted: a space
#   or line break in any of them would shift or split the fields.
INSPECT_FORMAT='{{.Id}} {{.Name}} {{.State.Status}} {{or .HostConfig.RestartPolicy.Name "-"}} {{urlquery .HostConfig.NetworkMode}} {{with index .Config.Labels "com.docker.compose.service"}}{{printf "%q" .}}{{else}}-{{end}}{{if .HostConfig.PublishAllPorts}} publishall{{end}}{{if eq (index .Config.Labels "com.docker.compose.oneoff") "True"}} oneoff{{end}}{{range $p, $b := .HostConfig.PortBindings}}{{range $b}} {{.HostIp}}|{{.HostPort}}/{{$p}}{{end}}{{end}}{{range $p, $b := .NetworkSettings.Ports}}{{range $b}} {{.HostIp}}|{{.HostPort}}/{{$p}}{{end}}{{end}}{{range $n, $v := .NetworkSettings.Networks}} net:{{if $v.NetworkID}}{{$v.NetworkID}}{{else}}{{urlquery $n}}{{end}}{{end}}'

# One "<id> <description>" line per container that is, or can come back as, a
# listener beyond loopback, from the lines of INSPECT_FORMAT and the verdicts of
# live_network_verdicts ("<network> <reason>", or "<network> ?" when it could
# not be read). A container counts when it runs, is restarting or is paused, and
# when it is stopped but its restart policy (always, unless-stopped, on-failure)
# can start it again (a daemon restart, a reboot). A stopped container with
# restart policy `no` is not counted: it is what this gate leaves behind after an
# offence (see live_stop_offenders), and nothing starts it again without an
# operator command. A container whose compose service the config does not name
# is an orphan `up --remove-orphans` removes: it is skipped until
# LIVE_ORPHAN_GRACE_UNTIL (a mono_seconds value; empty means no grace at all) has
# passed, so the poll does not refuse a stack for a container compose is about to
# remove. A one-off container
# (`compose run`) is never removed that way and is judged from the first poll.
live_exposure_offenders() { # <inspect lines> <network verdicts>
  local lines="$1" verdicts="$2" id name state restart mode service rest tok hostip port target oid oname ok vname vreason
  local alive ref in_grace=0
  if [ -n "${LIVE_ORPHAN_GRACE_UNTIL:-}" ]; then
    mono_seconds
    if [ "$MONO_NOW" -lt "$LIVE_ORPHAN_GRACE_UNTIL" ] 2>/dev/null; then in_grace=1; fi
  fi
  while read -r id name state restart mode service rest; do
    [ -n "$id" ] || continue
    name="${name#/}"
    net_ref "$mode"
    mode="$ref"
    service="${service#\"}"
    service="${service%\"}"
    case "$state" in
      running|restarting|paused) alive=1 ;;
      *)
        alive=0
        case "$restart" in always|unless-stopped|on-failure) ;; *) continue ;; esac ;;
    esac
    if [ -n "${ALL_SERVICES:-}" ] && [ "$service" != "-" ] && [ "$in_grace" -eq 1 ] &&
       ! grep -qxF -- "$service" <<<"$ALL_SERVICES" && [[ " $rest " != *" oneoff "* ]]; then
      continue
    fi
    case "$mode" in
      host) echo "$id $name network_mode: host" ;;
      container:*)
        target="${mode#container:}"; ok=0
        while read -r oid oname _; do
          [ -n "$oid" ] && [ -n "$target" ] || continue
          oname="${oname#/}"
          # An id prefix counts only at the 12 characters docker prints, so a short name like `db` cannot match by accident.
          [ "${#target}" -lt 12 ] || case "$oid" in "$target"*) ok=1 ;; esac
          [ "$oname" != "$target" ] || ok=1
        done <<<"$lines"
        [ "$ok" -eq 1 ] || echo "$id $name network_mode: $mode (a container outside the project)" ;;
    esac
    for tok in $rest; do
      case "$tok" in
        publishall) echo "$id $name publishes every exposed port (-P) on every interface" ;;
        oneoff) ;;
        net:*)
          while read -r vname vreason; do
            [ "${tok#net:}" = "$vname" ] || continue
            if [ "$vreason" = "?" ]; then
              [ "$alive" -eq 0 ] || echo "$id $name network $(network_label "$vname") could not be inspected"
            else
              echo "$id $name network $(network_label "$vname"): $vreason"
            fi
          done <<<"$verdicts" ;;
        *)
          hostip="${tok%%|*}"; port="${tok#*|}"; port="${port%%/*}"
          case "$hostip" in 127.*|::1) continue ;; esac
          [ -n "$hostip" ] || hostip="0.0.0.0"
          echo "$id $name $(edge_bracket_host "$hostip"):$port" ;;
      esac
    done
  done <<<"$lines"
}

# Sets ref to what docker is asked for: a network id as it is, a URL-escaped name
# (see INSPECT_FORMAT) decoded.
net_ref() { # <network token>
  local raw="${1//+/ }"
  case "$1" in
    *%*|*+*) printf -v ref '%b' "${raw//%/\\x}" ;;
    *) ref="$1" ;;
  esac
}

# The name of a network for a message: as written when it is plain, quoted
# otherwise (a name can hold a line break), the token as given when it cannot be read.
network_label() { # <network token>
  local label ref
  net_ref "$1"
  label="$(dk network inspect -f '{{printf "%q" .Name}}' "$ref" 2>/dev/null)" || { echo "$1"; return 0; }
  case "$label" in
    \"*\") [[ "${label:1:${#label}-2}" =~ ^[A-Za-z0-9_.-]+$ ]] && label="${label:1:${#label}-2}" ;;
  esac
  echo "${label:-$1}"
}

# 0 when <lines> (docker inspect output) holds one line per id in <ids>, each starting
# with its id. A line break in a label splits a record in two and loses the fields
# after it, so the lines cannot be judged.
live_lines_ok() { # <ids> <lines>
  local id n=0 line found
  for id in $1; do
    n=$((n + 1))
    found=0
    while read -r line _; do
      case "$line" in "$id"*) found=1 ;; esac
    done <<<"$2"
    [ "$found" -eq 1 ] || return 1
  done
  [ "$(grep -c . <<<"$2")" -eq "$n" ]
}

# Reads the project's containers, every state, into LIVE_LINES. A container that
# vanishes between the list and the inspect (a one-off container, an orphan being
# removed) is not an error, and neither is one failed call of the daemon: the
# list is read again, up to three lists a second apart. Returns 1 when the
# containers could not be listed, 2 when they could not be inspected, both
# after the last list, 3 when the lines cannot be matched to the containers (a
# line break in a label), with the ids in LIVE_IDS.
live_snapshot() {
  local tries=0 ids id line failed status=1
  while [ "$tries" -lt 3 ]; do
    [ "$tries" -eq 0 ] || sleep 1
    tries=$((tries + 1))
    if [ -n "${PROJECT:-}" ]; then
      ids="$(dk ps -a -q --filter "label=com.docker.compose.project=$PROJECT")" || { status=1; continue; }
    else
      ids="$(dk compose ps -a -q)" || { status=1; continue; }
    fi
    LIVE_LINES=""
    LIVE_IDS=""
    [ -n "$ids" ] || return 0
    LIVE_IDS="$ids"
    # shellcheck disable=SC2086
    if LIVE_LINES="$(dk inspect -f "$INSPECT_FORMAT" $ids 2>/dev/null)"; then
      live_lines_ok "$ids" "$LIVE_LINES" || return 3
      return 0
    fi
    LIVE_LINES=""; failed=0
    for id in $ids; do
      if line="$(dk inspect -f "$INSPECT_FORMAT" "$id" 2>/dev/null)"; then
        LIVE_LINES+="$line"$'\n'
      else
        failed=1
      fi
    done
    if [ "$failed" -eq 0 ]; then
      live_lines_ok "$ids" "$LIVE_LINES" || return 3
      return 0
    fi
    status=2
  done
  LIVE_LINES=""
  return "$status"
}
# "<network> <reason>" for every network the lines are attached to that
# network_lan_reason refuses, and "<network> ?" for one that cannot be read.
live_network_verdicts() { # <inspect lines>
  local name out driver opts why ref
  while read -r name; do
    [ -n "$name" ] || continue
    net_ref "$name"
    if ! out="$(dk network inspect -f '{{.Driver}} {{json .Options}}' "$ref" 2>/dev/null)"; then
      echo "$name ?"
      continue
    fi
    read -r driver opts <<<"$out"
    why="$(network_lan_reason "$driver" "$opts")" || continue
    echo "$name $why"
  done <<<"$(printf '%s\n' "$1" | tr ' ' '\n' | sed -n 's/^net://p' | sort -u)"
}

# The offenders of the project now, as "<id> <description>" lines (id `-` for a
# problem that is not one container). Returns 0 and prints nothing when clean.
live_exposure_find() {
  local status=0 verdicts id
  live_snapshot || status=$?
  case "$status" in
    1) echo "- the containers of the project could not be listed"; return 0 ;;
    2) echo "- the containers of the project could not be inspected"; return 0 ;;
    3) for id in $LIVE_IDS; do echo "$id $id a label holds a line break, so the container cannot be judged: remove or relabel it"; done; return 0 ;;
  esac
  [ -n "$LIVE_LINES" ] || return 0
  verdicts="$(live_network_verdicts "$LIVE_LINES")"
  live_exposure_offenders "$LIVE_LINES" "$verdicts" | awk '!seen[$0]++'
}

# What a failed call says: the exit status always, Docker's own message when it
# printed one.
failure_note() { # <exit status> <message>
  echo "exit status $1${2:+: $(printable <<<"$2")}"
}

# One round of neutralising: restart policy `no` first (so a daemon restart or a
# reboot cannot bring them back, and a container in restart back-off does not
# start again between two commands), unpause (a paused container ignores a stop),
# then stop. Prints an ERROR with the exit status and Docker's own message for
# each command that failed. A stop gets longer than a read: it waits for the
# container's own grace period.
live_stop_pass() { # <container ids>
  local id out rc
  rc=0
  out="$(dk update --restart=no "$@" 2>&1 >/dev/null)" || rc=$?
  [ "$rc" -eq 0 ] ||
    echo "[run] ERROR: \`docker update --restart=no\` failed for $* ($(failure_note "$rc" "$out")). A container can start again after a daemon restart" >&2
  for id in "$@"; do
    [ "$(dk inspect -f '{{.State.Status}}' "$id" 2>/dev/null)" = paused ] || continue
    rc=0
    out="$(dk unpause "$id" 2>&1 >/dev/null)" || rc=$?
    [ "$rc" -eq 0 ] || echo "[run] ERROR: could not unpause $id ($(failure_note "$rc" "$out"))" >&2
  done
  rc=0
  out="$(dk_stop stop "$@" 2>&1 >/dev/null)" || rc=$?
  [ "$rc" -eq 0 ] || echo "[run] ERROR: \`docker stop\` failed for $* ($(failure_note "$rc" "$out"))" >&2
}

# Stops the offending containers for good (live_stop_pass), then looks again.
# A container still listening or back, or one that appeared after the snapshot,
# gets a second pass. When a look cannot read the containers (a "-" line), the
# offenders are not known to be stopped: the second pass covers the original ids
# too. What is still wrong after the second pass is named in an ERROR. The rest
# of the project is stopped by the caller.
live_stop_offenders() { # <container ids>
  local ids="$*" found left unread name
  [ "$#" -gt 0 ] || return 0
  for _ in 1 2; do
    # shellcheck disable=SC2086
    live_stop_pass $ids
    LIVE_ORPHAN_GRACE_UNTIL=""
    # A look a signal cut (no output, a status) is not a clean look: it is unread.
    found="$(live_exposure_find)" || found="- the look was cut short (exit status $?)"
    left="$(awk '$1 != "-" && !seen[$2]++' <<<"$found")"
    unread="$(awk '$1 == "-"' <<<"$found")"
    [ -z "$left" ] && [ -z "$unread" ] && return 0
    ids="$(awk '{print $1}' <<<"$left" | sort -u | tr '\n' ' ')${unread:+$*}"
  done
  while read -r _ name _; do
    [ -z "$name" ] || echo "[run] ERROR: $name is still listening or can start again: stop it by hand (docker update --restart=no $name; docker stop $name)" >&2
  done <<<"$left"
  [ -z "$unread" ] ||
    echo "[run] ERROR: the containers could not be read again after the stop, so $* may still be listening or can start again: stop them by hand (docker update --restart=no <id>; docker stop <id>)" >&2
}
# After `up`: judges what is LISTENING or can come back, whatever started it (an
# old container `--no-recreate` kept, one in restart back-off or paused, an
# orphan the config no longer names, network_mode, a network with a LAN
# address). See live_exposure_offenders for what counts. On an offence the
# offenders are neutralised (live_stop_offenders), the rest of the project is
# stopped (not removed: volumes stay) and this returns 1, naming each. A caller
# that has `up` running sets LIVE_BEFORE_STOP to a command that ends it first.
# ALLOW_LAN_PROXY=1 prints the same findings as one warning and lets the stack
# run; a warning is printed again only when the findings change.
live_exposure_gate() {
  local bad ids rc stop=(compose ${COMPOSE_FILE_ARGS[@]+"${COMPOSE_FILE_ARGS[@]}"} --profile "*") out looks=0 find_rc
  # A look a signal cut (a status, no usable output) is made again, three times.
  while :; do
    find_rc=0
    bad="$(live_exposure_find)" || find_rc=$?
    looks=$((looks + 1))
    [ "$find_rc" -ne 0 ] || break
    [ "$looks" -lt 3 ] || break
  done
  if [ "$find_rc" -ne 0 ]; then
    # With ALLOW_LAN_PROXY=1 nothing is stopped, so a look that could not be read
    # says nothing: what was warned stays, and nothing is warned again for it.
    [ "${ALLOW_LAN_PROXY:-0}" != "1" ] || return 0
    bad="- the look was cut short (exit status $find_rc)"
  elif [ -z "$bad" ]; then
    LIVE_WARNED=""
    return 0
  fi
  if [ "${ALLOW_LAN_PROXY:-0}" = "1" ]; then
    if [ "$bad" != "${LIVE_WARNED:-}" ]; then
      LIVE_WARNED="$bad"
      echo "[run] WARNING: after start, the project listens beyond loopback or could not be judged, and ALLOW_LAN_PROXY=1 lets it run:" >&2
      sed 's/^[^ ]* /[run]   /' <<<"$bad" >&2
      echo "[run] $LAN_RISK" >&2
    fi
    return 0
  fi
  echo "[run] ERROR: after start, the project listens beyond loopback, can start listening again, or could not be judged:" >&2
  sed 's/^[^ ]* /[run]   /' <<<"$bad" >&2
  echo "[run] $LAN_RISK Stopping the project (containers kept, volumes kept; the offenders get restart policy no)." >&2
  [ -z "${PROJECT:-}" ] || stop=(compose ${COMPOSE_FILE_ARGS[@]+"${COMPOSE_FILE_ARGS[@]}"} -p "$PROJECT" --profile "*")
  # `up` may still be starting containers: end it first, or it starts one again after the stop.
  [ -z "${LIVE_BEFORE_STOP:-}" ] || "$LIVE_BEFORE_STOP"
  ids="$(awk '$1 != "-" {print $1}' <<<"$bad" | sort -u)"
  # shellcheck disable=SC2086
  live_stop_offenders $ids
  # Compose stop skips an orphan and a service under an inactive profile it was not asked for: the offenders were stopped above.
  # Its output is captured like every other call's: the Docker CLI exits on a write error.
  rc=0
  out="$(dk_stop "${stop[@]}" stop 2>&1)" || rc=$?
  [ -z "$out" ] || printable <<<"$out" >&2
  [ "$rc" -ne 0 ] || LIVE_STOPPED=1
  [ "$rc" -eq 0 ] || echo "[run] ERROR: \`docker ${stop[*]} stop\` failed ($(failure_note "$rc" "")): stop the project by hand" >&2
  echo "[run] Fix docker-compose.yml so nothing listens beyond 127.0.0.1 and run deploy/run.sh again, or set ALLOW_LAN_PROXY=1 for a throwaway stack." >&2
  return 1
}

# 0 when <address> (normalised) and <port> are where compose publishes Caddy on
# one specific interface address: a request there reaches Caddy without the edge.
# A `*` pair (every interface, reachable only with ALLOW_LAN_PROXY=1) matches no
# named host: the name may lead through an edge, and the probe then tells.
edge_is_published_address() { # <normalised address> <port>
  local host port published
  [ -n "$2" ] || return 1
  while read -r host port; do
    [ -n "$host" ] || continue
    published="$(edge_published_address "$host")" || continue
    [ "$port" = "$((10#$2))" ] && [ "$published" = "$1" ] && return 0
  done <<<"$(caddy_published_pairs)"
  return 1
}

# Why the probe cannot run for a public origin, or nothing when it can. Decided
# once, here:
#   - the origin is unset or not a plain http(s) origin;
#   - the host is `localhost` (any spelling), or an address in any spelling
#     (hex, octal, short, expanded or mapped IPv6) that is loopback or
#     unspecified, or a name that RESOLVES to one: that request ends at this
#     machine;
#   - the host is one specific address compose publishes Caddy on, on that port
#     (CADDY_PUBLISHED_PAIRS): a request there reaches Caddy without the edge.
#     Another host on that port, or the same host on another port, crosses an
#     edge and is probed.
# A machine's own interface address on any other port is probed: on a single
# host the edge nginx listens on that address (443) and the request crosses it.
# A host that does not resolve is left to the probe itself ("no answer").
probe_skip_reason() { # <public origin>
  local origin="${1%/}" host bare port address why status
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
  port="${BASH_REMATCH[2]#:}"
  host="${host#[}"
  host="${host%]}"
  # `localhost` and `*.localhost` are loopback by RFC 6761 whatever the local
  # resolver says, and a trailing dot or capitals do not change that.
  bare="$(edge_lower "$host")"
  bare="${bare%.}"
  if [ "$bare" = localhost ] || [[ "$bare" == *.localhost ]]; then
    echo "PUBLIC_ORIGIN ($origin) names this machine (loopback), so there is no edge to test through"
    return 0
  fi
  # A literal address is judged as written, whatever the resolver tools of this
  # host are (Git Bash and minimal images have neither getent nor dscacheutil).
  status=0
  address="$(edge_ipv4_literal "$bare")" || status=$?
  if [ "$status" -eq 2 ]; then
    echo "PUBLIC_ORIGIN ($origin) is not a valid address, so the probe cannot tell where it leads"
    return 0
  fi
  if [ "$status" -eq 1 ]; then
    address="$(edge_ipv6_expand "$bare")" || address=""
  fi
  if [ -n "$address" ] && why="$(edge_address_is_here "$address")"; then
    echo "PUBLIC_ORIGIN ($origin) is $why, so there is no edge to test through"
    return 0
  fi
  if [ -n "$address" ] && edge_is_published_address "$address" "$port"; then
    echo "PUBLIC_ORIGIN ($origin) is $address on port $((10#$port)), where docker-compose publishes Caddy: a request there reaches Caddy without the edge, so it cannot test the edge"
    return 0
  fi
  while read -r address; do
    [ -n "$address" ] || continue
    if [[ "$address" == *:* ]]; then
      address="$(edge_ipv6_expand "$address" || echo "$address")"
    fi
    if why="$(edge_address_is_here "$address")"; then
      echo "PUBLIC_ORIGIN ($origin) resolves to $address, $why, so there is no edge to test through"
      return 0
    fi
    if edge_is_published_address "$address" "$port"; then
      echo "PUBLIC_ORIGIN ($origin) resolves to $address on port $((10#$port)), where docker-compose publishes Caddy: a request there reaches Caddy without the edge, so it cannot test the edge"
      return 0
    fi
  done < <(resolve_host "$host")
  return 0
}

# Words for a public origin that names this machine where Caddy is not published, or nothing. A
# warning, not a refusal: an SSH tunnel or a proxy of yours may forward to it. Without one the
# place is free, and another account on this host can listen there. An origin written as an address
# is compared by address and port; one written as a name (localhost) needs Caddy on 127.0.0.1.
loopback_port_problem() { # <public origin> <its probe_skip_reason>
  local origin="${1%/}" port name address="" host published bound ports="" where=""
  case "$2" in *"names this machine"* | *"loopback address"* | *"unspecified address"*) ;; *) return 0 ;; esac
  [[ "$origin" =~ ^https?://(\[[^]]*\]|[^:/]+)(:([0-9]+))?$ ]] || return 0
  name="${BASH_REMATCH[1]}"
  port="${BASH_REMATCH[3]}"
  if [ -n "$port" ]; then
    port=$((10#$port))
  else
    case "$origin" in https:*) port=443 ;; *) port=80 ;; esac
  fi
  address="$(edge_published_address "$name")" || address=""
  while read -r host published; do
    [ -n "$host" ] || continue
    ports="${ports:+$ports, }$published"
    where="${where:+$where, }$(edge_bracket_host "$host"):$published"
    [ "$published" = "$port" ] || continue
    [ "$host" != "*" ] || return 0
    bound="$(edge_published_address "$host")" || continue
    if [ -z "$address" ]; then
      case "$bound" in 127.0.0.1 | 0.0.0.0) return 0 ;; *) continue ;; esac
    fi
    case "$bound" in
      "$address") return 0 ;;
      0.0.0.0) [[ "$address" == *:* ]] || return 0 ;;
      0:0:0:0:0:0:0:0) [[ "$address" != *:* ]] || return 0 ;;
    esac
  done <<<"$(caddy_published_pairs)"
  case ", $ports," in
    *", $port,"*) where="$where only" ;;
    *) where="port $ports" ;;
  esac
  echo "PUBLIC_ORIGIN ($origin) is on this machine at port $port, but Caddy is published on $where. Unless you forward it there yourself (an SSH tunnel, a proxy of yours), nothing of this stack listens at that address and another account on this host can, and receive a sign-in: set PUBLIC_ORIGIN in .env to where Caddy is published (README, \"Published port\")."
}

# The probe URL for a public origin that `probe_skip_reason` allows.
probe_url() { # <public origin>
  echo "${1%/}/__edge-probe"
}
