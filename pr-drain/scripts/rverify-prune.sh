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
#    re-creates the folder, so its age starts there. The age is read again
#    right before removal, so a name reused in between is left alone.
# Removal runs in <image> as root, because a run can leave root-owned files.
set -u -o pipefail
base=$1 image=$2 minutes=$3
[ -d "$base" ] || exit 0
case "$minutes" in '' | *[!0-9]* | ?????????*) echo "rverify-prune: bad age '$minutes'" >&2; exit 2 ;; esac

mounted=$(docker ps -q | xargs -r docker inspect -f '{{range .Mounts}}{{println .Source}}{{end}}') ||
  { echo "rverify-prune: cannot list running containers; nothing removed" >&2; exit 1; }
in_use() {
  local m
  while IFS= read -r m; do
    case "$m" in "$base/$1" | "$base/$1"/*) return 0 ;; esac
  done <<< "$mounted"
  return 1
}

old=()
while IFS= read -r -d '' dir; do
  name=${dir##*/}
  in_use "$name" || old+=("$name")
done < <(find "$base" -mindepth 1 -maxdepth 1 -type d -mmin +"$minutes" -print0)

[ "${#old[@]}" = 0 ] && { echo "rverify-prune: nothing to remove"; exit 0; }
# Each folder's age is read again just before it goes: a run that reused the
# name since the find above has re-created it, so it is new and stays.
docker run --rm -v "$base:/b" "$image" sh -c 'cd /b || exit 1; m=$0; for n; do
  [ -n "$(find "./$n" -maxdepth 0 -mmin +"$m")" ] && { rm -rf -- "./$n" || exit 1; }; done; exit 0' "$minutes" "${old[@]}" ||
  { echo "rverify-prune: removal failed" >&2; exit 1; }
echo "rverify-prune: checked ${#old[@]} old folder(s): ${old[*]}"
