#!/bin/bash
# rverify-gate.sh <base> <image> <hold-name> <max-load>
#
# Runs ON the homelab box (remote-verify.sh pipes it to `bash -s`). One look at
# whether the box is quiet: 1-minute load below <max-load> and no rv-*
# container running.
#
# If quiet, it starts <hold-name>, an idle rv-* container, before letting go of
# the lock on <base>. A verify takes a while to ship its tree before its own
# container exists; without the hold, two runs waiting for the same box would
# both see it go quiet and both start. The hold ends by itself after
# HOLD_SECONDS, so a run whose local script died cannot block the box for long.
#
# Exit 0 = quiet and held, 75 = busy (stdout says why), anything else = the box
# could not be judged.
set -u -o pipefail
base=$1 image=$2 hold=$3 max=$4
HOLD_SECONDS=900
mkdir -p "$base" || exit 1
exec 9< "$base" || { echo "cannot open $base" >&2; exit 1; }
# Another run's prune or setup may hold the lock for a while: that is busy.
flock -w 60 -E 75 9; rc=$?
case "$rc" in
  0) ;;
  75) echo "another run holds the lock on $base"; exit 75 ;;
  *) echo "cannot lock $base" >&2; exit 1 ;;
esac

names=$(docker ps --format '{{.Names}}') || { echo "cannot list running containers" >&2; exit 1; }
others=$(printf '%s\n' "$names" | awk '/^rv-/ { printf "%s%s", sep, $0; sep = " " }')
load=$(awk '{ print $1 }' "${LOADAVG_FILE:-/proc/loadavg}") && [ -n "$load" ] ||
  { echo "cannot read the load" >&2; exit 1; }

why=""
awk -v l="$load" -v m="$max" 'BEGIN { exit !(l < m) }' || why="load $load, needs below $max"
[ -z "$others" ] || why="${why:+$why; }running: $others"
[ -z "$why" ] || { echo "$why"; exit 75; }

# 9<&-: the container must not inherit the lock.
docker run -d --rm --network none --name "$hold" "$image" sleep "$HOLD_SECONDS" < /dev/null > /dev/null 9<&- ||
  { echo "cannot start $hold" >&2; exit 1; }
echo "load $load"
