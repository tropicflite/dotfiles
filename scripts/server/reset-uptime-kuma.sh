#!/usr/bin/env bash
# Wipes ALL Uptime Kuma history (heartbeats + minutely/hourly/daily stats) for
# every monitor. Monitor config is kept. Irreversible except from a backup.
#
# 2026-12-02: run without meaning to right before a reboot, losing history back
# to July (restored from the 01:00 docker-state copy). It now asks first, refuses
# to run non-interactively, and keeps a copy of the DB before deleting anything.
set -euo pipefail

DB="/home/matt/docker/uptime-kuma/kuma.db"
CONTAINER="uptime-kuma"
SAFETY_COPY="/home/matt/docker/uptime-kuma/kuma.db.pre-reset-$(date +%Y%m%d-%H%M%S)"

if [ ! -t 0 ]; then
    echo "Refusing to run without a terminal: this deletes all Uptime Kuma history." >&2
    exit 1
fi

beats=$(sudo sqlite3 -readonly "$DB" "SELECT count(*) || ' heartbeats since ' || IFNULL(min(time),'(none)') FROM heartbeat;")
echo "This deletes ALL Uptime Kuma history for every monitor: $beats."
echo "Monitors themselves are kept. A copy of the DB will be saved to:"
echo "  $SAFETY_COPY"
read -r -p "Type 'reset' to continue, anything else to cancel: " answer
if [ "$answer" != "reset" ]; then
    echo "Cancelled. Nothing changed."
    exit 0
fi

echo "Stopping $CONTAINER..."
docker stop "$CONTAINER"

echo "Saving safety copy..."
sudo sqlite3 "$DB" "PRAGMA wal_checkpoint(TRUNCATE);" >/dev/null
sudo cp -a "$DB" "$SAFETY_COPY"

echo "Clearing heartbeat and stats..."
sudo sqlite3 "$DB" "DELETE FROM heartbeat; DELETE FROM stat_hourly; DELETE FROM stat_daily; DELETE FROM stat_minutely;"

echo "Starting $CONTAINER..."
docker start "$CONTAINER"

echo "Done. To undo: stop $CONTAINER, copy $SAFETY_COPY back over $DB, start it."
echo "Delete the safety copy once you're sure: it is the size of the full DB."
