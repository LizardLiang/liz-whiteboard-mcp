#!/usr/bin/env bash
# The state directory, the run lock and the supervisor start of deploy/run.sh and
# deploy/run-supervisor.sh (sourced, not run).
# What the supervisor does and why: README, "The supervisor". Shared here:
#   - the state directory: refused unless only this user (or root) can change it;
#   - files in it: each created new (an entry already there is removed, never
#     followed), and nothing in it is ever sourced;
#   - the run lock ($STATE_DIR/lock, one atomic mkdir), the identity of the
#     process that holds it, and the status file;
#   - starting a supervisor detached from the terminal, following its log, the
#     recovery of a run whose supervisor died, and --stop.
# The caller sets STATE_DIR (prepare_state_dir) and REPO_DIR (physical path).

RUN_LOG_MAX_BYTES=1048576 # supervisor.log and up.log keep about this much of their tail
RUN_TOKEN_RE='^[0-9a-f]{32}$'
SUP_START_TICKS=300 # tenths of a second a supervisor gets to report `running`
SUP_GONE_TICKS=20   # tenths of a second a supervisor whose starter forked gets to report
LOCK_OWNER_TICKS=20 # tenths of a second a lock just made gets to name its owner
LOCK_TAKE_TRIES=5   # looks at a lock that keeps changing hands before giving up
LOCK_CLEAR_STALE_MIN=1 # minutes after which a lock.clear mutex left by a killed clearer is removed
LAUNCH_BLOCK_TRIES=50  # tenths of a second the launcher waits for a supervisor checking the lock
# Set by the functions below (named here so `set -u` callers can read them).
LOCK_STATE="" LOCK_RESULT="" LOCK_WHY="" LOCK_LINE="" LOCK_ROLE="" LOCK_PID="" LOCK_TOKEN="" LOCK_START=""
STATUS_WORD="" STATUS_RC="" STATUS_TOKEN="" SUP_PID="" SUP_MODE="" LOG_REOPEN=0 LOG_PARTIAL=""
LAUNCH_TOKEN=""
OUT_DEAD="${OUT_DEAD:-0}"

# "<uid> <octal mode>" of <path> itself (a symbolic link is not followed): GNU and
# BusyBox `stat -c`, BSD and macOS `stat -f`. Returns 1 when neither can say.
path_owner_mode() { # <path>
  local out
  if out="$(stat -c '%u %a' -- "$1" 2>/dev/null)" && [[ "$out" =~ ^[0-9]+\ [0-7]+$ ]]; then
    echo "$out"
    return 0
  fi
  if out="$(stat -f '%u %Mp%Lp' -- "$1" 2>/dev/null)" && [[ "$out" =~ ^[0-9]+\ [0-7]+$ ]]; then
    echo "$out"
    return 0
  fi
  return 1
}

# The physical path of directory <dir> (no link in it), or nothing and status 1.
physical_path() { # <dir>
  cd -P -- "$1" 2>/dev/null && pwd -P
}

# The group of <path>, or nothing.
path_group() { # <path>
  local out
  if out="$(stat -c '%g' -- "$1" 2>/dev/null)" && [[ "$out" =~ ^[0-9]+$ ]]; then
    echo "$out"
  elif out="$(stat -f '%g' -- "$1" 2>/dev/null)" && [[ "$out" =~ ^[0-9]+$ ]]; then
    echo "$out"
  fi
}

# Words for why <dir> cannot hold run state, or nothing (returns 0) when it can.
# <dir> is a physical path (no link in it: prepare_state_dir resolves it once and
# passes that string); it is judged as written, never resolved again, and the
# judgement ends by checking that it still names the same directory. Refused: a
# symbolic link; not a directory; owned by anyone but this user or root; with any
# group or other permission bit at all (the run's log, status and config hold
# secrets); inside a directory another user could change (owned by someone else,
# or writable by group or others without the sticky bit /tmp has). The directories
# that hold <repo dir> are not judged here, and nor is <repo dir>/deploy (the default
# state directory lives in it): run.sh judges them first (trust_phase1 and
# trust_phase2). A mode or owner this host cannot read is refused.
state_dir_problem() { # <dir, physical> <repo dir, physical>
  local dir="$1" me om uid mode p
  me="$(id -u)"
  if [ -L "$dir" ]; then echo "is a symbolic link"; return 1; fi
  if [ ! -d "$dir" ]; then echo "is not a directory"; return 1; fi
  if [ "$(physical_path "$dir")" != "$dir" ]; then echo "is not the physical path of a directory (resolve it once, then judge that path)"; return 1; fi
  om="$(path_owner_mode "$dir")" || { echo "has an owner and mode this host cannot read (no stat -c or stat -f)"; return 1; }
  read -r uid mode <<<"$om"
  if [ "$uid" != "$me" ] && [ "$uid" != 0 ]; then echo "is owned by uid $uid, not by you ($me) or root"; return 1; fi
  if (( (8#$mode & 8#022) != 0 )); then echo "is writable by its group or others (mode $mode)"; return 1; fi
  if (( (8#$mode & 8#077) != 0 )); then echo "can be read by its group or others (mode $mode; chmod 700 it)"; return 1; fi
  if [ ! -w "$dir" ] || [ ! -x "$dir" ]; then echo "is not writable by you (owner uid $uid, mode $mode)"; return 1; fi
  p="$dir"
  while [ "$p" != / ]; do
    p="${p%/*}"
    [ -n "$p" ] || p=/
    case "$2/" in "${p%/}/"*) break ;; esac
    [ "$p" != "$2/deploy" ] || continue
    om="$(path_owner_mode "$p")" || { echo "is inside $p, whose owner and mode this host cannot read"; return 1; }
    read -r uid mode <<<"$om"
    if [ "$uid" != "$me" ] && [ "$uid" != 0 ]; then echo "is inside $p, owned by uid $uid (another user could swap it)"; return 1; fi
    if (( (8#$mode & 8#022) != 0 && (8#$mode & 8#1000) == 0 )); then echo "is inside $p, which its group or others can write (mode $mode, no sticky bit)"; return 1; fi
  done
  if [ "$(physical_path "$dir")" != "$dir" ]; then echo "is not the physical path of a directory, or changed while it was judged"; return 1; fi
  return 0
}

# Makes <dir> (mode 700) when it does not exist, resolves it ONCE to its physical
# path, and judges that path (state_dir_problem). Sets STATE_DIR to that same
# string (it is never resolved a second time, so nothing swapped in between is
# used) and LOCK; prints the refusal and returns 1 when it cannot be used. Never
# falls back to another directory: --stop and the next run must find the same one.
prepare_state_dir() { # <dir> <repo dir, physical> [create: 1 (default) or 0]
  local why resolved=""
  if [ "${3:-1}" = 1 ] && [ ! -e "$1" ] && [ ! -L "$1" ]; then
    (umask 077 && mkdir -p -- "$1") 2>/dev/null
  fi
  if [ -L "$1" ]; then
    why="is a symbolic link"
  elif [ ! -d "$1" ]; then
    why="is not a directory"
  elif ! resolved="$(physical_path "$1")" || [ -z "$resolved" ]; then
    why="cannot be entered"
  else
    why="$(state_dir_problem "$resolved" "$2")" || true
  fi
  if [ -n "$why" ]; then
    echo "[run] ERROR: the state directory $1 (RUN_STATE_DIR) $why. It holds the supervisor's log, status and lock, so only you (or root) may be able to read or change it: use a directory of your own with mode 700, for example RUN_STATE_DIR=\$HOME/.liz-run (on a Windows drive mounted in WSL every directory is writable by all: use one on the Linux file system)." >&2
    return 1
  fi
  STATE_DIR="$resolved"
  LOCK="$STATE_DIR/lock"
}

# Writes <text> and a line break to <file>, created new and private (mode 600):
# what was there (a file, or a link someone planted) is removed first, and
# noclobber refuses an entry that appears in between.
fresh_write() { # <file> <text>
  rm -f -- "$1" 2>/dev/null
  (umask 077 && set -C && printf '%s\n' "$2" >"$1") 2>/dev/null
}

# Creates <file> empty, new and private (see fresh_write).
fresh_file() { # <file>
  rm -f -- "$1" 2>/dev/null
  (umask 077 && set -C && : >"$1") 2>/dev/null
}

# Files that hold a secret (the two key files, .env, the run's config.yml): every
# one is written and judged by the functions below, and whatever they change (an
# owner, a mode) is read back afterwards: a file that is not private then is
# refused. A repair is never reported from the exit code of chown or chmod.
#   secret_fs_probe        the file system keeps a new file's mode and owner (drvfs
#                          shows mode 777, or the mount's owner, unless it is
#                          mounted with metadata or a restrictive uid= and umask=;
#                          an existing file is judged by owner and mode only);
#   secret_file_check      an existing file is private, and readable by this user;
#   secret_file_write      a new file: written whole in a temporary file in the
#                          same directory, checked, then linked into place (or
#                          renamed after the same look, on a file system with no
#                          hard links);
#   secret_file_provision  a file that exists, or is generated and written.

# The directory <path> is in.
secret_file_dir() { # <path>
  local d="${1%/*}"
  [ "$d" != "$1" ] || d=.
  [ -n "$d" ] || d=/
  echo "$d"
}

# 0 when a secret file owned by <uid> is acceptable: this user (<me>), root, or the
# owner of the file's directory (<dir owner>, may be empty), who can replace the
# file or run.sh whatever its owner is.
secret_owner_ok() { # <uid> <me> <dir owner>
  [ "$1" = "$2" ] || [ "$1" = 0 ] || { [ -n "$3" ] && [ "$1" = "$3" ]; }
}

# 0 when <dir> keeps a mode of 600 and the owner on a file: an empty file is made
# there with a mode of 666, set to 600 and read back, and removed. A file system
# that ignores chmod (a Windows drive mounted in WSL, drvfs) shows every file as
# 0777, or as 0700 owned by the mount's uid= whoever made it (umask=077): the first
# is refused for its mode, the second for its owner when that is not you. Run before
# anything secret is generated, so nothing is left behind. A host that cannot say a file's mode is not judged.
secret_fs_probe() { # <dir>
  local probe="$1/.secret-probe.$$.$RANDOM" om mode uid me rc=0
  if ! (umask 000 && set -C && : >"$probe") 2>/dev/null; then
    echo "[run] ERROR: cannot create a file in $1 (is it writable by you?)" >&2
    return 1
  fi
  chmod 600 "$probe" 2>/dev/null || true
  if om="$(path_owner_mode "$probe")"; then
    read -r uid mode <<<"$om"
    me="$(id -u)"
    if (( (8#$mode & 8#077) != 0 )); then
      echo "[run] ERROR: $1 does not keep a file's mode (a new file shows mode $mode after chmod 600): on a Windows drive mounted in WSL (drvfs) every file looks world-readable; keep this repository on the Linux file system. Nothing was written" >&2
      rc=1
    elif [ "$uid" != "$me" ]; then
      echo "[run] ERROR: $1 does not keep a file's owner (a new file made by you, uid $me, is owned by uid $uid): on a Windows drive mounted in WSL (drvfs, uid= option) the owner of every file is the mount's, and that user can read what you write; keep this repository on the Linux file system. Nothing was written" >&2
      rc=1
    fi
  fi
  rm -f -- "$probe"
  return "$rc"
}

# 0 when the existing secret file <path> is private and this user can read it:
# not a link, owned by this user, root or the owner of its directory, no group or
# other mode bit. A foreign owner is handed to root when this user is root (never
# to a fixed uid: rootless Docker and Podman map uids), else refused; a mode looser
# than 600 is set to 600 when this user can. Owner and mode are then read again:
# a chown or chmod that did nothing (drvfs) is refused, never reported as done. A
# host that cannot say owner and mode is not judged.
secret_file_check() { # <path>
  local f="$1" me dir dom downer="" om uid mode uid0 mode0
  me="$(id -u)"
  if [ -L "$f" ] || [ ! -f "$f" ]; then
    echo "[run] ERROR: $f is a link or not a file: replace it with the real file" >&2
    return 1
  fi
  om="$(path_owner_mode "$f")" || return 0
  read -r uid0 mode0 <<<"$om"
  dir="$(secret_file_dir "$f")"
  if dom="$(path_owner_mode "$dir")"; then downer="${dom%% *}"; fi
  if ! secret_owner_ok "$uid0" "$me" "$downer"; then
    if [ "$me" != 0 ]; then
      echo "[run] ERROR: $f is owned by uid $uid0, not by you ($me), root or the owner of its directory, so that user can read the secret in it: run as root, or: sudo chown $me $f" >&2
      return 1
    fi
    chown -h 0 -- "$f" 2>/dev/null || true
  fi
  if (( (8#$mode0 & 8#077) != 0 )); then
    chmod 600 -- "$f" 2>/dev/null || true
  fi
  om="$(path_owner_mode "$f")" || return 0
  read -r uid mode <<<"$om"
  if ! secret_owner_ok "$uid" "$me" "$downer"; then
    echo "[run] ERROR: $f is owned by uid $uid and chown to root did not take: this file system does not keep a file's owner (a Windows drive mounted in WSL, drvfs), or chown is blocked here (NFS root squash, an immutable flag, a read-only mount): keep this repository on the Linux file system, or chown the file yourself" >&2
    return 1
  fi
  if (( (8#$mode & 8#077) != 0 )); then
    if [ "$uid" = "$me" ] || [ "$me" = 0 ]; then
      echo "[run] ERROR: $f has mode $mode and chmod 600 did not take: on a Windows drive mounted in WSL (drvfs) every file looks world-readable; keep this repository on the Linux file system. Elsewhere, run: chmod 600 $f" >&2
    else
      echo "[run] ERROR: $f is owned by uid $uid and has mode $mode, so other users can read it: run as root, or: sudo chown $me $f && chmod 600 $f" >&2
    fi
    return 1
  fi
  if [ "$me" != 0 ] && [ ! -r "$f" ]; then
    echo "[run] ERROR: $f is not readable by you ($me): run as root, or: sudo chown $me $f" >&2
    return 1
  fi
  if [ "$uid0" != "$uid" ]; then echo "[run] NOTICE: $f was owned by uid $uid0: now owned by root" >&2; fi
  if (( (8#$mode0 & 8#077) != 0 )); then echo "[run] NOTICE: $f had mode $mode0, readable by other users: made it 600" >&2; fi
  return 0
}

# Renames <tmp> to <dest> where nothing is: never replaces an entry, never moves
# into a directory (or a link to one) at <dest>. GNU and BusyBox `mv -T -n`; a mv
# that has no -T (BSD, macOS) is used plainly, after a look at <dest>. 0 only when
# <tmp> is gone from its place.
secret_rename_new() { # <tmp> <dest>
  local err
  if err="$(mv -T -n -- "$1" "$2" 2>&1)"; then
    [ ! -e "$1" ] && [ ! -L "$1" ]
    return
  fi
  case "$err" in
    *ption* | *sage* | *llegal* | *nrecognized*) ;;
    *) return 1 ;;
  esac
  if [ -e "$2" ] || [ -L "$2" ]; then return 1; fi
  mv -- "$1" "$2" 2>/dev/null
}

# "<pid>.<start>" of process <pid>: the part of a secret temporary file's name that
# says which run made it (the start time is what tells a pid that was reused).
secret_run_tag() { # <pid>
  local start
  start="$(proc_start "$1" 2>/dev/null | tr -c 'A-Za-z0-9' _ | tr -d '\n')"
  echo "$1.${start:-unknown}"
}

# Removes the temporary files secret_file_write leaves when a signal ends it
# between creating one and placing it: each holds the whole secret. A file is
# removed when the run that made it (the pid and start time in its name) is this
# one, or is gone; a file of a run that still lives is another run's write in
# progress (the lock is per state directory, not per checkout), and a name this
# version did not make is an older run's.
secret_tmp_sweep() { # <dir...>
  local d f name tag pid start now
  for d in "$@"; do
    for f in "$d"/.secret-new.*; do
      [ -e "$f" ] || [ -L "$f" ] || continue
      name="${f##*/}"
      tag="${name#.secret-new.}"
      pid="${tag%%.*}"
      start="${tag#*.}"
      start="${start%%.*}"
      if [[ ! "$pid" =~ ^[0-9]+$ ]] || [ "$tag" = "$pid" ] || [ -z "$start" ]; then
        rm -f -- "$f" 2>/dev/null
        continue
      fi
      if [ "$pid" = "$$" ]; then
        rm -f -- "$f" 2>/dev/null
        continue
      fi
      if ! proc_alive "$pid"; then
        rm -f -- "$f" 2>/dev/null
        continue
      fi
      now="$(secret_run_tag "$pid")"
      [ "${now#*.}" = unknown ] || [ "$now" = "$pid.$start" ] || rm -f -- "$f" 2>/dev/null
    done
  done
  return 0
}
# Writes <text> and a line break to the secret file <path>, after the file system
# is probed (secret_fs_probe, in <path>'s directory). The content is written whole
# to a private temporary file in the same directory (made under umask 077, named
# for the run that writes it; never through an existing entry), its size is checked, and it is put in place at once, so a failed write
# leaves no partial file. <how>: new (default; an existing entry is an error: the
# file is linked in, which never follows a link and never replaces, or renamed with
# mv -T -n on a file system with no hard links), replace (the
# entry is removed first, never followed) or append (an existing file is judged,
# secret_file_check, and replaced by itself plus the text, with its owner).
secret_file_write() { # <path> <text> [new | replace | append]
  local f="$1" how="${3:-new}" dir me tmp want="" nl=0 uid="" gid="" om placed
  case "$how" in
    new | replace | append) ;;
    *) echo "[run] ERROR: secret_file_write: unknown mode '$how' (new, replace or append)" >&2; return 1 ;;
  esac
  if [ -z "$2" ]; then echo "[run] ERROR: nothing to write to $f" >&2; return 1; fi
  dir="$(secret_file_dir "$f")"
  me="$(id -u)"
  if [ "$how" = append ]; then
    if [ -e "$f" ] || [ -L "$f" ]; then
      secret_file_check "$f" || return 1
      if om="$(path_owner_mode "$f")"; then uid="${om%% *}"; gid="$(path_group "$f")"; fi
    else
      how=new
    fi
  fi
  secret_fs_probe "$dir" || return 1
  if ! tmp="$(umask 077 && mktemp "$dir/.secret-new.$(secret_run_tag "$$").XXXXXX" 2>/dev/null)" || [ -z "$tmp" ]; then
    echo "[run] ERROR: cannot create a file in $dir (is it writable by you?)" >&2
    return 1
  fi
  want="$(printf '%s\n' "$2" | wc -c | tr -d ' ')"
  if [ "$how" = append ]; then
    # A last line with no line break must not take the new line onto itself.
    if [ -s "$f" ] && [ -n "$(tail -c 1 "$f" 2>/dev/null)" ]; then nl=1; fi
    want=$(( $(wc -c <"$f" | tr -d ' ') + nl + want ))
    (umask 077; { cat -- "$f"; if [ "$nl" = 1 ]; then printf '\n'; fi; printf '%s\n' "$2"; } >>"$tmp") 2>/dev/null
  else
    (umask 077; printf '%s\n' "$2" >>"$tmp") 2>/dev/null
  fi
  if [ "$(wc -c <"$tmp" 2>/dev/null | tr -d ' ')" != "$want" ]; then
    rm -f -- "$tmp"
    echo "[run] ERROR: cannot write $f (the disk is full, or the file was cut short): nothing was changed" >&2
    return 1
  fi
  if [ "$how" = append ]; then
    placed=0
    if mv -f -T -- "$tmp" "$f" 2>/dev/null; then
      placed=1
    elif [ -d "$f" ] || [ -L "$f" ]; then
      placed=0
    elif mv -f -- "$tmp" "$f" 2>/dev/null; then
      placed=1
    fi
    if [ "$placed" != 1 ]; then
      rm -f -- "$tmp"
      echo "[run] ERROR: cannot write $f: nothing was changed" >&2
      return 1
    fi
    # The new file is ours; the old one's owner and group stay (the owner of the directory).
    if [ "$me" = 0 ] && [ -n "$uid" ] && [ "$uid" != 0 ]; then chown -h "$uid:${gid:-$uid}" -- "$f" 2>/dev/null || chown -h "$uid" -- "$f" 2>/dev/null || true; fi
  else
    if [ "$how" = replace ]; then rm -f -- "$f" 2>/dev/null; fi
    # link(2) never follows and never replaces; a file system with no hard links
    # (exFAT, some network shares) gets a rename (secret_rename_new), after the same look.
    placed=0
    if [ -e "$f" ] || [ -L "$f" ]; then
      :
    elif ln -- "$tmp" "$f" 2>/dev/null; then
      placed=1
    elif secret_rename_new "$tmp" "$f"; then
      placed=1
    fi
    rm -f -- "$tmp"
    if [ "$placed" != 1 ]; then
      echo "[run] ERROR: cannot create $f (an entry is already there, or the directory is not writable)" >&2
      return 1
    fi
  fi
  if ! secret_file_check "$f"; then
    [ "$how" = append ] || rm -f -- "$f"
    return 1
  fi
}

# Makes sure the secret file <path> exists and is private. An existing file is
# judged (secret_file_check) and must not be empty. A missing one is generated by
# <generator...> (its standard output is the content; it runs only after the file
# system passed secret_fs_probe, and an empty or failed output writes nothing) and
# written (secret_file_write). The caller judges the content of an existing file.
secret_file_provision() { # <path> <generator command...>
  local f="$1" text
  shift
  if [ -e "$f" ] || [ -L "$f" ]; then
    secret_file_check "$f" || return 1
    if [ ! -s "$f" ]; then
      echo "[run] ERROR: $f is empty: restore it from your backup of it, or remove it to make a new one (every MCP client then signs in again)" >&2
      return 1
    fi
    return 0
  fi
  secret_fs_probe "$(secret_file_dir "$f")" || return 1
  echo "[run] generating $f"
  if ! text="$("$@")" || [ -z "$text" ]; then
    echo "[run] ERROR: could not generate $f (needs a working openssl; any message from it is above)" >&2
    return 1
  fi
  secret_file_write "$f" "$text"
}

# A new random run token: 32 hex digits.
run_token() {
  local t
  t="$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
  [[ "$t" =~ $RUN_TOKEN_RE ]] || t="$(openssl rand -hex 16 2>/dev/null)"
  [[ "$t" =~ $RUN_TOKEN_RE ]] || return 1
  echo "$t"
}

# When <pid> started: field 22 of /proc/<pid>/stat (Linux, BusyBox, MSYS), else
# `ps -o lstart=` (macOS, BSD). Returns 1 when this host cannot tell (BusyBox ps
# without /proc has neither).
proc_start() { # <pid>
  local stat f
  if [ -r "/proc/$1/stat" ]; then
    stat="$(cat "/proc/$1/stat" 2>/dev/null)" || return 1
    read -r -a f <<<"${stat##*) }"
    [[ "${f[19]:-}" =~ ^[0-9]+$ ]] || return 1
    echo "proc:${f[19]}"
    return 0
  fi
  # The same words whoever asks: C locale, UTC (no daylight saving). One word,
  # so it fits a space-separated record (up.pid, the lock owner).
  stat="$(LC_ALL=C TZ=UTC0 ps -o lstart= -p "$1" 2>/dev/null)" || return 1
  read -r -a f <<<"$stat"
  [ "${#f[@]}" -ge 4 ] || return 1
  local IFS=_
  echo "ps:${f[*]}"
}

# 0 when <pid> runs. A zombie (ended, not yet reaped: its parent died and the
# host's pid 1 does not reap, as in a container without an init) has ended. A
# process of another user counts as running where /proc shows it.
proc_alive() { # <pid>
  local stat st
  stat=""
  # Where /proc exists the shell reads it itself, with no `$(...)`: run.sh calls this while it follows
  # a run, and bash 5.2 can fail to run a trap for a signal that lands while it parses a command
  # substitution. Without /proc, `ps` is asked in one.
  if [ -d "/proc/$1" ] && { IFS= read -r -d '' stat <"/proc/$1/stat" || [ -n "$stat" ]; } 2>/dev/null; then
    st="${stat##*) }"
    st="${st%% *}"
    # An explicit status: a bare `return` in a function a trap runs gives the
    # status from before the trap (signal_up also runs from the EXIT trap).
    if [ "$st" != Z ] && [ "$st" != X ]; then return 0; fi
    return 1
  fi
  kill -0 "$1" 2>/dev/null || return 1
  st="$(ps -o stat= -p "$1" 2>/dev/null)" || return 0
  [[ "$st" != Z* ]]
}

# 0 when <token> is a whole word of <pid>'s command line.
proc_has_token() { # <pid> <token>
  local args
  if [ -r "/proc/$1/cmdline" ]; then
    args="$(tr '\0' ' ' <"/proc/$1/cmdline" 2>/dev/null)"
  else
    args="$(ps -o args= -p "$1" 2>/dev/null)" || return 1
  fi
  [[ " $args " == *" $2 "* ]]
}

# 0 when <pid> carries LIZ_RUN_TOKEN=<token> in its environment, or when this host
# cannot show an environment (no /proc): then its start time alone identifies it.
proc_env_token() { # <pid> <token>
  [ -r "/proc/$1/environ" ] || return 0
  tr '\0' '\n' 2>/dev/null <"/proc/$1/environ" | grep -qxF "LIZ_RUN_TOKEN=$2"
}

# Writes the owner record of the lock, "<role> <pid> <token> <start>", replacing
# the old one in one rename. <start> is `-` when this host cannot tell it: the lock
# then cannot be verified by anyone else while that pid lives.
lock_write_owner() { # <role> <pid> <token>
  local start tmp="$LOCK/owner.$1.$2"
  start="$(proc_start "$2")" || start=-
  fresh_write "$tmp" "$1 $2 $3 $start" && mv -f -- "$tmp" "$LOCK/owner"
}

# Reads the lock. LOCK_STATE:
#   none     no lock;
#   live     its owner runs: pid alive, start time as recorded, and (a supervisor)
#            the run token in its command line;
#   dead     its owner is gone (no such pid, or the pid started at another time);
#   unknown  it is held but cannot be verified (LOCK_WHY says why).
# Sets LOCK_LINE, LOCK_ROLE, LOCK_PID, LOCK_TOKEN and LOCK_START.
lock_inspect() {
  local i now
  LOCK_LINE=""; LOCK_ROLE=""; LOCK_PID=""; LOCK_TOKEN=""; LOCK_START=""; LOCK_WHY=""
  if [ ! -e "$LOCK" ] && [ ! -L "$LOCK" ]; then LOCK_STATE=none; return 0; fi
  if [ -L "$LOCK" ] || [ ! -d "$LOCK" ]; then
    LOCK_STATE=unknown; LOCK_WHY="it is not a directory"; return 0
  fi
  for ((i = 0; i < LOCK_OWNER_TICKS; i++)); do
    { IFS= read -r LOCK_LINE <"$LOCK/owner"; } 2>/dev/null && break
    LOCK_LINE=""
    if [ ! -d "$LOCK" ]; then LOCK_STATE=none; return 0; fi
    nap 0.1
  done
  if [ -z "$LOCK_LINE" ]; then
    LOCK_STATE=unknown; LOCK_WHY="it names no owner (a run.sh killed while it took the lock)"; return 0
  fi
  read -r LOCK_ROLE LOCK_PID LOCK_TOKEN LOCK_START <<<"$LOCK_LINE"
  case "$LOCK_ROLE" in launcher | supervisor | recovery) ;; *) LOCK_ROLE="" ;; esac
  if [ -z "$LOCK_ROLE" ] || ! [[ "$LOCK_PID" =~ ^[0-9]+$ ]] || ! [[ "$LOCK_TOKEN" =~ $RUN_TOKEN_RE ]] || [ -z "$LOCK_START" ]; then
    LOCK_STATE=unknown; LOCK_WHY="its owner record is not one these scripts write"; return 0
  fi
  if ! proc_alive "$LOCK_PID"; then LOCK_STATE=dead; return 0; fi
  if [ "$LOCK_START" = - ] || ! now="$(proc_start "$LOCK_PID")"; then
    LOCK_STATE=unknown
    LOCK_WHY="this host cannot tell when pid $LOCK_PID started (no /proc/<pid>/stat and no ps -o lstart), so it cannot tell whether that pid is still the $LOCK_ROLE"
    return 0
  fi
  if [ "$now" != "$LOCK_START" ]; then LOCK_STATE=dead; return 0; fi
  if [ "$LOCK_ROLE" != launcher ] && ! proc_has_token "$LOCK_PID" "$LOCK_TOKEN"; then
    LOCK_STATE=unknown; LOCK_WHY="pid $LOCK_PID started when the $LOCK_ROLE did but does not carry its run token"; return 0
  fi
  LOCK_STATE=live
}

# Removes a lock whose owner is gone, under a mutex of its own (mkdir of
# lock.clear): the owner record is read again inside it and the lock removed only
# when it is still the one judged dead (<owner line>). Nobody can take the lock
# while it exists, and nobody else clears it meanwhile, so a lock taken by
# another run in between is never removed. A mutex left by a clearer that was
# killed is removed once it is LOCK_CLEAR_STALE_MIN minutes old.
lock_clear() { # <owner line as inspected>
  local mutex="$STATE_DIR/lock.clear" line=""
  if ! mkdir -- "$mutex" 2>/dev/null; then
    if [ -n "$(find "$mutex" -maxdepth 0 -mmin +"$LOCK_CLEAR_STALE_MIN" 2>/dev/null)" ]; then
      rmdir -- "$mutex" 2>/dev/null
    fi
    return 1
  fi
  { IFS= read -r line <"$LOCK/owner"; } 2>/dev/null
  if [ -n "$line" ] && [ "$line" = "$1" ]; then
    rm -rf -- "$LOCK"
  fi
  rmdir -- "$mutex" 2>/dev/null
  [ ! -e "$LOCK" ]
}

# Takes the lock for this process (role launcher). LOCK_RESULT:
#   taken    it is ours;
#   recover  it is ours, and the status says a supervisor ended mid-run;
#   live     a live run.sh or supervisor holds it (see lock_inspect);
#   unknown  it is held and cannot be verified (LOCK_WHY).
# A lock whose owner is gone is cleared and taken.
lock_take() { # <token>
  local tries
  for ((tries = 0; tries < LOCK_TAKE_TRIES; tries++)); do
    if mkdir -- "$LOCK" 2>/dev/null; then
      if ! lock_write_owner launcher "$$" "$1"; then
        rm -rf -- "$LOCK"
        LOCK_RESULT=unknown; LOCK_WHY="its owner record could not be written"
        return 1
      fi
      status_read
      if [ "$STATUS_WORD" = running ] && [[ "$STATUS_TOKEN" =~ $RUN_TOKEN_RE ]]; then
        LOCK_RESULT=recover
      else
        LOCK_RESULT=taken
      fi
      return 0
    fi
    lock_inspect
    case "$LOCK_STATE" in
      none) ;;
      dead) lock_clear "$LOCK_LINE" || nap 0.2 ;;
      *) LOCK_RESULT="$LOCK_STATE"; return 1 ;;
    esac
  done
  LOCK_RESULT=unknown
  LOCK_WHY="it changed hands while this run.sh tried to take it, or could not be cleared (a leftover $STATE_DIR/lock.clear is removed after $LOCK_CLEAR_STALE_MIN minute)"
  return 1
}

# The supervisor takes over the lock its launcher (<launcher pid>, <token>) holds.
# It fails when the lock is anyone else's, and only one supervisor can take it
# over (mkdir of $LOCK/taken), so a second supervisor of one run (a setsid that
# forked, a slow first attempt) never runs.
lock_takeover() { # <role> <token> <launcher pid>
  local role="" pid="" token=""
  { read -r role pid token _ <"$LOCK/owner"; } 2>/dev/null || return 1
  [ "$role" = launcher ] && [ "$pid" = "$3" ] && [ "$token" = "$2" ] || return 1
  mkdir -- "$LOCK/taken" 2>/dev/null || return 1
  # Read again inside the mutex: the launcher gives up on an attempt that is too
  # slow by taking the mutex itself and writing a new token (launch_block).
  role="" pid="" token=""
  { read -r role pid token _ <"$LOCK/owner"; } 2>/dev/null
  if [ "$role" != launcher ] || [ "$pid" != "$3" ] || [ "$token" != "$2" ]; then
    rmdir -- "$LOCK/taken" 2>/dev/null
    return 1
  fi
  lock_write_owner "$1" "$$" "$2"
}

# Removes the lock when this process holds it with <token>. While it exists
# nobody else can take it, and nobody clears the lock of a live holder.
lock_release() { # <token>
  local role="" pid="" token=""
  { read -r role pid token _ <"$LOCK/owner"; } 2>/dev/null || return 0
  [ "$pid" = "$$" ] && [ "$token" = "$1" ] || return 0
  rm -rf -- "$LOCK"
  return 0
}

# Reads the status file: `running <token>` or `done <exit status> <token>`.
status_read() {
  local a="" b="" c=""
  STATUS_WORD=""; STATUS_RC=""; STATUS_TOKEN=""
  { read -r a b c <"$STATE_DIR/status"; } 2>/dev/null || [ -n "$a" ] || return 0
  case "$a" in
    running) STATUS_WORD=running; STATUS_TOKEN="$b" ;;
    done) STATUS_WORD=done; STATUS_RC="$b"; STATUS_TOKEN="$c" ;;
  esac
  return 0
}

write_status() { # <text>
  local tmp="$STATE_DIR/status.$$"
  fresh_write "$tmp" "$1" && mv -f -- "$tmp" "$STATE_DIR/status"
}

# Sleeps <seconds> (fractions where the shell's read -t takes them) without a
# process per nap: a read with a timeout on a pipe that never has data. Falls
# back to sleep where read -t cannot (bash 3.2) or the pipe cannot be opened.
# A trap handler that runs while a nap is under way must not use the read
# builtin: bash then clears the nap's timeout and the nap never ends (seen with
# bash 5.2). The timeout can also be lost when a signal lands during the read, so
# the stop handler of run.sh writes a line into the pipe, which ends the read, and
# every later nap is a `sleep` (STOP_WANTED).
NAP_FD_OK=""
nap() { # <seconds>
  local rc=0
  if [ -z "$NAP_FD_OK" ]; then
    NAP_FD_OK=0
    { exec 8<> <(:); } 2>/dev/null && NAP_FD_OK=1
  fi
  if [ "$NAP_FD_OK" = 1 ] && [ "${STOP_WANTED:-0}" != 1 ]; then
    read -r -t "$1" -u 8 _ 2>/dev/null || rc=$?
    # 0: woken by a line; over 128: the time is up.
    if [ "$rc" -eq 0 ] || [ "$rc" -gt 128 ]; then return 0; fi
    NAP_FD_OK=0
  fi
  sleep "$1" 2>/dev/null || sleep 1
}

# Starts `run-supervisor.sh <mode> <token> <this pid> [args]` the way <mechanism>
# detaches it: setsid (its own session), perl's POSIX::setsid (macOS), or only a
# process group of its own (the supervisor then ignores the terminal's signals
# itself). Its input is /dev/null and its output the log.
start_detached() { # <mechanism> <mode> <token> [args...]
  local mechanism="$1" sup="$REPO_DIR/deploy/run-supervisor.sh"
  shift
  case "$mechanism" in
    setsid)
      SUP_MODE="its own session"
      RUN_STATE_DIR="$STATE_DIR" setsid bash "$sup" "$1" "$2" "$$" "${@:3}" </dev/null >>"$LOG" 2>&1 8<&- 9<&- & ;;
    perl)
      SUP_MODE="its own session (perl)"
      RUN_STATE_DIR="$STATE_DIR" perl -e 'use POSIX qw(setsid); setsid() or die "setsid: $!"; exec @ARGV' bash "$sup" "$1" "$2" "$$" "${@:3}" </dev/null >>"$LOG" 2>&1 8<&- 9<&- & ;;
    *)
      SUP_MODE="its own process group only: no working setsid or perl on this host"
      set -m
      RUN_STATE_DIR="$STATE_DIR" nohup bash "$sup" "$1" "$2" "$$" "${@:3}" </dev/null >>"$LOG" 2>&1 8<&- 9<&- &
      set +m ;;
  esac
}

# 0 when <pid> is a background job of this shell that still runs (a pid it has
# reaped may belong to another process by now).
own_job_running() { # <pid>
  [[ " $(jobs -pr 2>/dev/null | tr '\n' ' ') " == *" $1 "* ]]
}

# Waits until the supervisor started with <token> reports `running <token>` (or
# is already done). <starter pid> (empty: none to watch) is the process
# start_detached started: once it is gone (a setsid that forked), the supervisor
# gets SUP_GONE_TICKS more. Returns 1 when it did not report in time.
launch_wait() { # <token> <starter pid>
  local i gone=0
  for ((i = 0; i < SUP_START_TICKS; i++)); do
    status_read
    if [ "$STATUS_TOKEN" = "$1" ] && { [ "$STATUS_WORD" = running ] || [ "$STATUS_WORD" = done ]; }; then
      return 0
    fi
    if [ -n "$2" ] && ! own_job_running "$2"; then
      gone=$((gone + 1))
      [ "$gone" -lt "$SUP_GONE_TICKS" ] || return 1
    fi
    nap 0.1
  done
  return 1
}

# Gives up on the attempt started with <token>: takes the takeover mutex itself,
# so no supervisor of that attempt can take the lock over later, and writes a new
# token for the next attempt (LAUNCH_TOKEN). Returns 1 when a supervisor of that
# attempt took the lock over first (it gets the time to report).
launch_block() { # <token>
  local i role="" token=""
  for ((i = 0; i < LAUNCH_BLOCK_TRIES; i++)); do
    if mkdir -- "$LOCK/taken" 2>/dev/null; then
      LAUNCH_TOKEN="$(run_token)" && lock_write_owner launcher "$$" "$LAUNCH_TOKEN"
      rmdir -- "$LOCK/taken" 2>/dev/null
      return 0
    fi
    role="" token=""
    { read -r role _ token _ <"$LOCK/owner"; } 2>/dev/null
    if [ "$role" != launcher ] && [ "$token" = "$1" ]; then return 1; fi
    nap 0.1 # a supervisor is checking the owner record inside the mutex
  done
  return 1
}

# Starts a supervisor and waits until it reports `running <token>` (or is already
# done). The first mechanism that gets one there is used: a setsid or perl that
# exists but cannot detach (some Windows shells) falls through to the next, with
# a new token (launch_block), so a late supervisor of an attempt given up never
# runs. Sets LAUNCH_TOKEN (the token the lock and the supervisor now carry: the
# caller follows and releases with it), SUP_PID (the supervisor's own pid, from
# the lock) and SUP_MODE. Returns 1 when none started.
launch_supervisor() { # <mode: run | recover> <token> [args...]
  local mode="$1" mechanism started=0 child
  local -a mechanisms=()
  LAUNCH_TOKEN="$2"
  shift 2
  SUP_PID=""
  if command -v setsid >/dev/null 2>&1; then mechanisms+=(setsid); fi
  if command -v perl >/dev/null 2>&1; then mechanisms+=(perl); fi
  mechanisms+=(group)
  for mechanism in "${mechanisms[@]}"; do
    start_detached "$mechanism" "$mode" "$LAUNCH_TOKEN" "$@"
    child=$!
    if launch_wait "$LAUNCH_TOKEN" "$child"; then started=1; break; fi
    if ! launch_block "$LAUNCH_TOKEN"; then
      # It took the lock over just as this attempt was given up.
      launch_wait "$LAUNCH_TOKEN" "" && started=1
      break
    fi
    ! own_job_running "$child" || kill -TERM "$child" 2>/dev/null
  done
  [ "$started" -eq 1 ] || return 1
  # Its pid for the liveness look of follow_supervisor (a stop request still
  # verifies it first, see signal_supervisor).
  lock_inspect
  if [ "$LOCK_TOKEN" = "$LAUNCH_TOKEN" ] && [ "$LOCK_ROLE" != launcher ]; then
    SUP_PID="$LOCK_PID"
  fi
  return 0
}

# Prints the lines of the log read so far. A write that fails (the reader of
# `| tee` is gone, the terminal closed) ends the printing, nothing else. The
# supervisor's line `[run] log rotated <token>` says the log went on in a new
# file: it is opened at the next look. A line not yet ended is kept until it is
# (LOG_PARTIAL), so the marker is always seen whole; `flush` prints it anyway.
drain_log() { # <token> [flush]
  local line=""
  if [ "$LOG_REOPEN" -eq 1 ]; then
    { exec 9<"$LOG"; } 2>/dev/null || return 0
    LOG_REOPEN=0
  fi
  while IFS= read -r line <&9; do
    line="$LOG_PARTIAL$line"
    LOG_PARTIAL=""
    if [ "$line" = "[run] log rotated $1" ]; then
      LOG_REOPEN=1
      line=""
      break
    fi
    [[ "${OUT_DEAD:-0}" -eq 1 ]] || printf '%s\n' "$line" 2>/dev/null || OUT_DEAD=1
  done
  LOG_PARTIAL="$LOG_PARTIAL$line"
  if [ "${2:-}" = flush ] && [ -n "$LOG_PARTIAL" ]; then
    [[ "${OUT_DEAD:-0}" -eq 1 ]] || printf '%s\n' "$LOG_PARTIAL" 2>/dev/null || OUT_DEAD=1
    LOG_PARTIAL=""
  fi
  if [ "$LOG_REOPEN" -eq 1 ] && { exec 9<"$LOG"; } 2>/dev/null; then
    LOG_REOPEN=0
  fi
  return 0
}

# Shows the supervisor's log until its status is `done <exit status> <token>`, and
# returns that exit status. Returns 255 when the supervisor is gone without a
# result (killed, the host's OOM killer): the caller starts a recovery.
follow_supervisor() { # <token>
  LOG_REOPEN=0
  LOG_PARTIAL=""
  { exec 9<"$LOG"; } 2>/dev/null || LOG_REOPEN=1
  while :; do
    "${FOLLOW_TICK:-:}"
    drain_log "$1"
    status_read
    if [ "$STATUS_WORD" = done ] && [ "$STATUS_TOKEN" = "$1" ]; then
      drain_log "$1" flush
      [[ "$STATUS_RC" =~ ^[0-9]+$ ]] || STATUS_RC=1
      return "$STATUS_RC"
    fi
    if [ -n "$SUP_PID" ] && ! proc_alive "$SUP_PID"; then
      drain_log "$1" flush
      status_read
      if [ "$STATUS_WORD" = done ] && [ "$STATUS_TOKEN" = "$1" ]; then
        [[ "$STATUS_RC" =~ ^[0-9]+$ ]] || STATUS_RC=1
        return "$STATUS_RC"
      fi
      return 255
    fi
    nap 0.2
  done
}

# Asks the supervisor of <token> (pid LOCK_PID, verified by the caller) to stop: a file that names the
# token, which the supervisor looks for between its steps (every second while it waits), and SIGTERM,
# which only makes it look sooner. Bash can lose a trapped signal; a request for another token is
# ignored.
ask_stop() { # <token>
  # A write that failed because another stop request made the file first is no failure.
  fresh_write "$STATE_DIR/stop-request" "$1" || [ "$(cat "$STATE_DIR/stop-request" 2>/dev/null)" = "$1" ] || echo "[run] WARNING: cannot write $STATE_DIR/stop-request: the stop request is a signal only" >&2
  kill -TERM "$LOCK_PID" 2>/dev/null
}

# Asks the supervisor of <token> to cancel its update (run.sh -d): a file only, so that SIGTERM
# always means stop. When the file cannot be written, the whole stack is stopped instead.
ask_cancel() { # <token>
  fresh_write "$STATE_DIR/cancel-request" "$1" && return 0
  echo "[run] WARNING: cannot write $STATE_DIR/cancel-request: the update cannot be cancelled by itself, so everything is stopped" >&2
  ask_stop "$1"
}

# Sends the supervisor of <token> one stop (ask_stop) or cancel (ask_cancel) request, only when the
# lock says it is that supervisor and its identity holds (lock_inspect: live).
# Returns 1 when it could not be verified (nothing is signalled).
signal_supervisor() { # <token> [cancel]
  lock_inspect
  [ "$LOCK_STATE" = live ] && [ "$LOCK_TOKEN" = "$1" ] && [ "$LOCK_ROLE" != launcher ] || return 1
  if [ "${2:-}" = cancel ]; then ask_cancel "$1"; else ask_stop "$1"; fi
}

# 0 when <up args> make `docker compose up` detached: -d (alone, or bundled ahead of a flag that
# takes a value: -dt30), --detach, --wait, each also with =<a true value> as compose reads it.
up_detached() { # [up args...]
  local a
  for a in "$@"; do
    case "$a" in
      --detach | --wait) return 0 ;;
      --detach=* | --wait=*) [[ ! "${a#*=}" =~ ^(1|t|T|true|TRUE|True)$ ]] || return 0 ;;
      --*) ;;
      -*)
        [[ "$a" =~ ^-[Vyw]*d(.*)$ ]] || continue
        [[ "${BASH_REMATCH[1]}" =~ ^=(0|f|F|false|FALSE|False)$ ]] || return 0 ;;
    esac
  done
  return 1
}

# What to do about containers of <project> that still run: their names (docker's own, a safe
# alphabet) with the command that stops them, a `compose run` container included.
leftover_advice() { # <project name>
  local names call=docker
  ! declare -F dk >/dev/null || call=dk
  names="$("$call" ps --format '{{.Names}}' --filter "label=com.docker.compose.project=$1" 2>/dev/null)" || names=""
  names="$(printf '%s\n' "$names" | LC_ALL=C grep -xE '[A-Za-z0-9][A-Za-z0-9_.-]*' | tr '\n' ' ')" || names=""
  names="${names% }"
  if [ -n "$names" ]; then
    echo "$names. Stop them with: docker stop $names (docker compose -p $1 stop leaves a \`docker compose run\` container running)"
  else
    echo "docker compose -p $1 stop"
  fi
}

# A new log for the next supervisor; the previous one is kept as supervisor.log.1
# (a recovery keeps the log of the run it recovers there).
new_log() {
  LOG="$STATE_DIR/supervisor.log"
  [ ! -f "$LOG" ] || [ -L "$LOG" ] || mv -f -- "$LOG" "$LOG.1"
  fresh_file "$LOG"
}

# Holding the lock (lock_take said recover), starts a recovery supervisor for the
# run whose supervisor ended mid-run, shows its log and returns its exit status.
# It ends that run's `up` (only a process whose identity holds), judges the
# project once more (live_exposure_gate) and stops it. The caller releases the
# lock with LAUNCH_TOKEN afterwards (launch_supervisor may change the token).
recover_run() { # <token the lock is held with>
  LAUNCH_TOKEN="$1"
  echo "[run] the supervisor of the last run ended without a result (status: running): starting a recovery supervisor that ends its docker compose up, runs the final check and stops the project"
  new_log || { echo "[run] ERROR: cannot create $STATE_DIR/supervisor.log" >&2; return 1; }
  if ! launch_supervisor recover "$1"; then
    echo "[run] ERROR: the recovery supervisor did not start (log $LOG): stop the project by hand (docker compose -p <project> stop)" >&2
    return 1
  fi
  echo "[run] recovery supervisor pid ${SUP_PID:-?} in $SUP_MODE, log $LOG"
  local rc=0
  follow_supervisor "$LAUNCH_TOKEN" || rc=$?
  if [ "$rc" -eq 255 ]; then
    echo "[run] ERROR: the recovery supervisor ended without a result too (see $LOG): check what runs with docker compose ps and stop it by hand" >&2
    rc=1
  fi
  return "$rc"
}

# What to tell the user about a lock that is held but cannot be verified.
lock_unknown_help() {
  echo "[run] the run lock $LOCK is held, but $LOCK_WHY. Nothing is signalled." >&2
  if [ -n "$LOCK_PID" ]; then
    echo "[run] check with ps whether pid $LOCK_PID is run.sh or run-supervisor.sh (run token $LOCK_TOKEN); stop a supervisor with kill -TERM $LOCK_PID. When neither runs, remove the lock: rm -rf '$LOCK'" >&2
  else
    echo "[run] when no run.sh or run-supervisor.sh runs (check with ps), remove the lock: rm -rf '$LOCK'" >&2
  fi
}

# run.sh --stop: asks the supervisor that holds the lock to stop (it ends `up`,
# runs the final check, and compose stops the stack); starts a recovery when its
# supervisor died mid-run; with no run, stops the containers (stop_leftovers).
# Signals only a verified holder.
stop_run() { # <seconds to wait>
  local i token rc
  lock_inspect
  case "$LOCK_STATE" in
    unknown)
      lock_unknown_help
      return 1 ;;
    live)
      if [ "$LOCK_ROLE" = launcher ]; then
        echo "[run] run.sh (pid $LOCK_PID) is still checking the config and has no supervisor yet: run --stop again in a moment" >&2
        return 1
      fi
      token="$LOCK_TOKEN"
      echo "[run] asking supervisor $LOCK_PID to stop the stack (log $STATE_DIR/supervisor.log)"
      ask_stop "$token"
      for ((i = 0; i < $1; i++)); do
        status_read
        if [ "$STATUS_WORD" = done ] && [ "$STATUS_TOKEN" = "$token" ]; then
          stop_report
          return $?
        fi
        lock_inspect
        if [ "$LOCK_STATE" != live ] || [ "$LOCK_TOKEN" != "$token" ]; then
          status_read
          if [ "$STATUS_WORD" = done ] && [ "$STATUS_TOKEN" = "$token" ]; then
            stop_report
            return $?
          fi
          break
        fi
        nap 1
      done
      lock_inspect
      if [ "$LOCK_STATE" = live ] && [ "$LOCK_TOKEN" = "$token" ]; then
        echo "[run] ERROR: supervisor $LOCK_PID is still running after $1 s: see $STATE_DIR/supervisor.log" >&2
        return 1
      fi ;;
  esac
  # No live holder: a supervisor that ended mid-run gets a recovery.
  token="$(run_token)" || { echo "[run] ERROR: cannot make a run token (no /dev/urandom or openssl)" >&2; return 1; }
  if ! lock_take "$token"; then
    case "$LOCK_RESULT" in
      unknown) lock_unknown_help ;;
      *) echo "[run] another run.sh took the lock (pid $LOCK_PID): run --stop again" >&2 ;;
    esac
    return 1
  fi
  rc=0
  if [ "$LOCK_RESULT" = recover ]; then
    if [ "${STOP_CONFIG_REFUSED:-0}" -eq 1 ]; then
      # A recovery runs docker compose with the config; the containers are stopped without it.
      echo "[run] ERROR: the last run ended without a result, and its recovery needs a configuration that passes: only its containers are stopped now. Fix what is listed above, then run --stop again" >&2
      rc=1
    else
      recover_run "$token" || rc=$?
      token="$LAUNCH_TOKEN"
      [ "$rc" -ne 0 ] || { lock_release "$token"; return 0; }
    fi
  else
    status_read
    echo "[run] no supervisor is running (state in $STATE_DIR${STATUS_WORD:+; last status: $STATUS_WORD $STATUS_RC})"
  fi
  # Whatever started them (`up -d`, a cancelled update, a run that died): the containers are stopped.
  if stop_leftovers; then
    [ "${STOP_CONFIG_REFUSED:-0}" -eq 1 ] || rc=0
  else
    rc=1
  fi
  lock_release "$token"
  return "$rc"
}

# docker, with the time limit of edge-probe.sh when it is loaded.
state_docker() { # <docker arguments>
  if declare -F dk >/dev/null; then dk "$@"; else docker "$@"; fi
}

# The project of this checkout: the one the last run recorded, else COMPOSE_PROJECT_NAME, else the default.
stack_project() {
  local project=""
  [ -z "${STATE_DIR:-}" ] || { IFS= read -r project <"$STATE_DIR/project"; } 2>/dev/null
  [[ "$project" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || project="${COMPOSE_PROJECT_NAME:-$STACK_DEFAULT_PROJECT}"
  echo "$project"
}

# What runs now, for a message: asked, never assumed.
what_runs() { # <project>
  local running
  if ! running="$(state_docker ps -q --filter "label=com.docker.compose.project=$1" 2>/dev/null)"; then
    echo "docker does not say what runs now (docker compose -p $1 ps)"
  elif [ -n "$running" ]; then
    echo "what was running still runs"
  else
    echo "nothing of project $1 is running"
  fi
}

# Stops every running container of <project> that was started from this checkout, `docker compose
# run` ones included, by docker's labels: no compose file, .env or saved config is read. Containers
# of the same project name from another directory are named and left alone. 0 only when none runs.
stop_containers() { # <project>
  local own left rc=0 stop=state_docker
  local -a mine=(--filter "label=com.docker.compose.project=$1" --filter "label=com.docker.compose.project.working_dir=$REPO_DIR")
  if ! own="$(state_docker ps -q "${mine[@]}")"; then
    echo "[run] ERROR: docker cannot say whether project $1 runs: docker compose -p $1 stop" >&2
    return 1
  fi
  if [ -n "$own" ]; then
    echo "[run] stopping the containers of project $1: $(state_docker ps --format '{{.Names}}' "${mine[@]}" 2>/dev/null | LC_ALL=C grep -xE '[A-Za-z0-9][A-Za-z0-9_.-]*' | tr '\n' ' ')"
    ! declare -F dk_stop >/dev/null || stop=dk_stop
    # shellcheck disable=SC2086
    "$stop" stop $own >/dev/null || rc=$?
  fi
  if ! left="$(state_docker ps -q --filter "label=com.docker.compose.project=$1")"; then
    echo "[run] ERROR: docker cannot say whether project $1 still runs: docker compose -p $1 stop" >&2
    return 1
  fi
  if [ -n "$left" ]; then
    echo "[run] ERROR: containers of project $1 still run$([ "$rc" -eq 0 ] && echo " that were not started from $REPO_DIR" || echo ", docker stop failed"): $(leftover_advice "$1")" >&2
    return 1
  fi
  if [ -n "$own" ]; then echo "[run] stopped: no container of project $1 runs (containers and volumes are kept)"; else echo "[run] nothing of project $1 is running"; fi
}

# Stops the project an earlier stop still owes (stop-pending), else this checkout's.
stop_leftovers() {
  local project="" marker="$STATE_DIR/stop-pending"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ ! -f "$marker" ] || [ -L "$marker" ] || { IFS= read -r project <"$marker"; } 2>/dev/null
    # A marker that names no project: stop_pending_check refuses and says what to do.
    [[ "$project" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { stop_pending_check; return $?; }
  else
    project="$(stack_project)"
  fi
  stop_containers "$project" && stop_pending_check
}

# What --stop, and a run.sh told to stop, says once the supervisor is done: "stopped" only when
# nothing of the project runs. What the supervisor left running is stopped here.
stop_report() {
  local running project
  project="$(stack_project)"
  if [ -e "$STATE_DIR/stop-pending" ] || [ -L "$STATE_DIR/stop-pending" ] ||
    ! running="$(state_docker ps -q --filter "label=com.docker.compose.project=$project")" || [ -n "$running" ]; then
    stop_leftovers || return 1
  fi
  echo "[run] stopped (done $STATUS_RC)"
}

# A recovery or a stop request that did not stop its project leaves $STATE_DIR/stop-pending, which names it. 0 when
# nothing is owed: no marker, or that project has no running container (the marker is removed).
stop_pending_check() {
  local marker="$STATE_DIR/stop-pending" project="" running call=docker
  [ -e "$marker" ] || [ -L "$marker" ] || return 0
  if [ -f "$marker" ] && [ ! -L "$marker" ]; then
    { IFS= read -r project <"$marker"; } 2>/dev/null
  fi
  if ! [[ "$project" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
    echo "[run] ERROR: the last stop or recovery did not stop its project and $marker names none: check docker compose ls, stop it, then remove that file" >&2
    return 1
  fi
  ! declare -F dk >/dev/null || call=dk
  if ! running="$("$call" ps -q --filter "label=com.docker.compose.project=$project")"; then
    echo "[run] ERROR: the last stop or recovery did not stop project $project and docker cannot say whether it still runs: docker compose -p $project stop" >&2
    return 1
  fi
  if [ -n "$running" ]; then
    echo "[run] ERROR: the last stop or recovery did not stop project $project, whose containers still run (docker compose -p $project stop): $(leftover_advice "$project")" >&2
    return 1
  fi
  rm -f -- "$marker"
}
