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
# Read the values the way compose resolves them (shell environment and .env).
COMPOSE_CONFIG="$(docker compose config 2>/dev/null || true)"
WANT_SUBNET="$(awk '/- subnet:/ {print $3; exit}' <<<"$COMPOSE_CONFIG")"
WANT_GATEWAY="$(awk '/^ +gateway:/ {print $2; exit}' <<<"$COMPOSE_CONFIG")"
WANT_EDGE="$(awk '/EDGE_TRUSTED_PROXY:/ {print $2; exit}' <<<"$COMPOSE_CONFIG")"
WANT_SUBNET="${WANT_SUBNET:-${STACK_SUBNET:-10.89.0.0/24}}"
WANT_GATEWAY="${WANT_GATEWAY:-${STACK_GATEWAY:-10.89.0.1}}"
WANT_EDGE="${WANT_EDGE:-$WANT_GATEWAY/32}"
RECREATE=()
NET_ID="$(docker network ls -q \
  --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME:-liz-whiteboard-stack}" \
  --filter "label=com.docker.compose.network=default" 2>/dev/null | head -n 1)"
if [[ -n "$NET_ID" ]]; then
  HAVE="$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}} {{.Gateway}}{{end}}' "$NET_ID" 2>/dev/null || true)"
  if [[ "$HAVE" != "$WANT_SUBNET $WANT_GATEWAY" ]]; then
    echo "[run] the stack network is ${HAVE:-unknown}, not $WANT_SUBNET $WANT_GATEWAY: recreating the containers so they rejoin the new network"
    RECREATE=(--force-recreate)
  fi
fi

echo "[run] stack → http://localhost:8080   (app at /, MCP at /mcp)"
echo "[run] Caddy trusts $WANT_EDGE as the edge; if the edge reaches it from another address, set EDGE_TRUSTED_PROXY (the app logs a warning when clients are keyed by $WANT_GATEWAY)"
exec docker compose up --build ${RECREATE[@]+"${RECREATE[@]}"} "$@"
