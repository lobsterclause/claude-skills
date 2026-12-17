#!/bin/bash
# rverify-prune.sh <base> <image> <minutes>
#
# Runs ON the homelab box (remote-verify.sh pipes it to `bash -s`). Removes
# verify folders under <base> that a cut-off run left behind.
#
# remote-verify.sh deletes its own folder when a run ends, but only if the
# local script is still alive to ask. A session that ends, or an ssh session
# that drops, leaves the folder (about 3 GB of repo and node_modules) on the
# box. On 2026-12-17 firebird had 55 of them, its CI disk hit 100% and jobs
# failed with "disk was full".
#
# A folder is removed only when both hold:
#  - no running container mounts it. A verify's container mounts its folder
#    for the whole run, however long it takes, so a live run is never touched.
#  - it is older than <minutes>. That covers the only unmounted part of a live
#    run: setup and shipping the tree, before the container starts. Setup
#    re-creates the folder, so its age starts there.
# The whole prune holds a lock on <base>, which remote-verify.sh's setup also
# takes around its rm and mkdir. So a run cannot re-create a folder between
# the age check and the removal; once it has, the folder is new and stays.
# Removal runs in <image> as root, because a run can leave root-owned files.
set -u -o pipefail
base=$1 image=$2 minutes=$3
[ -d "$base" ] || exit 0
command -v flock >/dev/null || { echo "rverify-prune: no flock on this box; nothing removed" >&2; exit 1; }
# The lock is on <base> itself, not a file in it, so taking it needs no free
# space: a full disk is when the prune matters most.
if ! { exec 9< "$base" && flock 9; }; then echo "rverify-prune: cannot lock $base" >&2; exit 1; fi
case "$minutes" in '' | *[!0-9]* | ?????????* | 0*) echo "rverify-prune: bad age '$minutes'" >&2; exit 2 ;; esac

mounted=$(docker ps -q | xargs -r docker inspect -f '{{range .Mounts}}{{println .Source}}{{end}}') ||
  { echo "rverify-prune: cannot list running containers; nothing removed" >&2; exit 1; }
in_use() {
  local m
  while IFS= read -r m; do
    case "$m" in "$base/$1" | "$base/$1"/*) return 0 ;; esac
  done <<< "$mounted"
  return 1
}

# The listing goes to a file first, so a find that fails stops the prune
# instead of reading as an empty list.
list=$(mktemp) || exit 1
trap 'rm -f "$list"' EXIT
find "$base" -mindepth 1 -maxdepth 1 -type d -mmin +"$minutes" -print0 > "$list" ||
  { echo "rverify-prune: cannot list $base; nothing removed" >&2; exit 1; }
old=()
while IFS= read -r -d '' dir; do
  name=${dir##*/}
  in_use "$name" || old+=("$name")
done < "$list"

[ "${#old[@]}" = 0 ] && { echo "rverify-prune: nothing to remove"; exit 0; }
docker run --rm -v "$base:/b" "$image" sh -c 'cd /b && rm -rf -- "$@"' sh "${old[@]}" ||
  { echo "rverify-prune: removal failed" >&2; exit 1; }
echo "rverify-prune: removed ${#old[@]}: ${old[*]}"
