#!/bin/bash
# Prove the init script really creates the sync user from LOCAL_MONGODB_URI on
# a clean data directory. Used by CI; runs locally where Docker is available.
set -euo pipefail

IMAGE=${MONGO_TEST_IMAGE:-docker.io/library/mongo:9.0}
ENGINE=${CONTAINER_ENGINE:-docker}
NAME="mongo-init-test-$$"
URI="mongodb://rosso:test-only-password@127.0.0.1:27017/?authSource=admin"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

cleanup() {
  "$ENGINE" rm -f "$NAME" >/dev/null 2>&1 || true
}
trap cleanup EXIT

"$ENGINE" run -d --name "$NAME" \
  --network none \
  --tmpfs /tmp \
  -e LOCAL_MONGODB_URI="$URI" \
  -v "$ROOT/mongo-init:/docker-entrypoint-initdb.d:ro" \
  "$IMAGE" --bind_ip 127.0.0.1 >/dev/null

for _ in $(seq 1 60); do
  if "$ENGINE" exec "$NAME" mongosh "$URI" --quiet \
      --eval 'db.runCommand({ping: 1}).ok' 2>/dev/null | grep -qx 1; then
    echo "ok: mongo init created rosso from LOCAL_MONGODB_URI"
    exit 0
  fi
  sleep 1
done

echo "FAIL: rosso could not authenticate after init; container log follows" >&2
"$ENGINE" logs "$NAME" >&2 || true
exit 1
