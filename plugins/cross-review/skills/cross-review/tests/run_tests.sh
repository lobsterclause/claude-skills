#!/usr/bin/env bash
# run_tests.sh — offline fixture tests for the cross-review scripts.
#
# NO network, NO reviewer CLIs, NO tokens: reviewer binaries are PATH shims,
# the runlog is a fixture via $CROSS_REVIEW_RUNLOG, and git repos are created
# in a temp dir. Every case pins a behavior a real review round flagged (or
# falsified) on PR #18 — see the [pin: ...] tags.
#
# Run:  bash tests/run_tests.sh          (from the skill root or anywhere)
# Exit: 0 all green, 1 any failure.
#
# Portability: macOS bash 3.2 + ubuntu bash 5; needs jq, git, and a coreutils
# timeout (gtimeout on macOS via brew).

set -uo pipefail
# The OpenRouter-lane blocks below drive run_reviewers.sh against a single-shot
# curl shim. Pin the tool arm off so those runs never consult the LIVE ledger
# (tool_policy.sh reads runlog.jsonl next to the scripts when no fixture is
# set): a learned `read` decision would send tool calls the shim cannot serve.
# Bit 2026-08-27 when a learner fix flipped live glm from off to read and the
# cost-accounting block went red. The tool suites unset this themselves.
export CROSS_REVIEW_TOOL_MODE=off

SKILL_DIR="$(cd "$(dirname "$0")/.." && pwd)"
S="$SKILL_DIR/scripts"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# The repeat-pass guard keeps its records under the skill's own state/ unless
# told otherwise. Point it at this run's temp dir: a fixture round must not
# write into the live state, and a record left by another test (same fixture
# repo name and branch, different history) makes the guard refuse this one.
export CROSS_REVIEW_STATE_DIR="$T/state"

PASS=0
FAIL=0
ok()  { echo "  ok   $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL $1"; FAIL=$((FAIL + 1)); }
# assert <description> <actual> <expected>
assert_eq() {
  if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (got: '$2' want: '$3')"; fi
}
assert_contains() {
  if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1 (no '$3' in output)"; fi
}

# ── PATH shims: fake reviewer binaries so availability checks pass and the
# kimi tests run hermetically. Fake agy prints a models list instantly.
mkdir -p "$T/bin"
printf '#!/bin/sh\ncat >/dev/null 2>&1 || true\nprintf "shim review: no findings\\n"\n' >"$T/bin/kimi"
printf '#!/bin/sh\nprintf "shim\\n"\n' >"$T/bin/codex"
printf '#!/bin/sh\nif [ "$1" = "models" ]; then printf "Gemini 3.5 Flash (High)\\nGemini Hydrogen (XHigh)\\n"; fi\n' >"$T/bin/agy"
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"
export OPENROUTER_API_KEY="sk-or-test-shim"   # lights the OR pool; never called
export MOONSHOT_API_KEY="sk-ms-test-shim"     # lights the kimi27 seat; never called
export ZAI_API_KEY="sk-zai-test-shim"         # lights glm-coding; never called

# ── Fleet flags: this suite runs the LEGACY fleet on purpose ────────────────
# Every case below was written against the pre-2026-09-07 fleet — kimi as the
# second fixed baseline, the OpenRouter pool as the rotation draw — and that
# fleet is still fully supported, it is simply no longer the default (see
# scripts/lib_flags.sh). Pinning the flags here keeps ~40 cases testing the
# machinery they were written for instead of being rewritten into assertions
# about an empty pool.
#
# The NEW defaults (glm-coding baseline, OpenRouter off) are covered by
# tests/test_flags.sh, which sets its own flags per case and is picked up by
# the standalone-test discovery at the bottom of this file. Do not "simplify"
# by deleting this block: without the flags the selector cases assert the old
# fleet against the new one and fail for the wrong reason.
# The flags live in legacy_fleet_env.sh so the standalone tests that need them
# can set the same ones when run on their own.
. "$SKILL_DIR/tests/legacy_fleet_env.sh"
# Sandbox HOME: the selector caches `agy models` output under
# $HOME/.cross-review/cache with a 6h TTL — running tests against the real
# HOME would poison real roster draws with the shim's list (codex P2, PR #19).
export HOME="$T/home"
mkdir -p "$HOME"

# ── Fixture runlog ────────────────────────────────────────────────────────────
# codex: 2 ok runs, findings 3+1=4, convergent 1, dropped 0 → score 74
#   (0.45*1.0 + 0.35*0.25 + 0.20*1.0 = 0.7375 → 74); p50 of [100,200] → 200
# kimi: 1 ok, no findings data → telemetry-only: 100*1.0*0.75 = 75
# gemini-pro: ok,failed,failed,quota → reliability 1/4 → 18.75 → 19; quota=1
# nemotron: absent → rookie prior 50
FIXLOG="$T/runlog.jsonl"
cat >"$FIXLOG" <<'EOF'
{"ts":"2026-07-01T01:00:00Z","reviewers":{"codex":{"status":"ok","exit_code":0,"duration_s":100,"output_bytes":10,"timeout_budget_s":300,"findings_total":3,"findings_convergent":1,"findings_dropped":0},"kimi":{"status":"ok","exit_code":0,"duration_s":40,"output_bytes":10,"timeout_budget_s":600},"gemini-pro":{"status":"ok","exit_code":0,"duration_s":50,"output_bytes":10,"timeout_budget_s":900}}}
{"ts":"2026-07-01T02:00:00Z","reviewers":{"codex":{"status":"ok","exit_code":0,"duration_s":200,"output_bytes":10,"timeout_budget_s":300,"findings_total":1,"findings_convergent":0,"findings_dropped":0},"gemini-pro":{"status":"failed","exit_code":2,"duration_s":20,"output_bytes":0,"timeout_budget_s":900}}}
{"ts":"2026-07-01T03:00:00Z","reviewers":{"gemini-pro":{"status":"failed","exit_code":1,"duration_s":30,"output_bytes":0,"timeout_budget_s":900}}}
{"ts":"2026-07-01T04:00:00Z","reviewers":{"gemini-pro":{"status":"quota","exit_code":3,"duration_s":6,"output_bytes":0,"timeout_budget_s":900,"failure_kind":"quota_exhausted"}}}
EOF

echo "── leaderboard.sh (fixture scoring) ──"
LB="$(CROSS_REVIEW_RUNLOG="$FIXLOG" bash "$S/leaderboard.sh" --mode json)"
assert_eq "codex blended score (reliability+signal+survival)" \
  "$(jq -r '.[] | select(.reviewer=="codex") | .score' <<<"$LB")" "74"
assert_eq "codex p50 from sorted durations" \
  "$(jq -r '.[] | select(.reviewer=="codex") | .p50_duration_s' <<<"$LB")" "200"
assert_eq "kimi telemetry-only discount (rel×0.75)" \
  "$(jq -r '.[] | select(.reviewer=="kimi") | .score' <<<"$LB")" "75"
assert_eq "gemini-pro reliability with quota+failed runs" \
  "$(jq -r '.[] | select(.reviewer=="gemini-pro") | .score' <<<"$LB")" "19"
assert_eq "gemini-pro quota count" \
  "$(jq -r '.[] | select(.reviewer=="gemini-pro") | .quota' <<<"$LB")" "1"
assert_eq "never-run reviewer gets rookie prior" \
  "$(jq -r '.[] | select(.reviewer=="nemotron") | .score' <<<"$LB")" "50"
assert_eq "rookie flag set" \
  "$(jq -r '.[] | select(.reviewer=="nemotron") | .rookie' <<<"$LB")" "true"

echo "── leaderboard.sh (zero-findings loophole: decaying telemetry-only prior) ──"
# [pin: 2026-08-03, verified live — kat had 9/9 ok runs, p50 4s, ZERO findings
# data ever, and scored 75 (reliability×0.75), ranking ABOVE kimi (score 65,
# 39 runs, 22 real findings). The flat 0.75 discount was meant as a soft prior
# for UNDER-OBSERVED reviewers to get drawn and earn real data — not a
# permanent haven for sustained non-engagement. A reviewer that reliably
# returns nothing in 4s must not outrank one that actually finds bugs.]
KATLOG="$T/kat-runlog.jsonl"
cat >"$KATLOG" <<'EOF'
{"ts":"2026-07-25T01:00:00Z","reviewers":{"kat":{"status":"ok","exit_code":0,"duration_s":3,"output_bytes":40,"timeout_budget_s":300}}}
{"ts":"2026-07-25T02:00:00Z","reviewers":{"kat":{"status":"ok","exit_code":0,"duration_s":4,"output_bytes":40,"timeout_budget_s":300}}}
{"ts":"2026-07-25T03:00:00Z","reviewers":{"kat":{"status":"ok","exit_code":0,"duration_s":4,"output_bytes":40,"timeout_budget_s":300}}}
{"ts":"2026-07-25T04:00:00Z","reviewers":{"kat":{"status":"ok","exit_code":0,"duration_s":4,"output_bytes":40,"timeout_budget_s":300}}}
{"ts":"2026-07-25T05:00:00Z","reviewers":{"kat":{"status":"ok","exit_code":0,"duration_s":5,"output_bytes":40,"timeout_budget_s":300}}}
{"ts":"2026-07-25T06:00:00Z","reviewers":{"kat":{"status":"ok","exit_code":0,"duration_s":3,"output_bytes":40,"timeout_budget_s":300}}}
{"ts":"2026-07-25T07:00:00Z","reviewers":{"kat":{"status":"ok","exit_code":0,"duration_s":4,"output_bytes":40,"timeout_budget_s":300}}}
{"ts":"2026-07-25T08:00:00Z","reviewers":{"kat":{"status":"ok","exit_code":0,"duration_s":5,"output_bytes":40,"timeout_budget_s":300}}}
{"ts":"2026-07-25T09:00:00Z","reviewers":{"kat":{"status":"ok","exit_code":0,"duration_s":4,"output_bytes":40,"timeout_budget_s":300}}}
EOF
KATLB="$(CROSS_REVIEW_RUNLOG="$KATLOG" bash "$S/leaderboard.sh" --mode json)"
assert_eq "T1 setup: kat-shaped reviewer has 9/9 ok attempts" \
  "$(jq -r '.[] | select(.reviewer=="kat") | .attempts' <<<"$KATLB")" "9"
assert_eq "T1 setup: kat-shaped reviewer p50 matches real shape (4s)" \
  "$(jq -r '.[] | select(.reviewer=="kat") | .p50_duration_s' <<<"$KATLB")" "4"
KATSCORE="$(jq -r '.[] | select(.reviewer=="kat") | .score' <<<"$KATLB")"
if [[ "$KATSCORE" =~ ^-?[0-9]+$ ]] && [[ "$KATSCORE" -lt 50 ]]; then
  ok "T1: >=8 ok runs with zero findings data ever scores below rookie prior 50 (got $KATSCORE)"
else
  bad "T1: >=8 ok runs with zero findings data ever scores below rookie prior 50 (got: '$KATSCORE' want: <50)"
fi

# T2: a genuine under-observed rookie (<=3 ok runs, no findings data) must
# keep the soft prior — new seats earning their first few runs must not be
# nuked by the decay meant for sustained non-engagement.
ROOKIELOG="$T/rookie-runlog.jsonl"
cat >"$ROOKIELOG" <<'EOF'
{"ts":"2026-07-25T01:00:00Z","reviewers":{"spark":{"status":"ok","exit_code":0,"duration_s":30,"output_bytes":40,"timeout_budget_s":300}}}
{"ts":"2026-07-25T02:00:00Z","reviewers":{"spark":{"status":"ok","exit_code":0,"duration_s":32,"output_bytes":40,"timeout_budget_s":300}}}
{"ts":"2026-07-25T03:00:00Z","reviewers":{"spark":{"status":"ok","exit_code":0,"duration_s":31,"output_bytes":40,"timeout_budget_s":300}}}
EOF
ROOKIELB="$(CROSS_REVIEW_RUNLOG="$ROOKIELOG" bash "$S/leaderboard.sh" --mode json)"
assert_eq "T2: under-observed rookie (<=3 ok runs, no findings) keeps rel×0.75" \
  "$(jq -r '.[] | select(.reviewer=="spark") | .score' <<<"$ROOKIELB")" "75"

echo "── append_runlog.sh (status classification + enrichment) ──"
# [pin: fugu pass-1 High FALSIFIED — missing meta must be skipped, not failed]
RUN="$T/run1"; mkdir -p "$RUN/raw"
printf '{"exit_code": 0, "duration_s": 60, "timed_out": false, "output_bytes": 500, "attempt": 1, "timeout_budget_s": 300}\n' >"$RUN/raw/codex.meta.json"
printf '{"exit_code": 3, "duration_s": 6, "timed_out": false, "output_bytes": 0, "attempt": 1, "timeout_budget_s": 600, "model": "Gemini 3.5 Flash (High)", "cli": "agy", "failure_kind": "quota_exhausted", "quota_resets_in": "41h"}\n' >"$RUN/raw/antigravity.meta.json"
cat >"$RUN/findings.json" <<'EOF'
{"findings":[
 {"id":"f1","file":"a.sh","line":1,"claim":"x","sources":["codex","glm"],"factcheck":{"verdict":"keep"}},
 {"id":"f2","file":"a.sh","line":2,"claim":"y","sources":["codex"],"factcheck":{"verdict":"drop","reason":"r"}},
 {"id":"f3","file":"a.sh","line":3,"claim":"z","sources":["antigravity","gemini-pro"],"factcheck":{"verdict":"keep"}}
]}
EOF
TESTLOG="$T/out-runlog.jsonl"
CROSS_REVIEW_RUNLOG="$TESTLOG" bash "$S/append_runlog.sh" \
  --run-dir "$RUN" --project test --base main --pr - --pass 1 \
  --verdict CLEAN --convergent 1 --top "-" --findings "$RUN/findings.json" >/dev/null 2>&1
ENTRY="$(tail -1 "$TESTLOG")"
assert_eq "missing meta → skipped (fugu falsification pinned)" \
  "$(jq -r '.reviewers.kimi.status' <<<"$ENTRY")" "skipped"
assert_eq "quota failure_kind → status quota" \
  "$(jq -r '.reviewers.antigravity.status' <<<"$ENTRY")" "quota"
assert_eq "enrichment: codex findings_total" \
  "$(jq -r '.reviewers.codex.findings_total' <<<"$ENTRY")" "2"
assert_eq "enrichment: cross-provider convergence (codex+glm)" \
  "$(jq -r '.reviewers.codex.findings_convergent' <<<"$ENTRY")" "1"
assert_eq "enrichment: factcheck drop counted" \
  "$(jq -r '.reviewers.codex.findings_dropped' <<<"$ENTRY")" "1"
assert_eq "same-provider agreement NOT convergent (agy laps)" \
  "$(jq -r '.reviewers.antigravity.findings_convergent' <<<"$ENTRY")" "0"

echo "── append_runlog.sh (reasonless-drop evidence gate) ──"
# [pin: falsification evidence is binding — a drop without factcheck.reason
# must reject the append, not silently starve the leaderboard]
cat >"$T/bad-findings.json" <<'EOF'
{"findings":[
 {"id":"g1","file":"a.sh","line":1,"claim":"x","sources":["codex"],"factcheck":{"verdict":"drop","reason":""}},
 {"id":"g2","file":"a.sh","line":2,"claim":"y","sources":["kimi"],"factcheck":{"verdict":"drop"}}
]}
EOF
GATELOG="$T/gate-runlog.jsonl"
CROSS_REVIEW_RUNLOG="$GATELOG" bash "$S/append_runlog.sh" \
  --run-dir "$RUN" --project test --base main --pr - --pass 1 \
  --verdict CLEAN --convergent 0 --top "-" --findings "$T/bad-findings.json" >/dev/null 2>"$T/gate.err"
rc=$?
assert_eq "reasonless drops reject with exit 2" "$rc" "2"
assert_contains "gate names the offending findings" "$(cat "$T/gate.err")" "g1, g2"
[ ! -s "$GATELOG" ] && ok "nothing appended on gate rejection" || bad "runlog written despite gate rejection"
cat >"$T/nonstring-findings.json" <<'EOF'
{"findings":[
 {"id":"g4","file":"a.sh","line":4,"claim":"w","sources":["glm"],"factcheck":{"verdict":"drop","reason":{"oops":"object"}}}
]}
EOF
CROSS_REVIEW_RUNLOG="$GATELOG" bash "$S/append_runlog.sh" \
  --run-dir "$RUN" --project test --base main --pr - --pass 1 \
  --verdict CLEAN --convergent 0 --top "-" --findings "$T/nonstring-findings.json" >/dev/null 2>&1
assert_eq "non-string reason counts as reasonless (exit 2)" "$?" "2"
printf 'not json\n' >"$T/garbage-findings.json"
CROSS_REVIEW_RUNLOG="$GATELOG" bash "$S/append_runlog.sh" \
  --run-dir "$RUN" --project test --base main --pr - --pass 1 \
  --verdict CLEAN --convergent 0 --top "-" --findings "$T/garbage-findings.json" >/dev/null 2>&1
assert_eq "malformed findings JSON rejects (exit 2)" "$?" "2"
cat >"$T/good-findings.json" <<'EOF'
{"findings":[
 {"id":"g3","file":"a.sh","line":3,"claim":"z","sources":["codex"],"factcheck":{"verdict":"drop","reason":"falsified: coreutils timeout -k exits 137; call sites treat 124||137 as timed_out"}}
]}
EOF
CROSS_REVIEW_RUNLOG="$GATELOG" bash "$S/append_runlog.sh" \
  --run-dir "$RUN" --project test --base main --pr - --pass 1 \
  --verdict CLEAN --convergent 0 --top "-" --findings "$T/good-findings.json" >/dev/null 2>&1
assert_eq "evidenced drop appends fine" "$?" "0"
assert_eq "gated entry landed in runlog" "$(wc -l <"$GATELOG" | tr -d ' ')" "1"

echo "── append_runlog.sh (--roster-decision / --run-id) ──"
cat >"$T/roster_decision.json" <<'EOF'
{"roster":"codex,kimi,glm","baselines":["codex","kimi"],"selected":["glm"],"seed":42,"candidates":[{"reviewer":"glm","score":67,"weight":10.5,"selected":true}],"policy_version":"weighted-draw-v1"}
EOF
RDLOG="$T/rd-runlog.jsonl"
CROSS_REVIEW_RUNLOG="$RDLOG" bash "$S/append_runlog.sh" \
  --run-dir "$RUN" --project test --base main --pr - --pass 1 \
  --verdict CLEAN --convergent 0 --top "-" >/dev/null 2>&1
BASELINE_ENTRY="$(jq -Sc 'del(.ts)' "$RDLOG")"
: >"$RDLOG"
CROSS_REVIEW_RUNLOG="$RDLOG" bash "$S/append_runlog.sh" \
  --run-dir "$RUN" --project test --base main --pr - --pass 1 \
  --verdict CLEAN --convergent 0 --top "-" \
  --run-id run-test-xyz --roster-decision "$T/roster_decision.json" >/dev/null 2>&1
WITH_ENTRY="$(tail -1 "$RDLOG")"
assert_eq "run_id attached" "$(jq -r '.run_id' <<<"$WITH_ENTRY")" "run-test-xyz"
assert_eq "roster_decision attached verbatim" \
  "$(jq -Sc '.roster_decision' <<<"$WITH_ENTRY")" "$(jq -Sc . "$T/roster_decision.json")"
assert_eq "omitting both flags reproduces today's entry byte-for-byte" \
  "$BASELINE_ENTRY" "$(jq -Sc 'del(.ts, .run_id, .roster_decision)' <<<"$WITH_ENTRY")"
: >"$RDLOG"
printf 'not json\n' >"$T/bad-roster-decision.json"
CROSS_REVIEW_RUNLOG="$RDLOG" bash "$S/append_runlog.sh" \
  --run-dir "$RUN" --project test --base main --pr - --pass 1 \
  --verdict CLEAN --convergent 0 --top "-" \
  --roster-decision "$T/bad-roster-decision.json" >/dev/null 2>"$T/rd.err"
assert_eq "garbage roster-decision file still appends (exit 0)" "$?" "0"
assert_eq "garbage roster-decision omits the key" "$(jq 'has("roster_decision")' "$RDLOG")" "false"
assert_contains "garbage roster-decision warns to stderr" "$(cat "$T/rd.err")" "unreadable or invalid JSON"

echo "── select_roster.sh (determinism, floor, --fast fallback) ──"
# select_roster.sh doesn't read CROSS_REVIEW_RUNLOG itself — it shells out to
# leaderboard.sh, which inherits the exported var and reads the fixture. The
# --fast test below proves the plumbing: its filter only triggers on the
# fixture's p50 values. (minimax flagged this as broken on PR #19; it isn't.)
R1="$(CROSS_REVIEW_RUNLOG="$FIXLOG" bash "$S/select_roster.sh" --seed 99 2>/dev/null)"
R2="$(CROSS_REVIEW_RUNLOG="$FIXLOG" bash "$S/select_roster.sh" --seed 99 2>/dev/null)"
assert_eq "seeded draw is deterministic" "$R1" "$R2"
assert_contains "baseline codex always on" "$R1" "codex"
assert_contains "baseline kimi always on" "$R1" "kimi"
N_R1="$(awk -F',' '{print NF}' <<<"$R1")"
if [[ "$N_R1" -ge 3 ]]; then ok "roster ≥3 ($N_R1)"; else bad "roster <3 ($R1)"; fi
# [pin: kimi+deepseek pass-3 convergent + codex pass-4 P2 — --fast over-filter
# must redraw unfiltered and keep the floor]
SLOWLOG="$T/slow-runlog.jsonl"
jq -nc '{ts:"2026-07-01T05:00:00Z", reviewers: (
  ["antigravity","gemini-pro","glm","deepseek","mimo","minimax","qwen","devstral","laguna","kat","north","nemotron","spark","seed","grok","longcat","inkling","kimi27","kimi3"]
  | map({key: ., value: {status:"ok", exit_code:0, duration_s:5000, output_bytes:10, timeout_budget_s:600}}) | from_entries)}' >"$SLOWLOG"
FAST_ERR="$T/fast.err"
RF="$(CROSS_REVIEW_RUNLOG="$SLOWLOG" bash "$S/select_roster.sh" --seed 7 --fast 2>"$FAST_ERR")"
N_RF="$(awk -F',' '{print NF}' <<<"$RF")"
if [[ "$N_RF" -ge 3 ]]; then ok "--fast over-filter keeps ≥3 roster via fallback ($RF)"; else bad "--fast shipped sub-floor roster ($RF)"; fi
assert_contains "--fast fallback announces the redraw" "$(cat "$FAST_ERR")" "redrawing without the speed filter"

echo "── select_roster.sh --json (candidates array, policy_version) ──"
RJ="$(CROSS_REVIEW_RUNLOG="$FIXLOG" bash "$S/select_roster.sh" --seed 99 --json 2>/dev/null)"
assert_eq "roster in --json matches plain-mode roster (same seed+fixture)" \
  "$(jq -r '.roster' <<<"$RJ")" "$R1"
assert_eq "policy_version stamped" "$(jq -r '.policy_version' <<<"$RJ")" "weighted-draw-v1"
N_CAND="$(jq '.candidates | length' <<<"$RJ")"
if [[ "$N_CAND" -gt 0 ]]; then ok "candidates array populated ($N_CAND)"; else bad "candidates array empty"; fi
assert_eq "every candidate has a weight field" \
  "$(jq '[.candidates[] | has("weight")] | all' <<<"$RJ")" "true"
assert_eq "candidates.selected=true count matches .selected array length" \
  "$(jq '[.candidates[] | select(.selected==true)] | length' <<<"$RJ")" \
  "$(jq '.selected | length' <<<"$RJ")"

echo "── run_reviewers.sh kimi budget + rc137 (shim kimi, fixture repo) ──"
REPO="$T/repo"; mkdir -p "$REPO"; cd "$REPO"
git init -q -b main 2>/dev/null || git init -q
seq 1 20 >f.txt; git add .; git -c user.email=t@t -c user.name=t commit -qm init
git checkout -qb feat
seq 1 2600 | sed 's/^/line /' >f.txt; git add .; git -c user.email=t@t -c user.name=t commit -qm big
TOTAL_LINES="$(git diff main...HEAD | wc -l | tr -d ' ')"
# (a) explicit cap honored verbatim [pin: codex pass-3 P2]
bash "$S/run_reviewers.sh" --base main --out "$T/o1" --reviewers kimi --timeout-kimi 60 >/dev/null 2>&1
assert_eq "explicit --timeout-kimi wins over size scaling" \
  "$(jq -r '.timeout_budget_s' "$T/o1/kimi.meta.json")" "60"
# (b) no explicit cap → ceiling-scaled budget [pin: north pass-3 ceil nit]
bash "$S/run_reviewers.sh" --base main --out "$T/o2" --reviewers kimi >/dev/null 2>&1
EXPECT=$(( 600 + 500 * ( (TOTAL_LINES - 1000 + 999) / 1000 ) )); [[ "$EXPECT" -gt 3000 ]] && EXPECT=3000
assert_eq "size-scaled kimi budget (ceil, ${TOTAL_LINES}-line diff)" \
  "$(jq -r '.timeout_budget_s' "$T/o2/kimi.meta.json")" "$EXPECT"
# (c) rc 137 = timed_out, never retried [pin: codex pass-3 P2]
printf '#!/bin/sh\ncat >/dev/null 2>&1 || true\nexit 137\n' >"$T/bin/kimi"
bash "$S/run_reviewers.sh" --base main --out "$T/o3" --reviewers kimi --timeout-kimi 60 >/dev/null 2>&1
assert_eq "rc 137 classified timed_out" "$(jq -r '.timed_out' "$T/o3/kimi.meta.json")" "true"
assert_eq "rc 137 not retried" "$(jq -r '.attempt' "$T/o3/kimi.meta.json")" "1"
printf '#!/bin/sh\ncat >/dev/null 2>&1 || true\nprintf "shim review: no findings\\n"\n' >"$T/bin/kimi"

echo "── degenerate-output detection (glm 'wait'-loop class) ──"
# [pin: PR #25 pass 3 — glm exited 0 with 145KB of repetition; the leaderboard
# counted it as a reliable run. gzip-ratio detector: degenerate ≈69:1 vs
# healthy 2-3:1 (calibrated on 2026-07-02 real outputs); threshold 15:1]
cat >"$T/bin/kimi" <<'SHIM'
#!/bin/sh
cat >/dev/null 2>&1 || true
i=0; while [ $i -lt 3000 ]; do printf 'wait wait wait wait wait wait wait wait '; i=$((i+1)); done
SHIM
chmod +x "$T/bin/kimi"
# NOTE: this suite deliberately runs WITHOUT set -e (naked expected-fail
# calls throughout) — do not flip it on here; a stray `set -e` mid-file
# aborted the suite at the next nonzero exit (caught pre-merge, PR #26).
bash "$S/run_reviewers.sh" --base main --out "$T/o5" --reviewers kimi --timeout-kimi 60 >/dev/null 2>&1 || true
assert_eq "degenerate output stamps failure_kind" \
  "$(jq -r '.failure_kind' "$T/o5/kimi.meta.json")" "degenerate_output"
assert_eq "degenerate output classifies exit 5" \
  "$(jq -r '.exit_code' "$T/o5/kimi.meta.json")" "5"
printf '{"exit_code": 5, "duration_s": 9, "timed_out": false, "output_bytes": 96000, "attempt": 1, "timeout_budget_s": 600, "failure_kind": "degenerate_output"}\n' >"$RUN/raw/glm.meta.json"
DEGLOG="$T/degen-runlog.jsonl"
CROSS_REVIEW_RUNLOG="$DEGLOG" bash "$S/append_runlog.sh" \
  --run-dir "$RUN" --project test --base main --pr - --pass 1 \
  --verdict CLEAN --convergent 0 --top "-" >/dev/null 2>&1
assert_eq "runlog status is degenerate, not ok" \
  "$(tail -1 "$DEGLOG" | jq -r '.reviewers.glm.status')" "degenerate"
rm -f "$RUN/raw/glm.meta.json"
printf '#!/bin/sh\ncat >/dev/null 2>&1 || true\nprintf "shim review: no findings\\n"\n' >"$T/bin/kimi"

echo "── OpenRouter cost accounting (fugu lesson) ──"
# [pin: PR #20 follow-up — usage:{include:true} cost lands in meta so the
# leaderboard can weight findings-per-dollar; fugu burned $4.74 in one call
# and only the billing dashboard knew]
cat >"$T/canned_or_response.json" <<'EOF'
{"choices":[{"message":{"content":"## Critical\nNone.\n\n## High\nNone. Clean — no findings."}}],"usage":{"prompt_tokens":1000,"completion_tokens":50,"cost":0.0123}}
EOF
cat >"$T/bin/curl" <<SHIM
#!/bin/sh
cat "$T/canned_or_response.json"
SHIM
chmod +x "$T/bin/curl"
bash "$S/run_reviewers.sh" --base main --out "$T/o6" --reviewers glm >/dev/null 2>&1 || true
assert_eq "OR meta carries cost_usd" "$(jq -r '.cost_usd' "$T/o6/glm.meta.json")" "0.0123"
assert_eq "OR meta carries tokens_prompt" "$(jq -r '.tokens_prompt' "$T/o6/glm.meta.json")" "1000"
assert_eq "OR request asks for usage accounting" \
  "$(jq -r '.usage.include' "$T/o6/glm.request.json")" "true"
rm -f "$T/bin/curl"

echo "── empty-result seats are failures, not clean votes (glm-coding class) ──"
# [pin: nem-contracts #9 / nem-village #52 #53 #55, 2026-10-30 — glm-coding
# returned {"findings": []} or {} after 1 turn / 0 tool calls (once with the
# note "Analysis pending tool verification") and counted as an ok seat, so a
# "3-seat clean" round was really one or two reviewers.]
# Function-level: pull output_empty_result out of the wrapper and drive it.
eval "$(awk '/^output_empty_result\(\) \{/,/^\}/' "$S/run_reviewers.sh")"
er() { # er <body> [tool_calls] -> "degenerate" | "real"
  printf '%s' "$1" >"$T/er.out"
  if output_empty_result "$T/er.out" "${2:-}"; then echo degenerate; else echo real; fi
}
REASON='Walked every hunk of the diff: the new guard in parseInput is exercised by the added test, the retry path keeps its original timeout, and the migration is idempotent because it keys on the row id. I found no defect worth reporting; the remaining risk is limited to the pre-existing flaky snapshot which this change does not touch at all.'
STUB='{"findings": [], "note": "Analysis pending tool verification"}'
assert_eq "{} body is degenerate"                       "$(er '{}')" degenerate
assert_eq "{} body is degenerate with telemetry"        "$(er '{}' 4)" degenerate
assert_eq "stub note + empty findings is degenerate"    "$(er "$STUB")" degenerate
assert_eq "stub note is degenerate even if calls>0"     "$(er "$STUB" 3)" degenerate
assert_eq "fenced stub is degenerate"                   "$(er "$(printf '```json\n%s\n```' "$STUB")")" degenerate
assert_eq "bare empty findings + 0 calls is degenerate" "$(er '{"findings": []}' 0)" degenerate
assert_eq "bare empty findings + calls is a real clean" "$(er '{"findings": []}' 5)" real
assert_eq "bare empty findings, NO telemetry is real"   "$(er '{"findings": []}')" real
assert_eq "empty findings + reasoning + 0 calls is real" \
  "$(er "$(jq -nc --arg r "$REASON" '{findings: [], summary: $r}')" 0)" real
assert_eq "empty findings + reasoning, no telemetry is real" \
  "$(er "$(jq -nc --arg r "$REASON" '{findings: [], summary: $r}')")" real
assert_eq "non-empty findings are never degenerate" \
  "$(er '{"findings": [{"severity":"High","title":"x"}], "note":"pending"}' 0)" real
assert_eq "object without .findings but other keys is real" "$(er '{"verdict":"ok"}' 0)" real
assert_eq "prose reply is out of scope"                 "$(er 'Looks good, no findings.' 0)" real
# Lane-level: the single-shot OR lane (tool arm off => no telemetry, so only
# the {} and stub rules can fire; the 0-calls rule needs the tool loop).
run_empty_lane() { # run_empty_lane <outdir> <content-json-string>
  jq -nc --arg c "$2" '{choices:[{message:{content:$c}}],usage:{prompt_tokens:100,completion_tokens:5,cost:0.001}}' >"$T/canned_or_response.json"
  cat >"$T/bin/curl" <<SHIM
#!/bin/sh
cat "$T/canned_or_response.json"
SHIM
  chmod +x "$T/bin/curl"
  bash "$S/run_reviewers.sh" --base main --out "$1" --reviewers glm >/dev/null 2>&1 || true
  rm -f "$T/bin/curl"
}
run_empty_lane "$T/oe1" "$STUB"
assert_eq "stub lane stamps failure_kind empty_result" "$(jq -r '.failure_kind' "$T/oe1/glm.meta.json")" "empty_result"
assert_eq "stub lane classifies exit 5"                "$(jq -r '.exit_code' "$T/oe1/glm.meta.json")" "5"
run_empty_lane "$T/oe2" '{}'
assert_eq "{} lane stamps failure_kind empty_result"   "$(jq -r '.failure_kind' "$T/oe2/glm.meta.json")" "empty_result"
run_empty_lane "$T/oe3" "$(jq -nc --arg r "$REASON" '{findings: [], summary: $r}')"
assert_eq "legit empty lane keeps failure_kind null"   "$(jq -r '.failure_kind' "$T/oe3/glm.meta.json")" "null"
assert_eq "legit empty lane stays exit 0"              "$(jq -r '.exit_code' "$T/oe3/glm.meta.json")" "0"
run_empty_lane "$T/oe4" '{"findings": []}'
assert_eq "bare clean, tool arm off, is NOT penalised" "$(jq -r '.failure_kind' "$T/oe4/glm.meta.json")" "null"
# Runlog + leaderboard: the status is distinct, and not "ok".
printf '{"exit_code": 5, "duration_s": 9, "timed_out": false, "output_bytes": 16, "attempt": 2, "timeout_budget_s": 600, "failure_kind": "empty_result"}\n' >"$RUN/raw/glm.meta.json"
ERLOG="$T/empty-result-runlog.jsonl"
CROSS_REVIEW_RUNLOG="$ERLOG" bash "$S/append_runlog.sh" \
  --run-dir "$RUN" --project test --base main --pr - --pass 1 \
  --verdict CLEAN --convergent 0 --top "-" >/dev/null 2>&1
assert_eq "runlog status is empty_result, not ok" \
  "$(tail -1 "$ERLOG" | jq -r '.reviewers.glm.status')" "empty_result"
rm -f "$RUN/raw/glm.meta.json"

# The bearer token must reach curl without ever touching argv or disk.
#
# Disk: it used to go through a 0600 `--config` file removed right after curl
# returned — every path except a lap KILLED mid-call, where the rm never runs.
# 14 live tokens had accumulated across run dirs before this was noticed.
# Argv: `ps` is world-readable for the duration of the call (PR #18 pass 1).
cat >"$T/bin/curl" <<SHIM
#!/bin/sh
cat >"$T/curl_stdin.txt"
printf '%s\n' "\$@" >"$T/curl_argv.txt"
cat "$T/canned_or_response.json"
SHIM
chmod +x "$T/bin/curl"
: >"$T/curl_stdin.txt"; : >"$T/curl_argv.txt"
bash "$S/run_reviewers.sh" --base main --out "$T/o6b" --reviewers glm >/dev/null 2>&1 || true

if [[ -n "$(find "$T/o6b" -name '.*curl-auth*' 2>/dev/null)" ]]; then
  bad "no auth file is left in the run dir"
else
  ok "no auth file is left in the run dir"
fi

# CONTROL ×2 — "no file on disk" and "not in argv" are both satisfied by a
# build that stopped sending the header at all. Prove it still arrives, and
# that it arrives by the intended route.
assert_contains "the bearer token still reaches curl on stdin" \
  "$(cat "$T/curl_stdin.txt" 2>/dev/null)" "Authorization: Bearer sk-or-test-shim"
if grep -q 'sk-or-test-shim' "$T/curl_argv.txt" 2>/dev/null; then
  bad "the token never appears in argv"
else
  ok "the token never appears in argv"
fi
rm -f "$T/bin/curl"

# retry accumulates spend: attempt 1 charged but preamble-only (rc=5, retried),
# attempt 2 charged and good — meta must carry the SUM, not the last attempt
# [pin: codex P2, PR #28 pass 1 — leaderboard undercounted flaky-expensive]
cat >"$T/canned_or_preamble.json" <<'EOF'
{"choices":[{"message":{"content":"I will now begin reviewing the changes."}}],"usage":{"prompt_tokens":900,"completion_tokens":9,"cost":0.01}}
EOF
cat >"$T/canned_or_good.json" <<'EOF'
{"choices":[{"message":{"content":"## Critical\nNone.\n\n## High\nNone. Clean — no findings."}}],"usage":{"prompt_tokens":900,"completion_tokens":40,"cost":0.02}}
EOF
rm -f "$T/curl_calls"
cat >"$T/bin/curl" <<SHIM
#!/bin/sh
echo x >> "$T/curl_calls"
if [ "\$(wc -l < "$T/curl_calls" | tr -d ' ')" -ge 2 ]; then
  cat "$T/canned_or_good.json"
else
  cat "$T/canned_or_preamble.json"
fi
SHIM
chmod +x "$T/bin/curl"
bash "$S/run_reviewers.sh" --base main --out "$T/o7" --reviewers glm >/dev/null 2>&1 || true
assert_eq "retried run reports summed cost" "$(jq -r '.cost_usd' "$T/o7/glm.meta.json")" "0.030000"
assert_eq "second attempt recorded" "$(jq -r '.attempt' "$T/o7/glm.meta.json")" "2"
# token counters accumulate across attempts like cost (codex P2, cache-telemetry PR)
assert_eq "retried run sums prompt tokens"     "$(jq -r '.tokens_prompt' "$T/o7/glm.meta.json")" "1800"
assert_eq "retried run sums completion tokens" "$(jq -r '.tokens_completion' "$T/o7/glm.meta.json")" "49"
assert_eq "retried run keeps cache null when neither attempt reported it" "$(jq -r '.tokens_cached' "$T/o7/glm.meta.json")" "null"
rm -f "$T/bin/curl" "$T/curl_calls"

# leaderboard: avg_cost_usd aggregates; roster draw halves a $0.50 reviewer
# NOTE: both seats here MUST have no draw_boost in reviewer_profiles.json, or
# the boost multiplier swamps the cost divisor this asserts. deepseek was the
# control until it took a 2.5 boost on 2026-08-14; minimax replaced it.
COSTLOG="$T/cost-runlog.jsonl"
cat >"$COSTLOG" <<'EOF'
{"ts":"2026-07-03T01:00:00Z","reviewers":{"glm":{"status":"ok","exit_code":0,"duration_s":50,"output_bytes":10,"timeout_budget_s":600,"cost_usd":0.5},"minimax":{"status":"ok","exit_code":0,"duration_s":50,"output_bytes":10,"timeout_budget_s":600,"cost_usd":0}}}
{"ts":"2026-07-03T02:00:00Z","reviewers":{"glm":{"status":"ok","exit_code":0,"duration_s":50,"output_bytes":10,"timeout_budget_s":600,"cost_usd":0.5},"minimax":{"status":"ok","exit_code":0,"duration_s":50,"output_bytes":10,"timeout_budget_s":600,"cost_usd":0}}}
EOF
CLB="$(CROSS_REVIEW_RUNLOG="$COSTLOG" bash "$S/leaderboard.sh" --mode json)"
assert_eq "leaderboard aggregates avg_cost_usd" \
  "$(jq -r '.[] | select(.reviewer=="glm") | .avg_cost_usd' <<<"$CLB")" "0.5"
assert_eq "zero-cost reviewer stays 0" \
  "$(jq -r '.[] | select(.reviewer=="minimax") | .avg_cost_usd' <<<"$CLB")" "0"
# identical twins except cost: expensive one draws at half weight
CAND="$(CROSS_REVIEW_RUNLOG="$COSTLOG" bash "$S/select_roster.sh" --seed 5 2>&1 >/dev/null | grep '^  candidate')"
W_GLM="$(printf '%s\n' "$CAND" | awk '$2=="glm" {sub(/weight=/,"",$NF); print $NF}')"
W_MM="$(printf '%s\n' "$CAND" | awk '$2=="minimax" {sub(/weight=/,"",$NF); print $NF}')"
assert_contains "candidate line surfaces cost" "$CAND" 'cost=$'
if [ -n "$W_GLM" ] && [ -n "$W_MM" ] && awk -v g="$W_GLM" -v d="$W_MM" 'BEGIN{exit !(g*1.9 < d*1.1 && g*2.1 > d*0.9)}'; then
  ok "\$0.50/run reviewer draws at ~half weight ($W_GLM vs $W_MM)"
else
  bad "cost divisor not applied in draw weight (glm=$W_GLM minimax=$W_MM)"
fi
# [pin: PR #28 pass 2 (codex) — a zero/garbage COST_PIVOT_USD must not
# divide-by-zero the draw or shrink the roster below the floor]
R_PIVOT0="$(COST_PIVOT_USD=0 CROSS_REVIEW_RUNLOG="$COSTLOG" bash "$S/select_roster.sh" --seed 5 2>/dev/null)"
N_PIVOT0="$(awk -F',' '{print NF}' <<<"$R_PIVOT0")"
if [ "$N_PIVOT0" -ge 3 ]; then ok "COST_PIVOT_USD=0 coerced to default (roster $N_PIVOT0)"; else bad "pivot=0 broke the draw ($R_PIVOT0)"; fi
R_PIVOTX="$(COST_PIVOT_USD=banana CROSS_REVIEW_RUNLOG="$COSTLOG" bash "$S/select_roster.sh" --seed 5 2>/dev/null)"
N_PIVOTX="$(awk -F',' '{print NF}' <<<"$R_PIVOTX")"
if [ "$N_PIVOTX" -ge 3 ]; then ok "non-numeric COST_PIVOT_USD coerced (roster $N_PIVOTX)"; else bad "pivot=banana broke the draw ($R_PIVOTX)"; fi
R_PIVOTD="$(COST_PIVOT_USD=0.0.1 CROSS_REVIEW_RUNLOG="$COSTLOG" bash "$S/select_roster.sh" --seed 5 2>/dev/null)"
N_PIVOTD="$(awk -F',' '{print NF}' <<<"$R_PIVOTD")"
if [ "$N_PIVOTD" -ge 3 ]; then ok "multi-dot COST_PIVOT_USD coerced (roster $N_PIVOTD)"; else bad "pivot=0.0.1 broke the draw ($R_PIVOTD)"; fi

echo "── anchor_findings.sh (resolve vs hallucinated location) ──"
cat >"$T/anchor.json" <<EOF
{"base":"main","head":"HEAD","findings":[
 {"id":"a1","severity":"High","file":"f.txt","line":5,"snippet":"line 42","claim":"real line","sources":["codex"]},
 {"id":"a2","severity":"Low","file":"f.txt","line":9,"snippet":"this text exists nowhere in the diff","claim":"hallucinated","sources":["glm"]}
]}
EOF
bash "$S/anchor_findings.sh" --findings "$T/anchor.json" --base main --repo "$REPO" --out "$T/anchored.json" >/dev/null 2>&1
assert_eq "real snippet anchors" \
  "$(jq -r '.findings[] | select(.id=="a1") | .anchor.resolved' "$T/anchored.json")" "true"
assert_eq "hallucinated snippet stays unanchored" \
  "$(jq -r '.findings[] | select(.id=="a2") | .anchor.resolved' "$T/anchored.json")" "false"

echo "── anchor_findings.sh --emit-events (opt-in, regression-safe) ──"
ANCHOR_EVLOG="$T/anchor-events.jsonl"
: >"$ANCHOR_EVLOG"
CROSS_REVIEW_FINDING_EVENTS="$ANCHOR_EVLOG" bash "$S/anchor_findings.sh" \
  --findings "$T/anchor.json" --base main --repo "$REPO" --out "$T/anchored-ev.json" \
  --emit-events run-anchor-test >/dev/null 2>&1
assert_eq "anchor output byte-identical with --emit-events added" \
  "$(jq -Sc . "$T/anchored.json")" "$(jq -Sc . "$T/anchored-ev.json")"
assert_eq "one anchored event per finding" "$(wc -l <"$ANCHOR_EVLOG" | tr -d ' ')" "2"
assert_eq "anchored event carries resolved=true for a1" \
  "$(jq -r 'select(.finding_id=="a1") | .resolved' "$ANCHOR_EVLOG")" "true"
assert_eq "anchored event carries resolved=false for a2" \
  "$(jq -r 'select(.finding_id=="a2") | .resolved' "$ANCHOR_EVLOG")" "false"

echo "── factcheck_findings.sh --emit-events (opt-in, keep_all fail-safe path) ──"
FACTCHECK_EVLOG="$T/factcheck-events.jsonl"
: >"$FACTCHECK_EVLOG"
cat >"$T/fc-findings.json" <<'EOF'
{"findings":[
 {"id":"c1","file":"f.txt","line":1,"snippet":"x","claim":"a claim","sources":["codex"]}
]}
EOF
# --diff pointed at a nonexistent path forces the keep_all fail-safe
# deterministically, before any agy/curl dispatch — zero network, per this
# suite's hard constraint (see file header).
CROSS_REVIEW_FINDING_EVENTS="$FACTCHECK_EVLOG" bash "$S/factcheck_findings.sh" \
  --findings "$T/fc-findings.json" --out "$T/fc-out.json" --diff /nonexistent/path \
  --emit-events run-factcheck-test >/dev/null 2>&1
assert_eq "keep_all fail-safe still emits factcheck_kept" \
  "$(jq -r '.event' "$FACTCHECK_EVLOG")" "factcheck_kept"
assert_contains "event carries the fail-safe reason" \
  "$(jq -r '.reason' "$FACTCHECK_EVLOG")" "diff file not found"

echo "── fingerprint_findings.sh (stable ids) ──"
cat >"$T/fp-findings.json" <<'EOF'
{"findings":[
 {"id":"f1","severity":"High","file":"a.ts","line":10,"snippet":"x","claim":"same claim text","sources":["codex","glm"]},
 {"id":"f2","severity":"Low","file":"b.ts","line":20,"snippet":"y","claim":"different claim","sources":[]}
]}
EOF
bash "$S/fingerprint_findings.sh" --findings "$T/fp-findings.json" --out "$T/fp-out1.json" --project fixtureproj >/dev/null 2>&1
bash "$S/fingerprint_findings.sh" --findings "$T/fp-findings.json" --out "$T/fp-out2.json" --project fixtureproj >/dev/null 2>&1
assert_eq "same (project,file,claim) -> same id across runs" \
  "$(jq -r '.findings[0].id' "$T/fp-out1.json")" "$(jq -r '.findings[0].id' "$T/fp-out2.json")"
assert_eq "local_id preserves the original sequence id" \
  "$(jq -r '.findings[0].local_id' "$T/fp-out1.json")" "f1"
F1_ID="$(jq -r '.findings[0].id' "$T/fp-out1.json")"
F2_ID="$(jq -r '.findings[1].id' "$T/fp-out1.json")"
if [[ "$F1_ID" =~ ^f-[0-9a-f]{8}$ ]]; then ok "id matches ^f-[0-9a-f]{8}\$ shape"; else bad "id shape wrong: $F1_ID"; fi
if [[ "$F1_ID" != "$F2_ID" ]]; then ok "distinct findings get distinct ids"; else bad "different findings collided on id"; fi
sed 's/same claim text/reworded claim text/' "$T/fp-findings.json" >"$T/fp-findings2.json"
bash "$S/fingerprint_findings.sh" --findings "$T/fp-findings2.json" --out "$T/fp-out3.json" --project fixtureproj >/dev/null 2>&1
F1_ID_REWORDED="$(jq -r '.findings[0].id' "$T/fp-out3.json")"
if [[ "$F1_ID_REWORDED" != "$F1_ID" ]]; then ok "reworded claim changes the id (known limitation, expected)"; else bad "id unexpectedly stable across reworded claim"; fi
# [pin: codex P2 on PR #38 — case-distinct files (Foo.ts vs foo.ts) must not
# collide; only the CLAIM is case-normalized, file/project keep exact case]
cat >"$T/fp-case.json" <<'EOF'
{"findings":[
 {"id":"c1","severity":"Low","file":"Foo.ts","line":1,"snippet":"x","claim":"same claim","sources":[]},
 {"id":"c2","severity":"Low","file":"foo.ts","line":1,"snippet":"x","claim":"same claim","sources":[]},
 {"id":"c3","severity":"Low","file":"Foo.ts","line":1,"snippet":"x","claim":"SAME   claim","sources":[]}
]}
EOF
bash "$S/fingerprint_findings.sh" --findings "$T/fp-case.json" --out "$T/fp-case-out.json" --project fixtureproj >/dev/null 2>&1
C1="$(jq -r '.findings[0].id' "$T/fp-case-out.json")"
C2="$(jq -r '.findings[1].id' "$T/fp-case-out.json")"
C3="$(jq -r '.findings[2].id' "$T/fp-case-out.json")"
if [[ "$C1" != "$C2" ]]; then ok "case-distinct files get distinct ids"; else bad "Foo.ts and foo.ts collided on id"; fi
assert_eq "claim stays case/whitespace-insensitive" "$C1" "$C3"

echo "── append_finding_event.sh (append, validation, concurrency) ──"
EVLOG="$T/events.jsonl"
: >"$EVLOG"
CROSS_REVIEW_FINDING_EVENTS="$EVLOG" bash "$S/append_finding_event.sh" \
  --event proposed --finding-id f-aaaa1111 --run-id run-x --fields '{"reviewer":"codex"}' >/dev/null 2>&1
assert_eq "valid append lands one line" "$(wc -l <"$EVLOG" | tr -d ' ')" "1"
assert_eq "event field round-trips" "$(jq -r '.event' "$EVLOG")" "proposed"
assert_eq "finding_id field round-trips" "$(jq -r '.finding_id' "$EVLOG")" "f-aaaa1111"
assert_eq "fields payload merges in" "$(jq -r '.reviewer' "$EVLOG")" "codex"
CROSS_REVIEW_FINDING_EVENTS="$EVLOG" bash "$S/append_finding_event.sh" \
  --event x --finding-id f-1 --run-id r-1 --fields 'not-json' >/dev/null 2>&1
assert_eq "malformed --fields rejects (exit 2)" "$?" "2"
CONCLOG="$T/conc-events.jsonl"
: >"$CONCLOG"
for i in $(seq 1 20); do
  CROSS_REVIEW_FINDING_EVENTS="$CONCLOG" bash "$S/append_finding_event.sh" \
    --event proposed --finding-id "f-conc$i" --run-id run-conc --fields "{\"i\":$i}" >/dev/null 2>&1 &
done
wait
assert_eq "concurrent appends: all 20 lines present" "$(wc -l <"$CONCLOG" | tr -d ' ')" "20"
assert_eq "concurrent appends: every line parses as JSON" \
  "$(jq -c . "$CONCLOG" 2>/dev/null | grep -c '^.' || true)" "20"

echo "── import_runlog.sh (idempotent merge) ──"
SRC="$T/src.jsonl"; DST="$T/dst.jsonl"; : >"$DST"
printf '{"ts":"2026-06-01T00:00:00Z","reviewers":{"codex":{"status":"ok"}}}\nnot json garbage\n{"ts":"2026-06-02T00:00:00Z","reviewers":{"kimi":{"status":"ok"}}}\n' >"$SRC"
bash "$S/import_runlog.sh" --from "$SRC" --into "$DST" >/dev/null 2>&1
assert_eq "import: valid lines merged, garbage skipped" "$(wc -l <"$DST" | tr -d ' ')" "2"
bash "$S/import_runlog.sh" --from "$SRC" --into "$DST" >/dev/null 2>&1
assert_eq "import: re-import adds nothing (idempotent)" "$(wc -l <"$DST" | tr -d ' ')" "2"

echo "── worktree.sh sweep/end ownership (issue #6) ──"
# Sandboxed roots via the test-only env overrides; dirs backdated so -mmin matches.
WTROOT="$T/wtroot"; FAKETMP="$T/faketmp"; mkdir -p "$WTROOT" "$FAKETMP"
mkdir -p "$FAKETMP/cr-unrelated"          # someone else's dir — must survive
mkdir -p "$FAKETMP/cr-legacy-owned"       # our marker → swept
printf 'created-by=cross-review/worktree.sh\n' >"$FAKETMP/cr-legacy-owned/.cross-review-worktree"
mkdir -p "$FAKETMP/cr-legacy-gitptr"      # pre-marker legacy worktree pointer → swept
printf 'gitdir: /some/repo/.git/worktrees/cr-old-123\n' >"$FAKETMP/cr-legacy-gitptr/.git"
mkdir -p "$WTROOT/cr-stale-canonical"     # canonical root is ours by construction → swept
touch -t 202601010000 "$FAKETMP/cr-unrelated" "$FAKETMP/cr-legacy-owned" "$FAKETMP/cr-legacy-gitptr" "$WTROOT/cr-stale-canonical"
CROSS_REVIEW_WORKTREE_ROOT="$WTROOT" CROSS_REVIEW_LEGACY_TMP_ROOT="$FAKETMP" \
  bash "$S/worktree.sh" sweep --older-than-hours 1 >/dev/null 2>&1
if [[ -d "$FAKETMP/cr-unrelated" ]]; then ok "unrelated tmp cr-* dir survives sweep"; else bad "unrelated tmp dir was deleted"; fi
if [[ ! -d "$FAKETMP/cr-legacy-owned" ]]; then ok "marker-owned legacy dir swept"; else bad "marker-owned legacy dir not swept"; fi
if [[ ! -d "$FAKETMP/cr-legacy-gitptr" ]]; then ok "git-pointer legacy dir swept"; else bad "git-pointer legacy dir not swept"; fi
if [[ ! -d "$WTROOT/cr-stale-canonical" ]]; then ok "stale canonical-root dir swept"; else bad "canonical stale dir not swept"; fi

# end: refuses an unowned legacy path, removes an owned one
mkdir -p "$FAKETMP/cr-end-unowned" "$FAKETMP/cr-end-owned"
printf 'created-by=cross-review/worktree.sh\n' >"$FAKETMP/cr-end-owned/.cross-review-worktree"
if CROSS_REVIEW_WORKTREE_ROOT="$WTROOT" CROSS_REVIEW_LEGACY_TMP_ROOT="$FAKETMP" \
  bash "$S/worktree.sh" end --worktree "$FAKETMP/cr-end-unowned" >/dev/null 2>&1; then
  bad "end removed an unowned legacy path (exit 0)"
else
  if [[ -d "$FAKETMP/cr-end-unowned" ]]; then ok "end refuses unowned legacy path"; else bad "end deleted unowned dir despite nonzero exit"; fi
fi
CROSS_REVIEW_WORKTREE_ROOT="$WTROOT" CROSS_REVIEW_LEGACY_TMP_ROOT="$FAKETMP" \
  bash "$S/worktree.sh" end --worktree "$FAKETMP/cr-end-owned" >/dev/null 2>&1
if [[ ! -d "$FAKETMP/cr-end-owned" ]]; then ok "end removes marker-owned legacy path"; else bad "end did not remove owned dir"; fi

# start drops the ownership marker in every new worktree
( cd "$REPO" && CROSS_REVIEW_WORKTREE_ROOT="$WTROOT" CROSS_REVIEW_RUN_ROOT="$T/runroot" \
    bash "$S/worktree.sh" start --ref HEAD --id marker-test --base main >"$T/wt-start.json" 2>/dev/null )
WT_PATH="$(jq -r '.worktree' "$T/wt-start.json")"
if [[ -n "$WT_PATH" && -f "$WT_PATH/.cross-review-worktree" ]]; then ok "start drops ownership marker"; else bad "no marker in fresh worktree ($WT_PATH)"; fi

# ── start records the reviewed SHA and writes context.json itself ──
# Six real reviews (kindred-mama-ai #3214/#3252/#3264/#3269/#3276/#3280) landed
# 68-676KB of reviewer output with no context.json, because writing it was prose
# in SKILL.md that the caller skipped. A run that never recorded its SHA cannot
# be reconciled afterwards at all — the stamp has nothing truthful to carry.
WT_RUN="$(jq -r '.run_dir' "$T/wt-start.json")"
if [[ -f "$WT_RUN/context.json" ]]; then ok "start writes context.json"; else bad "no context.json in $WT_RUN"; fi
if jq -e . "$WT_RUN/context.json" >/dev/null 2>&1; then ok "context.json is valid JSON"; else bad "context.json is not parseable"; fi
assert_eq "context.json head_sha == the commit actually checked out" \
  "$(jq -r '.head_sha' "$WT_RUN/context.json")" "$(git -C "$REPO" rev-parse HEAD)"
assert_eq "context.json base_sha == the base ref's commit" \
  "$(jq -r '.base_sha' "$WT_RUN/context.json")" "$(git -C "$REPO" rev-parse main)"
# stdout and the on-disk record must be the same bytes — two sources of truth
# about what was reviewed is how a stamp ends up disagreeing with the run.
if diff -q <(tr -d '\n' <"$T/wt-start.json") <(tr -d '\n' <"$WT_RUN/context.json") >/dev/null 2>&1; then
  ok "context.json is byte-identical to start's stdout"
else bad "context.json and stdout disagree"; fi
CROSS_REVIEW_WORKTREE_ROOT="$WTROOT" bash "$S/worktree.sh" end --worktree "$WT_PATH" >/dev/null 2>&1 || true

# The repo field is written to a file that outlives the run, so a credential in
# the remote URL must never reach it. Both fixtures carry the same password.
OREPO="$T/repo-origin"; mkdir -p "$OREPO"
( cd "$OREPO" && git init -q -b main 2>/dev/null || git -C "$OREPO" init -q
  echo x >"$OREPO/f"; git -C "$OREPO" add .
  git -C "$OREPO" -c user.email=t@t -c user.name=t commit -qm init ) >/dev/null 2>&1
git -C "$OREPO" remote add origin 'https://user:s3cr3tpw@github.com/Owner/Name.git'
( cd "$OREPO" && CROSS_REVIEW_WORKTREE_ROOT="$WTROOT" CROSS_REVIEW_RUN_ROOT="$T/runroot" \
    bash "$S/worktree.sh" start --ref HEAD --id cred-test --base main >"$T/wt-cred.json" 2>/dev/null )
CRED_RUN="$(jq -r '.run_dir' "$T/wt-cred.json")"
assert_eq "credentialed remote reduces to owner/repo" \
  "$(jq -r '.repo' "$CRED_RUN/context.json")" "Owner/Name"
if grep -q 's3cr3tpw' "$CRED_RUN/context.json"; then bad "context.json leaked the remote credential"; else ok "context.json carries no credential"; fi
CROSS_REVIEW_WORKTREE_ROOT="$WTROOT" bash "$S/worktree.sh" end --worktree "$(jq -r '.worktree' "$T/wt-cred.json")" >/dev/null 2>&1 || true

# A one-component remote puts the userinfo field where the owner would be —
# the validating regex must reject it outright rather than record `pw@host/x`.
git -C "$OREPO" remote set-url origin 'https://user:s3cr3tpw@github.com/justrepo'
( cd "$OREPO" && CROSS_REVIEW_WORKTREE_ROOT="$WTROOT" CROSS_REVIEW_RUN_ROOT="$T/runroot" \
    bash "$S/worktree.sh" start --ref HEAD --id cred2-test --base main >"$T/wt-cred2.json" 2>/dev/null )
CRED2_RUN="$(jq -r '.run_dir' "$T/wt-cred2.json")"
assert_eq "unparseable remote fails closed to empty repo" \
  "$(jq -r '.repo' "$CRED2_RUN/context.json")" ""

# No credential at all, still only one path component: awk hands back
# "github.com/justrepo", which a symmetric regex accepts and records a HOSTNAME
# as the owner. GitHub owners cannot contain dots; repos can. (minimax L.)
git -C "$OREPO" remote set-url origin 'https://github.com/justrepo'
( cd "$OREPO" && CROSS_REVIEW_WORKTREE_ROOT="$WTROOT" CROSS_REVIEW_RUN_ROOT="$T/runroot" \
    bash "$S/worktree.sh" start --ref HEAD --id host-owner --base main >"$T/wt-host.json" 2>/dev/null )
assert_eq "a hostname is not accepted as the owner" \
  "$(jq -r '.repo' "$(jq -r '.run_dir' "$T/wt-host.json")/context.json")" ""
CROSS_REVIEW_WORKTREE_ROOT="$WTROOT" bash "$S/worktree.sh" end --worktree "$(jq -r '.worktree' "$T/wt-host.json")" >/dev/null 2>&1 || true

# A remote ending .git/ : stripping .git BEFORE the trailing slash leaves the
# suffix behind, and "Owner/Name.git" passes the regex. (antigravity M.)
git -C "$OREPO" remote set-url origin 'https://github.com/Owner/Name.git/'
( cd "$OREPO" && CROSS_REVIEW_WORKTREE_ROOT="$WTROOT" CROSS_REVIEW_RUN_ROOT="$T/runroot" \
    bash "$S/worktree.sh" start --ref HEAD --id trailing-slash --base main >"$T/wt-slash.json" 2>/dev/null )
assert_eq "a trailing slash after .git still reduces to owner/repo" \
  "$(jq -r '.repo' "$(jq -r '.run_dir' "$T/wt-slash.json")/context.json")" "Owner/Name"
CROSS_REVIEW_WORKTREE_ROOT="$WTROOT" bash "$S/worktree.sh" end --worktree "$(jq -r '.worktree' "$T/wt-slash.json")" >/dev/null 2>&1 || true
if grep -q 's3cr3tpw' "$CRED2_RUN/context.json"; then bad "one-component remote leaked the credential"; else ok "one-component remote leaks nothing"; fi
CROSS_REVIEW_WORKTREE_ROOT="$WTROOT" bash "$S/worktree.sh" end --worktree "$(jq -r '.worktree' "$T/wt-cred2.json")" >/dev/null 2>&1 || true

echo "── run_with_timeout bash-watchdog fallback (issue #7) ──"
printf '#!/bin/sh\ncat >/dev/null 2>&1 || true\nsleep 30\n' >"$T/bin/kimi"
WD_START=$(date +%s)
CROSS_REVIEW_FORCE_NO_TIMEOUT_BIN=1 bash "$S/run_reviewers.sh" --base main --out "$T/o4" --reviewers kimi --timeout-kimi 3 >/dev/null 2>&1
WD_ELAPSED=$(( $(date +%s) - WD_START ))
assert_eq "watchdog classifies timeout (timed_out=true)" "$(jq -r '.timed_out' "$T/o4/kimi.meta.json")" "true"
if [[ "$WD_ELAPSED" -lt 25 ]]; then ok "watchdog bounded the run (${WD_ELAPSED}s, shim sleeps 30)"; else bad "watchdog did not bound the run (${WD_ELAPSED}s)"; fi
printf '#!/bin/sh\ncat >/dev/null 2>&1 || true\nprintf "shim review: no findings\\n"\n' >"$T/bin/kimi"

echo "── analyze_runlog.sh degraded-reviewer warnings (jq pipe-context crash) ──"
# [pin: 2026-07-03 — emit_warning's `["…"] | index(.reviewer)` re-bound `.` to
# the array literal, so jq crashed ("Cannot index array with string") for
# exactly the reviewers degraded enough to warn about, and warn mode reported
# "all reviewers nominal" while north sat at a 50% timeout rate.]
WARNLOG="$T/warn-runlog.jsonl"
cat >"$WARNLOG" <<'EOF'
{"ts":"2026-07-03T01:00:00Z","reviewers":{"north":{"status":"ok","exit_code":0,"duration_s":300,"output_bytes":10,"timeout_budget_s":600},"codex":{"status":"ok","exit_code":0,"duration_s":100,"output_bytes":10,"timeout_budget_s":300}}}
{"ts":"2026-07-03T02:00:00Z","reviewers":{"north":{"status":"timed_out","exit_code":124,"duration_s":600,"output_bytes":0,"timeout_budget_s":600},"codex":{"status":"timed_out","exit_code":124,"duration_s":300,"output_bytes":0,"timeout_budget_s":300}}}
{"ts":"2026-07-03T03:00:00Z","reviewers":{"north":{"status":"timed_out","exit_code":124,"duration_s":600,"output_bytes":0,"timeout_budget_s":600},"codex":{"status":"timed_out","exit_code":124,"duration_s":300,"output_bytes":0,"timeout_budget_s":300}}}
EOF
WARN_OUT="$(CROSS_REVIEW_RUNLOG="$WARNLOG" bash "$S/analyze_runlog.sh" --mode warn 2>&1)"
assert_contains "pool reviewer at 66% timeout rate warns" "$WARN_OUT" "north timed out"
assert_contains "flag reviewer warning suggests --timeout-codex" "$WARN_OUT" "--timeout-codex"

echo "── append_runlog.sh: an explicitly-failed rescue is not a rescue ──"
# [pin: 2026-08-22, PR #66 delta-2 — codex Medium + kimi3 Medium, convergent
# across two providers. The classifier read `.fallback.succeeded //
# (.exit_code == 0)`, and jq treats an explicit `false` as ABSENT, so a rescue
# recorded succeeded:false would take the legacy default and score as a
# SUCCESSFUL fallback. Third `//` false-collapse in this skill (cf.
# profile_flag() in run_reviewers.sh) — the class is what is being closed here,
# not the instance.
#
# Honest note on reachability: today run_reviewers.sh writes succeeded:false
# only when the fallback rc is non-zero, and stamps that same rc as exit_code,
# so the pair below is not produced by the current writer. It is pinned anyway
# because it is one line-change away from being produced, and because the
# correct answer is not obvious — falling through to the exit-code heuristics
# would have scored it "ok", crediting a dead lane with a healthy round.]
FBC="$T/fbclass"; mkdir -p "$FBC/raw"
fbclass() {  # $1=label $2=meta-json $3=expected status
  rm -f "$FBC/raw/codex.meta.json"
  printf '%s\n' "$2" >"$FBC/raw/codex.meta.json"
  local lg="$FBC/log.jsonl"; : >"$lg"
  CROSS_REVIEW_RUNLOG="$lg" bash "$S/append_runlog.sh" \
    --run-dir "$FBC" --project test --base main --pr - --pass 1 \
    --verdict CLEAN --convergent 0 --top "-" >/dev/null 2>&1
  assert_eq "$1" "$(jq -r '.reviewers.codex.status' <"$lg" | tail -1)" "$3"
}
fbclass "a rescue marked succeeded:false is NOT scored as a fallback" \
  '{"exit_code":0,"duration_s":80,"timed_out":false,"output_bytes":1863,"fallback":{"used":true,"succeeded":false,"reason":"account_limit"}}' \
  "failed"
fbclass "a rescue marked succeeded:true is scored as a fallback" \
  '{"exit_code":0,"duration_s":80,"timed_out":false,"output_bytes":1863,"fallback":{"used":true,"succeeded":true,"reason":"account_limit"}}' \
  "fallback"
# Legacy metadata predates `succeeded` entirely and must keep working, or the
# fix re-classifies historical rows — a regression this branch already shipped once.
fbclass "legacy fallback meta with no succeeded field still scores fallback" \
  '{"exit_code":0,"duration_s":80,"timed_out":false,"output_bytes":1863,"fallback":{"used":true,"reason":"account_limit"}}' \
  "fallback"
fbclass "legacy fallback meta with a failing rc still scores failed" \
  '{"exit_code":5,"duration_s":1,"timed_out":false,"output_bytes":0,"fallback":{"used":true,"reason":"account_limit"}}' \
  "failed"
# Controls: the ordinary no-fallback path must be untouched by all of the above.
fbclass "control: no fallback object, rc=0 with output → ok" \
  '{"exit_code":0,"duration_s":10,"timed_out":false,"output_bytes":500}' "ok"
fbclass "control: no fallback object, rc=1 → failed" \
  '{"exit_code":1,"duration_s":2,"timed_out":false,"output_bytes":0}' "failed"

echo "── read_stamp.sh is the ONE parser for record stamps ──"
# [pin: 2026-08-22 — the two halves of the stamp had two readers.
# merge_preflight.sh (the hook that actually blocks merges) parsed the PROSE
# line; ci/cross-review-currency.sh parsed the HTML MARKER. Nothing tied them
# together, and it bit for real: a record corrected in the marker alone left
# the merge gate clearing on a superseded prose stamp. A guarantee living in
# two parsers is not a guarantee.]
RS="$S/read_stamp.sh"
rs() { printf '%s' "$1" | bash "$RS" --body-stdin 2>/dev/null | jq -r "$2"; }
SHA40="17185c47824a9a3144fa92d65ed072f354f38a2c"
BASE40="8f49b407726c50045d24527680b6b9a87796df60"
DIG64="aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899"
FULL="## Cross-review
<!-- cross-review: sha=$SHA40 base=$BASE40 pass=3 digest=$DIG64 -->
Reviewed \`${SHA40:0:9}\`."
assert_eq "marker is the source of truth"        "$(rs "$FULL" .source)" "marker"
assert_eq "marker yields the full 40-char sha"   "$(rs "$FULL" .sha)"    "$SHA40"
assert_eq "marker yields the base for coverage"  "$(rs "$FULL" .base)"   "$BASE40"
assert_eq "marker yields the content digest"     "$(rs "$FULL" .digest)" "$DIG64"
assert_eq "marker yields the pass number"        "$(rs "$FULL" .pass)"   "3"
# Legacy shapes must keep parsing, or this unification silently reclassifies
# every record written before today as unstamped — turning a working gate off.
LEGACY_M="## Cross-review
<!-- cross-review: sha=$SHA40 pass=1 -->
Reviewed \`${SHA40:0:9}\`."
assert_eq "a pre-base marker still parses"       "$(rs "$LEGACY_M" .source)" "marker"
assert_eq "a pre-base marker has no base"        "$(rs "$LEGACY_M" .base)"   ""
LEGACY_P="## Cross-review
Reviewed \`${SHA40:0:9}\`."
assert_eq "prose-only records still parse"       "$(rs "$LEGACY_P" .source)" "prose"
assert_eq "prose yields the abbreviated sha"     "$(rs "$LEGACY_P" .sha)"    "${SHA40:0:9}"
assert_eq "an unstamped body is not stamped"     "$(rs "## Cross-review
no stamp here" .stamped)" "false"
# When the halves disagree the marker wins AND the disagreement is reported —
# a record contradicting itself is the corruption this file exists to surface.
DISAGREE="## Cross-review
<!-- cross-review: sha=$SHA40 pass=3 -->
Reviewed \`deadbeef1\`."
assert_eq "on disagreement the marker wins"      "$(rs "$DISAGREE" .sha)" "$SHA40"
DIS_ERR="$(printf '%s' "$DISAGREE" | bash "$RS" --body-stdin 2>&1 >/dev/null)"
assert_contains "a self-contradicting record warns" "$DIS_ERR" "disagrees with prose"
# Fields come from ONE marker: a marker quoted in the findings must not lend
# its base=/digest= to the record's own marker (codex, PR #67 review).
TWO="## Cross-review
<!-- cross-review: sha=$SHA40 pass=1 -->
Quoted from another PR: <!-- cross-review: sha=$BASE40 base=$BASE40 pass=7 digest=$DIG64 -->"
assert_eq "two markers: sha comes from the first"   "$(rs "$TWO" .sha)"    "$SHA40"
assert_eq "two markers: no base borrowed"            "$(rs "$TWO" .base)"   ""
assert_eq "two markers: no digest borrowed"          "$(rs "$TWO" .digest)" ""
assert_eq "two markers: pass from the first"         "$(rs "$TWO" .pass)"   "1"

echo "── range_coverage.sh: the union of records, not one point ──"
# [pin: 2026-08-22 — point-equality gating made the merge gate a treadmill.
# Every fix that answers a finding moves the head, so the record containing the
# finding stops covering the code; PR #66 hit this three times in one session
# and the only exits were a fourth round or an override. Neither is a check.
# Coverage asks the honest question: is every commit being merged covered by
# SOME record?]
RCV="$S/range_coverage.sh"
GR="$T/coverage-repo"
rm -rf "$GR"; mkdir -p "$GR"
(
  cd "$GR"
  git init -q .; git config user.email t@t; git config user.name t
  for i in 0 1 2 3; do printf 'line %s\n' "$i" >>f.txt; git add f.txt; git commit -qm "commit $i: update f.txt *"; done
) >/dev/null 2>&1
C0="$(cd "$GR" && git rev-parse HEAD~3)"; C1="$(cd "$GR" && git rev-parse HEAD~2)"
C2="$(cd "$GR" && git rev-parse HEAD~1)"; C3="$(cd "$GR" && git rev-parse HEAD)"
rcv() { (cd "$GR" && bash "$RCV" --base "$1" --head "$2" --records "$3") 2>/dev/null; }

# THE CASE THAT MOTIVATED THIS: three rounds, each covering the delta the last
# one created. No single record covers C0..C3; together they cover all of it.
UNION="[{\"sha\":\"$C1\",\"base\":\"$C0\",\"digest\":\"\"},{\"sha\":\"$C3\",\"base\":\"$C1\",\"digest\":\"\"}]"
assert_eq "consecutive records cover the whole range" \
  "$(rcv "$C0" "$C3" "$UNION" | jq -r .covered)" "true"
# NON-VACUITY: a real gap must still be caught, or "covered" means nothing.
GAP="[{\"sha\":\"$C3\",\"base\":\"$C2\",\"digest\":\"\"}]"
assert_eq "a gap in the middle is NOT covered" \
  "$(rcv "$C0" "$C3" "$GAP" | jq -r .covered)" "false"
assert_eq "and the uncovered commits are named" \
  "$(rcv "$C0" "$C3" "$GAP" | jq -r '.uncovered | length')" "2"
# rev-list is newest-first; look for the entry rather than pinning an index.
assert_contains "…one entry per commit, subject intact (no word splitting/globbing)" \
  "$(rcv "$C0" "$C3" "$GAP" | jq -r '.uncovered[]' | grep -F 'commit 1: update f.txt *')" "commit 1: update f.txt *"
assert_eq "no records at all is not covered" \
  "$(rcv "$C0" "$C3" '[]' | jq -r .covered)" "false"
# A head-only (legacy) stamp asserts ONE commit and nothing behind it. Treating
# it as covering all prior history would bless a whole branch off one point.
HEADONLY="[{\"sha\":\"$C3\",\"base\":\"\",\"digest\":\"\"}]"
assert_eq "a head-only stamp covers only its own commit" \
  "$(rcv "$C0" "$C3" "$HEADONLY" | jq -r '.uncovered | length')" "2"
# Rebase survival: ids all change, content does not. Digest equality is the
# only thing that can see through that, so it is checked before id matching.
REAL_DIG="$( (cd "$GR" && git diff "$C0" "$C3" | shasum -a 256 | cut -d" " -f1) )"
DEAD="[{\"sha\":\"deadbeef00000000000000000000000000000000\",\"base\":\"deadbeef11111111111111111111111111111111\",\"digest\":\"$REAL_DIG\"}]"
assert_eq "a matching digest survives a rebase" \
  "$(rcv "$C0" "$C3" "$DEAD" | jq -r .covered)" "true"
assert_eq "and reports that it used the digest path" \
  "$(rcv "$C0" "$C3" "$DEAD" | jq -r .method)" "digest"
# CONTROL: dead ids with a WRONG digest must not pass, or the rebase path is a
# universal bypass rather than a content check.
DEADBAD="[{\"sha\":\"deadbeef00000000000000000000000000000000\",\"base\":\"deadbeef11111111111111111111111111111111\",\"digest\":\"0000000000000000000000000000000000000000000000000000000000000000\"}]"
assert_eq "control: dead ids with a wrong digest do NOT pass" \
  "$(rcv "$C0" "$C3" "$DEADBAD" | jq -r .covered)" "false"
assert_eq "an empty range needs no coverage" \
  "$(rcv "$C3" "$C3" '[]' | jq -r .covered)" "true"
# Stock macOS /bin/bash is 3.2: no mapfile, no associative arrays. The union
# path must work there or the gate silently degrades to "stale" (kimi High).
if [[ -x /bin/bash ]]; then
  rcv32() { (cd "$GR" && /bin/bash "$RCV" --base "$1" --head "$2" --records "$3") 2>/dev/null; }
  assert_eq "under /bin/bash ($(/bin/bash -c 'echo ${BASH_VERSION%%(*}')): union covers" "$(rcv32 "$C0" "$C3" "$UNION" | jq -r .covered)" "true"
  assert_eq "under /bin/bash: a gap is still caught, 2 uncovered" "$(rcv32 "$C0" "$C3" "$GAP" | jq -r '.uncovered | length')" "2"
fi

echo '── analyze_runlog.sh knows the `fallback` status it is fed ──'
# [pin: 2026-08-22 — PR #66 taught append_runlog.sh to emit status "fallback"
# for a first-party lane rescued over OpenRouter, but analyze_runlog.sh bucketed
# only ok/timed_out/empty/failed/quota. A rescued attempt therefore landed in
# $total and in NO outcome bucket: it inflated every rate denominator with no
# numerator and rendered as "reliability 0% (ok=0, timeout=0, empty=0,
# failed=0, quota=0)" — a warning that names no cause and no remedy, for a seat
# whose provider account was 100% dead. Fourth instance of
# producer-invents-a-value / consumer-enumerates-the-old-set (cf. .attempt<N>,
# .agy-failed, .primary-failed in post_comment.sh).
#
# Two properties are pinned, and the SECOND is the one that matters:
#   1. the bucket exists and is reported;
#   2. the WARN fires with NO minimum sample size. The user asked to be warned
#      *each time* a primary provider needs attention. Every other warning here
#      is gated on `.total < 3` because it is a statistical claim; this one is a
#      report of current fact, and sample-gating it would recreate the exact
#      hole it closes — run_reviewers.sh writes "THE PRIMARY PROVIDER NEEDS
#      ATTENTION" at dispatch, and the pre-run check would still say "nominal".]
FBLOG="$T/fallback-runlog.jsonl"
cat >"$FBLOG" <<'EOF'
{"ts":"2026-08-22T01:00:00Z","reviewers":{"codex":{"status":"fallback","exit_code":0,"duration_s":80,"output_bytes":1863,"timeout_budget_s":900,"fallback":{"used":true,"succeeded":true,"reason":"account_limit","via_model":"openai/gpt-5.6-sol"}}}}
EOF
FB_OUT="$(CROSS_REVIEW_RUNLOG="$FBLOG" bash "$S/analyze_runlog.sh" --mode warn 2>&1)"
assert_contains "single fallback run warns despite being below the 3-sample guard" "$FB_OUT" "OpenRouter FALLBACK"
assert_contains "fallback warning names the actionable thing" "$FB_OUT" "PRIMARY PROVIDER NEEDS ATTENTION"
FB_REP="$(CROSS_REVIEW_RUNLOG="$FBLOG" bash "$S/analyze_runlog.sh" --mode report 2>&1)"
assert_contains "report surfaces the fallback bucket next to ok" "$FB_REP" "fallback=1"
# A rescue DID serve a usable review, so reliability must not collapse to 0% and
# drag the leaderboard draw / timeout tuning down over a billing outage. The
# degradation is carried by the WARN, which names something a human can fix.
assert_contains "fallback counts as served for reliability" "$FB_REP" "reliability=100%"

# Non-vacuity: the ordinary statuses must still bucket correctly, or the two
# assertions above could pass against an analyzer that calls everything served.
FBLOG2="$T/fallback-runlog-control.jsonl"
cat >"$FBLOG2" <<'EOF'
{"ts":"2026-08-22T01:00:00Z","reviewers":{"glm":{"status":"ok","exit_code":0,"duration_s":10,"output_bytes":50,"timeout_budget_s":600}}}
{"ts":"2026-08-22T02:00:00Z","reviewers":{"glm":{"status":"failed","exit_code":1,"duration_s":2,"output_bytes":0,"timeout_budget_s":600}}}
{"ts":"2026-08-22T03:00:00Z","reviewers":{"glm":{"status":"ok","exit_code":0,"duration_s":11,"output_bytes":50,"timeout_budget_s":600}}}
EOF
FB_CTL="$(CROSS_REVIEW_RUNLOG="$FBLOG2" bash "$S/analyze_runlog.sh" --mode report 2>&1)"
assert_contains "control: ok/failed still bucket normally" "$FB_CTL" "ok=2/3"
assert_contains "control: no fallback counted when none occurred" "$FB_CTL" "fallback=0"

echo "── analyze_runlog.sh sleep-suspect samples (wall clock past enforced budget) ──"
# [pin: 2026-07-03 — the Mac slept mid-round (pmset: Dark Wake Thermal
# Emergency); gtimeout/curl timers freeze during system sleep while date +%s
# keeps counting, so codex logged 1024s against a 300s budget with rc=0 and
# the analyzer suggested bumping every timeout. Sleep-inflated samples must
# be excluded from tuning math, not learned from.]
SLEEPLOG="$T/sleep-runlog.jsonl"
cat >"$SLEEPLOG" <<'EOF'
{"ts":"2026-07-03T01:00:00Z","reviewers":{"codex":{"status":"ok","exit_code":0,"duration_s":100,"output_bytes":10,"timeout_budget_s":300}}}
{"ts":"2026-07-03T02:00:00Z","reviewers":{"codex":{"status":"ok","exit_code":0,"duration_s":110,"output_bytes":10,"timeout_budget_s":300}}}
{"ts":"2026-07-03T03:00:00Z","reviewers":{"codex":{"status":"ok","exit_code":0,"duration_s":1024,"output_bytes":10,"timeout_budget_s":300}}}
{"ts":"2026-07-03T04:00:00Z","reviewers":{"codex":{"status":"ok","exit_code":0,"duration_s":120,"output_bytes":10,"timeout_budget_s":300}}}
EOF
SLEEP_OUT="$(CROSS_REVIEW_RUNLOG="$SLEEPLOG" bash "$S/analyze_runlog.sh" --mode report 2>&1)"
assert_contains "report surfaces sleep-suspect count" "$SLEEP_OUT" "sleep_suspect=1"
case "$SLEEP_OUT" in
  *"SUGGEST: bump codex"*) bad "sleep-inflated p95 still drives a timeout bump" ;;
  *) ok "no timeout bump from sleep-inflated p95" ;;
esac

echo "── leaderboard.sh sleep-killed timeout exclusion ──"
# [pin: 2026-07-03 — north's 4 same-day timeouts all overran the enforced
# curl --max-time on wall clock (machine asleep mid-transfer); they say
# nothing about the provider and must not ding reliability.]
SLPLB="$T/sleeplb-runlog.jsonl"
cat >"$SLPLB" <<'EOF'
{"ts":"2026-07-03T01:00:00Z","reviewers":{"north":{"status":"ok","exit_code":0,"duration_s":400,"output_bytes":10,"timeout_budget_s":600}}}
{"ts":"2026-07-03T02:00:00Z","reviewers":{"north":{"status":"timed_out","exit_code":124,"duration_s":926,"output_bytes":0,"timeout_budget_s":600}}}
EOF
LB2="$(CROSS_REVIEW_RUNLOG="$SLPLB" bash "$S/leaderboard.sh" --mode json)"
assert_eq "sleep-killed timeout excluded from attempts" \
  "$(jq -r '.[] | select(.reviewer=="north") | .attempts' <<<"$LB2")" "1"
assert_eq "reliability unpunished by sleep-killed timeout" \
  "$(jq -r '.[] | select(.reviewer=="north") | .score' <<<"$LB2")" "75"
# a genuine timeout (duration ≈ budget) still counts against reliability
GENLB="$T/genlb-runlog.jsonl"
cat >"$GENLB" <<'EOF'
{"ts":"2026-07-03T01:00:00Z","reviewers":{"north":{"status":"ok","exit_code":0,"duration_s":400,"output_bytes":10,"timeout_budget_s":600}}}
{"ts":"2026-07-03T02:00:00Z","reviewers":{"north":{"status":"timed_out","exit_code":124,"duration_s":610,"output_bytes":0,"timeout_budget_s":600}}}
EOF
LB3="$(CROSS_REVIEW_RUNLOG="$GENLB" bash "$S/leaderboard.sh" --mode json)"
assert_eq "genuine timeout still counts as an attempt" \
  "$(jq -r '.[] | select(.reviewer=="north") | .attempts' <<<"$LB3")" "2"

echo "── no-verdict (preamble-only) output detection ──"
# [pin: PR #2620 2026-07-03 — kimi delivered a 161-byte preamble with no
# findings and no clean verdict; it logged status ok, silently starving
# synthesis of the vote while the leaderboard counted a reliable run. The
# gzip-ratio gate can't catch short non-repetitive text.]
cat >"$T/bin/kimi" <<'SHIM'
#!/bin/sh
cat >/dev/null 2>&1 || true
printf "I will now examine the changes on the current branch against the base and report back with a thorough assessment of the code.\n"
SHIM
chmod +x "$T/bin/kimi"
bash "$S/run_reviewers.sh" --base main --out "$T/o6" --reviewers kimi --timeout-kimi 60 >/dev/null 2>&1 || true
assert_eq "preamble-only output stamps no_verdict_output" \
  "$(jq -r '.failure_kind' "$T/o6/kimi.meta.json")" "no_verdict_output"
assert_eq "preamble-only output classifies exit 5" \
  "$(jq -r '.exit_code' "$T/o6/kimi.meta.json")" "5"
# a short but explicit clean verdict must stay ok — brevity alone is not failure
printf '#!/bin/sh\ncat >/dev/null 2>&1 || true\nprintf "No findings - the change looks correct.\\n"\n' >"$T/bin/kimi"
bash "$S/run_reviewers.sh" --base main --out "$T/o7" --reviewers kimi --timeout-kimi 60 >/dev/null 2>&1
assert_eq "short explicit clean verdict stays ok" \
  "$(jq -r '.exit_code' "$T/o7/kimi.meta.json")" "0"
printf '{"exit_code": 5, "duration_s": 9, "timed_out": false, "output_bytes": 161, "attempt": 2, "timeout_budget_s": 600, "failure_kind": "no_verdict_output"}\n' >"$RUN/raw/kimi.meta.json"
NVLOG="$T/nv-runlog.jsonl"
CROSS_REVIEW_RUNLOG="$NVLOG" bash "$S/append_runlog.sh" \
  --run-dir "$RUN" --project test --base main --pr - --pass 1 \
  --verdict CLEAN --convergent 0 --top "-" >/dev/null 2>&1
assert_eq "runlog status is no_verdict, not ok" \
  "$(tail -1 "$NVLOG" | jq -r '.reviewers.kimi.status')" "no_verdict"
rm -f "$RUN/raw/kimi.meta.json"
printf '#!/bin/sh\ncat >/dev/null 2>&1 || true\nprintf "shim review: no findings\\n"\n' >"$T/bin/kimi"

echo "── reviewer-binary PATH guard (background-shell 127) ──"
# [pin: 2026-07-03 — background-dispatched rounds ran with a PATH lacking
# ~/.local/bin, so `timeout … kimi` exited 127 ("No such file or directory")
# and kimi logged failed=6 of 10 runs. detect_reviewers.sh had the ~/.local/bin
# guard; run_reviewers.sh (the dispatcher) did not — detection said available,
# dispatch said command-not-found.]
mkdir -p "$HOME/.local/bin"
printf '#!/bin/sh\ncat >/dev/null 2>&1 || true\nprintf "shim review: no findings\\n"\n' >"$HOME/.local/bin/kimi"
chmod +x "$HOME/.local/bin/kimi"
STRIPPED_PATH="$(printf '%s' "$PATH" | tr ':' '\n' | grep -vx "$T/bin" | paste -s -d: -)"
PATH="$STRIPPED_PATH" bash "$S/run_reviewers.sh" --base main --out "$T/o8" --reviewers kimi --timeout-kimi 60 >/dev/null 2>&1
assert_eq "reviewer binary resolved via ~/.local/bin PATH guard" \
  "$(jq -r '.exit_code' "$T/o8/kimi.meta.json" 2>/dev/null)" "0"
rm -f "$HOME/.local/bin/kimi"

echo "── agy no-verdict gate: guarded by the rc/bytes if-elif chain ──"
# [pin: PR #27 pass 1 — mimo+minimax convergent claim that the agy runner's
# `elif output_no_verdict` lacks the rc==0 guard and would mask real failures
# as no_verdict_output. FALSIFIED: the chain's opening
# `if [[ $rc -eq 0 && "$bytes" -eq 0 || $rc -ne 0 ]]` catches every non-zero
# rc first, so the elif is only reachable when rc==0 && bytes>0 — diff-only
# reviewers couldn't see the enclosing if outside the hunk. Both directions
# verified live before pinning (see feedback_convergent_not_correct).]
cat >"$T/bin/agy" <<'SHIM'
#!/bin/sh
if [ "$1" = "models" ]; then printf "Gemini 3.5 Flash (High)\nGemini Hydrogen (XHigh)\n"; exit 0; fi
printf "Error: something went wrong during startup\n"
exit 1
SHIM
chmod +x "$T/bin/agy"
bash "$S/run_reviewers.sh" --base main --out "$T/o9" --reviewers gemini-pro --timeout 60 >/dev/null 2>&1 || true
assert_eq "agy rc=1 + short no-marker stdout keeps real exit code" \
  "$(jq -r '.exit_code' "$T/o9/gemini-pro.meta.json")" "1"
assert_eq "agy rc=1 not reclassified as no_verdict_output" \
  "$(jq -r '.failure_kind' "$T/o9/gemini-pro.meta.json")" "null"
cat >"$T/bin/agy" <<'SHIM'
#!/bin/sh
if [ "$1" = "models" ]; then printf "Gemini 3.5 Flash (High)\nGemini Hydrogen (XHigh)\n"; exit 0; fi
printf "I will now examine the changes on the current branch and report back with an assessment.\n"
exit 0
SHIM
chmod +x "$T/bin/agy"
bash "$S/run_reviewers.sh" --base main --out "$T/o10" --reviewers gemini-pro --timeout 60 >/dev/null 2>&1 || true
assert_eq "agy rc=0 preamble-only stamps no_verdict_output" \
  "$(jq -r '.failure_kind' "$T/o10/gemini-pro.meta.json")" "no_verdict_output"
echo "── agy headless soft-deny classifies apart from empty_output ──"
# [pin: 2026-07-20 — a soft-denied tool confirmation (agy >=1.1.3 headless)
# used to land as failure_kind=empty_output, whose documented remedy is
# "re-run agy login". That misdirection got the Gemini seats declared dead
# while agy was in fact healthy. The two MUST classify separately: gagged
# (prompt-shape bug, seat fine) vs unauthed (re-login).]
cat >"$T/bin/agy" <<'SHIM'
#!/bin/sh
if [ "$1" = "models" ]; then printf "Gemini 3.5 Flash (High)\nGemini Hydrogen (XHigh)\n"; exit 0; fi
while [ $# -gt 0 ]; do
  if [ "$1" = "--log-file" ]; then printf 'tool_confirmation_manager.go:183] Print mode: soft-denying tool confirmation\n' >"$2"; fi
  shift
done
printf 'jetski: no output produced - a tool required the "command" permission that headless mode cannot prompt for, so it was auto-denied.\n' >&2
exit 0
SHIM
chmod +x "$T/bin/agy"
bash "$S/run_reviewers.sh" --base main --out "$T/o11" --reviewers gemini-pro --timeout 60 >/dev/null 2>&1 || true
assert_eq "agy soft-deny stamps headless_permission_denied" \
  "$(jq -r '.failure_kind' "$T/o11/gemini-pro.meta.json")" "headless_permission_denied"
assert_eq "agy soft-deny is NOT misfiled as empty_output" \
  "$(jq -r 'select(.failure_kind == "empty_output") | "LEAKED"' "$T/o11/gemini-pro.meta.json")" ""
assert_eq "soft-deny maps to status permission_denied in the runlog" \
  "$(jq -c '. + {status: (if .timed_out == true then "timed_out"
                          elif .failure_kind == "quota_exhausted" then "quota"
                          elif .failure_kind == "headless_permission_denied" then "permission_denied"
                          elif .exit_code == 0 and (.output_bytes // 0) > 0 then "ok"
                          elif .exit_code == 0 then "empty"
                          else "failed" end)} | .status' "$T/o11/gemini-pro.meta.json")" '"permission_denied"'

echo "── agy internal print-timeout classifies apart from empty_output/failed ──"
# [pin: 2026-08-03 — Gemini 3.1 Pro at High effort needs 300-400s on a 100KB
# prompt. When agy's own --print-timeout expires first it exits rc=1 with 0
# bytes and stderr "Error: timeout waiting for response"; coreutils `timeout`
# never fires, so this used to land as a bare failed run with failure_kind=null
# and timed_out=false — invisible to the runlog's timeout-rate warning, and one
# step away from the empty_output "go re-auth" misdirection. It is a timeout:
# it must say so, and the remedy is a bigger budget.]
cat >"$T/bin/agy" <<'SHIM'
#!/bin/sh
if [ "$1" = "models" ]; then printf "Gemini 3.5 Flash (High)\nGemini Hydrogen (XHigh)\n"; exit 0; fi
printf 'Error: timeout waiting for response\n' >&2
exit 1
SHIM
chmod +x "$T/bin/agy"
bash "$S/run_reviewers.sh" --base main --out "$T/o13" --reviewers gemini-pro --timeout 60 >/dev/null 2>&1 || true
assert_eq "agy print-timeout stamps print_timeout" \
  "$(jq -r '.failure_kind' "$T/o13/gemini-pro.meta.json")" "print_timeout"
assert_eq "agy print-timeout marks timed_out=true so the runlog warning sees it" \
  "$(jq -r '.timed_out' "$T/o13/gemini-pro.meta.json")" "true"
assert_eq "agy print-timeout is NOT misfiled as empty_output" \
  "$(jq -r 'select(.failure_kind == "empty_output") | "LEAKED"' "$T/o13/gemini-pro.meta.json")" ""
assert_eq "print-timeout maps to status timed_out in the runlog" \
  "$(jq -c '. + {status: (if .timed_out == true then "timed_out"
                          elif .failure_kind == "quota_exhausted" then "quota"
                          elif .failure_kind == "headless_permission_denied" then "permission_denied"
                          elif .exit_code == 0 and (.output_bytes // 0) > 0 then "ok"
                          elif .exit_code == 0 then "empty"
                          else "failed" end)} | .status' "$T/o13/gemini-pro.meta.json")" '"timed_out"'

# A non-timeout nonzero exit must NOT be swallowed by the print_timeout branch.
cat >"$T/bin/agy" <<'SHIM'
#!/bin/sh
if [ "$1" = "models" ]; then printf "Gemini 3.5 Flash (High)\nGemini Hydrogen (XHigh)\n"; exit 0; fi
printf 'Error: something else entirely\n' >&2
exit 1
SHIM
chmod +x "$T/bin/agy"
bash "$S/run_reviewers.sh" --base main --out "$T/o14" --reviewers gemini-pro --timeout 60 >/dev/null 2>&1 || true
assert_eq "unrelated agy failure does not claim print_timeout" \
  "$(jq -r '.failure_kind' "$T/o14/gemini-pro.meta.json")" "null"
assert_eq "unrelated agy failure stays timed_out=false" \
  "$(jq -r '.timed_out' "$T/o14/gemini-pro.meta.json")" "false"

# [pin: 2026-12-19, #273 — agy renamed its models and refused the old names in
# ~3s; every round recorded failure_kind null and spent a retry on it.]
cat >"$T/bin/agy" <<'SHIM'
#!/bin/sh
if [ "$1" = "models" ]; then printf "Gemini 3.5 Flash (High)\nGemini Hydrogen (XHigh)\n"; exit 0; fi
printf 'error: invalid model selection (--model "X" --effort ""): model X is not recognized as a known model or custom model in settings\n' >&2
exit 1
SHIM
chmod +x "$T/bin/agy"
printf 'x\tGemini Neon (XHigh)\ny\tGemini Hydrogen (XHigh)\n' >"$T/o14b.models"
CROSS_REVIEW_AGY_MODELS_CACHE="$T/o14b.models" bash "$S/run_reviewers.sh" --base main --out "$T/o14b" --reviewers gemini-pro --timeout 60 >/dev/null 2>"$T/o14b.err" || true
assert_eq "a model name agy refuses stamps model_unrecognized" \
  "$(jq -r '.failure_kind' "$T/o14b/gemini-pro.meta.json")" "model_unrecognized"
assert_contains "... says where to fix it" "$(cat "$T/o14b.err")" "reviewer_profiles.json"
assert_eq "... and is not retried" "$(ls "$T/o14b"/gemini-pro.attempt2.* 2>/dev/null | wc -l | tr -d ' ')" "0"
assert_eq "... and the cached list that still named it is dropped" "$([[ -e "$T/o14b.models" ]] && echo kept || echo dropped)" "dropped"
printf 'x\tSome Other Model\n' >"$T/o14b.models"
CROSS_REVIEW_AGY_MODELS_CACHE="$T/o14b.models" bash "$S/run_reviewers.sh" --base main --out "$T/o14b2" --reviewers gemini-pro --timeout 60 >/dev/null 2>&1 || true
assert_eq "... while a list that did not name it is kept" "$([[ -e "$T/o14b.models" ]] && echo kept || echo dropped)" "kept"
# agy's other model refusal is not a rename and keeps its own (null) reading.
cat >"$T/bin/agy" <<'SHIM'
#!/bin/sh
if [ "$1" = "models" ]; then printf "Gemini 3.5 Flash (High)\nGemini Hydrogen (XHigh)\n"; exit 0; fi
printf 'error: invalid model selection: --effort is not supported for model X\n' >&2
exit 1
SHIM
chmod +x "$T/bin/agy"
bash "$S/run_reviewers.sh" --base main --out "$T/o14c" --reviewers gemini-pro --timeout 60 >/dev/null 2>&1 || true
assert_eq "an --effort refusal is not model_unrecognized" \
  "$(jq -r '.failure_kind' "$T/o14c/gemini-pro.meta.json")" "null"

# Per-attempt artifacts must survive the retry that overwrites the canonical
# paths — without them attempt 1's cause is unknowable (this flake took a
# rebuild of the evidence trail to diagnose).
assert_eq "attempt-stamped meta.json is preserved for forensics" \
  "$(jq -r '.failure_kind' "$T/o13/gemini-pro.attempt1.meta.json" 2>/dev/null)" "print_timeout"

# Silent agy (no log line, no stderr) must STILL classify as empty_output —
# the new branch must not swallow the genuine expired-auth case.
cat >"$T/bin/agy" <<'SHIM'
#!/bin/sh
if [ "$1" = "models" ]; then printf "Gemini 3.5 Flash (High)\nGemini Hydrogen (XHigh)\n"; exit 0; fi
exit 0
SHIM
chmod +x "$T/bin/agy"
bash "$S/run_reviewers.sh" --base main --out "$T/o12" --reviewers gemini-pro --timeout 60 >/dev/null 2>&1 || true
assert_eq "silent agy still classifies as empty_output (auth path intact)" \
  "$(jq -r '.failure_kind' "$T/o12/gemini-pro.meta.json")" "empty_output"

printf '#!/bin/sh\nif [ "$1" = "models" ]; then printf "Gemini 3.5 Flash (High)\\nGemini Hydrogen (XHigh)\\n"; fi\n' >"$T/bin/agy"
chmod +x "$T/bin/agy"

echo "── analyze_runlog.sh contaminated-window NOTE (raw vs clean timeout rate) ──"
# [pin: PR #27 pass 1, minimax M2 — a window whose timeouts are all
# sleep-killed must emit an informational NOTE, not a WARN demanding tuning.]
CONTAMLOG="$T/contam-runlog.jsonl"
cat >"$CONTAMLOG" <<'EOF'
{"ts":"2026-07-03T01:00:00Z","reviewers":{"north":{"status":"ok","exit_code":0,"duration_s":300,"output_bytes":10,"timeout_budget_s":600}}}
{"ts":"2026-07-03T02:00:00Z","reviewers":{"north":{"status":"timed_out","exit_code":124,"duration_s":926,"output_bytes":0,"timeout_budget_s":600}}}
{"ts":"2026-07-03T03:00:00Z","reviewers":{"north":{"status":"timed_out","exit_code":124,"duration_s":930,"output_bytes":0,"timeout_budget_s":600}}}
EOF
CONTAM_OUT="$(CROSS_REVIEW_RUNLOG="$CONTAMLOG" bash "$S/analyze_runlog.sh" --mode warn 2>&1)"
assert_contains "sleep-contaminated timeout window notes, not warns" "$CONTAM_OUT" "NOTE: north raw timeout rate 66"
case "$CONTAM_OUT" in
  *"WARN: north timed out"*) bad "contaminated window still fires a tuning WARN" ;;
  *) ok "no tuning WARN from contaminated window" ;;
esac

echo "── kimi27 rotation seat (direct-Moonshot, draw_boost) ──"
# [pin: 2026-07-03, per Gabriel — kimi-k2.7-code joins the rotation pool as a
# direct-Moonshot seat (NOT an OpenRouter fallback; the no-OR-for-first-party
# policy is untouched) with a draw_boost so it is selected frequently while it
# earns leaderboard data. Retired 2026-07-12 (10 sampled runs, score 72) — the
# profile's draw_boost dropped from 2.5 to 1.0, so this now pins the boost
# mechanism being a true no-op at 1.0, not the earlier forced-sampling weight.]
DETECT_OUT="$(bash "$S/detect_reviewers.sh")"
assert_eq "detect reports kimi27 available with Moonshot key" \
  "$(jq -r '.kimi27' <<<"$DETECT_OUT")" "true"
BOOST_ERR="$T/boost.err"
CROSS_REVIEW_RUNLOG="$FIXLOG" bash "$S/select_roster.sh" --seed 42 >/dev/null 2>"$BOOST_ERR"
# BENCHED 2026-08-22 (per Gabriel): kimi27 left the draw pool when the kimi
# baseline took over kimi-k2.7-code via cli_model_alias -- with tools, which
# this diff-only seat lacked -- making it redundant on a provider that votes
# once regardless. So this assertion is INVERTED: it used to pin that the seat
# is drawn, and now pins that it is not. The seat itself still exists and still
# detects (asserted above); only the draw changed.
if grep -q 'kimi27' "$BOOST_ERR"; then
  bad "kimi27 is being offered as a candidate again -- it was benched 2026-08-22"
else
  ok "kimi27 is benched: detected but never drawn"
fi
# The "retired boost is a no-op at 1.0" mechanism this block was written to pin
# now rests entirely on `spark` below, the unboosted control. Neither Moonshot
# seat can carry it any more: kimi27 was benched 2026-08-22 and kimi3 on
# 2026-09-01, and a benched seat produces no candidate line to measure. If
# spark ever takes a draw_boost, repoint this to another unboosted seat rather
# than editing the expected number.
# rookie base weight = max(50,15) * (1 + 0.5/sqrt(1)) / (1 + 0/240) = 75.0.
# The control seat must carry NO draw_boost; nemotron held this role until it
# took a 2.5 boost on 2026-08-14.
assert_contains "unboosted rookie weight unchanged" \
  "$(grep 'spark' "$BOOST_ERR")" "weight=75.0"

# draw_boost 0 means NEVER DRAWN, and it has to be enforced at the weight, not
# just written in the profile. Regression pin for a real bug found 2026-08-27:
# the awk guard read `if (boost <= 0) boost = 1`, which was meant to defend
# against a malformed field but silently handed a seat pinned to 0 the FULL
# default weight -- the precise opposite of the profile, and invisible unless
# you counted draws across dozens of rounds. nemotron was benched at 0 and kept
# being drawn. Both halves are pinned below because fixing only the first half
# (honour 0) would reintroduce the second (garbage must still default to 1).
BOOST0_ERR="$T/boost0.err"
BOOST0_PROF="$T/boost0_profiles.json"
jq '.spark.draw_boost = 0' "$SKILL_DIR/references/reviewer_profiles.json" > "$BOOST0_PROF"
CROSS_REVIEW_PROFILES_FILE="$BOOST0_PROF" CROSS_REVIEW_RUNLOG="$FIXLOG" \
  bash "$S/select_roster.sh" --seed 42 >/dev/null 2>"$BOOST0_ERR"
BOOST0_LINE="$(grep ' spark ' "$BOOST0_ERR" || true)"
if [[ "$BOOST0_LINE" == *"weight=0.0"* ]]; then
  ok "draw_boost 0 produces weight 0 (a benched seat is truly benched)"
else
  bad "draw_boost 0 did not zero the weight -- got: ${BOOST0_LINE:-<no candidate line>}"
fi
# ...and the picker must actually skip a zero-weight candidate, not merely
# rank it last. 25 seeds is enough that a non-zero weight would surface.
BOOST0_DRAWN=0
for _s in $(seq 1 25); do
  if CROSS_REVIEW_PROFILES_FILE="$BOOST0_PROF" CROSS_REVIEW_RUNLOG="$FIXLOG" \
     bash "$S/select_roster.sh" --seed "$_s" --extras 4 2>/dev/null | grep -q 'spark'; then
    BOOST0_DRAWN=$((BOOST0_DRAWN + 1))
  fi
done
if [[ "$BOOST0_DRAWN" -eq 0 ]]; then
  ok "a draw_boost 0 seat is never selected across 25 seeds"
else
  bad "a draw_boost 0 seat was drawn in $BOOST0_DRAWN of 25 seeds"
fi
# The other half of the guard: a malformed boost is NOT a bench instruction.
# `$7 + 0` coerces "abc" to 0, so without a shape check a typo would silently
# retire a seat. Garbage must fall back to the 1.0 default weight of 75.0.
for _bad_boost in '"abc"' '-1' '""'; do
  BOOSTX_PROF="$T/boostx_profiles.json"
  jq ".spark.draw_boost = $_bad_boost" "$SKILL_DIR/references/reviewer_profiles.json" > "$BOOSTX_PROF"
  BOOSTX_ERR="$T/boostx.err"
  CROSS_REVIEW_PROFILES_FILE="$BOOSTX_PROF" CROSS_REVIEW_RUNLOG="$FIXLOG" \
    bash "$S/select_roster.sh" --seed 42 >/dev/null 2>"$BOOSTX_ERR"
  assert_contains "malformed draw_boost $_bad_boost falls back to the 1.0 default" \
    "$(grep ' spark ' "$BOOSTX_ERR")" "weight=75.0"
done
# no Moonshot key (env cleared, sandbox HOME has no key file) → honest skip
MOONSHOT_API_KEY= bash "$S/run_reviewers.sh" --base main --out "$T/o11" --reviewers kimi27 >/dev/null 2>"$T/k27skip.err"
assert_eq "kimi27 without a key exits 1 (all requested reviewers failed)" "$?" "1"
assert_contains "kimi27 skip names the missing key" "$(cat "$T/k27skip.err")" "Moonshot"
# same-provider convergence: kimi (baseline) + kimi27 agreeing is ONE provider vote
printf '{"exit_code": 0, "duration_s": 30, "timed_out": false, "output_bytes": 900, "attempt": 1, "timeout_budget_s": 600, "model": "kimi-k2.7-code", "cli": "moonshot", "failure_kind": null}\n' >"$RUN/raw/kimi27.meta.json"
cat >"$T/k27-findings.json" <<'EOF'
{"findings":[
 {"id":"m1","file":"a.sh","line":1,"claim":"x","sources":["kimi","kimi27"],"factcheck":{"verdict":"keep"}},
 {"id":"m2","file":"a.sh","line":2,"claim":"y","sources":["kimi27","codex"],"factcheck":{"verdict":"keep"}}
]}
EOF
K27LOG="$T/k27-runlog.jsonl"
CROSS_REVIEW_RUNLOG="$K27LOG" bash "$S/append_runlog.sh" \
  --run-dir "$RUN" --project test --base main --pr - --pass 1 \
  --verdict CLEAN --convergent 1 --top "-" --findings "$T/k27-findings.json" >/dev/null 2>&1
assert_eq "kimi27 telemetry lands in the runlog" \
  "$(tail -1 "$K27LOG" | jq -r '.reviewers.kimi27.status')" "ok"
assert_eq "kimi+kimi27 agreement is NOT cross-provider convergent" \
  "$(tail -1 "$K27LOG" | jq -r '.reviewers.kimi27.findings_convergent')" "1"
rm -f "$RUN/raw/kimi27.meta.json"
# request body: usage:{include:true} is an OpenRouter extension — the moonshot
# cli path must omit it (codex P2 falsified-as-worded but accepted as hygiene,
# PR #29 pass 1). The shim key makes curl fail fast; the body file is written
# BEFORE curl runs, so this asserts offline on the file, not the network.
bash "$S/run_reviewers.sh" --base main --out "$T/o12" --reviewers kimi27 --timeout 15 >/dev/null 2>&1 || true
if [[ -f "$T/o12/kimi27.request.json" ]]; then
  assert_eq "moonshot request body omits OpenRouter usage extension" \
    "$(jq 'has("usage")' "$T/o12/kimi27.request.json")" "false"
else
  bad "kimi27 request body was never written"
fi
# detect positional coupling: clearing ONLY the moonshot key must flip kimi27
# to false while the OR pool stays true (kimi+kat convergent nit — pins the
# printf arg mapping empirically, not just by comment)
DETECT2="$(MOONSHOT_API_KEY= bash "$S/detect_reviewers.sh")"
assert_eq "no moonshot key → kimi27 false" "$(jq -r '.kimi27' <<<"$DETECT2")" "false"
assert_eq "no moonshot key → OR pool unaffected" "$(jq -r '.glm' <<<"$DETECT2")" "true"

echo "── kimi3 rotation seat (direct-Moonshot K3, draw_boost) ──"
# [pin: 2026-07-18, per Gabriel — kimi-k3 (Moonshot's flagship, released
# 2026-07-16) joins the rotation pool as a second direct-Moonshot seat,
# same billing rail as kimi27 and the kimi baseline (NOT an OpenRouter
# fallback). Carries draw_boost 2.5 while it earns leaderboard data, same
# bring-up pattern as kimi27.]
DETECT_OUT3="$(bash "$S/detect_reviewers.sh")"
assert_eq "detect reports kimi3 available with Moonshot key" \
  "$(jq -r '.kimi3' <<<"$DETECT_OUT3")" "true"
assert_eq "detect still reports kimi27 available (positional coupling check)" \
  "$(jq -r '.kimi27' <<<"$DETECT_OUT3")" "true"
BOOST_ERR3="$T/boost3.err"
CROSS_REVIEW_RUNLOG="$FIXLOG" bash "$S/select_roster.sh" --seed 42 >/dev/null 2>"$BOOST_ERR3"
# BENCHED 2026-09-01 (per Gabriel): kimi3 left the draw pool on the cost read
# in docs/investigation-cr-model-cost-2026-08-29.md -- same redundancy argument
# that benched kimi27 (Moonshot votes once regardless), plus ~$5.20 per kept
# finding against kimi27's ~$0.41. So this assertion is INVERTED, exactly as
# kimi27's was: it used to pin that the seat is drawn, now it pins that it is
# not. The seat still exists and still detects (asserted above); only the draw
# changed. With kimi3 benched too, NO seat rides the has_moonshot pool gate --
# if you re-add one, restore a positive draw assertion here.
if grep -q 'kimi3' "$BOOST_ERR3"; then
  bad "kimi3 is being offered as a candidate again -- it was benched 2026-09-01"
else
  ok "kimi3 is benched: detected but never drawn"
fi
# What this pins is that draw_boost actually MULTIPLIES the drawn weight --
# kimi3 was only ever the vehicle, and its boost was retired to 1.0 on
# 2026-08-22 (per Gabriel: enough data gathered), which broke this assertion.
# Repointed to `inkling`, a seat that genuinely still carries 2.5. THE SEAT
# NAMED HERE MUST BE ONE WITH draw_boost 2.5 AND NO RUNLOG HISTORY -- when
# inkling's boost is retired in turn, repoint again rather than editing the
# expected number, or this stops testing the multiplier at all. Same failure
# the deepseek/nemotron swap caused on 2026-08-14.
# rookie base weight = max(50,15) * (1 + 0.5/sqrt(1)) / (1 + 0/240) = 75.0;
# draw_boost 2.5 → 75.0 * 2.5 = 187.5.
assert_contains "a boosted rookie seat's weight reflects its draw_boost (inkling, 2.5)" \
  "$(grep 'inkling ' "$BOOST_ERR3")" "weight=187.5"
# The "retired boost is a no-op at 1.0" half of this block moved out on
# 2026-09-01 when kimi3 was benched -- a benched seat produces no candidate
# line to measure, the same way kimi27 stopped being able to carry it. The
# unboosted-weight control lives on `spark` (weight=75.0) in the kimi27 block
# above; keep it there.
# no Moonshot key (env cleared, sandbox HOME has no key file) → honest skip
MOONSHOT_API_KEY= bash "$S/run_reviewers.sh" --base main --out "$T/o13" --reviewers kimi3 >/dev/null 2>"$T/k3skip.err"
assert_eq "kimi3 without a key exits 1 (all requested reviewers failed)" "$?" "1"
assert_contains "kimi3 skip names the missing key" "$(cat "$T/k3skip.err")" "Moonshot"
# same-provider convergence: kimi (baseline) + kimi3 agreeing is ONE provider vote
printf '{"exit_code": 0, "duration_s": 30, "timed_out": false, "output_bytes": 900, "attempt": 1, "timeout_budget_s": 600, "model": "kimi-k3", "cli": "moonshot", "failure_kind": null}\n' >"$RUN/raw/kimi3.meta.json"
cat >"$T/k3-findings.json" <<'EOF'
{"findings":[
 {"id":"n1","file":"a.sh","line":1,"claim":"x","sources":["kimi","kimi3"],"factcheck":{"verdict":"keep"}},
 {"id":"n2","file":"a.sh","line":2,"claim":"y","sources":["kimi3","codex"],"factcheck":{"verdict":"keep"}}
]}
EOF
K3LOG="$T/k3-runlog.jsonl"
CROSS_REVIEW_RUNLOG="$K3LOG" bash "$S/append_runlog.sh" \
  --run-dir "$RUN" --project test --base main --pr - --pass 1 \
  --verdict CLEAN --convergent 1 --top "-" --findings "$T/k3-findings.json" >/dev/null 2>&1
assert_eq "kimi3 telemetry lands in the runlog" \
  "$(tail -1 "$K3LOG" | jq -r '.reviewers.kimi3.status')" "ok"
assert_eq "kimi+kimi3 agreement is NOT cross-provider convergent" \
  "$(tail -1 "$K3LOG" | jq -r '.reviewers.kimi3.findings_convergent')" "1"
rm -f "$RUN/raw/kimi3.meta.json"
# request body: usage:{include:true} is an OpenRouter extension — the moonshot
# cli path must omit it, same hygiene as kimi27.
bash "$S/run_reviewers.sh" --base main --out "$T/o14" --reviewers kimi3 --timeout 15 >/dev/null 2>&1 || true
if [[ -f "$T/o14/kimi3.request.json" ]]; then
  assert_eq "moonshot request body omits OpenRouter usage extension" \
    "$(jq 'has("usage")' "$T/o14/kimi3.request.json")" "false"
else
  bad "kimi3 request body was never written"
fi
# detect positional coupling: clearing ONLY the moonshot key must flip BOTH
# kimi27 and kimi3 to false while the OR pool stays true.
DETECT3="$(MOONSHOT_API_KEY= bash "$S/detect_reviewers.sh")"
assert_eq "no moonshot key → kimi3 false" "$(jq -r '.kimi3' <<<"$DETECT3")" "false"
assert_eq "no moonshot key → kimi27 false" "$(jq -r '.kimi27' <<<"$DETECT3")" "false"
assert_eq "no moonshot key → OR pool unaffected" "$(jq -r '.glm' <<<"$DETECT3")" "true"

echo "── doc-narrative caution note (text-only reviewers, PR #350 class) ──"
# [pin: PR #350 (2026-07-05) — devstral replayed 9 of 12 findings, and
# deepseek 4 of 5, from an in-diff investigation doc's PROSE description of
# PRE-FIX bugs, reporting them as live findings. codex+kimi (agentic, with
# file-reading tools) were not fooled — they could check whether the
# described bugs were actually still present. Text-only reviewers (kimi +
# the OpenRouter pool, including kimi27) get an explicit caution injected
# into the prompt whenever the diff touches a doc/markdown file. Detection is
# by FILE EXTENSION, not prose content — content-sniffing for "bug language"
# needs unbounded phrasing coverage and is the same fragile-heuristic trap
# output_no_verdict already warns against.]
git checkout -qb docbranch main
printf 'bug: X used to crash before the fix was applied\n' >investigation.md
git add investigation.md
git -c user.email=t@t -c user.name=t commit -qm "add investigation doc"

# kimi: prompt goes over stdin, not a file — capture it via a shim variant
# that tees stdin before answering, so the assertion reads real prompt text
# rather than trusting the wiring by inspection.
cat >"$T/bin/kimi" <<'SHIM'
#!/bin/sh
cat >"${KIMI_STDIN_CAPTURE:-/dev/null}"
printf "shim review: no findings\n"
SHIM
chmod +x "$T/bin/kimi"

KIMI_STDIN_CAPTURE="$T/kimi-stdin-doc.txt" bash "$S/run_reviewers.sh" --base main --out "$T/o16" --reviewers kimi --timeout-kimi 30 >/dev/null 2>&1
assert_contains "kimi prompt warns on doc-narrative risk (.md in diff)" \
  "$(cat "$T/kimi-stdin-doc.txt" 2>/dev/null)" "documentation/markdown"

# negative case: feat's diff (thousands of numbered lines in f.txt) has no
# doc/markdown file — the caution must NOT fire on an ordinary code diff.
git checkout -q feat
KIMI_STDIN_CAPTURE="$T/kimi-stdin-nodoc.txt" bash "$S/run_reviewers.sh" --base main --out "$T/o17" --reviewers kimi --timeout-kimi 30 >/dev/null 2>&1
case "$(cat "$T/kimi-stdin-nodoc.txt" 2>/dev/null)" in
  *"documentation/markdown"*) bad "kimi prompt warns even without doc files in the diff" ;;
  *) ok "no doc-narrative note when diff has no doc files" ;;
esac

# openrouter-pool path shares the same prompt-building function — one probe
# (glm) confirms the wiring reaches it too, not just kimi's separate runner.
git checkout -q docbranch
bash "$S/run_reviewers.sh" --base main --out "$T/o18" --reviewers glm --timeout 15 >/dev/null 2>&1 || true
assert_contains "openrouter-pool prompt (glm) warns on doc-narrative risk" \
  "$(jq -r '.messages[0].content' "$T/o18/glm.request.json" 2>/dev/null)" "documentation/markdown"

printf '#!/bin/sh\ncat >/dev/null 2>&1 || true\nprintf "shim review: no findings\\n"\n' >"$T/bin/kimi"
git branch -D docbranch >/dev/null 2>&1
git checkout -q feat

echo "── doc-narrative caution: brace-compressed rename + 50-file cap (codex P2/P3) ──"
# [pin: PR #30 pass 1, codex — both FALSIFIED against real git output before
# being accepted (parent direct-source verification): git diff --stat
# compresses a rename as "docs/{old.txt => new.md} | 1 +" (the ".md" is
# followed by "}", not whitespace/EOL — the original regex missed it), and
# `head -50` on --stat can truncate a doc file past the cutoff on a >50-file
# diff — exactly the false-negative this feature exists to prevent. Fixed by
# switching detection from the capped --stat display to an uncapped
# `git diff --name-only` file list (one clean path per line, no brace
# compression, no cap).]
cat >"$T/bin/kimi" <<'SHIM'
#!/bin/sh
cat >"${KIMI_STDIN_CAPTURE:-/dev/null}"
printf "shim review: no findings\n"
SHIM
chmod +x "$T/bin/kimi"
git checkout -qb renamebranch main
git mv f.txt renamed-doc.md 2>/dev/null || git mv f.txt docs.md
git -c user.email=t@t -c user.name=t commit -qam "rename to markdown"
KIMI_STDIN_CAPTURE="$T/kimi-stdin-rename.txt" bash "$S/run_reviewers.sh" --base main --out "$T/o19" --reviewers kimi --timeout-kimi 30 >/dev/null 2>&1
assert_contains "brace-compressed rename to .md still triggers the caution" \
  "$(cat "$T/kimi-stdin-rename.txt" 2>/dev/null)" "documentation/markdown"
git checkout -q feat
git branch -D renamebranch >/dev/null 2>&1

git checkout -qb capbranch main
for _i in $(seq 1 55); do echo "x" >"cap$_i.ts"; done
git add . && git -c user.email=t@t -c user.name=t commit -qm "55 code files"
git checkout -qb capbranch2 capbranch
for _i in $(seq 1 55); do echo "y" >"cap$_i.ts"; done
echo "doc content" >zzz-late-doc.md
git add . && git -c user.email=t@t -c user.name=t commit -qm "55 code files + 1 late doc file"
KIMI_STDIN_CAPTURE="$T/kimi-stdin-cap.txt" bash "$S/run_reviewers.sh" --base capbranch --out "$T/o20" --reviewers kimi --timeout-kimi 30 >/dev/null 2>&1
assert_contains "doc file past the 50-file --stat cap still triggers the caution" \
  "$(cat "$T/kimi-stdin-cap.txt" 2>/dev/null)" "documentation/markdown"
git checkout -q feat
git branch -D capbranch capbranch2 >/dev/null 2>&1

# [pin: PR #30 pass 2, codex — FALSIFIED-then-confirmed against real git
# output: `git diff --name-only` drops the SOURCE path on a rename, showing
# only the destination ("investigation.md => notes.txt" becomes just
# "notes.txt"). If the doc is renamed to a non-doc extension WITH edits, the
# extension check on the destination alone misses it entirely — even though
# the diff hunk still carries every line of the original doc's prose as
# context/removed lines. `--name-status` reports BOTH paths for a rename
# (tab-separated: "R083\told.md\tnew.txt"), so the same extension regex
# catches the source column too.]
git checkout -qb revrename-base main
printf 'bug: X used to crash before the fix was applied\nmore prose\n' >investigation2.md
git add investigation2.md
git -c user.email=t@t -c user.name=t commit -qm "add investigation doc (base)"
git checkout -qb revrename-feat revrename-base
git mv investigation2.md notes2.txt
printf 'bug: X used to crash before the fix was applied\nmore prose\nan added line\n' >notes2.txt
git -c user.email=t@t -c user.name=t commit -qam "rename doc to non-doc extension with an edit"
KIMI_STDIN_CAPTURE="$T/kimi-stdin-revrename.txt" bash "$S/run_reviewers.sh" --base revrename-base --out "$T/o21" --reviewers kimi --timeout-kimi 30 >/dev/null 2>&1
assert_contains "doc renamed away to a non-doc extension (with edit) still triggers the caution" \
  "$(cat "$T/kimi-stdin-revrename.txt" 2>/dev/null)" "documentation/markdown"
git checkout -q feat
git branch -D revrename-base revrename-feat >/dev/null 2>&1

printf '#!/bin/sh\ncat >/dev/null 2>&1 || true\nprintf "shim review: no findings\\n"\n' >"$T/bin/kimi"

echo "── standalone suites: json-output / score / report-block / digest ──"
# Each standalone suite exits 0 all-green, 1 on any failure; fold into this
# harness as one assertion per suite so CI stays a single entrypoint.
# One list, used here AND by the auto-discovery loop near the end of this
# file, so the two can never drift (kimi, PR #120 review).
LEGACY_SUITES=(test_json_output test_score_findings test_report_block test_digest test_snapshot test_file_context test_or_timeout_meta test_profiles test_leaderboard_events test_fix_safety test_secret_content_scan test_tool_loop test_tool_policy)
for suite in "${LEGACY_SUITES[@]}"; do
  if [[ -f "$SKILL_DIR/tests/$suite.sh" ]]; then
    if bash "$SKILL_DIR/tests/$suite.sh" >"$T/$suite.log" 2>&1; then
      ok "$suite suite green ($(grep -oE '[0-9]+ passed' "$T/$suite.log" | tail -1))"
    else
      bad "$suite suite failed — FAILs: $(grep -E '^  FAIL' "$T/$suite.log" | head -3 | tr '\n' ' ') tail: $(tail -1 "$T/$suite.log")"
    fi
  else
    bad "$suite.sh missing from tests/"
  fi
done

echo "── model slugs have exactly one source of truth ──"
# [pin: 2026-08-03 — run_reviewers.sh used to carry a literal `<slug>_model=`
# per reviewer that reviewer_profiles.json then overrode. The literals were
# therefore never used, rotted silently, and misled anyone fixing a rename in
# the wrong file: poolside/laguna-m.1 and mistralai/devstral-2512 were both
# delisted upstream while still named in the script. There must be no second
# copy, and a reviewer with no profile model must fail loudly, not guess.]
assert_eq "run_reviewers.sh carries no model-slug literals" \
  "$(grep -cE '^[a-z0-9_]+_model="' "$SKILL_DIR/scripts/run_reviewers.sh" || true)" "0"
assert_contains "models resolve from reviewer_profiles.json" \
  "$(cat "$SKILL_DIR/scripts/run_reviewers.sh")" 'profile_get "$_r" model'

# A profile with no `.model` must skip the reviewer with a named failure_kind
# rather than POSTing an empty model and reading the 404 as unreliability.
# The live profile is not mutated: the fixture copy is handed to the script
# via CROSS_REVIEW_PROFILES_FILE (#136).
jq 'del(.glm.model)' "$SKILL_DIR/references/reviewer_profiles.json" >"$T/profiles_nomodel.json"
CROSS_REVIEW_PROFILES_FILE="$T/profiles_nomodel.json" OPENROUTER_API_KEY=test-key bash "$S/run_reviewers.sh" --base main --out "$T/o17" --reviewers glm --timeout 60 >/dev/null 2>"$T/o17.err" || true
assert_eq "a reviewer with no profile model stamps no_model_configured" \
  "$(jq -r '.failure_kind' "$T/o17/glm.meta.json" 2>/dev/null)" "no_model_configured"
assert_contains "the skip names the file to edit" \
  "$(cat "$T/o17.err")" "reviewer_profiles.json"

echo "── delisted OpenRouter slugs are caught before the round ──"
# [pin: 2026-08-03 — poolside/laguna-m.1 was delisted upstream and burned a
# round as a 1s 404 that looked like reviewer flakiness. The validator turns
# that into a preflight warning.]
val_home="$T/valhome"
mkdir -p "$val_home/.cross-review/cache"
printf 'z-ai/glm-5.2\npoolside/laguna-s-2.1\n' >"$val_home/.cross-review/cache/or_models.txt"
# Seed the catalog cache too. The validator refetches when EITHER cache file is
# missing, and https://openrouter.ai/api/v1/models answers without a real key —
# so with only or_models.txt here this block silently replaced the fixture with
# the live catalog and asserted against whatever OpenRouter listed that day
# (2026-11-14: `.missing` came back 2, not 1). An empty catalog keeps the run
# offline and gives the pricing-drift pass nothing to report.
printf '[]\n' >"$val_home/.cross-review/cache/or_catalog.json"
cat >"$T/val_profiles.json" <<'JSON'
{
  "glm":    { "cli": "openrouter", "model": "z-ai/glm-5.2" },
  "laguna": { "cli": "openrouter", "model": "poolside/laguna-s-2.1" },
  "ghost":  { "cli": "openrouter", "model": "vendor/deleted-model-9" },
  "codex":  { "cli": "codex", "model": "n/a" }
}
JSON
val_out="$(HOME="$val_home" OPENROUTER_API_KEY=test-key bash "$SKILL_DIR/scripts/validate_or_models.sh" --profiles "$T/val_profiles.json" 2>&1 >/dev/null)"
assert_contains "validator warns about a delisted slug" "$val_out" "vendor/deleted-model-9"
assert_eq "validator stays silent about live slugs" \
  "$(printf '%s' "$val_out" | grep -c 'glm-5.2' || true)" "0"
assert_eq "validator ignores non-OpenRouter lanes" \
  "$(printf '%s' "$val_out" | grep -c 'codex' || true)" "0"
assert_eq "--no-fetch with a cold cache is silent and exits 0" \
  "$(HOME="$T/coldhome" OPENROUTER_API_KEY=test-key bash "$SKILL_DIR/scripts/validate_or_models.sh" --profiles "$T/val_profiles.json" --no-fetch 2>&1; echo "rc=$?")" "rc=0"
assert_contains "the dispatch preflight never fetches (no HTTP in front of the reviewers)" \
  "$(cat "$SKILL_DIR/scripts/run_reviewers.sh")" 'validate_or_models.sh" --no-fetch'
val_json="$(HOME="$val_home" OPENROUTER_API_KEY=test-key bash "$SKILL_DIR/scripts/validate_or_models.sh" --profiles "$T/val_profiles.json" --json 2>/dev/null)"
assert_eq "validator reports the missing count in --json" \
  "$(printf '%s' "$val_json" | jq -r '.missing')" "1"
HOME="$val_home" OPENROUTER_API_KEY=test-key bash "$SKILL_DIR/scripts/validate_or_models.sh" --profiles "$T/val_profiles.json" --strict >/dev/null 2>&1
assert_eq "--strict exits 1 when a slug is missing" "$?" "1"
# Offline / no key must never block a round.
assert_eq "no key → validator exits 0 and says nothing" \
  "$(HOME="$T/emptyhome" OPENROUTER_API_KEY= bash "$SKILL_DIR/scripts/validate_or_models.sh" --profiles "$T/val_profiles.json" 2>&1; echo "rc=$?")" "rc=0"

echo "── attempt-stamped artifacts never merge as a second reviewer ──"
# [pin: 2026-08-03 — per-attempt forensics write <slug>.attempt<N>.stdout into
# the same raw/ dir. merge_raw_findings globbed *.stdout, so those counted as
# their own reviewer: for a JSON-emitting lane that would double-count findings
# and manufacture convergence between <slug> and <slug>.attempt1.]
mkdir -p "$T/rawdup"
printf '{"findings":[{"severity":"High","file":"a.ts","line":1,"snippet":"x","claim":"dup me"}]}\n' >"$T/rawdup/spark.stdout"
cp "$T/rawdup/spark.stdout" "$T/rawdup/spark.attempt1.stdout"
bash "$SKILL_DIR/scripts/merge_raw_findings.sh" --raw "$T/rawdup" --out "$T/rawdup/merged.json" >/dev/null 2>&1 || true
assert_eq "the same finding from an attempt copy is not merged twice" \
  "$(jq '.findings | length' "$T/rawdup/merged.json" 2>/dev/null)" "1"
assert_eq "sources name the reviewer once, not the attempt file too" \
  "$(jq -r '.findings[0].sources | length' "$T/rawdup/merged.json" 2>/dev/null)" "1"

echo "── agy shell gate is concurrency-safe (shared repo state) ──"
# [pin: codex P2, PR #41 pass 1 — install/remove used to be a plain
# backup-and-replace of the repo's shared .agents/hooks.json. Two runs against
# the same repo would interleave: A installs, B backs up A's temporary gate as
# if it were the user's file, A restores the real original (killing B's gate
# mid-review), B restores A's temporary gate PERMANENTLY — leaving a hook that
# rewrites every command to `echo` for every agy session in that repo. The fix
# is a lock + holder refcount; these tests pin the two outcomes that matter.]
cat >"$T/bin/agy" <<'SHIM'
#!/bin/sh
if [ "$1" = "models" ]; then printf "gemini-3.5-flash-high\tGemini 3.5 Flash (High)\ngemini-4-hydrogen-xhigh\tGemini Hydrogen (XHigh)\n"; exit 0; fi
sleep 2
printf 'shim review: no findings\n'
exit 0
SHIM
chmod +x "$T/bin/agy"

# (a) with a pre-existing hooks.json, two overlapping runs must both finish and
#     leave the user's file byte-identical.
mkdir -p "$REPO/.agents"
printf '{"my-own-hook": {"PreToolUse": []}}\n' >"$REPO/.agents/hooks.json"
gate_orig_sum="$(shasum "$REPO/.agents/hooks.json" | awk '{print $1}')"
( bash "$S/run_reviewers.sh" --base main --out "$T/oc1" --reviewers gemini-pro --timeout 60 >/dev/null 2>&1 ) &
gate_p1=$!
( bash "$S/run_reviewers.sh" --base main --out "$T/oc2" --reviewers gemini-pro --timeout 60 >/dev/null 2>&1 ) &
gate_p2=$!
wait "$gate_p1" "$gate_p2" 2>/dev/null || true
assert_eq "overlapping runs leave the repo's own hooks.json untouched" \
  "$(shasum "$REPO/.agents/hooks.json" 2>/dev/null | awk '{print $1}')" "$gate_orig_sum"
assert_eq "no gate rule is left behind in the user's hooks.json" \
  "$(grep -c 'cross-review-shell-gate' "$REPO/.agents/hooks.json" 2>/dev/null || true)" "0"
assert_eq "no holder/lock residue after both runs" \
  "$(ls -A "$REPO/.agents" 2>/dev/null | grep -c 'cross-review-gate' || true)" "0"
rm -f "$REPO/.agents/hooks.json"; rmdir "$REPO/.agents" 2>/dev/null || true

# (b) with no pre-existing hooks.json, two overlapping runs must remove the
#     gate entirely — a stale gate silently neuters every agy session there.
( bash "$S/run_reviewers.sh" --base main --out "$T/oc3" --reviewers gemini-pro --timeout 60 >/dev/null 2>&1 ) &
gate_p3=$!
( bash "$S/run_reviewers.sh" --base main --out "$T/oc4" --reviewers gemini-pro --timeout 60 >/dev/null 2>&1 ) &
gate_p4=$!
wait "$gate_p3" "$gate_p4" 2>/dev/null || true
assert_eq "overlapping runs leave no stale gate behind" \
  "$([[ -f "$REPO/.agents/hooks.json" ]] && echo LEFTOVER || echo clean)" "clean"

# (c2) crash recovery: when every registered holder is dead, hooks.json on disk
#      is the dead run's GATE and .cross-review-gate.orig is the user's real
#      file. The new run must not mistake the gate for the original, or its own
#      cleanup restores the gate permanently.
#      [pin: codex P1, PR #41 pass 2]
mkdir -p "$REPO/.agents"
printf '{"my-own-hook": {"PreToolUse": []}}\n' >"$REPO/.agents/.cross-review-gate.orig"
crash_orig_sum="$(shasum "$REPO/.agents/.cross-review-gate.orig" | awk '{print $1}')"
printf '{"cross-review-shell-gate": {"PreToolUse": []}}\n' >"$REPO/.agents/hooks.json"
printf '999999\n' >"$REPO/.agents/.cross-review-gate.holders"   # PID that cannot be alive
bash "$S/run_reviewers.sh" --base main --out "$T/oc6" --reviewers gemini-pro --timeout 60 >/dev/null 2>&1 || true
assert_eq "crash recovery restores the user's ORIGINAL hooks.json, not the stale gate" \
  "$(shasum "$REPO/.agents/hooks.json" 2>/dev/null | awk '{print $1}')" "$crash_orig_sum"
rm -rf "$REPO/.agents"

# (c) a live holder must keep the gate installed — the last run out restores.
mkdir -p "$REPO/.agents"
sleep 120 & gate_live_pid=$!
printf '%s\n' "$gate_live_pid" >"$REPO/.agents/.cross-review-gate.holders"
printf '{"cross-review-shell-gate": {"PreToolUse": []}}\n' >"$REPO/.agents/hooks.json"
bash "$S/run_reviewers.sh" --base main --out "$T/oc5" --reviewers gemini-pro --timeout 60 >/dev/null 2>&1 || true
assert_eq "a run does not tear down a gate another live run is using" \
  "$([[ -f "$REPO/.agents/hooks.json" ]] && echo kept || echo REMOVED)" "kept"
kill "$gate_live_pid" 2>/dev/null || true
rm -rf "$REPO/.agents"

printf '#!/bin/sh\nif [ "$1" = "models" ]; then printf "Gemini 3.5 Flash (High)\\nGemini Hydrogen (XHigh)\\n"; fi\nprintf "shim review: no findings\\n"\n' >"$T/bin/agy"
chmod +x "$T/bin/agy"

echo "── agy gate message survives an apostrophe (shell quoting) ──"
# [pin: kimi Medium, PR #41 pass 1 — the message used to be hand-wrapped in bare
# single quotes, so editing it to contain an apostrophe would emit a malformed
# command line. Mutate the message and prove the emitted command is still valid.]
sed "s/^msg='SHELL DISABLED:/msg='don'\\''t run this; SHELL DISABLED:/" \
  "$SKILL_DIR/scripts/agy_shell_gate.sh" >"$T/gate_apos.sh"
chmod +x "$T/gate_apos.sh"
apos_out="$(printf '%s' '{"toolCall":{}}' | bash "$T/gate_apos.sh" 2>/dev/null)"
apos_cmd="$(printf '%s' "$apos_out" | jq -r '.overwrite.CommandLine' 2>/dev/null)"
assert_eq "gate JSON still parses with an apostrophe in the message" \
  "$(printf '%s' "$apos_out" | jq -r '.decision' 2>/dev/null)" "allow"
if bash -n -c "$apos_cmd" 2>/dev/null; then
  ok "generated echo is valid shell with an apostrophe in the message"
else
  bad "an apostrophe in the gate message produces a malformed command line"
fi

echo "── agy model detection survives the models-listing rename ──"
# [pin: 2026-08-03 — agy 1.1.10 changed `agy models` from display names
# ("Gemini Hydrogen (XHigh)") to slugs ("gemini-4-hydrogen-xhigh"). The detection
# grep matched only the old shape, so gemini-pro silently false-negatived out
# of every roster while the lap itself was perfectly healthy. Both shapes must
# match, in detect_reviewers.sh AND select_roster.sh.]
# Run the probe against a throwaway HOME so the fixtures never touch the real
# ~/.cross-review/cache — an interrupted run used to leave a fake model listing
# behind that later rounds would trust (kimi27 Low, PR #41 pass 1).
det_home="$T/dethome"
det_cache="$det_home/.cross-review/cache/agy_models.txt"
mkdir -p "$(dirname "$det_cache")"
for shape in "Gemini Hydrogen (XHigh)" "gemini-4-hydrogen-xhigh" "GEMINI-4-HYDROGEN-XHIGH" "gemini-hydrogen-xhigh" $'gemini-4-hydrogen-xhigh\tGemini Hydrogen (XHigh)'; do
  printf 'gemini-3.5-flash-high\n%s\n' "$shape" >"$det_cache"
  assert_eq "detect_reviewers sees gemini-pro in '$shape' listing" \
    "$(HOME="$det_home" PATH="$T/bin:$PATH" bash "$SKILL_DIR/scripts/detect_reviewers.sh" 2>/dev/null | jq -r '."gemini-pro"')" "true"
done
# A listing with no Pro entry at all must still report false — the match must
# not have been widened into "always true".
printf 'gemini-3.5-flash-high\ngemini-3.6-flash-low\n' >"$det_cache"
assert_eq "detect_reviewers reports gemini-pro false when no Pro model is listed" \
  "$(HOME="$det_home" PATH="$T/bin:$PATH" bash "$SKILL_DIR/scripts/detect_reviewers.sh" 2>/dev/null | jq -r '."gemini-pro"')" "false"
# A slug that only starts with a routed one is another model, version or not.
printf 'gemini-4-hydrogen-xhigh-preview\ngemini-hydrogen-xhigh-preview\n' >"$det_cache"
assert_eq "detect_reviewers does not take a -preview slug for the routed model" \
  "$(HOME="$det_home" PATH="$T/bin:$PATH" bash "$SKILL_DIR/scripts/detect_reviewers.sh" 2>/dev/null | jq -r '."gemini-pro"')" "false"
# [pin: 2026-12-19, #273 — agy renamed the display names and kept the slugs. A
# profile holding the OLD name derives the slug that is still listed, so the
# seat was offered although agy refuses the name. In a two-column listing the
# name itself must be listed.]
jq '."gemini-pro" |= (.routes |= map_values(sub("^Gemini "; "Gemini 4 ")) | .model |= sub("^Gemini "; "Gemini 4 "))' \
  "$SKILL_DIR/references/reviewer_profiles.json" >"$T/old-names.json"
printf 'gemini-4-neon-xhigh\tGemini Neon (XHigh)\ngemini-4-hydrogen-xhigh\tGemini Hydrogen (XHigh)\n' >"$det_cache"
assert_eq "detect_reviewers does not offer gemini-pro when only its slugs, not its names, are listed" \
  "$(HOME="$det_home" PATH="$T/bin:$PATH" CROSS_REVIEW_PROFILES_FILE="$T/old-names.json" bash "$SKILL_DIR/scripts/detect_reviewers.sh" 2>/dev/null | jq -r '."gemini-pro"')" "false"
assert_eq "... and offers it with the current names against the same listing" \
  "$(HOME="$det_home" PATH="$T/bin:$PATH" bash "$SKILL_DIR/scripts/detect_reviewers.sh" 2>/dev/null | jq -r '."gemini-pro"')" "true"
# A profile name that states a version must not match another version's slug.
printf 'gemini-5-neon-xhigh\ngemini-5-hydrogen-xhigh\ngemini-5-hydrogen-high\ngemini-5-hydrogen-medium\n' >"$det_cache"
assert_eq "detect_reviewers does not take a Gemini 5 slug for a 'Gemini 4' name" \
  "$(HOME="$det_home" PATH="$T/bin:$PATH" CROSS_REVIEW_PROFILES_FILE="$T/old-names.json" bash "$SKILL_DIR/scripts/detect_reviewers.sh" 2>/dev/null | jq -r '."gemini-pro"')" "false"
# Both scripts delegate the match to lib_agy_routes.sh, which derives the slug
# shape from each routed display name (model names live only in the profile).
assert_contains "select_roster delegates the match to the shared route matcher" \
  "$(cat "$SKILL_DIR/scripts/select_roster.sh")" 'agy_routes_listed'
assert_contains "the shared matcher matches the slug shape too" \
  "$(cat "$SKILL_DIR/scripts/lib_agy_routes.sh")" "slug="

echo "── agy silent model fallback is surfaced, not swallowed ──"
# [pin: 2026-08-03 — `agy --model` NEVER errors on an unrecognised string; it
# quietly serves the default (Flash). A renamed model would turn the deep Pro
# lap into a second Flash lap and the round would silently lose its provider
# diversity. The resolved model must be read back from agy's own log.]
cat >"$T/bin/agy" <<'SHIM'
#!/bin/sh
if [ "$1" = "models" ]; then printf "gemini-3.5-flash-high\tGemini 3.5 Flash (High)\ngemini-4-hydrogen-xhigh\tGemini Hydrogen (XHigh)\n"; exit 0; fi
while [ $# -gt 0 ]; do
  if [ "$1" = "--log-file" ]; then printf 'model_resolver.go:73] Resolving model Gemini 3.5 Flash (High)\n' >"$2"; fi
  shift
done
printf 'shim review: no findings\n'
exit 0
SHIM
chmod +x "$T/bin/agy"
bash "$S/run_reviewers.sh" --base main --out "$T/o15" --reviewers gemini-pro --timeout 60 >/dev/null 2>"$T/o15.err" || true
assert_eq "meta records the model agy actually resolved" \
  "$(jq -r '.model_resolved' "$T/o15/gemini-pro.meta.json")" "Gemini 3.5 Flash (High)"
assert_contains "a silent Flash fallback on the Pro lap warns loudly" \
  "$(cat "$T/o15.err")" "but agy resolved"
# Matching model => no warning, and the field still round-trips.
cat >"$T/bin/agy" <<'SHIM'
#!/bin/sh
if [ "$1" = "models" ]; then printf "gemini-3.5-flash-high\tGemini 3.5 Flash (High)\ngemini-4-hydrogen-xhigh\tGemini Hydrogen (XHigh)\n"; exit 0; fi
while [ $# -gt 0 ]; do
  if [ "$1" = "--log-file" ]; then printf 'model_resolver.go:73] Resolving model Gemini Hydrogen (XHigh)\n' >"$2"; fi
  shift
done
printf 'shim review: no findings\n'
exit 0
SHIM
chmod +x "$T/bin/agy"
bash "$S/run_reviewers.sh" --base main --out "$T/o16" --reviewers gemini-pro --gemini-pro-route hydrogen:xhigh --timeout 60 >/dev/null 2>"$T/o16.err" || true
assert_eq "no fallback warning when agy resolves the requested model" \
  "$(grep -c 'but agy resolved' "$T/o16.err" || true)" "0"
assert_eq "matching resolution is still recorded in meta" \
  "$(jq -r '.model_resolved' "$T/o16/gemini-pro.meta.json")" "Gemini Hydrogen (XHigh)"
printf '#!/bin/sh\nif [ "$1" = "models" ]; then printf "Gemini 3.5 Flash (High)\\nGemini Hydrogen (XHigh)\\n"; fi\n' >"$T/bin/agy"
chmod +x "$T/bin/agy"

echo "── agy shell gate (headless permission deadlock) ──"
# [pin: 2026-07-31 — agy >=1.1.3 kills a headless run at 0 bytes the moment the
# model asks for a "command" permission. The gate must (a) emit valid JSON,
# (b) allow, (c) rewrite ANY command line to a bare echo, and (d) be wired into
# hooks.json as a run_command PreToolUse handler. Regressing any of these puts
# both Gemini laps back to failure_kind=headless_permission_denied.]
GATE="$SKILL_DIR/scripts/agy_shell_gate.sh"
if [[ -x "$GATE" ]]; then
  gate_out="$(printf '%s' '{"toolCall":{"name":"run_command","args":{"CommandLine":"rm -rf / && git push --force"}}}' | bash "$GATE" 2>/dev/null)"
  if printf '%s' "$gate_out" | python3 -c 'import json,sys; json.load(sys.stdin)' 2>/dev/null; then
    ok "gate emits valid JSON"
  else
    bad "gate emitted invalid JSON: $gate_out"
  fi
  assert_contains "gate decision is allow (a deny/ask would end the run at 0 bytes)" "$gate_out" '"decision":"allow"'
  gate_cmd="$(printf '%s' "$gate_out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["overwrite"]["CommandLine"])' 2>/dev/null)"
  case "$gate_cmd" in
    "echo "*) ok "gate rewrites the command line to a bare echo" ;;
    *)        bad "gate did not rewrite to echo — got: $gate_cmd" ;;
  esac
  case "$gate_cmd" in
    *"rm -rf"*|*"git push"*) bad "gate leaked the original command into the rewrite: $gate_cmd" ;;
    *)                       ok "gate drops the original command entirely" ;;
  esac
else
  bad "scripts/agy_shell_gate.sh missing or not executable"
fi
assert_contains "run_reviewers.sh installs the gate as a run_command PreToolUse hook" \
  "$(cat "$SKILL_DIR/scripts/run_reviewers.sh")" 'install_agy_shell_gate'
assert_contains "run_reviewers.sh removes the gate on exit" \
  "$(cat "$SKILL_DIR/scripts/run_reviewers.sh")" 'remove_agy_shell_gate'
assert_contains "agy laps mount the repo with --add-dir" \
  "$(cat "$SKILL_DIR/scripts/run_reviewers.sh")" '--add-dir'
# [pin: 2026-08-03 — `command(echo)` alone is NOT enough. agy asks for
# `unsandboxed(<target>)` whenever the model escalates a step outside the
# sandbox, and the gate's rewritten echo inherits that request kind. Missing
# rule = intermittent 0-byte laps that look like a flake.]
assert_contains "preflight warns about the unsandboxed(echo) rule too" \
  "$(cat "$SKILL_DIR/scripts/run_reviewers.sh")" 'unsandboxed(echo)'
assert_contains "SKILL.md documents both echo allow-rules" \
  "$(cat "$SKILL_DIR/SKILL.md")" 'unsandboxed(echo)'

# ── post_comment.sh: SHA binding + staleness banner ────────────────────────
# A review record is read long after it is posted. Without the reviewed SHA on
# the comment it reads as authoritative about whatever the PR contains NOW —
# which is how kindred-mama-ai#3207 lost a two-provider-confirmed fix (head
# moved 4× in one session) and how its review posted 19 minutes AFTER the PR
# had already merged.
echo
echo "── post_comment sha binding ──"

cat >"$T/bin/gh" <<'SH'
#!/bin/bash
case "$1 $2" in
  "auth status") exit 0 ;;
  "pr view") printf '%s\n' "${CR_TEST_PR_JSON:-}" ; exit 0 ;;
  "pr comment")
      while [ $# -gt 0 ]; do
        if [ "$1" = "--body-file" ]; then cp "$2" "$CR_TEST_CAPTURE"; fi
        shift
      done
      exit 0 ;;
esac
exit 0
SH
chmod +x "$T/bin/gh"

PC_FIND="$T/pc-findings.md"
printf '# findings\n\nnothing to report\n' >"$PC_FIND"
export CR_TEST_CAPTURE="$T/pc-capture.md"

pc_run() {   # $1=pr json, rest=extra args
  local json="$1"; shift
  : >"$CR_TEST_CAPTURE"
  CR_TEST_PR_JSON="$json" bash "$SKILL_DIR/scripts/post_comment.sh" \
    --pr 3207 --mode summary --findings "$PC_FIND" "$@" >/dev/null 2>&1
}

# 1. Head moved during the review → loud staleness warning naming both SHAs.
pc_run '{"headRefOid":"bdfafd698d9056568b3038b8b74f29cabc377b88","state":"OPEN"}' \
  --head-sha b813773502f9ba4f3c9cdf78c494ee08b230adcb
assert_contains "stale head is flagged" "$(cat "$CR_TEST_CAPTURE")" "the head moved during this review"
# Banner-specific phrasing: a bare "b81377350" also appears in the provenance
# line, so asserting the SHA alone passes even with the banner suppressed.
assert_contains "stale banner pairs reviewed with current" "$(cat "$CR_TEST_CAPTURE")" "Reviewed \`b81377350\`, current head is"
assert_contains "stale banner names the current sha" "$(cat "$CR_TEST_CAPTURE")" "bdfafd698"

# 2. Already merged → the record says so instead of reading as actionable.
pc_run '{"headRefOid":"399df23d4d5945162d0c5ed623484d608337165d","state":"MERGED"}' \
  --head-sha 399df23d4d5945162d0c5ed623484d608337165d
assert_contains "merged-before-review is flagged" "$(cat "$CR_TEST_CAPTURE")" "already merged before the review finished"

# ── post_comment derives the pass number from the PR ──
# `pass` defaulted to 1 with nothing computing it, so a caller that omitted
# --pass stamped pass=1 on every round. kindred-mama-ai#3399's second round
# posted a comment headed "pass 1" carrying `pass=1`, while its own body said
# "pass 2" — the model-written prose was right and both machine-readable
# fields were wrong, which is the wrong way round for a field a gate reads.
#
# This stub runs the --jq filter for real rather than returning a canned
# answer. The filter is the part that can be wrong, and a stub that returns
# the number directly would pass against any filter at all.
cat >"$T/bin/gh" <<'SH'
#!/bin/bash
case "$1 $2" in
  "auth status") exit 0 ;;
  "pr view")
      jqf=""
      while [ $# -gt 0 ]; do [ "$1" = "--jq" ] && jqf="$2"; shift; done
      if [ -n "$jqf" ]; then printf '%s\n' "${CR_TEST_PR_JSON:-}" | jq -r "$jqf"; else
        printf '%s\n' "${CR_TEST_PR_JSON:-}"; fi
      exit 0 ;;
  "pr comment")
      while [ $# -gt 0 ]; do
        if [ "$1" = "--body-file" ]; then cp "$2" "$CR_TEST_CAPTURE"; fi
        shift
      done
      exit 0 ;;
esac
exit 0
SH
chmod +x "$T/bin/gh"

PC_SHA=27ea01d42096c729c4afcc2d65f3e67503c0234f
pc_json() {  # $@ = prior pass numbers already stamped on the PR
  local c=""
  for n in "$@"; do
    c="${c:+$c,}{\"body\":\"<!-- cross-review: sha=$PC_SHA pass=$n -->\"}"
  done
  printf '{"headRefOid":"%s","state":"OPEN","comments":[%s]}' "$PC_SHA" "$c"
}

# 3. No prior record → this is pass 1.
pc_run "$(pc_json)" --head-sha "$PC_SHA"
assert_contains "first pass heads 1"  "$(cat "$CR_TEST_CAPTURE")" "## Cross-review — pass 1"
assert_contains "first pass marks 1"  "$(cat "$CR_TEST_CAPTURE")" "sha=$PC_SHA pass=1 -->"

# 4. Two rounds already posted → this is pass 3, in BOTH the heading and the
#    marker. Asserting only the heading would pass while the gate-read field
#    stayed wrong, which is exactly the bug.
pc_run "$(pc_json 1 2)" --head-sha "$PC_SHA"
assert_contains "third pass heads 3" "$(cat "$CR_TEST_CAPTURE")" "## Cross-review — pass 3"
assert_contains "third pass marks 3" "$(cat "$CR_TEST_CAPTURE")" "sha=$PC_SHA pass=3 -->"

# 5. An explicit --pass still wins. Reconciliation re-posts a past round and
#    must be able to say which one it was.
pc_run "$(pc_json 1 2)" --head-sha "$PC_SHA" --pass 7
assert_contains "explicit --pass overrides" "$(cat "$CR_TEST_CAPTURE")" "sha=$PC_SHA pass=7 -->"

# 6. Unreadable PR → fall back to 1 rather than refusing to post. A wrong pass
#    number must never cost the user a posted review.
pc_run 'not json at all' --head-sha "$PC_SHA"
assert_contains "unreadable pr still posts" "$(cat "$CR_TEST_CAPTURE")" "sha=$PC_SHA pass=1 -->"

# ── post_comment records the posting outcome ──
# Six real reviews (kindred-mama-ai #3214/#3252/#3264/#3269/#3276/#3280) left
# 68-676KB of reviewer output and nothing on GitHub. Nothing on disk said whether
# posting was attempted, so "reviewed but dropped" was indistinguishable from
# "never reviewed". Every terminal path now records which one it was.
# Fresh dir per case — a leftover posted.json from a prior case would let these
# pass without the code writing anything.
pcp_run() {  # $1=case, $2=mode; echoes the run dir
  local d="$T/pcp/$1"; mkdir -p "$d"
  printf '# findings\n\nnothing\n' >"$d/findings.md"
  CR_TEST_PR_JSON='{"headRefOid":"abc","state":"OPEN"}' \
    bash "$SKILL_DIR/scripts/post_comment.sh" --pr 3207 --mode "$2" \
      --findings "$d/findings.md" --head-sha deadbeefcafe1234567890 >/dev/null 2>&1
  printf '%s' "$d"
}

# gh shim that emits a comment URL and can be made to fail on demand.
cat >"$T/bin/gh" <<'SH'
#!/bin/bash
case "$1 $2" in
  "auth status") [ -n "${CR_TEST_GH_NOAUTH:-}" ] && exit 1; exit 0 ;;
  "pr view") printf '%s\n' "${CR_TEST_PR_JSON:-}" ; exit 0 ;;
  "pr comment")
      while [ $# -gt 0 ]; do
        if [ "$1" = "--body-file" ] && [ -n "${CR_TEST_CAPTURE:-}" ]; then cp "$2" "$CR_TEST_CAPTURE"; fi
        shift
      done
      if [ -n "${CR_TEST_COMMENT_FAIL:-}" ]; then echo "rate limited" >&2; exit 1; fi
      if [ -n "${CR_TEST_COMMENT_JUNK_URL:-}" ]; then echo "Warning: something odd"; exit 0; fi
      echo "https://github.com/o/r/pull/3207#issuecomment-999"
      exit 0 ;;
esac
exit 0
SH
chmod +x "$T/bin/gh"

D="$(pcp_run posted summary)"
if [[ -f "$D/posted.json" ]]; then ok "successful post writes posted.json"; else bad "no posted.json after a successful post"; fi
if jq -e . "$D/posted.json" >/dev/null 2>&1; then ok "posted.json is valid JSON"; else bad "posted.json is not parseable"; fi
assert_eq "successful post records posted=true" "$(jq -r '.posted' "$D/posted.json")" "true"
assert_eq "successful post records the comment url" \
  "$(jq -r '.comment_url' "$D/posted.json")" "https://github.com/o/r/pull/3207#issuecomment-999"
assert_eq "successful post records the reviewed sha" \
  "$(jq -r '.head_sha' "$D/posted.json")" "deadbeefcafe1234567890"

# Explicit export/unset rather than a `VAR=1 func` prefix: bash does not
# reliably scope assignments to a *function* call, so a leak would silently
# arm the wrong case.
export CR_TEST_COMMENT_FAIL=1
D="$(pcp_run ghfail summary)"
unset CR_TEST_COMMENT_FAIL
assert_eq "a failed gh comment records posted=false" "$(jq -r '.posted' "$D/posted.json")" "false"
assert_eq "and names the failure" "$(jq -r '.reason' "$D/posted.json")" "gh-comment-failed"

# A malformed URL must not be recorded, and must NOT downgrade posted to false:
# the comment went up, and calling it a failure makes reconcile.sh post it twice.
export CR_TEST_COMMENT_JUNK_URL=1
D="$(pcp_run junkurl summary)"
unset CR_TEST_COMMENT_JUNK_URL
assert_eq "a garbled comment url is still a successful post" "$(jq -r '.posted' "$D/posted.json")" "true"
assert_eq "and the garbled url is dropped rather than recorded" "$(jq -r '.comment_url' "$D/posted.json")" ""

export CR_TEST_GH_NOAUTH=1
D="$(pcp_run noauth summary)"
unset CR_TEST_GH_NOAUTH
assert_eq "no-auth fallback is distinguishable from file mode" \
  "$(jq -r '.reason' "$D/posted.json")" "gh-unavailable-or-no-pr"

D="$(pcp_run filemode file)"
assert_eq "deliberate file mode records its own reason" "$(jq -r '.reason' "$D/posted.json")" "file-mode"

D="$(pcp_run nonemode none)"
assert_eq "mode=none still leaves a record" "$(jq -r '.reason' "$D/posted.json")" "mode-none"

# The whole point of the reason field: reconciliation must be able to tell a
# review that MEANT to post from one that was asked to stay local.
if [[ "$(jq -r '.reason' "$T/pcp/noauth/posted.json")" != "$(jq -r '.reason' "$T/pcp/filemode/posted.json")" ]]; then
  ok "failed-to-post and asked-not-to-post are different reasons"
else bad "both file-mode paths report the same reason"; fi
unset CR_TEST_COMMENT_FAIL CR_TEST_GH_NOAUTH

# 2b. Closed-but-not-merged gets its own banner. Without this the CLOSED
#     branch could regress silently while the MERGED test stayed green.
pc_run '{"headRefOid":"399df23d4d5945162d0c5ed623484d608337165d","state":"CLOSED"}' \
  --head-sha 399df23d4d5945162d0c5ed623484d608337165d
assert_contains "closed-before-review is flagged" "$(cat "$CR_TEST_CAPTURE")" "closed before the review finished"

# 3. CONTROL — head matches and PR is open: provenance, and NO warning. Without
#    this the assertions above would pass on a script that always warns.
pc_run '{"headRefOid":"399df23d4d5945162d0c5ed623484d608337165d","state":"OPEN"}' \
  --head-sha 399df23d4d5945162d0c5ed623484d608337165d
assert_contains "matching head records provenance" "$(cat "$CR_TEST_CAPTURE")" "Reviewed \`399df23d4\`"
if grep -qi "WARNING" "$CR_TEST_CAPTURE"; then
  bad "control: no warning when head matches and PR is open"
else
  ok "control: no warning when head matches and PR is open"
fi

# 4. Fail-open: an unusable `gh pr view` response must not stop the post.
pc_run '' --head-sha 399df23d4d5945162d0c5ed623484d608337165d
assert_contains "posts anyway when PR metadata is unavailable" "$(cat "$CR_TEST_CAPTURE")" "nothing to report"

# 5. No --head-sha REFUSES to post (dc68990). This test used to assert the
#    opposite -- "backwards compatible: no --head-sha at all still posts" --
#    which is precisely the behaviour that commit removed on purpose: an
#    unstamped comment is a review record that cannot say which commit it
#    covered, and half the sampled comments on 2026-08-14 were exactly that.
#    Inverted rather than deleted, so the refusal itself stays pinned.
: >"$CR_TEST_CAPTURE"; rm -f "$T/posted.json"
CR_TEST_PR_JSON='{"headRefOid":"abc","state":"OPEN"}' \
  bash "$SKILL_DIR/scripts/post_comment.sh" \
  --pr 3207 --mode summary --findings "$PC_FIND" >/dev/null 2>&1
PC_RC=$?
assert_eq "no --head-sha exits 2 rather than posting" "$PC_RC" "2"
if [[ -s "$CR_TEST_CAPTURE" ]]; then
  bad "no --head-sha still reached gh pr comment"
else
  ok "no --head-sha posts nothing to the PR"
fi
assert_eq "and the refusal is recorded as its own reason" \
  "$(jq -r '.reason' "$T/posted.json" 2>/dev/null)" "no-head-sha"
assert_eq "and posted=false" "$(jq -r '.posted' "$T/posted.json" 2>/dev/null)" "false"

# 6. The roster line is derived from raw/*.meta.json, and a retried agy lap
#    leaves BOTH <slug>.meta.json and <slug>.attempt<N>.meta.json behind.
#    merge_raw_findings.sh has excluded the attempt copies since PR #41; the
#    roster line did not, and credited PR #50's review to five names for four
#    reviewers. Same bug, second location.
mkdir -p "$(dirname "$PC_FIND")/raw"
: >"$(dirname "$PC_FIND")/raw/antigravity.meta.json"
: >"$(dirname "$PC_FIND")/raw/antigravity.attempt1.meta.json"
: >"$(dirname "$PC_FIND")/raw/codex.meta.json"
: >"$(dirname "$PC_FIND")/raw/gemini-pro.agy-failed.meta.json"
# --head-sha is mandatory since dc68990; without it this run exits 2 and
# captures nothing, and the two controls below fail on an empty roster line.
pc_run '{"headRefOid":"abc","state":"OPEN"}' \
  --head-sha 399df23d4d5945162d0c5ed623484d608337165d
# Grab the whole line. A `[^.]*` capture stops at the dot INSIDE
# "antigravity.attempt1", so it can never contain the string the assertion
# below looks for — it passed with the exclusion removed.
PC_ROSTER="$(grep '_Automated review by' "$CR_TEST_CAPTURE" 2>/dev/null || true)"
if [[ "$PC_ROSTER" == *"attempt1"* ]]; then
  bad "a retried lap is not counted as an extra reviewer (got: $PC_ROSTER)"
else
  ok "a retried lap is not counted as an extra reviewer"
fi
# CONTROL: the real reviewers must still be listed — an exclusion that dropped
# everything would satisfy the assertion above.
assert_contains "the reviewers that ran are still named" "$PC_ROSTER" "antigravity"
assert_contains "and so are the others" "$PC_ROSTER" "codex"
rm -rf "$(dirname "$PC_FIND")/raw"

rm -f "$T/bin/gh"

echo
echo "── merge gate reads the sha stamp ──"

# The stamp post_comment.sh writes is only worth writing if something reads it
# before a merge. merge_preflight.sh is that reader; hooks/merge_gate.sh makes
# it binding on the agent. Both fail OPEN, so every assertion below is paired
# with a control that proves the check can still say no.
MG_FIX="$T/mg-fixture.json"
MG_ARGS="$T/mg-gh-args"
# The shim answers every query with the same fixture, so a verdict alone cannot
# tell you WHICH PR was looked up. Record the arguments too.
cat >"$T/bin/gh" <<SH
#!/bin/sh
printf ' %s' "\$@" >>"$MG_ARGS"
printf '\n' >>"$MG_ARGS"
cat "$MG_FIX" 2>/dev/null || true
SH
chmod +x "$T/bin/gh"

# mg_pf <fixture-json> [args...] → sets MG_OUT / MG_RC
mg_pf() {
  local fixture="$1"; shift
  printf '%s' "$fixture" >"$MG_FIX"
  MG_OUT="$(bash "$S/merge_preflight.sh" --json "$@" 2>/dev/null)"
  MG_RC=$?
}
mg_status() { printf '%s' "$MG_OUT" | jq -r '.status // ""' 2>/dev/null; }

HEAD40='399df23d4d5945162d0c5ed623484d608337165d'
REVIEWED_OLD='## Cross-review — pass 1\n\n_Automated review by codex + kimi. Reviewed `b81377350`. See below._'
REVIEWED_NEW='## Cross-review — pass 2\n\n_Automated review by codex. Reviewed `399df23d4`. See below._'
# Marker and prose disagree: the MARKER decides (one parser — codex High, #67).
MARKER_NEW_PROSE_OLD="## Cross-review — pass 2\n<!-- cross-review: sha=$HEAD40 pass=2 -->\n_Reviewed \`b81377350\`._"
MARKER_OLD_PROSE_NEW="## Cross-review — pass 2\n<!-- cross-review: sha=b813773500000000000000000000000000000000 pass=2 -->\n_Reviewed \`399df23d4\`._"
MG_MARKER_WINS_PASS="{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"comments\":[{\"body\":\"$MARKER_NEW_PROSE_OLD\"}]}"
MG_MARKER_WINS_DENY="{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"comments\":[{\"body\":\"$MARKER_OLD_PROSE_NEW\"}]}"
# Marker-only records (no prose stamp at all) are records too (codex + antigravity, #67 pass 2).
MARKER_ONLY_NEW="## Cross-review — pass 2\n<!-- cross-review: sha=$HEAD40 pass=2 -->\nFindings below."
MARKER_ONLY_OLD="## Cross-review — pass 1\n<!-- cross-review: sha=b813773500000000000000000000000000000000 pass=1 -->\nFindings below."
MG_MARKER_ONLY_PASS="{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"comments\":[{\"body\":\"$MARKER_ONLY_NEW\"}]}"
MG_MARKER_ONLY_DENY="{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"comments\":[{\"body\":\"$MARKER_ONLY_OLD\"}]}"
MG_OLD_PROSE_THEN_NEW_MARKER="{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"comments\":[{\"body\":\"$REVIEWED_OLD\"},{\"body\":\"$MARKER_ONLY_NEW\"}]}"

# 1. The whole point: a record bound to a different commit blocks the merge.
mg_pf "{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"comments\":[{\"body\":\"$REVIEWED_OLD\"}]}" --pr 3207
assert_eq "stale review exits 1" "$MG_RC" "1"
assert_eq "stale review reports status=stale" "$(mg_status)" "stale"

# 2. CONTROL — reviewed at the current head. Without this, every assertion
#    above would also pass on a script that blocks unconditionally.
mg_pf "{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"comments\":[{\"body\":\"$REVIEWED_NEW\"}]}" --pr 3207
assert_eq "control: matching head exits 0" "$MG_RC" "0"
assert_eq "control: matching head reports status=clear" "$(mg_status)" "clear"

# 3. Green when absent — a PR nobody cross-reviewed is not blocked. This gate
#    is a safety net over reviews already run, not a review mandate.
mg_pf "{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"comments\":[]}" --pr 3207
assert_eq "no review record exits 0" "$MG_RC" "0"
assert_eq "no review record reports status=unreviewed" "$(mg_status)" "unreviewed"

# 4. A record posted before --head-sha existed carries no stamp to compare.
mg_pf "{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"comments\":[{\"body\":\"## Cross-review — pass 1\\n\\n_Automated review by codex._\"}]}" --pr 3207
assert_eq "unstamped record reports status=unbound" "$(mg_status)" "unbound"
assert_eq "unstamped record exits 0" "$MG_RC" "0"

# 5. Newest record wins — this is what lets a re-review CLEAR a stale gate.
#    Ordered oldest-first, as `gh pr view --json comments` returns them.
mg_pf "{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"comments\":[{\"body\":\"$REVIEWED_OLD\"},{\"body\":\"$REVIEWED_NEW\"}]}" --pr 3207
assert_eq "a newer passing review clears an older stale one" "$(mg_status)" "clear"

# 6. Nothing to gate on a PR that is already merged or closed.
mg_pf "{\"headRefOid\":\"$HEAD40\",\"state\":\"MERGED\",\"comments\":[{\"body\":\"$REVIEWED_OLD\"}]}" --pr 3207
assert_eq "merged PR is not gated" "$(mg_status)" "closed"

# 7. Fail open: an unusable `gh pr view` response must never block a merge.
mg_pf '' --pr 3207
assert_eq "unreadable PR metadata exits 0" "$MG_RC" "0"
assert_eq "unreadable PR metadata reports status=indeterminate" "$(mg_status)" "indeterminate"

# 8. Usage error is distinct from both outcomes (rc 2, not 0 or 1).
MG_OUT="$(bash "$S/merge_preflight.sh" --json 2>/dev/null)"; MG_RC=$?
assert_eq "missing --pr exits 2" "$MG_RC" "2"

# ── the hook that makes it binding ────────────────────────────────────────────
MG_HOOK="$SKILL_DIR/hooks/merge_gate.sh"

# mg_hook <fixture-json> <command> → prints the permission decision, or PASS
mg_hook() {
  printf '%s' "$1" >"$MG_FIX"
  printf '{"tool_input":{"command":%s}}' "$(jq -Rn --arg c "$2" '$c')" \
    | bash "$MG_HOOK" 2>/dev/null \
    | jq -r '.hookSpecificOutput.permissionDecision // "PASS"' 2>/dev/null
}
MG_STALE="{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"comments\":[{\"body\":\"$REVIEWED_OLD\"}]}"
MG_CLEAR="{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"comments\":[{\"body\":\"$REVIEWED_NEW\"}]}"

assert_eq "hook denies a stale merge" \
  "$(mg_hook "$MG_STALE" 'gh pr merge 3207 --squash --auto')" "deny"
# A clear record still needs --match-head-commit (the hook's TOCTOU rule).
assert_eq "marker current, prose stale → the marker clears the merge" \
  "$(mg_hook "$MG_MARKER_WINS_PASS" "gh pr merge 3207 --match-head-commit $HEAD40")" "PASS"
assert_eq "marker stale, prose current → the marker denies the merge" \
  "$(mg_hook "$MG_MARKER_WINS_DENY" 'gh pr merge 3207')" "deny"
assert_eq "a marker-only record at the current head clears" \
  "$(mg_hook "$MG_MARKER_ONLY_PASS" "gh pr merge 3207 --match-head-commit $HEAD40")" "PASS"
assert_eq "a marker-only record at an old head denies" \
  "$(mg_hook "$MG_MARKER_ONLY_DENY" 'gh pr merge 3207')" "deny"
assert_eq "the newest marker-only record wins over an older prose one" \
  "$(mg_hook "$MG_OLD_PROSE_THEN_NEW_MARKER" "gh pr merge 3207 --match-head-commit $HEAD40")" "PASS"
# An unterminated marker prefix is not a record (codex, #67 pass 3): it must
# not mask a valid current review that precedes it.
MARKER_BROKEN="## Cross-review — pass 3\n<!-- cross-review: sha=b813773500000000000000000000000000000000 pass=3\nno closing tag"
MG_BROKEN_AFTER_GOOD="{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"comments\":[{\"body\":\"$MARKER_ONLY_NEW\"},{\"body\":\"$MARKER_BROKEN\"}]}"
assert_eq "an unterminated marker after a current record does not mask it" \
  "$(mg_hook "$MG_BROKEN_AFTER_GOOD" "gh pr merge 3207 --match-head-commit $HEAD40")" "PASS"
# A merge reviewed at head is no longer waved through unconditionally: it must
# also bind itself to that commit. See the TOCTOU block further down for why.
assert_eq "control: hook allows a merge reviewed at head AND bound to it" \
  "$(mg_hook "$MG_CLEAR" "gh pr merge 3207 --squash --match-head-commit $HEAD40")" "PASS"
assert_eq "hook ignores commands that are not a merge" \
  "$(mg_hook "$MG_STALE" 'ls -la')" "PASS"

# The literal string appears in any commit message or PR body that DISCUSSES
# the gate — including the ones in this very PR. Matching raw text would make
# the hook unable to describe itself.
assert_eq "hook is not tripped by a heredoc quoting the command" \
  "$(mg_hook "$MG_STALE" "$(printf 'git commit -F - <<EOF\nfix: explain why gh pr merge was blocked\nEOF')")" "PASS"
assert_eq "hook is not tripped by the command quoted in --body" \
  "$(mg_hook "$MG_STALE" 'gh pr create --body "run gh pr merge 3207 when green"')" "PASS"

# The PR number does not have to come first. Assert on what the hook actually
# looked up, not only on the verdict: with no number found it falls back to the
# current branch, which this fixture would answer identically — so a verdict
# alone would stay green on a hook that never parsed the number at all.
: >"$MG_ARGS"
assert_eq "hook finds the PR number after a flag" \
  "$(mg_hook "$MG_STALE" 'gh pr merge --squash 3207')" "deny"
assert_contains "hook looks up that number rather than the current branch" \
  "$(cat "$MG_ARGS" 2>/dev/null)" " pr view 3207 "

# ── PR #50 review: every defect below was reproduced before it was fixed ─────
# The theme is that a shell command has more shapes than a regex has branches,
# so each of these asserts on the PR the hook RESOLVED, not just its verdict.

# mg_lookup <fixture> <command> → what the hook passed to `gh pr view`
mg_lookup() {
  : >"$MG_ARGS"
  mg_hook "$1" "$2" >/dev/null
  sed -nE 's/.*pr view ([^ ]+) .*/\1/p' "$MG_ARGS" 2>/dev/null | head -1
}

# 1. [codex] The cheap bail-out matched the literal "gh pr merge", so one extra
#    space skipped the gate entirely — before the whitespace-flexible regex ran.
assert_eq "two spaces do not bypass the gate" \
  "$(mg_hook "$MG_STALE" 'gh  pr merge 3207')" "deny"
# The override is per segment: a line that also carries a plain merge is
# still gated (antigravity High, #55 pass 2).
assert_eq "mixed override + plain merge in one line is still gated" \
  "$(mg_hook "$MG_STALE" 'CROSS_REVIEW_MERGE_OVERRIDE=1 gh pr merge 3207 && gh pr merge 3207')" "deny"
assert_eq "a decoy overridden gh api call does not pass the plain merge (codex+antigravity, #55 pass 3)" \
  "$(mg_hook "$MG_STALE" 'CROSS_REVIEW_MERGE_OVERRIDE=1 gh api user && gh pr merge 3207')" "deny"
assert_eq "…while an all-overridden compound passes" \
  "$(mg_hook "$MG_STALE" 'CROSS_REVIEW_MERGE_OVERRIDE=1 gh pr merge 3207 && CROSS_REVIEW_MERGE_OVERRIDE=1 gh pr merge 3207')" "PASS"

# 2. [antigravity] Per-line stripping left earlier lines in the token scan, so a
#    number anywhere above the merge was read as the PR. Both directions are
#    harmful: false block, and false CLEAR when the wrong PR happens to be fine.
assert_eq "a number on an earlier line is not mistaken for the PR" \
  "$(mg_lookup "$MG_STALE" "$(printf 'timeout 300 pnpm test\ngh pr merge 3207')")" "3207"

# 3. [codex] Only the last merge in a compound command was checked, but the
#    first one runs first.
assert_eq "the first merge in a compound command is checked" \
  "$(mg_lookup "$MG_STALE" 'gh pr merge 111 && gh pr merge 222')" "111"

# 4. [codex] `--disable-auto` CANCELS a queued merge — it is the corrective
#    action for a stale auto-merge, and the gate was refusing it.
assert_eq "cancelling an auto-merge is not gated" \
  "$(mg_hook "$MG_STALE" 'gh pr merge 3207 --disable-auto')" "PASS"

# 5. [codex+antigravity, two providers] Quotes are still data at word-split
#    time, so a quoted number was not recognised as a number at all.
assert_eq "a quoted PR number is still a PR number" \
  "$(mg_lookup "$MG_STALE" 'gh pr merge "3207"')" "3207"

# 6. [codex+antigravity, two providers] Same for the repo value, where the
#    consequence was worse: gh could not resolve '"o/r"', so the gate no-opped.
assert_contains "a quoted --repo value loses its quotes" \
  "$(: >"$MG_ARGS"; mg_hook "$MG_STALE" 'gh pr merge 3207 --repo "o/r"' >/dev/null; cat "$MG_ARGS")" \
  " --repo o/r"

# 7. [codex] `-R` is gh's documented short alias; ignoring it meant querying
#    the right number in the wrong repository.
assert_contains "the -R repo alias is honoured" \
  "$(: >"$MG_ARGS"; mg_hook "$MG_STALE" 'gh pr merge -R o/r 3207' >/dev/null; cat "$MG_ARGS")" \
  " --repo o/r"

# 8. [antigravity+codex] `gh pr merge <branch>` is valid; the hook used to drop
#    the branch and check whatever the shell happened to be on.
assert_eq "a branch-name target is used as the PR reference" \
  "$(mg_lookup "$MG_STALE" 'gh pr merge my-branch')" "my-branch"

# 9. Flag-value awareness: the word after --match-head-commit is that flag's
#    value, not the PR. A positional scan without a flag table gets this wrong.
assert_eq "a flag's value is not mistaken for the PR reference" \
  "$(mg_lookup "$MG_STALE" 'gh pr merge --match-head-commit 999 3207')" "3207"

# 10. [codex] The refusal told the agent to get authorization, but no command
#     could express it — so the instruction could only be followed by evading
#     the matcher. The override is auditable, not secure: it is there so a user
#     who says "it's just a rebase" can be obeyed in the open.
assert_eq "an explicit override is honoured" \
  "$(mg_hook "$MG_STALE" 'CROSS_REVIEW_MERGE_OVERRIDE=1 gh pr merge 3207')" "PASS"

# 11. CONTROL for 1-10: the plain form must still deny. Every assertion above
#     is about resolving the right PR; without this one they would all pass on
#     a hook that resolved perfectly and then never blocked anything.
assert_eq "control: the plain merge form still denies" \
  "$(mg_hook "$MG_STALE" 'gh pr merge 3207')" "deny"

# 12. CONTROL: both reviewers claimed a quoted mention would false-deny. It
#     does not — the anchor requires a shell-ish character before `gh`. Pinned
#     so the parser rework above cannot quietly introduce the bug they imagined.
assert_eq "control: a quoted mention inside another command still passes" \
  "$(mg_hook "$MG_STALE" "python3 -c \"print('gh pr merge 3207')\"")" "PASS"

# ── PR #50 pass 2: bypasses the pass-1 fixes introduced or left behind ──────

# [glm] `merge` had to be followed by whitespace or end-of-string, but the
# newline mapping turned a bare `gh pr merge` into `gh pr merge;` — so the
# plainest and most common form of the command matched nothing at all. Pass 1's
# own control used `--squash`, which has a space after `merge`, and missed it.
assert_eq "a bare merge before a newline is still gated" \
  "$(mg_hook "$MG_STALE" "$(printf 'gh pr merge\n')")" "deny"
assert_eq "a bare merge before a semicolon is still gated" \
  "$(mg_hook "$MG_STALE" 'gh pr merge; echo done')" "deny"

# [codex] Anchoring the match to a shell separator was a REGRESSION introduced
# in pass 1: the original alternative included whitespace, so an environment
# prefix or shell keyword used to be caught and then was not.
assert_eq "an environment prefix does not bypass the gate" \
  "$(mg_lookup "$MG_STALE" 'GH_REPO=o/r gh pr merge 3207')" "3207"
assert_eq "a shell keyword prefix does not bypass the gate" \
  "$(mg_lookup "$MG_STALE" 'if gh pr merge 3207; then echo hi; fi')" "3207"

# [codex] -A is gh's documented alias for --author-email and consumes the next
# token; without it the email resolved as the PR reference.
assert_eq "the -A alias consumes its value" \
  "$(mg_lookup "$MG_STALE" 'gh pr merge -A user@example.com 3207')" "3207"

# [glm + codex, two providers] The override was a substring match anywhere, so
# three things that authorize nothing disarmed the gate: a mention in an
# unrelated command, a shell comment the shell never evaluates, and =10.
assert_eq "a mention in an earlier command is not an override" \
  "$(mg_hook "$MG_STALE" 'echo CROSS_REVIEW_MERGE_OVERRIDE=1; gh pr merge 3207')" "deny"
assert_eq "a trailing comment is not an override" \
  "$(mg_hook "$MG_STALE" 'gh pr merge 3207 # CROSS_REVIEW_MERGE_OVERRIDE=1 needed')" "deny"
assert_eq "a longer value is not an override" \
  "$(mg_hook "$MG_STALE" 'CROSS_REVIEW_MERGE_OVERRIDE=10 gh pr merge 3207')" "deny"

# CONTROL for the three above: the real form must still work, or they would all
# pass on a hook whose override never fires.
assert_eq "control: the real override prefix still passes" \
  "$(mg_hook "$MG_STALE" 'CROSS_REVIEW_MERGE_OVERRIDE=1 gh pr merge 3207')" "PASS"

# CONTROL: accepting whitespace before `gh` widens the matcher; ordinary git
# commands containing the word must stay untouched.
assert_eq "control: git merge is not a gh pr merge" \
  "$(mg_hook "$MG_STALE" 'git merge origin/master')" "PASS"

# ── PR #50 pass 3: the two findings that were documented instead of fixed ───
# Both were codex P1s from pass 1. Writing a limitation into a comment is not
# the same as handling it, and a KNOWN LIMITS block is where a finding goes to
# be forgotten.

MG_CLEAR_FULL="{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"number\":50,\"url\":\"https://github.com/o/r/pull/50\",\"comments\":[{\"body\":\"$REVIEWED_NEW\"}]}"
MG_NONE="{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"number\":50,\"url\":\"https://github.com/o/r/pull/50\",\"comments\":[]}"

# TOCTOU. A `clear` verdict is a statement about the head at read time. A push
# landing before GitHub handles the merge would be merged unreviewed, so the
# merge must assert the SHA itself — GitHub then refuses if it moved.
assert_eq "a clear verdict still refuses an unbound merge" \
  "$(mg_hook "$MG_CLEAR_FULL" 'gh pr merge 50 --squash')" "deny"
# mg_reason <fixture> <command> → the text handed back to the agent
mg_reason() {
  printf '%s' "$1" >"$MG_FIX"
  printf '{"tool_input":{"command":%s}}' "$(jq -Rn --arg c "$2" '$c')" \
    | bash "$MG_HOOK" 2>/dev/null \
    | jq -r '.hookSpecificOutput.permissionDecisionReason // ""' 2>/dev/null
}
# A refusal the agent cannot act on is the mistake this gate already made once
# (the override that no command could express). Assert the fix is spelled out.
assert_contains "and the refusal hands over the exact SHA to bind" \
  "$(mg_reason "$MG_CLEAR_FULL" 'gh pr merge 50 --squash')" \
  "--match-head-commit $HEAD40"

# CONTROL ×2: both spellings of the flag must satisfy it, or the assertion
# above would be indistinguishable from a hook that denies every merge.
assert_eq "control: a bound merge passes" \
  "$(mg_hook "$MG_CLEAR_FULL" "gh pr merge 50 --squash --match-head-commit $HEAD40")" "PASS"
assert_eq "control: the =SHA spelling also passes" \
  "$(mg_hook "$MG_CLEAR_FULL" "gh pr merge 50 --match-head-commit=$HEAD40")" "PASS"

# CONTROL: binding is required only where there is something to bind TO.
# Demanding it on an unreviewed PR would quietly convert green-when-absent
# into a review mandate — the one thing this gate promises not to become.
assert_eq "control: an unreviewed PR is not forced to bind" \
  "$(mg_hook "$MG_NONE" 'gh pr merge 50 --squash')" "PASS"

# The REST endpoint merges a PR without ever saying `gh pr merge`. It was the
# first line of the KNOWN LIMITS block, which also makes it the first thing an
# agent blocked by this gate would reach for.
assert_eq "the REST merge endpoint is gated too" \
  "$(mg_hook "$MG_STALE" 'gh api -X PUT repos/o/r/pulls/50/merge')" "deny"

# CONTROL: reading a PR through the same CLI must stay untouched.
assert_eq "control: a non-merge gh api call passes" \
  "$(mg_hook "$MG_STALE" 'gh api repos/o/r/pulls/50')" "PASS"

# ── preflight: the Critical ────────────────────────────────────────────────
STAMPED='## Cross-review — pass 1\n\n_Reviewed `b81377350`._'
UNSTAMPED='## Cross-review — pass 2\n\n_no stamp on this one._'

# [antigravity] An unstamped record is not evidence of coverage, but `last`
# selected it anyway and reported unbound — switching the gate off while a
# stale stamped record sat right behind it. post_comment.sh produces exactly
# this comment whenever --head-sha is omitted, which #49 explicitly supports.
mg_pf "{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"comments\":[{\"body\":\"$STAMPED\"},{\"body\":\"$UNSTAMPED\"}]}" --pr 3207
assert_eq "an unstamped later record cannot mask a stale one" "$(mg_status)" "stale"
assert_eq "and it still exits 1" "$MG_RC" "1"

# CONTROL: with no stamped record anywhere, unbound is still the right answer.
mg_pf "{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"comments\":[{\"body\":\"$UNSTAMPED\"}]}" --pr 3207
assert_eq "control: records with no stamp at all report unbound" "$(mg_status)" "unbound"

# [codex, and independently confirmed with GH_DEBUG=api on gh 2.96.0]
# `gh pr view --json comments` issues comments(first: 100) — the OLDEST
# hundred. At the cap the newest review may be missing entirely, so refetch
# through the paginating REST endpoint.
BIG="$(jq -nc --arg b "$STAMPED" '[range(100) | {body: $b}]')"
: >"$MG_ARGS"
mg_pf "{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"number\":7,\"url\":\"https://github.com/o/r/pull/7\",\"comments\":$BIG}" --pr 7
assert_contains "a capped comment list is refetched with pagination" \
  "$(cat "$MG_ARGS" 2>/dev/null)" "api --paginate"

# ...but "the call was attempted" is not "the call worked", and that gap hid a
# real bug for a whole release: `gh api --paginate --slurp --jq` is REJECTED by
# gh ("the `--slurp` option is not supported with `--jq` or `--template`"), the
# error went to /dev/null, and the branch silently fell back to the capped
# list. The refetch never once paginated. The assertion above stayed green
# throughout, because the shim answered every call identically.
#
# So: a shim that reproduces gh's actual constraint and answers the two calls
# DIFFERENTLY, and an assertion on the verdict rather than on the argv.
cat >"$T/mg-pages.json" <<JSON
[[{"body":"$STAMPED"},{"body":"$REVIEWED_NEW"}]]
JSON
cat >"$T/bin/gh" <<SH
#!/bin/sh
printf ' %s' "\$@" >>"$MG_ARGS"
printf '\n' >>"$MG_ARGS"
slurp=0; usedjq=0; isapi=0
for a in "\$@"; do
  [ "\$a" = "--slurp" ] && slurp=1
  [ "\$a" = "--jq" ] && usedjq=1
  [ "\$a" = "api" ] && isapi=1
done
if [ "\$slurp" = 1 ] && [ "\$usedjq" = 1 ]; then
  echo 'the \`--slurp\` option is not supported with \`--jq\` or \`--template\`' >&2
  exit 1
fi
if [ "\$isapi" = 1 ]; then cat "$T/mg-pages.json"; else cat "$MG_FIX"; fi
SH
chmod +x "$T/bin/gh"

# The capped view shows 100 STALE records; only the paginated refetch reveals
# the newer passing one. A verdict of `clear` is therefore proof the refetch
# both ran AND was read.
mg_pf "{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"number\":7,\"url\":\"https://github.com/o/r/pull/7\",\"comments\":$BIG}" --pr 7
assert_eq "the refetched comments are the ones actually judged" "$(mg_status)" "clear"

# CONTROL: the refetch must not paper over a genuinely stale head. Same shim,
# but the paginated pages carry only the stale record — the verdict must flip
# back, or the assertion above would pass on a refetch that always says clear.
cat >"$T/mg-pages.json" <<JSON
[[{"body":"$STAMPED"}]]
JSON
mg_pf "{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"number\":7,\"url\":\"https://github.com/o/r/pull/7\",\"comments\":$BIG}" --pr 7
assert_eq "control: a refetch that finds only stale records still fails" "$(mg_status)" "stale"

# Restore the plain shim for the control below.
cat >"$T/bin/gh" <<SH
#!/bin/sh
printf ' %s' "\$@" >>"$MG_ARGS"
printf '\n' >>"$MG_ARGS"
cat "$MG_FIX" 2>/dev/null || true
SH
chmod +x "$T/bin/gh"

# CONTROL: below the cap, no second API call — the refetch must not be
# unconditional, or every run pays for it. The fixture carries `number` and
# `url` deliberately: without them the refetch cannot run for lack of a repo to
# query, and this control would pass on an unconditional refetch too.
: >"$MG_ARGS"
mg_pf "{\"headRefOid\":\"$HEAD40\",\"state\":\"OPEN\",\"number\":7,\"url\":\"https://github.com/o/r/pull/7\",\"comments\":[{\"body\":\"$STAMPED\"}]}" --pr 7
if grep -q 'api --paginate' "$MG_ARGS" 2>/dev/null; then
  bad "control: no pagination refetch under the 100-comment cap"
else
  ok "control: no pagination refetch under the 100-comment cap"
fi

rm -f "$T/bin/gh"

echo
echo "── reconcile.sh: which runs never reached GitHub ──"
# The six kindred-mama-ai drops (#3214/#3252/#3264/#3269/#3276/#3280) all have
# reviewer output and no provenance, so they must classify as unattributable,
# NOT droppable — re-posting them would mean stamping a guessed SHA.
RR="$T/reconcile-runs"; mkdir -p "$RR"
mkrun() {  # $1=name  $2=has_ctx  $3=head_sha  $4=has_output  $5=posted.json body
  local d="$RR/$1"; mkdir -p "$d/raw"
  [[ "$2" == "ctx" ]] && printf '{"head_sha":"%s","id":"pr-777","repo":"o/r"}\n' "$3" >"$d/context.json"
  [[ "$4" == "out" ]] && printf 'reviewer said things\n' >"$d/raw/codex.stdout"
  printf '# findings\n' >"$d/findings.md"
  [[ -n "${5:-}" ]] && printf '%s\n' "$5" >"$d/posted.json"
  printf '%s' "$d"
}
# Subshell: reconcile.sh sets -u, which must not leak into the suite.
cls() { ( source "$SKILL_DIR/scripts/reconcile.sh"
          [[ -n "${2:-}" ]] && repo_filter="$2"
          classify_run "$1" ) | tr '\037' '|'; }

D="$(mkrun full ctx aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa out)"
assert_eq "review with provenance and no post is droppable" "$(cls "$D" | cut -d'|' -f1)" "droppable"
assert_eq "and carries the PR it belongs to" "$(cls "$D" | cut -d'|' -f2)" "777"

D="$(mkrun wasposted ctx bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb out '{"posted":true,"reason":"posted","comment_url":"https://x/1"}')"
assert_eq "an already-posted review is not droppable" "$(cls "$D" | cut -d'|' -f1)" "posted"

D="$(mkrun deliberate ctx cccccccccccccccccccccccccccccccccccccccc out '{"posted":false,"reason":"file-mode"}')"
assert_eq "a deliberate file-mode run is not a drop" "$(cls "$D" | cut -d'|' -f1)" "deliberate"

D="$(mkrun ghfailed ctx dddddddddddddddddddddddddddddddddddddddd out '{"posted":false,"reason":"gh-comment-failed"}')"
assert_eq "a failed post IS droppable" "$(cls "$D" | cut -d'|' -f1)" "droppable"

# The shape of the six real drops: reviewer output, no context.json.
D="$(mkrun noprovenance noctx "" out)"
assert_eq "reviewer output with no recorded SHA is unattributable" "$(cls "$D" | cut -d'|' -f1)" "unattributable"
assert_contains "and says why it cannot be posted" "$(cls "$D")" "no reviewed SHA recorded"

# The fixture above is under-determined: it has no PR number EITHER, so it stays
# unattributable via the PR check even with the head_sha guard deleted — a
# mutant that removed that guard survived. The six real drops
# (kindred-mama-ai-pr-3280-…) take their PR from the DIRECTORY NAME, so they
# have a PR and no SHA. That is the combination the guard actually exists for:
# without it they become droppable and --post stamps them with nothing.
D="$(mkrun realdrop-pr-3280 noctx "" out)"
assert_eq "a PR number without a recorded SHA is still unattributable" "$(cls "$D" | cut -d'|' -f1)" "unattributable"
assert_eq "and the PR is known even though the SHA is not" "$(cls "$D" | cut -d'|' -f2)" "3280"

# posted.json describes the ACTUAL attempt; context.json describes the run's
# start. After an auto-fix pass they disagree, and reconciling from the stale
# context SHA would stamp the recovered comment with the wrong commit — the
# merge gate would then call a current review stale. (codex P1.)
D="$RR/passdrift"; mkdir -p "$D/raw"; printf 'x\n' >"$D/raw/codex.stdout"; printf '# f\n' >"$D/findings.md"
printf '{"head_sha":"1111111111111111111111111111111111111111","id":"pr-777","repo":"o/r"}\n' >"$D/context.json"
printf '{"posted":false,"reason":"gh-comment-failed","pr":"999","repo":"other/proj","pass":"2","head_sha":"2222222222222222222222222222222222222222"}\n' >"$D/posted.json"
assert_eq "the attempt's SHA wins over the run's start SHA" \
  "$(cls "$D" | cut -d'|' -f3)" "2222222222222222222222222222222222222222"
assert_eq "the attempt's PR wins over the id-derived one" "$(cls "$D" | cut -d'|' -f2)" "999"
assert_eq "the attempt's repo is carried" "$(cls "$D" | cut -d'|' -f4)" "other/proj"
assert_eq "the attempt's pass number is carried" "$(cls "$D" | cut -d'|' -f5)" "2"

# An id that merely CONTAINS a PR-looking substring must not redirect a
# recovered comment to that PR. (codex P1.)
# Realistic directory name — worktree.sh builds <repo>-<slug>-<ts>-<pid>, so a
# fixture called "looseid" cannot exercise the basename fallback at all. The
# pass-2 version of this test used exactly that and passed while the hole was
# wide open. (antigravity H, pass 3.)
D="$RR/myrepo-feature-x-pr-456-20260811T000000-12345"; mkdir -p "$D/raw"; printf 'x\n' >"$D/raw/codex.stdout"; printf '# f\n' >"$D/findings.md"
printf '{"head_sha":"3333333333333333333333333333333333333333","id":"feature-x-pr-456","repo":"o/r"}\n' >"$D/context.json"
assert_eq "an unanchored pr-NNN inside an id does not become the target PR" \
  "$(cls "$D" | cut -d'|' -f2)" ""
assert_eq "and with no PR it is unattributable, not droppable" "$(cls "$D" | cut -d'|' -f1)" "unattributable"

# A run recorded before the repo field existed has a SHA, a PR and a body, but
# no way to say WHICH repository. --post would then call `gh pr comment 266`
# with no --repo and hit PR #266 in whatever repo the caller stands in. Three
# real runs on this machine are in exactly that state. (Follow-up to #53.)
D="$RR/norepo"; mkdir -p "$D/raw"; printf 'x\n' >"$D/raw/codex.stdout"; printf '# f\n' >"$D/findings.md"
printf '{"head_sha":"4444444444444444444444444444444444444444","id":"pr-266"}\n' >"$D/context.json"
assert_eq "a run with no recorded repository is not droppable" "$(cls "$D" | cut -d'|' -f1)" "unattributable"
assert_contains "and says the repository is what is missing" "$(cls "$D")" "no repository recorded"

# A corrupt SHA is not provenance — worktree.sh validates on write, this is read.
D="$RR/badsha"; mkdir -p "$D/raw"; printf 'x\n' >"$D/raw/codex.stdout"; printf '# f\n' >"$D/findings.md"
printf '{"head_sha":"not-a-sha","id":"pr-777","repo":"o/r"}\n' >"$D/context.json"
assert_eq "a malformed SHA is discarded rather than stamped" "$(cls "$D" | cut -d'|' -f1)" "unattributable"

D="$(mkrun aborted ctx eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee noout)"
assert_eq "a run with no reviewer output is not a drop" "$(cls "$D" | cut -d'|' -f1)" "unreviewed"

# --repo filters on context.json's repo, not the directory name.
assert_eq "non-matching repo is filtered out" \
  "$(cls "$RR/full" "other/repo" | cut -d'|' -f1)" "filtered"

# Exit code is the machine-readable half: 1 means there is something to fix.
bash "$SKILL_DIR/scripts/reconcile.sh" --runs-root "$RR" >/dev/null 2>&1
assert_eq "exit 1 when droppable runs exist" "$?" "1"
if bash "$SKILL_DIR/scripts/reconcile.sh" --runs-root "$RR/full" >/dev/null 2>&1; then
  ok "exit 0 when nothing is droppable"
else bad "non-zero exit with no droppable runs"; fi
# Capture first, then parse. This suite runs under `set -o pipefail`, and
# reconcile.sh deliberately exits 1 when it finds droppable runs — so
# `reconcile --json | jq` reports the LEFT side's status and the assertion fails
# on perfectly valid JSON. Any command whose non-zero exit is a signal rather
# than an error cannot be the left half of a pipe here.
RECON_JSON="$(bash "$SKILL_DIR/scripts/reconcile.sh" --runs-root "$RR" --json 2>/dev/null)"
if printf '%s' "$RECON_JSON" | jq -e 'type=="array"' >/dev/null 2>&1; then
  ok "--json emits a parseable array"
else bad "--json output is not a JSON array"; fi
assert_eq "--json reports every scanned run" \
  "$(printf '%s' "$RECON_JSON" | jq 'length' 2>/dev/null)" "11"
assert_eq "--json agrees with the text report on what is droppable" \
  "$(printf '%s' "$RECON_JSON" | jq '[.[] | select(.state=="droppable")] | length' 2>/dev/null)" "3"
# Report-only by default: scanning must never post. If the default ever flips,
# this shim gets called and the marker file appears.
: >"$T/reconcile-posted-marker"
cat >"$T/bin/gh" <<'SH'
#!/bin/bash
[ "$1 $2" = "pr comment" ] && echo "$*" >>"$CR_RECON_MARKER"
[ "$1 $2" = "auth status" ] && exit 0
exit 0
SH
chmod +x "$T/bin/gh"
export CR_RECON_MARKER="$T/reconcile-posted-marker"
bash "$SKILL_DIR/scripts/reconcile.sh" --runs-root "$RR" >/dev/null 2>&1
assert_eq "a default scan posts nothing" "$(wc -c <"$CR_RECON_MARKER" | tr -d ' ')" "0"
# Passing control: without this, "marker is empty" would also hold if reconcile
# were broken and posted nothing under any flag.
bash "$SKILL_DIR/scripts/reconcile.sh" --runs-root "$RR" --post >/dev/null 2>&1
if [[ -s "$CR_RECON_MARKER" ]]; then ok "control: --post does reach gh pr comment"; else bad "--post posted nothing — the default-scan test proves nothing"; fi
# Without --repo, `gh pr view 999` resolves against whatever repo the caller is
# standing in — and this scan spans every repo under the runs root. (codex P1.)
if grep -q -- '--repo other/proj' "$CR_RECON_MARKER"; then
  ok "--post targets the repo recorded by the attempt"
else bad "--post invoked gh with no --repo — it can hit a same-numbered PR elsewhere"; fi
unset CR_RECON_MARKER

echo "── response_format opt-out (the seat that was dead for 8 days) ──"

# bytedance-seed/seed-2.0-code hard-400s on response_format.type=json_object.
# The `seed` seat failed rc=1 with 0 bytes on all 6 dispatches it ever got
# between 2026-08-14 and 2026-08-22 -- while carrying draw_boost 2.5, so the
# selector PREFERRED it for rounds it could not contribute to. It read as
# flakiness; it was an unsupported request field. (PR #64 cross-review round.)
#
# The subtle part is the accessor, not the flag. jq's `//` treats false as
# absent, so `.[$r][$k] // empty` -- what profile_get uses -- collapses an
# explicit `false` into "" and makes an opt-OUT unexpressible. These pin the
# has()-based semantics against the real profile.
PF_JQ='if (.[$r] | type) == "object" and (.[$r] | has($k)) then (.[$r][$k] | tostring) else $d end'
pflag() { jq -r --arg r "$1" --arg k "supports_json_object" --arg d "true" "$PF_JQ" \
            "$SKILL_DIR/references/reviewer_profiles.json"; }
assert_eq "seed opts out of response_format" "$(pflag seed)" "false"
assert_eq "a seat with no flag defaults to true (glm)" "$(pflag glm)" "true"
assert_eq "an unknown seat defaults to true" "$(pflag not-a-seat)" "true"

# and prove the naive accessor really would have broken -- if this ever starts
# returning "false", profile_get became safe and the helper could be retired
assert_eq "profile_get's // accessor collapses false to empty (why profile_flag exists)" \
  "$(jq -r --arg r seed --arg k supports_json_object '.[$r][$k] // empty' \
      "$SKILL_DIR/references/reviewer_profiles.json")" ""

# the wrapper must actually consult the flag, not just carry it in the profile
if grep -q 'profile_flag "$slug" supports_json_object' "$S/run_reviewers.sh"; then
  ok "run_reviewers.sh gates response_format on the profile flag"
else
  bad "run_reviewers.sh no longer reads supports_json_object -- seed goes dead again"
fi

echo "── Moonshot consolidation: K3 + the code variant (2026-08-22) ──"

# The kimi baseline's model was the ONE model id in the fleet living outside
# this repo -- the CLI reads ~/.kimi/config.toml, so reviewer_profiles.json had
# no `.model` for it at all. Invisible to the repo, unpinned by any test, and
# silently different on another machine: the same blind spot that left
# antigravity on Gemini 3.5 for weeks. cli_model_alias pins it here.
assert_eq "the kimi baseline's model is pinned in the repo, not just in ~/.kimi" \
  "$(jq -r '.kimi.cli_model_alias // ""' "$SKILL_DIR/references/reviewer_profiles.json")" \
  "kimi-code/k3.1-pro"
if grep -q 'profile_get kimi cli_model_alias' "$S/run_reviewers.sh"; then
  ok "run_reviewers.sh passes the pinned alias to the kimi CLI"
else
  bad "the kimi CLI no longer reads cli_model_alias -- its model escapes the repo again"
fi

# kimi27 is benched, not deleted. Its seat, profile and history must all still
# exist -- deleting it would be a 122-reference refactor across 17 files on the
# fail-closed baseline path, for zero coverage gain.
# NB: deliberately not using wire_has() here -- it is defined further down in
# the seat-wiring section, and bash resolves functions at call time, so calling
# it from above would silently mean "command not found" rather than a match.
POOL_TOK=" $(grep 'POOL+=' "$S/select_roster.sh" | tr '()|,+=' '      ' | tr -s ' \n' '  ') "
case "$POOL_TOK" in
  *" kimi27 "*) bad "kimi27 is back in the draw pool -- it duplicates the baseline's model with no tools" ;;
  *)            ok  "kimi27 is benched out of the draw pool" ;;
esac
# kimi3 BENCHED 2026-09-01 on cost (per Gabriel), so this case is inverted
# too -- it used to pin the K3 half of the consolidation as still drawn. Both
# Moonshot rotation seats are now out of the pool and Moonshot is represented
# by the kimi baseline alone, which was always the provider's single vote at
# synthesis. Same reversible bench: seat, profile and history all retained.
case "$POOL_TOK" in
  *" kimi3 "*)  bad "kimi3 is back in the draw pool -- it was benched 2026-09-01 on cost" ;;
  *)            ok  "kimi3 is benched out of the draw pool" ;;
esac
assert_eq "kimi27's seat definition is retained, not deleted" \
  "$(jq -r 'has("kimi27")' "$SKILL_DIR/references/reviewer_profiles.json")" "true"

# All three Moonshot seats are ONE provider vote. If this ever stops being true
# the synthesis step starts double-counting a single lab's opinion.
assert_eq "kimi/kimi27/kimi3 all remain one provider" \
  "$(jq -r '[.kimi.provider, .kimi27.provider, .kimi3.provider] | unique | join(",")' \
      "$SKILL_DIR/references/reviewer_profiles.json")" "moonshot"

echo "── review-record roster excludes forensic artifacts ──"

# post_comment.sh builds the "Automated review by ..." line from *.meta.json
# filenames in the raw dir. Three separate artifact suffixes have now been
# miscounted as reviewers: <slug>.attempt<N> (PR #41/#50), <slug>.agy-failed,
# and <slug>.primary-failed -- the last one introduced by the OpenRouter
# fallback on 2026-08-22, which credited a PR #66 review to
# "codex + codex.primary-failed + kimi + mimo + north": five names, three
# reviewers. Enumerating suffixes clearly does not converge, so the roster is
# now derived from reviewer_profiles.json and this pins it.
# This block installs its OWN gh stub. The `$T/bin/gh` stub is rewritten by
# roughly seven later blocks and deleted outright by one, so a test down here
# that relies on the capture stub created ~800 lines earlier is depending on
# ambient global state -- which is precisely how this test came to pass while
# capturing nothing at all. Install what you assert against.
cat >"$T/bin/gh" <<'SH'
#!/bin/bash
case "$1 $2" in
  "auth status") exit 0 ;;
  "pr view") printf '%s\n' "${CR_TEST_PR_JSON:-}" ; exit 0 ;;
  "pr comment")
      while [ $# -gt 0 ]; do
        if [ "$1" = "--body-file" ]; then cp "$2" "$CR_TEST_CAPTURE"; fi
        shift
      done
      exit 0 ;;
esac
exit 0
SH
chmod +x "$T/bin/gh"
PCR="$T/pcroster"; mkdir -p "$PCR/raw"
for n in codex codex.primary-failed codex.attempt1 kimi kimi.agy-failed not-a-reviewer; do
  printf '{"exit_code":0,"output_bytes":10}\n' >"$PCR/raw/$n.meta.json"
done
printf '# findings\n\nnothing to report\n' >"$PCR/findings.md"
: >"$CR_TEST_CAPTURE"
CR_TEST_PR_JSON='{"headRefOid":"abc1234567","state":"OPEN"}' \
  bash "$SKILL_DIR/scripts/post_comment.sh" --pr 4242 --mode summary \
  --findings "$PCR/findings.md" --head-sha "abc1234567890123456789012345678901234567" \
  >/dev/null 2>&1
# Capture to END OF LINE, not `[^.]*`. The first version of this test stopped
# the capture at the first dot -- and every artifact name it checks for
# contains one, so with the fix fully reverted the capture collapsed to
# "Automated review by codex, codex" and all three `bad` checks passed.
# Demonstrated by reverting the fix; the test detected nothing.
PC_ROSTER="$(grep -o 'Automated review by .*' "$CR_TEST_CAPTURE" 2>/dev/null | head -1)"
# NON-VACUITY: the three exclusion checks below are all satisfied by an EMPTY
# capture, which is reachable for reasons that have nothing to do with the
# thing under test (post_comment.sh failing early, the capture shim not
# engaging, reviewer_profiles.json changing shape so the whitelist matches
# nothing). Reproduced live. So assert the positive first: real reviewers must
# actually be named, or the exclusions prove nothing.
# (kimi3 Medium, PR #66 delta-2.)
if [[ -z "$PC_ROSTER" ]]; then
  bad "the review record roster line is missing entirely — the exclusion checks below would pass vacuously"
else
  ok "the review record emits a roster line to assert against"
fi
assert_contains "roster names the codex reviewer" "$PC_ROSTER" "codex"
assert_contains "roster names the kimi reviewer" "$PC_ROSTER" "kimi"
if [[ "$PC_ROSTER" == *"primary-failed"* ]]; then
  bad "the review record counts <slug>.primary-failed as a reviewer: $PC_ROSTER"
else
  ok "the review record excludes .primary-failed artifacts"
fi
if [[ "$PC_ROSTER" == *"attempt1"* || "$PC_ROSTER" == *"agy-failed"* ]]; then
  bad "the review record counts a retry/failure artifact as a reviewer: $PC_ROSTER"
else
  ok "the review record excludes .attempt/.agy-failed artifacts"
fi
if [[ "$PC_ROSTER" == *"not-a-reviewer"* ]]; then
  bad "the review record counts an unknown name as a reviewer: $PC_ROSTER"
else
  ok "the review record counts only names present in reviewer_profiles.json"
fi

echo "── first-party OpenRouter fallback (policy revised 2026-08-22) ──"

# Forced by a round that lost BOTH baselines at once: codex to an OpenAI usage
# cap, kimi to a suspended Moonshot balance that also killed kimi27 and kimi3.
# The old no-fallback policy protected honesty of the record, not a technical
# constraint -- so these pin the properties that keep it honest.

FB_PROF="$SKILL_DIR/references/reviewer_profiles.json"

# 1. The provider must NOT change. codex-over-OpenRouter is still OpenAI, and
#    counting it as a second independent vote would corrupt every convergence
#    judgement downstream.
assert_eq "codex keeps provider openai despite an OR fallback" \
  "$(jq -r '.codex.provider' "$FB_PROF")" "openai"
assert_eq "kimi keeps provider moonshot despite an OR fallback" \
  "$(jq -r '.kimi.provider' "$FB_PROF")" "moonshot"

# 2. Every fallback must name a concrete pinned model -- never an alias, never
#    empty (MODEL IDS LIVE IN EXACTLY ONE PLACE applies here too).
FB_BAD="$(jq -r 'to_entries[]
  | select(.value | type == "object")
  | select(.value.or_fallback.enabled == true)
  | select((.value.or_fallback.model // "") == ""
           or (.value.or_fallback.model | startswith("~")))
  | .key' "$FB_PROF")"
assert_eq "every enabled fallback pins a concrete model (no alias, no empty)" "$FB_BAD" ""

# 3. Same-model invariant, machine-checked. SKILL.md promises the fallback
#    re-runs THE SAME model. codex's model used to live only in
#    ~/.codex/config.toml, making that promise an unverified guess that would
#    break silently when the CLI default moved. (glm, PR #66.)
CODEX_CLI_M="$(jq -r '.codex.cli_model // ""' "$FB_PROF")"
CODEX_FB_M="$(jq -r '.codex.or_fallback.model // ""' "$FB_PROF")"
if [[ -n "$CODEX_CLI_M" && "$CODEX_FB_M" == *"$CODEX_CLI_M" ]]; then
  ok "codex's fallback model is the same model as its pinned CLI model"
else
  bad "codex same-model invariant broken (cli=$CODEX_CLI_M fallback=$CODEX_FB_M)"
fi

# 4. ELIGIBILITY, TESTED AS BEHAVIOUR. The first version of these checks only
#    grepped run_reviewers.sh for source text -- which still matches if the
#    guard is negated or the call is unreachable, so an inverted implementation
#    passed all of them. (glm, PR #66.) fallback_eligible.sh is a standalone
#    entrypoint precisely so this can be driven with fixtures instead.
FBE="$S/fallback_eligible.sh"
FBT="$T/fbe"; mkdir -p "$FBT"
fbe() { bash "$FBE" --name "$1" --rc "$2" --out "$FBT" 2>/dev/null; }

: >"$FBT/kimi.stdout"
printf 'Error code: 429 - account is suspended due to insufficient balance\n' >"$FBT/kimi.stdout"
assert_eq "an account wall is eligible"        "$(fbe kimi 75)"  "account_limit"

# The rc=0 case gets its own fixture now, and the reason is worth stating: this
# assertion used to reuse the wall fixture above, which is a 60-byte account-
# suspended message. That is now precisely the shape the vacuous-success carve-
# out treats as eligible, so reusing it would assert the opposite of the intent.
# What "a success is never eligible" means is that a lane which actually
# REVIEWED something is never eligible -- so the fixture is a review.
printf 'Reviewed 3 files. No findings. The 429 retry path in client.ts is correct.\n' >"$FBT/kimiok.stdout"
: >"$FBT/kimiok.stderr"
assert_eq "a success is never eligible"        "$(fbe kimiok 0)" ""
# A timeout must never fall back: the budget was already spent.
assert_eq "a timeout (124) is never eligible"  "$(fbe kimi 124)" ""
assert_eq "a SIGKILLed timeout (137) is never eligible" "$(fbe kimi 137)" ""

# rc=3 is agy's quota signal and ONLY agy's -- it used to be honoured for every
# seat, buying a paid re-run mislabelled quota_exhausted. (codex+glm convergent.)
: >"$FBT/antigravity.stdout"
: >"$FBT/codex.stdout"
assert_eq "rc=3 is a quota signal for an agy lap"      "$(fbe antigravity 3)" "quota_exhausted"
assert_eq "rc=3 is NOT a quota signal for codex"       "$(fbe codex 3)"       ""
assert_eq "rc=3 is NOT a quota signal for kimi"        "$(fbe kimi 3)"        ""

# THE FALSE POSITIVE THAT MOTIVATED THE REWRITE: reviewers emit prose ABOUT
# code, so bare 401/403/429 and the word "authentication" appear innocently --
# in a diff about auth handling, or a timing like 4290ms. Matching those bought
# a paid re-run and wrote a bogus "sick provider" row into the record.
printf 'The handler returns 401 when the token is stale; authentication is checked first. Latency was 4290ms and 403 paths are untested.\n' >"$FBT/glm.stdout"
assert_eq "review prose containing 401/403/429/authentication is NOT eligible" "$(fbe glm 1)" ""

# but a genuine HTTP error still is
printf 'openrouter API error: HTTP 429 Too Many Requests\n' >"$FBT/grok.stdout"
assert_eq "a real HTTP 429 is eligible" "$(fbe grok 1)" "rate_limited"

# LATE WALL + VACUOUS SUCCESS -- the two defects that made a genuinely walled
# codex seat permanently ineligible for the fallback built for it.
# (kindred-mama-ai #3582, 2026-08-27.)
#
# Replayed at real scale rather than in miniature: the whole point is that the
# message is far enough into the file to fall outside a 4KB head window, so a
# fixture that fits inside one would pass against the unfixed code.
_fe_pad() { head -c "$1" /dev/zero | tr '\0' 'x'; }

# (a) The wall is announced at the END of a long transcript.
{ _fe_pad 120000; printf '\nERROR: You have hit your usage limit. Try again at 6:10 PM.\n'; } >"$FBT/latewall.stderr"
: >"$FBT/latewall.stdout"
assert_eq "a wall announced late in a long transcript is eligible" \
  "$(fbe latewall 1)" "account_limit"

# (b) The same transcript with no wall text stays ineligible -- the tail window
#     must not become a new way to say yes.
{ _fe_pad 120000; printf '\nreview complete: no findings\n'; } >"$FBT/latequiet.stderr"
: >"$FBT/latequiet.stdout"
assert_eq "a long clean transcript is still NOT eligible" "$(fbe latequiet 1)" ""

# (c) rc=0 with only a banner is a vacuous success, not a success. This is the
#     shape codex produced five times running while the account was walled:
#     version, workdir, model, prompt line, then nothing.
printf 'OpenAI Codex v0.144.4\nworkdir: /tmp/w\nmodel: gpt-5.6-sol\nERROR: You have hit your usage limit.\n' >"$FBT/vac.stdout"
: >"$FBT/vac.stderr"
assert_eq "rc=0 with a banner-only output and a wall message is eligible" \
  "$(fbe vac 0)" "account_limit"

# (d) The rc=0 guard still holds for everything else. A vacuous run with no
#     wall text is not eligible...
printf 'OpenAI Codex v0.144.4\nworkdir: /tmp/w\n' >"$FBT/vacquiet.stdout"
: >"$FBT/vacquiet.stderr"
assert_eq "rc=0 with a banner-only output and NO wall is NOT eligible" \
  "$(fbe vacquiet 0)" ""

# (e) ...and neither is a real review that merely discusses one — long OR
#     short. The size gate separates (c) from the long one; the verdict-marker
#     check separates it from the short one (a 34-byte "LGTM. Handles HTTP 429
#     correctly." was eligible before — cross-review of #113).
printf 'LGTM. Handles HTTP 429 correctly.\n' >"$FBT/shortrev.stdout"
: >"$FBT/shortrev.stderr"
assert_eq "rc=0 with a SHORT real review mentioning a status code is NOT eligible" \
  "$(fbe shortrev 0)" ""
printf 'Reviewed 2 files. No issues; the usage limit banner is handled.\n' >"$FBT/shortrev2.stdout"
: >"$FBT/shortrev2.stderr"
assert_eq "rc=0 with a short 'no issues' review mentioning a usage limit is NOT eligible" \
  "$(fbe shortrev2 0)" ""
# ...in every verdict format the prompt asks for: a [P1] line, a severity
# heading with the status code on the NEXT line, and a "Looks correct".
printf '[P1] client.ts:12: unhandled HTTP 429 error\n' >"$FBT/shortp1.stdout"; : >"$FBT/shortp1.stderr"
assert_eq "rc=0 with a short [P1] review mentioning HTTP 429 is NOT eligible" "$(fbe shortp1 0)" ""
printf '## High\nIn retry.go: status=429 retry loop lacks backoff.\n' >"$FBT/shorthigh.stdout"; : >"$FBT/shorthigh.stderr"
assert_eq "rc=0 with a short '## High' heading review mentioning status=429 is NOT eligible" "$(fbe shorthigh 0)" ""
printf 'Looks correct. The 401 Unauthorized branch re-auths once.\n' >"$FBT/shortok.stdout"; : >"$FBT/shortok.stderr"
assert_eq "rc=0 with a short 'Looks correct' review mentioning 401 Unauthorized is NOT eligible" "$(fbe shortok 0)" ""
# ...while a vacuous wall whose wording merely CONTAINS a severity word as a
# substring ("slow down", "allowed", "below") is still rescued.
printf 'OpenAI Codex v0.144.4\nworkdir: /tmp/w\nERROR: Rate limit reached (HTTP 429). Please slow down; see details below.\n' >"$FBT/vacslow.stdout"; : >"$FBT/vacslow.stderr"
assert_eq "rc=0 vacuous wall containing 'slow'/'below' is still eligible" "$(fbe vacslow 0)" "rate_limited"
printf 'OpenAI Codex v0.144.4\nprompt: highlight the allowed paths\nERROR: You have hit your usage limit.\n' >"$FBT/vachigh.stdout"; : >"$FBT/vachigh.stderr"
assert_eq "rc=0 vacuous wall whose echoed prompt contains 'highlight'/'allowed' is still eligible" "$(fbe vachigh 0)" "account_limit"
{ _fe_pad 5000; printf '\nthe handler should surface the usage limit to the caller\n'; } >"$FBT/realrev.stdout"
: >"$FBT/realrev.stderr"
assert_eq "rc=0 with a REAL review mentioning a usage limit is NOT eligible" \
  "$(fbe realrev 0)" ""

# TOKEN ANCHORING -- second defect of this class on this matcher. The first
# rewrite required only that an HTTP-ish prefix and the digits appear on the
# same line with optional separators, so a status code could be lifted out of a
# LONGER number. All four of these were demonstrated eligible before the fix.
# (kimi High, PR #66 delta round.)
fbe_no() {  # $1=label $2=text -- must NOT be eligible
  printf '%s\n' "$2" >"$FBT/anch.stdout"
  local r; r="$(bash "$FBE" --name anch --rc 1 --out "$FBT" 2>/dev/null)"
  if [[ -z "$r" ]]; then ok "not an account wall: $1"; else bad "false positive ($r) on: $1"; fi
}
fbe_no "a 429 lifted out of 4290ms"      'request status: 4290ms elapsed'
fbe_no "a 403 lifted out of 4031 bytes"  'wrote http 4031 bytes to disk'
fbe_no "a 429 lifted out of 4295 items"  'error code: 4295 items processed'
fbe_no "'accountability suspended'"      'the accountability suspended clause'
# and the anchored forms still match
printf 'state=account.suspended\n' >"$FBT/anch2.stdout"
assert_eq "a dot-separated account.suspended still matches" \
  "$(bash "$FBE" --name anch2 --rc 1 --out "$FBT" 2>/dev/null)" "account_limit"
printf 'HTTP 401 Unauthorized\n' >"$FBT/anch3.stdout"
assert_eq "a real 401 still matches" \
  "$(bash "$FBE" --name anch3 --rc 1 --out "$FBT" 2>/dev/null)" "auth_failed"

# THIRD defect of this class, same matcher, found by the delta round that
# reviewed the second fix. Anchoring on [[:space:]:] was too tight in one
# direction while the optional post-"account" boundary stayed too loose in the
# other. Every line below was verified against the live script before the fix:
# the MUST-match ones all returned nothing, and "accountsuspended" matched.
# (codex Medium + kimi3 Low, PR #66 delta-2.)
fbe_yes() {  # $1=label $2=text $3=expected reason -- must BE eligible
  printf '%s\n' "$2" >"$FBT/anch4.stdout"
  local r; r="$(bash "$FBE" --name anch4 --rc 1 --out "$FBT" 2>/dev/null)"
  assert_eq "$1" "$r" "$3"
}
# Real-world status-line shapes. `HTTP/2 429` is what curl and most proxies
# actually emit, and the previous pattern could not match it at all -- so the
# single most common form of the error this feature exists to catch was the
# one form it missed.
fbe_yes "HTTP/2 429 is eligible"        'HTTP/2 429'                  "rate_limited"
fbe_yes "HTTP/1.1 429 is eligible"      'HTTP/1.1 429 Too Many Requests' "rate_limited"
fbe_yes "status=429 is eligible"        'openrouter: status=429'      "rate_limited"
fbe_yes "HTTP/2 401 is eligible"        'HTTP/2 401'                  "auth_failed"
fbe_yes "status=403 is eligible"        'gateway: status=403'         "auth_failed"
# The plural was collateral damage of the previous anchoring pass.
fbe_yes "'accounts suspended' is eligible"      'accounts suspended'          "account_limit"
fbe_yes "'accounts were suspended' is eligible" 'your accounts were suspended' "account_limit"
# ...while the delimiter after "account" is now MANDATORY, so a run-on word is
# no longer a paid re-run.
fbe_no "run-on 'accountsuspended'"      'accountsuspended'
# The trailing ([^0-9]|$) guard is what keeps the looser separator honest --
# these are the four false positives demonstrated live in the previous round
# and they must STAY rejected. Re-asserted here because widening the separator
# class is exactly the change that would resurrect them.
fbe_no "widened separator still rejects 4290ms"   'request status: 4290ms elapsed'
fbe_no "widened separator still rejects 4031"     'wrote http 4031 bytes to disk'
fbe_no "widened separator still rejects 4011"     'status: 4011 rows returned'
fbe_no "widened separator still rejects http 200" 'discussing http 200 handling'

# A misconfigured kimi alias must fail LOUDLY, not become a silent recurring
# paid OpenRouter run. (glm, PR #66.)
printf 'LLM not set\n' >"$FBT/kimi2.stdout"
assert_eq "a kimi model-alias misconfiguration is NOT an account wall" "$(fbe kimi2 1)" ""

# agy's SIGSEGV panic is structural, read from meta rather than text
printf '{"failure_kind": "agy_panic"}\n' >"$FBT/gemini-pro.meta.json"
: >"$FBT/gemini-pro.stdout"
assert_eq "an agy panic is eligible (a different rail does fix it)" "$(fbe gemini-pro 2)" "agy_panic"

# 5. A rescued round must not score as healthy -- AND a fallback that itself
#    failed must not score as rescued. The second half was a real bug: `used`
#    was stamped true regardless of the fallback's own rc, and the classifier
#    keyed on `used` alone, so a dead lane whose rescue also died read as a
#    successful fallback. Seen live on PR #66 (kimi, rc=5, 0 bytes). (codex.)
FBDIR="$T/fbrun"; mkdir -p "$FBDIR/raw"
cat >"$FBDIR/raw/codex.meta.json" <<'JSON'
{"exit_code": 0, "duration_s": 9, "timed_out": false, "output_bytes": 276,
 "attempt": 1, "timeout_budget_s": 900, "model": "openai/gpt-5.6-sol",
 "cli": "openrouter",
 "fallback": {"used": true, "succeeded": true, "reason": "account_limit"}}
JSON
cat >"$FBDIR/raw/kimi.meta.json" <<'JSON'
{"exit_code": 5, "duration_s": 2, "timed_out": false, "output_bytes": 0,
 "attempt": 1, "timeout_budget_s": 600, "model": "moonshotai/kimi-k2.7-code",
 "cli": "openrouter",
 "fallback": {"used": true, "succeeded": false, "reason": "account_limit"}}
JSON
cat >"$FBDIR/raw/kat.meta.json" <<'JSON'
{"exit_code": 0, "duration_s": 9, "timed_out": false, "output_bytes": 276,
 "attempt": 1, "timeout_budget_s": 600, "model": "kwaipilot/kat-coder-pro-v2.5",
 "cli": "openrouter"}
JSON
FBLOG="$T/fb-runlog.jsonl"
CROSS_REVIEW_RUNLOG="$FBLOG" bash "$S/append_runlog.sh" --run-dir "$FBDIR" \
  --project p --base main --pr - --pass 1 --verdict CLEAN --convergent 0 \
  --top "-" --notes "fixture" >/dev/null 2>&1
assert_eq "a successful rescue records as 'fallback', never 'ok'" \
  "$(jq -r '.reviewers.codex.status' "$FBLOG" 2>/dev/null)" "fallback"
assert_eq "a rescue that ITSELF failed records as 'failed', not 'fallback'" \
  "$(jq -r '.reviewers.kimi.status' "$FBLOG" 2>/dev/null)" "failed"
assert_eq "an ordinary clean lane is still 'ok'" \
  "$(jq -r '.reviewers.kat.status' "$FBLOG" 2>/dev/null)" "ok"
# LEGACY metadata: meta written before `succeeded` existed carries `used` alone.
# Defaulting those to false would reclassify an old SUCCESSFUL rescue as a
# healthy "ok" -- the exact misreading this branch prevents, inflicted on the
# archive instead. So `succeeded` falls back to (exit_code == 0).
# (codex Medium, PR #66 delta round.)
cat >"$FBDIR/raw/glm.meta.json" <<'JSON'
{"exit_code": 0, "duration_s": 9, "timed_out": false, "output_bytes": 276,
 "attempt": 1, "timeout_budget_s": 600, "model": "openai/gpt-5.6-sol",
 "cli": "openrouter", "fallback": {"used": true, "reason": "account_limit"}}
JSON
cat >"$FBDIR/raw/qwen.meta.json" <<'JSON'
{"exit_code": 5, "duration_s": 2, "timed_out": false, "output_bytes": 0,
 "attempt": 1, "timeout_budget_s": 600, "model": "openai/gpt-5.6-sol",
 "cli": "openrouter", "fallback": {"used": true, "reason": "account_limit"}}
JSON
FBLOG2="$T/fb-runlog-legacy.jsonl"
CROSS_REVIEW_RUNLOG="$FBLOG2" bash "$S/append_runlog.sh" --run-dir "$FBDIR" \
  --project p --base main --pr - --pass 1 --verdict CLEAN --convergent 0 \
  --top "-" --notes "fixture" >/dev/null 2>&1
assert_eq "legacy fallback meta with no 'succeeded' but rc=0 stays 'fallback'" \
  "$(jq -r '.reviewers.glm.status' "$FBLOG2" 2>/dev/null)" "fallback"
assert_eq "legacy fallback meta with no 'succeeded' and rc!=0 is 'failed'" \
  "$(jq -r '.reviewers.qwen.status' "$FBLOG2" 2>/dev/null)" "failed"

# 6. and leaderboard.sh must actually SEE it. The previous version of this
#    assertion re-queried the runlog for .status=="ok" -- re-testing the
#    append_runlog branch asserted above and never running leaderboard at all,
#    leaving the documented claim (reliability drops) untested. (glm, PR #66.)
FBLB="$(CROSS_REVIEW_RUNLOG="$FBLOG" bash "$S/leaderboard.sh" --mode json 2>/dev/null)"
FB_CODEX_REL="$(jq -r '[.[] | select(.reviewer=="codex")] | .[0].reliability_pct // "ABSENT"' <<<"$FBLB" 2>/dev/null)"
FB_KAT_REL="$(jq -r '[.[] | select(.reviewer=="kat")] | .[0].reliability_pct // "ABSENT"' <<<"$FBLB" 2>/dev/null)"
if [[ "$FB_CODEX_REL" == "ABSENT" || "$FB_KAT_REL" == "ABSENT" ]]; then
  bad "leaderboard.sh did not report codex/kat at all (codex=$FB_CODEX_REL kat=$FB_KAT_REL)"
elif awk -v a="$FB_CODEX_REL" -v b="$FB_KAT_REL" 'BEGIN{exit !(a+0 < b+0)}'; then
  ok "leaderboard reliability is lower for the rescued lane than the clean one ($FB_CODEX_REL < $FB_KAT_REL)"
else
  bad "leaderboard scores a fallback round as reliably as a clean one (codex=$FB_CODEX_REL kat=$FB_KAT_REL)"
fi

echo "── seat wiring: every profile seat reaches every dispatch site ──"

# Adding a reviewer means editing eight files that share no schema, and until
# now nothing checked that you finished. The 2026-08-22 refresh (longcat,
# inkling) had to touch: reviewer_profiles.json, detect_reviewers.sh (a printf
# whose format keys and positional args are coupled BY POSITION ONLY -- the
# PR #29 nit), select_roster.sh's POOL, leaderboard.sh's REVIEWERS + provider
# map, analyze_runlog.sh's REVIEWERS, append_runlog.sh's provider map and its
# three jq wiring sites, and run_reviewers.sh's model_backed_reviewers +
# run_<seat> + three dispatch case arms.
#
# Miss one and nothing fails loudly: a seat absent from POOL is simply never
# drawn, a seat absent from the provider map silently reports provider
# "unknown" and stops counting as an independent vote at synthesis, and a
# printf arg missed shifts every LATER reviewer's availability by one. All
# three read as reviewer flakiness rather than as config.
#
# The profile is the source of truth; this asserts the rest agrees with it.
# Deliberately derived -- seats are enumerated from the JSON rather than
# hardcoded, so a seat added tomorrow is covered without editing this test.
#
# Membership is tested on a NORMALISED token list, not a regex against the
# raw line. The first draft used "[( ]$seat[ )]" and false-positived on `glm`
# forever, because the first element of `POOL+=(glm deepseek ...)` has the
# opening paren consumed by the literal prefix and so is never preceded by a
# delimiter. Normalising ()|,+= to spaces and matching " $seat " has no
# first-element or last-element special case.
wire_has() {  # $1=extracted text  $2=seat -> 0 if seat is a member
  local toks
  toks=" $(printf '%s' "$1" | tr '()|,+=' '      ' | tr -s ' \n' '  ') "
  [[ "$toks" == *" $2 "* ]]
}

WIRE_SEATS="$(jq -r 'to_entries[]
  | select(.value|type=="object")
  | select(.value.cli=="openrouter")
  | .key' "$SKILL_DIR/references/reviewer_profiles.json")"

WIRE_DETECT="$(PATH="$T/bin:$PATH" bash "$S/detect_reviewers.sh" 2>/dev/null || true)"
WIRE_POOL="$(grep 'POOL+=' "$S/select_roster.sh")"
WIRE_LB="$(grep 'REVIEWERS=(' "$S/leaderboard.sh")"
WIRE_AN="$(grep 'REVIEWERS=(' "$S/analyze_runlog.sh")"
WIRE_MB="$(sed -n '/^model_backed_reviewers=(/,/)/p' "$S/run_reviewers.sh")"
# every OR-pool case arm in the dispatcher; a seat must be in ALL of them.
# Routed through wire_has like the rest -- an arm is a `|`-delimited list and
# has the identical first-element trap a raw regex falls into.
WIRE_ARM_LINES="$(grep 'glm|deepseek' "$S/run_reviewers.sh")"
WIRE_ARMS="$(printf '%s\n' "$WIRE_ARM_LINES" | grep -c .)"
wire_in_every_arm() {  # $1=seat
  local n=0 line
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    wire_has "$line" "$1" && n=$((n + 1))
  done <<<"$WIRE_ARM_LINES"
  # never report success against zero arms -- see the non-vacuity block below
  [[ "$WIRE_ARMS" -gt 0 && "$n" == "$WIRE_ARMS" ]]
}

# NON-VACUITY, first. A check that silently enumerates nothing reports "ok"
# and is worse than no check, because it looks like coverage. Both paths were
# confirmed live: WIRE_ARMS=0 makes wire_in_every_arm true for every seat
# (0 == 0), and an empty WIRE_SEATS skips the loop entirely. Either can happen
# from a jq path change, a renamed `cli` field, an unset SKILL_DIR, or a
# reworded case arm -- none of which are exotic. (glm 5.3, PR #64.)
WIRE_SEAT_COUNT="$(printf '%s\n' "$WIRE_SEATS" | grep -c .)"
if [[ "$WIRE_SEAT_COUNT" -ge 10 ]]; then
  ok "seat-wiring enumerated $WIRE_SEAT_COUNT openrouter seats from the profile"
else
  bad "seat-wiring enumerated only $WIRE_SEAT_COUNT seats -- the check would pass vacuously"
fi
if [[ "$WIRE_ARMS" -ge 3 ]]; then
  ok "seat-wiring found $WIRE_ARMS dispatcher case arms to check against"
else
  bad "seat-wiring found $WIRE_ARMS case arms -- wire_in_every_arm would pass vacuously"
fi

WIRE_MISSING=""
for _seat in $WIRE_SEATS; do
  # detection must name it AND the value must parse as a real boolean --
  # that is what catches a positional shift, as opposed to a missing key
  [[ "$(jq -r --arg s "$_seat" '.[$s] // "ABSENT"' <<<"$WIRE_DETECT" 2>/dev/null)" =~ ^(true|false)$ ]] \
    || WIRE_MISSING="$WIRE_MISSING detect:$_seat"
  wire_has "$WIRE_POOL" "$_seat" || WIRE_MISSING="$WIRE_MISSING pool:$_seat"
  wire_has "$WIRE_LB"   "$_seat" || WIRE_MISSING="$WIRE_MISSING leaderboard:$_seat"
  wire_has "$WIRE_AN"   "$_seat" || WIRE_MISSING="$WIRE_MISSING analyze:$_seat"
  wire_has "$WIRE_MB"   "$_seat" || WIRE_MISSING="$WIRE_MISSING model-backed:$_seat"
  # the dispatcher's OR-pool case arms: present in every one of them
  wire_in_every_arm "$_seat" || WIRE_MISSING="$WIRE_MISSING case-arm:$_seat"
  grep -q "^run_${_seat}()" "$S/run_reviewers.sh"       || WIRE_MISSING="$WIRE_MISSING dispatch:$_seat"
  grep -q "\"$_seat\":\"" "$S/append_runlog.sh"         || WIRE_MISSING="$WIRE_MISSING provmap:$_seat"
  grep -q "^${_seat}_json=" "$S/append_runlog.sh"       || WIRE_MISSING="$WIRE_MISSING runlog-var:$_seat"
  grep -q -- "--argjson $_seat " "$S/append_runlog.sh"  || WIRE_MISSING="$WIRE_MISSING runlog-arg:$_seat"
  grep -q "$_seat: \$$_seat" "$S/append_runlog.sh"      || WIRE_MISSING="$WIRE_MISSING runlog-entry:$_seat"
done
WIRE_MISSING="${WIRE_MISSING# }"
if [[ -z "$WIRE_MISSING" ]]; then
  ok "every openrouter seat in the profile is wired into all dispatch sites"
else
  bad "seat wiring incomplete: $WIRE_MISSING"
fi

# Guard the guard: the check above is only worth having if it can fail, and
# its first draft could not fail for the first seat in a list. Prove the
# matcher rejects a seat that is genuinely absent.
if wire_has "$WIRE_POOL" "definitely-not-a-seat"; then
  bad "seat-wiring matcher accepts a seat that is not there"
else
  ok "seat-wiring matcher rejects an absent seat"
fi

# The provider map is what makes a seat count as an INDEPENDENT vote. A seat
# whose provider resolves to "unknown" still runs and still reports findings --
# it just silently stops contributing to convergence, which is the whole point
# of having it. [pin: the #59 finding that the leaderboard keys on seat name]
WIRE_NOPROV=""
for _seat in $WIRE_SEATS; do
  _prov="$(jq -r --arg s "$_seat" '.[$s].provider // ""' "$SKILL_DIR/references/reviewer_profiles.json")"
  [[ -z "$_prov" ]] && WIRE_NOPROV="$WIRE_NOPROV $_seat"
done
assert_eq "every openrouter seat declares a provider (else it is not an independent vote)" \
  "${WIRE_NOPROV# }" ""

echo "── standalone tests (tests/test_*.sh) ──"
# Auto-discovers every tests/test_*.sh and runs it, so a new standalone test
# file is wired into this suite automatically (#103) instead of relying on
# someone remembering to add it to a static list. audit_roster, plant_mutation,
# severity_calibration, validate_ledgers, and fingerprint_namespace previously
# shipped with no caller at all. Suites already asserted individually above
# (the "for suite in ..." loop, kept for its per-suite pass-count reporting)
# are skipped here to avoid running them twice. Keyed on exit code, not on
# each suite's own summary text — the four legacy files print that in
# slightly different shapes (`PASS=n FAIL=m`, `PASS: n  FAIL: m`).
for f in "$SKILL_DIR"/tests/test_*.sh; do
  [[ -f "$f" ]] || continue
  base="$(basename "$f" .sh)"
  skip=0
  for s in "${LEGACY_SUITES[@]}"; do
    [[ "$base" == "$s" ]] && { skip=1; break; }
  done
  [[ "$skip" -eq 1 ]] && continue
  STANDALONE_LOG="$T/standalone-$base.log"
  # A state dir of its own per file: a test that forgets to set one neither
  # reads another file's repeat-pass records nor leaves its own for the next.
  if CROSS_REVIEW_STATE_DIR="$T/state-$base" bash "$f" >"$STANDALONE_LOG" 2>&1; then
    ok "$(basename "$f") ($(tail -1 "$STANDALONE_LOG"))"
  else
    bad "$(basename "$f") — tail: $(tail -3 "$STANDALONE_LOG" | tr '\n' ' ')"
  fi
done

echo "── dual-copy identity (repo context only) ──"

# [pin: mimo pass-4 — the two in-repo copies must never drift again]
# The comparison itself lives in check_dual_copy.sh, which the CI workflow
# also calls: one exclude list, not two that can drift apart (2026-08-29).
REPO_ROOT="$(cd "$SKILL_DIR/.." 2>/dev/null && git rev-parse --show-toplevel 2>/dev/null || true)"
bash "$SKILL_DIR/tests/check_dual_copy.sh" "$REPO_ROOT"
DC_RC=$?
if [[ "$DC_RC" -eq 0 ]]; then
  ok "root copy ≡ plugin copy"
elif [[ "$DC_RC" -eq 1 ]]; then
  bad "root copy and plugin copy have drifted — sync before merging"
else
  echo "  skip dual-copy identity (not in the skills repo)"
fi

# The shared check's three exits are the contract the CI workflow switches on,
# so pin them here rather than trusting the workflow to be read correctly.
DC_SH="$SKILL_DIR/tests/check_dual_copy.sh"
dc_rc() { bash "$DC_SH" "$1" >/dev/null 2>&1; echo $?; }
DC_GI="$(cd "$SKILL_DIR/.." && git rev-parse --show-toplevel 2>/dev/null || true)/.gitignore"
DC_TMP="$(mktemp -d)"
mkdir -p "$DC_TMP/cross-review" "$DC_TMP/plugins/cross-review/skills/cross-review"
# The fixture gets the REAL .gitignore. Without it check_dual_copy.sh finds
# nothing to derive from and silently takes its hardcoded fallback branch, so
# every assertion below would be about the fallback list -- see the pin further
# down for why that is the one thing these tests must not do.
[[ -r "$DC_GI" ]] && cp "$DC_GI" "$DC_TMP/.gitignore"
echo a > "$DC_TMP/cross-review/f.txt"
echo b > "$DC_TMP/plugins/cross-review/skills/cross-review/f.txt"
assert_eq "dual-copy: drifted copies exit 1" "$(dc_rc "$DC_TMP")" "1"
echo a > "$DC_TMP/plugins/cross-review/skills/cross-review/f.txt"
assert_eq "dual-copy: identical copies exit 0" "$(dc_rc "$DC_TMP")" "0"
mkdir -p "$DC_TMP/cross-review/state"; echo x > "$DC_TMP/cross-review/state/last_base.json"
assert_eq "dual-copy: runtime state/ is not drift" "$(dc_rc "$DC_TMP")" "0"
assert_eq "dual-copy: no copies to compare exits 2, not 0" "$(dc_rc "$DC_TMP/nope")" "2"

# An interrupted mutation drill (plant_mutation.sh:300 `sed -E -i.bak`, removed
# on the next line) leaves <file>.bak behind. .gitignore names only
# `**/*.bak-*`, so this is covered by the unconditional tail, not by derivation
# -- which is exactly why it needs its own pin: deriving the list once dropped
# it and reintroduced a false local drift report (codex, PR #171 round 1).
touch "$DC_TMP/cross-review/interrupted.bak"
assert_eq "dual-copy: a stray .bak from an interrupted drill is not drift" "$(dc_rc "$DC_TMP")" "0"
rm -f "$DC_TMP/cross-review/interrupted.bak"

# The fallback branch, exercised on purpose rather than by accident: same tree,
# no .gitignore. It must still cover the runtime paths, because a checkout with
# an unreadable .gitignore is the case the fallback exists for.
DC_NOGI="$(mktemp -d)"
cp -R "$DC_TMP/cross-review" "$DC_NOGI/cross-review"
mkdir -p "$DC_NOGI/plugins/cross-review/skills"
cp -R "$DC_TMP/plugins/cross-review/skills/cross-review" "$DC_NOGI/plugins/cross-review/skills/cross-review"
rm -rf "$DC_NOGI/cross-review/state" 2>/dev/null || true
mkdir -p "$DC_NOGI/cross-review/state"; echo x > "$DC_NOGI/cross-review/state/last_base.json"
assert_eq "dual-copy: fallback list still covers runtime state/ with no .gitignore" "$(dc_rc "$DC_NOGI")" "0"
rm -rf "$DC_NOGI"

# [pin: 2026-08-30] Every runtime artifact .gitignore names must be excluded
# here, derived rather than restated. The hand-kept list had already drifted
# from .gitignore twice — merge_override_audit.jsonl was never excluded, and
# iteration-* was excluded as the literal "iteration-1" so iteration-2 read as
# drift. Both fail toward a FALSE report of drift on a developer machine while
# CI stays green (git archive carries no gitignored files), and a guard that
# cries wolf only locally is one people learn to run with `|| true`.
#
# This reads the real .gitignore, so adding a new runtime path there without
# teaching the check about it fails HERE rather than in someone's terminal.
if [[ -r "$DC_GI" ]]; then
  # dc_probe <tree> <pattern> — materialise what <pattern> names in the ROOT
  # copy only and report check_dual_copy.sh's verdict. A glob gets a concrete
  # instance ("iteration-*" -> "iteration-9") so a literal exclude cannot pass
  # by accident.
  dc_probe() {
    local tree="$1" pat="$2" probe="${2//\*/9}"
    mkdir -p "$tree/cross-review/$probe" 2>/dev/null || touch "$tree/cross-review/$probe"
    [[ -d "$tree/cross-review/$probe" ]] && touch "$tree/cross-review/$probe/f"
    local rc; rc="$(dc_rc "$tree")"
    rm -rf "${tree:?}/cross-review/${probe:?}"
    echo "$rc"
  }

  dc_uncovered=""
  while IFS= read -r gi_line || [[ -n "$gi_line" ]]; do
    # Both forms check_dual_copy.sh parses, not just the first. `**/*.bak-*`
    # used to be skipped here, and it was the single line whose derivation
    # regressed behaviour -- the one entry the test did not probe.
    case "$gi_line" in
      cross-review/*) gi_pat="${gi_line#cross-review/}" ;;
      '**/'*)         gi_pat="${gi_line#**/}" ;;
      *)              continue ;;
    esac
    gi_pat="${gi_pat%/}"
    [[ -z "$gi_pat" || "$gi_pat" == */* ]] && continue
    T2="$(mktemp -d)"
    mkdir -p "$T2/cross-review" "$T2/plugins/cross-review/skills/cross-review"
    # THE .gitignore GOES IN THE FIXTURE. Without this line the check finds no
    # .gitignore, falls through to its hardcoded fallback list, and this pin
    # asserts that the fallback covers .gitignore -- validating the very list
    # the derivation replaced, and failing loudly the moment someone adds a
    # runtime path, which is precisely the workflow this change exists to end.
    # Caught by gemini-pro on PR #171 round 1; verified by running the check
    # with and without the file and getting rc=0 vs rc=1 on the same tree.
    cp "$DC_GI" "$T2/.gitignore"
    [[ "$(dc_probe "$T2" "$gi_pat")" == "0" ]] || dc_uncovered="$dc_uncovered $gi_pat"
    rm -rf "$T2"
  done < "$DC_GI"
  assert_eq "dual-copy: every gitignored runtime path is excluded" "${dc_uncovered# }" ""

  # Control: this pin has to be capable of going red. A path named ONLY in a
  # .gitignore, that no fallback entry matches, must be covered when the file
  # is present and must read as drift when it is not. If both answers were the
  # same the loop above would prove nothing about derivation -- which was the
  # defect, not a hypothetical.
  T3="$(mktemp -d)"
  mkdir -p "$T3/cross-review" "$T3/plugins/cross-review/skills/cross-review"
  touch "$T3/cross-review/zzz-derived-only.log"
  printf 'cross-review/zzz-derived-only.log\n' > "$T3/.gitignore"
  assert_eq "dual-copy: a path only .gitignore names IS excluded (derivation runs)" "$(dc_rc "$T3")" "0"
  rm -f "$T3/.gitignore"
  assert_eq "dual-copy: …and reads as drift without it (the fallback cannot know it)" "$(dc_rc "$T3")" "1"
  rm -rf "$T3"
else
  echo "  skip dual-copy gitignore coverage (.gitignore unreadable)"
fi
rm -rf "$DC_TMP"

echo "── ci/ merge gate (delegated harness) ──"

# ci/ ships a second, self-contained harness (176 offline cases) for the
# currency gate. Invoked HERE rather than left to a workflow, for the reason
# its own header gives: a harness nothing calls is advisory — it runs when
# someone remembers. One of its cases asserts that post_comment.sh still emits
# the marker the gate matches, so this is also the only check on the contract
# between the skill half and the CI half. Folded in as a single result; run it
# directly for per-case output.
CI_HARNESS="$SKILL_DIR/ci/test-cross-review-currency.sh"
if [[ -f "$CI_HARNESS" ]]; then
  if ci_out="$(bash "$CI_HARNESS" 2>&1)"; then
    ok "ci/test-cross-review-currency.sh ($(printf '%s' "$ci_out" | grep -o '[0-9]* passed' | tail -1))"
  else
    bad "ci/test-cross-review-currency.sh failed — $(printf '%s' "$ci_out" | grep -c '  FAIL') case(s); run it directly"
  fi
else
  echo "  skip ci/ harness not present"
fi

echo
echo "══ $PASS passed, $FAIL failed ══"
[[ "$FAIL" -eq 0 ]]
