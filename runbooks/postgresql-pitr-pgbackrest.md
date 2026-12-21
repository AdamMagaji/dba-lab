# Runbook: PostgreSQL point-in-time recovery with pgBackRest

**Server:** Lab-1 (Ubuntu 24.04, PostgreSQL 17, cluster `17/main`)
**Stanza:** `main` · **Config:** `/etc/pgbackrest/pgbackrest.conf` (mode 640, postgres; holds S3 key and cipher passphrase, never commit it)
**Repositories:**
- **repo1:** `/var/lib/pgbackrest` on Lab-1's disk (fast, but lost with Lab-1)
- **repo2:** S3 bucket `adam-pglab-backups` (us-east-2), path `/pgbackrest`, **encrypted aes-256-cbc** (off-server copy)
- WAL is archived to **both**. Backups: repo1 at 02:00 UTC, repo2 at 02:30 UTC (full Sunday, diff Mon to Sat).
- ⚠️ The **repo2 cipher passphrase** is in your password manager. Without it, repo2 can never be restored.
**Supersedes:** `postgresql-pitr-manual.md` for normal use. Keep the manual runbook for when pgBackRest itself is unavailable.

> **Scope warning:** PITR rewinds the **whole cluster** (every database), not one database.
> To recover one table or one database without rewinding the others, use **Option B** (side restore) or a nightly `pg_dump` from `/var/backups/postgresql/<date>/` with `pg_restore`.

---

## 0. Variables

| Variable | Example | Where it comes from |
|---|---|---|
| `TARGET` | `2026-12-14 15:41:07.844088+00` | The last known-good time, **in UTC with offset**. Server time is UTC. |
| `PGDATA` | `/var/lib/postgresql/17/main` | `pg1-path` in pgbackrest.conf |
| `UNIT` | `postgresql@17-main` | systemd unit |

Find the time of the bad change, if you don't have it yet:
```bash
sudo grep -n "DROP\|DELETE\|TRUNCATE" /var/log/postgresql/postgresql-17-main.log | tail
```
(Only works if statement logging was on. Otherwise ask the person who made the change, or use `pg_waldump` on the archived segments.)

---

## 1. Before you touch anything

1. **Stop the damage.** Tell users or the application to stop writing, if possible.
2. **Make sure the bad change is archived.** This is the PostgreSQL equivalent of SQL Server's tail-log backup. Without it, recovery can't find a commit after `TARGET` and fails with *"recovery ended before configured recovery target was reached"*.
   ```bash
   sudo -u postgres pgbackrest --stanza=main check
   ```
3. **Confirm a usable backup exists that finished before `TARGET`:**
   ```bash
   sudo -u postgres pgbackrest --stanza=main info
   ```
   - `wal archive min` must be older than the chosen backup's start.
   - At least one backup's **stop** time must be earlier than `TARGET`.
4. **Optional but wise:** take a Lightsail snapshot of Lab-1, so you can undo the restore itself.

## 2. Stop PostgreSQL

```bash
sudo systemctl stop postgresql@17-main
systemctl is-active postgresql@17-main   # expect: inactive
```

## 3. Restore to the target time

```bash
sudo -u postgres pgbackrest --stanza=main --delta \
  --type=time "--target=<TARGET>" --target-action=promote restore
```

| Option | Purpose |
|---|---|
| `--delta` | Restores over the existing data folder and rewrites only files whose checksums differ. |
| `--type=time --target=` | Writes `recovery_target_time` and `restore_command` into `postgresql.auto.conf`, and creates `recovery.signal`. |
| `--target-action=promote` | Opens the database for writes once the target is reached, on a new timeline. |
| *(no `--set`)* | pgBackRest picks the newest backup that finished before `TARGET`. Add `--set=<label>` to force a specific one. |
| *(no `--repo`)* | pgBackRest uses repo1 first and falls back to repo2. Add `--repo=2` to restore from S3, for example when Lab-1's disk is lost. |

**Variations:**
- **Look before you commit:** use `--target-action=pause`, check the data read-only, then run `SELECT pg_wal_replay_resume();` to promote.
- **Stop *after* a known transaction:** use `--type=xid --target=<xid>`, or `--type=lsn --target=<lsn>`.
- **Latest possible state, for example after losing the data files:** use `--type=default`. This replays all archived WAL.

## 4. Start and watch recovery

```bash
sudo systemctl start postgresql@17-main
sudo grep -E "recovery stopping|selected new timeline|ready to accept" \
  /var/log/postgresql/postgresql-17-main.log | tail -5
```
Expect:
- `recovery stopping before commit of transaction <xid>, time <just after TARGET>`
- `selected new timeline ID: <n+1>`
- `database system is ready to accept connections`

## 5. Verify the data

```bash
sudo -u postgres psql -d <db> -c "<query proving the bad change is gone>"
sudo -u postgres psql -Atc "SELECT timeline_id FROM pg_control_checkpoint();"
```

## 6. Clean up after the restore

```bash
# 1. Remove leftover recovery targets (they would affect a future standby built from this folder)
sudo -u postgres psql -c "ALTER SYSTEM RESET recovery_target_time;" -c "ALTER SYSTEM RESET recovery_target_action;"
sudo cat /var/lib/postgresql/17/main/postgresql.auto.conf   # only listen_addresses + restore_command should remain

# 2. Prove archiving works on the new timeline
sudo -u postgres pgbackrest --stanza=main check

# 3. Take a backup on the new timeline (pgBackRest will warn about the timeline switch and use delta checksum; that's normal)
sudo -u postgres pgbackrest --stanza=main --type=incr backup

# 4. Health check
sudo -u postgres /usr/local/bin/check_pgbackrest.sh; echo "exit=$?"
```

Statistics (`pg_stat_*`) are reset after recovery. Don't compare "since startup" counters with figures from before the restore.

---

## Rollback: if the restore went wrong

- **Wrong target, cluster not yet used:** stop PostgreSQL and run Step 3 again with the corrected `TARGET`. pgBackRest can restore again from any retained backup, and timelines branch as needed.
- **Restore command failed part-way:** `pg_control` is restored **last**, so a half-restored cluster won't start. Fix the cause and re-run Step 3.
- **Everything is wrong:** restore the Lightsail snapshot from Step 1.4.
- **Lab-1's disk is gone (repo1 lost):** on a new server with PostgreSQL 17 and the same `pgbackrest.conf` (including the repo2 key and passphrase), restore with `--repo=2`.

## Option B: Restore to a side folder, to recover one table or database

Tested on 2026-12-19 (from repo2). Check free disk (about 1 GB) and memory first: a second cluster on a 2 GB VM is fine for a short time.

```bash
# 1. Restore into a side folder. --archive-mode=off is essential: without it the side
#    copy would push its own timeline's WAL and .history files into the live repositories.
sudo -u postgres mkdir -p /var/tmp/pitr_side
sudo -u postgres pgbackrest --stanza=main --pg1-path=/var/tmp/pitr_side \
  --type=time "--target=<TARGET>" --target-action=promote --archive-mode=off restore
#    Add --repo=2 to restore from S3. Use --type=immediate (no --target) just to test a backup.

# 2. Minimal config. Debian keeps config in /etc, so the side folder has none.
#    Don't copy the live postgresql.conf: its data_directory points at the LIVE cluster.
printf "port = 5433\nshared_buffers = 128MB\narchive_mode = off\nlisten_addresses = 'localhost'\n" \
  | sudo -u postgres tee /var/tmp/pitr_side/postgresql.conf
# The restored postgresql.auto.conf carries Lab-1's listen_addresses (its private IP),
# which the live cluster already uses. Remove it so the side copy stays on localhost.
sudo -u postgres sed -i '/^listen_addresses/d' /var/tmp/pitr_side/postgresql.auto.conf
sudo cp /etc/postgresql/17/main/{pg_hba.conf,pg_ident.conf} /var/tmp/pitr_side/
sudo chown postgres:postgres /var/tmp/pitr_side/{pg_hba.conf,pg_ident.conf}
sudo -u postgres /usr/lib/postgresql/17/bin/pg_ctl -D /var/tmp/pitr_side -l /var/tmp/pitr_side.log start
```

Then copy out what you need:
```bash
sudo -u postgres pg_dump -p 5433 -d <db> -t <schema.table> -Fc -f /var/tmp/rescued.dump
sudo -u postgres pg_restore -d <db> --data-only /var/tmp/rescued.dump   # or restore into a new table name
```

Clean up and confirm nothing leaked into the live system:
```bash
sudo -u postgres /usr/lib/postgresql/17/bin/pg_ctl -D /var/tmp/pitr_side stop
sudo rm -rf /var/tmp/pitr_side /var/tmp/pitr_side.log
sudo -u postgres ls /var/lib/pgbackrest/archive/main/17-1/ | grep history   # no history file for the side copy's timeline
```

---

## Gotchas

| Gotcha | Fix |
|---|---|
| Bad change still in unarchived WAL | Run `pgbackrest check` (Step 1.2) before stopping the server |
| `TARGET` given without a time zone | Always include `+00`. The server runs in UTC, but your terminal or a colleague may not. |
| `pg_reload_conf()` returns before settings apply | Check settings from a **new** session |
| Multiple statements in one `psql -c` are **one transaction** | Recovery stops before or after the whole thing, never in the middle |
| PITR rewinds every database | Use Option B or `pg_restore` for single-object recovery |
| Target is earlier than the oldest retained backup | Not recoverable from pgBackRest. Fall back to a nightly `pg_dump`. |
| Archive gap after a failover or switchover | While Lab-2 is primary it archives nothing (pgBackRest is only configured on Lab-1), so that timeline's WAL is missing. Take a **new full backup** after every role change. |
| Side copy started without `--archive-mode=off` | Its new timeline's WAL and `.history` file land in the live repositories. Always set it for test or side restores. |

## SQL Server mapping

| SQL Server | pgBackRest |
|---|---|
| Tail-log backup | `pgbackrest check` (forces a WAL switch and waits for it to archive) |
| `RESTORE DATABASE ... WITH NORECOVERY` + diff + `RESTORE LOG ... WITH STOPAT` | One `restore --type=time` command (it builds the chain itself) |
| `WITH RECOVERY` | `--target-action=promote` |
| `WITH STANDBY` (read-only look) | `--target-action=pause` |
| New recovery fork | New timeline (`0000000N...` WAL names, `.history` file) |

## Drill record

| Date | Target | Backup set used | Stopped before | Restore time | New timeline | Result |
|---|---|---|---|---|---|---|
| 2026-12-14 | 15:41:07.844 UTC | `20261214-153611F_20261214-153752D` | xid 594782 @ 15:41:16.69 | 6.5 s (`--delta`) | 3 | ✅ Row 2 gone, `public.notes` back |
| 2026-12-19 | `--type=immediate` (backup test), **repo2 / S3**, Option B side folder | `20261219-143808F` | — | 18.8 s (download + decrypt) | 8 (side copy only) | ✅ All `repl_test` rows present; no timeline 8 in the live archive |
