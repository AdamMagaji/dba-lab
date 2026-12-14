#!/usr/bin/env bash
# check_pgbackrest.sh - alert if pgBackRest is unhealthy, WAL archiving is failing,
# or the newest backup is older than a limit. Results go to the journal (tag check_pgbackrest).
# Usage: check_pgbackrest.sh [max_age_hours]   (default 26)
# Exit codes: 0 OK, 1 WARNING, 2 CRITICAL (Nagios-style)
set -uo pipefail
cd / || exit 2

STANZA="main"
MAX_AGE_H="${1:-26}"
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

label=$(jq -r '.[0].backup[-1].label // "none"' <<<"$json")
stop=$(jq -r '.[0].backup[-1].timestamp.stop // 0' <<<"$json")
age_h=$(( ( $(date +%s) - stop ) / 3600 ))

(( age_h < MAX_AGE_H )) || report 1 "WARNING: newest backup $label is ${age_h}h old (limit ${MAX_AGE_H}h)"
report 0 "OK: stanza $STANZA healthy; newest backup $label is ${age_h}h old"
