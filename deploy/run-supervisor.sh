#!/usr/bin/env bash
# The supervisor of deploy/run.sh. Not run by hand: run.sh starts it in a session
# of its own (see start_supervisor there) after it has judged the compose config,
# and only reads its log and its status file.
#
# It runs `docker compose up`, polls what is listening while `up` runs, and
# judges once more when `up` ends (live_exposure_gate in edge-probe.sh): an
# offender is neutralised and the project stopped. Nothing here depends on the
# terminal run.sh was started from:
#   - its stdin is /dev/null and its stdout and stderr are the log file, so a
#     closed terminal, a dead `| tee` or `stty tostop` cannot fail a write (the
#     Docker CLI exits on a write error);
#   - it ignores HUP, INT, PIPE, TTOU and TTIN. The one signal it acts on is TERM,
#     the stop request: `up` is ended (the CLI and the compose plugin under it), the
#     check still runs, and the stack stops the way compose stops it. A signal
#     cannot cut the check short: nothing in it is a `wait` whose status matters;
#   - errexit is off (a failed command is a status the code reads, not an exit),
#     so a signal that lands inside a `$(...)` cannot end it either;
#   - its result is the status file, written last: `done <exit status>`. The pid
#     file holds its pid while it runs.
# Settings arrive in the environment (RUN_STATE_DIR, RUN_WATCH_INTERVAL, ...) and
# in $RUN_STATE_DIR: config.yml (what compose resolved) and state.sh (the
# arguments for `up`, the recreate flag, the probe URL).
RUN_STATE_DIR="${RUN_STATE_DIR:?run-supervisor.sh is started by run.sh}"
cd "$(dirname "$0")/.." || exit 1

UP_PID=""
PROBE_PID=""
WATCH_SLEEP=""
INTERRUPTED=0

# Sends <signal> to `up`: the docker CLI, and the compose plugin under it. With
# stdout on a terminal the CLI does not pass a TERM on, so the plugin gets its own.
signal_up() { # <signal name without SIG>
  [[ -n "$UP_PID" ]] || return 0
  kill -"$1" "$UP_PID" 2>/dev/null
  if [[ "$1" != KILL ]] && command -v pkill >/dev/null 2>&1; then
    pkill -"$1" -P "$UP_PID" 2>/dev/null
  fi
  return 0
}
# The stop request.
stop_up() {
  INTERRUPTED=1
  signal_up TERM
  [[ -z "$WATCH_SLEEP" ]] || kill -TERM "$WATCH_SLEEP" 2>/dev/null
  return 0
}
trap stop_up TERM
trap '' HUP INT PIPE TTOU TTIN

write_status() { # <text>
  printf '%s\n' "$1" >"$RUN_STATE_DIR/status.tmp" && mv -f "$RUN_STATE_DIR/status.tmp" "$RUN_STATE_DIR/status"
}

# shellcheck source=deploy/stack-config.sh
. "$PWD/deploy/stack-config.sh"
# shellcheck source=deploy/edge-probe.sh
. "$PWD/deploy/edge-probe.sh"
# shellcheck disable=SC1091
. "$RUN_STATE_DIR/state.sh"
parse_stack_config "$(<"$RUN_STATE_DIR/config.yml")"

# Waits until <pid> has ended, at most <seconds>.
await_pid() { # <pid> <seconds>
  local waited=0
  while kill -0 "$1" 2>/dev/null && (( waited < $2 )); do
    sleep 1
    waited=$((waited + 1))
  done
}

# Once the stack answers, ask Caddy through the PUBLIC URL (the way a client
# reaches it, so the edge in between is part of the test) whether it keys the
# request by an address inside the stack network. Runs beside `docker compose up`
# and stops by itself after four minutes, or when the supervisor ends (a probe
# still waiting when a clean `up -d` ends gets RUN_PROBE_WAIT seconds, then is
# stopped). The answer is Caddy's own: no request reaches the app. One fetch per
# try: its answer is the verdict. A fetch that failed for a reason asking again
# cannot fix (an edge certificate this host does not trust) is reported once and
# the probe stops.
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
    wait "$nap"
  done
  echo "[run] edge probe skipped: $1 did not answer within 4 minutes"
}

# Every way out of the supervisor ends the probe, the watch sleep and an `up`
# still running, then writes the status.
finish() {
  local rc=$?
  if [[ -n "$PROBE_PID" ]] && kill -0 "$PROBE_PID" 2>/dev/null; then
    if [[ "$rc" -eq 0 ]]; then
      await_pid "$PROBE_PID" "${RUN_PROBE_WAIT:-10}"
    fi
    if kill -0 "$PROBE_PID" 2>/dev/null; then
      [[ "$rc" -ne 0 ]] || echo "[run] edge probe not finished: ask Caddy through the public URL later with: curl -s $PROBE_URL (it answers ok or shared)"
      kill -TERM "$PROBE_PID" 2>/dev/null
    fi
  fi
  PROBE_PID=""
  [[ -z "$WATCH_SLEEP" ]] || kill -TERM "$WATCH_SLEEP" 2>/dev/null
  WATCH_SLEEP=""
  signal_up TERM
  UP_PID=""
  rm -f "$RUN_STATE_DIR/supervisor.pid"
  write_status "done $rc"
  return 0
}
trap finish EXIT

echo $$ >"$RUN_STATE_DIR/supervisor.pid"
write_status running

if [[ -n "$PROBE_URL" ]]; then
  echo "[run] probing $PROBE_URL once after start"
  probe_when_up "$PROBE_URL" &
  PROBE_PID=$!
fi

# The live gate judges what is listening, or can come back, after `up` starts: a
# container `--no-recreate` kept (running, in restart back-off, paused or stopped
# with a restart policy), an orphan the config no longer names, network_mode, a
# network with a LAN address. `up` runs in the background, attached or detached
# (-d, --detach, --wait), and the gate polls until it ends (every
# RUN_WATCH_INTERVAL seconds, default 3; every 30 after ten minutes), then once
# more. An orphan `--remove-orphans` is about to remove is not judged for
# RUN_ORPHAN_GRACE seconds (default 30) of the poll, and is judged in the final
# check; a one-off container (`compose run`) is never removed that way and is
# judged from the first poll. A violation neutralises the offenders (restart
# policy no, stop), stops the project and ends `up`. Every docker call is bounded
# by a timeout, and a call a signal ended is made again.
UP=(docker compose up --build --remove-orphans ${RECREATE[@]+"${RECREATE[@]}"} ${UP_ARGS[@]+"${UP_ARGS[@]}"})
"${UP[@]}" </dev/null &
UP_PID=$!
[[ "$INTERRUPTED" -eq 0 ]] || signal_up TERM # a stop request between `up &` and here

# An offence ends `up` before the offenders are stopped: a running `up` starts a
# container again. `up` gets RUN_UP_STOP_WAIT seconds (default 15) to end after
# SIGTERM, then SIGKILL.
halt_up() {
  [[ -n "$UP_PID" ]] || return 0
  signal_up TERM
  await_pid "$UP_PID" "${RUN_UP_STOP_WAIT:-15}"
  signal_up KILL
  wait "$UP_PID" 2>/dev/null
  UP_PID=""
}
LIVE_BEFORE_STOP=halt_up

WATCH_STARTED=$SECONDS
LIVE_ORPHAN_GRACE_UNTIL=$((SECONDS + ${RUN_ORPHAN_GRACE:-30}))
while kill -0 "$UP_PID" 2>/dev/null; do
  live_exposure_gate || exit 1
  if (( SECONDS - WATCH_STARTED < 600 )); then sleep "${RUN_WATCH_INTERVAL:-3}" & else sleep 30 & fi
  WATCH_SLEEP=$!
  [[ "$INTERRUPTED" -eq 0 ]] || kill -TERM "$WATCH_SLEEP" 2>/dev/null # a stop request between `sleep &` and here
  wait "$WATCH_SLEEP" 2>/dev/null # a trapped signal ends the wait at once
  WATCH_SLEEP=""
done
UP_RC=0
while :; do
  wait "$UP_PID"
  UP_RC=$?
  kill -0 "$UP_PID" 2>/dev/null || break # a trapped signal ended the wait, not `up`
done
UP_PID=""
LIVE_ORPHAN_GRACE_UNTIL=0
live_exposure_gate || exit 1
[[ "$INTERRUPTED" -eq 0 || "$UP_RC" -ne 0 ]] || UP_RC=130
exit "$UP_RC"
