#!/usr/bin/env bash
# budget_diff.sh — fit a unified diff into a line budget by priority, not by
# position.
#
# The text lanes used to cap the diff with `head -n 8000`. git prints files in
# path order, so on a large PR what survived was whatever sorted first:
# `pnpm-lock.yaml` and `docs/` ahead of `src/`. A reviewer could be handed
# 8000 lines of lockfile and none of the code.
#
# This packs WHOLE file sections into the budget in priority order:
#   1. source and everything else
#   2. prose (.md .mdx .txt .rst .adoc)
#   3. generated or low-signal: lockfiles, snapshots, minified files, source
#      maps, SVG
# Inside a tier the files keep git's order. A file that does not fit is left
# out whole and the next one is tried: half a file invites findings about the
# half that is missing. The body of a file the branch deletes is never shown;
# its name is listed. If the first file alone is over the budget, its first
# <cap> lines are shown and the note says so.
#
# The idea is pr-agent's "compression strategy" (language-prioritised,
# additions over deletions, the rest listed by name), on lines, not tokens.
#
# A diff that fits is passed through byte for byte, with an empty note, so
# nothing changes for an ordinary PR (and the cached prompt prefix is the
# same as before).
#
# Usage: budget_diff.sh <cap_lines> [note_file] < full.diff > budgeted.diff
#   note_file  written with a bracketed note naming what was left out; empty
#              when the diff fits.
# Exit: 0 done · 2 bad arguments.
#
# Portability: macOS bash 3.2 + BWK awk, ubuntu bash 5 + mawk/gawk.
set -uo pipefail

cap="${1:-}"
note_file="${2:-}"
case "$cap" in
  ''|*[!0-9]*) echo "usage: budget_diff.sh <cap_lines> [note_file] < diff" >&2; exit 2 ;;
esac
[[ "$cap" -gt 0 ]] || { echo "budget_diff.sh: cap must be at least 1" >&2; exit 2; }
if [[ -n "$note_file" ]]; then
  : >"$note_file" || exit 2
fi

# How many file names a list in the note may carry before "and N more".
NOTE_LIST_MAX=40

awk -v cap="$cap" -v note_file="$note_file" -v list_max="$NOTE_LIST_MAX" '
function tier_of(path,   p) {
  p = tolower(path)
  if (p ~ /(^|\/)(pnpm-lock\.yaml|package-lock\.json|npm-shrinkwrap\.json|go\.sum|bun\.lockb?)$/) return 3
  if (p ~ /\.lock$/ || p ~ /\.snap$/ || p ~ /(^|\/)__snapshots__\// ) return 3
  if (p ~ /\.min\.(js|css)$/ || p ~ /\.map$/ || p ~ /\.svg$/) return 3
  if (p ~ /\.(md|mdx|txt|rst|adoc)$/) return 2
  return 1
}
function name_of(header,   p) {
  p = header
  sub(/^diff --git /, "", p)
  sub(/^.* "?b\//, "", p)     # greedy: the last " b/" starts the new path
  sub(/"$/, "", p)
  return p
}
function add(list, count, item) {
  if (count <= list_max) return (list == "" ? item : list ", " item)
  return list
}
function more(list, count) {
  if (count > list_max) return list ", and " (count - list_max) " more"
  return list
}
{
  n++
  line[n] = $0
  if ($0 ~ /^diff --git /) {
    s++
    start[s] = n
    name[s] = name_of($0)
  } else if (s == 0) {
    # text before any file header: keep it as a section of its own
    s = 1
    start[1] = 1
    name[1] = "(preamble)"
  }
  if ($0 ~ /^deleted file mode /) deleted[s] = 1
}
END {
  if (n <= cap) {
    for (i = 1; i <= n; i++) print line[i]
    exit 0
  }
  for (k = 1; k <= s; k++) {
    stop[k] = (k < s ? start[k + 1] - 1 : n)
    len[k] = stop[k] - start[k] + 1
    tier[k] = tier_of(name[k])
  }
  used = 0
  shown = 0
  for (t = 1; t <= 3; t++) {
    for (k = 1; k <= s; k++) {
      if (tier[k] != t || deleted[k]) continue
      if (first == 0) first = k
      if (used + len[k] <= cap) {
        for (i = start[k]; i <= stop[k]; i++) print line[i]
        used += len[k]
        show[k] = 1
        shown++
      }
    }
  }
  cut = ""
  if (shown == 0 && first > 0) {
    # nothing fits whole: show the head of the first file by priority
    for (i = start[first]; i < start[first] + cap; i++) print line[i]
    show[first] = 1
    cut = name[first] " (first " cap " of " len[first] " lines)"
  }
  if (note_file == "") exit 0
  omitted = ""; n_omitted = 0; gone = ""; n_gone = 0
  for (t = 1; t <= 3; t++) {
    for (k = 1; k <= s; k++) {
      if (tier[k] != t) continue
      if (deleted[k]) {
        if (t == 1) { n_gone++; gone = add(gone, n_gone, name[k]) }
      } else if (!show[k]) {
        n_omitted++
        omitted = add(omitted, n_omitted, name[k] " (" len[k] " lines)")
      }
    }
  }
  # deleted files of the lower tiers, after the source ones
  for (t = 2; t <= 3; t++)
    for (k = 1; k <= s; k++)
      if (tier[k] == t && deleted[k]) { n_gone++; gone = add(gone, n_gone, name[k]) }
  note = "[WARNING: the diff is " n " lines, over the " cap "-line cap. It was packed by priority (source first, then prose, then lockfiles, snapshots and generated files) with each file shown whole or not at all. Your review will be INCOMPLETE. Note this limitation in your findings."
  if (cut != "") note = note "\nCut short: " cut "."
  if (n_omitted > 0) note = note "\nChanged but not shown: " more(omitted, n_omitted) "."
  if (n_gone > 0) note = note "\nDeleted on this branch (body not shown): " more(gone, n_gone) "."
  note = note "]"
  print note > note_file
}
'
