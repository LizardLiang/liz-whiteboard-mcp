#!/usr/bin/env bash
# Reading the stack's network settings, for deploy/run.sh, deploy/edge-probe.sh
# and the deploy/test-*.sh scripts (sourced, not run): IPv4 and CIDR helpers,
# the values `docker compose config` resolved, and the comparison with the
# network Docker already has.

# Where Caddy listens when `docker compose config` shows no port for the proxy
# service (network_mode: host): Caddy's own port in deploy/Caddyfile, so CADDY_PORT,
# which moves the published port only, does not move these.
STACK_DEFAULT_PROJECT=liz-whiteboard-stack
CADDY_DEFAULT_HOST_IP=127.0.0.1
CADDY_DEFAULT_PORT=8080

# Text another account may have chosen (compose's or docker's messages, container output) reaches
# the terminal and the logs without control characters: C0 but tab and newline, DEL and UTF-8
# encoded C1 become '?'. run.sh's trust check has its own copy, trust_printable, because it runs
# before anything is sourced.
printable() {
  LC_ALL=C sed $'s/\302[\200-\237]/?/g' | LC_ALL=C tr '\000-\010\013-\037\177' '?'
}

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

# The whole value of the environment variable <key> of <service>, quotes dropped
# (nothing when it has none). Compose folds a long value onto lines indented
# deeper than the key, and writes a value with a line break as a block scalar
# (`|-`) whose lines are indented deeper too: every such line is joined to the
# value by a space, so nothing after the first line is lost.
config_env_value() { # <service> <key> <compose config text>
  awk -v svc="$1" -v key="$2" '
    function lead(s) { match(s, /^ */); return RLENGTH }
    on {
      if ($0 ~ /^ *$/ || lead($0) > 6) {
        s = $0; sub(/^ +/, "", s)
        if (s != "") v = (v == "" ? s : v " " s)
        next
      }
      exit
    }
    /^services:/ { in_services = 1; next }
    /^[^ ]/ { in_services = 0 }
    !in_services { next }
    /^  [^ ]/ { cur = $0; sub(/^ +/, "", cur); sub(/:.*/, "", cur); gsub(/["\047]/, "", cur); next }
    cur == svc && index($0, "      " key ":") == 1 {
      v = substr($0, length(key) + 8); sub(/^ +/, "", v)
      if (v ~ /^[|>]/) v = ""
      on = 1
    }
    END { if (on) print v }
  ' <<<"$3" | tr -d "\"'"
}

# What `docker compose --profile '*' config --no-env-resolution` resolves: the
# one view the gate judges. `--profile '*'` lists every service, including one
# under a `profiles:` entry that is not active (`docker compose up <name>`
# starts it anyway). The flag first exists in Compose v2.35.0. `ports:` never
# depends on an env_file's contents, and `${VAR}` interpolation still applies.
# Compose v5.0.0 and later also tolerate an env_file missing on this host with
# the flag; v2.35 to v2.40.3 still fail on one. The gate refuses every env_file.
# There is no second attempt with a smaller view: when this
# cannot build the config (a compose without the flag, bad YAML, a missing
# `extends` or env_file), or the config has no `services:`, it prints compose's
# error and returns 1. A hint follows only when the error is the known cause.
stack_compose_config() {
  local out err err_file saved_int saved_term
  saved_int="$(trap -p INT)"
  saved_term="$(trap -p TERM)"
  err_file="$(mktemp)" || { echo "[run] ERROR: cannot create a temporary file to read the compose config" >&2; return 1; }
  trap 'rm -f "$err_file"; exit 130' INT TERM
  if out="$(GIT_TERMINAL_PROMPT=0 docker compose --profile '*' config --no-env-resolution 2>"$err_file")" && grep -q '^services:' <<<"$out"; then
    rm -f "$err_file"
    eval "${saved_int:-trap - INT}"; eval "${saved_term:-trap - TERM}"
    printf '%s\n' "$out"
    return 0
  fi
  err="$(cat "$err_file")"
  rm -f "$err_file"
  eval "${saved_int:-trap - INT}"; eval "${saved_term:-trap - TERM}"
  echo "[run] ERROR: \`docker compose --profile '*' config --no-env-resolution\` did not give a readable config, so the ports it publishes cannot be judged:" >&2
  printf '%s\n' "${err:-(no error output, and no services in the config)}" | printable >&2
  case "$err" in
    *"unknown flag: --no-env-resolution"*)
      echo "[run] this Docker Compose ($(docker compose version --short 2>/dev/null || echo unknown)) lacks --no-env-resolution: it needs Compose v2.35.0 or newer" >&2 ;;
    *"env file "*"not found"*|*"env_file"*"not found"*)
      echo "[run] remove the env_file from the compose file (the content gate refuses every env_file)" >&2 ;;
  esac
  return 1
}

# The service names of a compose config, one per line.
service_names() { # <compose config text>
  awk '
    /^services:/ { in_services = 1; next }
    /^[^ ]/ { in_services = 0 }
    in_services && /^  [^ ]/ { n = $0; sub(/^ +/, "", n); sub(/:.*/, "", n); gsub(/["\047]/, "", n); print n }
  ' <<<"$1"
}

# The first ipv4_address a service pins on a network, quotes dropped (nothing when
# it pins none).
service_ipv4_address() { # <service> <compose config text>
  awk -v svc="$1" '
    /^services:/ { in_services = 1; next }
    /^[^ ]/ { in_services = 0 }
    !in_services { next }
    /^  [^ ]/ { cur = $0; sub(/^ +/, "", cur); sub(/:.*/, "", cur); gsub(/["\047]/, "", cur); next }
    cur == svc && /^        ipv4_address:/ { v = $2; gsub(/["\047]/, "", v); print v; exit }
  ' <<<"$2"
}

# "network driver options" for every network under the top-level `networks:` of
# a compose config: the driver is `-` when none is set, the options are the
# `key: value` pairs of driver_opts on one line.
config_networks() { # <compose config text>
  awk '
    function flush() { if (cur != "") print cur, (driver == "" ? "-" : driver), opts; cur = ""; driver = ""; opts = ""; in_opts = 0 }
    /^networks:/ { in_networks = 1; next }
    /^[^ ]/ { flush(); in_networks = 0 }
    !in_networks { next }
    /^  [^ ]/ { flush(); cur = $0; sub(/^ +/, "", cur); sub(/:.*/, "", cur); gsub(/["\047]/, "", cur); next }
    /^    driver:/ { driver = $2; gsub(/["\047]/, "", driver); in_opts = 0; next }
    /^    driver_opts:/ { in_opts = 1; next }
    /^    [^ ]/ { in_opts = 0; next }
    in_opts && /^      [^ ]/ { line = $0; sub(/^ +/, "", line); opts = opts " " line }
    END { flush() }
  ' <<<"$1"
}

# Words for why a network gives its containers an address beyond the host's own
# NAT bridge (macvlan and ipvlan put them on the LAN, `host` shares the host's
# stack, a bridge with gateway_mode routed or nat-unprotected lets a remote host
# reach any container port by routing), or nothing (returns 1). Read from a
# compose config (`key: value`) and from `docker network inspect` JSON alike.
network_lan_reason() { # <driver> <options text>
  local re='gateway_mode_ipv([46])[^a-z]{1,6}(routed|nat-unprotected)'
  case "$1" in macvlan|ipvlan|host) echo "driver $1"; return 0 ;; esac
  if [[ "$2" =~ $re ]]; then
    echo "gateway_mode_ipv${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
    return 0
  fi
  return 1
}

# "network NAME: reason" for every network of a compose config that
# network_lan_reason refuses. Nothing when none.
config_network_offenders() { # <compose config text>
  local name driver opts why
  while read -r name driver opts; do
    [ -n "$name" ] || continue
    why="$(network_lan_reason "$driver" "$opts")" || continue
    echo "network $name: $why"
  done <<<"$(config_networks "$1")"
}

# "service mode" for every service that sets network_mode (one line each).
service_network_modes() { # <compose config text>
  awk '
    /^services:/ { in_services = 1; next }
    /^[^ ]/ { in_services = 0 }
    !in_services { next }
    /^  [^ ]/ { cur = $0; sub(/^ +/, "", cur); sub(/:.*/, "", cur); gsub(/["\047]/, "", cur); next }
    /^    network_mode:/ { v = $0; sub(/^    network_mode: */, "", v); gsub(/["\047]/, "", v); print cur, v }
  ' <<<"$1"
}

# The "host port" lines of every entry in the `ports:` block of a compose
# config (a range is expanded; * for every interface; ? for what could not be
# read). With a <service> argument, that service's entries; with `*`, every
# service's, each line led by the service name ("service host port"). Nothing
# when no service has `ports:`.
service_published_pairs() { # <service|*> <compose config text>
  awk -v svc="$1" '
    function lead(s) { match(s, /^ */); return RLENGTH }
    function pad(n,  s) { s = ""; while (n-- > 0) s = s " "; return s }
    function emit(h, p) { print (svc == "*" ? cur " " : "") h, p }
    function flush(  n, r, lo, hi, p) {
      if (!open) return
      open = 0
      if (published == "") { emit(host, "?"); return }
      n = split(published, r, "-"); lo = r[1] + 0; hi = (n > 1 ? r[2] + 0 : lo)
      for (p = lo; p <= hi && p - lo < 1024; p++) emit(host, p)
    }
    function end_service() {
      flush()
      if (saw && !entries) emit("?", "?")
      saw = 0; entries = 0; in_ports = 0
    }
    /^services:/ { in_services = 1; next }
    /^[^ ]/ { end_service(); in_services = 0; in_svc = 0 }
    !in_services { next }
    /^  [^ ]/ {
      end_service()
      cur = $0; sub(/^ +/, "", cur); sub(/:.*/, "", cur); gsub(/["\047]/, "", cur)
      in_svc = (svc == "*" || cur == svc)
      next
    }
    !in_svc { next }
    /^    [^ ]/ { flush(); in_ports = ($0 ~ /^    ports:/); if (in_ports) { saw = 1; dashcol = -1 } next }
    in_ports && /^ +- / {
      # Entries sit at the indent of the first dash; a dash nested deeper (under
      # an x- extension) is not an entry.
      if (dashcol < 0) dashcol = lead($0)
      if (lead($0) != dashcol) next
      flush()
      line = $0; kind = lead($0) + 2; sub(/^ +- /, "", line)
      entries++
      if (line !~ /^[A-Za-z_]+:/) { emit("?", "?"); next }
      open = 1; host = "*"; published = ""
      $0 = pad(kind) line
    }
    # Only a key of the entry itself counts: a host_ip: nested under another
    # key (x-note, labels) is not the entrys.
    in_ports && open && lead($0) == kind && /^ +host_ip:/ { host = $2; gsub(/["\047]/, "", host) }
    in_ports && open && lead($0) == kind && /^ +published:/ { published = $2; gsub(/["\047]/, "", published) }
    END { end_service() }
  ' <<<"$2"
}

# The default "host port" pair for <pairs> when the compose config shows the
# proxy publishing nothing. The one place that fallback is written.
caddy_pairs_or_default() { # <pairs>
  echo "${1:-$CADDY_DEFAULT_HOST_IP $CADDY_DEFAULT_PORT}"
}

# Reads what `docker compose config` resolved (shell environment and .env) from
# the lines where it puts them: the project name at column 0, the network under
# the top-level `networks:`, the variable at its own indent. A value that holds
# a line break becomes an indented block scalar, so it cannot add a line there.
# Sets PROJECT, PUBLIC_URL (the public origin, empty when the config has none),
# WANT_SUBNET (host bits cleared), WANT_GATEWAY and WANT_EDGE, the last three
# falling back to the defaults of docker-compose.yml, and the published ports:
# PROXY_PUBLISHED_PAIRS (the proxy's "host port" lines), ALL_PUBLISHED_PAIRS
# (every service's, "service host port"; see service_published_pairs),
# ALL_NETWORK_MODES ("service mode" per service that sets network_mode),
# ALL_SERVICES (the service names), ALL_NETWORK_OFFENDERS ("network NAME: reason"
# per network that gives a LAN address, see network_lan_reason), WANT_APP_TRUSTED
# (the TRUSTED_PROXY_IPS the app gets), WANT_PROXY_IP (the address the proxy
# service is pinned to, empty when it pins none) and
# CADDY_PUBLISHED_PAIRS (the proxy's, the default pair when the config shows none).
# CADDY_PUBLISHED_HOST_IP and CADDY_PUBLISHED_PORT are the first pair.
parse_stack_config() { # <compose config text>
  set -- "${1//$'\r'/}" # docker.exe prints CRLF
  WANT_SUBNET="$(config_network_field subnet "$1")"
  WANT_GATEWAY="$(config_network_field gateway "$1")"
  # The whole value, spaces included, every folded or block-scalar line joined.
  WANT_EDGE="$(config_env_value proxy EDGE_TRUSTED_PROXY "$1")"
  PROJECT="$(sed -n '/^name: */{s///p;q}' <<<"$1" | tr -d "\"'")"
  # The app's OAUTH_ISSUER is compose's PUBLIC_ORIGIN.
  PUBLIC_URL="$(sed -n '/^      OAUTH_ISSUER: */{s///p;q}' <<<"$1" | tr -d "\"'")"
  # Every port a service publishes, one "host port" line per entry: host_ip
  # (absent = every interface, quotes dropped) and published, read only at the
  # entry's own key indent. An entry starts at its own `- ` line, so it never
  # inherits the previous entry's host_ip. A missing published gives port `?`
  # (the host is still judged); an entry that is not a `key: value` line, or a
  # `ports:` block with no entry, gives host `?`. Every service is judged, not
  # only the ones named proxy and app: a renamed or `extends`-copied proxy
  # publishes through the same entries.
  PROXY_PUBLISHED_PAIRS="$(service_published_pairs proxy "$1")"
  ALL_PUBLISHED_PAIRS="$(service_published_pairs '*' "$1")"
  ALL_NETWORK_MODES="$(service_network_modes "$1")"
  ALL_SERVICES="$(service_names "$1")"
  ALL_NETWORK_OFFENDERS="$(config_network_offenders "$1")"
  # The whole value the app gets: a long list compose folds onto a second line
  # is judged entry by entry, like the app reads it.
  WANT_APP_TRUSTED="$(config_env_value app TRUSTED_PROXY_IPS "$1")"
  # Caddy's own pinned address: what the app must trust (see proxy_address_problem).
  # Empty when the proxy service pins none: then there is no address to compare with.
  WANT_PROXY_IP="$(service_ipv4_address proxy "$1")"
  CADDY_PUBLISHED_PAIRS="$(caddy_pairs_or_default "$PROXY_PUBLISHED_PAIRS")"
  # These defaults must agree with docker-compose.yml and deploy/Caddyfile.
  read -r CADDY_PUBLISHED_HOST_IP CADDY_PUBLISHED_PORT <<<"$CADDY_PUBLISHED_PAIRS"
  WANT_SUBNET="$(normalize_cidr "${WANT_SUBNET:-${STACK_SUBNET:-10.89.0.0/24}}")"
  WANT_GATEWAY="${WANT_GATEWAY:-${STACK_GATEWAY:-10.89.0.1}}"
  WANT_EDGE="${WANT_EDGE:-$WANT_GATEWAY/32}"
}

# 0 when <address> is inside <cidr> (both IPv4).
ip_in_cidr() { # <dotted IPv4> <a.b.c.d/n>
  local mask
  mask="$(cidr_mask "${2#*/}")"
  (( ($(ip_to_int "$1") & mask) == ($(ip_to_int "${2%/*}") & mask) ))
}

# Judges the address the app trusts for X-Forwarded-For. It must be Caddy: the
# proxy service's own address, pinned in the stack network (<proxy address>), or
# a range that contains it, every entry of the whole value (split like the app
# splits it). Prints "ERROR <why>" when
#   - the pinned address is not a plain IPv4 address, is the gateway or is
#     outside the stack subnet (Docker could not give it to Caddy);
#   - an entry is not a plain IPv4 address or CIDR (an IPv6 address, a name, a
#     zone, an octet with a leading zero);
#   - an entry is an address of the stack network other than Caddy's (another
#     container's X-Forwarded-For would be believed), or an address or range that
#     is not Caddy's and does not contain it (the pinned proxy would stop being
#     trusted);
#   - a range contains the gateway (the app refuses it too: a request to a
#     published port arrives from the gateway);
#   - no entry is Caddy's address or contains it (a stray TRUSTED_PROXY_IPS from
#     the shell or .env, which compose reads before the default: every client
#     would share one rate-limit key).
# "WARNING <why>" when the app trusts nobody, and nothing when it is fine.
proxy_address_problem() { # <stack subnet> <gateway> <app TRUSTED_PROXY_IPS> <proxy address>
  local entry pin="${4:-}" covered=0 why
  local -a entries=()
  if [ -z "$3" ]; then
    echo "WARNING the app service has no TRUSTED_PROXY_IPS, so it believes no X-Forwarded-For and every client shares Caddy's rate-limit key. Set it to the address of the proxy service (STACK_PROXY_IP)."
    return 0
  fi
  is_cidr "$1" || return 0
  if [ -n "$pin" ]; then
    why="$(stack_address_problem "STACK_PROXY_IP ($pin)" "$pin" "$1" "$2")"
    if [ -n "$why" ]; then echo "$why"; return 0; fi
  fi
  # Split the way the app splits it (/[\s,]+/): commas and every kind of space.
  # No glob expansion: an entry such as `*` stays itself.
  read -r -a entries <<<"${3//[,$'\t\r\n\v\f']/ }"
  for entry in ${entries[@]+"${entries[@]}"}; do
    if [[ "$entry" == */* ]]; then
      why="$(leading_zero_problem "TRUSTED_PROXY_IPS entry $entry" "$entry")"
    else
      why="$(stack_address_problem "TRUSTED_PROXY_IPS ($entry)" "$entry" "$1" "$2" lenient)"
    fi
    if [ -n "$why" ]; then echo "$why"; return 0; fi
    if is_ipv4 "$entry"; then
      if [ -n "$pin" ] && (( $(ip_to_int "$entry") != $(ip_to_int "$pin") )); then
        echo "ERROR TRUSTED_PROXY_IPS entry $entry is another address of the stack network, not Caddy ($pin): the app would believe that container's X-Forwarded-For. Unset TRUSTED_PROXY_IPS (shell and .env) to use Caddy's address."
        return 0
      fi
      covered=1
    elif is_cidr "$entry"; then
      if ip_in_cidr "$2" "$entry"; then
        echo "ERROR TRUSTED_PROXY_IPS range $entry contains the network gateway $2: every client that reaches a published port arrives from it, so the app would believe any X-Forwarded-For. Use a range that holds Caddy ($pin) and not the gateway, or unset TRUSTED_PROXY_IPS."
        return 0
      fi
      if [ -n "$pin" ] && ! ip_in_cidr "$pin" "$entry"; then
        echo "ERROR TRUSTED_PROXY_IPS range $entry does not contain Caddy ($pin): the app would stop trusting Caddy and every client would share one rate-limit key. Unset TRUSTED_PROXY_IPS (shell and .env) to use Caddy's address."
        return 0
      fi
      covered=1
    else
      echo "ERROR TRUSTED_PROXY_IPS entry $entry is not Caddy's IPv4 address ($pin) or an IPv4 range that contains it: the app would stop trusting Caddy and every client would share one rate-limit key. Unset TRUSTED_PROXY_IPS (shell and .env) to use Caddy's address."
      return 0
    fi
  done
  if [ -n "$pin" ] && [ "$covered" -eq 0 ]; then
    echo "ERROR TRUSTED_PROXY_IPS ($3) holds no address that is Caddy ($pin): the app would stop trusting Caddy and every client would share one rate-limit key."
  fi
}

# "ERROR <label> has a leading zero ..." when an octet of <value> has one (bash
# arithmetic would read it as octal; the app refuses it). Nothing otherwise.
leading_zero_problem() { # <label> <value>
  [[ "$2" == *.0[0-9]* || "$2" == 0[0-9]* ]] || return 0
  echo "ERROR $1 has a leading zero in an octet: write it as a plain dotted address (10.89.0.254)."
}

# "ERROR <label> ..." when <address> cannot be the proxy container's address in
# the stack network: an octet with a leading zero, not a plain IPv4 address (with
# `lenient`, that is left to the caller), the gateway, or outside <subnet>.
# Nothing when it can.
stack_address_problem() { # <label> <address> <stack subnet> <gateway> [lenient]
  local why
  why="$(leading_zero_problem "$1" "$2")"
  if [ -n "$why" ]; then echo "$why"; return 0; fi
  if ! is_ipv4 "$2"; then
    [ "${5:-}" = lenient ] || echo "ERROR $1 is not a plain IPv4 address: set STACK_PROXY_IP to an unused address in $3."
    return 0
  fi
  if [ "$2" = "$4" ]; then
    echo "ERROR $1 is the network gateway, not an address for the proxy container: set STACK_PROXY_IP to an unused address in $3."
  elif ! ip_in_cidr "$2" "$3"; then
    echo "ERROR $1 is outside the stack subnet $3, so Docker cannot give it to the proxy container: set STACK_PROXY_IP to an unused address in STACK_SUBNET (it must also be below the addresses Docker hands out first; the default is the last usable one)."
  fi
}

# 0 when one of the network's IPAM entries ("subnet gateway" per line) is the wanted one.
network_matches() { # <IPAM lines> <subnet> <gateway>
  grep -qxF "$2 $3" <<<"$1"
}
