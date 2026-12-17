#!/usr/bin/env bash
# Bring up the full liz-whiteboard stack behind one origin (http://localhost:8080).
# Provisions a persistent RS256 signing key (mounted into the app) and an MCP
# client secret (written to .env, auto-loaded by compose) if absent.
# Pass extra args through (e.g. -d).
set -euo pipefail
cd "$(dirname "$0")/.."

KEYFILE="deploy/oauth-private.pem"
if [[ ! -f "$KEYFILE" ]]; then
  echo "[run] generating persistent RS256 signing key → $KEYFILE"
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$KEYFILE" 2>/dev/null
fi

# .env is auto-loaded by docker compose for ${VAR} interpolation.
if ! grep -q '^MCP_CLIENT_SECRET=' .env 2>/dev/null; then
  {
    echo "MCP_CLIENT_SECRET=$(openssl rand -hex 24)"
    echo "OAUTH_SIGNING_KEY_KID=as-key"
  } >> .env
  echo "[run] wrote MCP_CLIENT_SECRET + OAUTH_SIGNING_KEY_KID to .env"
fi

# Optional TTL overrides (set in .env to override the defaults):
#   OAUTH_ACCESS_TOKEN_TTL=3600      # access token TTL in seconds (default 3600 = 1 hr)
#   OAUTH_REFRESH_TOKEN_TTL=604800   # refresh token TTL in seconds (default 604800 = 7 days)

# Attachments live in a host directory that must be a noexec mount on the host:
# Docker does not apply mount options to a bind volume, it only inherits the
# flags of the host mount (see the appattachments volume in docker-compose.yml
# and the README, "Attachments volume"). The path must be absolute.
export ATTACHMENTS_HOST_DIR="${ATTACHMENTS_HOST_DIR:-$PWD/deploy/attachments}"
mkdir -p "$ATTACHMENTS_HOST_DIR"

host_mount_noexec() {
  # Only a path that is itself a mount point counts: a plain directory on an
  # exec-capable filesystem has no flag of its own.
  findmnt -n -o OPTIONS --mountpoint "$ATTACHMENTS_HOST_DIR" 2>/dev/null |
    tr "," "\n" | grep -qx noexec
}

if [[ "$(uname -s)" == "Linux" ]] && command -v findmnt >/dev/null 2>&1; then
  if ! host_mount_noexec; then
    SUDO=""
    [[ "$(id -u)" == "0" ]] || SUDO="sudo -n"
    echo "[run] making $ATTACHMENTS_HOST_DIR a noexec,nosuid,nodev mount"
    if { findmnt -n --mountpoint "$ATTACHMENTS_HOST_DIR" >/dev/null 2>&1 ||
         $SUDO mount --bind "$ATTACHMENTS_HOST_DIR" "$ATTACHMENTS_HOST_DIR"; } &&
       $SUDO mount -o remount,bind,noexec,nosuid,nodev "$ATTACHMENTS_HOST_DIR" &&
       host_mount_noexec; then
      echo "[run] attachments mount is noexec (lasts until the host reboots; the README has the fstab lines that keep it)"
    elif [[ "${ALLOW_EXEC_ATTACHMENTS:-0}" == "1" ]]; then
      echo "[run] WARNING: attachments directory is NOT noexec; ALLOW_EXEC_ATTACHMENTS=1, continuing without that protection" >&2
      export REQUIRE_NOEXEC_ATTACHMENTS=0
    else
      echo "[run] ERROR: could not make $ATTACHMENTS_HOST_DIR a noexec mount. Run as root, or once on the host:" >&2
      echo "  sudo mount --bind $ATTACHMENTS_HOST_DIR $ATTACHMENTS_HOST_DIR && sudo mount -o remount,bind,noexec,nosuid,nodev $ATTACHMENTS_HOST_DIR" >&2
      echo "  (or set ALLOW_EXEC_ATTACHMENTS=1 for a throwaway stack)" >&2
      exit 1
    fi
  fi
else
  echo "[run] WARNING: not a Linux host with findmnt (Docker Desktop?): cannot make the attachments directory noexec. The app starts with REQUIRE_NOEXEC_ATTACHMENTS=0; do not run this way in production." >&2
  export REQUIRE_NOEXEC_ATTACHMENTS=0
fi

# The stack network is pinned to STACK_SUBNET/STACK_GATEWAY. A stack started
# before that was pinned sits on an auto-assigned subnet; `up` then recreates
# the network, and a container Compose does not recreate rejoins it without its
# service alias (Caddy answers 502 "no such host"). When the existing network
# differs from the pinned one, recreate every container (one downtime, once).
# Read the values the way compose resolves them (see parse_stack_config).
# shellcheck source=deploy/stack-config.sh
. "$(dirname "$0")/stack-config.sh"
# shellcheck source=deploy/edge-probe.sh
. "$(dirname "$0")/edge-probe.sh"
STACK_CONFIG="$(stack_compose_config)" || exit 1
parse_stack_config "$STACK_CONFIG"
PROXY_PROBLEM="$(proxy_address_problem "$WANT_SUBNET" "$WANT_GATEWAY" "$WANT_APP_TRUSTED")"
case "$PROXY_PROBLEM" in
  "ERROR "*) echo "[run] ERROR: ${PROXY_PROBLEM#ERROR }" >&2; exit 1 ;;
  "WARNING "*) echo "[run] WARNING: ${PROXY_PROBLEM#WARNING }" >&2 ;;
esac
# Caddy published beyond loopback lets a LAN client choose its own rate-limit
# key (X-Forwarded-For): refuse unless ALLOW_LAN_PROXY=1.
lan_publish_gate || exit 1
RECREATE=()
NET_ID=""
if [[ -n "$PROJECT" ]]; then
  NET_ID="$(docker network ls -q \
    --filter "label=com.docker.compose.project=$PROJECT" \
    --filter "label=com.docker.compose.network=default" 2>/dev/null | sed -n 1p)"
fi
if [[ -n "$NET_ID" ]]; then
  # One "subnet gateway" line per IPAM entry: an IPv6 entry beside the IPv4 one
  # must not make the match fail.
  HAVE="$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}} {{.Gateway}}{{"\n"}}{{end}}' "$NET_ID" 2>/dev/null || true)"
  if ! network_matches "$HAVE" "$WANT_SUBNET" "$WANT_GATEWAY"; then
    echo "[run] the stack network is $(tr '\n' ',' <<<"${HAVE:-unknown}"), not $WANT_SUBNET $WANT_GATEWAY: recreating the containers so they rejoin the new network"
    RECREATE=(--force-recreate)
  fi
fi

# Once the stack answers, ask Caddy through the PUBLIC URL (the way a client
# reaches it, so the edge in between is part of the test) whether it keys the
# request by an address inside the stack network. Runs beside
# `docker compose up` and stops by itself after four minutes, or when run.sh
# ends (it is killed on every exit; after a refusal nothing is printed, and after
# a clean -d run.sh waits up to RUN_PROBE_WAIT seconds for it). The answer is Caddy's own: no request reaches the app. One
# fetch per try: its answer is the verdict. A fetch that failed for a reason
# asking again cannot fix (an edge certificate this host does not trust) is
# reported once and the probe stops.
probe_when_up() { # <probe url>
  local deadline=$((SECONDS + 240)) status nap=""
  trap 'kill "$nap" 2>/dev/null; exit 0' TERM
  edge_check_subnet "$WANT_SUBNET" || return 0
  while (( SECONDS < deadline )); do
    status=0
    edge_try "$1" "$WANT_SUBNET" "$WANT_EDGE" || status=$?
    [ "$status" -eq 2 ] || return 0
    sleep 2 &
    nap=$!
    wait "$nap" || true
  done
  echo "[run] edge probe skipped: $1 did not answer within 4 minutes"
}

PROBE_SKIP="$(probe_skip_reason "$PUBLIC_URL")"
PROBE_URL=""
PROBE_PID=""
WATCH_SLEEP=""
[[ -n "$PROBE_SKIP" ]] || PROBE_URL="$(probe_url "$PUBLIC_URL")"
UP_PID=""
# Waits until <pid> has ended, at most <seconds>.
await_pid() { # <pid> <seconds>
  local waited=0
  while kill -0 "$1" 2>/dev/null && (( waited < $2 )); do
    sleep 1
    waited=$((waited + 1))
  done
}
# Every way out of this script ends the probe, the watch sleep and an `up` still
# running. A probe still waiting when run.sh ends cleanly (up -d returns before
# the stack answers) gets RUN_PROBE_WAIT seconds (default 10), then the verdict
# is left to the operator.
finish() {
  local rc=$?
  if [[ -n "$PROBE_PID" ]] && kill -0 "$PROBE_PID" 2>/dev/null; then
    if [[ "$rc" -eq 0 ]]; then
      await_pid "$PROBE_PID" "${RUN_PROBE_WAIT:-10}"
    fi
    if kill -0 "$PROBE_PID" 2>/dev/null; then
      [[ "$rc" -ne 0 ]] || echo "[run] edge probe not finished: ask Caddy through the public URL later with: curl -s $PROBE_URL (it answers ok or shared)"
      kill -TERM "$PROBE_PID" 2>/dev/null || true
    fi
  fi
  PROBE_PID=""
  [[ -z "$WATCH_SLEEP" ]] || kill -TERM "$WATCH_SLEEP" 2>/dev/null || true
  WATCH_SLEEP=""
  [[ -z "$UP_PID" ]] || kill -TERM "$UP_PID" 2>/dev/null || true
  UP_PID=""
}
trap finish EXIT
echo "[run] stack → ${PUBLIC_URL:-http://localhost:$CADDY_DEFAULT_PORT}   (app at /, MCP at /mcp)"
echo "[run] Caddy trusts $WANT_EDGE as the edge; the app trusts $WANT_APP_TRUSTED (Caddy) for X-Forwarded-For; it warns when a client is keyed by any address inside $WANT_SUBNET"
echo "[run] people sign in only on APP_BASE_URL (defaults to PUBLIC_ORIGIN) and the addresses in CLIENT_URL (.env): list every LAN IP or extra name users open, or sign-in says the address is not allowed"
if [[ -n "$PROBE_SKIP" ]]; then
  echo "[run] edge probe skipped: $PROBE_SKIP. Set PUBLIC_ORIGIN in .env to the edge's public origin (https://host[:port], no path) to have this script check the trust after start."
elif ! command -v curl >/dev/null 2>&1; then
  echo "[run] edge probe skipped: curl is not installed"
else
  echo "[run] probing $PROBE_URL once after start"
  probe_when_up "$PROBE_URL" &
  PROBE_PID=$!
fi
# The config gate above judges what the config says. The live gate judges what
# is listening, or can come back, after `up` starts: a container `--no-recreate`
# kept (running, in restart back-off, paused or stopped with a restart policy),
# an orphan the config no longer names, network_mode, a network with a LAN
# address. `up` runs in the background, attached or detached (-d, --detach,
# --wait), and the live gate polls until it ends (every RUN_WATCH_INTERVAL
# seconds, default 3; every 30 after ten minutes), then once more. An orphan
# `--remove-orphans` is about to remove is not judged for RUN_ORPHAN_GRACE
# seconds (default 30) of the poll, and is judged in the final check; a one-off
# container (`compose run`) is never removed that way and is judged from the first
# poll. A violation neutralises the offenders (restart policy no, stop), stops the
# project and ends `up`. A signal (Ctrl-C, SIGTERM, SIGHUP) is passed to `up`
# as SIGTERM, which stops the stack the way compose does. The poll only looks;
# whatever it finds (or cannot finish looking at) is handed to the same detached
# gate the final check uses (see run_gate_detached), which runs as its own
# process group that ignores HUP, PIPE and TTOU: a Ctrl-C held at the terminal, a
# closing terminal, a dead `| tee` or `stty tostop` never reaches its docker calls
# or its writes (the Docker CLI turns INT and TERM back on even when the shell
# ignores them). Every docker call of the check is bounded by a timeout, and a
# call a signal ended is made again. A `kill` of run.sh alone does not end the
# check either: the timeouts do.
UP=(docker compose up --build --remove-orphans ${RECREATE[@]+"${RECREATE[@]}"} "$@")
INTERRUPTED=0
stop_up() {
  INTERRUPTED=1
  [[ -z "$UP_PID" ]] || kill -TERM "$UP_PID" 2>/dev/null || true
  [[ -z "$WATCH_SLEEP" ]] || kill -TERM "$WATCH_SLEEP" 2>/dev/null || true
}
# Installed before `up` starts: a signal between the two ends `up` right after it starts.
trap stop_up INT TERM HUP
"${UP[@]}" &
UP_PID=$!
[[ "$INTERRUPTED" -eq 0 ]] || kill -TERM "$UP_PID" 2>/dev/null || true
# An offence ends `up` before the offenders are stopped: a running `up` starts a container again.
# `up` gets RUN_UP_STOP_WAIT seconds (default 15) to end after SIGTERM, then SIGKILL.
halt_up() {
  [[ -n "$UP_PID" ]] || return 0
  kill -TERM "$UP_PID" 2>/dev/null || true
  await_pid "$UP_PID" "${RUN_UP_STOP_WAIT:-15}"
  kill -KILL "$UP_PID" 2>/dev/null || true
  wait "$UP_PID" 2>/dev/null || true
  UP_PID=""
}
LIVE_BEFORE_STOP=halt_up
# The one way anything is neutralised, the poll's and the final check's alike:
# live_exposure_gate runs as its own process group (job control is on for the
# one launch only), so a signal the terminal sends to run.sh's group does not
# reach it. It ignores HUP (a closing terminal), PIPE (the reader of
# `run.sh | tee` is gone) and TTOU (a write from a background group to a
# terminal with `stty tostop`), keeps going when a command fails (errexit off),
# and reads nothing from the terminal. The wait goes on after a trapped signal
# until the gate itself has ended. Returns the gate's status: 1 after it stopped
# the project. The poll below never stops anything itself.
run_gate_detached() {
  local pid rc=0
  set -m
  ( trap '' HUP PIPE TTOU; set +e; live_exposure_gate ) </dev/null &
  pid=$!
  set +m
  while :; do
    wait "$pid" && rc=0 || rc=$?
    kill -0 "$pid" 2>/dev/null || break
  done
  return "$rc"
}
WATCH_STARTED=$SECONDS
LIVE_ORPHAN_GRACE_UNTIL=$((SECONDS + ${RUN_ORPHAN_GRACE:-30}))
while kill -0 "$UP_PID" 2>/dev/null; do
  live_exposure_poll || run_gate_detached || exit 1
  if (( SECONDS - WATCH_STARTED < 600 )); then sleep "${RUN_WATCH_INTERVAL:-3}" & else sleep 30 & fi
  WATCH_SLEEP=$!
  [[ "$INTERRUPTED" -eq 0 ]] || kill -TERM "$WATCH_SLEEP" 2>/dev/null || true # a signal between `sleep &` and here
  wait "$WATCH_SLEEP" 2>/dev/null || true # a trapped signal ends the wait at once
  WATCH_SLEEP=""
done
UP_RC=0
wait "$UP_PID" || UP_RC=$?
UP_PID=""
LIVE_ORPHAN_GRACE_UNTIL=0
run_gate_detached || exit 1
[[ "$INTERRUPTED" -eq 0 || "$UP_RC" -ne 0 ]] || UP_RC=130
exit "$UP_RC"
