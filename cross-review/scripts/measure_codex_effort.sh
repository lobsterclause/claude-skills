#!/usr/bin/env bash
# measure_codex_effort.sh — did changing codex's reasoning effort by pass
# actually buy anything, and did it cost anything? (2026-09-01 to 2026-11-21 the
# ladder stepped effort down on later passes; since 2026-11-22 it escalates to
# high after a pass that found a Critical/High. See REVIEW_DUE below.)
#
# WHY THIS EXISTS AS A SCRIPT
#
# The effort ladder (SKILL.md, "Re-review loop") shipped 2026-08-29 on a
# projection, not a measurement: August's 1,426 review runs all inherited
# `model_reasoning_effort = "xhigh"` from ~/.codex/config.toml, 90 of them fell
# through to metered OpenRouter on `account_limit`, and repeat-pass cost is what
# took codex out of the fleet for five days on 2026-08-22. Whether `high` on
# pass 2 and `medium` on pass 3+ moves that is an empirical question, and
# "check back in a week" kept in someone's head is not a mechanism. This is the
# mechanism: re-runnable, reads the runlog the rounds already write, and prints
# the same comparison every time so two runs of it are comparable.
#
# WHAT IT WILL NOT TELL YOU
#
# This is observational, not an experiment — the before and after windows differ
# in more than the effort setting (different PRs, different diff sizes, a
# reviewer roster that rotates). Treat a difference as a prompt to look, not as
# an effect size. In particular:
#
#   - `findings/run` and the CLEAN rate are PROXIES for review quality, not
#     review quality. A drop in findings on pass 3+ is ambiguous on its own:
#     it is the intended outcome (less redundant re-confirmation) and the
#     feared one (the pass stopped looking) wearing the same clothes. If it
#     drops, read the actual pass-3 reports before concluding either way.
#   - `duration` is a proxy for effort spent, and it also moves with diff size.
#
# The one number here that is close to a direct measurement is the
# `account_limit` fallback rate: that is the quota wall the ladder exists to
# stop hitting.
#
# Usage:
#   measure_codex_effort.sh [--since <YYYY-MM-DD>] [--runlog <path>] [--if-due]
#
#   --since   the cutover — rows on/after it are "after", earlier ones
#             "before". Defaults to ESCALATION_LIVE (2026-11-22), when the
#             escalate-on-findings ladder replaced the step-down one. Use
#             --since 2026-09-01 (LADDER_LIVE) to re-run the step-down review.
#   --runlog  defaults to ~/.claude/skills/cross-review/runlog.jsonl
#   --if-due  print nothing before the review date, the banner and the report
#             on or after it. This is the hook: SKILL.md step 1.5 calls it on
#             every round, so the week-later check arrives on its own instead
#             of depending on someone remembering. Silent in the common case,
#             like the rest of that step.
#
# Exit: 0 report printed · 2 the runlog or jq is unavailable.
#       It never exits non-zero on an unfavourable result — this reports, it
#       does not gate. Nothing here is an invariant that CI could hold.

set -uo pipefail

# WRITTEN vs LIVE are different dates, and only the second one is a cutover.
# The ladder was written 2026-08-29 and merged the same day, but it did nothing
# in production until 2026-09-01: cross-review runs on a detached worktree, and
# the guard it reads its pass number from could not build a state key there, so
# every pass answered 1 and drew default effort. #172 and #173 fixed that and
# the installed skill was moved onto master on 2026-09-01. Rounds between those
# dates ran the ladder's code and none of its behaviour.
#
# So the cutover is the live date. Using the write date would have put five days
# of unchanged rounds in the "after" bucket and diluted whatever effect exists
# toward zero -- the measurement reporting no effect because it measured the
# wrong days, which is the failure this whole mechanism exists to avoid.
LADDER_WRITTEN="2026-08-29"
LADDER_LIVE="2026-09-01"
# The escalate-on-findings ladder replaced the step-down one on this date. It is
# the default cutover now, so the 2026-12-22 review compares the two policies
# instead of folding step-down runs into the "after" window. --since overrides.
ESCALATION_LIVE="2026-11-22"
# ...but until #260 (merged 2026-12-07) the pass number came from a key built on
# the per-pass worktree name, so every pass read as pass 1 and escalation never
# fired: 11-22..12-07 is the step-down-free "medium everywhere" baseline, and
# real escalation starts the next day. The owner chose (2026-12-07) to count
# only post-fix rows, so that is the default cutover. --since overrides.
PASS_KEY_FIXED="2026-12-08"

# A week of real rounds after the LIVE date. Written out rather than computed
# because `date -d` and `date -v` disagree across BSD and GNU, and a date this
# script gets wrong is a check that silently never fires.
# Overridable ONLY so the tests can exercise the due path — a check first
# exercised on the day it fires is a check nobody has ever seen work.
# Reviewed 2026-09-09 (351 after-runs vs 1545 before): KEPT. acct_limit fell
# 4%→1% (pass 1), 6%→0% (pass 2), 9%→0% (pass 3+); findings/run rose on every
# pass (0.52→1.07, 0.46→0.66, 0.65→0.72) and pass-3+ CLEAN% fell 43%→33%, so
# the "stopped looking" shape did not appear. Median wall time rose, which is
# consistent with the after window's larger split-tooling diffs, not with less
# effort. Second look a month on, when the pass-1 cell has settled.
# Reviewed 2026-10-18 (1102 after-runs): KEPT. acct_limit is 0% on every pass.
# The aggregate pass-3+ row did take the suspicious shape (findings/run 0.65→
# 0.57, CLEAN% 43%→49%), but it is project mix, not effort: aperture-trading
# joined after 09-09 and codex finds little there on ANY pass (64% zero-finding
# runs even on pass 1, which the ladder does not touch). Held to one project
# (kindred-mama-ai, codex status ok), pass-3+ findings/run ROSE 0.42→0.77 and
# codex zero-finding runs fell 78%→54%. CLEAN% rose on every project, but it is
# the round's verdict, not codex's. Split by project before reading this table
# again. If the next look agrees, delete the --if-due call in SKILL.md.
# Reviewed 2026-11-22 (359 codex runs since 09-01): REPLACED. The owner set the
# config to medium on 2026-11-14, so the step-down ladder ran medium on every
# pass and did nothing. Findings/run was 0.75 (pass 1), 0.61 (pass 2), 0.73
# (pass 3+): late passes still find about as much as the first. The owner chose
# "escalate on findings": pass 2+ runs at high when the previous pass found a
# Critical/High that survived scoring, otherwise at the config level, and never
# steps down (effort_source "escalated_on_findings" in codex.meta.json). Next
# look: run with --since 2026-11-22 and compare escalated passes with inherited
# ones -- does `high` find more on a pass that follows a Critical/High?
# Reviewed 2026-12-24: KEPT by the owner. On pass 2+, 27 escalated runs averaged
# 1.77 findings and 233 runs at the config level 1.21; no run hit the account
# limit. Next look in six months.
REVIEW_DUE="${CROSS_REVIEW_EFFORT_REVIEW_DUE:-2027-06-24}"

since="$PASS_KEY_FIXED"
if_due=0
runlog="${CROSS_REVIEW_RUNLOG:-$HOME/.claude/skills/cross-review/runlog.jsonl}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --since)  [[ $# -ge 2 ]] || { echo "--since needs a date" >&2; exit 2; }; since="$2"; shift 2 ;;
    --runlog) [[ $# -ge 2 ]] || { echo "--runlog needs a path" >&2; exit 2; }; runlog="$2"; shift 2 ;;
    --if-due) if_due=1; shift ;;
    -h|--help) sed -n '2,55p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

# ISO dates compare lexicographically, so no date arithmetic is needed here
# either. Not yet due: say nothing and get out of the round's way.
if [[ "$if_due" == 1 && "$(date +%F)" < "$REVIEW_DUE" ]]; then exit 0; fi

# One precondition check, not two: an earlier `command -v jq || exit 2` here
# would fire before the --if-due escape below and turn a missing jq into a
# failure in front of every round.
if [[ ! -s "$runlog" ]] || ! command -v jq >/dev/null 2>&1; then
  # --if-due runs ahead of real rounds and must never be what stops one.
  [[ "$if_due" == 1 ]] && exit 0
  if ! command -v jq >/dev/null 2>&1
    then echo "measure_codex_effort: jq required (brew install jq)" >&2
    else echo "measure_codex_effort: no runlog at $runlog" >&2
  fi
  exit 2
fi

if [[ "$if_due" == 1 ]]; then
  cat <<BANNER
─────────────────────────────────────────────────────────────────────────────
 REVIEW DUE: the codex effort ladder has escalated on findings since
 $ESCALATION_LIVE. The default windows are $LADDER_LIVE..$ESCALATION_LIVE (the
 step-down ladder) and $ESCALATION_LIVE..now; the table header shows the actual
 windows. It is now past $REVIEW_DUE. The numbers below are the check.
 Decide one of: keep it, change the escalation rule, or revert — then update
 REVIEW_DUE in this script (or delete the --if-due call in SKILL.md step 1.5)
 so this stops asking.
─────────────────────────────────────────────────────────────────────────────
BANNER
fi

# Parse row by row, not with a bare slurp: one torn row (two concurrent appends
# spliced together, 2026-10-08) used to be a parse error that took down the
# whole report and, under --if-due, the round in front of it. A line that is
# not a JSON object is not evidence either way — it is marked, counted, and
# reported, never silently dropped. Blank lines — including whitespace-only
# and a CRLF's lone "\r" — are not rows.
#
# ISO-8601 Z timestamps sort lexicographically, so a plain string compare is
# the whole date filter. Rows without a codex entry are not evidence either way.
# The "before" window starts at LADDER_LIVE whenever the cutover is later than
# it: August's pre-ladder xhigh runs are neither policy and would skew the
# baseline. (codex, cross-review of claude-skills PR #228, pass 2.)
before_from=""
[[ "$since" > "$LADDER_LIVE" ]] && before_from="$LADDER_LIVE"
jq -cR 'select(test("^\\s*$") | not)
        | ((fromjson? // null) as $r
           | if ($r | type) == "object" then $r else {__unparseable: true} end)' "$runlog" |
jq -rs --arg since "$since" --arg before_from "$before_from" '
  (map(select(.__unparseable == true)) | length) as $unparseable
  | map(select(.__unparseable != true))
  |
  def med($xs): ($xs | sort) as $s
    | if ($s | length) == 0 then null
      else $s[(($s | length) / 2 | floor)] end;

  def bucket($p): if $p >= 3 then "3+" else ($p | tostring) end;

  def stats($rows):
    ($rows | length) as $n
    | if $n == 0 then {n: 0} else
      ($rows | map(select(.c.fallback.reason == "account_limit")) | length) as $al
      | {
          n: $n,
          account_limit: $al,
          account_limit_pct: (($al * 100 / $n) | floor),
          median_duration_s: med($rows | map(.c.duration_s // 0)),
          findings_per_run: (($rows | map(.c.findings_total // 0) | add) * 100 / $n | floor / 100),
          clean_pct: ((($rows | map(select(.verdict == "CLEAN")) | length) * 100 / $n) | floor),
          # The effort each run ACTUALLY ran at (codex.meta.json `effort`,
          # recorded since 2026-11-14). Older rows never recorded it:
          # "unrecorded", not a guess. This is what exposes a ladder that has
          # drifted from what the config intends (the 2026-11-14 inversion).
          efforts: ($rows | map(.c.effort // "unrecorded") | group_by(.) | map("\(.[0]) x\(length)") | join(", "))
        }
      end;

  # A seat the round skipped is a runlog placeholder, not a codex run.
  # (codex, cross-review of claude-skills PR #228, pass 3.)
  map(select(.reviewers.codex != null and .ts != null
             and (.reviewers.codex.status // "") != "skipped")
      | {ts, verdict, pass: (.pass // 1), c: .reviewers.codex}
      # A fallback row means the primary lane never ran, so its duration and
      # findings describe OpenRouter, not codex. Kept for the quota count,
      # excluded from the effort proxies below.
      | . + {fell_back: (.c.fallback.used == true)})                as $all
  | ($all | map(select(.ts < $since and .ts >= $before_from)))     as $before
  | ($all | map(select(.ts >= $since)))                             as $after
  | {
      since: $since,
      before: {window: "\(if $before_from == "" then "runlog start" else $before_from end) .. \($since)", total: ($before | length)},
      after:  {window: "\($since) .. now",          total: ($after  | length)},
      by_pass: ( ["1","2","3+"] | map(. as $b | {
          key: $b,
          value: {
            before: stats($before | map(select(bucket(.pass) == $b))),
            after:  stats($after  | map(select(bucket(.pass) == $b)))
          }
        }) | from_entries ),
      # Repeat passes in the after window split by WHY they ran at their level,
      # so escalated passes can be compared with inherited ones directly.
      by_source: ( $after | map(select(.pass >= 2 and .fell_back != true))
        | group_by(.c.effort_source // "unrecorded")
        | map({source: (.[0].c.effort_source // "unrecorded"),
               n: length,
               findings_per_run: ((map(.c.findings_total // 0) | add) * 100 / length | floor / 100),
               clean_pct: ((map(select(.verdict == "CLEAN")) | length) * 100 / length | floor)}) )
    }
  |
  "codex reasoning-effort ladder — before/after \(.since)",
  "",
  "  before: \(.before.total) codex runs (\(.before.window))      after: \(.after.total) codex runs (\(.after.window))",
  (if $unparseable > 0
   then "  skipped \($unparseable) unparseable runlog row(s) — torn or partial appends,\n  not counted in either window."
   else empty end),
  "",
  (
  "  pass | window |    n  | acct_limit  | median_s | findings/run | CLEAN%",
  "  -----+--------+------+-------------+----------+--------------+-------",
    (.by_pass | to_entries[] | .key as $p | .value |
      ( ["before", .before], ["after", .after] )
      | . as [$w, $s]
      | if $s.n == 0
        then "  \($p | . + "    " | .[0:4]) | \($w | . + "      " | .[0:6]) |    0*|          — |        — |            — |      —"
        else "  \($p | . + "    " | .[0:4]) | \($w | . + "      " | .[0:6]) | \($s.n | tostring | "    \(.)" | .[-4:])\(if $s.n < 20 then "*" else " " end)| \($s.account_limit_pct | tostring | "          \(.)%" | .[-11:]) | \($s.median_duration_s | tostring | "        \(.)" | .[-8:]) | \($s.findings_per_run | tostring | "            \(.)" | .[-12:]) | \($s.clean_pct | tostring | "     \(.)%" | .[-6:])"
        end
    )
  ),
  "",
  "  effort actually run, after window (codex.meta.json `effort`; \"unrecorded\" = row predates the field):",
  (.by_pass | to_entries[] | "    pass \(.key): \(.value.after.efforts // "—")"),
  "  Since 2026-11-22 pass 2+ runs at high only after a Critical/High pass",
  "  (escalated_on_findings); any other pass above the config level is a bug.",
  "",
  "  after window, pass 2+, by effort_source (override = a pinned level):",
  (if (.by_source | length) == 0 then "    —"
   else (.by_source[] | "    \(.source): n=\(.n)  findings/run=\(.findings_per_run)  CLEAN=\(.clean_pct)%") end),
  "",
  "  acct_limit   % of codex runs that hit the quota wall and fell through to",
  "               metered OpenRouter. This is the number the ladder targets.",
  "  median_s     wall time per run. A PROXY for effort — also moves with diff size.",
  "  findings/run PROXY for review quality. On pass 3+ a drop is ambiguous: it is",
  "               both the intended effect (less redundant re-confirmation) and the",
  "               feared one (the pass stopped looking). Read the reports to tell.",
  "  CLEAN%       share of rounds that found nothing. Rising on pass 3+ alongside",
  "               falling findings/run is the shape to be suspicious of.",
  "",
  "  *            fewer than 20 runs in that cell — noise, not a signal. Read",
  "               nothing into a starred row; wait for it to fill.",
  "",
  (if ([.by_pass | to_entries[] | .value.after.n] | map(select(. >= 20)) | length) == 0
   then "  NO USABLE AFTER-DATA YET — every after cell is thin. Re-run this once a\n  week of real rounds has accumulated."
   else "  Observational, not an experiment: the windows differ in more than the\n  effort setting. Treat a difference as a reason to look, not as an effect size."
   end),
  "",
  "  CHECK THE CUTOVER BEFORE BELIEVING ANY OF THIS. --since must be the date",
  "  the ladder actually started running on the machine doing the reviews, not",
  "  the date the code was written. Any round that ran after the cutover but",
  "  before the change landed is a pre-ladder round wearing an after label, and",
  "  it will make the after rows look like whatever else was happening that day."
'
rc=$?
# --if-due runs ahead of real rounds and must never be what stops one — not
# even when the report itself breaks in a way nobody has seen yet.
if [[ $rc -ne 0 && "$if_due" == 1 ]]; then
  echo "measure_codex_effort: report failed (jq exit $rc); run it without --if-due to see why" >&2
  exit 0
fi
exit "$rc"
