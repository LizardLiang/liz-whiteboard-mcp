#!/bin/sh
# What the docker stubs of deploy/test-run-helpers.sh print for `docker compose config --format json`:
# the shipped stack (resolved-config.json) for the checkout the script runs in (its working directory),
# the app's build context STUB_APP_CTX, the attachments directory ATTACHMENTS_HOST_DIR and the project
# COMPOSE_PROJECT_NAME (the shipped name when it is unset, as compose does).
# STUB_MUTATE is python run on the config c (s = c["services"]) to add what a planted include could.
# The probe resolves the shipped stack.
ctx="$(printf '%s' "${STUB_APP_CTX:-/nonexistent}" | tr -d '"\047\r')"
cfg="$(sed -e "s|liz-whiteboard-stack|${COMPOSE_PROJECT_NAME:-liz-whiteboard-stack}|g" -e "s|@REPO@|$(pwd -P)|g" -e "s|@SIB@|$ctx|g" -e "s|@ATT@|${ATTACHMENTS_HOST_DIR:-/nonexistent}|g" -e 's|@SECRET@|stubsecret|g' "${STUB_FIXTURE:?}")"
cfg="$(printf '%s' "$cfg" | sed "s/\"REQUIRE_NOEXEC_ATTACHMENTS\": \"1\"/\"REQUIRE_NOEXEC_ATTACHMENTS\": \"${REQUIRE_NOEXEC_ATTACHMENTS:-1}\"/")"
if [ "${1:-}" != probe ] && [ -n "${STUB_MUTATE:-}" ]; then
  cfg="$(printf '%s' "$cfg" | python3 -I -c 'import json, sys
c = json.load(sys.stdin)
s = c["services"]
exec(sys.argv[1])
print(json.dumps(c))' "$STUB_MUTATE")"
fi
printf '%s\n' "$cfg"
