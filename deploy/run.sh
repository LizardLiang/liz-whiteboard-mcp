#!/usr/bin/env bash
# Bring up the full liz-whiteboard stack behind one origin (http://localhost:8080).
# Provisions a persistent RS256 signing key (mounted into the app) and an MCP
# client secret (written to .env, auto-loaded by compose) if absent.
# Pass extra args through (e.g. -d). `run.sh --stop` stops a run whose terminal is
# gone. The work after the checks below is done by deploy/run-supervisor.sh,
# which this script starts in a session of its own and whose log it shows (see
# the end of this file).
set -euo pipefail
cd "$(dirname "$0")/.."

# Where the supervisor keeps its log (supervisor.log), its status (`running`, then
# `done <exit status>`) and its pid (supervisor.pid).
STATE_DIR="${RUN_STATE_DIR:-$PWD/deploy/.run}"
nap() { sleep "$1" 2>/dev/null || sleep 1; } # <seconds>, fractions where sleep takes them
# 0 (and SUPERVISOR_PID set) when supervisor.pid names a supervisor that is running.
supervisor_running() {
  local pid="" cmd
  { read -r pid <"$STATE_DIR/supervisor.pid"; } 2>/dev/null
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || return 1
  cmd="$(ps -o args= -p "$pid" 2>/dev/null)" || cmd=""
  # A ps that cannot say (no -o args) leaves the pid file to decide.
  [[ -z "$cmd" || "$cmd" == *run-supervisor.sh* ]] || return 1
  SUPERVISOR_PID="$pid"
}
if [[ "${1:-}" == "--stop" && "$#" -eq 1 ]]; then
  if ! supervisor_running; then
    echo "[run] no supervisor is running (state in $STATE_DIR)"
    exit 0
  fi
  echo "[run] asking supervisor $SUPERVISOR_PID to stop the stack (log $STATE_DIR/supervisor.log)"
  kill -TERM "$SUPERVISOR_PID" 2>/dev/null || true
  for _ in $(seq 1 "${RUN_STOP_WAIT:-300}"); do
    if ! supervisor_running; then
      word=""; code=""
      for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        { read -r word code <"$STATE_DIR/status"; } 2>/dev/null || true
        [[ "$word" != "done" ]] || break
        sleep 0.1
      done
      echo "[run] stopped (${word:-no status} ${code:-})"
      exit 0
    fi
    sleep 1
  done
  echo "[run] ERROR: supervisor $SUPERVISOR_PID is still running after ${RUN_STOP_WAIT:-300} s: see $STATE_DIR/supervisor.log" >&2
  exit 1
fi
if supervisor_running; then
  echo "[run] ERROR: a supervisor is already running (pid $SUPERVISOR_PID, log $STATE_DIR/supervisor.log): stop it first with: bash deploy/run.sh --stop" >&2
  exit 1
fi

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
PROXY_PROBLEM="$(proxy_address_problem "$WANT_SUBNET" "$WANT_GATEWAY" "$WANT_APP_TRUSTED" "$WANT_PROXY_IP")"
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

# From here on, a supervisor does the work (deploy/run-supervisor.sh): it runs
# `docker compose up`, polls what is listening while `up` runs, runs the final
# check, and stops the stack on an offence. run.sh only starts it, shows its log
# and passes a stop request on. The supervisor runs in a session of its own with
# its output in a file, so nothing at the terminal can reach it: a Ctrl-C held
# down, a closing terminal (HUP), a dead `| tee` (PIPE), `stty tostop`, a flood of
# SIGTERM at run.sh. (A dead reader only ends run.sh's printing.) What it found and did is its log; whether it finished, and
# with what exit status, is its status file (not a `wait`, which a signal can
# cut). The files are in $RUN_STATE_DIR (default deploy/.run): supervisor.log,
# status (`running`, then `done <exit status>`) and supervisor.pid.
#
# Ctrl-C, SIGTERM and SIGHUP at run.sh each send the supervisor one stop request
# (SIGTERM): it ends `up` (compose stops the stack),
# runs the final check, and run.sh exits with its status. `kill -9` of run.sh
# leaves the supervisor running: `bash deploy/run.sh --stop` asks it to stop.
PROBE_SKIP="$(probe_skip_reason "$PUBLIC_URL")"
UP_ARGS=("$@")
# The supervisor reads what compose resolved, so it judges the very config this
# script judged above.
umask 077
mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR" 2>/dev/null || true
printf '%s\n' "$STACK_CONFIG" >"$STATE_DIR/config.yml"
PROBE_URL=""
if [[ -n "$PROBE_SKIP" ]]; then
  :
elif ! command -v curl >/dev/null 2>&1; then
  PROBE_SKIP="curl is not installed"
else
  PROBE_URL="$(probe_url "$PUBLIC_URL")"
fi
declare -p RECREATE UP_ARGS PROBE_URL >"$STATE_DIR/state.sh"

echo "[run] stack → ${PUBLIC_URL:-http://localhost:$CADDY_DEFAULT_PORT}   (app at /, MCP at /mcp)"
if [[ -z "$WANT_PROXY_IP" ]]; then
  APP_TRUSTS="${WANT_APP_TRUSTED:-nobody}"
elif [[ "$WANT_APP_TRUSTED" == "$WANT_PROXY_IP" ]]; then
  APP_TRUSTS="$WANT_APP_TRUSTED (Caddy)"
else
  APP_TRUSTS="${WANT_APP_TRUSTED:-nobody} (a range that holds Caddy, $WANT_PROXY_IP)"
fi
echo "[run] Caddy trusts $WANT_EDGE as the edge; the app trusts $APP_TRUSTS for X-Forwarded-For; it warns when a client is keyed by any address inside $WANT_SUBNET"
echo "[run] people sign in only on APP_BASE_URL (defaults to PUBLIC_ORIGIN) and the addresses in CLIENT_URL (.env): list every LAN IP or extra name users open, or sign-in says the address is not allowed"
if [[ -n "$PROBE_SKIP" ]]; then
  echo "[run] edge probe skipped: $PROBE_SKIP. Set PUBLIC_ORIGIN in .env to the edge's public origin (https://host[:port], no path) to have this script check the trust after start."
fi

LOG="$STATE_DIR/supervisor.log"
STATUS="$STATE_DIR/status"
rm -f "$STATUS"
: >"$LOG"
# A signal may land at any point below: it only records the stop request, which is
# sent once the supervisor has its own handler (it writes `running` then).
SUP_PID=""
SUP_READY=0
STOP_WANTED=0
STOP_SENT=0
send_stop() {
  [[ "$SUP_READY" -eq 1 && "$STOP_WANTED" -eq 1 && "$STOP_SENT" -eq 0 ]] || return 0
  STOP_SENT=1
  kill -TERM "$SUP_PID" 2>/dev/null
  return 0
}
on_signal() {
  STOP_WANTED=1
  send_stop
}
# The reader of run.sh's output is gone: nothing more is printed, and nothing else
# changes (the supervisor and the stack are not told).
OUT_DEAD=0
on_pipe() { OUT_DEAD=1; }
trap on_signal INT TERM HUP
trap on_pipe PIPE
# Errexit off from here: a failed write or read is a status this loop handles.
set +e

# The supervisor leaves the terminal's session when it can (setsid; perl's
# POSIX::setsid on a host without it, such as macOS), so no signal or hangup the
# terminal sends reaches it. Without either, it only gets a process group of its
# own and ignores HUP, INT, PIPE, TTOU and TTIN itself: the signals the terminal
# sends to its foreground group, a hangup and a tty write still cannot reach it,
# but it stays in the terminal's session.
start_supervisor() { # <mechanism: setsid | perl | group>
  local sup
  sup="$(dirname "$0")/run-supervisor.sh"
  export RUN_STATE_DIR="$STATE_DIR"
  case "$1" in
    setsid)
      SUP_MODE="its own session"
      setsid bash "$sup" </dev/null >>"$LOG" 2>&1 & ;;
    perl)
      SUP_MODE="its own session (perl)"
      perl -e 'use POSIX qw(setsid); setsid() or die "setsid: $!"; exec @ARGV' bash "$sup" </dev/null >>"$LOG" 2>&1 & ;;
    *)
      SUP_MODE="its own process group only: no working setsid or perl on this host"
      set -m
      nohup bash "$sup" </dev/null >>"$LOG" 2>&1 &
      set +m ;;
  esac
  SUP_PID=$!
}
# The first mechanism that gets a supervisor to its `running` status is used: a
# host where `setsid` or perl exists but cannot detach (some Windows shells)
# falls through to the next. A supervisor that never got there is not left
# behind; an attempt only fails before the supervisor has started anything.
mechanisms=()
if command -v setsid >/dev/null 2>&1; then mechanisms+=(setsid); fi
if command -v perl >/dev/null 2>&1; then mechanisms+=(perl); fi
mechanisms+=(group)
word=""
for mechanism in "${mechanisms[@]}"; do
  rm -f "$STATUS"
  start_supervisor "$mechanism"
  # `running` is written once the supervisor has its handlers.
  word=""
  for _ in $(seq 1 300); do
    { read -r word _ <"$STATUS"; } 2>/dev/null
    [[ "$word" != "running" && "$word" != "done" ]] || break
    kill -0 "$SUP_PID" 2>/dev/null || break
    nap 0.1
  done
  [[ "$word" == "running" || "$word" == "done" ]] && break
  kill -TERM "$SUP_PID" 2>/dev/null
done
SUP_READY=1
echo "[run] supervisor pid $SUP_PID in $SUP_MODE, log $LOG (stop it with: bash deploy/run.sh --stop)"
send_stop
# Shows the log as it grows. A write that fails (the reader of `| tee` is gone, the
# terminal closed) ends the printing, nothing else: the supervisor is not affected.
exec 9<"$LOG"
drain_log() {
  local line=""
  while IFS= read -r line <&9; do
    [[ "$OUT_DEAD" -eq 1 ]] || printf '%s\n' "$line" 2>/dev/null || OUT_DEAD=1
  done
  [[ -z "$line" || "$OUT_DEAD" -eq 1 ]] || printf '%s' "$line" 2>/dev/null || OUT_DEAD=1
  return 0
}
while :; do
  drain_log
  word=""; code=""
  { read -r word code <"$STATUS"; } 2>/dev/null
  if [[ "$word" == "done" ]]; then
    drain_log
    exit "${code:-1}"
  fi
  if ! kill -0 "$SUP_PID" 2>/dev/null; then
    # It is gone: a status it wrote just before is read once more.
    drain_log
    { read -r word code <"$STATUS"; } 2>/dev/null
    [[ "$word" != "done" ]] || exit "${code:-1}"
    echo "[run] ERROR: the supervisor ended without a result (see $LOG): check what is running with docker compose ps and stop it by hand if needed" >&2
    exit 1
  fi
  nap 0.2
done
