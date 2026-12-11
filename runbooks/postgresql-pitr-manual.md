# Runbook: PostgreSQL point-in-time recovery (manual)

| | |
|---|---|
| **Applies to** | PostgreSQL 17 on Ubuntu 24.04, cluster `17/main` (Debian/Ubuntu packaging) |
| **Recovers** | The **whole cluster** (every database) to a chosen moment |
| **Needs** | A verified base backup taken *before* the target time, plus every archived WAL segment from that backup up to the target |
| **Last tested** | 2026-12-11 on Lab-1 (see [Drill record](#drill-record)) |
| **Author** | Adamu Mohammed |

> **Read this first: in-place PITR rewinds every database on the server.** Everything written after the
> target time, in *any* database, is lost. If only one database or table was damaged, prefer
> [Option B: restore to a separate server](#option-b-restore-to-a-separate-server) and copy the lost data back.

---

## Paths used in this runbook

Set these at the start of the session so every command below can be pasted as-is:

```bash
PGVER=17
DATA=/var/lib/postgresql/$PGVER/main
CONF=/etc/postgresql/$PGVER/main
ARCHIVE=/var/backups/postgresql/wal_archive
BASE=/var/backups/postgresql/base/20261211        # the newest base backup taken BEFORE the target time
BIN=/usr/lib/postgresql/$PGVER/bin
LOG=/var/log/postgresql/postgresql-$PGVER-main.log
STAMP=$(date +%Y%m%d_%H%M)
```

---

## 1. Assess and decide

1. Establish **what** was damaged and **roughly when** (UTC; the server clock is UTC).
2. Decide the approach:
   - **Option A: in place** (this runbook): acceptable to lose all work after the target time, or the whole server is damaged.
   - **Option B: separate server**: only some data was damaged and later work must be kept.
3. Get approval for the data loss window before starting Option A.

## 2. Protect what you have (the "tail-log backup")

Push the newest WAL, including the damage, into the archive so nothing is lost, then confirm archiving is healthy:

```bash
sudo -u postgres psql -c "SELECT pg_switch_wal();"
sleep 3
sudo -u postgres psql -c "SELECT last_archived_wal, last_archived_time, failed_count, last_failed_wal FROM pg_stat_archiver;"
```

`last_archived_time` must be **now**. If archiving is failing, fix that first.

## 3. Find the exact target time

The recovery target must be **after** the base backup's stop time and **before** the damaging transaction committed.

Check the base backup's earliest usable point:

```bash
sudo cat $BASE/backup_label
sudo ls $ARCHIVE/*.backup        # the matching .backup file shows STOP TIME
```

Optional: find the damaging transaction's exact commit time in the WAL (replace the segment name):

```bash
sudo -u postgres $BIN/pg_waldump $ARCHIVE/<SEGMENT> | grep COMMIT | tail -20
```

Choose `TARGET` as a moment **just before** that commit, for example:

```bash
TARGET='2026-12-11 14:08:32+00'
```

## 4. Stop PostgreSQL and preserve the damaged cluster

Never delete the damaged data directory. It is evidence and your rollback path.

```bash
sudo systemctl stop postgresql@$PGVER-main
pg_lsclusters                                            # status must be "down"
sudo mv $DATA $DATA.damaged_$STAMP
df -h /var/lib/postgresql                                # enough space for another full copy?
```

## 5. Restore the base backup

```bash
sudo -u postgres $BIN/pg_verifybackup $BASE              # must say "backup successfully verified"
sudo cp -a $BASE $DATA                                   # -a keeps postgres ownership and 700/600 modes
sudo ls -ld $DATA                                        # drwx------ postgres postgres
```

## 6. Configure recovery

```bash
sudo -u postgres tee $CONF/conf.d/50-recovery.conf <<EOF
restore_command = 'cp $ARCHIVE/%f %p'
recovery_target_time = '$TARGET'
recovery_target_action = 'pause'
EOF
sudo chmod 644 $CONF/conf.d/50-recovery.conf
sudo cat $CONF/conf.d/50-recovery.conf                    # check the values were filled in
sudo -u postgres touch $DATA/recovery.signal
```

`recovery_target_action = 'pause'` stops at the target **read-only**, so the data can be checked before
the recovery is made permanent (like `RESTORE ... WITH STANDBY` in SQL Server).

## 7. Start recovery and verify

```bash
sudo systemctl start postgresql@$PGVER-main
sleep 5
sudo grep -vE "connection (received|authenticated|authorized)|disconnection" $LOG | tail -15
```

Expected log lines, in order:

- `starting point-in-time recovery to <TARGET>`
- `restored log file "..." from archive` (one or more)
- `consistent recovery state reached`
- `recovery stopping before commit of transaction ..., time ...`
- `pausing at the end of recovery`

`cp: cannot stat .../0000000N.history` and `cannot stat` for the segment after the last one are **normal**
(PostgreSQL probing for newer timelines and for the end of the archive).

Verify the data while paused:

```bash
sudo -u postgres psql -c "SELECT pg_is_in_recovery(), pg_get_wal_replay_pause_state();"   # t | paused
sudo -u postgres psql -d <database> -c "<query that proves the data is back>"
```

**If the data is wrong**, do not promote:

- **Target too early** (damage not yet reached, or needed work missing): stop PostgreSQL, set a **later**
  `recovery_target_time` in `50-recovery.conf`, and start it again. Recovery carries on forward from where it paused.
- **Target too late** (the damage is already replayed): WAL cannot be un-replayed. Stop PostgreSQL and
  start again from step 5 with a fresh copy of the base backup and an **earlier** target.

## 8. Promote (make it permanent)

```bash
sudo -u postgres psql -c "SELECT pg_wal_replay_resume();"
sleep 3
sudo -u postgres psql -c "SELECT pg_is_in_recovery();"                                   # f
sudo -u postgres psql -c "SELECT timeline_id FROM pg_control_checkpoint();"               # one higher than before
sudo grep -i "selected new timeline" $LOG | tail -1
```

## 9. Clean up and protect the new timeline

```bash
sudo rm $CONF/conf.d/50-recovery.conf          # never leave an old recovery target in the config
sudo systemctl reload postgresql@$PGVER-main
sudo ls $DATA | grep -E "recovery.signal|backup_label"   # expect only backup_label.old
sudo -u postgres psql -c "SELECT pg_switch_wal();"
sleep 3
sudo ls -l $ARCHIVE | tail -3                   # new segments start with the new timeline number
sudo -u postgres pg_basebackup -D /var/backups/postgresql/base/$(date +%Y%m%d) -c fast -P -l "after PITR"
sudo -u postgres $BIN/pg_verifybackup /var/backups/postgresql/base/$(date +%Y%m%d)
```

Then:

- Re-enter any legitimate work lost after the target time (from application logs or users).
- Keep `$DATA.damaged_$STAMP` until the incident is closed, then delete it.
- Record the incident: target time, data lost, time taken.

## Rollback (if the restore must be abandoned before promotion)

```bash
sudo systemctl stop postgresql@$PGVER-main
sudo rm $CONF/conf.d/50-recovery.conf
sudo mv $DATA $DATA.failed_restore_$STAMP
sudo mv $DATA.damaged_$STAMP $DATA
sudo systemctl start postgresql@$PGVER-main
```

## Option B: restore to a separate server

Same steps 5 to 8 on a different server (or a second cluster on another port), using the same base
backup and archive. Then copy only the lost rows back to production, for example:

```bash
pg_dump -h <restore-host> -d <database> -t <schema.table> --data-only -Fc -f /tmp/lost_rows.dump
```

and load them into a staging table on production before merging.

---

## Gotchas

| Gotcha | What to do |
|---|---|
| PITR rewinds **all** databases | Prefer Option B when only part of the data is damaged |
| Target earlier than the base backup's STOP TIME | Recovery cannot reach it; use an older base backup |
| A missing WAL segment between the backup and the target | Recovery stops there; the archive chain must be complete |
| Files copied with plain `sudo cp` become root-owned | Always `cp -a` (or `rsync -a`) so PostgreSQL can start |
| Recovery settings left in `conf.d` | Remove `50-recovery.conf` after promotion |
| Identity and sequence values jump after recovery (up to 32) | Expected; never rely on gapless IDs |
| Timeline changes after promotion | Take a fresh base backup straight away |

Other target types: `recovery_target_lsn`, `recovery_target_xid`, `recovery_target_name`
(a named restore point created earlier with `SELECT pg_create_restore_point('name');`).

---

## Drill record

**2026-12-11, Lab-1, timeline 1 to 2**

| Time (UTC) | Event |
|---|---|
| 14:08:09 | 5 rows inserted into `labdb.app.payments` |
| 14:08:32 | Recovery target recorded |
| 14:09:01.77 | `DELETE FROM app.payments` (no `WHERE`) committed, transaction 535313 |
| 14:09:17 | Legitimate payment of 500.00 inserted |
| 14:13:38 | Recovery started from base backup `20261210` (stop 1/7A000158) with archived WAL `...7A` to `...7C` |
| 14:13:38 | Recovery stopped before transaction 535313 and paused; 5 rows verified, writes refused |
| 14:18:39 | Promoted; timeline 2 began at LSN 1/7B02AA10 |
| 14:18:57 | Lost 500.00 payment re-entered (new id 34) |
| ~14:24 | Recovery settings removed, timeline-2 archiving confirmed, base backup `20261211` taken and verified |

**Result:** all 5 deleted rows recovered. Data loss: the one transaction after the target (re-entered by
hand). Restore time from stop to promote: about 7 minutes for a ~1 GB cluster.
