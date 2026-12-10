#!/bin/sh
# Converges GreptimeDB's databases to the TTLs below on every run: create when missing (also after
# the scratch volume was lost), then set the TTL, so a TTL changed here reaches existing databases.
set -eu
for spec in metrics:7d logs:3d audit:7d; do
  db=${spec%%:*}
  ttl=${spec#*:}
  for sql in "CREATE DATABASE IF NOT EXISTS $db" "ALTER DATABASE $db SET 'ttl'='$ttl'"; do
    # Credentials go through curl's stdin config, not argv, where any process on the node could read them
    printf 'user = "%s:%s"\n' "$GREPTIME_USER" "$GREPTIME_PASSWORD" |
      curl -sS --fail-with-body --max-time 10 -K - --data-urlencode "sql=$sql" "$GREPTIME_URL/v1/sql" >/dev/null
  done
  echo "$db: ttl $ttl"
done
