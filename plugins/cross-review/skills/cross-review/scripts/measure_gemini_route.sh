#!/usr/bin/env bash
# measure_gemini_route.sh — is the gemini-pro ROUTER (model and level by pass and
# diff size) picking sensibly? Compares routes from the runlog.
#
# WHY THIS EXISTS
#
# The routing table in references/reviewer_profiles.json (`gemini-pro.router`)
# shipped 2026-11-14 as a STARTING GUESS: Argon takes the deep first look and
# Hydrogen the cheaper confirmation passes, on nothing firmer than OpenRouter's
# catalog calling Argon the "flagship reasoning model" and Hydrogen the
# "high-efficiency workhorse". Whether that is right is empirical, and "check
# back in two weeks" kept in someone's head is not a mechanism. Same idea as
# measure_codex_effort.sh: re-runnable, reads the rows rounds already write, and
# prints the same comparison every time.
#
# Argon was retired on 2026-12-04 (#251); every route now is Hydrogen at some
# level, and old runlog rows still show argon:high.
#
# median_s, findings/run and CLEAN% are over ok runs only (findings/run over
# the ok runs that recorded a findings_total, with that count beside it). A quota wall ends a
# lap in about 4 s having reviewed nothing; counted in, 196 such laps made
# argon:high read as a 4-second route with 0.13 findings/run (#253). Quota and
# other non-ok laps get their own columns instead.
#
# WHAT IT READS
#
# `reviewers.gemini-pro` in each runlog row, which carries the route the router
# picked (`route`, e.g. argon:high), the rule that fired (`route_reason`), the
# `pass_context`, and the usual status / duration_s / findings_total. Rows with
# no `route` (pre-router runs, or a fallback lap) are not evidence about a
# route and are counted separately.
#
# WHAT IT WILL NOT TELL YOU
#
# Observational, not an experiment: the router assigns by pass and diff size, so
# routes are NOT comparable like-for-like — argon:high sees big first looks and
# hydrogen:medium sees pass-3 confirmations. Compare a route to itself over time,
# or hold pass fixed. findings/run and CLEAN% are proxies for quality, not
# quality. The numbers that are close to direct: timed-out runs and median
# latency (can the route finish inside its timeout budget at all?).
#
# Usage:
#   measure_gemini_route.sh [--since <YYYY-MM-DD>] [--runlog <path>] [--if-due]
#
#   --since   only rows on/after this date. Default: 2026-12-08, the first day
#             with true pass numbers (#260).
#   --runlog  defaults to ~/.claude/skills/cross-review/runlog.jsonl
#   --if-due  silent before the review date (router.review_due in the profile,
#             else REVIEW_DUE below); banner + report after. SKILL.md step 1.5
#             calls it every round so the check arrives on its own.
#
# Exit: 0 report printed · 2 runlog or jq unavailable. Never gates on a result.

set -uo pipefail

ROUTER_LIVE="2026-11-14"
# Until #260 (merged 2026-12-07) every pass read as pass 1, so pass-2+ rounds
# were routed and logged as pass 1. Rows before the fix mislabel their pass;
# the owner chose (2026-12-07) to count only post-fix rows by default.
PASS_KEY_FIXED="2026-12-08"
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
PROFILE="${CROSS_REVIEW_PROFILES_FILE:-$SCRIPT_DIR/../references/reviewer_profiles.json}"

# Written out, not computed: `date -d` and `date -v` disagree across BSD/GNU.
# The profile's router.review_due wins when readable so the date lives next to
# the table it audits; this is the fallback. Overridable so tests can exercise
# the due path. Reviewed: (not yet).
REVIEW_DUE="${CROSS_REVIEW_ROUTE_REVIEW_DUE:-}"
if [[ -z "$REVIEW_DUE" ]] && command -v jq >/dev/null 2>&1 && [[ -f "$PROFILE" ]]; then
  REVIEW_DUE="$(jq -r '.["gemini-pro"].router.review_due // empty' "$PROFILE" 2>/dev/null)"
fi
REVIEW_DUE="${REVIEW_DUE:-2026-11-28}"

since="$PASS_KEY_FIXED"
if_due=0
runlog="${CROSS_REVIEW_RUNLOG:-$HOME/.claude/skills/cross-review/runlog.jsonl}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --since)  [[ $# -ge 2 ]] || { echo "--since needs a date" >&2; exit 2; }; since="$2"; shift 2 ;;
    --runlog) [[ $# -ge 2 ]] || { echo "--runlog needs a path" >&2; exit 2; }; runlog="$2"; shift 2 ;;
    --if-due) if_due=1; shift ;;
    -h|--help) sed -n '2,/^set -uo pipefail/p' "$0" | sed '$d'; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

# ISO dates compare lexicographically.
if [[ "$if_due" == 1 && "$(date +%F)" < "$REVIEW_DUE" ]]; then exit 0; fi

if [[ ! -s "$runlog" ]] || ! command -v jq >/dev/null 2>&1; then
  [[ "$if_due" == 1 ]] && exit 0
  if ! command -v jq >/dev/null 2>&1
    then echo "measure_gemini_route: jq required (brew install jq)" >&2
    else echo "measure_gemini_route: no runlog at $runlog" >&2
  fi
  exit 2
fi

if [[ "$if_due" == 1 ]]; then
  cat <<BANNER
─────────────────────────────────────────────────────────────────────────────
 REVIEW DUE: the gemini-pro model/effort router (model and level by pass
 and diff size) went live $ROUTER_LIVE on a guess, and is now past
 $REVIEW_DUE. The table below is the check. Decide one of: keep the table,
 change a route in reviewer_profiles.json (gemini-pro.router), or add a
 route_timeout_s — then move router.review_due so this stops asking.
─────────────────────────────────────────────────────────────────────────────
BANNER
fi

# The like-for-like band starts at the router's own small-diff threshold.
BIG_LINES=""
command -v jq >/dev/null 2>&1 && [[ -f "$PROFILE" ]] && BIG_LINES="$(jq -r '.["gemini-pro"].router.small_diff_lines // empty' "$PROFILE" 2>/dev/null)"
case "$BIG_LINES" in ''|*[!0-9]*) BIG_LINES=80 ;; esac

# Row by row, so one torn row is counted and reported, never a parse error that
# takes the report (and under --if-due, the round in front of it) down.
jq -cR 'select(test("^\\s*$") | not)
        | ((fromjson? // null) as $r
           | if ($r | type) == "object" then $r else {__unparseable: true} end)' "$runlog" |
jq -rs --arg since "$since" --argjson big "$BIG_LINES" '
  (map(select(.__unparseable == true)) | length) as $unparseable
  | map(select(.__unparseable != true))
  |
  # Pass-1 diff size, or null when the run was not a pass 1 or its size is
  # unknown. The pass is the round number append_runlog.sh records (top-level
  # `pass`); gemini-pro.pass_context defaults to 1 when repeat-pass state is
  # missing, so it is only the fallback (#256). The size is gemini-pro.diff_lines
  # (patch lines, recorded for routed and pinned pass-1 runs alike), else parsed
  # from either pass-1 reason, pass1(lines=N) or pass1_small(lines=N<M), so a
  # lower small_diff_lines still takes in old pass1_small runs. The round
  # diff_size.lines is not used: older rows count it in other units.
  def p1lines:
    ((.pass // .g.pass_context) | tonumber? // null) as $p
    | if $p != null and $p != 1 then null
      elif .g.diff_lines != null then (.g.diff_lines | tonumber? // null)
      else ((.g.route_reason // "") | (capture("^pass1(_small)?\\(lines=(?<n>[0-9]+)") | .n | tonumber)? // null)
      end;
  def med($xs): ($xs | sort) as $s
    | if ($s | length) == 0 then null else $s[(($s | length) / 2 | floor)] end;

  map(select(.reviewers["gemini-pro"] != null and .ts != null and .ts >= $since)
      | {ts, verdict, pass, g: .reviewers["gemini-pro"]})                      as $all
  | ($all | map(select(.g.route != null)))                               as $routed
  | ($all | length - ($routed | length))                                 as $unrouted
  | ($routed | map(.g.route) | unique)                                   as $routes
  | def pad($w): tostring | if length >= $w then . else (" " * ($w - length)) + . end;
    "gemini-pro router — runs since \($since)",
    "",
    "  routed laps: \($routed | length)      without a route (pre-router, skipped, fallback): \($unrouted)",
    (if $unparseable > 0
     then "  skipped \($unparseable) unparseable runlog row(s) — torn or partial appends."
     else empty end),
    "",
    "  route            | laps |  ok  | quota | other | timed_out | median_s | findings/run | CLEAN%",
    "  -----------------+------+------+-------+-------+-----------+----------+--------------+-------",
    ($routes[] as $r
      | ($routed | map(select(.g.route == $r))) as $laps
      | ($laps | length) as $n
      | ($laps | map(select(.g.status == "ok"))) as $ok
      | ($ok | length) as $k
      | ($laps | map(select(.g.status == "quota")) | length) as $q
      | ($ok | map(select(.g.findings_total != null))) as $scored
      | ($scored | length) as $ks
      | ($laps | map(select(.g.status == "timed_out" or .g.timed_out == true)) | length) as $to
      | "  \($r | . + "                 " | .[0:16]) | \($n | pad(4)) | \($k | pad(3))\(if $k < 20 then "*" else " " end) | \($q | pad(5)) | \($n - $k - $q | pad(5)) | \("\($to * 100 / $n | floor)%" | pad(9)) | \(if $k == 0 then "-" else med($ok | map(.g.duration_s // 0)) end | pad(8)) | \(if $ks == 0 then "-" else "\((($scored | map(.g.findings_total) | add) * 100 / $ks | floor) / 100) (\($ks))\(if $ks < 20 then "*" else "" end)" end | pad(12)) | \(if $k == 0 then "-" else "\(($ok | map(select(.verdict == "CLEAN")) | length) * 100 / $k | floor)%" end | pad(6))"),
    "",
    "  like for like: ok pass-1 runs on diffs of \($big)+ lines that ran the model they asked for",
    "  route            |  ok  | median_s | findings/run | CLEAN%",
    "  -----------------+------+----------+--------------+-------",
    ($routed
      | map(select(.g.status == "ok"
                   and .g.model_resolved != null and .g.model_resolved == .g.model
                   and ((p1lines // -1) >= $big)))
      | group_by(.g.route) | .[]
      | . as $ok | ($ok | length) as $k
      | ($ok | map(select(.g.findings_total != null))) as $scored | ($scored | length) as $ks
      | "  \($ok[0].g.route | . + "                 " | .[0:16]) | \($k | pad(3))\(if $k < 20 then "*" else " " end) | \(med($ok | map(.g.duration_s // 0)) | pad(8)) | \(if $ks == 0 then "-" else "\((($scored | map(.g.findings_total) | add) * 100 / $ks | floor) / 100) (\($ks))\(if $ks < 20 then "*" else "" end)" end | pad(12)) | \("\(($ok | map(select(.verdict == "CLEAN")) | length) * 100 / $k | floor)%" | pad(6))"),
    (($routed | map(select(.g.status == "ok" and .g.model_resolved == null and ((p1lines // -1) >= $big))) | length) as $unv
     | if $unv > 0 then "  left out: \($unv) run(s) in the band whose served model was not recorded" else empty end),
    "  Same pass and diff-size band, so these rows compare models, not workloads.",
    "",
    "  by rule that fired (route_reason, pass number stripped):",
    ($routed | group_by(.g.route_reason // "?" | sub("\\([^)]*\\)"; "")) | .[]
      | "    \(.[0].g.route_reason // "?" | sub("\\([^)]*\\)"; "") | . + "                    " | .[0:20]) \(length) run(s)"),
    "",
    "  laps         every routed gemini-pro lap: ok + quota + other (failed, timed_out,",
    "               permission_denied, empty, degenerate, no_verdict). A quota lap ends in seconds having",
    "               reviewed nothing, so it is counted here and kept out of the next three.",
    "  timed_out    share of laps that hit their timeout budget. If a route times out",
    "               on big diffs, add a route_timeout_s entry or demote it.",
    "  median_s     wall time of ok runs; also moves with diff size, so hold pass fixed.",
    "  findings/run over ok runs that recorded a count (that count in brackets); a run",
    "               with no findings_total is missing telemetry, not zero findings. PROXY for review quality. Routes see different work",
    "               (pass, diff size), so do not rank them head to head; look at each over time.",
    "  CLEAN%       share of ok runs whose round verdict was CLEAN.",
    "  *            fewer than 20 ok runs (after findings/run: fewer than 20 with a",
    "               recorded count) — noise, not a signal.",
    "",
    (if ($routed | map(select(.g.status == "ok")) | length) < 20
     then "  NOT ENOUGH DATA YET — fewer than 20 ok runs in total. Re-run later."
     else "  Observational, not an experiment: the router assigns routes by pass and\n  diff size, so the groups differ in more than the model."
     end)
'
rc=$?
if [[ $rc -ne 0 && "$if_due" == 1 ]]; then
  echo "measure_gemini_route: report failed (jq exit $rc); run it without --if-due to see why" >&2
  exit 0
fi
exit "$rc"
