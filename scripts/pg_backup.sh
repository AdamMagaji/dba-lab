#!/usr/bin/env bash
# pg_backup.sh - logical backup of a PostgreSQL cluster: roles + every database.
# Run as the postgres user.  Usage: pg_backup.sh [retention_days]   (default: 7)

set -u
umask 077                                   # backups readable by the owner only

cd / || exit 1                              # never depend on the caller's current folder

retention="${1:-7}"
backup_root="/var/backups/postgresql"
stamp=$(date +%Y%m%d_%H%M%S)
dest="$backup_root/$stamp"
status=0

log() { echo "$(date '+%F %T') $*"; logger -t pg_backup "$*"; }

if ! [[ "$retention" =~ ^[0-9]+$ ]]; then
    echo "Usage: $0 [retention_days]" >&2
    exit 2
fi

mkdir -p "$dest" || { log "ERROR cannot create $dest"; exit 1; }

if pg_dumpall --globals-only -f "$dest/globals.sql"; then
    log "OK globals"
else
    log "ERROR globals"; status=1
fi

for db in $(psql -AtX -c "SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate ORDER BY 1"); do
    if pg_dump -Fc -d "$db" -f "$dest/$db.dump"; then
        log "OK $db $(du -h "$dest/$db.dump" | cut -f1)"
    else
        log "ERROR $db"; status=1
    fi
done

# Retention: remove dated backup folders older than $retention days
find "$backup_root" -mindepth 1 -maxdepth 1 -type d -name '20*' -mtime +"$retention" -exec rm -rf {} +

log "Finished with status $status"
exit "$status"
