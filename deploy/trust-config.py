#!/usr/bin/env python3
# The content gate of deploy/run.sh: an ALLOW-LIST over the resolved compose config.
#
#   docker compose config --format json  |  python3 -I deploy/trust-config.py REPO SIBLING ATT ALLOW_NET PROJECT
#
# Why an allow-list: the resolved config can hold text another account can write (an
# `include:`, `extends:` or COMPOSE_FILE target in a place it controls). A list of
# dangerous settings is never complete, so this file names what the stack IS: the
# four shipped services (app, mcp, renderer, proxy), the settings each may carry,
# and the value each setting may take. Every other key or value refuses, however
# harmless it looks, and so does any setting a future compose release adds.
#
# To extend it (an extra service, a mount, a label): add the key and its exact
# value to the table named below, and nothing wider. The proxy's ports are not extended here: the
# whole list must equal the shipped file's (CADDY_PORT, CADDY_HOST_IP and CADDY_HOST_IP2 change it).
# A changed docker-compose.yml needs
# the same edit; deploy/test-run-helpers.sh resolves the shipped file and runs it
# through this gate when Docker is available.
#   SERVICES            the service names, and per service the setting names it may have
#   service_*(), check_service()  the value each setting may take
#   ENV, BUILDS, EXPOSE, NAMED, KEY_BINDS, DEPENDS  service and mount values
#   top_volumes() / top_networks()  the named volumes and networks
# A setting name listed in SERVICES is also mandatory (network_mode excepted; ports and
# networks when network_mode is host).
#
# Parameters that legitimately vary come in as arguments or the environment:
#   REPO, SIBLING   the checkout and the sibling liz-whiteboard (the build contexts)
#   ATT             ATTACHMENTS_HOST_DIR, the one directory the attachments volume binds
#   ALLOW_NET       1 when the owner set ALLOW_LAN_PROXY=1 (host-wide ports, network_mode: host)
#   PROJECT         the project name compose resolved (COMPOSE_PROJECT_NAME or liz-whiteboard-stack)
#   TRUST_SOURCE    shipped compose JSON resolved with the shell and .env.
#
# Output: one tab-separated fact per line for the walk that follows (context, bind, device),
# `refuse<TAB>reason` for disallowed settings, `differs<TAB>reason` for values that are not the
# shipped source's (this file cannot allow those), `fail<TAB>reason` for tool failures,
# and a final `ok` when the gate completes.
import ipaddress
import json
import os
import re
import sys

REPO = sys.argv[1]
SIB = sys.argv[2]
ATT = sys.argv[3]
ALLOW_NET = sys.argv[4] == "1"
PROJECT = sys.argv[5]
SECRETS = {}
SOURCE = {}
MIN_REDACT_SECRET = 4
MIN_EMBEDDED_SECRET = 8
MAX_DISPLAY = 80
MAX_PORTS = 8
PORT_LIMIT = 65536
GIB = 1024 ** 3
FACTS = []
BAD = []
DIFFERS = []


def bad(why, into=BAD):
    # A refusal is printed to the terminal and the log: it carries no secret of 4 characters or more.
    into.append(re.sub(r"[\x00-\x1f\x7f-\x9f]", lambda m: "\\x{:02x}".format(ord(m[0])), redact(why)))


def redact(text):
    for secret in SECRETS.values():
        if isinstance(secret, str) and len(secret) >= MIN_REDACT_SECRET:
            text = text.replace(secret, "<secret>").replace(json.dumps(secret)[1:-1], "<secret>")
    return text


def short(value):
    # Redacted before it is cut, so a cut cannot leave the front of a secret.
    text = redact(json.dumps(value, sort_keys=True) if not isinstance(value, str) else value)
    return text if len(text) <= MAX_DISPLAY else text[:MAX_DISPLAY - 3] + "..."


def norm(value):
    # Compose hides nested x- keys in JSON and does not act on them.
    # One form for what compose prints differently by release: numbers as text.
    if isinstance(value, bool) or value is None or isinstance(value, str):
        return value
    if isinstance(value, (int, float)):
        return str(value)
    if isinstance(value, list):
        return [norm(v) for v in value]
    if isinstance(value, dict):
        return {str(k): norm(v) for k, v in value.items()}
    return repr(value)


def mapping(where, value):
    if value is None:
        return {}
    if not isinstance(value, dict):
        bad(where + " is not a mapping")
        return {}
    return value


def sequence(where, value):
    if value is None:
        return []
    if not isinstance(value, list):
        bad(where + " is not a list")
        return []
    return value


def only_keys(where, value, allowed, nulls_ok=False):
    # A null setting is a setting too (`networks: {other: null}` joins a network), except at a service,
    # where compose prints a null for every setting that is unset (command, entrypoint, ...).
    for key, item in value.items():
        if key not in allowed and not (nulls_ok and item is None):
            bad("{} has the setting {}, which the allow-list does not name (deploy/trust-config.py)".format(where, key))


def same(where, value, expected):
    if norm(value) != norm(expected):
        bad("{} is {}, the stack ships {}".format(where, short(value), short(expected)))


def path_ok(where, path):
    if not isinstance(path, str) or not os.path.isabs(path) or any(c in path for c in "\t\n\0"):
        bad("{} is not an absolute path ({})".format(where, short(path)))
        return False
    return True


DURATION = re.compile(r"^([0-9]+)(ns|us|µs|ms|s|m|h)?$")
UNITS = {"ns": 1, "us": 1000, "µs": 1000, "ms": 10 ** 6, "s": 10 ** 9, "m": 60 * 10 ** 9, "h": 3600 * 10 ** 9, None: 1}


def duration(value):
    match = DURATION.fullmatch(str(value))
    return int(match.group(1)) * UNITS[match.group(2)] if match else None


# ---- the shipped values ----
KEY_BINDS = {
    "app": [("deploy/oauth-private.pem", "/run/oauth-private.pem"), ("deploy/oauth-refresh.key", "/run/oauth-refresh.key")],
    "proxy": [("deploy/Caddyfile", "/etc/caddy/Caddyfile")],
}
BUILDS = {"app": SIB, "mcp": REPO, "renderer": os.path.join(REPO, "deploy", "renderer")}
EXPOSE = {"app": ["3000"], "mcp": ["3011"], "renderer": ["9222"]}
NAMED = {"app": [("appdata", "/app/data"), ("appattachments", "/app/attachments")], "mcp": [("appdata", "/data")]}
DEPENDS = {
    "mcp": {"app": {"condition": "service_healthy", "required": True}, "renderer": {"condition": "service_started", "required": True}},
    "proxy": {"app": {"condition": "service_started", "required": True}, "mcp": {"condition": "service_started", "required": True}},
}
HEALTH = {
    "test": ["CMD", "bun", "-e", "fetch('http://localhost:3000/.well-known/jwks.json').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"],
    "interval": "5s", "timeout": "5s", "retries": 30,
}

# Kinds of environment value. A literal is pinned; the others are shapes that cannot carry a secret
# the shipped file does not put there (the secrets themselves are checked on the whole config).
URL = re.compile(r"^https?://[A-Za-z0-9._\-\[\]:]+(/[A-Za-z0-9._~/\-]*)?$")
KID = re.compile(r"^[A-Za-z0-9_.-]{0,128}$")
TOKEN = re.compile(r"^[A-Za-z0-9_.\-]{0,32}$")
SUM = re.compile(r"^([0-9a-f]{64})?$")
DIGITS = re.compile(r"^[0-9]{1,10}$")
ADDRS = re.compile(r"^[0-9A-Fa-f:./, ]*$")
TEXT = re.compile(r"^[^\x00-\x1f\x7f]{0,512}$")
SECRET = "secret"

ENV = {
    "app": {
        "ALLOW_INSECURE_HTTP_HOSTNAMES": TOKEN, "APP_BASE_URL": URL, "CLIENT_URL": "urls",
        "COLLAB_RESOURCE_URI": ("origin", ""), "ISSUE_ATTACHMENTS_DIR": "/app/attachments",
        "MCP_CLIENT_SECRET": SECRET, "MCP_RESOURCE_URI": ("origin", "/mcp"),
        "OAUTH_ACCESS_TOKEN_TTL": "600", "OAUTH_ISSUER": URL,
        "OAUTH_REFRESH_KEY_FILE": "/run/oauth-refresh.key", "OAUTH_REFRESH_TOKEN_TTL": DIGITS,
        "OAUTH_SIGNING_KEY_FILE": "/run/oauth-private.pem", "OAUTH_SIGNING_KEY_KID": KID,
        "REQUIRE_NOEXEC_ATTACHMENTS": TOKEN, "RESEND_API_KEY": SECRET, "RESEND_FROM": TEXT,
        "STACK_GATEWAY": ADDRS, "STACK_SUBNET": ADDRS, "TRUSTED_PROXY_ALLOW_RANGES": TOKEN,
        "TRUSTED_PROXY_IPS": ADDRS, "TURNSTILE_SECRET_KEY": SECRET, "TURNSTILE_SITE_KEY": TEXT,
    },
    "mcp": {
        "COLLAB_RESOURCE_URI": ("origin", ""), "COLLAB_TOKEN_URL": "http://app:3000/api/collab-token",
        "DATABASE_URL": "file:/data/app.db", "LIZ_CANVAS_ASSET_API_URL": "http://app:3000/api/canvas-assets",
        "LIZ_CANVAS_BOARD_API_URL": "http://app:3000/api/canvas-boards",
        "LIZ_ISSUE_BOARD_API_URL": "http://app:3000/api/issue-boards",
        "LIZ_MCP_LIFECYCLE_API_URL": "http://app:3000/api/mcp-lifecycle",
        "LIZ_MCP_TABLE_REFERENCE_API_URL": "http://app:3000/api/table-references",
        "LIZ_RENDER_APP_URL": "http://liz-app:3000", "LIZ_RENDER_CDP_URL": "http://renderer:9222",
        "LIZ_RENDER_TOKEN_URL": "http://app:3000/api/render-token", "LIZ_SOCKET_URL": "ws://app:3000",
        "MCP_CLIENT_SECRET": SECRET, "MCP_LISTEN_ADDR": "0.0.0.0:3011", "MCP_RESOURCE_URI": ("origin", "/mcp"),
        "OAUTH_ISSUER": URL, "OAUTH_JWKS_URL": "http://app:3000/.well-known/jwks.json",
    },
    "proxy": {"CADDYFILE_SUM": SUM, "CADDY_LOG_LEVEL": TOKEN, "EDGE_TRUSTED_PROXY": ADDRS, "STACK_SUBNET": ADDRS},
    "renderer": {},
}
SERVICES = {
    "app": {"build", "environment", "expose", "healthcheck", "networks", "restart", "tmpfs", "volumes"},
    "mcp": {"build", "depends_on", "environment", "expose", "networks", "restart", "volumes"},
    "proxy": {"depends_on", "environment", "image", "networks", "ports", "restart", "volumes"},
    "renderer": {"build", "expose", "networks", "restart", "shm_size"},
}
if ALLOW_NET:
    for _names in SERVICES.values():
        _names.add("network_mode")


def source_value(where, value, expected, secret=None, fix="set it in .env or the shell"):
    # A difference from the shipped source goes to DIFFERS: adding the value to this file cannot
    # make it pass, so run.sh does not offer that for these.
    if norm(value) == norm(expected):
        return True
    if secret:
        bad(where + " is not the value compose resolves for " + secret + " (a secret may be set only from its own variable)", DIFFERS)
    else:
        bad(where + " differs from the shipped source: " + fix, DIFFERS)
    return False


def service_environment(name, env, issuer):
    env = mapping("services.{}.environment".format(name), env)
    only_keys("services." + name + ".environment", env, ENV[name])
    for key in ENV[name]:
        if env.get(key) is None:
            bad("services.{}.environment.{} is missing: the stack sets it, and a variable left out falls back to a default".format(name, key))
    for key, value in env.items():
        where = "services.{}.environment.{}".format(name, key)
        kind = ENV[name].get(key)
        value = norm(value)
        if kind is None:
            continue
        expected = SOURCE["services"][name]["environment"][key]
        # A literal of ENV is fixed in docker-compose.yml: no variable reaches it.
        fixed = isinstance(kind, str) and kind not in ("urls", SECRET)
        fix = "no variable sets it: remove it from the override or COMPOSE_FILE file that changes it (to change the stack's own value, edit docker-compose.yml and deploy/trust-config.py)" if fixed else "set it in .env or the shell"
        if not source_value(where, value, expected, key if kind == SECRET else None, fix):
            continue
        if not isinstance(value, str):
            bad(where + " is not text")
        elif kind == SECRET:
            if value != SECRETS.get(key, ""):
                bad(where + " is not the value compose resolves for " + key + " (a secret may be set only from its own variable)")
        elif isinstance(kind, str) and kind != "urls":
            same(where, value, kind)
        elif isinstance(kind, tuple):
            same(where, value, (issuer or "") + kind[1])
        elif kind == "urls":
            parts = [part.strip() for part in value.split(",") if part.strip()]
            if not parts or not all(URL.fullmatch(part) for part in parts):
                bad("{} is not a comma list of http(s) addresses ({})".format(where, short(value)))
        elif not kind.fullmatch(value):
            bad("{} has a value of a shape the stack does not use ({})".format(where, short(value)))


def mount_entry(entry):
    entry = norm(entry)
    if isinstance(entry, dict):
        for key in ("volume", "bind"):
            if entry.get(key) == {} or (key == "bind" and entry.get(key) == {"create_host_path": True}):
                del entry[key]
    return entry


def service_volumes(name, volumes):
    allowed = []
    for source, target in NAMED.get(name, []):
        allowed.append({"type": "volume", "source": source, "target": target})
    for rel, target in KEY_BINDS.get(name, []):
        allowed.append({"type": "bind", "source": os.path.join(REPO, rel), "target": target, "read_only": True})
    for index, entry in enumerate(sequence("services.{}.volumes".format(name), volumes)):
        entry = mount_entry(entry)
        if entry not in allowed:
            bad("services.{}.volumes[{}] is {}: the stack mounts only {}".format(
                name, index, short(entry), "; ".join("{} -> {}".format(a.get("source"), a["target"]) for a in allowed) or "nothing"))
        elif entry["type"] == "bind":
            FACTS.append(("bind", entry["source"]))


def service_build(name, build):
    if name not in BUILDS:
        bad("services." + name + ".build is not allowed")
        return
    if isinstance(build, str):
        build = {"context": build}
    build = mapping("services." + name + ".build", build)
    only_keys("services." + name + ".build", build, {"context", "dockerfile"})
    context = build.get("context")
    if context not in (BUILDS[name], os.path.realpath(BUILDS[name])):
        bad("services.{}.build.context is {}, the stack builds {}".format(name, short(context), BUILDS[name]))
        return
    same("services." + name + ".build.dockerfile", build.get("dockerfile", "Dockerfile"), "Dockerfile")
    if path_ok("services." + name + ".build.context", context):
        FACTS.append(("context", context, "Dockerfile"))


def service_ports(ports):
    entries = sequence("services.proxy.ports", ports)
    if len(entries) > MAX_PORTS:
        bad("services.proxy.ports lists more than 8 ports")
    # The whole list: a moved or added port frees the published one for another local account, or
    # shows a number read from a file of yours.
    shipped = source_value("services.proxy.ports", entries, SOURCE["services"]["proxy"].get("ports"),
                           fix="set CADDY_PORT and CADDY_HOST_IP in .env or the shell (a port that an override or COMPOSE_FILE file adds or changes is refused)")
    # A bad number or address is .env's only when the list is the shipped one; else a file added it.
    # Either way no edit of this file would let it pass.
    def advice(setting):
        return setting if shipped else "remove the entry from the override or COMPOSE_FILE file that adds it"
    for index, entry in enumerate(entries):
        where = "services.proxy.ports[{}]".format(index)
        entry = norm(entry)
        if not isinstance(entry, dict):
            bad(where + " is not a mapping")
            continue
        only_keys(where, entry, {"mode", "host_ip", "target", "published", "protocol"})
        same(where + ".mode", entry.get("mode", "ingress"), "ingress")
        same(where + ".protocol", entry.get("protocol", "tcp"), "tcp")
        same(where + ".target", entry.get("target"), "8080")
        published = entry.get("published", "")
        if not (isinstance(published, str) and DIGITS.fullmatch(published) and 0 < int(published) < PORT_LIMIT):
            bad("{}.published is {}, not a port number: {}".format(where, short(published), advice("set CADDY_PORT in .env or the shell to one port from 1 to 65535")), DIFFERS)
        host = entry.get("host_ip")
        if isinstance(host, str) and "%" in host:
            bad(where + ".host_ip contains a zone id")
            continue
        try:
            address = ipaddress.ip_address(host.strip("[]")) if isinstance(host, str) else None
        except ValueError:
            bad("{}.host_ip is {}, not an address".format(where, short(host)))
            continue
        if not ALLOW_NET and not (address is not None and address.is_loopback):
            bad("{}.host_ip is {}: only a loopback address is allowed: {} (ALLOW_LAN_PROXY=1 lifts this for a throwaway stack)".format(where, short(host), advice("set CADDY_HOST_IP in .env or the shell to 127.0.0.1 or ::1")), DIFFERS)


def service_networks(name, networks):
    networks = norm(mapping("services." + name + ".networks", networks))
    only_keys("services." + name + ".networks", networks, {"default"})
    entry = networks.get("default") or {}
    if name == "app":
        same("services.app.networks.default", entry, {"aliases": ["liz-app"]})
    elif name == "proxy":
        only_keys("services.proxy.networks.default", entry, {"ipv4_address"})
        if not source_value("services.proxy.networks.default.ipv4_address", entry.get("ipv4_address"), SOURCE["services"]["proxy"]["networks"]["default"]["ipv4_address"]):
            return
        try:
            ipaddress.IPv4Address(entry.get("ipv4_address", ""))
        except ValueError:
            bad("services.proxy.networks.default.ipv4_address is {}, not an IPv4 address".format(short(entry.get("ipv4_address"))))
    else:
        same("services." + name + ".networks.default", entry, {})


def check_healthcheck(health):
    health = norm(mapping("services.app.healthcheck", health))
    only_keys("services.app.healthcheck", health, set(HEALTH))
    same("services.app.healthcheck.test", health.get("test"), HEALTH["test"])
    same("services.app.healthcheck.retries", health.get("retries"), HEALTH["retries"])
    for key in ("interval", "timeout"):
        if key in health and duration(health[key]) != duration(HEALTH[key]):
            bad("services.app.healthcheck.{} is {}, the stack ships {}".format(key, short(health[key]), HEALTH[key]))


def check_service(name, svc, issuer):
    where = "services." + name
    svc = mapping(where, svc)
    only_keys(where, svc, SERVICES[name], nulls_ok=True)
    for key in sorted(SERVICES[name]):
        if key != "network_mode" and svc.get(key) is None:
            if not (key in ("networks", "ports") and svc.get("network_mode") == "host"):
                bad("{}.{} is missing: the stack sets it".format(where, key))
    for key, value in svc.items():
        if key not in SERVICES[name] or value is None:
            continue
        if key == "environment":
            service_environment(name, value, issuer)
        elif key == "volumes":
            service_volumes(name, value)
        elif key == "build":
            service_build(name, value)
        elif key == "ports":
            service_ports(value)
        elif key == "networks":
            service_networks(name, value)
        elif key == "healthcheck":
            check_healthcheck(value)
        elif key == "restart":
            same(where + ".restart", value, "unless-stopped")
        elif key == "expose":
            same(where + ".expose", value, EXPOSE[name])
        elif key == "depends_on":
            same(where + ".depends_on", value, DEPENDS[name])
        elif key == "image":
            same(where + ".image", value, "caddy:2")
        elif key == "tmpfs":
            same(where + ".tmpfs", value, ["/run/liz-keys:mode=0755,uid=0,gid=0,size=64k"])
        elif key == "shm_size":
            if str(value) not in (str(GIB), "1gb", "1GB", "1g"):
                bad(where + ".shm_size is " + short(value) + ", the stack ships 1gb")
        elif key == "network_mode":
            same(where + ".network_mode", value, "host")
        else:
            bad("{}.{} has no value rule in check_service() (deploy/trust-config.py)".format(where, key))


def top_networks(networks):
    networks = norm(mapping("networks", networks))
    only_keys("networks", networks, {"default"})
    entry = mapping("networks.default", networks.get("default"))
    only_keys("networks.default", entry, {"name", "ipam"})
    same("networks.default.name", entry.get("name"), PROJECT + "_default")
    ipam = mapping("networks.default.ipam", entry.get("ipam"))
    only_keys("networks.default.ipam", ipam, {"config"})
    configs = sequence("networks.default.ipam.config", ipam.get("config"))
    if len(configs) != 1:
        bad("networks.default.ipam.config is not one subnet")
        return
    only_keys("networks.default.ipam.config[0]", configs[0], {"subnet", "gateway"})
    expected = SOURCE["networks"]["default"]["ipam"]["config"][0]
    equal = [source_value("networks.default.ipam.config[0]." + key, configs[0].get(key), expected[key])
             for key in ("subnet", "gateway")]
    if not all(equal):
        return
    try:
        subnet = ipaddress.ip_network(configs[0].get("subnet"), strict=True)
        gateway = ipaddress.ip_address(configs[0].get("gateway"))
        if gateway not in subnet:
            bad("networks.default.ipam gateway is outside its subnet")
    except (ValueError, TypeError):
        bad("networks.default.ipam holds a subnet or gateway that is not an address")


def top_volumes(volumes):
    volumes = norm(mapping("volumes", volumes))
    only_keys("volumes", volumes, {"appdata", "appattachments"})
    if "appdata" in volumes:
        entry = mapping("volumes.appdata", volumes["appdata"])
        only_keys("volumes.appdata", entry, {"name"})
        same("volumes.appdata.name", entry.get("name"), PROJECT + "_appdata")
    if "appattachments" in volumes:
        entry = mapping("volumes.appattachments", volumes["appattachments"])
        only_keys("volumes.appattachments", entry, {"name", "driver", "driver_opts"})
        same("volumes.appattachments.name", entry.get("name"), PROJECT + "_appattachments")
        same("volumes.appattachments.driver", entry.get("driver"), "local")
        opts = {"type": "none", "o": "bind", "device": ATT}
        same("volumes.appattachments.driver_opts", entry.get("driver_opts"), opts)
        if norm(entry.get("driver_opts")) == opts and path_ok("volumes.appattachments.driver_opts.device", ATT):
            FACTS.append(("device", ATT))


def scan_secrets(config):
    # A secret may appear only as the value of its own variable in the service that ships it.
    own = {(name, key) for name, env in ENV.items() for key, kind in env.items() if kind == SECRET}
    secrets = {k: v for k, v in SECRETS.items() if isinstance(v, str) and v}

    def walk(where, value, spot):
        if isinstance(value, dict):
            for key, item in value.items():
                walk(where + "." + str(key), key, None)
                walk(where + "." + str(key), item, None)
        elif isinstance(value, list):
            for index, item in enumerate(value):
                walk("{}[{}]".format(where, index), item, None)
        elif isinstance(value, (str, int, float)) and not isinstance(value, bool) and spot not in own:
            value = str(value)
            for name, secret in secrets.items():
                if value == secret or (len(secret) >= MIN_EMBEDDED_SECRET and secret in value):
                    bad("the value of {} appears in {}: a secret may be set only as its own variable in the service that ships it".format(name, where))

    for key, value in config.items():
        if key != "services":
            walk(key, value, None)
    for name, svc in mapping("services", config.get("services")).items():
        for key, value in mapping("services." + str(name), svc).items():
            if key != "environment":
                walk("services.{}.{}".format(name, key), value, None)
                continue
            for var, item in mapping("services." + str(name) + ".environment", value).items():
                walk("services.{}.environment.{}".format(name, var), var, None)
                walk("services.{}.environment.{}".format(name, var), item, (name, var))


def check(config):
    only_keys("the config", config, {"name", "networks", "services", "volumes"})
    if not (isinstance(config.get("name"), str) and re.fullmatch(r"^[a-z0-9][a-z0-9_-]*$", config["name"])):
        bad("the project name is {}, not a lowercase compose name".format(short(config.get("name"))))
    else:
        same("the project name", config["name"], PROJECT)
    services = mapping("services", config.get("services"))
    for name in services:
        if name not in SERVICES:
            bad("service {} is not one of the shipped services ({})".format(name, ", ".join(sorted(SERVICES))))
    for name in SERVICES:
        if name not in services:
            bad("the shipped service {} is missing".format(name))
    issuer = norm(SOURCE["services"]["app"]["environment"]["OAUTH_ISSUER"])
    if issuer is not None and not (isinstance(issuer, str) and URL.fullmatch(issuer) and "/" not in issuer.split("//", 1)[1]):
        bad("services.app.environment.OAUTH_ISSUER is {}, not an origin (scheme, host, port)".format(short(issuer)))
        issuer = None
    for name, svc in services.items():
        if name in SERVICES:
            check_service(name, svc, issuer)
    mcp_issuer = norm(mapping("services.mcp.environment", mapping("services.mcp", services.get("mcp")).get("environment"))).get("OAUTH_ISSUER")
    if mcp_issuer is not None and mcp_issuer != issuer:
        bad("services.mcp.environment.OAUTH_ISSUER differs from the app's")
    top_networks(config.get("networks"))
    top_volumes(config.get("volumes"))
    scan_secrets(config)


try:
    SOURCE = json.loads(os.environ["TRUST_SOURCE"])
    for name, env in ENV.items():
        for key in env:
            if not isinstance(norm(SOURCE["services"][name]["environment"][key]), str):
                raise ValueError("invalid source environment")
    SECRETS = {key: SOURCE["services"]["app"]["environment"][key]
               for key, kind in ENV["app"].items() if kind == SECRET}
    for key in ("subnet", "gateway"):
        SOURCE["networks"]["default"]["ipam"]["config"][0][key]
    SOURCE["services"]["proxy"]["networks"]["default"]["ipv4_address"]
except (TypeError, ValueError, KeyError, AttributeError, IndexError):
    print("fail\tcannot read the secrets as compose resolves them (invalid shipped source config)")
    sys.exit(0)

try:
    check(mapping("the config", json.load(sys.stdin)))
except (TypeError, ValueError, KeyError, AttributeError, IndexError) as exc:
    bad("invalid resolved compose config: " + str(exc))
for why in BAD:
    print("refuse\t" + why)
for why in DIFFERS:
    print("differs\t" + why)
for fact in FACTS:
    print("\t".join(fact))
print("ok")
