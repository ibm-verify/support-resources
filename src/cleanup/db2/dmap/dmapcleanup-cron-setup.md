# dmapcleanup.sh – Cron and background setup
# recommeded for a Linux /System adminitrator to review and then use in Non Production environment.

`dmapcleanup.sh` deletes expired rows from `DMAP_ENTRIES` in HVDB in small batches. This note covers how to run it by hand in the background and how to schedule it with cron.

## 1. Script defaults

| Setting | Default | Override |
|---|---|---|
| `BATCHSIZE` | 2000 rows per batch | `BATCHSIZE=1000 ./dmapcleanup.sh` |
| `MAX_DELETE` | 10000 rows per run | first argument, or `MAX_DELETE=50000` |
| `WAIT_SECONDS` | 1 second between batches | `WAIT_SECONDS=2` |
| `LOCK_TIMEOUT` | 10 seconds | `LOCK_TIMEOUT=5` |
| `LOCKFILE` | `/tmp/dmapcleanup.lock` | `LOCKFILE=/path/file` |

Exit codes:

- `0`: finished normally, or another run already holds the lock.
- `1`: could not connect to HVDB, or the DELETE returned an unexpected DB2 error (the batch is rolled back).

Only one copy runs at a time. A second start exits at once if `flock` is installed.

## 2. Install the script

Run these as the DB2 instance owner (`isvadb`), so the script can read `db2profile` and connect to HVDB.

```bash
mkdir -p /home/isvadb/scripts /home/isvadb/logs
cp dmapcleanup.sh /home/isvadb/scripts/
chmod 750 /home/isvadb/scripts/dmapcleanup.sh
```

The paths above are examples. Use your own, and use the same paths in the cron entry.

Check that it works in the foreground first, during a quiet period:

```bash
/home/isvadb/scripts/dmapcleanup.sh 2000
echo "exit code: $?"
```

## 3. Run it in the background by hand

Use this for a one-off, larger cleanup that must survive logging out.

```bash
nohup /home/isvadb/scripts/dmapcleanup.sh 100000 \
    >> /home/isvadb/logs/dmapcleanup.log 2>&1 &
echo "PID: $!"
```

Follow the progress:

```bash
tail -f /home/isvadb/logs/dmapcleanup.log
```

Check whether it is still running:

```bash
pgrep -fl dmapcleanup.sh
```

Stop it:

```bash
pkill -f dmapcleanup.sh
```

The script commits after each batch, so stopping it between batches loses nothing. If you stop it in the middle of a batch, DB2 rolls back that one batch.

## 4. Schedule it with cron

Edit the crontab of the `isvadb` user:

```bash
crontab -e
```

Cron starts with a minimal environment. The script loads `db2profile` itself, so no extra variables are needed. Always redirect output to a log file, or cron will try to mail it.

### Every 15 minutes

```cron
*/15 * * * * /home/isvadb/scripts/dmapcleanup.sh >> /home/isvadb/logs/dmapcleanup.log 2>&1
```

### Hourly with a larger limit

```cron
0 * * * * /home/isvadb/scripts/dmapcleanup.sh 20000 >> /home/isvadb/logs/dmapcleanup.log 2>&1
```

### Nightly in a low-traffic window

```cron
30 2 * * * /home/isvadb/scripts/dmapcleanup.sh 100000 >> /home/isvadb/logs/dmapcleanup.log 2>&1
```

Cron runs the command in the background, so no `nohup` or `&` is needed. Because of the lock file, a run that starts while the previous one is still going exits straight away.

### Choosing a schedule

Each run deletes at most `MAX_DELETE` rows, at about `BATCHSIZE` rows per `WAIT_SECONDS`+ seconds. With the defaults, 10000 rows take about 5 batches and 5 seconds of waiting, plus delete time.

Pick a schedule where rows deleted per run is higher than rows that expire between runs. If the table keeps growing, raise `MAX_DELETE` or shorten the interval. Check the table size now and then:

```bash
db2 connect to hvdb
db2 "SELECT COUNT(*) FROM DMAP_ENTRIES WHERE DMAP_EXPIRY <> 0 AND DMAP_EXPIRY < $(date +%s)000"
```

This counts rows that have already expired. The `$(date +%s)000` part turns the current time into epoch milliseconds, the same unit the script uses.

## 5. Log rotation

The log grows with every run. Add a logrotate rule (needs root), for example `/etc/logrotate.d/dmapcleanup`:

```
/home/isvadb/logs/dmapcleanup.log {
    weekly
    rotate 8
    compress
    missingok
    notifempty
    copytruncate
}
```

If you don't have root, trim it from cron instead:

```cron
0 0 * * 0 tail -n 5000 /home/isvadb/logs/dmapcleanup.log > /home/isvadb/logs/dmapcleanup.log.tmp && mv /home/isvadb/logs/dmapcleanup.log.tmp /home/isvadb/logs/dmapcleanup.log
```

## 6. Verify that it works

```bash
crontab -l                                   # entry is present
tail -n 30 /home/isvadb/logs/dmapcleanup.log # recent runs
grep -c "ERROR" /home/isvadb/logs/dmapcleanup.log
```

A normal run ends with a summary like this:

```
DMAP_ENTRIES table cleanup finished
  Total entries deleted : 10000
  Total iterations      : 5
  Elapsed time          : 9s (~1111 rows/sec)
```

Also check these after the first scheduled runs:

```bash
db2 "SELECT LOCK_ESCALS, LOCK_TIMEOUTS, DEADLOCKS FROM TABLE(MON_GET_DATABASE(-2))"
```

`LOCK_ESCALS` should stay at 0. If it rises, lower `BATCHSIZE`. Watch active log usage during the first runs too.

## 7. Troubleshooting

| Symptom | Likely cause | Action |
|---|---|---|
| Nothing in the log | The cron entry or paths are wrong, or cron isn't running | Check `crontab -l`, run the exact command by hand, check `/var/log/cron` or `journalctl -u cron` |
| `db2: command not found` | `db2profile` not found | Confirm `/home/isvadb/sqllib/db2profile` exists and the cron user is `isvadb` |
| `Another dmapcleanup.sh run holds ...` | The previous run is still going | Normal. If it repeats, check `pgrep -fl dmapcleanup.sh` for a stuck run |
| `ERROR: Failed to connect to HVDB` | Database down, or wrong instance | Run `db2 connect to hvdb` by hand |
| `ERROR: unexpected DB2 response` with `SQL0911N` | Lock timeout against other sessions | Lower `BATCHSIZE`, or move the run to a quieter time |
| `ERROR: unexpected DB2 response` with `SQL0964C` | Transaction log full | Lower `BATCHSIZE` and `MAX_DELETE`; check `LOGPRIMARY`, `LOGSECOND` and `LOGFILSIZ` |

## 8. Remove the schedule

```bash
crontab -e     # delete the dmapcleanup.sh line
pkill -f dmapcleanup.sh
```
