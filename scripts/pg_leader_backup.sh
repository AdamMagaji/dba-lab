#!/usr/bin/env bash
# pg_leader_backup.sh - pgBackRest backup to repo2, run ONLY on the current Patroni leader.
# Install the same script and cron on every node; replicas log "skip" and exit 0.
# Usage: pg_leader_backup.sh full|diff|incr
set -uo pipefail
cd / || exit 2

TYPE="${1:-diff}"
TAG="pg_leader_backup"
case "$TYPE" in full|diff|incr) ;; *) echo "usage: $0 full|diff|incr" >&2; exit 2 ;; esac

MYIP=$(hostname -I | awk '{print $1}')
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${MYIP}:8008/primary")

if [[ "$code" != "200" ]]; then
  logger -t "$TAG" -p user.info "skip: $(hostname) is not the leader (Patroni /primary returned ${code})"
  exit 0
fi

logger -t "$TAG" -p user.info "start: $TYPE backup on leader $(hostname)"
if pgbackrest --stanza=main --repo=2 --type="$TYPE" backup >/dev/null 2>&1; then
  logger -t "$TAG" -p user.info "OK: $TYPE backup finished on $(hostname)"
else
  rc=$?
  logger -t "$TAG" -p user.err "ERROR: $TYPE backup failed on $(hostname) (exit $rc); see /var/log/pgbackrest/main-backup.log"
  exit "$rc"
fi
