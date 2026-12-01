#!/usr/bin/env bash
# check_disk.sh - warn when any filesystem is over a usage threshold.
# Usage: check_disk.sh [threshold_percent]   (default: 80)

set -u   # stop with an error if the script uses a variable that was never set

threshold="${1:-80}"
if ! [[ "$threshold" =~ ^[0-9]+$ ]] || [ "$threshold" -gt 100 ]; then
    echo "Usage: $0 [threshold_percent 0-100]" >&2
    exit 2
fi
logfile="$HOME/logs/check_disk.log"
now=$(date '+%F %T')
status=0

mkdir -p "$(dirname "$logfile")"

for fs in $(df --output=target -x tmpfs -x devtmpfs -x efivarfs -x squashfs | tail -n +2); do
    pct=$(df --output=pcent "$fs" | tail -1 | tr -dc '0-9')
    if [ "$pct" -ge "$threshold" ]; then
        msg="$now WARNING $fs is ${pct}% full (threshold ${threshold}%)"
        logger -t check_disk -p user.warning "$msg"
        status=1
    else
        msg="$now OK $fs is ${pct}% full"
    fi
    echo "$msg" | tee -a "$logfile"
done

exit "$status"
