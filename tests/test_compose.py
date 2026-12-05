#!/usr/bin/env python3
"""Contract test for the dev MongoDB declaration.

A recreate of the stack must not lose either half of the dev database fix:

* the mongo container runs as the namespace root (``user: "0:0"``) on the
  bind-mounted data tree, and
* a fresh ``/data/db`` gets the ``rosso`` user from the same
  ``LOCAL_MONGODB_URI`` the sync uses.

Both are easy to delete in a tidy-up, so pin them here. Run with
``python3 tests/test_compose.py`` after ``pip install pyyaml``.
"""

from __future__ import annotations

import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
COMPOSE = ROOT / "compose.deploy.yaml"
INIT_SCRIPT = ROOT / "mongo-init" / "10-create-sync-user.js"
README = ROOT / "README.md"


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def volume_targets(service: dict) -> set[str]:
    targets: set[str] = set()
    for entry in service.get("volumes") or []:
        if not isinstance(entry, str) or ":" not in entry:
            continue
        parts = entry.split(":")
        # A short volume spec is source:target[:mode]. The source may itself
        # contain ":" inside a ${VAR:-default} expression, so take the target
        # from the end, allowing for the optional mode.
        if parts[-1] in {"ro", "rw"}:
            targets.add(parts[-2])
        else:
            targets.add(parts[-1])
    return targets


def main() -> None:
    if not COMPOSE.is_file():
        fail("compose.deploy.yaml is missing")
    compose_text = COMPOSE.read_text()
    try:
        compose = yaml.safe_load(compose_text)
    except yaml.YAMLError as exc:
        fail(f"compose.deploy.yaml is not valid YAML: {exc}")

    services = (compose or {}).get("services") or {}
    mongo = services.get("mongo-dev")
    if not isinstance(mongo, dict):
        fail("compose.deploy.yaml must declare the mongo-dev service")

    if mongo.get("user") != "0:0":
        fail('mongo-dev must run as user: "0:0"')
    if mongo.get("network_mode") != "host":
        fail("mongo-dev must use host networking so the sync can use 127.0.0.1")
    if mongo.get("container_name") != "paseo-rosso-mongo-dev":
        fail("mongo-dev must keep the live container name paseo-rosso-mongo-dev")

    sync = services.get("live-to-dev-sync")
    if not isinstance(sync, dict):
        fail("compose.deploy.yaml must declare the live-to-dev-sync service")
    if sync.get("container_name") != "paseo-rosso-dev-sync":
        fail("the sync must keep the live container name paseo-rosso-dev-sync")
    sync_env = sync.get("env_file") or []
    if isinstance(sync_env, str):
        sync_env = [sync_env]
    if "sync.env" not in sync_env:
        fail("the sync must read sync.env with literal KEY=value values")

    command = mongo.get("command")
    if not (isinstance(command, list) and "--bind_ip" in command):
        fail("mongo-dev must pass --bind_ip")
    if "127.0.0.1" not in command:
        fail("mongo-dev must bind only 127.0.0.1")

    targets = volume_targets(mongo)
    if "/data/db" not in targets:
        fail("mongo-dev must bind /data/db from the host")
    if "/data/configdb" not in targets:
        fail("mongo-dev must keep /data/configdb on a named volume")
    if "/docker-entrypoint-initdb.d" not in targets:
        fail("mongo-dev must mount the init scripts at /docker-entrypoint-initdb.d")

    mongo_env = mongo.get("env_file") or []
    if isinstance(mongo_env, str):
        mongo_env = [mongo_env]
    if "mongo.env" not in mongo_env:
        fail("mongo-dev must read mongo.env (the extracted LOCAL_MONGODB_URI line)")

    permissions = services.get("mongo-dev-permissions")
    if not isinstance(permissions, dict):
        fail("compose.deploy.yaml must declare the mongo-dev-permissions init service")
    if permissions.get("user") != "0:0":
        fail('mongo-dev-permissions must run as user: "0:0"')
    if "/data/db" not in volume_targets(permissions):
        fail("mongo-dev-permissions must see the /data/db bind")
    # Compose interpolates $offender before the shell sees it, which turned the
    # chown guard into `[ -n "" ]` and silently skipped the fix.
    if "$$offender" not in compose_text:
        fail("the mongo-dev-permissions shell must escape $offender as $$offender for compose")

    depends_on = mongo.get("depends_on") or {}
    permission_dep = depends_on.get("mongo-dev-permissions") or {}
    if permission_dep.get("condition") != "service_completed_successfully":
        fail("mongo-dev must wait for mongo-dev-permissions to finish")

    for needle in ("Operation not permitted", "100998", "subordinate-id"):
        if needle not in compose_text:
            fail(f"the mongo-dev comment must keep the failure story ({needle!r})")

    if not INIT_SCRIPT.is_file():
        fail(f"{INIT_SCRIPT.relative_to(ROOT)} is missing")
    init_text = INIT_SCRIPT.read_text()
    for needle in ("LOCAL_MONGODB_URI", "createUser", "updateUser", "authSource", "admin"):
        if needle not in init_text:
            fail(f"the mongo init script must mention {needle!r}")

    readme = README.read_text()
    for needle in (
        'user: "0:0"',
        "LOCAL_MONGODB_URI",
        "rosso",
        "mongo-init/10-create-sync-user.js",
        "Operation not permitted",
        "recreate",
    ):
        if needle not in readme:
            fail(f"README.md must document the dev database contract ({needle!r})")

    deploy_script = ROOT / "scripts" / "deploy-paseo-nested-stack.sh"
    if not deploy_script.is_file():
        fail(f"{deploy_script.relative_to(ROOT)} is missing")
    deploy_text = deploy_script.read_text()
    for needle in (
        "paseo-app",
        "podman exec",
        "State.Running",
        "sudo -n -H -u ross",
        "/run/user/1001",
        "paseo-rosso-dev-sync",
        "pgrep -f '/usr/local/bin/sync.sh'",
        "wait_for_sync",
        "podman kill --signal TERM",
        "podman pull",
        "--pull never",
        "docker-compose",
        "compose.yaml",
        "mongo.env",
        "sync.env",
    ):
        if needle not in deploy_text:
            fail(f"the deploy script must keep {needle!r}")

    # The private GHCR credential must come from the host vault, be used only
    # around the pull, and never be left behind.
    for needle in (
        "/srv/operator/vault/secrets/ghcr.env",
        "GHCR_USER",
        "GHCR_TOKEN",
        "podman login --username",
        "podman logout",
        "podman login --get-login",
    ):
        if needle not in deploy_text:
            fail(f"the deploy script must handle the GHCR login itself ({needle!r})")
    if "podman rm -f" in deploy_text:
        fail("the deploy script must not force-remove a container (it can kill a restore)")
    if "rm -f \"$name\"" in deploy_text:
        fail("the deploy script must not force-remove a container by name")

    workflow = (ROOT / ".github" / "workflows" / "build.yml").read_text()
    for needle in (
        "PASEO_SSH_KEY",
        "PASEO_KNOWN_HOSTS",
        "scripts/deploy-paseo-nested-stack.sh",
        "paseo.tail81cbd2.ts.net",
        "inputs.deploy",
    ):
        if needle not in workflow:
            fail(f"build.yml must deploy through {needle!r}")
    for forbidden in ("fleet-deploy", "deploy-gateway", "GHCR_TOKEN", "podman login"):
        if forbidden in workflow:
            fail(f"build.yml must not own the GHCR login ({forbidden!r})")

    entrypoint = (ROOT / "entrypoint.sh").read_text()
    for needle in (
        "trap on_term TERM INT",
        "cron -f &",
        "sync_running",
        "while sync_running; do",
    ):
        if needle not in entrypoint:
            fail(f"the entrypoint must stop cleanly while a sync may be running ({needle!r})")

    sync = services.get("live-to-dev-sync") or {}
    if sync.get("stop_grace_period") != "20m":
        fail("live-to-dev-sync must give compose a 20m stop grace period (a restore can take that long)")

    print("ok: the dev mongo contract and the authenticated nested deploy path are declared")


if __name__ == "__main__":
    main()
