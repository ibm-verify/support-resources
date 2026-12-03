#!/bin/bash
# ==============================================================================
# Script: dmapcleanup.sh
# Purpose: Delete expired DMAP_ENTRIES in batches and exit when N total entries
#          have been deleted (or when no expired entries remain).
# Illustration purpose only . Use with proper validation in Non Production environment
# Recommeded to upgrade to IVIA 11.0.1.0 onwards and use product provided settings for DMAP cleanup instead of this script.
# refer the documentation for more details on DMAP cleanup settings.
# https://www.ibm.com/docs/en/sva/11.0.3?topic=SSRN3F_11.0.3/com-ibm-isva-doc/admin/reference/ref_dist_map_cleanup.htm
# ==============================================================================

echo "=========================================================================================================="
echo "RunDate -- $(date)"
echo "=========================================================================================================="

if [[ -f "/home/isvadb/sqllib/db2profile" ]]; then
    # shellcheck source=/dev/null
    . /home/isvadb/sqllib/db2profile
elif [[ -f "$HOME/sqllib/db2profile" ]]; then
    # shellcheck source=/dev/null
    . "$HOME/sqllib/db2profile"
fi

export DB2INSTANCE="${DB2INSTANCE:-isvadb}"

# Prevent overlapping runs (skipped if flock is not available)
LOCKFILE="${LOCKFILE:-/tmp/dmapcleanup.lock}"
if command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCKFILE"
    if ! flock -n 9; then
        echo "Another dmapcleanup.sh run holds $LOCKFILE — exiting."
        exit 0
    fi
fi

# ------------------------------------------------------------------------------
# Tuning Parameters
# ------------------------------------------------------------------------------
# Batch size per iteration
BATCHSIZE=${BATCHSIZE:-2000}

# Total maximum entries to delete before exiting (0 = unlimited / until empty)
# Can be passed as first argument, e.g., ./dmapcleanup.sh 100000
MAX_DELETE=${1:-${MAX_DELETE:-10000}}

# Pause in seconds between iterations (0 = disabled)
WAIT_SECONDS=${WAIT_SECONDS:-1}

# Seconds this session waits on a lock before failing (SQL0911N)
LOCK_TIMEOUT=${LOCK_TIMEOUT:-10}

# Get current time in milliseconds for comparing with DMAP_EXPIRY
MILLIS=$(date +%s%3N 2>/dev/null || (date +%s%N | cut -b1-13))

echo "Configuration:"
echo "  Batch Size       : $BATCHSIZE"
echo "  Max Total Delete : $MAX_DELETE"
echo "  Wait Seconds     : $WAIT_SECONDS"
echo "  Expiry Threshold : $MILLIS"
echo "=========================================================================================================="

echo "Connecting to HVDB"
db2 connect to hvdb
if [[ $? -ne 0 ]]; then
    echo "ERROR: Failed to connect to HVDB — aborting"
    exit 1
fi

db2 "SET CURRENT LOCK TIMEOUT $LOCK_TIMEOUT" > /dev/null

echo "Starting cleanup of DMAP_ENTRIES table..."

RC=0
RESULT="first query"
TOTAL_DELETED=0
ITERATION=0
START_TIME=$(date +%s)

while true; do
    # Check if target maximum delete count has been reached
    if [[ "$MAX_DELETE" -gt 0 ]] && [[ "$TOTAL_DELETED" -ge "$MAX_DELETE" ]]; then
        echo "Reached requested target of $MAX_DELETE deleted entries."
        break
    fi

    # Determine batch size for this iteration so we don't overshoot MAX_DELETE
    CURRENT_BATCH=$BATCHSIZE
    if [[ "$MAX_DELETE" -gt 0 ]]; then
        REMAINING=$(( MAX_DELETE - TOTAL_DELETED ))
        if [[ "$REMAINING" -lt "$BATCHSIZE" ]]; then
            CURRENT_BATCH=$REMAINING
        fi
    fi

    (( ITERATION++ ))

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Iteration $ITERATION: Deleting up to $CURRENT_BATCH expired records..."

    # Execute batch delete and capture affected row count via -m flag
    RESULT=$(db2 -m "DELETE FROM (SELECT * FROM DMAP_ENTRIES WHERE DMAP_EXPIRY < $MILLIS AND DMAP_EXPIRY <> 0 FETCH FIRST $CURRENT_BATCH ROWS ONLY)")

    # Check for empty result / no matching rows
    if [[ "$RESULT" == *"SQL0100W"* ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] No more expired records found (SQL0100W)."
        break
    fi

    # Any output without a row count is an error (e.g. SQL0911N lock timeout, SQL0964C log full)
    if [[ "$RESULT" != *"Number of rows affected"* ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: unexpected DB2 response — stopping:"
        echo "$RESULT"
        db2 rollback > /dev/null
        RC=1
        break
    fi

    # Extract number of rows deleted from DB2 output ("Number of rows affected : <N> ...")
    NO_OF_ROWS=$(echo "$RESULT" | awk -F ' : ' '{print $2}' | awk '{print $1}')
    NO_OF_ROWS=${NO_OF_ROWS:-0}

    if [[ "$NO_OF_ROWS" -le 0 ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] 0 rows affected — stopping."
        break
    fi

    TOTAL_DELETED=$(( TOTAL_DELETED + NO_OF_ROWS ))
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Iteration $ITERATION DONE: Deleted $NO_OF_ROWS rows | Total deleted: $TOTAL_DELETED / $MAX_DELETE"

    # Commit batch
    db2 commit > /dev/null

    # Optional pause between batches
    if [[ "$WAIT_SECONDS" -gt 0 ]]; then
        echo "Pausing for $WAIT_SECONDS seconds..."
        sleep "$WAIT_SECONDS"
    fi
done

END_TIME=$(date +%s)
ELAPSED=$(( END_TIME - START_TIME ))
if [[ "$ELAPSED" -eq 0 ]]; then ELAPSED=1; fi
RATE=$(( TOTAL_DELETED / ELAPSED ))

echo "=========================================================================================================="
echo "DMAP_ENTRIES table cleanup finished"
echo "  Total entries deleted : $TOTAL_DELETED"
echo "  Total iterations      : $ITERATION"
echo "  Elapsed time          : ${ELAPSED}s (~$RATE rows/sec)"
echo "=========================================================================================================="

db2 disconnect hvdb > /dev/null
db2 terminate > /dev/null

exit "$RC"
