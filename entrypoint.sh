#!/bin/bash
# Container entrypoint. Keeps the legacy log-file discipline (sync.sh writes a
# bounded log) while following that log into the container's stdout, so
# `docker logs` shows every cron run. RUN_ONCE=1 or the `run-once` command
# bypasses cron and runs the job directly on stdout.
set -euo pipefail

if [ "${1:-}" = "run-once" ]; then
  RUN_ONCE=1
fi

if [ "${RUN_ONCE:-0}" = "1" ]; then
  export LOG="${LOG:-/dev/stdout}"
  exec /usr/local/bin/sync.sh
fi

# cron does not pass the container environment to jobs. Serialise it once, with
# shell quoting, into a root-only file the crontab sources.
ENV_FILE=/run/rosso-dev-sync.env
umask 077
: > "$ENV_FILE"
while IFS= read -r name; do
  case "$name" in
    _|PWD|OLDPWD|SHLVL)
      continue
      ;;
    [!A-Za-z_]*|*[!A-Za-z0-9_]*)
      continue
      ;;
  esac
  printf 'export %s=%q\n' "$name" "${!name}" >> "$ENV_FILE"
done < <(compgen -e)
chmod 600 "$ENV_FILE"

# Vixie cron silently ignores a cron.d entry that is group- or world-writable,
# and this image ships /etc and /etc/cron.d as 0777 (verified in the published
# image, not just in a container). The result was a container that ran the job
# once on the manual start and never again: 2026-12-01 16:29 was the last
# refresh, and nothing noticed for 26 hours because a job that never starts
# writes no failure. Enforce the mode the build is supposed to give it, so a
# rebuild that loses it again cannot brick the schedule silently.
CRON_ENTRY=/etc/cron.d/rosso-dev-sync
if [ -f "$CRON_ENTRY" ]; then
  chmod 644 "$CRON_ENTRY" 2>/dev/null || true
  chmod 755 /etc/cron.d 2>/dev/null || true
fi

LOG="${LOG:-/var/log/rosso-dev-sync/sync.log}"
case "$LOG" in
  -|/dev/stdout|/dev/stderr)
    ;;
  *)
    mkdir -p "$(dirname "$LOG")" || { echo "cannot create log directory for $LOG" >&2; exit 1; }
    touch "$LOG" || { echo "cannot create $LOG" >&2; exit 1; }
    tail -n 0 -F "$LOG" &
    ;;
esac

# Vixie cron's `cron -f` does not exit on SIGTERM. A plain `exec cron -f` makes
# Podman wait the whole stop timeout and then SIGKILL the container, taking any
# running restore with it. Stay as PID 1 instead: on TERM stop the scheduler,
# wait for a running sync.sh to finish, and only then end the supervisor.
if [ "$#" -gt 0 ] && [ "$1" = "cron" ]; then
  stopping=0
  cron_pid=
  sync_running() {
    pgrep -f '/usr/local/bin/sync.sh' >/dev/null 2>&1
  }
  on_term() {
    stopping=1
    if [ -n "${cron_pid:-}" ]; then
      kill -TERM "$cron_pid" 2>/dev/null || true
    fi
  }
  trap on_term TERM INT
  cron -f &
  cron_pid=$!
  while kill -0 "$cron_pid" 2>/dev/null; do
    if [ "$stopping" = 1 ]; then
      # Never end the container under a restore. The deploy gives this stop a
      # long grace period (compose stop_grace_period); wait out the job here.
      while sync_running; do
        sleep 1
      done
      kill -KILL "$cron_pid" 2>/dev/null || true
      break
    fi
    sleep 1
  done
  wait "$cron_pid" 2>/dev/null || true
  # If cron died on its own while a restore was running, let that restore finish.
  while sync_running; do
    sleep 1
  done
  exit 0
fi

exec "$@"
