#!/usr/bin/env bash
# test_measure_gemini_route.sh — fixture test for scripts/measure_gemini_route.sh:
# the per-route arithmetic (quota and failed laps counted apart from ok runs, #253), the --if-due banner gate (silent before the review
# date, banner after), and never failing a round.
#
# Run:  bash tests/test_measure_gemini_route.sh   ·   Exit: 0 all green, 1 any failure.
set -uo pipefail
SKILL="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
M="$SKILL/scripts/measure_gemini_route.sh"
PASS=0; FAIL=0
ok()  { echo "  ok   $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL $1"; FAIL=$((FAIL + 1)); }
command -v jq >/dev/null 2>&1 || { echo "  skip measure_gemini_route (jq unavailable)"; exit 0; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
RL="$TMP/runlog.jsonl"

# row <ts> <verdict> <route|-> <reason> <status> <duration> <findings>
row() {
  local r='null'; [[ "$3" != "-" ]] && r="\"$3\""
  printf '{"ts":"%s","verdict":"%s","reviewers":{"gemini-pro":{"route":%s,"route_reason":"%s","status":"%s","duration_s":%s,"findings_total":%s}}}\n' \
    "$1" "$2" "$r" "$4" "$5" "$6" "$7" >>"$RL"
}
# hydrogen:xhigh: 20 ok runs (median 100, 2 findings each, 5 CLEAN = 25%),
# 4 timeouts (900 s, no findings) and 25 quota walls (4 s, no findings).
# The quota laps outnumber the ok runs on purpose: counted in, they would pull
# the median to 4 and findings/run to 0.81, which is the misreading #253 found.
for i in $(seq 1 20); do
  v=FIXES_APPLIED; [[ $i -le 5 ]] && v=CLEAN
  row "2026-11-2${i:0:1}T00:00:00Z" "$v" hydrogen:xhigh "pass1(lines=$i)" ok 100 2
done
for i in 1 2 3 4; do row "2026-11-27T00:00:0${i}Z" FIXES_APPLIED hydrogen:xhigh "pass1(lines=$i)" timed_out 900 0; done
for i in $(seq 10 34); do row "2026-11-28T00:00:${i}Z" CLEAN hydrogen:xhigh "pass1(lines=$i)" quota 4 0; done
# One failed lap, so "other" (5) differs from timed_out (4).
row "2026-11-27T00:00:09Z" FIXES_APPLIED hydrogen:xhigh "pass1(lines=9)" failed 30 0
# 3 thin hydrogen:medium runs and one pre-router (no route) run, plus a row before --since.
for i in 1 2 3; do row "2026-11-25T00:00:0${i}Z" CLEAN hydrogen:medium "pass3_plus(pass=3)" ok 40 0; done
# An ok run with no findings_total is missing telemetry, not zero findings.
row "2026-11-25T00:00:04Z" CLEAN hydrogen:medium "pass3_plus(pass=3)" ok 40 null
row "2026-11-26T00:00:00Z" CLEAN - "" ok 10 1
# A route that only ever hit quota has no ok runs to measure.
for i in 1 2; do row "2026-11-29T00:00:0${i}Z" CLEAN hydrogen:low "override" quota 4 0; done
row "2026-10-01T00:00:00Z" CLEAN hydrogen:xhigh "pass1(lines=1)" ok 10 9
printf 'not json at all\n' >>"$RL"

OUT="$(bash "$M" --runlog "$RL" --since 2026-11-01 2>&1)"; rc=$?
[[ $rc -eq 0 ]] && ok "exits 0 on a readable runlog" || bad "rc=$rc"
grep -Eq 'hydrogen:xhigh +\| +50 \| +20 +\| +25 \| +5 \| +8% \| +100 \| +2 \(20\) \| +25%' <<<"$OUT" && ok "hydrogen:xhigh row: 50 laps = 20 ok + 25 quota + 5 other, 8% timed out; median, findings/run and CLEAN% over ok runs only" || bad "hydrogen:xhigh row wrong: $OUT"
grep -Eq 'hydrogen:medium +\| +4 \| +4\*' <<<"$OUT" && ok "a thin cell is starred" || bad "no star on the thin cell"
grep -Eq 'hydrogen:medium .*\| +0 \(3\)\* \|' <<<"$OUT" && ok "findings/run skips ok runs with no findings_total and shows the sample" || bad "unrecorded findings counted: $OUT"
grep -q "NOT ENOUGH DATA" <<<"$OUT" && bad "footer warns with 24 ok runs" || ok "no data warning with 20+ ok runs"
grep -q "routed laps: 56 .* 1" <<<"$OUT" && ok "unrouted rows are counted apart, pre---since rows excluded" || bad "routed/unrouted counts: $OUT"
grep -Eq 'hydrogen:low +\| +2 \| +0\* \| +2 \| +0 \| +0% \| +- \| +- \| +-' <<<"$OUT" && ok "a route with no ok runs prints - for what it cannot measure" || bad "quota-only route row wrong: $OUT"
grep -q "unparseable" <<<"$OUT" && ok "a torn row is reported, not fatal" || bad "torn row not reported"
grep -q "pass1" <<<"$OUT" && ok "groups by the rule that fired" || bad "no rule grouping"

# Counts of 1,000+ keep every digit.
BIG="$TMP/big.jsonl"; : >"$BIG"
for i in $(seq 1 1000); do printf '{"ts":"2026-11-20T00:00:00Z","verdict":"CLEAN","reviewers":{"gemini-pro":{"route":"hydrogen:high","status":"ok","duration_s":5,"findings_total":1}}}\n' >>"$BIG"; done
grep -Eq 'hydrogen:high +\| +1000 \| +1000 ' <<<"$(bash "$M" --runlog "$BIG" --since 2026-11-01 2>&1)" && ok "1000 ok runs print as 1000, not 000" || bad "wide count truncated"
# 20+ ok runs but only one recorded findings count: the findings cell is starred.
SP="$TMP/sparse.jsonl"; : >"$SP"
for i in $(seq 1 21); do f=null; [[ $i -eq 1 ]] && f=8; printf '{"ts":"2026-11-20T00:00:00Z","verdict":"CLEAN","reviewers":{"gemini-pro":{"route":"hydrogen:xhigh","status":"ok","duration_s":5,"findings_total":%s}}}\n' "$f" >>"$SP"; done
grep -Eq 'hydrogen:xhigh +\| +21 \| +21  .*\| +8 \(1\)\* \|' <<<"$(bash "$M" --runlog "$SP" --since 2026-11-01 2>&1)" && ok "a findings average over fewer than 20 recorded counts is starred" || bad "sparse findings not starred"
# Like for like: only ok pass-1 laps on diffs at or over the router's
# small_diff_lines (80 in the live profile) land in the band table.
LL="$TMP/band.jsonl"; : >"$LL"
# lrow rows carry matching model telemetry (model == model_resolved).
lrow() { printf '{"ts":"2026-11-20T00:00:00Z","verdict":"%s","reviewers":{"gemini-pro":{"route":"%s","route_reason":"%s","model":"m","model_resolved":"m","status":"%s","duration_s":%s,"findings_total":%s}}}\n' "$@" >>"$LL"; }
lrow CLEAN neon:xhigh "pass1(lines=649)" ok 500 3
lrow FIXES_APPLIED neon:xhigh "pass1(lines=120)" ok 300 5
lrow CLEAN hydrogen:xhigh "pass1(lines=200)+unlisted_fallback" ok 250 2
lrow CLEAN hydrogen:xhigh "pass1_small(lines=10<80)" ok 50 0
lrow CLEAN hydrogen:xhigh "pass1(lines=300)" quota 4 0
lrow CLEAN hydrogen:high "pass2" ok 100 1
lrow CLEAN hydrogen:xhigh "pass1_small(lines=70<60)" ok 999 9
# agy served another model than the one asked for: not evidence about neon.
printf '{"ts":"2026-11-20T00:00:00Z","verdict":"CLEAN","reviewers":{"gemini-pro":{"route":"neon:xhigh","route_reason":"pass1(lines=500)","model":"Gemini 4 Neon (XHigh)","model_resolved":"Gemini 3.8 Flash","status":"ok","duration_s":20,"findings_total":0}}}\n' >>"$LL"
# Recorded pass_context/diff_lines win over the reason text.
printf '{"ts":"2026-11-20T00:00:00Z","verdict":"CLEAN","reviewers":{"gemini-pro":{"route":"hydrogen:medium","route_reason":"override","model":"m","model_resolved":"m","pass_context":1,"diff_lines":400,"status":"ok","duration_s":70,"findings_total":1}}}\n' >>"$LL"
# A pinned pass 1 records diff_lines in the same unit as a routed one (#256).
printf '{"ts":"2026-11-20T00:00:00Z","verdict":"CLEAN","pass":1,"reviewers":{"gemini-pro":{"route":"hydrogen:low","route_reason":"override","model":"m","model_resolved":"m","pass_context":1,"diff_lines":300,"status":"ok","duration_s":33,"findings_total":1}}}\n' >>"$LL"
# The round diff_size.lines has other units in older rows: it places nothing.
printf '{"ts":"2026-11-20T00:00:00Z","verdict":"CLEAN","pass":1,"diff_size":{"lines":900},"reviewers":{"gemini-pro":{"route":"carbon:high","route_reason":"override","model":"m","model_resolved":"m","pass_context":1,"status":"ok","duration_s":44,"findings_total":1}}}\n' >>"$LL"
# Logged as round 2 although pass_context defaulted to 1 and the reason says pass1: not a pass 1 (#256).
printf '{"ts":"2026-11-20T00:00:00Z","verdict":"CLEAN","pass":2,"reviewers":{"gemini-pro":{"route":"neon:xhigh","route_reason":"pass1(lines=700)","model":"m","model_resolved":"m","pass_context":1,"diff_lines":700,"status":"ok","duration_s":11,"findings_total":7}}}\n' >>"$LL"
# No model_resolved: not confirmed, counted apart.
printf '{"ts":"2026-11-20T00:00:00Z","verdict":"CLEAN","reviewers":{"gemini-pro":{"route":"neon:xhigh","route_reason":"pass1(lines=500)+unlisted_no_alternative","model":"Gemini 4 Neon (XHigh)","status":"ok","duration_s":20,"findings_total":0}}}\n' >>"$LL"
BAND="$(bash "$M" --runlog "$LL" --since 2026-11-01 2>&1 | sed -n '/like for like/,/compare models/p')"
grep -Eq 'neon:xhigh +\| +2\* \| +500 \| +4 \(2\)\* \| +50%' <<<"$BAND" && ok "band table: neon:xhigh over its two big pass-1 runs" || bad "band neon row: $BAND"
grep -Eq 'hydrogen:xhigh +\| +1\* \| +250 \| +2 \(1\)\*' <<<"$BAND" && ok "band table keeps a fallback pass-1 run, drops small-diff and quota laps" || bad "band hydrogen row: $BAND"
grep -q 'hydrogen:high' <<<"$BAND" && bad "a pass-2 run leaked into the band" || ok "pass-2 runs stay out of the band"
grep -Eq 'hydrogen:low +\| +1\* \| +33 ' <<<"$BAND" && ok "a pinned pass 1 is sized from its own diff_lines" || bad "pinned run missing: $BAND"
grep -q 'carbon:high' <<<"$BAND" && bad "a run sized only by diff_size.lines entered the band" || ok "diff_size.lines (unknown units) places nothing"
grep -q "left out: 1 run(s)" <<<"$BAND" && ok "an unconfirmed model is counted apart, not credited to the route" || bad "unverified run not separated: $BAND"
grep -Eq 'hydrogen:medium +\| +1\* \| +70 ' <<<"$BAND" && ok "recorded pass_context/diff_lines place a run in the band" || bad "recorded fields not used: $BAND"
jq '.["gemini-pro"].router.small_diff_lines = 60' "$SKILL/references/reviewer_profiles.json" >"$TMP/p60.json"
BAND60="$(CROSS_REVIEW_PROFILES_FILE="$TMP/p60.json" bash "$M" --runlog "$LL" --since 2026-11-01 2>&1 | sed -n '/like for like/,/compare models/p')"
grep -Eq 'hydrogen:xhigh +\| +2\* ' <<<"$BAND60" && ok "a lower threshold takes in old pass1_small runs at or over it" || bad "pass1_small not parsed: $BAND60"
# Mostly quota walls: 25 routed laps but only 5 ok runs is still not enough data.
QL="$TMP/quota.jsonl"; : >"$QL"
for i in $(seq 1 5); do printf '{"ts":"2026-11-20T00:00:00Z","verdict":"CLEAN","reviewers":{"gemini-pro":{"route":"hydrogen:xhigh","status":"ok","duration_s":5,"findings_total":1}}}\n' >>"$QL"; done
for i in $(seq 1 20); do printf '{"ts":"2026-11-20T00:00:00Z","verdict":"CLEAN","reviewers":{"gemini-pro":{"route":"hydrogen:xhigh","status":"quota","duration_s":4,"findings_total":0}}}\n' >>"$QL"; done
grep -q "NOT ENOUGH DATA" <<<"$(bash "$M" --runlog "$QL" --since 2026-11-01 2>&1)" && ok "quota laps do not count toward enough data" || bad "footer counted quota laps"
H="$(bash "$M" --help)"
grep -q -- '--if-due' <<<"$H" && grep -q '^# Exit:' <<<"$H" && ok "--help shows usage and exit codes" || bad "--help cut short"

echo "── --if-due ──"
OUT="$(CROSS_REVIEW_ROUTE_REVIEW_DUE=2099-01-01 bash "$M" --runlog "$RL" --if-due 2>&1)"; rc=$?
[[ $rc -eq 0 && -z "$OUT" ]] && ok "silent before the review date" || bad "not silent before due (rc=$rc out=${OUT:0:80})"
OUT="$(CROSS_REVIEW_ROUTE_REVIEW_DUE=2000-01-01 bash "$M" --runlog "$RL" --since 2026-11-01 --if-due 2>&1)"; rc=$?
[[ $rc -eq 0 ]] && grep -q "REVIEW DUE" <<<"$OUT" && grep -q "hydrogen:xhigh" <<<"$OUT" && ok "banner + report once due" || bad "no banner after due"
OUT="$(bash "$M" --runlog "$TMP/missing" --if-due 2>&1)"; rc=$?
[[ $rc -eq 0 && -z "$OUT" ]] && ok "--if-due with no runlog never stops a round" || bad "if-due failed on a missing runlog (rc=$rc)"
bash "$M" --runlog "$TMP/missing" >/dev/null 2>&1; [[ $? -eq 2 ]] && ok "without --if-due a missing runlog is exit 2" || bad "missing runlog rc"
# The profile's own review date drives the gate when no override is set.
OUT="$(bash "$M" --runlog "$RL" --if-due 2>&1)"
due="$(jq -r '.["gemini-pro"].router.review_due' "$SKILL/references/reviewer_profiles.json")"
if [[ "$(date +%F)" < "$due" ]]; then [[ -z "$OUT" ]] && ok "profile review_due ($due) gates the banner" || bad "banner before profile review_due"
else grep -q "REVIEW DUE" <<<"$OUT" && ok "past profile review_due ($due): banner" || bad "no banner past review_due"; fi

echo; echo "══ $PASS passed, $FAIL failed ══"
[[ "$FAIL" -eq 0 ]]
