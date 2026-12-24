#!/usr/bin/env bash
# Bring up the full liz-whiteboard stack behind one origin (http://localhost:8080).
# Provisions a persistent RS256 signing key and a refresh-token key (both mounted
# into the app) and an MCP client secret (written to .env, auto-loaded by
# compose) if absent, saves and judges the resolved config, then hands the stack to a
# supervisor detached from the terminal (deploy/run-supervisor.sh) and shows its
# log. Extra arguments go to `docker compose up` (e.g. -d). `run.sh --stop` stops
# a run whose terminal is gone. The supervisor, the state directory, the run lock
# and the recovery of a killed supervisor: README, "The supervisor".
set -euo pipefail
cd "$(dirname "$0")/.." && cd -P .
REPO_DIR="$(pwd -P)"
# ---- BEGIN TRUST: judged before anything else is sourced, read as a secret or run ----
# Who can write what this run reads. A root (or any) run sources deploy/*.sh, reads
# the compose files, .env and env files, builds the images from their build contexts
# and mounts files from the host: any other account that can change one of them
# gets this user's rights (a privileged container is host root). Two passes, one
# rule, applied by trust_judge to a set of paths:
#   1. before the first `source`: the repository root, deploy/, its scripts and
#      the compose file names, .env and the two key files (a key another account
#      owns is refused before any run takes it over);
#   2. judges the saved resolved config. First the content gate (deploy/trust-config.py,
#      an allow-list: the shipped services, the settings each may carry and their
#      values; anything else refuses), then the walk of the compose file names, deploy/
#      and the host paths the gate lets through: build contexts, key files, the
#      Caddyfile and the attachments directory. Build trees follow their .dockerignore
#      files. RUN_WALK_SECS (default 120) bounds the walk; a missing path is judged by
#      its nearest directory.
# A path is refused when it is writable by others, writable by a group that is not
# its owner's private group, owned by anyone but you, root or the owner of the
# repository root, or has a POSIX ACL (an ACL on a directory above is refused only
# when it grants write). Every directory above a judged path keeps the swap rule.
# A link is judged and so is its target; a link that leads nowhere is judged by the
# directory its target would be made in.
TRUST_ME="$(id -u)"
TRUST_RUID=""
TRUST_SECS="${RUN_LOOKUP_SECS:-5}"
if ! [[ "$TRUST_SECS" =~ ^[0-9]+$ ]] || [ "$TRUST_SECS" -lt 1 ]; then TRUST_SECS=5; fi
TRUST_HUNG=""
TRUST_LINE=""
TRUST_OK_PAIRS=$'\n'
TRUST_NO_PAIRS=$'\n' TRUST_PGIDS=$'\n' TRUST_PGID="" TRUST_PNAME=""
TRUST_PAIR_WHY=""
TRUST_PW_LIST="" TRUST_GR_LIST="" TRUST_PW_READ=0 TRUST_GR_READ=0
TRUST_ACL_TOOL=""
TRUST_ANC_DONE=$'\n'
TRUST_ENTRIES=$'\n' TRUST_TREES=$'\n' TRUST_PRUNE=$'\n' TRUST_ANC_ONLY=$'\n'
TRUST_PROBLEMS="" TRUST_REASON="" TRUST_HITS="" TRUST_ACL_HITS=$'\n'
TRUST_UNREADABLE="has an owner and mode this host cannot read (no stat -c or stat -f)"
TRUST_PY_TREE='
import errno, os, sys
for p in sys.stdin.buffer.read().split(b"\0"):
    if not p:
        continue
    try:
        names = os.listxattr(p, follow_symlinks=False)
    except OSError as e:
        if e.errno not in (errno.ENOENT, errno.ENOTSUP, errno.ENODATA, errno.ENOTDIR):
            sys.stdout.buffer.write(p + b"\t?\n")
        continue
    if "system.posix_acl_access" in names or "system.posix_acl_default" in names:
        sys.stdout.buffer.write(p + b"\n")
'
TRUST_PY_WRITE='
import errno, os, struct, sys
try:
    a = os.getxattr(sys.argv[1], "system.posix_acl_access", follow_symlinks=False)
except OSError as e:
    print("N" if e.errno in (errno.ENOENT, errno.ENOTSUP, errno.ENODATA) else "?")
    sys.exit(0)
mask, named = 7, []
for i in range(4, len(a) - 7, 8):
    tag, perm, _ = struct.unpack("<HHI", a[i:i + 8])
    if tag == 0x10:
        mask = perm
    elif tag in (2, 8):
        named.append(perm)
print("W" if any((p & 2) and (mask & 2) for p in named) else "N")
'

# Sets TRUST_S_UID, TRUST_S_GID and TRUST_S_MODE (octal) of <path> itself, a link not
# followed: GNU and BusyBox `stat -c`, BSD and macOS `stat -f`. 1 when neither can say.
trust_stat() { # <path>
  local out
  if out="$(stat -c '%u %g %a' -- "$1" 2>/dev/null)" && [[ "$out" =~ ^[0-9]+\ [0-9]+\ [0-7]+$ ]]; then
    :
  elif out="$(stat -f '%u %g %Mp%Lp' -- "$1" 2>/dev/null)" && [[ "$out" =~ ^[0-9]+\ [0-9]+\ [0-7]+$ ]]; then
    :
  else
    return 1
  fi
  read -r TRUST_S_UID TRUST_S_GID TRUST_S_MODE <<<"$out"
}

# 0 when <uid> is you, root or the owner of the repository root.
trust_uid_ok() { # <uid>
  [ "$1" = "$TRUST_ME" ] || [ "$1" = 0 ] || [ "$1" = "$TRUST_RUID" ]
}

# Runs <command...> for at most <secs> seconds, its output in <out file>. 124 when it
# did not end in time. The output goes to a file, never a pipe: a command that
# is killed leaves children that would hold a pipe open and hang the reader.
trust_bounded() { # <secs> <out file> <command...>
  local secs="$1" out="$2" pid dog rc=0
  shift 2
  if command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@" >"$out" 2>/dev/null </dev/null || rc=$?
    return "$rc"
  fi
  "$@" >"$out" 2>/dev/null </dev/null &
  pid=$!
  ( sleep "$secs"; kill "$pid" 2>/dev/null ) >/dev/null 2>&1 &
  dog=$!
  wait "$pid" 2>/dev/null || rc=$?
  kill "$dog" 2>/dev/null || true
  wait "$dog" 2>/dev/null || true
  [ "$rc" -lt 128 ] || rc=124
  return "$rc"
}

# Sets TRUST_LINE to the passwd or group line of <key> (a name or an id), asked
# directly of the name services (getent, else /etc/<db>). 0 found, 1 not found, 2 the
# host cannot tell (a lookup that did not answer in time, or failed): TRUST_HUNG says
# why, and every later lookup fails at once, so a dead name service costs one wait.
trust_lookup() { # <passwd | group> <key>
  local out rc=0
  TRUST_LINE=""
  [ -z "$TRUST_HUNG" ] || return 2
  if command -v getent >/dev/null 2>&1; then
    out="$(mktemp 2>/dev/null)" || { TRUST_HUNG="no temporary file for getent"; return 2; }
    trust_bounded "$TRUST_SECS" "$out" getent "$1" "$2" || rc=$?
    case "$rc" in
      0) TRUST_LINE="$(sed -n 1p "$out")" ;;
      2) ;;
      124 | 137 | 143) TRUST_HUNG="getent $1 $2 did not answer within $TRUST_SECS seconds" ;;
      *) TRUST_HUNG="getent $1 $2 failed (status $rc)" ;;
    esac
    rm -f "$out"
    [ -z "$TRUST_HUNG" ] || return 2
  elif [ -r "/etc/$1" ]; then
    TRUST_LINE="$(awk -F: -v k="$2" '$1 == k || $3 == k { print; exit }' "/etc/$1" 2>/dev/null)"
  else
    TRUST_HUNG="/etc/$1 cannot be read and there is no getent"
    return 2
  fi
  [ -n "$TRUST_LINE" ]
}

# Reads the whole passwd or group list once (TRUST_PW_LIST, TRUST_GR_LIST). A name
# service that cannot list its accounts gives a short or empty list: trust_pair_check
# compares it with the direct lookups and refuses on a difference.
trust_enum() { # <passwd | group>
  local out rc=0 text=""
  [ -z "$TRUST_HUNG" ] || return 2
  if command -v getent >/dev/null 2>&1; then
    out="$(mktemp 2>/dev/null)" || { TRUST_HUNG="no temporary file for getent"; return 2; }
    trust_bounded "$TRUST_SECS" "$out" getent "$1" || rc=$?
    case "$rc" in
      124 | 137 | 143) TRUST_HUNG="getent $1 did not answer within $TRUST_SECS seconds" ;;
      *) text="$(cat "$out")" ;;
    esac
    rm -f "$out"
  elif [ -r "/etc/$1" ]; then
    text="$(cat "/etc/$1")"
  fi
  [ -z "$TRUST_HUNG" ] || return 2
  if [ "$1" = passwd ]; then TRUST_PW_LIST="$text" TRUST_PW_READ=1; else TRUST_GR_LIST="$text" TRUST_GR_READ=1; fi
}

# 0 when <gid> is the private group of <uid> and nobody else is in it. Looked up
# directly (one getent for the uid, one for the gid): <uid> has <gid> as its primary
# group (the caller with no passwd entry is read from `id -g`), the group has an
# entry and lists no member but <uid>, and no listed account other than <uid> has it
# as its primary group. An owner or group that a direct lookup finds and the list
# lacks shows a name service that cannot list its accounts: the primary groups of
# other accounts cannot be checked, so the answer is no. Sets TRUST_PAIR_WHY.
trust_pair_check() { # <uid> <gid>
  local uid="$1" gid="$2" name pgid members=""
  TRUST_PAIR_WHY=""
  trust_primary_gid "$uid"
  name="$TRUST_PNAME"
  pgid="$TRUST_PGID"
  if [ -z "$pgid" ]; then
    TRUST_PAIR_WHY="${TRUST_HUNG:-uid $uid has no passwd entry}"
    return 1
  fi
  [ "$pgid" = "$gid" ] || { TRUST_PAIR_WHY="gid $gid is not the primary group of uid $uid"; return 1; }
  if ! trust_lookup group "$gid"; then
    TRUST_PAIR_WHY="${TRUST_HUNG:-gid $gid has no group entry}"
    return 1
  fi
  IFS=: read -r _ _ _ members <<<"$TRUST_LINE"
  if [ -n "$members" ] && awk -F, -v n="$name" '{ for (i = 1; i <= NF; i++) if ($i != "" && $i != n) bad = 1 } END { exit !bad }' <<<"$members"; then
    TRUST_PAIR_WHY="group $gid lists a member other than uid $uid"
    return 1
  fi
  [ "$TRUST_PW_READ" = 1 ] || trust_enum passwd || { TRUST_PAIR_WHY="$TRUST_HUNG"; return 1; }
  [ "$TRUST_GR_READ" = 1 ] || trust_enum group || { TRUST_PAIR_WHY="$TRUST_HUNG"; return 1; }
  if [ -n "$name" ] && ! awk -F: -v u="$uid" '$3 == u { f = 1 } END { exit !f }' <<<"$TRUST_PW_LIST"; then
    TRUST_PAIR_WHY="uid $uid is found by a direct lookup but missing from the account list: this host's name service cannot list its accounts, so the other accounts whose primary group is $gid cannot be seen"
    return 1
  fi
  if ! awk -F: -v g="$gid" '$3 == g { f = 1 } END { exit !f }' <<<"$TRUST_GR_LIST"; then
    TRUST_PAIR_WHY="gid $gid is found by a direct lookup but missing from the group list: this host's name service cannot list its groups"
    return 1
  fi
  if awk -F: -v g="$gid" -v u="$uid" '$4 == g && $3 != u { f = 1 } END { exit !f }' <<<"$TRUST_PW_LIST"; then
    TRUST_PAIR_WHY="another account has gid $gid as its primary group"
    return 1
  fi
  return 0
}

# Sets TRUST_PGID to the primary group of <uid> (the caller with no passwd entry is
# read from `id -g`), empty when unknown. Remembered for the run.
trust_primary_gid() { # <uid>
  local hit
  TRUST_PGID="" TRUST_PNAME=""
  case "$TRUST_PGIDS" in
    *$'\n'"$1="*) hit="${TRUST_PGIDS#*$'\n'"$1"=}"; hit="${hit%%$'\n'*}"; TRUST_PGID="${hit%% *}"; TRUST_PNAME="${hit#* }"; return 0 ;;
  esac
  if trust_lookup passwd "$1"; then
    TRUST_PNAME="${TRUST_LINE%%:*}"
    IFS=: read -r _ _ _ TRUST_PGID _ <<<"$TRUST_LINE"
  elif [ -z "$TRUST_HUNG" ] && [ "$1" = "$TRUST_ME" ]; then
    TRUST_PGID="$(id -g)"
  fi
  [ -n "$TRUST_HUNG" ] || TRUST_PGIDS+="$1=$TRUST_PGID $TRUST_PNAME"$'\n'
}

# trust_pair_check, remembered for the run (one lookup per uid and gid).
trust_pair_private() { # <uid> <gid>
  local key="$1:$2"
  case "$TRUST_OK_PAIRS" in *$'\n'"$key"$'\n'*) return 0 ;; esac
  case "$TRUST_NO_PAIRS" in *$'\n'"$key"$'\n'*) return 1 ;; esac
  if trust_pair_check "$1" "$2"; then
    TRUST_OK_PAIRS+="$key"$'\n'
    return 0
  fi
  TRUST_NO_PAIRS+="$key"$'\n'
  return 1
}

# Sets TRUST_ACL_TOOL: python3 (Linux, reads the xattr), getfacl, or a GNU or BSD ls
# (shows a `+`), else none.
trust_acl_pick() {
  local t
  [ -z "$TRUST_ACL_TOOL" ] || return 0
  TRUST_ACL_TOOL=none
  for t in python3 getfacl ls; do
    case "$t" in
      python3) { [ "$(uname -s)" = Linux ] && command -v python3 >/dev/null 2>&1 && python3 -I -c 'import os; os.listxattr' >/dev/null 2>&1; } || continue ;;
      getfacl) { [ "$(uname -s)" = Linux ] && command -v getfacl >/dev/null 2>&1; } || continue ;;
      ls) { [ "$(uname -s)" = Darwin ] || ls --version >/dev/null 2>&1; } || continue ;;
    esac
    TRUST_ACL_TOOL="$t"
    break
  done
}

# 0 when the file system of <path> has no POSIX ACLs at all (so nothing to read).
trust_fs_no_acl() { # <path>
  case "$(stat -f -c %T -- "$1" 2>/dev/null)" in
    msdos | vfat | exfat | fat | ntfs | cifs | smb | smb2 | 9p | v9fs | drvfs) return 0 ;;
  esac
  return 1
}

# 0 when every entry and tree being judged is on a file system with no POSIX ACLs.
trust_fs_all_no_acl() {
  local l
  while IFS= read -r l; do
    [ -z "$l" ] || trust_fs_no_acl "$l" || return 1
  done <<<"$TRUST_ENTRIES$TRUST_TREES"
  return 0
}

# Reads paths (one per line, no links) from standard input and prints each one that
# has an ACL (any entry, access or default), and "<path><TAB>?" for one that cannot
# be read. The caller has chosen a tool (trust_acl_pick).
trust_acl_scan() {
  case "$TRUST_ACL_TOOL" in
    python3) tr '\n' '\0' | python3 -I -c "$TRUST_PY_TREE" && echo "#done" ;;
    getfacl) tr '\n' '\0' | xargs -0 getfacl -p -s -- 2>&1 | awk '/^# file: / { print substr($0, 9) } /^getfacl:/ { print $0 "\t?" } END { print "#done" }' ;;
    ls) tr '\n' '\0' | xargs -0 ls -ldn -- 2>&1 | awk '$1 ~ /\+$/ { for (i = 0; i < 8; i++) sub(/^[^ ]+ +/, ""); print } $1 !~ /^[-dlcbps]/ { print $0 "\t?" } END { print "#done" }' ;;
  esac
}

# Prints yes when an ACL on directory <dir> gives a named user or group write
# access, no when it does not, unknown when this host cannot tell.
trust_acl_write() { # <dir>
  local out
  case "$TRUST_ACL_TOOL" in
    python3)
      out="$(python3 -I -c "$TRUST_PY_WRITE" "$1" 2>/dev/null)"
      case "$out" in W) echo yes ;; N) echo no ;; *) echo unknown ;; esac
      ;;
    getfacl)
      if out="$(getfacl -p -- "$1" 2>/dev/null)" && [ -n "$out" ]; then
        awk -F: '/^(user|group):[^:]+:/ {
            p = $3; sub(/[ \t].*/, "", p); e = p
            if ($0 ~ /#effective:/) { e = $0; sub(/.*#effective:/, "", e) }
            if (p ~ /w/ && e ~ /w/) w = 1
          } END { print w ? "yes" : "no" }' <<<"$out"
      else
        echo unknown
      fi
      ;;
    ls)
      if [ "$(uname -s)" = Darwin ]; then
        ls -lde -- "$1" 2>/dev/null | awk '/^ *[0-9]+: .* allow / && /(write|append|add_file|add_subdirectory|delete|chown)/ { f = 1 } END { print f ? "yes" : "no" }'
      elif ls -ldn -- "$1" 2>/dev/null | awk '{ exit !($1 ~ /\+$/) }'; then
        echo yes
      else
        echo no
      fi
      ;;
    *)
      if trust_fs_no_acl "$1"; then echo no; else echo unknown; fi
      ;;
  esac
}

# Judges directory <dir> above a judged path: it must not be swappable. Refused:
# an owner other than you, root or the owner of the repository root; write by
# others, or by a group that is not its owner's private group, with no sticky bit;
# an ACL that grants write (or one this host cannot read). A link is judged by
# its owner only (its target is judged as a path of its own). Sets TRUST_WHY.
trust_ancestor() { # <dir>
  local d="$1" w
  case "$TRUST_ANC_DONE" in *$'\n'"$d"$'\n'*) return 0 ;; esac
  trust_stat "$d" || { TRUST_WHY="$d $TRUST_UNREADABLE"; return 1; }
  if ! trust_uid_ok "$TRUST_S_UID"; then
    TRUST_WHY="$d is owned by uid $TRUST_S_UID, not by you ($TRUST_ME), root or the owner of $REPO_DIR (uid $TRUST_RUID): it could be swapped for another directory"
    return 1
  fi
  if [ ! -L "$d" ] && (( (8#$TRUST_S_MODE & 8#1000) == 0 )); then
    if (( (8#$TRUST_S_MODE & 8#002) != 0 )); then
      TRUST_WHY="$d can be written by any user (mode $TRUST_S_MODE) and has no sticky bit: another user could swap a directory inside it"
      return 1
    fi
    if (( (8#$TRUST_S_MODE & 8#020) != 0 )) && ! trust_pair_private "$TRUST_S_UID" "$TRUST_S_GID"; then
      TRUST_WHY="$d can be written by its group (gid $TRUST_S_GID, mode $TRUST_S_MODE) and has no sticky bit; that group is not private to its owner (${TRUST_PAIR_WHY:-?}): another user could swap a directory inside it"
      return 1
    fi
    w="$(trust_acl_write "$d")"
    case "$w" in
      no) ;;
      yes) TRUST_WHY="$d has an ACL that gives another user write access and no sticky bit: another user could swap a directory inside it"; return 1 ;;
      *) TRUST_WHY="$d may have an ACL this host cannot read (it needs python3, getfacl or a GNU ls) and has no sticky bit: install python3 or the acl package"; return 1 ;;
    esac
  fi
  TRUST_ANC_DONE+="$d"$'\n'
}

# Judges every directory above <path>, by the path as written and by its physical
# path. Sets TRUST_WHY.
trust_ancestors() { # <path>
  local p="$1" q phys parent="${1%/*}"
  [ -n "$parent" ] || parent=/
  q="$parent"
  while :; do
    trust_ancestor "$q" || return 1
    [ "$q" != / ] || break
    q="${q%/*}"
    [ -n "$q" ] || q=/
  done
  if [ -d "$parent" ] && phys="$(cd -P -- "$parent" 2>/dev/null && pwd -P)" && [ -n "$phys" ] && [ "$phys" != "$parent" ]; then
    q="$phys"
    while :; do
      trust_ancestor "$q" || return 1
      [ "$q" != / ] || break
      q="${q%/*}"
      [ -n "$q" ] || q=/
    done
  fi
  return 0
}

trust_nearest_dir() { # <path>
  local d="$1"
  while [ ! -d "$d" ] && [ "$d" != / ]; do
    d="${d%/*}"; [ -n "$d" ] || d=/
  done
  printf '%s\n' "$d"
}

trust_add_entry() { # <path>: a file, link or directory judged by itself
  local p="$1"
  if [ ! -e "$p" ] && [ ! -L "$p" ]; then p="$(trust_nearest_dir "$p")"; fi
  case "$TRUST_ENTRIES" in *$'\n'"$p"$'\n'*) return 0 ;; esac
  TRUST_ENTRIES+="$p"$'\n'
}
trust_add_tree() { # <dir>: a directory judged with everything in it
  [ -d "$1" ] || { trust_add_entry "$1"; return 0; }
  case "$TRUST_TREES" in *$'\n'"$1"$'\n'*) return 0 ;; esac
  TRUST_TREES+="$1"$'\n'
}
trust_add_prune() { # <path> [root]: left out of the trees (of <root> only, when given) and judged as an entry
  if [ -n "${2:-}" ]; then TRUST_PRUNE+="$2"$'\t'"$1"$'\n'; else TRUST_PRUNE+="$1"$'\n'; fi
  trust_add_entry "$1"
}
# A data directory the containers write to: pruned from the trees.
trust_add_data() { # <path>
  TRUST_PRUNE+="$1"$'\n'
}

# The build inputs of context <ctx> (and of its Dockerfile <df>, relative to the
# context unless absolute; empty for Dockerfile): the context directory itself, the
# Dockerfile and the ignore file are judged; what is inside is the whole tree, minus
# what the ignore file keeps out of the build when it says so in a plain way: with
# no `!` line, every line that is a plain relative name; or an allow-list (`*`
# first, then plain `!name` lines): only the `!name` entries. Any other shape is
# the whole tree.
trust_add_context() { # <ctx> <dockerfile>
  local ctx="$1" df="${2:-Dockerfile}" ignore line n first="" neg=0 allow=1 names="" entries=""
  [ -e "$ctx" ] || TRUST_PROBLEMS+="build context $ctx does not exist"$'\n'
  trust_add_entry "$ctx"
  case "$df" in /*) ;; *) df="$ctx/$df" ;; esac
  trust_add_entry "$df"
  trust_add_entry "$ctx/.dockerignore"
  ignore="$df.dockerignore"
  [ -f "$ignore" ] || ignore="$ctx/.dockerignore"
  if [ ! -d "$ctx" ] || [ -L "$ctx" ] || [ ! -f "$ignore" ] || [ -L "$ignore" ]; then
    trust_add_tree "$ctx"
    return 0
  fi
  trust_add_entry "$ignore"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    case "$line" in "" | "#"*) continue ;; esac
    [ -n "$first" ] || first="$line"
    if [ "${line#!}" != "$line" ]; then
      neg=1
      n="${line#!}"
      n="${n#/}"; n="${n#./}"; n="${n%/}"
      case "$n" in "" | *[\*\?\[\\]* | *..*) allow=0 ;; *) entries+="$n"$'\n' ;; esac
    else
      n="${line#/}"; n="${n#./}"; n="${n%/}"
      case "$n" in "" | *[\*\?\[\\]* | *..*) ;; *) names+="$n"$'\n' ;; esac
    fi
  done <"$ignore"
  if [ "$neg" = 0 ]; then
    trust_add_tree "$ctx"
    while IFS= read -r n; do [ -z "$n" ] || trust_add_prune "$ctx/$n" "$ctx"; done <<<"$names"
  elif [ "$allow" = 1 ] && [ "$first" = "*" ]; then
    while IFS= read -r n; do
      [ -z "$n" ] || trust_add_tree "$ctx/$n"
    done <<<"$entries"
  else
    trust_add_tree "$ctx"
  fi
}

# The content gate is an allow-list over the resolved config, in deploy/trust-config.py (judged in
# pass 1 like the scripts): the shipped services and, for each, the settings and values it may
# carry. Anything else refuses. The README, "The content gate", says how to extend it.

# The values as the checkout's docker-compose.yml resolves with the shell and .env, as JSON, in a
# compose run of its own: no COMPOSE_FILE, override or included text of another file can change
# them, so the gate requires the judged values to equal these. A stop that has no secret yet uses
# the same stand-in as resolve_stack_config.
trust_secret_in_env() {
  grep -Eq '^[[:space:]]*(export[[:space:]]+)?MCP_CLIENT_SECRET=' "$REPO_DIR/.env" 2>/dev/null
}

trust_source_json() {
  if [[ -z "${MCP_CLIENT_SECRET:-}" ]] && ! trust_secret_in_env; then
    export MCP_CLIENT_SECRET=not-made-yet
  fi
  GIT_TERMINAL_PROMPT=0 docker compose -f - --project-directory "$REPO_DIR" config --format json <"$REPO_DIR/docker-compose.yml" 2>/dev/null
}

# Text another account may have chosen (a file name, compose's error) reaches the terminal
# without control characters: C0 but tab and newline, DEL and UTF-8 encoded C1 become '?'.
trust_printable() {
  LC_ALL=C sed $'s/\302[\200-\237]/?/g' | LC_ALL=C tr '\000-\010\013-\037\177' '?'
}

trust_config_lines() { # <resolved compose JSON>
  local sibling="$(dirname "$REPO_DIR")/liz-whiteboard" allow_net=0 out source
  [ "${ALLOW_LAN_PROXY:-0}" != 1 ] || allow_net=1
  if ! command -v python3 >/dev/null 2>&1 || ! python3 -I -c 'import json, ipaddress' >/dev/null 2>&1; then
    printf 'fail\tthis check reads the resolved compose config with python3 (json and ipaddress modules): install python3\n'
    return 0
  fi
  if ! source="$( (trust_source_json) )" || [ -z "$source" ]; then
    printf 'fail\tcannot read the secrets as compose resolves them (docker compose config on the shipped docker-compose.yml failed)\n'
    return 0
  fi
  if out="$(printf '%s\n' "$1" | TRUST_SOURCE="$source" python3 -I "$REPO_DIR/deploy/trust-config.py" "$REPO_DIR" "$sibling" "${ATTACHMENTS_HOST_DIR:-}" "$allow_net" "${COMPOSE_PROJECT_NAME:-$STACK_DEFAULT_PROJECT}" 2>/dev/null)"; then
    printf '%s\n' "$out"
  else
    printf 'fail\tcannot read the resolved compose config with deploy/trust-config.py\n'
  fi
}

trust_config_json() { # <resolved compose YAML>
  local err out rc=0
  err="$(mktemp)" || return 1
  out="$(printf '%s\n' "$1" | GIT_TERMINAL_PROMPT=0 docker compose -f - --project-directory "$REPO_DIR" --profile '*' config --format json --no-env-resolution 2>"$err")" || rc=$?
  trust_printable <"$err" >&2
  rm -f "$err"
  printf '%s\n' "$out"
  return "$rc"
}

trust_add_input_names() {
  local f
  for f in compose.yaml compose.yml compose.override.yaml compose.override.yml docker-compose.yaml docker-compose.yml docker-compose.override.yaml docker-compose.override.yml .env deploy/oauth-private.pem deploy/oauth-refresh.key; do
    trust_add_entry "$REPO_DIR/$f"
  done
}

# The physical path of <path>: its directory resolved, the last name kept.
trust_phys() { # <path>
  local d b
  if [ -d "$1" ]; then (cd -P -- "$1" 2>/dev/null && pwd -P) || echo "$1"; return 0; fi
  d="${1%/*}"; b="${1##*/}"
  [ -n "$d" ] || d=/
  if d="$(cd -P -- "$d" 2>/dev/null && pwd -P)"; then
    echo "${d%/}/$b"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -I -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1"
  else
    echo "$1"
  fi
}

trust_data_dir() { # <path>
  local p="$1"
  while [ "$p" != / ] && [ "${p%/}" != "$p" ]; do p="${p%/}"; done
  if [ -L "$p" ]; then
    TRUST_PROBLEMS+="$p is a link: the attachments directory must be a real directory"$'\n'
    return 0
  fi
  case "$p" in
    /*) ;;
    *) TRUST_PROBLEMS+="$p is not an absolute path"$'\n'; return 0 ;;
  esac
  if ! p="$(trust_phys "$p")"; then
    TRUST_PROBLEMS+="cannot resolve the physical data directory"$'\n'
    return 0
  fi
  trust_add_data "$p"
  if [ -d "$p" ]; then
    TRUST_ANC_ONLY+="$p"$'\n'
  else
    trust_add_entry "$p"
  fi
}

trust_attachments_dir() {
  local p="${ATTACHMENTS_HOST_DIR:-$PWD/deploy/attachments}" parent base
  while [ "$p" != / ] && [ "${p%/}" != "$p" ]; do p="${p%/}"; done
  case "$p" in
    /*) ;;
    *) echo "[run] ERROR: $p is not an absolute path" >&2; return 1 ;;
  esac
  if [ -L "$p" ]; then
    echo "[run] ERROR: $p is a link: the attachments directory must be a real directory" >&2
    return 1
  fi
  case "$p" in
    *$'\t'* | *$'\n'*) echo "[run] ERROR: the attachments directory contains a tab or newline" >&2; return 1 ;;
  esac
  if ! parent="$(trust_phys "${p%/*}/")"; then
    echo "[run] ERROR: cannot resolve the physical parent of $p" >&2
    return 1
  fi
  base="${p##*/}"
  case "$base" in
    .) export ATTACHMENTS_HOST_DIR="$parent" ;;
    ..) export ATTACHMENTS_HOST_DIR="${parent%/*}"; ATTACHMENTS_HOST_DIR="${ATTACHMENTS_HOST_DIR:-/}" ;;
    *) export ATTACHMENTS_HOST_DIR="${parent%/}/$base" ;;
  esac
}

# Makes TRUST_ENTRIES and TRUST_TREES hold the targets of every link in them: a
# link is judged, and so is where it leads. A target that is a file is an entry, a
# directory a tree, one that does not exist is judged by the nearest directory
# that does (where it would be made). A link whose chain cannot be resolved is
# refused. Links inside the trees are read too (a few rounds).
trust_follow_links() {
  local e t round=0 new_trees="" t2 links tf err
  while IFS= read -r e; do
    [ -L "$e" ] || continue
    t="$(readlink -f -- "$e" 2>/dev/null)" || t=""
    if [ -z "$t" ]; then TRUST_PROBLEMS+="$e is a link whose target cannot be resolved"$'\n'; continue; fi
    if [ -d "$t" ]; then trust_add_tree "$t"
    elif [ -e "$t" ]; then trust_add_entry "$t"
    else
      trust_add_entry "$(trust_nearest_dir "$t")"
    fi
  done <<<"$TRUST_ENTRIES"
  new_trees="$TRUST_TREES"
  while [ "$round" -lt 6 ] && [ -n "${new_trees//$'\n'/}" ]; do
    round=$((round + 1))
    err="$(mktemp 2>/dev/null)" || { TRUST_PROBLEMS+="cannot make a temporary file"$'\n'; return 0; }
    links="$(trust_find_trees "$new_trees" -type l -exec sh -c 'for l; do readlink -f -- "$l" || echo "BROKEN:$l"; done' sh '{}' + 2>"$err")" || TRUST_PROBLEMS+="$(sed -n 1p "$err"): this check cannot read everything it must judge"$'\n'
    rm -f "$err"
    new_trees=""
    while IFS= read -r t; do
      [ -n "$t" ] || continue
      case "$t" in BROKEN:*) TRUST_PROBLEMS+="${t#BROKEN:} is a link whose target cannot be resolved"$'\n'; continue ;; esac
      tf=0
      while IFS= read -r t2; do
        [ -n "$t2" ] || continue
        case "$t/" in "$t2/"*) tf=1; break ;; esac
      done <<<"$TRUST_TREES"
      [ "$tf" = 0 ] || continue
      case "$TRUST_ENTRIES$TRUST_TREES" in *$'\n'"$t"$'\n'*) continue ;; esac
      if [ -d "$t" ]; then trust_add_tree "$t"; new_trees+="$t"$'\n'
      elif [ -e "$t" ]; then trust_add_entry "$t"
      else
        trust_add_entry "$(trust_nearest_dir "$t")"
      fi
    done <<<"$links"
  done
  [ -z "${new_trees//$'\n'/}" ] || TRUST_PROBLEMS+="links lead through more than 6 levels of directories ($(printf '%s' "$new_trees" | sed -n 1p) and more): this check stops there and refuses"$'\n'
}

# find over the trees in <newline list> with the prune list, then <find args...>.
trust_find_trees() { # <newline list of trees> <find arguments...>
  local list="$1" root l rc=0
  local -a prune=()
  shift
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    prune=()
    while IFS= read -r l; do
      case "$l" in
        *$'\t'*) [ "${l%%$'\t'*}" = "$root" ] || continue; l="${l#*$'\t'}" ;;
      esac
      case "$l" in "$root"/*) ;; *) continue ;; esac
      [ "${#prune[@]}" -eq 0 ] || prune+=(-o)
      l="${l//\\/\\\\}"; l="${l//\*/\\*}"; l="${l//\?/\\?}"; l="${l//\[/\\[}"
      prune+=(-path "$l")
    done <<<"$TRUST_PRUNE"
    if [ "${#prune[@]}" -gt 0 ]; then
      find "$root" '(' "${prune[@]}" ')' -prune -o "$@" || rc=$?
    else
      find "$root" "$@" || rc=$?
    fi
  done <<<"$list"
  return "$rc"
}

# Adds to TRUST_HITS every path (entries and trees) that is not trustworthy by mode,
# owner or name. A group-writable path is accepted only when its (owner, group) is a
# pair trust_pair_private vouches for: pairs are asked about only when the paths hold
# a group-writable one that belongs to a candidate pair.
trust_find_offenders() {
  local u g pair probe out err rc=0 l seen=""
  local -a pairs=() expr=() ents=()
  err="$(mktemp 2>/dev/null)" || { TRUST_PROBLEMS+="cannot make a temporary file"$'\n'; return 0; }
  while IFS= read -r l; do [ -z "$l" ] || ents+=("$l"); done <<<"$TRUST_ENTRIES"
  for u in "$TRUST_ME" 0 "$TRUST_RUID"; do
    case " $seen " in *" $u "*) continue ;; esac
    seen+="$u "
    probe="$({
      trust_find_trees "$TRUST_TREES" -perm -0020 ! -type l -user "$u" -print
      [ "${#ents[@]}" -eq 0 ] || find "${ents[@]}" -prune -perm -0020 ! -type l -user "$u" -print
    } 2>/dev/null | sed -n 1p)" || true
    [ -n "$probe" ] || continue
    trust_primary_gid "$u"
    g="$TRUST_PGID"
    [ -n "$g" ] || continue
    if trust_pair_private "$u" "$g"; then pairs+=("$u:$g"); fi
  done
  expr=('(' -name $'*\n*' -o '(' ! -type l '(' -perm -0002 -o '(' -perm -0020)
  if [ "${#pairs[@]}" -gt 0 ]; then
    expr+=('!' '(')
    for pair in "${pairs[@]}"; do
      [ "${expr[${#expr[@]}-1]}" = '(' ] || expr+=(-o)
      expr+=(-user "${pair%%:*}" -group "${pair#*:}")
    done
    expr+=(')')
  fi
  expr+=(')' ')' ')' -o '(' '!' -user 0 '!' -user "$TRUST_ME" '!' -user "$TRUST_RUID" ')' ')' -print)
  out="$(trust_find_trees "$TRUST_TREES" "${expr[@]}" 2>"$err")" || rc=$?
  if [ "${#ents[@]}" -gt 0 ]; then
    out+=$'\n'"$(find "${ents[@]}" -prune "${expr[@]}" 2>>"$err")" || rc=$?
  fi
  if [ "$rc" -ne 0 ] || [ -s "$err" ]; then
    TRUST_PROBLEMS+="$(sed -n 1p "$err"): this check cannot read everything it must judge"$'\n'
  fi
  rm -f "$err"
  TRUST_HITS+="$out"$'\n'
}

# Adds to TRUST_HITS every path (entries, trees) with an ACL; a host that cannot read
# ACLs refuses (unless the file system has none).
trust_find_acls() {
  local list="" l err out
  local -a ents=()
  trust_acl_pick
  if [ "$TRUST_ACL_TOOL" = none ]; then
    if trust_fs_all_no_acl; then return 0; fi
    TRUST_PROBLEMS+="the ACLs of the paths this run reads cannot be read on this host (it has no python3, getfacl or GNU ls): install python3 or the acl package (getfacl), so an ACL that lets another user write can be seen; this check refuses what it cannot read"$'\n'
    return 0
  fi
  err="$(mktemp 2>/dev/null)" || { TRUST_PROBLEMS+="cannot make a temporary file to read ACLs"$'\n'; return 0; }
  list="$(trust_find_trees "$TRUST_TREES" ! -type l -print 2>"$err")"
  while IFS= read -r l; do [ -z "$l" ] || ents+=("$l"); done <<<"$TRUST_ENTRIES"
  if [ "${#ents[@]}" -gt 0 ]; then list+=$'\n'"$(find "${ents[@]}" -prune ! -type l -print 2>>"$err")"; fi
  if [ -s "$err" ]; then TRUST_PROBLEMS+="$(sed -n 1p "$err"): this check cannot read everything it must judge"$'\n'; fi
  rm -f "$err"
  list="$(printf '%s\n' "$list" | sed '/^$/d')"
  [ -n "$list" ] || return 0
  out="$(printf '%s\n' "$list" | trust_acl_scan)" || out=""
  case "$out" in
    *"#done") out="${out%#done}" ;;
    *) TRUST_PROBLEMS+="the ACL reader ($TRUST_ACL_TOOL) did not finish: this check refuses what it cannot read"$'\n'; return 0 ;;
  esac
  TRUST_HITS+="$out"$'\n'
  TRUST_ACL_HITS+="$out"$'\n'
}

# Sets TRUST_REASON to why <path> (a path the finds named) is not trustworthy.
trust_reason() { # <path>
  local p="${1%$'\t?'}"
  if [ "$p" != "$1" ]; then TRUST_REASON="$p has ACLs that this host could not read"; return 0; fi
  if ! trust_stat "$p"; then TRUST_REASON="$p $TRUST_UNREADABLE"; return 0; fi
  if ! trust_uid_ok "$TRUST_S_UID"; then
    TRUST_REASON="$p is owned by uid $TRUST_S_UID, not by you ($TRUST_ME), root or the owner of $REPO_DIR (uid $TRUST_RUID)"
  elif [ ! -L "$p" ] && (( (8#$TRUST_S_MODE & 8#002) != 0 )); then
    TRUST_REASON="$p can be written by any user (mode $TRUST_S_MODE)"
  else
    case "$TRUST_ACL_HITS" in
      *$'\n'"$p"$'\n'*) TRUST_REASON="$p has an ACL (ls -l shows a +; getfacl shows the entries): an account it names may be able to write it"; return 0 ;;
    esac
    if [ ! -L "$p" ] && (( (8#$TRUST_S_MODE & 8#020) != 0 )) && ! trust_pair_private "$TRUST_S_UID" "$TRUST_S_GID"; then
      TRUST_REASON="$p can be written by its group (gid $TRUST_S_GID, mode $TRUST_S_MODE), which is not private to its owner (uid $TRUST_S_UID): ${TRUST_PAIR_WHY:-another account is in it, or this host cannot say}"
    else
      TRUST_REASON="$p has a line break in its name, which this check cannot judge"
    fi
  fi
}
# 0 while <pid> runs. A zombie answers kill -0, and a caller that reads the run's output to its end
# before it reaps the run would wait for a watchdog that waits for the reap.
trust_running() { # <pid>
  local stat=""
  kill -0 "$1" 2>/dev/null || return 1
  if { read -r stat <"/proc/$1/stat"; } 2>/dev/null; then
    stat="${stat##*) }"
  else
    stat="$(ps -o stat= -p "$1" 2>/dev/null)" || stat=""
  fi
  case "$stat" in Z*) return 1 ;; esac
}

trust_children() { # <pid>
  local f stat child state ppid rest
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -P "$1" 2>/dev/null
  else
    for f in /proc/[0-9]*/stat; do
      stat="$(<"$f")" 2>/dev/null || continue
      stat="${stat##*) }"
      read -r state ppid rest <<<"$stat"
      child="${f#/proc/}"
      [ "$ppid" = "$1" ] && printf '%s\n' "${child%/stat}"
    done
  fi
}

# Ends the run when its judgement overruns <seconds>: started in the background by trust_judge.
# It polls, so it ends within a second when the run is gone (a TERM or Ctrl-C). The run itself is
# never stopped (sudo suspends itself when its child stops). Its descendants are frozen top down,
# so none starts another, then the run gets TERM and the frozen ones are killed. A run that ignores
# TERM lives on: what it starts is ended again every few seconds until it refuses (its marker is gone).
# The children the run had before the judgement (<caller's pids>) are left alone: after a wrapper
# `exec`s run.sh, what the wrapper started is a child of run.sh.
trust_watchdog() { # <pid of the run> <seconds> [marker, removed when the time is up] [caller's pids]
  local me="$1" left="$2" total="$2" marker="${3:-}" dogpid="${BASHPID:-}" c i
  local callers=" ${4:-} "
  local -a frozen
  # bash 3.2 has no BASHPID: the parent of an exec'd shell is this one.
  [ -n "$dogpid" ] || dogpid="$(exec sh -c 'echo "$PPID"')"
  trust_freeze() {
    local k
    [ "$1" != "$dogpid" ] || return 0
    kill -STOP "$1" 2>/dev/null || return 0
    frozen+=("$1")
    for k in $(trust_children "$1"); do trust_freeze "$k"; done
  }
  # PIPE: the reader of the refusal may be gone, and the time limit must still hold.
  trap '' HUP PIPE
  while [ "$left" -gt 0 ]; do
    trust_running "$me" || { [ -z "$marker" ] || rm -f -- "$marker"; exit 0; }
    sleep 1
    left=$((left - 1))
  done
  [ -z "$marker" ] || rm -f -- "$marker"
  trust_running "$me" || exit 0
  echo "[run] ERROR: the trust check did not finish within $total seconds (a file system or name service that does not answer?): this run is refused" >&2 || true
  while trust_running "$me"; do
    frozen=()
    for c in $(trust_children "$me"); do
      case "$callers" in *" $c "*) ;; *) trust_freeze "$c" ;; esac
    done
    kill -TERM "$me" 2>/dev/null || true
    for c in ${frozen[@]+"${frozen[@]}"}; do kill -KILL "$c" 2>/dev/null || true; done
    # The run's own exit cleanup gets time before anything it started is ended.
    for i in 1 2 3 4 5; do
      sleep 1
      trust_running "$me" || break
    done
  done
}

# Judges TRUST_ENTRIES and TRUST_TREES: links followed, the finds, the ACLs, the
# directories above. Fills TRUST_PROBLEMS (one line per refused path, the first few
# in full) and returns 1 when any.
trust_judge() {
  local l n=0 shown=0 hits anc me="${BASHPID:-$$}" secs="${RUN_WALK_SECS:-120}" dog marker callers
  if ! [[ "$secs" =~ ^[0-9]+$ ]] || [ "$secs" -lt 1 ]; then secs=120; fi
  secs=$((10#$secs))
  # The watchdog removes this file when the time is up: a run that ignores its TERM still refuses.
  marker="$(mktemp)" || { TRUST_PROBLEMS="cannot make a temporary file"$'\n'; return 1; }
  callers="$(trust_children "$me" | tr '\n' ' ')" || true
  trust_watchdog "$me" "$secs" "$marker" "$callers" &
  dog=$!
  TRUST_PROBLEMS=""
  trust_follow_links
  TRUST_HITS="" TRUST_ACL_HITS=$'\n'
  trust_find_offenders
  trust_find_acls
  hits="$(printf '%s\n' "$TRUST_HITS" | sed '/^$/d' | sort -u)"
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    n=$((n + 1))
    if [ "$shown" -lt 8 ]; then trust_reason "$l"; TRUST_PROBLEMS+="$TRUST_REASON"$'\n'; shown=$((shown + 1)); fi
  done <<<"$hits"
  [ "$n" -le "$shown" ] || TRUST_PROBLEMS+="... and $((n - shown)) more paths"$'\n'
  if [ -z "$TRUST_PROBLEMS" ]; then
    anc="$TRUST_ENTRIES$TRUST_TREES$TRUST_ANC_ONLY"
    while IFS= read -r l; do
      [ -n "$l" ] || continue
      if ! trust_ancestors "$l"; then TRUST_PROBLEMS+="$TRUST_WHY"$'\n'; break; fi
    done <<<"$anc"
  fi
  kill -KILL "$dog" 2>/dev/null || true
  wait "$dog" 2>/dev/null || true
  if ! rm -- "$marker" 2>/dev/null; then
    TRUST_PROBLEMS+="the trust check did not finish within $secs seconds: this run is refused"$'\n'
  fi
  [ -z "$TRUST_PROBLEMS" ]
}

# The refusal: what was found, why it matters, how to fix it.
trust_refuse() {
  local who="you"
  [ "$TRUST_ME" != 0 ] || who="root"
  echo "[run] ERROR: this checkout is not safe to run as $who:" >&2
  printf '%s' "$TRUST_PROBLEMS" | trust_printable | sed 's/^/[run]   /' >&2
  [ -z "$TRUST_HUNG" ] || echo "[run] A name-service lookup failed ($TRUST_HUNG): this check cannot tell whether a group is shared, so it refuses every path a group can write." >&2
  echo "[run] This run sources the scripts in deploy/, reads the keys, .env, the compose files and the env files, builds the images from their build folders (the sibling liz-whiteboard included) and mounts files from the host. Another user who can change any of them (the write bit for others or for a shared group, an ACL, or a file they own) could plant a key, an .env, a docker-compose.override.yml or code that runs here, and a privileged container is host root. Fix the paths named above: chmod -R go-w <path>; setfacl -R -b <path> (removes ACLs); chown -R <you> <path>; a group of its own, with no other member, may keep g+w. Then run deploy/run.sh again. If a name service did not answer, the check refuses because it cannot tell whether a group is shared: chmod -R g-w the checkout removes the question. Keep the checkout on the Linux file system: a Windows drive mounted in WSL shows every file as writable by all." >&2
  return 1
}

# The refusal of the content gate: what the allow-list does not name, and how to go on.
trust_refuse_gate() { # <one reason per line> <1: a reason deploy/trust-config.py could be extended for>
  echo "[run] ERROR: the compose config holds settings the allow-list does not name, so it is not run:" >&2
  printf '%s' "$1" | sed 's/^/[run]   /' >&2
  echo "[run] This run builds and starts what the resolved config says with this user's rights, and the config may include text another account can write (an include, an extends or COMPOSE_FILE target), so only the shipped stack is accepted: its services, their settings and their values (README, \"The content gate\"). Remove the setting from the compose file, override or include that adds it." >&2
  [ "$2" != 1 ] || echo "[run] To run a setting or value on purpose, add exactly that key and value to deploy/trust-config.py (a line that says \"differs from the shipped source\" or names a secret cannot be allowed there)." >&2
}

# Pass 1, before the first `source`: the repository root, deploy/, its scripts, the compose file names, .env and the two key files.
trust_phase1() {
  local f
  trust_stat "$REPO_DIR" || { TRUST_PROBLEMS="$REPO_DIR $TRUST_UNREADABLE"; trust_refuse; return 1; }
  TRUST_RUID="$TRUST_S_UID"
  TRUST_ENTRIES=$'\n' TRUST_TREES=$'\n' TRUST_PRUNE=$'\n' TRUST_ANC_ONLY=$'\n'
  if [ -L "$REPO_DIR/deploy" ] || [ ! -d "$REPO_DIR/deploy" ]; then
    TRUST_PROBLEMS="$REPO_DIR/deploy is a link or not a directory"
    trust_refuse
    return 1
  fi
  trust_add_entry "$REPO_DIR"
  trust_add_entry "$REPO_DIR/deploy"
  for f in "$REPO_DIR"/deploy/*.sh "$REPO_DIR"/deploy/trust-config.py; do trust_add_entry "$f"; done
  trust_add_input_names
  trust_judge || { trust_refuse; return 1; }
}

# Pass 2 judges the saved resolved config as JSON, or the checkout and compose
# file names when a stop cannot read the config.
trust_phase2() { # <resolved compose JSON>
  local kind a b pre gate="" fail="" answered=0 ok=1 extend=0
  TRUST_ENTRIES=$'\n' TRUST_TREES=$'\n' TRUST_PRUNE=$'\n' TRUST_ANC_ONLY=$'\n'
  TRUST_PROBLEMS=""
  trust_add_entry "$REPO_DIR"
  trust_add_tree "$REPO_DIR/deploy"
  trust_add_prune "$REPO_DIR/deploy/.run"
  trust_add_data "$REPO_DIR/deploy/attachments"
  trust_add_input_names
  if [ -n "${ATTACHMENTS_HOST_DIR:-}" ]; then trust_data_dir "$ATTACHMENTS_HOST_DIR"; fi
  if [ -n "$1" ]; then
    while IFS=$'\t' read -r kind a b; do
      case "$kind" in
        ok) answered=1 ;;
        fail) fail+="$a"$'\n' ;;
        refuse) gate+="$a"$'\n'; extend=1 ;;
        differs) gate+="$a"$'\n' ;;
        context) trust_add_context "$a" "$b" ;;
        bind) trust_add_entry "$a" ;;
        device) trust_data_dir "$a" ;;
      esac
    done < <(trust_config_lines "$1")
    if [ "$answered" -ne 1 ] && [ -z "$fail" ]; then fail+="cannot read the resolved compose config with deploy/trust-config.py (no final answer)"$'\n'; fi
  fi
  pre="$TRUST_PROBLEMS"
  trust_judge && [ -z "$pre" ] || { TRUST_PROBLEMS="$pre$TRUST_PROBLEMS"; ok=0; }
  if [ -n "$fail" ]; then
    echo "[run] ERROR: the compose config could not be judged, so it is not run:" >&2
    printf '%s' "$fail" | trust_printable | sed 's/^/[run]   /' >&2
  fi
  [ -z "$gate" ] || trust_refuse_gate "$gate" "$extend"
  [ "$ok" -eq 1 ] || trust_refuse
  [ "$ok" -eq 1 ] && [ -z "$gate" ] && [ -z "$fail" ]
}
trust_attachments_judge() {
  local pre
  TRUST_ENTRIES=$'\n' TRUST_TREES=$'\n' TRUST_PRUNE=$'\n' TRUST_ANC_ONLY=$'\n' TRUST_PROBLEMS=""
  trust_data_dir "$ATTACHMENTS_HOST_DIR"
  pre="$TRUST_PROBLEMS"
  trust_judge && [ -z "$pre" ] || { TRUST_PROBLEMS="$pre$TRUST_PROBLEMS"; trust_refuse; return 1; }
}
# ---- END TRUST ----
# Pass 1 of the trust check, before the first `source`: the scripts below run with
# this user's rights, so they are judged first (--stop included).
trust_phase1 || exit 1
# shellcheck source=deploy/run-state.sh
. deploy/run-state.sh
# shellcheck source=deploy/stack-config.sh
. deploy/stack-config.sh
# shellcheck source=deploy/edge-probe.sh
. deploy/edge-probe.sh

# The value compose's builder switch reads (strconv.ParseBool: 0, f, false in any case, quoted or not): the shell's, else .env's last.
buildkit_value="${DOCKER_BUILDKIT:-}"
if [[ -z "$buildkit_value" ]]; then
  buildkit_value="$(sed -n 's/^[[:space:]]*\(export[[:space:]][[:space:]]*\)\{0,1\}DOCKER_BUILDKIT=//p' .env 2>/dev/null | tail -n 1 || true)"
fi
buildkit_value="$(printf '%s' "$buildkit_value" | tr -d "\"' \t\r" | tr 'A-Z' 'a-z')"
if [[ "${1:-}" != "--stop" ]] && case "$buildkit_value" in 0 | f | false) true ;; *) false ;; esac; then
  echo "[run] ERROR: DOCKER_BUILDKIT=0 selects the classic builder, which does not honour Dockerfile.dockerignore: unset it" >&2
  exit 1
fi

export ATTACHMENTS_HOST_DIR="${ATTACHMENTS_HOST_DIR:-$PWD/deploy/attachments}"
# Compose replaces the proxy when a setting changes, not when the text of the mounted Caddyfile does:
# its checksum is a setting, so an update brings a changed Caddyfile into use.
CADDYFILE_SUM="$(openssl dgst -sha256 <deploy/Caddyfile 2>/dev/null | sed 's/^.*[ =]//')" || CADDYFILE_SUM=""
[[ "$CADDYFILE_SUM" =~ ^[0-9a-f]{64}$ ]] || CADDYFILE_SUM=""
export CADDYFILE_SUM
# `localhost` is two addresses, and browsers try ::1 first: Caddy takes both, so that no other account
# on this host can listen on the second one. Only where the host has it, and only by default: a
# CADDY_HOST_IP or CADDY_HOST_IP2 of yours stands.
host_has_ipv6_loopback() {
  if [[ -r /proc/net/if_inet6 ]]; then
    grep -q '^00000000000000000000000000000001 ' /proc/net/if_inet6
  else
    [[ "$(uname -s)" == Darwin ]] && ifconfig lo0 2>/dev/null | grep -q 'inet6 ::1 '
  fi
}
if [[ -z "${CADDY_HOST_IP:-}${CADDY_HOST_IP2:-}" ]] &&
  ! grep -qE '^[[:space:]]*(export[[:space:]]+)?CADDY_HOST_IP2?[[:space:]]*=' .env 2>/dev/null && host_has_ipv6_loopback; then
  export CADDY_HOST_IP2=::1
fi
# A stop resolves the config without provisioning secrets, using a stand-in
# MCP_CLIENT_SECRET when the shell and .env have none.
resolve_stack_config() {
  if [[ -z "${MCP_CLIENT_SECRET:-}" ]] && ! trust_secret_in_env; then
    ( export MCP_CLIENT_SECRET=not-made-yet; stack_compose_config )
  else
    stack_compose_config
  fi
}
if [[ "${1:-}" == "--stop" && "$#" -eq 1 ]]; then
  if ! STACK_CONFIG="$(resolve_stack_config 2>/dev/null)" || ! TRUST_JSON="$(trust_config_json "$STACK_CONFIG")"; then
    TRUST_JSON=""
    echo "[run] WARNING: the compose config cannot be read: judged the checkout and the compose files by name, not what compose would build" >&2
  fi
  # Stopping never needs a configuration that passes: without one, docker's labels say what to stop.
  STOP_CONFIG_REFUSED=0
  if ! trust_phase2 "$TRUST_JSON"; then
    STOP_CONFIG_REFUSED=1
    echo "[run] the configuration above is refused, so the stop does not use it" >&2
  fi
fi

# The supervisor's log, status and lock (README, "The supervisor").
STATE_ARG="${RUN_STATE_DIR:-$REPO_DIR/deploy/.run}"
if [[ "${1:-}" == "--stop" && "$#" -eq 1 ]]; then
  set +e
  if [[ ! -e "$STATE_ARG" && ! -L "$STATE_ARG" ]]; then
    echo "[run] no supervisor is running (no state in $STATE_ARG)"
    stop_containers "$(stack_project)"
    exit $?
  fi
  if ! prepare_state_dir "$STATE_ARG" "$REPO_DIR" 0; then
    STATE_DIR=""
    stop_containers "$(stack_project)"
    exit 1
  fi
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
  # the whole secret. Each file carries the pid and start time of the run that made
  # it: only those of runs that are gone are removed (a run with another
  # RUN_STATE_DIR holds another lock and may be writing here).
  secret_tmp_sweep "$REPO_DIR" "$REPO_DIR/deploy" "$STATE_DIR"
  lock_release "$TOKEN"
  [[ "$CONFIG_MINE" -eq 0 ]] || rm -f -- "$STATE_DIR/config.yml"
}
trap cleanup_run EXIT
# `run.sh -d`: Ctrl-C or a signal cancels the update and leaves what runs as it is. Until the
# supervisor runs, nothing has been changed, so that is all there is to do. TERM is trapped only
# after the config check, whose time limit ends this run with one.
RUN_DETACHED=0
! up_detached "$@" || RUN_DETACHED=1
cancelled_early() {
  echo "[run] update cancelled before anything was started: it changed no container, and $(what_runs "${PROJECT:-$(stack_project)}")" >&2
  exit 130
}
[[ "$RUN_DETACHED" -eq 0 ]] || trap cancelled_early INT HUP
stop_pending_check || exit 1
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
# reported unhealthy only after minutes.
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
if ! trust_secret_in_env; then
  if ! CLIENT_SECRET="$(openssl rand -hex 24)" || [[ -z "$CLIENT_SECRET" ]]; then
    echo "[run] ERROR: could not generate MCP_CLIENT_SECRET (needs openssl; its message is above)" >&2
    exit 1
  fi
  secret_file_write .env "MCP_CLIENT_SECRET=$CLIENT_SECRET
OAUTH_SIGNING_KEY_KID=as-key" append || exit 1
  unset CLIENT_SECRET
  echo "[run] wrote MCP_CLIENT_SECRET + OAUTH_SIGNING_KEY_KID to .env"
fi
# Optional TTL override (set in .env; the access token TTL is fixed in docker-compose.yml):
#   OAUTH_REFRESH_TOKEN_TTL=604800   # refresh token TTL in seconds (default 604800 = 7 days)

trust_attachments_dir || exit 1
trust_attachments_judge || exit 1
# Attachments live in a host directory that must be a noexec mount on the host:
# Docker does not apply mount options to a bind volume, it only inherits the
# flags of the host mount (see the appattachments volume in docker-compose.yml
# and the README, "Attachments volume"). The path must be absolute.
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

STACK_CONFIG="$(stack_compose_config)" || exit 1
# Save the resolved config with the real secret for the trust gate and supervisor.
# Until the supervisor holds it, this run owns the file and removes it on exit.
CONFIG_MINE=1
if ! secret_file_write "$STATE_DIR/config.yml" "$STACK_CONFIG" replace; then
  echo "[run] ERROR: cannot write $STATE_DIR/config.yml" >&2
  exit 1
fi
TRUST_JSON="$(trust_config_json "$(cat -- "$STATE_DIR/config.yml")")" || { echo "[run] ERROR: docker compose cannot read the saved config as JSON (its message is above): nothing is started" >&2; exit 1; }
if [ -z "$TRUST_JSON" ]; then
  echo "[run] ERROR: compose returned an empty resolved JSON config" >&2
  exit 1
fi
trust_phase2 "$TRUST_JSON" || exit 1
[[ "$RUN_DETACHED" -eq 0 ]] || trap cancelled_early INT TERM HUP

# The stack network is pinned to STACK_SUBNET/STACK_GATEWAY. A stack started
# before that was pinned sits on an auto-assigned subnet; `up` then recreates
# the network, and a container Compose does not recreate rejoins it without its
# service alias (Caddy answers 502 "no such host"). When the existing network
# differs from the pinned one, recreate every container (one downtime, once).
# Read the values the way compose resolved them (STACK_CONFIG above; see parse_stack_config).
require_key_staging "$STACK_CONFIG" || exit 1
parse_stack_config "$STACK_CONFIG"
# Both servers refuse a shorter one at start: said here, while the running version is still up.
SECRET_LENGTH="$(config_env_value app MCP_CLIENT_SECRET "$STACK_CONFIG" | tr -d '\n' | wc -c | tr -d ' ')"
if [[ "$SECRET_LENGTH" -gt 0 && "$SECRET_LENGTH" -lt 32 ]]; then
  echo "[run] ERROR: MCP_CLIENT_SECRET is shorter than 32 characters, and the app and the MCP server refuse to start with it. Put a new one in .env (MCP_CLIENT_SECRET=<the output of: openssl rand -hex 32>), then run deploy/run.sh again. Nothing was changed" >&2
  exit 1
fi
unset SECRET_LENGTH
PROXY_PROBLEM="$(proxy_address_problem "$WANT_SUBNET" "$WANT_GATEWAY" "$WANT_APP_TRUSTED" "$WANT_PROXY_IP")"
case "$PROXY_PROBLEM" in
  "ERROR "*) echo "[run] ERROR: ${PROXY_PROBLEM#ERROR }" >&2; exit 1 ;;
  "WARNING "*) echo "[run] WARNING: ${PROXY_PROBLEM#WARNING }" >&2 ;;
esac
# Caddy published beyond loopback lets a LAN client choose its own rate-limit
# key (X-Forwarded-For): refuse unless ALLOW_LAN_PROXY=1.
lan_publish_gate || exit 1
port_taken_gate "${PROJECT:-$(stack_project)}" || exit 1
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
PORT_PROBLEM="$(loopback_port_problem "$PUBLIC_URL" "$PROBE_SKIP")"
[[ -z "$PORT_PROBLEM" ]] || echo "[run] WARNING: $PORT_PROBLEM" >&2
if [[ -n "$PROBE_SKIP" ]]; then
  echo "[run] edge probe skipped: $PROBE_SKIP. Set PUBLIC_ORIGIN in .env to the edge's public origin (https://host[:port], no path) to have this script check the trust after start."
fi

if ! new_log; then
  echo "[run] ERROR: cannot create $STATE_DIR/supervisor.log" >&2
  exit 1
fi
# A signal may land at any point below: it records the stop request (and ends a nap), which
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
  local kind=""
  if [[ "$RUN_DETACHED" -eq 1 ]]; then
    kind=cancel
    [[ "${OUT_DEAD:-0}" -eq 1 ]] || echo "[run] cancelling the update (bash deploy/run.sh --stop stops everything)" 2>/dev/null || true
  fi
  signal_supervisor "$TOKEN" $kind ||
    echo "[run] WARNING: the supervisor's identity could not be verified, so the stop request was not sent: use bash deploy/run.sh --stop" >&2
  return 0
}
# It also ends a nap under way (nap): a signal that lands during its read can lose the read's timeout.
on_signal() { [[ "$STOP_WANTED" -eq 1 ]] || { STOP_WANTED=1; [[ "${NAP_FD_OK:-}" != 1 ]] || printf '\n' 2>/dev/null >&8; }; }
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
# The status file is the result: a signal can spoil what the function returned.
status_read
if [[ "$STATUS_TOKEN" == "$TOKEN" ]]; then
  if [[ "$STATUS_WORD" == done ]]; then
    rc="$STATUS_RC"
    [[ "$rc" =~ ^[0-9]+$ ]] || rc=1
  elif [[ "$rc" -eq 0 ]]; then
    rc=255
  fi
fi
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
# A run that was told to stop never ends 0: the supervisor may have finished before the request
# reached it, so the containers are looked at here.
if [[ "$rc" -eq 0 && "$STOP_WANTED" -eq 1 ]]; then
  rc=130
  if [[ "$RUN_DETACHED" -eq 1 ]]; then
    echo "[run] the update had already finished before it could be cancelled: the new version is up. To stop it: bash deploy/run.sh --stop"
  else
    stop_report || rc=1
  fi
fi
exit "$rc"
