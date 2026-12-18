#!/usr/bin/env bash
# Bring up the full liz-whiteboard stack behind one origin (http://localhost:8080).
# Provisions a persistent RS256 signing key and a refresh-token key (both mounted
# into the app) and an MCP client secret (written to .env, auto-loaded by
# compose) if absent, judges the compose config, then hands the stack to a
# supervisor detached from the terminal (deploy/run-supervisor.sh) and shows its
# log. Extra arguments go to `docker compose up` (e.g. -d). `run.sh --stop` stops
# a run whose terminal is gone. The supervisor, the state directory, the run lock
# and the recovery of a killed supervisor: README, "The supervisor".
set -euo pipefail
cd "$(dirname "$0")/.."
REPO_DIR="$(pwd -P)"
# shellcheck source=deploy/run-state.sh
. deploy/run-state.sh
# Before anything is provisioned, read as a secret or run (run-state.sh above only
# defines functions): --stop included, since it runs docker compose from this directory too. Only the owner of the checkout
# (and a group of its own) may be able to write it, and the directories above it.
checkout_trust_refusal "$REPO_DIR" || exit 1
# shellcheck source=deploy/stack-config.sh
. deploy/stack-config.sh
# shellcheck source=deploy/edge-probe.sh
. deploy/edge-probe.sh

# The supervisor's log, status and lock (README, "The supervisor").
STATE_ARG="${RUN_STATE_DIR:-$REPO_DIR/deploy/.run}"
if [[ "${1:-}" == "--stop" && "$#" -eq 1 ]]; then
  set +e
  if [[ ! -e "$STATE_ARG" && ! -L "$STATE_ARG" ]]; then
    echo "[run] no supervisor is running (no state in $STATE_ARG)"
    exit 0
  fi
  prepare_state_dir "$STATE_ARG" "$REPO_DIR" 0 || exit 1
  knob STOP_WAIT RUN_STOP_WAIT 300 1 3600 warn
  stop_run "$STOP_WAIT"
  exit $?
fi
prepare_state_dir "$STATE_ARG" "$REPO_DIR" || exit 1

# One run at a time: the lock is taken before anything else, and a run.sh that
# does not get it changes nothing in the state directory.
TOKEN="$(run_token)" || { echo "[run] ERROR: cannot make a run token (no /dev/urandom or openssl)" >&2; exit 1; }
while :; do
  if ! lock_take "$TOKEN"; then
    if [[ "$LOCK_RESULT" == live && "$LOCK_ROLE" == launcher ]]; then
      echo "[run] ERROR: another run.sh (pid $LOCK_PID) is starting a supervisor: wait for it, or stop it with: bash deploy/run.sh --stop" >&2
    elif [[ "$LOCK_RESULT" == live ]]; then
      echo "[run] ERROR: a supervisor is already running (pid $LOCK_PID, run $LOCK_TOKEN, log $STATE_DIR/supervisor.log): stop it first with: bash deploy/run.sh --stop" >&2
    else
      lock_unknown_help
    fi
    exit 1
  fi
  [[ "$LOCK_RESULT" == recover ]] || break
  # The last run's supervisor died mid-run: its stack is judged and stopped first.
  rc=0
  recover_run "$TOKEN" || rc=$?
  lock_release "$LAUNCH_TOKEN"
  if [[ "$rc" -ne 0 ]]; then
    echo "[run] ERROR: the recovery ended with status $rc (log $STATE_DIR/supervisor.log): fix what it reports, then run deploy/run.sh again" >&2
    exit "$rc"
  fi
  TOKEN="$(run_token)" || { echo "[run] ERROR: cannot make a run token (no /dev/urandom or openssl)" >&2; exit 1; }
done
CONFIG_MINE=0
cleanup_run() {
  # A signal in the middle of a secret write leaves its temporary file, which holds
  # the whole secret. The run lock is still held (by this run, or by the supervisor
  # it started), so no other run is writing: a file left here is a dead run's.
  secret_tmp_sweep "$REPO_DIR" "$REPO_DIR/deploy" "$STATE_DIR"
  lock_release "$TOKEN"
  [[ "$CONFIG_MINE" -eq 0 ]] || rm -f -- "$STATE_DIR/config.yml"
}
trap cleanup_run EXIT
# Files an older run.sh left (it sourced state.sh; nothing is sourced now).
rm -f -- "$STATE_DIR/state.sh" "$STATE_DIR/supervisor.pid" "$STATE_DIR/status.tmp"

# A key file that is missing when the stack starts is made by Docker as a
# directory at the bind source: say so, and how to fix it, before anything else.
refuse_key_dir() { # <path>
  if [[ -d "$1" ]]; then
    echo "[run] ERROR: $1 is a directory (Docker makes one when the stack is started without the key, for example by a plain docker compose up): remove it (rmdir $1) and run deploy/run.sh again" >&2
    exit 1
  fi
}

# The app image builds from a sibling checkout of liz-whiteboard (services.app.build.context
# of the resolved compose config: override files, COMPOSE_FILE, quoting and ${VAR} are
# already applied). An older checkout has no key staging in its entrypoint: the app would
# read the root-owned key files directly as an unprivileged user, fail on them and be
# reported unhealthy only after minutes. A missing checkout is left to compose.
require_key_staging() { # <resolved compose config>
  local ctx entry
  ctx="$(awk '
    /^services:/ { s = 1; next }
    /^[^ ]/ { s = 0 }
    s && /^  [^ ]/ { a = ($0 ~ /^  app:/); b = 0; next }
    s && a && /^    [^ ]/ { b = ($0 ~ /^    build:/); next }
    s && a && b && /^      context:/ { v = $0; sub(/^      context:[ ]*/, "", v); print v; exit }
  ' <<<"$1" | tr -d '\r')"
  ctx="${ctx#[\"\']}"
  ctx="${ctx%[\"\']}"
  [[ -n "$ctx" ]] || return 0
  entry="$ctx/entrypoint.sh"
  if [[ ! -f "$entry" ]]; then
    echo "[run] WARNING: $entry not found: cannot check that the app image stages the key files (liz-whiteboard 6bc857c or later)" >&2
    return 0
  fi
  if ! grep -q '^stage_key_file()' "$entry"; then
    echo "[run] ERROR: the app image would build from $ctx, whose entrypoint.sh cannot stage the key files (it is older than liz-whiteboard 6bc857c): the app would fail to read them and report unhealthy minutes later. Update that checkout (git pull in $ctx), then run deploy/run.sh again" >&2
    return 1
  fi
}
# The signing key and the refresh-token key (OAUTH_REFRESH_KEY_FILE in
# docker-compose.yml: 32 random bytes, hex), and .env, hold secrets: each is made
# and judged by secret_file_provision / secret_file_write (deploy/run-state.sh),
# which keeps them private. A file is owned by you, root or the owner of its
# directory; a root run takes over one owned by anyone else (to root, never to a
# fixed uid). The app image reads the keys as root first and gives its
# unprivileged user its own copy (liz-whiteboard's entrypoint.sh), so it works
# whoever owns the files, with rootless Docker and Podman too. Keep the refresh key
# out of the database backup; losing or changing either key signs every MCP client
# out (they authorize again).
gen_signing_key() {
  local k
  k="$(openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048)" && [[ "$k" == *"BEGIN "*"PRIVATE KEY"* ]] && printf '%s\n' "$k"
}
gen_refresh_key() {
  local k
  k="$(openssl rand -hex 32)" && [[ "$k" =~ ^[0-9a-f]{64}$ ]] && echo "$k"
}

KEYFILE="deploy/oauth-private.pem"
refuse_key_dir "$KEYFILE"
secret_file_provision "$KEYFILE" gen_signing_key || exit 1

REFRESH_KEYFILE="deploy/oauth-refresh.key"
refuse_key_dir "$REFRESH_KEYFILE"
secret_file_provision "$REFRESH_KEYFILE" gen_refresh_key || exit 1
# The app refuses a key shorter than 32 characters.
if [[ "$(tr -d '[:space:]' <"$REFRESH_KEYFILE" | wc -c | tr -d ' ')" -lt 32 ]]; then
  echo "[run] ERROR: $REFRESH_KEYFILE holds fewer than 32 characters: restore the key from your backup of it, or remove it to make a new one (every MCP client then signs in again)" >&2
  exit 1
fi

# .env is auto-loaded by docker compose for ${VAR} interpolation. It holds
# MCP_CLIENT_SECRET, so an existing one is judged on every run.
if [[ -e .env || -L .env ]]; then secret_file_check .env || exit 1; fi
if ! grep -Eq '^[[:space:]]*(export[[:space:]]+)?MCP_CLIENT_SECRET=' .env 2>/dev/null; then
  if ! CLIENT_SECRET="$(openssl rand -hex 24)" || [[ -z "$CLIENT_SECRET" ]]; then
    echo "[run] ERROR: could not generate MCP_CLIENT_SECRET (needs openssl; its message is above)" >&2
    exit 1
  fi
  secret_file_write .env "MCP_CLIENT_SECRET=$CLIENT_SECRET
OAUTH_SIGNING_KEY_KID=as-key" append || exit 1
  unset CLIENT_SECRET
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
STACK_CONFIG="$(stack_compose_config)" || exit 1
require_key_staging "$STACK_CONFIG" || exit 1
parse_stack_config "$STACK_CONFIG"
PROXY_PROBLEM="$(proxy_address_problem "$WANT_SUBNET" "$WANT_GATEWAY" "$WANT_APP_TRUSTED" "$WANT_PROXY_IP")"
case "$PROXY_PROBLEM" in
  "ERROR "*) echo "[run] ERROR: ${PROXY_PROBLEM#ERROR }" >&2; exit 1 ;;
  "WARNING "*) echo "[run] WARNING: ${PROXY_PROBLEM#WARNING }" >&2 ;;
esac
# Caddy published beyond loopback lets a LAN client choose its own rate-limit
# key (X-Forwarded-For): refuse unless ALLOW_LAN_PROXY=1.
lan_publish_gate || exit 1
RECREATE=0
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
    RECREATE=1
  fi
fi

# The edge probe, when PUBLIC_ORIGIN allows one (see probe_skip_reason).
PROBE_SKIP="$(probe_skip_reason "$PUBLIC_URL")"
PROBE_URL=""
if [[ -z "$PROBE_SKIP" ]]; then
  if command -v curl >/dev/null 2>&1; then
    PROBE_URL="$(probe_url "$PUBLIC_URL")"
  else
    PROBE_SKIP="curl is not installed"
  fi
fi
# The supervisor judges the very config judged above: it reads it as text. Until a
# supervisor holds it, this run.sh owns the file and removes it on any exit, a
# failed write included.
CONFIG_MINE=1
if ! secret_file_write "$STATE_DIR/config.yml" "$STACK_CONFIG" replace; then
  echo "[run] ERROR: cannot write $STATE_DIR/config.yml" >&2
  exit 1
fi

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

if ! new_log; then
  echo "[run] ERROR: cannot create $STATE_DIR/supervisor.log" >&2
  exit 1
fi
# A signal may land at any point below: it only records the stop request, which
# is sent once the supervisor has its own handler (it writes `running` then), and
# only to a supervisor whose identity holds (signal_supervisor). The handler
# itself reads nothing: a read builtin run by a trap clears the timeout of the
# `read -t` it interrupted (nap), which then waits forever. The follow loop sends
# the request (FOLLOW_TICK) within one nap.
SUP_READY=0
STOP_WANTED=0
STOP_SENT=0
send_stop() {
  [[ "$SUP_READY" -eq 1 && "$STOP_WANTED" -eq 1 && "$STOP_SENT" -eq 0 ]] || return 0
  STOP_SENT=1
  signal_supervisor "$TOKEN" ||
    echo "[run] WARNING: the supervisor's identity could not be verified, so the stop request was not sent: use bash deploy/run.sh --stop" >&2
  return 0
}
on_signal() { STOP_WANTED=1; }
FOLLOW_TICK=send_stop
# The reader of run.sh's output is gone: nothing more is printed, and nothing else
# changes (the supervisor and the stack are not told).
OUT_DEAD=0
on_pipe() { OUT_DEAD=1; }
trap on_signal INT TERM HUP
trap on_pipe PIPE
# Errexit off from here: a failed write or read is a status this loop handles.
set +e

LAUNCH_OK=1
launch_supervisor run "$TOKEN" "${PROBE_URL:--}" "$RECREATE" "$@" || LAUNCH_OK=0
# The lock and the supervisor carry LAUNCH_TOKEN now (a new one per attempt).
TOKEN="$LAUNCH_TOKEN"
[[ "$LAUNCH_OK" -eq 0 ]] || CONFIG_MINE=0 # the supervisor removes it when it finishes
if [[ "$LAUNCH_OK" -eq 0 ]]; then
  echo "[run] ERROR: the supervisor did not start (log $LOG)" >&2
  exit 1
fi
SUP_READY=1
echo "[run] supervisor pid ${SUP_PID:-?} in $SUP_MODE, log $LOG (stop it with: bash deploy/run.sh --stop)"
send_stop
rc=0
follow_supervisor "$TOKEN" || rc=$?
if [[ "$rc" -eq 255 ]]; then
  # Killed (SIGKILL, the OOM killer): a recovery supervisor ends its up, runs the
  # final check and stops the project.
  echo "[run] ERROR: the supervisor ended without a result (see $LOG)" >&2
  RECOVERY_TOKEN="$(run_token)"
  if lock_take "$RECOVERY_TOKEN" && [[ "$LOCK_RESULT" == recover ]]; then
    recover_run "$RECOVERY_TOKEN"
    lock_release "$LAUNCH_TOKEN"
  else
    [[ "$LOCK_RESULT" != taken ]] || lock_release "$RECOVERY_TOKEN"
    echo "[run] ERROR: no recovery started (the lock: ${LOCK_RESULT:-?}): check what is running with docker compose ps, and run bash deploy/run.sh --stop" >&2
  fi
  exit 1
fi
exit "$rc"
