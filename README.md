# rossmoney_me_live-to-dev-sync

Nightly refresh of the dev databases from the newest production MongoDB dump,
with a media mirror and the dev admin kept in place.

This container replaces the old root-crontab job. It runs its own `cron` and
talks to each target over the network; it never shells into a database
container. The reference behaviour is kept in
[`legacy/rosso-dev-sync.sh`](legacy/rosso-dev-sync.sh).

## Targets

`SYNC_TARGETS` is a space-separated list of target names. The default is
`local atlas`:

| Target | Database | Media mirror | CMS media backfill |
| --- | --- | --- | --- |
| `local` | `rossmoney_dev`, the screenshot service's database | yes, into `/media` | only when `LOCAL_CMS_URL` is set |
| `atlas` | `rossmoney_me_dev`, the Atlas dev site's database | no | only when `ATLAS_CMS_URL` is set |

Each target reads `<NAME>_MONGODB_URI`, `<NAME>_TARGET_DB`, optionally
`<NAME>_STAGING_DB` (legacy cleanup only), optionally `<NAME>_MEDIA_DIR`, and
optionally `<NAME>_CMS_URL`, where `<NAME>` is the uppercased target name. For
example, `local` uses `LOCAL_MONGODB_URI` and `atlas` uses
`ATLAS_MONGODB_URI`.

Staging happens inside the target database: each collection is imported as
`__staging_<collection>` and renamed into place within that same database.
Atlas rejects `renameCollection` across databases, so the two targets use the
same mechanism. `<NAME>_STAGING_DB` is legacy: if set, the old separate staging
database is dropped at target start if it exists, but it is not used for the
swap.

With no `ATLAS_*` variables set, the default run refreshes only `local` and
still succeeds. A target named explicitly in `SYNC_TARGETS` is required, so
`SYNC_TARGETS=atlas` without `ATLAS_MONGODB_URI` fails.

## What a run does

1. Lists `s3://$S3_BUCKET` and picks the newest
   `adb-rossmoney_YYYYMMDD_HHMMSS.tar.gz`.
2. Downloads and extracts it once, rejecting unsafe collection names and
   non-array EJSON files.
3. For each target, in `SYNC_TARGETS` order:
   - drops any leftover `__staging_*` collections in the target database and
     the old separate staging database if `<NAME>_STAGING_DB` names one;
   - restores every collection into that target database as
     `__staging_<collection>`, including empty ones;
   - verifies every staging collection's document count against the dump;
   - renames each `__staging_<collection>` into place within the same target
     database, one at a time;
   - ensures the dev admin `$DEV_ADMIN_EMAIL` exists and has the password in
     `$DEV_ADMIN_PASSWORD`;
   - if the target names a CMS URL, logs in as the dev admin and calls
     `POST /api/media/backfill` so the site can materialise the imported media
     rows as blob objects;
   - mirrors media only if the target names a media directory;
   - drops the remaining `__staging_*` collections.
4. Removes the shared work directory contents and prints one line naming every
   target:

   ```text
   OK local collections=23 documents=16127 media=7 | atlas collections=23 documents=16127 elapsed=12s archive=adb-rossmoney_20260101_034000.tar.gz
   ```

`users` and `payload-preferences` are never written from the dump. The only
user written is the dev admin: it is created if missing, or its password is
updated if it is there. Every other user, including the account the screenshot
service signs in with, is untouched.

The media mirror downloads into a temporary directory first. The live
`/media` directory is replaced only after every file has arrived, so a failed
download leaves the previous media in place. When `/media` is a mount point,
its contents are replaced in place after the downloads have succeeded.
A manifest is written next to the media directory
(`<media dir>.manifest.json`).

The CMS media backfill is cosmetic. When a target has `<NAME>_CMS_URL`, the
script logs in with `POST $CMS_URL/api/users/login` using the dev admin
credentials, then calls `POST $CMS_URL/api/media/backfill` with
`Authorization: JWT <token>` and no body. It prints one line per target:

```text
media-backfill uploaded=2 skipped=5 failed=0 target=atlas
```

If the login or the route fails, including a 404 when the route is not deployed
yet, the script logs one `WARNING: media-backfill ...` line and carries on. The
database refresh is still reported as a success. A transport failure, where no
HTTP answer arrived at all, carries curl's exit status and reason so the log
says why every attempt failed:

```text
WARNING: media-backfill atlas: login request failed after 3 attempt(s): curl exit 28 (Operation timed out after 120000 milliseconds with 0 bytes received)
```

An HTTP answer is reported with its code instead, for example
`login returned HTTP 401`. Curl's error text names the host and the failure
mode, never the request body or the credentials, and the saved response is not
printed.

The login allows 120 seconds per attempt because the CMS sits behind a Vercel
preview deployment: a cold serverless function has been measured at 17.3s
before the first byte, and a shorter limit loses the whole backfill to a slow
start.

A failure exits non-zero and prints one line naming the target, database, and
mechanism:

```text
FAILED: atlas: renameCollection within rossmoney_me_dev failed for _pages_versions
```

If the S3 listing fails, the line also carries the HTTP status and the first
line of the response body, for example:

```text
FAILED: cannot list s3://example-dumps (HTTP 403: <Error><Code>SignatureDoesNotMatch</Code></Error>)
```

Targets are processed in order and a failure stops the run. A target that
already completed stays complete, a target that has not started is untouched,
and no target is rolled back or copied over another target.

A second run is refused while the lock is held and exits `0` with
`SKIPPED: another run holds <lock>`.

## Environment variables

All values are supplied by the deployment environment. Do not put credentials
in this repository or in the image.

### Shared

| Variable | Default | Example | Purpose |
| --- | --- | --- | --- |
| `SYNC_TARGETS` | `local atlas` | `local atlas` | Space-separated targets to refresh, in order |
| `S3_ENDPOINT` | required | `https://minio.example.com:9000` | S3-compatible endpoint, no trailing slash |
| `S3_BUCKET` | required | `example-dumps` | Bucket holding the production dumps |
| `AWS_ACCESS_KEY_ID` | required | `example-access-key` | S3 access key |
| `AWS_SECRET_ACCESS_KEY` | required | `example-secret-key` | S3 secret key |
| `MEDIA_SOURCE` | `https://www.rossmoney.me/media` | `https://media.example.com/media` | Base URL media files are fetched from |
| `DEV_ADMIN_EMAIL` | required | `dev@example.com` | Dev admin account created or updated in every target |
| `DEV_ADMIN_PASSWORD` | required | `example-dev-password` | Password for the dev admin |
| `WORK_DIR` | `/var/lib/rosso-dev-sync/work` | `/var/lib/rosso-dev-sync/work` | Download and staging area; the archive is kept there on failure. The stack bind-mounts `${WORK_HOST_PATH}` here. |
| `LOG` | `/var/log/rosso-dev-sync/sync.log` | `/var/log/rosso-dev-sync/sync.log` | Bounded job log; use `/dev/stdout` for a direct run. The stack bind-mounts `${LOG_HOST_PATH}` at the log directory. |
| `LOCK` | `/run/rosso-dev-sync.lock` | `/run/rosso-dev-sync.lock` | Prevents overlapping runs |
| `RUN_ONCE` | `0` | `1` | Run the job immediately instead of starting cron |
| `TZ` | `UTC` | `UTC` | Container timezone; the crontab also pins UTC |

### Local target

| Variable | Default | Example | Purpose |
| --- | --- | --- | --- |
| `LOCAL_MONGODB_URI` | required | `mongodb://devsync:example-password@mongo.example.com:27017/?authSource=admin` | MongoDB connection URI |
| `LOCAL_TARGET_DB` | `rossmoney_dev` | `rossmoney_dev` | Dev database refreshed for the screenshot service |
| `LOCAL_STAGING_DB` | `rossmoney_dev_staging` | `rossmoney_dev_staging` | Legacy cleanup only: old separate staging DB dropped at target start if present; not used for the swap |
| `LOCAL_MEDIA_DIR` | `/media` | `/media` | Media directory; set empty to skip the mirror |
| `LOCAL_CMS_URL` | unset | `https://cms.example.com` | Optional base URL for the media backfill; unset skips it |

### Atlas target

| Variable | Default | Example | Purpose |
| --- | --- | --- | --- |
| `ATLAS_MONGODB_URI` | required when `atlas` is active | `mongodb+srv://devsync:example-password@cluster0.example.com/?retryWrites=true&w=majority` | Atlas SRV connection URI |
| `ATLAS_TARGET_DB` | required when `atlas` is active | `rossmoney_me_dev` | Atlas dev database |
| `ATLAS_STAGING_DB` | unset | `rossmoney_me_dev_staging` | Legacy cleanup only: old separate staging DB dropped at target start if present; not used for the swap |
| `ATLAS_MEDIA_DIR` | unset | unset | Optional; Atlas has no media mirror |
| `ATLAS_CMS_URL` | unset | `https://dev.example.com` | Optional base URL for the media backfill; unset skips it |

The Atlas deployment uses the `mongodb+srv` shape. `mongodb+srv` resolves the
cluster through DNS and uses TLS by default, so the image includes
`ca-certificates`; the script makes no IPv4-only assumptions. The script also
accepts a standard `mongodb://` URI for a local or Atlas target when that is
how the deployment is wired.

`LOCAL_MONGODB_URI`, `ATLAS_MONGODB_URI`, `AWS_SECRET_ACCESS_KEY`, and
`DEV_ADMIN_PASSWORD` are secrets.

## Dev database

The `local` target reads and writes `rossmoney_dev` on a local MongoDB. That
database is declared in [`compose.deploy.yaml`](compose.deploy.yaml) as
`mongo-dev`: `docker.io/library/mongo:9.0`, host networking,
`--bind_ip 127.0.0.1`, `/data/db` on the host, and `/data/configdb` on the named
volume `mongo-configdb`. A recreate must keep the points in this section; each
one exists because leaving it out fails in a way that looks like something
else.

### Why the container runs as root

`mongo-dev` runs with `user: "0:0"`. The image entrypoint, when it starts as
root, looks for entries under `/data/db` that are not owned by the image's
`mongodb` user (uid 999) and chowns them. The bind-mounted tree is owned by that
uid in the current namespace (host uid 100998 under the current 100000-based
subordinate range), so the entrypoint has nothing to chown.

That combination is the fix for the failure that followed a Paseo app recreate.
The app's subordinate-id mapping changed, the data tree still carried ids from
the previous mapping, and the entrypoint could not chown them. `mongod` died on

```text
chown: Operation not permitted
```

before serving a request, while `podman restart` still reported success. Do not
"tidy up" the root user or re-own the tree to a different id: keep the tree on
the namespace's `mongodb` uid and keep `user: "0:0"` with it.

`mongo-dev-permissions` runs before `mongo-dev` as `0:0`. It calls
`chown -R mongodb:mongodb /data/db` only when it finds an entry that is not
already owned by `mongodb`, so an ordinary restart writes nothing. If the tree
is owned by an id the namespace cannot map, it fails the stack instead of
letting mongo crash-loop; that case has to be repaired from the host with
`podman unshare chown` as the app identity, not from inside the entrypoint.

### Why the `rosso` user exists

The sync's `LOCAL_MONGODB_URI` is
`mongodb://rosso:<password>@127.0.0.1:27017/?authSource=admin`. A freshly
initialised MongoDB has no `rosso` user, and mongosh reports the missing user as

```text
Authentication failed.
```

which is indistinguishable from a wrong password. That is why the user is part
of a clean start, not a step in a runbook.

`mongo-init/10-create-sync-user.js` is mounted at
`/docker-entrypoint-initdb.d`. The image runs it once, when `/data/db` is empty,
inside its temporary unauthenticated `mongod`. It reads the username, password,
and `authSource` from the same `LOCAL_MONGODB_URI` the sync uses and creates the
`rosso` admin user (or updates its password when the script finds the user). A
wipe re-runs the init, so the user comes back with the same credential that is
already in the stack environment. The `mongo-dev` service receives that one line
through `mongo.env`, which the deploy script extracts from `sync.env`.

The init is not a password-rotation job: it only runs on an empty data
directory. If the password is rotated while the database exists, update the user
explicitly or recreate the database.

### What a recreate must preserve

- `user: "0:0"` on `mongo-dev` and on `mongo-dev-permissions`.
- The `/data/db` bind, with its contents owned by the namespace's `mongodb`
  uid, and the `mongo-configdb` named volume at `/data/configdb`.
- The `mongo-init` mount at `/docker-entrypoint-initdb.d`.
- `LOCAL_MONGODB_URI` in the `mongo-dev` service, so the init uses the sync's
  credential instead of a second copy.
- Host networking and `--bind_ip 127.0.0.1`, so the sync reaches the database on
  `127.0.0.1:27017` and nothing is published.

`compose.deploy.yaml` is the declaration the deploy job copies into
`paseo-app`; the five-minute guard recreates a missing container from its own
`podman run` invocation, so keep the two in step. The contract test
(`tests/test_compose.py`) pins the compose side, the init script, and the deploy
path.

## Build

The image is based on `mongo:7`, but it carries curl `8.10.1` built from the
official curl source in a builder stage, ahead of the base image's curl `7.81.0`.
The older curl mishandles `--aws-sigv4` with a query string, which turns an S3
listing into `SignatureDoesNotMatch`; the Mongo tooling is unchanged. The build
asserts `curl --version`, and the image smoke test checks `curl`, `mongosh`,
`mongoimport`, and an anonymous HTTPS request. The signed S3 listing needs the
stack credentials, so it is not run in CI.

The image is built and published by `.github/workflows/build.yml` on a
GitHub-hosted `ubuntu-latest` runner. A push to `main` or a manual
`workflow_dispatch` publishes:

- `ghcr.io/tekkifox/rossmoney_me_live-to-dev-sync:latest`
- `ghcr.io/tekkifox/rossmoney_me_live-to-dev-sync:sha-<short sha>`

The build uses the `gha` cache (`cache-from`/`cache-to`), so rebuilds do not
depend on a warm host. A separate `pr-build.yml` workflow builds the image on
pull requests without pushing it, so PR checks do not move any image tags.

To build locally where a Docker daemon is available:

```console
docker build -t rossmoney-live-to-dev-sync:local .
```

## Run once

Start a one-off container without cron:

```console
docker run --rm \
  --env-file .env \
  -v "$MEDIA_HOST_PATH":/media \
  -v "$WORK_HOST_PATH":/var/lib/rosso-dev-sync/work \
  -v "$LOG_HOST_PATH":/var/log/rosso-dev-sync \
  rossmoney-live-to-dev-sync:local run-once
```

`RUN_ONCE=1` works too:

```console
docker run --rm -e RUN_ONCE=1 --env-file .env \
  -v "$MEDIA_HOST_PATH":/media \
  -v "$WORK_HOST_PATH":/var/lib/rosso-dev-sync/work \
  -v "$LOG_HOST_PATH":/var/log/rosso-dev-sync \
  rossmoney-live-to-dev-sync:local
```

To run only one target, pass `SYNC_TARGETS` in the same environment:

```console
docker run --rm --env-file .env -e SYNC_TARGETS=local \
  -v "$MEDIA_HOST_PATH":/media \
  -v "$WORK_HOST_PATH":/var/lib/rosso-dev-sync/work \
  -v "$LOG_HOST_PATH":/var/log/rosso-dev-sync \
  rossmoney-live-to-dev-sync:local run-once
```

Against a container that is already running, execute the job in that container
so it shares the lock and media directory. In the deployed stack the container
is `paseo-rosso-dev-sync` inside `paseo-app`:

```console
podman exec paseo-app podman exec -e LOG=/dev/stdout \
  paseo-rosso-dev-sync /usr/local/bin/sync.sh
```

## Deploy as a stack

The dev sync and MongoDB are not fleet host stacks. They run inside the
long-lived `paseo-app` container, whose home is the host bind
`/home/ross/stacks/paseo-app/home`. The fleet deploy gateway therefore refuses
`paseo-rosso-dev-sync`: it is not declared with `managed: true` in
`host_vars/paseo.yml`, and it should not be. This repository deploys its own
stack instead.

After every push to `main`, `.github/workflows/build.yml` builds and pushes
`ghcr.io/tekkifox/rossmoney_me_live-to-dev-sync`. The deploy job then:

1. joins the tailnet and installs `PASEO_SSH_KEY` and `PASEO_KNOWN_HOSTS`; the
   key is the fleet's paseo key (the private half of `id_ed25519_paseo`, already
   authorised for `root` on paseo);
2. copies [`compose.deploy.yaml`](compose.deploy.yaml) and `mongo-init/` to
   `/home/ross/stacks/paseo-app/home/rosso-dev-sync/`, which the container reads
   as `/home/paseo/rosso-dev-sync/`;
3. runs [`scripts/deploy-paseo-nested-stack.sh`](scripts/deploy-paseo-nested-stack.sh)
   on paseo. It refuses to continue when `paseo-app` is not running, waits for
   a `podman exec paseo-rosso-dev-sync pgrep -f /usr/local/bin/sync.sh` run to
   finish instead of killing it, reads the GHCR credential from the host vault,
   logs the nested Podman in inside `paseo-app`, pulls the image with the
   nested Podman CLI, logs out again, and runs the compose file with
   `--pull never`.

The deploy job deliberately does not have its own GHCR login step. The
`GITHUB_TOKEN` login succeeded but the pull did not use it: the image pull went
through the Docker-compatible API (`compose pull`), which does not read the
nested Podman auth file, so the private package was requested anonymously. The
script now pulls with the nested `podman pull` (which does read the auth file),
then applies the already-local image through compose.

The app image does not carry `podman-compose`. It does carry Docker Compose
v5.7.1 at `/home/paseo/.local/bin/docker-compose`, and Podman 4.3 exposes the
Docker-compatible API through `podman system service`. The deploy script starts
that service on a private socket under `/tmp/paseo-podman-run` after the pull
and for the duration of the up, so the command it runs is:

```console
podman exec -i paseo-app bash -s
# inside paseo-app, after the login on stdin:
podman pull ghcr.io/tekkifox/rossmoney_me_live-to-dev-sync:latest
DOCKER_HOST=unix:///tmp/paseo-podman-run/deploy.sock \
  /home/paseo/.local/bin/docker-compose -p rosso-dev-sync \
  -f /home/paseo/rosso-dev-sync/compose.yaml up -d --remove-orphans --pull never
```

That is the same compose file the declaration describes, run against the actual
nested engine. The host's outer Podman is rootless as `ross`, so every outer
Podman call drops to `ross` with `XDG_RUNTIME_DIR=/run/user/1001`;
`podman exec paseo-app` then runs as the app's namespace root (container root,
which maps to `ross`). Running `podman` as host root would look at an empty
store and miss `paseo-app` entirely.

On the first deploy after this change the script removes the two
containers the five-minute guard created with `podman run`, because they carry
no compose labels and compose will not reuse their names. It first waits for a
run in flight (up to 30 minutes), then sends `SIGTERM`; it sends `SIGKILL` only
after proving no `sync.sh` is running. The old entrypoint's `exec cron -f`
ignored `SIGTERM`, so that first deploy still ends an idle supervisor with
`SIGKILL`; the new entrypoint waits for a running restore and then exits. It
removes the containers only once; later deploys update the compose-labelled
containers in place, with `stop_grace_period: 20m` letting a restore finish.
The `/data/db` bind survives a container removal.

The five-minute guard `/home/paseo/bin/rosso-podman.sh` remains the supervisor:
it starts a stopped container and creates one if it is missing. The compose
file is the declaration; the guard is the recovery path. Do not add a second
declaration to the guard without changing this file.

The sync service takes its `KEY=value` environment from `sync.env` through
Compose's `env_file`, exactly as the guard's `podman run --env-file` does, so
values with spaces (for example `SYNC_TARGETS=local atlas`) are not split as
shell words. `mongo.env` is generated by the deploy script from the single
`LOCAL_MONGODB_URI=` line in `sync.env`; mongo does not receive the rest of the
sync's secrets. Compose interpolates only the four host paths:

| Placeholder | Value supplied by the deploy script |
| --- | --- |
| `${MONGO_HOST_PATH}` | `/home/paseo/mongo-dev` |
| `${MEDIA_HOST_PATH}` | `/home/paseo/rosso-dev-sync/media` |
| `${WORK_HOST_PATH}` | `/home/paseo/rosso-dev-sync/work` |
| `${LOG_HOST_PATH}` | `/home/paseo/rosso-dev-sync/logs` |

`LOCAL_MEDIA_DIR` is fixed to `/media` in the stack file and `TZ` is fixed to
`UTC`. Both services use host networking: rootless Podman inside `paseo-app`
cannot create a bridge network, and host networking lets the sync reach MongoDB
on `127.0.0.1:27017` while MongoDB binds only that loopback address. No
`27017` port is published. All URIs, credentials, and host paths stay in the
stack environment; none of them are in this repository.

`/data/db` is a bind mount from `${MONGO_HOST_PATH}`. It holds the Mongo data
tree and must stay owned by the namespace's `mongodb` uid as described under
[Dev database](#dev-database). `/data/configdb` uses the `mongo-configdb` named
volume.

`/media` is a bind mount from `${MEDIA_HOST_PATH}`. It holds the mirrored media
files and must be the same directory the screenshot service reads. The Atlas
target has no media directory.

`/var/lib/rosso-dev-sync/work` and `/var/log/rosso-dev-sync` are bind mounts
from `${WORK_HOST_PATH}` and `${LOG_HOST_PATH}`. Both host directories must
exist and be writable by the container's root user; on the host they are
`ross:ross` mode `0755` and empty. The image creates the same directories with
usable ownership, so an empty host directory (or no mount at all) also works.

The stack keeps three host-side pieces of data: the media bind mount from
`${MEDIA_HOST_PATH}` at `/media`, the work bind mount from `${WORK_HOST_PATH}`
at `/var/lib/rosso-dev-sync/work`, and the log bind mount from
`${LOG_HOST_PATH}` at `/var/log/rosso-dev-sync`. The stack does not create the
host directories. Removing their contents discards the kept archive and the
log. The bind mounts are declared regardless of the environment; if `WORK_DIR`
or `LOG` are overridden, the job writes to the overridden path and the bind
mounts remain at the defaults, so keep the defaults to retain that data.

The GHCR package is private. The credential is the operator vault's
`/srv/operator/vault/secrets/ghcr.env` (`GHCR_USER` and `GHCR_TOKEN`), which the
deploy script reads on paseo as root. The token is piped to `podman login
--password-stdin` inside `paseo-app` immediately before the pull, never printed
or copied to the runner, and `podman logout` removes it again. There is no
separate GHCR repository secret: the existing `PASEO_SSH_KEY` is what reaches
the host that already holds the vault. The workflow `GITHUB_TOKEN` cannot be
used for the pull because the Docker-compatible API ignores the nested auth
file.

## Cron and logs

`/etc/cron.d/rosso-dev-sync` runs the job daily at 03:40 UTC with an absolute
path. The entrypoint follows the log file into the container's stdout, so:

The entry must be root-owned and not group- or world-writable: Vixie cron skips
anything else without a word, so the job simply never runs and no failure is
written anywhere. The published image shipped `/etc` and `/etc/cron.d` as 0777,
which is exactly what happened between 2026-12-01 and 2026-12-02 - one manual
run at container start, then silence. The Dockerfile now sets the modes and the
entrypoint enforces them again at start, because a job that never starts is
invisible to every check that reads its log.

```console
# on the paseo host, as ross
podman exec paseo-app podman logs -f paseo-rosso-dev-sync
```

shows every run. The log is rotated to `<log>.1` when it exceeds 2 MB.
