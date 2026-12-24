#!/usr/bin/env bash
# The supervisor of deploy/run.sh. What it does and why: README, "The supervisor".
# Only run.sh starts it, detached from the terminal, after the config checks:
#   run-supervisor.sh run <token> <launcher pid> <probe url or -> <recreate 0|1> [up args...]
#   run-supervisor.sh recover <token> <launcher pid>
# RUN_STATE_DIR names the state directory run.sh judged; it is judged again here.
# Nothing is sourced from it: the settings are the arguments above, and the
# compose config is config.yml, read as text. Compose runs from that file only;
# the exception is a recovery whose config.yml is gone, which reads the checkout's
# compose files to stop the project (a config.yml that is present but untrusted
# refuses the recovery instead, exit 1).
# It takes the run lock over from its launcher, or does nothing.
MODE="${1:-}"
TOKEN="${2:-}"
LAUNCHER="${3:-}"
cd "$(dirname "$0")/.." || exit 2
REPO_DIR="$(pwd -P)"
# Keeps buildx from running git inside every build context.
export BUILDX_GIT_INFO=0
unset BUILDX_GIT_CHECK_DIRTY

UP_PID=""
UP_START=""
PROBE_PID=""
WATCH_SLEEP=""
INTERRUPTED=0 # a stop or a cancel was asked for
STOP_ALL=0    # a stop: everything goes. A cancel alone may leave the running version up.
UP_SIGNAL_OWED=0
STOP_UNRECORDED=0
UP_STARTED=0
UP_FAMILY="" # the processes under `up` when a cancel ended it (hosts whose environments /proc does not show)
SNAP_OK=0    # SNAP_BEFORE and SNAP_EVENTS describe the project as it was before `up`
SNAP_BEFORE=""
SNAP_EVENTS=""
CONFIG_NAMED=0
LIVE_STOPPED=0 # set by live_exposure_gate once its own stop of the project succeeded

# 0 while `up` runs: its pid alive, not a zombie, and not started at another time (once
# bash has reaped `up`, its pid may belong to another process). A start time that cannot
# be read just now is not "gone": the supervisor would stop looking at an `up` that runs.
up_running() {
  local now
  [[ -n "$UP_PID" ]] && proc_alive "$UP_PID" || return 1
  [[ -z "$UP_START" || "$UP_START" == - ]] && return 0
  now="$(proc_start "$UP_PID" 2>/dev/null)" || return 0
  [[ -z "$now" || "$now" == "$UP_START" ]]
}

# Sends <signal> to `up`: the compose plugin under the docker CLI first (with
# stdout on a terminal the CLI does not pass a TERM on, and once the CLI is gone
# its children are no longer found by its pid), then the CLI.
signal_up() { # <signal name without SIG>
  up_running || return 0
  if [[ "$1" != KILL ]] && command -v pkill >/dev/null 2>&1; then
    pkill -"$1" -P "$UP_PID" 2>/dev/null
  fi
  kill -"$1" "$UP_PID" 2>/dev/null
  return 0
}
# A stop request: SIGTERM, or the file run.sh and --stop write (ask_stop). A cancel request is a
# file only (ask_cancel, from run.sh -d), so a SIGTERM always means stop, whoever sends it. The trap
# only sets flags (no command substitution); stop_poll, called by the main flow, ends `up`. A trap
# that bash fails to run loses nothing: the file is found at the next look (every second while the
# supervisor waits, after the docker call under way otherwise).
stop_up() {
  STOP_ALL=1
  INTERRUPTED=1
  UP_SIGNAL_OWED=1
  [[ -z "$WATCH_SLEEP" ]] || kill -TERM "$WATCH_SLEEP" 2>/dev/null
  return 0
}
stop_poll() {
  local asked=""
  if [[ "$STOP_ALL" -eq 0 ]]; then
    { read -r asked <"$STATE_DIR/stop-request"; } 2>/dev/null
    if [[ "$asked" == "$TOKEN" ]]; then
      STOP_ALL=1
      [[ "$INTERRUPTED" -eq 1 ]] || { INTERRUPTED=1; UP_SIGNAL_OWED=1; }
    fi
  fi
  if [[ "$INTERRUPTED" -eq 0 ]]; then
    asked=""
    { read -r asked <"$STATE_DIR/cancel-request"; } 2>/dev/null
    [[ "$asked" != "$TOKEN" ]] || { INTERRUPTED=1; UP_SIGNAL_OWED=1; }
  fi
  if [[ "$UP_SIGNAL_OWED" -eq 1 && -n "$UP_PID" ]]; then
    UP_SIGNAL_OWED=0
    [[ "$STOP_ALL" -eq 1 ]] || ! command -v pgrep >/dev/null 2>&1 || UP_FAMILY="$(pgrep -P "$UP_PID" 2>/dev/null)"
    signal_up TERM
  fi
  return 0
}
trap stop_up TERM
trap '' HUP INT PIPE TTOU TTIN

# shellcheck source=deploy/stack-config.sh
. "$REPO_DIR/deploy/stack-config.sh"
# shellcheck source=deploy/edge-probe.sh
. "$REPO_DIR/deploy/edge-probe.sh"
# shellcheck source=deploy/run-state.sh
. "$REPO_DIR/deploy/run-state.sh"

case "$MODE" in
  run) ROLE=supervisor ;;
  recover) ROLE=recovery ;;
  *) echo "[run] ERROR: run-supervisor.sh is started by deploy/run.sh" >&2; exit 2 ;;
esac
if ! [[ "$TOKEN" =~ $RUN_TOKEN_RE && "$LAUNCHER" =~ ^[0-9]+$ ]]; then
  echo "[run] ERROR: run-supervisor.sh is started by deploy/run.sh" >&2
  exit 2
fi
prepare_state_dir "${RUN_STATE_DIR:-}" "$REPO_DIR" 0 || exit 2
if ! lock_takeover "$ROLE" "$TOKEN" "$LAUNCHER"; then
  echo "[run] ERROR: the run lock is not held by the run.sh that started this supervisor: it does nothing" >&2
  exit 2
fi
LOG="$STATE_DIR/supervisor.log"
UP_LOG="$STATE_DIR/up.log"
CONFIG="$STATE_DIR/config.yml"
UP_PID_FILE="$STATE_DIR/up.pid"

# Named once: how often the poll looks after the first WATCH_SLOW_AFTER seconds,
# and how long the edge probe keeps asking.
WATCH_SLOW_AFTER=600
WATCH_SLOW_INTERVAL=30
PROBE_DEADLINE=240
PROBE_RETRY_NAP=2
UP_FAIL_TAIL_LINES=20
UP_WRITER_WAIT=5 # seconds up.log's writer gets to finish after up ended
# The settings, whole seconds only: anything else (inf, nan, a sign, a fraction,
# hex, empty) is the default, and a value outside the range is clamped; either
# is said once in the log (knob, edge-probe.sh).
knob WATCH_INTERVAL RUN_WATCH_INTERVAL 3 1 30 warn
knob ORPHAN_GRACE RUN_ORPHAN_GRACE 30 0 120 warn
knob UP_STOP_WAIT RUN_UP_STOP_WAIT 15 0 60 warn
knob PROBE_WAIT RUN_PROBE_WAIT 10 0 60 warn
knob DOCKER_CALL_TIMEOUT DOCKER_CALL_TIMEOUT 60 1 600 warn
knob DOCKER_STOP_TIMEOUT DOCKER_STOP_TIMEOUT 120 1 600 warn
export DOCKER_CALL_TIMEOUT DOCKER_STOP_TIMEOUT

# Waits until <pid> has ended, at most <seconds>.
await_pid() { # <pid> <seconds>
  local waited=0
  while proc_alive "$1" && ((waited < $2)); do
    sleep 1
    waited=$((waited + 1))
  done
}

# Writes up's output to up.log as it comes: past RUN_LOG_MAX_BYTES the file
# becomes up.log.1 and a new up.log starts, so neither grows past the cap by
# more than a line, however fast the containers print. (The state directory is
# private: nobody else can plant an entry there; see prepare_state_dir.)
up_log_writer() {
  umask 077 # the new up.log awk makes after each cut is as private as the first
  UP_LOG="$UP_LOG" awk -v cap="$RUN_LOG_MAX_BYTES" '
    {
      print > ENVIRON["UP_LOG"]
      fflush(ENVIRON["UP_LOG"])
      n += length($0) + 1
      if (n > cap) {
        close(ENVIRON["UP_LOG"])
        system("mv -f -- \"$UP_LOG\" \"$UP_LOG.1\"")
        n = 0
      }
    }'
}

# Keeps the supervisor's own log near RUN_LOG_MAX_BYTES: it is renamed to
# supervisor.log.1 and a new one opened; the old one ends with the line that
# tells run.sh to read the new one. Not while the edge probe runs: it writes to
# the file it started with, which would then be the old one.
cap_logs() {
  local size
  [[ -z "$PROBE_PID" ]] || ! proc_alive "$PROBE_PID" || return 0
  size="$(wc -c <"$LOG" 2>/dev/null)" || size=0
  size="${size//[!0-9]/}"
  if [ "${size:-0}" -gt "$RUN_LOG_MAX_BYTES" ] && fresh_file "$LOG.new"; then
    if mv -f -- "$LOG" "$LOG.1" && mv -f -- "$LOG.new" "$LOG"; then
      echo "[run] log rotated $TOKEN"
      exec >>"$LOG" 2>&1
      echo "[run] the log went on past $RUN_LOG_MAX_BYTES bytes: the earlier lines are in $LOG.1"
    fi
  fi
  return 0
}

# Once the stack answers, ask Caddy through the PUBLIC URL (the way a client
# reaches it, so the edge in between is part of the test) whether it keys the
# request by an address inside the stack network. Runs beside `docker compose up`
# and stops by itself after PROBE_DEADLINE seconds, or when the supervisor ends
# (a probe still waiting when a clean `up -d` ends gets RUN_PROBE_WAIT seconds,
# then is stopped). The answer is Caddy's own: no request reaches the app. One
# fetch per try: its answer is the verdict. A fetch that failed for a reason
# asking again cannot fix (an edge certificate this host does not trust) is
# reported once and the probe stops.
probe_when_up() { # <probe url>
  local deadline status pause=""
  mono_seconds
  deadline=$((MONO_NOW + PROBE_DEADLINE))
  trap 'kill "$pause" 2>/dev/null; exit 0' TERM
  edge_check_subnet "$WANT_SUBNET" || return 0
  while mono_seconds; ((MONO_NOW < deadline)); do
    status=0
    edge_try "$1" "$WANT_SUBNET" "$WANT_EDGE" || status=$?
    [ "$status" -eq 2 ] || return 0
    sleep "$PROBE_RETRY_NAP" &
    pause=$!
    wait "$pause"
  done
  echo "[run] edge probe skipped: $1 did not answer within $PROBE_DEADLINE seconds"
}

# A stop request ends the containers too, not only `up`: a detached `up` that is stopped while it
# still waits (a health check), or one that already returned, leaves them running.
stop_project() {
  local rc=0 out
  echo "[run] stop requested: stopping the project's containers"
  out="$(dk_stop compose "${COMPOSE_FILE_ARGS[@]}" -p "$PROJECT" --profile "*" stop 2>&1)" || rc=$?
  [ -z "$out" ] || printable <<<"$out"
  [ "$rc" -ne 0 ] || { drop_unstarted; return 0; }
  echo "[run] ERROR: the project $PROJECT was not stopped ($(failure_note "$rc" "")): docker compose -p $PROJECT stop" >&2
  owe_stop "$PROJECT"
  return 1
}

# Containers compose created and never started: an `up` that ends while it replaces a container leaves
# the new one like that, and the next `up` then fails on it, or returns 0 without starting it.
unstarted() {
  dk ps -a -q --filter "label=com.docker.compose.project=$PROJECT" --filter "label=com.docker.compose.oneoff=False" --filter status=created
}
drop_unstarted() {
  local ids
  ids="$(unstarted)" && [[ -n "$ids" ]] || return 0
  # shellcheck disable=SC2086
  dk rm $ids >/dev/null || echo "[run] WARNING: containers of project $PROJECT that never started could not be removed: docker compose -p $PROJECT down, then run deploy/run.sh again"
}

# The project's containers (not `compose run` ones, which `up` never makes) as "<id> <state>
# <started at>" lines: a container `up` creates, recreates, stops or starts changes them.
stack_snapshot() {
  local ids out
  ids="$(dk ps -a -q --no-trunc --filter "label=com.docker.compose.project=$PROJECT" --filter "label=com.docker.compose.oneoff=False")" || return 1
  [[ -n "$ids" ]] || return 0
  # shellcheck disable=SC2086
  out="$(dk inspect -f '{{.Id}} {{.State.Status}} {{.State.StartedAt}}' $ids)" || return 1
  LC_ALL=C sort <<<"$out"
}

# The daemon's clock, for docker events: its events and this time are on one scale.
daemon_time() {
  local now
  now="$(dk info -f '{{.SystemTime}}')" || return 1
  [[ "$now" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+(Z|[+-][0-9:]+)$ ]] || return 1
  echo "$now"
}

# What Docker was asked to do to the project's containers, as far as the daemon remembers. A stop
# still under way leaves the container `running` with its old start time, and shows only here. The
# list is read before `up` and after it, and the new lines are what happened in between: a window
# that starts at a time of its own would break when the clock steps back (WSL, NTP).
stack_events() {
  local until
  until="$(daemon_time)" || return 1
  dk events --since 1 --until "$until" --filter type=container \
    --filter "label=com.docker.compose.project=$PROJECT" --filter "label=com.docker.compose.oneoff=False" \
    --filter event=create --filter event=start --filter event=kill --filter event=stop --filter event=die \
    --filter event=destroy --filter event=pause --format '{{.TimeNano}} {{.Action}} {{.Actor.Attributes.name}}'
}

# 0 once no process of the `up` of this run is left: until then it can still change a container.
up_family_ended() {
  local p left waited=0
  [[ -r "/proc/$$/environ" ]] || command -v pgrep >/dev/null 2>&1 || return 1
  while :; do
    left="$(procs_with_token "$TOKEN"; for p in $UP_FAMILY; do ! proc_alive "$p" || echo "$p"; done)"
    [[ -n "$left" ]] || return 0
    ((waited <= UP_STOP_WAIT)) || return 1
    # shellcheck disable=SC2086
    ((waited < UP_STOP_WAIT)) || kill -KILL $left 2>/dev/null
    sleep 1
    waited=$((waited + 1))
  done
}

# A cancelled update: 0 when the version that was running stays up, which takes all of: something
# ran before it, Docker shows that no container was created, recreated, stopped or started, and what
# listens now still passes the exposure check. 1 when the project is to be stopped; says why.
previous_stays() {
  local after events
  if [[ "$SNAP_OK" -ne 1 ]]; then
    echo "[run] update cancelled, but it cannot be decided whether a container changed (docker could not list them before the update): stopping the project $PROJECT"
    return 1
  fi
  if ! grep -q ' running ' <<<"$SNAP_BEFORE"; then
    echo "[run] update cancelled: nothing of project $PROJECT was running before it, so nothing is left running"
    return 1
  fi
  if ! up_family_ended; then
    echo "[run] update cancelled, but it cannot be decided whether a container changed (docker compose up may still be running): stopping the project $PROJECT"
    return 1
  fi
  if ! after="$(stack_snapshot)" || ! events="$(stack_events)"; then
    echo "[run] update cancelled, but it cannot be decided whether a container changed (docker did not answer): stopping the project $PROJECT"
    return 1
  fi
  events="$(grep -vxF -f <(printf '%s\n' "$SNAP_EVENTS") <<<"$events" | sed 's/^[0-9]* //')"
  if [[ "$after" != "$SNAP_BEFORE" || -n "$events" ]]; then
    echo "[run] update cancelled after containers of project $PROJECT had changed: stopping the project, the previous version included"
    [[ -z "$events" ]] || printable <<<"$events" | sed 's/^/[run]   /'
    return 1
  fi
  LIVE_ORPHAN_GRACE_UNTIL=""
  if ! live_exposure_gate; then
    echo "[run] update cancelled, and what was running does not pass the exposure check: it is not kept"
    return 2
  fi
  echo "[run] update cancelled: no container of project $PROJECT was changed. THE PREVIOUS VERSION IS STILL RUNNING. To stop it: docker compose -p $PROJECT stop"
}

# Every way out of the supervisor ends the probe, the watch sleep and an `up`
# still running, removes the files only this run needed (the resolved config can
# hold secrets from the shell), writes the status and frees the lock.
finish() {
  local rc=$?
  if [[ -n "$PROBE_PID" ]] && kill -0 "$PROBE_PID" 2>/dev/null; then
    if [[ "$rc" -eq 0 ]]; then
      local waited=0
      while proc_alive "$PROBE_PID" && ((waited < PROBE_WAIT)); do
        stop_poll
        [[ "$INTERRUPTED" -eq 0 ]] || break
        sleep 1
        waited=$((waited + 1))
      done
    fi
    if kill -0 "$PROBE_PID" 2>/dev/null; then
      [[ "$rc" -ne 0 ]] || echo "[run] edge probe not finished: ask Caddy through the public URL later with: curl -s $PROBE_URL (it answers ok or shared)"
      kill -TERM "$PROBE_PID" 2>/dev/null
    fi
  fi
  PROBE_PID=""
  [[ -z "$WATCH_SLEEP" ]] || kill -TERM "$WATCH_SLEEP" 2>/dev/null
  WATCH_SLEEP=""
  stop_poll
  # An `up` still running is ended before the run is reported done and the lock
  # freed: the next run must not start a second `up` beside it.
  if up_running; then
    signal_up TERM
    await_pid "$UP_PID" "$UP_STOP_WAIT"
    signal_up KILL
  fi
  UP_PID=""
  # After the probe wait, before the config goes: a stop asked for at any point up to here counts.
  if [[ "$UP_STARTED" -eq 1 && "$INTERRUPTED" -eq 1 && "$LIVE_STOPPED" -eq 0 ]]; then
    local kept=0 verdict=1
    if [[ "$STOP_ALL" -eq 0 ]]; then
      previous_stays
      verdict=$?
      case "$verdict" in 0) kept=1; rc=130 ;; 2) rc=1 ;; esac
    fi
    stop_poll # a --stop that arrived while the containers were looked at
    if [[ "$LIVE_STOPPED" -eq 0 && ("$kept" -eq 0 || "$STOP_ALL" -eq 1) ]]; then
      if stop_project; then
        [[ "$rc" -ne 0 ]] || rc=130
      else
        rc=1
      fi
    fi
  fi
  rm -f -- "$CONFIG" "$UP_PID_FILE" "$STATE_DIR/stop-request" "$STATE_DIR/cancel-request"
  # A status that cannot be written new (disk full) is overwritten in place; when
  # even that fails the run looks killed, and the next run.sh recovers it.
  if [[ "$STOP_UNRECORDED" -eq 1 && "$rc" -ne 0 ]]; then
    # The status stays `running` and the lock stays, naming this pid: the run.sh following it sees
    # it gone without a result, and the next one clears the dead lock and recovers again.
    echo "[run] ERROR: cannot write $STATE_DIR/stop-pending: the stop is still owed, so the next run.sh or --stop recovers again" >&2
    return 0
  fi
  write_status "done $rc $TOKEN" || { printf 'done %s %s\n' "$rc" "$TOKEN" >"$STATE_DIR/status"; } 2>/dev/null ||
    echo "[run] ERROR: cannot write $STATE_DIR/status" >&2
  lock_release "$TOKEN"
  return 0
}
trap finish EXIT
# Read before this run reports: a recovery needs the token of the run it recovers.
status_read
RECOVERED_TOKEN=""
[[ "$STATUS_WORD" != running ]] || RECOVERED_TOKEN="$STATUS_TOKEN"
# The project name the stack is pinned to: COMPOSE_PROJECT_NAME or the default, and for a recovery
# the one the run recorded.
PINNED_PROJECT="${COMPOSE_PROJECT_NAME:-$STACK_DEFAULT_PROJECT}"
if [ "$MODE" = recover ]; then
  recorded="$(cat "$STATE_DIR/project" 2>/dev/null)"
  if [[ "$recorded" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then PINNED_PROJECT="$recorded"; fi
fi
if ! write_status "running $TOKEN"; then
  echo "[run] ERROR: cannot write $STATE_DIR/status (disk full?)" >&2
  exit 1
fi

# Checks the saved config's ownership and mode; prints the reason on failure.
config_trusted() {
  local om uid mode me
  if [ -L "$CONFIG" ]; then echo "is a symbolic link"; return 1; fi
  if [ ! -e "$CONFIG" ]; then echo "is missing"; return 1; fi
  if [ ! -f "$CONFIG" ]; then echo "is not a regular file"; return 1; fi
  om="$(path_owner_mode "$CONFIG")" || { echo "has an owner and mode this host cannot read"; return 1; }
  me="$(id -u)"
  read -r uid mode <<<"$om"
  if [ "$uid" != "$me" ] && [ "$uid" != 0 ]; then echo "is owned by uid $uid"; return 1; fi
  if [ "$mode" != 600 ]; then echo "has mode $mode"; return 1; fi
  return 0
}

CONFIG_UNTRUSTED=0
# The compose config run.sh judged (recovery: the one of the run it recovers). Recovery
# with that file gone reads the checkout's compose files again (read and stop only, under
# the pinned project name). Recovery with that file present but not owned by you or root
# with mode 600 does not read anything: the last run's `up` is ended, nothing is stopped
# through compose, and the run exits non-zero naming the command to stop the project.
if [ "$MODE" = recover ] && [ ! -e "$CONFIG" ] && [ ! -L "$CONFIG" ]; then
  if STACK_CONFIG="$(stack_compose_config)"; then
    parse_stack_config "$STACK_CONFIG"
    PROJECT="$PINNED_PROJECT"
  else
    echo "[run] ERROR: the compose config of this run ($CONFIG) is missing" >&2
    PROJECT="$PINNED_PROJECT"
  fi
elif why="$(config_trusted)"; then
  parse_stack_config "$(cat -- "$CONFIG")"
  COMPOSE_FILE_ARGS=(-f "$CONFIG" --project-directory "$REPO_DIR")
  CONFIG_NAMED=1
else
  echo "[run] ERROR: the saved compose config $CONFIG is not owned by you or root with mode 600: $why" >&2
  [ "$MODE" = recover ] || exit 1
  CONFIG_UNTRUSTED=1
  PROJECT="$PINNED_PROJECT"
fi

# The project whose stop is owed until a stop succeeds (stop_pending_check). A trusted config's name
# wins. With no trusted config (untrusted or missing), no record and no COMPOSE_PROJECT_NAME the
# name is a guess, so the marker names none and the next run.sh or --stop refuses. When it cannot be written, a failed
# recovery leaves the status `running`, so the next run.sh or --stop recovers again.
owe_stop() { # <project name, or ? when unknown>
  fresh_write "$STATE_DIR/stop-pending" "$1" || STOP_UNRECORDED=1
}
if [ "$MODE" = recover ]; then
  owed="${PROJECT:-$PINNED_PROJECT}"
  [ "$CONFIG_NAMED" -eq 1 ] || [[ "$recorded" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || [ -n "${COMPOSE_PROJECT_NAME:-}" ] || owed="?"
  owe_stop "$owed"
fi

# The project of this run, for a recovery started from a shell without its COMPOSE_PROJECT_NAME.
if [ "$MODE" = run ] && [ -n "$PROJECT" ]; then
  fresh_write "$STATE_DIR/project" "$PROJECT" || echo "[run] WARNING: cannot write $STATE_DIR/project"
fi

# 0 when <pid> is the `up` that up.pid recorded: the same start time, and (where
# /proc shows it) LIZ_RUN_TOKEN=<token> in its environment.
up_identity_holds() { # <pid> <start> <token>
  local now
  [ "$2" != - ] && now="$(proc_start "$1")" && [ "$now" = "$2" ] && proc_env_token "$1" "$3"
}

# The processes (the docker CLI of `up` and the compose plugin under it) whose
# environment holds LIZ_RUN_TOKEN=<token>. Needs /proc; prints nothing without it.
procs_with_token() { # <token>
  local d
  [ -r "/proc/$$/environ" ] || return 0
  for d in /proc/[0-9]*; do
    [ "${d#/proc/}" != "$$" ] || continue
    tr '\0' '\n' 2>/dev/null <"$d/environ" | grep -qxF "LIZ_RUN_TOKEN=$1" && echo "${d#/proc/}"
  done
  return 0
}

# Recovery: the supervisor of the last run ended mid-run (killed, the OOM killer, a
# reboot). Its `up` is ended when its identity holds, the project is judged once
# more like after a normal run, and then stopped.
if [ "$MODE" = recover ]; then
  echo "[run] recovery: the supervisor of the last run ended without a result"
  up_pid="" up_start="" up_token=""
  { read -r up_pid up_start up_token <"$UP_PID_FILE"; } 2>/dev/null
  [[ "$RECOVERED_TOKEN" =~ $RUN_TOKEN_RE ]] || RECOVERED_TOKEN="$up_token"
  # Where /proc shows environments, the run token finds that run's `up` even when
  # up.pid was never written (killed in between), and nothing else carries it.
  up_pids=()
  if [[ "$RECOVERED_TOKEN" =~ $RUN_TOKEN_RE ]]; then
    while read -r p; do up_pids+=("$p"); done < <(procs_with_token "$RECOVERED_TOKEN")
  fi
  if [ "${#up_pids[@]}" -eq 0 ] && [[ "$up_pid" =~ ^[0-9]+$ ]] && proc_alive "$up_pid"; then
    if up_identity_holds "$up_pid" "$up_start" "$up_token"; then
      up_pids=("$up_pid")
    else
      echo "[run] recovery: pid $up_pid is not the docker compose up of the last run, or this host cannot tell: it is not signalled"
    fi
  fi
  if [ "${#up_pids[@]}" -eq 0 ]; then
    echo "[run] recovery: no docker compose up of the last run is running"
  else
    echo "[run] recovery: ending the docker compose up of the last run (pid ${up_pids[*]})"
    kill -TERM "${up_pids[@]}" 2>/dev/null
    for p in "${up_pids[@]}"; do await_pid "$p" "$UP_STOP_WAIT"; done
    for p in "${up_pids[@]}"; do
      # Killed only when it is still the same process.
      if proc_alive "$p" && { proc_env_token "$p" "$RECOVERED_TOKEN" && [ -r "/proc/$p/environ" ] ||
                              up_identity_holds "$p" "$up_start" "$up_token"; }; then
        kill -KILL "$p" 2>/dev/null
      fi
    done
  fi
  if [ "$CONFIG_UNTRUSTED" -eq 1 ]; then
    echo "[run] ERROR: recovery refuses to judge or stop the project: its saved config is untrusted and compose is not asked again (another config could name other files). The docker compose up of the last run was ended. Stop the project by hand, then run deploy/run.sh: docker compose -p $PROJECT stop" >&2
    [ "$owed" != "?" ] || echo "[run] the name $PROJECT is a guess (no record of the last run's project): check docker compose ls for the project of $REPO_DIR" >&2
    exit 1
  fi
  LIVE_ORPHAN_GRACE_UNTIL=""
  LIVE_BEFORE_STOP=""
  live_exposure_gate || exit 1
  stop=(compose ${COMPOSE_FILE_ARGS[@]+"${COMPOSE_FILE_ARGS[@]}"} --profile "*")
  [ -z "${PROJECT:-}" ] || stop=(compose ${COMPOSE_FILE_ARGS[@]+"${COMPOSE_FILE_ARGS[@]}"} -p "$PROJECT" --profile "*")
  rc=0
  out="$(dk_stop "${stop[@]}" stop 2>&1)" || rc=$?
  [ -z "$out" ] || printable <<<"$out"
  if [ "$rc" -ne 0 ]; then
    echo "[run] ERROR: \`docker ${stop[*]} stop\` failed ($(failure_note "$rc" "")): stop the project by hand" >&2
    exit 1
  fi
  if [ "$owed" = "?" ]; then
    echo "[run] ERROR: the recovery stopped project $PROJECT, but that name is a guess (no saved config, record or COMPOSE_PROJECT_NAME): check docker compose ls, stop the project of $REPO_DIR, then remove $STATE_DIR/stop-pending" >&2
    exit 1
  fi
  # `compose stop` leaves a `compose run` container running, among others: stopped is said of none.
  if ! left="$(dk ps -q --filter "label=com.docker.compose.project=$PROJECT")"; then
    echo "[run] ERROR: the recovery ran the stop, but docker cannot say whether project $PROJECT still runs: docker compose -p $PROJECT stop" >&2
    exit 1
  fi
  if [ -n "$left" ]; then
    echo "[run] ERROR: the recovery ran the stop, but containers of project $PROJECT still run: $(leftover_advice "$PROJECT")" >&2
    exit 1
  fi
  rm -f "$STATE_DIR/stop-pending" || exit 1
  echo "[run] recovery: the project is judged and stopped (containers and volumes kept); start it again with deploy/run.sh"
  exit 0
fi

PROBE_URL="${4:-}"
[ "$PROBE_URL" != - ] || PROBE_URL=""
RECREATE=()
[ "${5:-0}" != 1 ] || RECREATE=(--force-recreate)
UP_ARGS=("${@:6}")
end_before_up() {
  stop_poll
  [[ "$INTERRUPTED" -eq 1 ]] || return 0
  if [[ "$STOP_ALL" -eq 1 ]]; then
    echo "[run] stopped before docker compose up started"
  else
    # What was running is kept only as far as it still passes the exposure check.
    LIVE_ORPHAN_GRACE_UNTIL=""
    live_exposure_gate || exit 1
    echo "[run] update cancelled before docker compose up started: it changed no container, and $(what_runs "$PROJECT")"
  fi
  exit 130
}
end_before_up

if [[ -n "$PROBE_URL" ]]; then
  echo "[run] probing $PROBE_URL once after start"
  probe_when_up "$PROBE_URL" &
  PROBE_PID=$!
fi

# `up` runs in the background, attached or detached; its output (build progress,
# container logs) goes to up.log, not to this log (docker compose logs serves the
# container logs). LIZ_RUN_TOKEN marks it, so a recovery can tell it from another
# process that later gets its pid. See README, "The supervisor", for what the
# poll judges.
fresh_file "$UP_LOG" || { echo "[run] ERROR: cannot create $UP_LOG" >&2; exit 1; }
echo "[run] docker compose up runs; its output (build, container logs) is in $UP_LOG, and docker compose logs shows the containers'"
if ! why="$(config_trusted)"; then
  echo "[run] ERROR: the saved compose config $CONFIG is not owned by you or root with mode 600: $why" >&2
  exit 1
fi
if [ -z "$PROJECT" ]; then
  echo "[run] ERROR: the saved compose config has no project name" >&2
  exit 1
fi
UP=(docker compose "${COMPOSE_FILE_ARGS[@]}" -p "$PROJECT" up --build --remove-orphans ${RECREATE[@]+"${RECREATE[@]}"} ${UP_ARGS[@]+"${UP_ARGS[@]}"})
drop_unstarted # left by an earlier `up` that was killed or cancelled
# Only `up -d` can be cancelled (run.sh stops an attached run): what runs before it is noted.
if up_detached ${UP_ARGS[@]+"${UP_ARGS[@]}"}; then
  if SNAP_EVENTS="$(stack_events)" && SNAP_BEFORE="$(stack_snapshot)"; then SNAP_OK=1; fi
  end_before_up
fi
PREV_BG="${!:-}"
exec 7> >(up_log_writer)
UP_WRITER_PID="${!:-}" # the writer's pid where bash sets $! for it (4.4 and later)
[[ "$UP_WRITER_PID" != "$PREV_BG" ]] || UP_WRITER_PID=""
LIZ_RUN_TOKEN="$TOKEN" "${UP[@]}" </dev/null >&7 2>&1 7>&- &
UP_PID=$!
UP_STARTED=1
exec 7>&-
UP_START="$(proc_start "$UP_PID")" || UP_START=-
fresh_write "$UP_PID_FILE" "$UP_PID $UP_START $TOKEN"
stop_poll # a stop request between `up &` and here

# An offence ends `up` before the offenders are stopped: a running `up` starts a
# container again. `up` gets RUN_UP_STOP_WAIT seconds to end after SIGTERM, then
# SIGKILL.
halt_up() {
  [[ -n "$UP_PID" ]] || return 0
  signal_up TERM
  await_pid "$UP_PID" "$UP_STOP_WAIT"
  signal_up KILL
  wait "$UP_PID" 2>/dev/null
  UP_PID=""
}
LIVE_BEFORE_STOP=halt_up

# Sleeps <seconds> one second at a time, keeping the logs capped every second.
# Ends early when `up` ends; a stop request ends the current second at once.
watch_nap() { # <seconds>
  local i
  for ((i = 0; i < $1; i++)); do
    up_running || return 0
    sleep 1 &
    WATCH_SLEEP=$!
    [[ "$INTERRUPTED" -eq 0 ]] || kill -TERM "$WATCH_SLEEP" 2>/dev/null # a stop request between `sleep &` and here
    wait "$WATCH_SLEEP" 2>/dev/null # a trapped signal ends the wait at once
    WATCH_SLEEP=""
    stop_poll
    cap_logs
    [[ "$INTERRUPTED" -eq 0 ]] || { sleep 1; return 0; }
  done
}

watch_up() {
  while up_running; do
    live_exposure_gate || exit 1
    mono_seconds
    if ((MONO_NOW - WATCH_STARTED < WATCH_SLOW_AFTER)); then
      watch_nap "$WATCH_INTERVAL"
    else
      watch_nap "$WATCH_SLOW_INTERVAL"
    fi
  done
}

mono_seconds
WATCH_STARTED=$MONO_NOW
LIVE_ORPHAN_GRACE_UNTIL=$((MONO_NOW + ORPHAN_GRACE))
# Nothing below waits for an `up` that runs without looking for a stop. bash 5.2 can drop the whole
# command under way when a signal lands, and go on with the next line: a second watch takes over,
# and at the end of this file finish() ends an `up` still running and does the stop.
watch_up
watch_up
UP_RC=1
if ! up_running; then
  wait "$UP_PID"
  UP_RC=$?
fi
if up_running; then
  echo "[run] ERROR: the supervisor lost its watch on docker compose up: ending it"
  exit 1
fi
UP_PID=""
stop_poll # `up` may have ended by itself after the stop was asked for
# The writer ends once everything that held up's output has ended.
[[ -z "$UP_WRITER_PID" ]] || await_pid "$UP_WRITER_PID" "$UP_WRITER_WAIT"
cap_logs
if [[ "$UP_RC" -ne 0 && "$INTERRUPTED" -eq 0 ]]; then
  echo "[run] docker compose up ended with status $UP_RC; the last lines of $UP_LOG:"
  # Control characters (terminal escapes from a build or a container) are replaced:
  # run.sh shows these lines on the terminal.
  tail -n "$UP_FAIL_TAIL_LINES" "$UP_LOG" 2>/dev/null | tr -d '\r' | printable | sed 's/^/[up] /'
fi
LIVE_ORPHAN_GRACE_UNTIL=""
live_exposure_gate || exit 1
# compose can return 0 with a container it created and did not start.
if [[ "$UP_RC" -eq 0 && "$INTERRUPTED" -eq 0 ]] && up_detached ${UP_ARGS[@]+"${UP_ARGS[@]}"} && [[ -n "$(unstarted)" ]]; then
  echo "[run] ERROR: docker compose up returned, but a container of project $PROJECT was never started (docker compose -p $PROJECT ps -a): run deploy/run.sh again"
  UP_RC=1
fi
exit "$UP_RC"
