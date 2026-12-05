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
# Docker-compatible API through `podman system service`. The compose file is
# applied through that API, but the image is pulled with the nested Podman CLI
# first: the compat API ignores the nested auth file for pulls, which is why a
# `compose pull` against the private GHCR package fails as unauthorized even
# after a successful `podman login`.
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
SYNC_IMAGE=ghcr.io/tekkifox/rossmoney_me_live-to-dev-sync:latest
VAULT_ENV=/srv/operator/vault/secrets/ghcr.env
# A restore can take 10-15 minutes (the largest observed run is ~8.5 minutes).
# A deploy waits for it instead of killing it.
SYNC_WAIT_SECONDS=${SYNC_WAIT_SECONDS:-1800}

die() {
  printf 'FAILED: %s\n' "$*" >&2
  exit 1
}

# paseo-app is a rootless Podman stack owned by ross. This script arrives over
# SSH as root, but root's Podman store is empty; every outer Podman call runs as
# ross with the runtime directory the host unit uses. `podman exec paseo-app`
# then runs as the app's default user inside the app's namespace.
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

# The GHCR package is private and the app has no registry credential of its own.
# The token stays on the host: read the operator vault here, log the nested
# Podman in over stdin immediately before the pull, and log out afterwards. It
# is never printed, copied to the runner, or persisted in the app.
[ -r "$VAULT_ENV" ] || die "cannot read $VAULT_ENV; the GHCR pull credential is unavailable"
set -a
# shellcheck disable=SC1090
. "$VAULT_ENV"
set +a
: "${GHCR_USER:?$VAULT_ENV must define GHCR_USER}"
: "${GHCR_TOKEN:?$VAULT_ENV must define GHCR_TOKEN}"

# A restore must never be killed by a deploy. The check runs inside paseo-app,
# because the containers live in the nested store, not in ross's outer store.
sync_in_flight() {
  run_podman exec "$APP" podman exec "$SYNC_CONTAINER" \
    pgrep -f '/usr/local/bin/sync.sh' >/dev/null 2>&1
}

wait_for_sync() {
  local deadline=$((SECONDS + SYNC_WAIT_SECONDS))
  # No sync container means nothing can be running.
  run_podman exec "$APP" podman container exists "$SYNC_CONTAINER" >/dev/null 2>&1 ||
    return 0
  while sync_in_flight; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      die "a sync run is still in flight in $SYNC_CONTAINER after ${SYNC_WAIT_SECONDS}s; waiting is over, refusing to stop it"
    fi
    printf 'a sync run is in flight in %s; waiting for it to finish\n' "$SYNC_CONTAINER"
    sleep 10
  done
}

wait_for_sync

# Log in inside the app, with the runtime directory its nested Podman already
# uses, so the credential lands in $XDG_RUNTIME_DIR/containers/auth.json where
# the CLI pull below reads it. The token goes over stdin, never argv.
printf '%s' "$GHCR_TOKEN" | run_podman exec -i \
  -e XDG_RUNTIME_DIR=/tmp/paseo-podman-run \
  "$APP" podman login --username "$GHCR_USER" --password-stdin ghcr.io ||
  die "the nested Podman login to ghcr.io failed; the private image cannot be pulled"

# Whatever happens next, remove the credential again.
logout_in_app() {
  run_podman exec -e XDG_RUNTIME_DIR=/tmp/paseo-podman-run \
    "$APP" podman logout ghcr.io >/dev/null 2>&1 || true
}
trap logout_in_app EXIT

# Everything below runs inside paseo-app. The app home is the host bind
# /home/ross/stacks/paseo-app/home, so the workflow's compose and init files are
# already visible at /home/paseo/rosso-dev-sync.
run_podman exec -i \
  -e PROJECT="$PROJECT" \
  -e COMPOSE="$COMPOSE" \
  -e SYNC_CONTAINER="$SYNC_CONTAINER" \
  -e MONGO_CONTAINER="$MONGO_CONTAINER" \
  -e SYNC_IMAGE="$SYNC_IMAGE" \
  -e SYNC_WAIT_SECONDS="$SYNC_WAIT_SECONDS" \
  "$APP" bash -s <<'REMOTE'
set -euo pipefail

export XDG_RUNTIME_DIR=/tmp/paseo-podman-run
cd /home/paseo/rosso-dev-sync

sync_running() {
  podman exec "$SYNC_CONTAINER" pgrep -f '/usr/local/bin/sync.sh' >/dev/null 2>&1
}

wait_for_sync() {
  local deadline=$((SECONDS + SYNC_WAIT_SECONDS))
  while sync_running; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      printf 'FAILED: a sync run is still in flight in %s after %ss; refusing to stop it\n' \
        "$SYNC_CONTAINER" "$SYNC_WAIT_SECONDS" >&2
      exit 1
    fi
    printf 'a sync run is in flight in %s; waiting for it to finish\n' "$SYNC_CONTAINER"
    sleep 10
  done
}

# Stop a container the guard created with `podman run` (no compose labels).
# SIGTERM first; only send SIGKILL once we have proved no sync is running. A
# run that starts during the stop wins: we wait for it instead of killing it.
stop_legacy() {
  local name=$1 running
  podman container exists "$name" >/dev/null 2>&1 || return 0
  project="$(podman inspect --format \
    '{{ index .Config.Labels "com.docker.compose.project" }}' \
    "$name" 2>/dev/null || true)"
  if [ "$project" = "$PROJECT" ]; then
    return 0
  fi

  if [ "$name" = "$SYNC_CONTAINER" ]; then
    wait_for_sync
  fi

  podman kill --signal TERM "$name" >/dev/null 2>&1 || true
  for _ in $(seq 1 30); do
    running="$(podman inspect --format '{{.State.Running}}' "$name" 2>/dev/null || true)"
    [ "$running" = true ] || break
    if [ "$name" = "$SYNC_CONTAINER" ] && sync_running; then
      wait_for_sync
    fi
    sleep 1
  done

  running="$(podman inspect --format '{{.State.Running}}' "$name" 2>/dev/null || true)"
  if [ "$running" = true ]; then
    if [ "$name" = "$SYNC_CONTAINER" ] && sync_running; then
      printf 'FAILED: refusing to kill %s while a sync run is in flight\n' "$name" >&2
      exit 1
    fi
    # The old entrypoint ignores SIGTERM (cron -f). Nothing is restoring, so
    # ending the idle supervisor is safe; the new image exits on TERM itself.
    printf 'note: %s ignored SIGTERM while idle; stopping the idle container with SIGKILL\n' "$name"
    podman kill --signal KILL "$name" >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
      running="$(podman inspect --format '{{.State.Running}}' "$name" 2>/dev/null || true)"
      [ "$running" = true ] || break
      sleep 0.5
    done
    if [ "$running" = true ]; then
      printf 'FAILED: %s did not stop after SIGKILL\n' "$name" >&2
      exit 1
    fi
  fi
  podman rm "$name" >/dev/null
}

# The live containers were created by the guard with `podman run`, so they have
# no compose labels and compose would refuse to reuse their names. Remove them
# once; later deploys recognise the compose-labelled containers and update them
# in place. The /data/db tree is a bind mount, so removing mongo keeps the data.
stop_legacy "$SYNC_CONTAINER"
stop_legacy "$MONGO_CONTAINER"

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

# Pull through the nested CLI, which reads the auth file written by the login
# above. `compose pull` goes through the Docker-compatible API, which does not
# use that auth file and fails the private package as unauthorized.
podman pull "$SYNC_IMAGE"
podman image inspect "$SYNC_IMAGE" --format 'pulled {{.Digest}}'

socket=/tmp/paseo-podman-run/deploy.sock
rm -f "$socket"
podman system service --time=300 "unix://$socket" &
service_pid=$!
trap 'kill "$service_pid" 2>/dev/null || true; rm -f "$socket"' EXIT

for _ in $(seq 1 40); do
  if [ -S "$socket" ]; then
    break
  fi
  sleep 0.25
done
[ -S "$socket" ] || { echo "FAILED: the Podman API socket did not appear" >&2; exit 1; }

export DOCKER_HOST="unix://$socket"
compose=/home/paseo/.local/bin/docker-compose

# The image is already local; never let compose ask the registry again, so the
# pull cannot fall back to an unauthenticated API request after logout.
"$compose" -p "$PROJECT" -f "$COMPOSE" up -d --remove-orphans --pull never
"$compose" -p "$PROJECT" -f "$COMPOSE" ps
REMOTE

# Remove the credential now, not just when the trap eventually runs, and prove
# it is gone. If the app lost the container, the deploy above already failed.
logout_in_app
if run_podman exec -e XDG_RUNTIME_DIR=/tmp/paseo-podman-run \
    "$APP" podman login --get-login ghcr.io >/dev/null 2>&1; then
  die "the GHCR credential is still present in $APP after logout"
fi
trap - EXIT
