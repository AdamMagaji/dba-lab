#!/usr/bin/env bash
# check_pgbackrest.sh - alert if pgBackRest is unhealthy, WAL archiving is failing,
# a replication slot is inactive or holding back VACUUM, or the newest backup is too old.
# Results go to the journal (tag check_pgbackrest).
# Usage: check_pgbackrest.sh [max_backup_age_hours] [max_slot_xmin_age]  (defaults 26, 10000000)
# Exit codes: 0 OK, 1 WARNING, 2 CRITICAL (Nagios-style). Reports the first problem found.
set -uo pipefail
cd / || exit 2

STANZA="main"
MAX_AGE_H="${1:-26}"
MAX_SLOT_XMIN_AGE="${2:-10000000}"
TAG="check_pgbackrest"

report() {  # report <exit_code> <message>
 if [[ $1 -eq 0 ]]; then
   logger -t "$TAG" -p user.info "$2"; echo "$2"
  else
    logger -t "$TAG" -p user.err "$2"; echo "$2" >&2
  fi
  exit "$1"
}

json=$(pgbackrest --stanza="$STANZA" --output=json info 2>&1) \
  || report 2 "CRITICAL: pgbackrest info failed: $json"

code=$(jq -r '.[0].status.code' <<<"$json")
status_msg=$(jq -r '.[0].status.message' <<<"$json")
[[ "$code" == "0" ]] || report 2 "CRITICAL: stanza $STANZA status $code ($status_msg)"

arch_failing=$(psql -XAtqc "SELECT COALESCE(last_failed_time > last_archived_time, false) FROM pg_stat_archiver;") \
  || report 2 "CRITICAL: cannot query pg_stat_archiver"
[[ "$arch_failing" == "f" ]] || report 2 "CRITICAL: WAL archiving is failing (check pg_stat_archiver)"

# --- Replication slots: checked on the primary only ---
# (Patroni keeps inactive slots for other members on replicas, ready for a failover.)
in_recovery=$(psql -XAtqc "SELECT pg_is_in_recovery();") \
  || report 2 "CRITICAL: cannot connect to PostgreSQL"
slot_xmin_age=0
if [[ "$in_recovery" == "f" ]]; then
  inactive=$(psql -XAtqc "SELECT COALESCE(string_agg(slot_name, ','), '') FROM pg_replication_slots WHERE NOT active;") \
    || report 2 "CRITICAL: cannot query pg_replication_slots"
  [[ -z "$inactive" ]] || report 1 "WARNING: inactive replication slot(s): $inactive (holding WAL)"
  slot_xmin_age=$(psql -XAtqc "SELECT COALESCE(max(age(xmin)), 0) FROM pg_replication_slots WHERE xmin IS NOT NULL;")
  (( slot_xmin_age < MAX_SLOT_XMIN_AGE )) \
    || report 1 "WARNING: replication slot xmin is ${slot_xmin_age} transactions old (limit ${MAX_SLOT_XMIN_AGE}); VACUUM is held back"
fi
role=$([[ "$in_recovery" == "f" ]] && echo primary || echo replica)
# --- end slots ---

label=$(jq -r '.[0].backup[-1].label // "none"' <<<"$json")
stop=$(jq -r '.[0].backup[-1].timestamp.stop // 0' <<<"$json")
age_h=$(( ( $(date +%s) - stop ) / 3600 ))

(( age_h < MAX_AGE_H )) || report 1 "WARNING: newest backup $label is ${age_h}h old (limit ${MAX_AGE_H}h)"
report 0 "OK ($role): stanza $STANZA healthy; newest backup $label is ${age_h}h old; slots OK (max xmin age ${slot_xmin_age})"
