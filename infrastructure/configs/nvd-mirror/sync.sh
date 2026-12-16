#!/bin/sh
# Copies NVD's CVE JSON 2.0 feeds into the nvd-mirror bucket: the same files vulnix downloads
# (nvdcve-2.0-<name>.json.gz for "modified" and the last six years), verified against NVD's .meta.
# Flux post-build substitution runs on this tree: plain $var only, never the braced form.
set -eu

nvd=https://nvd.nist.gov/feeds/json/cve/2.0
bucket=rustfs:nvd-mirror
work=/tmp/nvd
mkdir -p "$work"

year=$(date -u +%Y)
feeds="modified"
for offset in 5 4 3 2 1 0; do
  feeds="$feeds $((year - offset))"
done

for name in $feeds; do
  base="nvdcve-2.0-$name"
  wget -q -T 60 -O "$work/$base.meta" "$nvd/$base.meta"
  # Skip a feed whose .meta matches the one already mirrored: the uplink is slow and the yearly
  # feeds are large. The .meta is uploaded last, so a matching one means its .json.gz is complete.
  if rclone cat "$bucket/$base.meta" 2>/dev/null | cmp -s - "$work/$base.meta"; then
    echo "$base: unchanged"
    continue
  fi
  wget -q -T 60 -O "$work/$base.json.gz" "$nvd/$base.json.gz"
  # NVD's sha256 covers the uncompressed JSON, not the .gz.
  want=$(sed -n 's/^sha256:\([0-9A-Fa-f]*\).*/\1/p' "$work/$base.meta" | tr 'A-F' 'a-f')
  got=$(gunzip -c "$work/$base.json.gz" | sha256sum | cut -d' ' -f1)
  if [ -z "$want" ] || [ "$want" != "$got" ]; then
    # Usually NVD regenerating the feed between the two downloads: the restart retries.
    echo "$base: sha256 mismatch (meta $want, got $got)" >&2
    exit 1
  fi
  rclone copyto "$work/$base.json.gz" "$bucket/$base.json.gz"
  rclone copyto "$work/$base.meta" "$bucket/$base.meta"
  rm -f "$work/$base.json.gz"
  echo "$base: mirrored"
done

# Heartbeat, uploaded on every successful run even when no feed changed: its upload time tells the
# scans the mirror is alive. The feeds' own upload times can't, because NVD sometimes stops
# regenerating them for days (December 2026), and then "unchanged" is the correct result.
date -u +%Y-%m-%dT%H:%M:%SZ > "$work/synced"
rclone copyto "$work/synced" "$bucket/synced"
echo "synced"
