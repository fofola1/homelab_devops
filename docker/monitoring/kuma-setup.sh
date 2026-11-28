#!/bin/sh
# Provision Uptime Kuma: create the SQLite schema, seed monitors, disable login.
set -eu

DATA=/app/data
mkdir -p "$DATA"

# Uptime Kuma 2.x needs db-config.json to skip its database setup wizard.
printf '{"type":"sqlite"}' > "$DATA/db-config.json"

# Start Kuma briefly so knex creates kuma.db and applies migrations.
node /app/server/server.js --port=3001 >/dev/null 2>&1 &
KUMA_PID=$!
until sqlite3 "$DATA/kuma.db" \
    "SELECT name FROM sqlite_master WHERE type='table' AND name='monitor';" 2>/dev/null |
    grep -qx monitor; do
    sleep 1
done
sleep 3
kill "$KUMA_PID" 2>/dev/null || true
wait "$KUMA_PID" 2>/dev/null || true

# Seed monitors + disable auth; render __CLOUD_STORAGE_IP__.
SQL=$(mktemp)
sed "s|__CLOUD_STORAGE_IP__|${CLOUD_STORAGE_IP}|g" /kuma-monitors.sql > "$SQL"
sqlite3 "$DATA/kuma.db" < "$SQL"
rm -f "$SQL"

echo "Uptime Kuma provisioned."
