#!/bin/bash
# Runs on paseo as root, piped to `bash -s` by .github/workflows/build.yml.
#
# The dev sync and MongoDB are not host stacks. They live inside the long-lived
# paseo-app container, so the fleet deploy gateway correctly refuses them
# ("not declared with managed: true"). This script deploys where the stack
# actually lives: it copies nothing itself (the workflow has already placed
# compose.yaml and mongo-init under the app-home bind) and runs the compose
# file inside paseo-app against the nested rootless Podman.
#
# The paseo-app image does not ship podman-compose. It does ship Docker Compose
# v5 at /home/paseo/.local/bin/docker-compose, and Podman 4.3 exposes the
# Docker-compatible API through `podman system service`. The script starts that
# service on a private socket for the duration of the pull/up, so the command is
# the compose equivalent of `podman-compose -f compose.yaml up -d`.
#
# The five-minute guard (/home/paseo/bin/rosso-podman.sh) remains the
# supervisor: it starts a stopped container and recreates a missing one. This
# script is the pull-and-up path and the only path that replaces an image.
set -euo pipefail

# sudo drops to ross, and a current directory under /root is not readable by
# that account. Nothing below depends on the caller's directory.
cd /tmp

APP=paseo-app
STACK_DIR=/home/ross/stacks/paseo-app/home/rosso-dev-sync
PROJECT=rosso-dev-sync
COMPOSE=compose.yaml
SYNC_CONTAINER=paseo-rosso-dev-sync
MONGO_CONTAINER=paseo-rosso-mongo-dev

die() {
  printf 'FAILED: %s\n' "$*" >&2
  exit 1
}

# paseo-app is a rootless Podman stack owned by ross. This script arrives over
# SSH as root, but root's Podman store is empty; every outer Podman call runs as
# ross with the runtime directory the host unit uses. `podman exec paseo-app`
# then runs as container root inside the app, which is the app's namespace root.
run_podman() {
  sudo -n -H -u ross env XDG_RUNTIME_DIR=/run/user/1001 podman "$@"
}

# Fail loudly rather than report a deploy that touched nothing.
state="$(run_podman inspect --format '{{.State.Running}}' "$APP" 2>/dev/null || true)"
[ "$state" = true ] || die "$APP is not running as ross's rootless Podman; refusing to deploy into a missing container"

[ -f "$STACK_DIR/$COMPOSE" ] || die "no compose file at $STACK_DIR/$COMPOSE"
[ -f "$STACK_DIR/mongo-init/10-create-sync-user.js" ] ||
  die "no mongo init script at $STACK_DIR/mongo-init/10-create-sync-user.js"
[ -r "$STACK_DIR/sync.env" ] || die "no readable sync.env at $STACK_DIR/sync.env"

# Never replace the database or the sync under a running job. This is the same
# rule the operator uses by hand. The check runs inside paseo-app, because the
# containers live in the nested store, not in ross's outer store.
if run_podman exec "$APP" sh -lc \
    "podman exec $SYNC_CONTAINER pgrep -f sync.sh >/dev/null 2>&1"; then
  die "a sync run is in flight in $SYNC_CONTAINER; retry after it finishes"
fi

# Everything below runs inside paseo-app as its namespace root. The app home is
# the host bind /home/ross/stacks/paseo-app/home, so the workflow's compose and
# init files are already visible at /home/paseo/rosso-dev-sync.
run_podman exec -i \
  -e PROJECT="$PROJECT" \
  -e COMPOSE="$COMPOSE" \
  -e SYNC_CONTAINER="$SYNC_CONTAINER" \
  -e MONGO_CONTAINER="$MONGO_CONTAINER" \
  "$APP" bash -s <<'REMOTE'
set -euo pipefail

export XDG_RUNTIME_DIR=/tmp/paseo-podman-run
cd /home/paseo/rosso-dev-sync

# The live containers were created by the guard with `podman run`, so they have
# no compose labels and compose would refuse to reuse their names. Remove them
# once; later deploys recognise the compose-labelled containers and update them
# in place. The /data/db tree is a bind mount, so removing mongo keeps the data.
for name in "$SYNC_CONTAINER" "$MONGO_CONTAINER"; do
  if podman container exists "$name" >/dev/null 2>&1; then
    project="$(podman inspect --format \
      '{{ index .Config.Labels "com.docker.compose.project" }}' \
      "$name" 2>/dev/null || true)"
    if [ "$project" != "$PROJECT" ]; then
      podman rm -f "$name" >/dev/null
    fi
  fi
done

# The compose file uses these host paths. They are the app-home bind paths, not
# values from the old Docker stack.
export MONGO_HOST_PATH=/home/paseo/mongo-dev
export MEDIA_HOST_PATH=/home/paseo/rosso-dev-sync/media
export WORK_HOST_PATH=/home/paseo/rosso-dev-sync/work
export LOG_HOST_PATH=/home/paseo/rosso-dev-sync/logs

# The compose file reads sync.env and mongo.env directly (env_file), so the
# values are not shell-evaluated: SYNC_TARGETS=local atlas must stay one value,
# not two shell words. Mongo only needs the sync's URI line; extract it rather
# than giving the database every sync secret.
grep '^LOCAL_MONGODB_URI=' /home/paseo/rosso-dev-sync/sync.env \
  > /home/paseo/rosso-dev-sync/mongo.env
chmod 0600 /home/paseo/rosso-dev-sync/mongo.env

[ -x /home/paseo/.local/bin/docker-compose ] ||
  { echo "FAILED: /home/paseo/.local/bin/docker-compose is missing" >&2; exit 1; }

socket=/tmp/paseo-podman-run/deploy.sock
rm -f "$socket"
podman system service --time=300 "unix://$socket" &
service_pid=$!
trap 'kill "$service_pid" 2>/dev/null || true; rm -f "$socket"' EXIT

for _ in $(seq 1 40); do
  [ -S "$socket" ] && break
  sleep 0.25
done
[ -S "$socket" ] || { echo "FAILED: the Podman API socket did not appear" >&2; exit 1; }

export DOCKER_HOST="unix://$socket"
compose=/home/paseo/.local/bin/docker-compose

# The build job already pushed :latest. Pull only the sync service; mongo:9.0 is
# public and the permission init reuses it.
"$compose" -p "$PROJECT" -f "$COMPOSE" pull live-to-dev-sync
"$compose" -p "$PROJECT" -f "$COMPOSE" up -d --remove-orphans
"$compose" -p "$PROJECT" -f "$COMPOSE" ps
REMOTE
