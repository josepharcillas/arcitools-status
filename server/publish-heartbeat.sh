#!/usr/bin/env bash
# Publishes when a job on the server last succeeded, for a check.sh freshness target (max-age column).
#
#   publish-heartbeat.sh <ok-file> <published-file>
#
# <ok-file> is the file the job touches on success (e.g. /var/lib/sulit-backup/offsite-last-ok). Writes
# its modification time, as Unix seconds, to <published-file>, which a web server serves publicly. Run
# it from cron every 10 minutes or so: check.sh judges the age, so if this script stops running, the
# published time stops moving and the check goes down once it is older than max-age.
#
# If <ok-file> is missing, empty or can't be read, it deletes <published-file> (the check then gets a
# 404 and is down at once) and exits 1. The published file holds only the time: never the job's output.
# Exit codes: 0 published, 1 ok-file unreadable, 2 bad arguments or the published file can't be written.
set -uo pipefail

if [ $# -ne 2 ]; then
  echo "usage: publish-heartbeat.sh <ok-file> <published-file>" >&2
  exit 2
fi
src=$1 dest=$2

if [ ! -f "$src" ] || [ ! -s "$src" ] || ! head -c 1 -- "$src" >/dev/null 2>&1 ||
  ! stamp=$(stat -c %Y -- "$src" 2>/dev/null) || [[ ! $stamp =~ ^[0-9]+$ ]]; then
  echo "publish-heartbeat.sh: $src is missing, empty or unreadable; removing $dest" >&2
  rm -f -- "$dest"
  exit 1
fi

# Write beside the target, then rename, so the web server never serves a half-written file. 0644: the
# web server in its container reads it as another user.
tmp=$(mktemp "$dest.XXXXXX") || exit 2
if ! { echo "$stamp" >"$tmp" && chmod 644 "$tmp" && mv -f -- "$tmp" "$dest"; }; then
  rm -f -- "$tmp"
  echo "publish-heartbeat.sh: could not write $dest" >&2
  exit 2
fi
