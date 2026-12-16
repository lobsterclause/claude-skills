#!/usr/bin/env bash
# test_flags.sh — the 2026-09-07 fleet flags, offline.
#
# NO network, NO reviewer CLIs, NO tokens: reviewer binaries are PATH shims and
# curl is a shim that returns a canned response. Same conventions as
# run_tests.sh (assert_eq/assert_contains, mktemp -d + trap), and it is picked
# up automatically by that file's tests/test_*.sh discovery.
#
# WHY THIS FILE EXISTS SEPARATELY. run_tests.sh pins the LEGACY fleet
# (CROSS_REVIEW_KIMI_BASELINE=1, CROSS_REVIEW_OPENROUTER=1) at the top, because
# its ~40 selector/pool cases were written against it. That leaves the DEFAULT
# fleet -- glm-coding as the second baseline, OpenRouter off -- untested, which
# is the wrong half to leave uncovered: the default is what every real round
# runs. Every case below therefore sets the flags it means, explicitly, and
# never inherits them.
#
# Run:  bash tests/test_flags.sh
# Exit: 0 all green, 1 any failure.

set -uo pipefail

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
assert_eq() {
  if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (got: '$2' want: '$3')"; fi
}
assert_contains() {
  if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1 (no '$3' in output)"; fi
}
refute_contains() {
  if [[ "$2" != *"$3"* ]]; then ok "$1"; else bad "$1 (unexpected '$3' in output)"; fi
}

command -v jq >/dev/null 2>&1 || { echo "jq required to run these tests" >&2; exit 1; }

# Inherited flags would defeat the whole point of this file (see the header):
# the parent suite exports the legacy fleet, and a case that forgot to set its
# own flag would silently test the parent's choice instead of its own.
unset CROSS_REVIEW_GLM_BASELINE CROSS_REVIEW_KIMI_BASELINE CROSS_REVIEW_OPENROUTER
# The shipped pause date must not decide what the default-fleet cases below see,
# or they would change result on the day it passes. The pause has its own block.
export CROSS_REVIEW_KIMI_PAUSED_UNTIL=0
export CROSS_REVIEW_TOOL_MODE=off

# ── PATH shims + sandbox HOME (same reasoning as run_tests.sh) ───────────────
mkdir -p "$T/bin"
printf '#!/bin/sh\ncat >/dev/null 2>&1 || true\nprintf "shim review: no findings\\n"\n' >"$T/bin/kimi"
printf '#!/bin/sh\nprintf "shim\\n"\n' >"$T/bin/codex"
printf '#!/bin/sh\nif [ "$1" = "models" ]; then printf "Gemini 3.5 Flash (High)\\nGemini 4 Argon (High)\\n"; fi\n' >"$T/bin/agy"
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"
export HOME="$T/home"; mkdir -p "$HOME"
# The kimi seat needs its pinned alias in the kimi config, not just a binary.
export CROSS_REVIEW_KIMI_CONFIG="$SKILL_DIR/tests/fixtures/kimi_config.toml"
export OPENROUTER_API_KEY="sk-or-test-shim"
export ZAI_API_KEY="sk-zai-test-shim"
unset MOONSHOT_API_KEY Z_AI_API_KEY

echo "── lib_flags.sh: parsing and defaults ──"
# shellcheck source=../scripts/lib_flags.sh
. "$S/lib_flags.sh"

assert_eq "glm baseline defaults ON"  "$(cr_flag CROSS_REVIEW_GLM_BASELINE 1)"  "1"
assert_eq "kimi baseline defaults ON (Kimi Code subscription, 2026-11-18)" "$(cr_kimi_baseline_on && echo 1 || echo 0)" "1"
assert_eq "kimi baseline can be switched off" "$(CROSS_REVIEW_KIMI_BASELINE=0 cr_baseline_names)" "codex glm-coding"
assert_eq "openrouter defaults OFF"    "$(cr_flag CROSS_REVIEW_OPENROUTER 0)"    "0"
assert_eq "'true' parses as on"   "$(CROSS_REVIEW_OPENROUTER=true  cr_flag CROSS_REVIEW_OPENROUTER 0)" "1"
assert_eq "'OFF' parses as off"   "$(CROSS_REVIEW_GLM_BASELINE=OFF cr_flag CROSS_REVIEW_GLM_BASELINE 1)" "0"
assert_eq "'yes' parses as on"    "$(CROSS_REVIEW_OPENROUTER=yes   cr_flag CROSS_REVIEW_OPENROUTER 0)" "1"

# A typo must be LOUD. The whole value of a kill switch is that setting it does
# something; a flag that falls back to its default on 'ture' is a switch that
# silently isn't wired, which is the exact failure these flags exist to prevent.
FLAG_ERR="$(CROSS_REVIEW_OPENROUTER=ture cr_flag CROSS_REVIEW_OPENROUTER 0 2>&1 >/dev/null)"
rc=0; (CROSS_REVIEW_OPENROUTER=ture cr_flag CROSS_REVIEW_OPENROUTER 0 >/dev/null 2>&1) || rc=$?
assert_eq "a malformed flag returns 2" "$rc" "2"
assert_contains "a malformed flag explains itself" "$FLAG_ERR" "must be 1|0"

assert_eq "default baselines are codex + glm-coding + kimi" "$(cr_baseline_names)" "codex glm-coding kimi"
assert_eq "kimi flag adds kimi as a second baseline" \
  "$(CROSS_REVIEW_KIMI_BASELINE=1 cr_baseline_names)" "codex glm-coding kimi"
assert_eq "the old fleet is one flag pair away" \
  "$(CROSS_REVIEW_GLM_BASELINE=0 CROSS_REVIEW_KIMI_BASELINE=1 cr_baseline_names)" "codex kimi"
assert_eq "flag state is stampable as JSON" \
  "$(cr_flags_json | jq -c '[.glm_baseline, .kimi_baseline, .openrouter]')" "[true,true,false]"

echo "── the dated kimi pause ──"
NOW="$(date +%s)"
assert_eq "before the date, an unset flag leaves kimi out" \
  "$(CROSS_REVIEW_KIMI_PAUSED_UNTIL=$((NOW + 3600)) cr_baseline_names)" "codex glm-coding"
assert_eq "once the date passes, kimi is back with nothing else changed" \
  "$(CROSS_REVIEW_KIMI_PAUSED_UNTIL=$((NOW - 1)) cr_baseline_names)" "codex glm-coding kimi"
assert_eq "an explicit =1 wins over the pause" \
  "$(CROSS_REVIEW_KIMI_BASELINE=1 CROSS_REVIEW_KIMI_PAUSED_UNTIL=$((NOW + 3600)) cr_baseline_names)" "codex glm-coding kimi"
assert_eq "an explicit =0 still holds after the date" \
  "$(CROSS_REVIEW_KIMI_BASELINE=0 CROSS_REVIEW_KIMI_PAUSED_UNTIL=$((NOW - 1)) cr_baseline_names)" "codex glm-coding"
# The shipped date itself, at its own boundary: `date` is shadowed in a subshell.
assert_eq "shipped date: off one second before 2026-12-24T23:55:00Z" \
  "$(unset CROSS_REVIEW_KIMI_PAUSED_UNTIL; date() { echo 1798156499; }; cr_baseline_names)" "codex glm-coding"
assert_eq "shipped date: on at 2026-12-24T23:55:00Z" \
  "$(unset CROSS_REVIEW_KIMI_PAUSED_UNTIL; date() { echo 1798156500; }; cr_baseline_names)" "codex glm-coding kimi"
rc=0; PAUSE_ERR="$( (CROSS_REVIEW_KIMI_PAUSED_UNTIL=2026-12-25 cr_kimi_baseline_on) 2>&1 )" || rc=$?
assert_eq "a malformed pause date exits 2" "$rc" "2"
assert_contains "and says what it wants" "$PAUSE_ERR" "must be an epoch second"
PAUSE_LOG="$T/pause-runlog.jsonl"; : >"$PAUSE_LOG"
ROSTER_PAUSED="$(CROSS_REVIEW_KIMI_PAUSED_UNTIL=$((NOW + 3600)) CROSS_REVIEW_RUNLOG="$PAUSE_LOG" bash "$S/select_roster.sh" --seed 99 2>/dev/null)"
assert_contains "a paused draw still has its other baselines" ",$ROSTER_PAUSED," ",glm-coding,"
refute_contains "a paused draw has no kimi" ",$ROSTER_PAUSED," ",kimi,"
rc=0; CROSS_REVIEW_KIMI_PAUSED_UNTIL=$((NOW + 3600)) CROSS_REVIEW_KIMI_CONFIG="$T/no-such-config.toml" \
  bash "$S/detect_reviewers.sh" >/dev/null 2>&1 || rc=$?
assert_eq "detection does not require kimi while it is paused" "$rc" "0"
assert_eq "a paused kimi is not advertised as available" \
  "$(CROSS_REVIEW_KIMI_PAUSED_UNTIL=$((NOW + 3600)) bash "$S/detect_reviewers.sh" 2>/dev/null | jq -r .kimi)" "false"
assert_eq "the same machine advertises it once the pause is over" \
  "$(CROSS_REVIEW_KIMI_PAUSED_UNTIL=$((NOW - 1)) bash "$S/detect_reviewers.sh" 2>/dev/null | jq -r .kimi)" "true"
# Both scripts read cr_baseline_names inside `for ... in $(...)`, which drops the
# exit status: a bad value used to leave them with no baselines and exit 0.
for bad in CROSS_REVIEW_KIMI_PAUSED_UNTIL=2026-12-25 CROSS_REVIEW_KIMI_BASELINE=maybe CROSS_REVIEW_GLM_BASELINE=maybe; do
  for entry in detect_reviewers.sh select_roster.sh; do
    rc=0; env "$bad" CROSS_REVIEW_RUNLOG="$PAUSE_LOG" bash "$S/$entry" >/dev/null 2>&1 || rc=$?
    assert_eq "$entry stops on $bad" "$rc" "2"
  done
done

echo "── detect_reviewers.sh under the new defaults ──"
DET="$(bash "$S/detect_reviewers.sh" 2>"$T/det.err")"; det_rc=$?
assert_eq "detection exits 0 when the glm-coding key is present" "$det_rc" "0"
assert_eq "glm-coding reported available" "$(jq -r '."glm-coding"' <<<"$DET")" "true"
# The OpenRouter key IS present in this environment. Reporting the pool as
# available while nothing will dispatch it is exactly the detection/dispatch
# drift lib_flags.sh exists to prevent.
assert_eq "openrouter reported UNavailable despite a live key" "$(jq -r '.openrouter' <<<"$DET")" "false"
assert_eq "an OR pool seat reports unavailable too" "$(jq -r '.glm' <<<"$DET")" "false"

DET_OR="$(CROSS_REVIEW_OPENROUTER=1 bash "$S/detect_reviewers.sh" 2>/dev/null)"
assert_eq "the flag brings the pool back" "$(jq -r '.openrouter' <<<"$DET_OR")" "true"

# Moonshot rides its own key and its own bill: the OpenRouter switch must not
# take it with it. (Probed with a key present so the assertion is about the
# gate, not about the key.)
DET_MS="$(MOONSHOT_API_KEY=sk-ms-shim bash "$S/detect_reviewers.sh" 2>/dev/null)"
assert_eq "the OR switch does not disable the direct-Moonshot seats" \
  "$(jq -r '.kimi27' <<<"$DET_MS")" "true"

# Baselines still fail CLOSED — now on a missing KEY, not a missing binary.
NOKEY_ERR="$(env -u ZAI_API_KEY bash "$S/detect_reviewers.sh" 2>&1 >/dev/null)"; nokey_rc=$?
assert_eq "no glm-coding key → detection exits nonzero" "$([[ $nokey_rc -ne 0 ]] && echo yes || echo no)" "yes"
assert_contains "and says it is a key, not a PATH problem" "$NOKEY_ERR" "~/.config/zai/key"
assert_contains "and names the way back to kimi" "$NOKEY_ERR" "CROSS_REVIEW_KIMI_BASELINE=1"

echo "── select_roster.sh under the new defaults ──"
FIXLOG="$T/runlog.jsonl"; : >"$FIXLOG"
ROSTER="$(CROSS_REVIEW_RUNLOG="$FIXLOG" bash "$S/select_roster.sh" --seed 99 2>/dev/null)"
assert_contains "codex is still a baseline" "$ROSTER" "codex"
assert_contains "glm-coding is the second baseline" "$ROSTER" "glm-coding"
assert_contains "kimi is a baseline by default" ",$ROSTER," ",kimi,"
ROSTER_NOKIMI="$(CROSS_REVIEW_KIMI_BASELINE=0 CROSS_REVIEW_RUNLOG="$FIXLOG" bash "$S/select_roster.sh" --seed 99 2>/dev/null)"
refute_contains "CROSS_REVIEW_KIMI_BASELINE=0 takes kimi out" ",$ROSTER_NOKIMI," ",kimi,"
for or_seat in glm deepseek minimax qwen grok; do
  refute_contains "OR seat '$or_seat' is not drawn while the lane is off" ",$ROSTER," ",$or_seat,"
done

ROSTER_LEGACY="$(CROSS_REVIEW_GLM_BASELINE=0 CROSS_REVIEW_KIMI_BASELINE=1 CROSS_REVIEW_OPENROUTER=1 \
  CROSS_REVIEW_RUNLOG="$FIXLOG" bash "$S/select_roster.sh" --seed 99 2>/dev/null)"
assert_contains "the legacy flags restore the kimi baseline" ",$ROSTER_LEGACY," ",kimi,"
refute_contains "and drop glm-coding" ",$ROSTER_LEGACY," ",glm-coding,"

echo "── run_reviewers.sh: the glm-coding lane ──"
REPO="$T/repo"; mkdir -p "$REPO"; cd "$REPO"
git init -q -b main 2>/dev/null || git init -q
seq 1 20 >f.txt; git add .; git -c user.email=t@t -c user.name=t commit -qm init >/dev/null
git checkout -qb feat
seq 1 60 >f.txt; git add .; git -c user.email=t@t -c user.name=t commit -qm change >/dev/null

cat >"$T/canned.json" <<'EOF'
{"choices":[{"message":{"content":"## Critical\nNone.\n\n## High\nNone. Clean — no findings."}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}
EOF
cat >"$T/bin/curl" <<SHIM
#!/bin/sh
cat >"$T/curl_stdin.txt"
printf '%s\n' "\$@" >"$T/curl_argv.txt"
cat "$T/canned.json"
SHIM
chmod +x "$T/bin/curl"

bash "$S/run_reviewers.sh" --base main --out "$T/o_glmc" --reviewers glm-coding >/dev/null 2>&1 || true
assert_eq "glm-coding lane writes meta" "$([[ -f "$T/o_glmc/glm-coding.meta.json" ]] && echo yes || echo no)" "yes"
assert_eq "meta records the Z.ai lane, not OpenRouter" \
  "$(jq -r '.cli' "$T/o_glmc/glm-coding.meta.json")" "zai"
assert_eq "meta records the pinned model from the profile" \
  "$(jq -r '.model' "$T/o_glmc/glm-coding.meta.json")" "glm-5.4"
assert_eq "the lane succeeded end to end" \
  "$(jq -r '.exit_code' "$T/o_glmc/glm-coding.meta.json")" "0"
# The key must be the Z.ai one and must arrive on stdin, never argv — the same
# contract the OpenRouter lane is held to (PR #18 pass 1 / the 14 leaked tokens).
assert_contains "the Z.ai key reaches curl on stdin" \
  "$(cat "$T/curl_stdin.txt" 2>/dev/null)" "Authorization: Bearer sk-zai-test-shim"
refute_contains "the Z.ai key never appears in argv" "$(cat "$T/curl_argv.txt" 2>/dev/null)" "sk-zai-test-shim"
refute_contains "the OpenRouter key is not what this lane sends" \
  "$(cat "$T/curl_stdin.txt" 2>/dev/null)" "sk-or-test-shim"
assert_contains "the endpoint is the coding-plan endpoint" \
  "$(cat "$T/curl_argv.txt" 2>/dev/null)" "api.z.ai/api/coding/paas/v4/chat/completions"
# X-Title is OpenRouter-specific attribution; other endpoints must not get it.
refute_contains "no OpenRouter X-Title header on the Z.ai lane" \
  "$(cat "$T/curl_argv.txt" 2>/dev/null)" "X-Title"

ENDPOINT_ALT="https://example.invalid/v4/chat/completions"
CROSS_REVIEW_ZAI_ENDPOINT="$ENDPOINT_ALT" \
  bash "$S/run_reviewers.sh" --base main --out "$T/o_glmc2" --reviewers glm-coding >/dev/null 2>&1 || true
assert_contains "CROSS_REVIEW_ZAI_ENDPOINT redirects the lane" \
  "$(cat "$T/curl_argv.txt" 2>/dev/null)" "$ENDPOINT_ALT"

echo "── run_reviewers.sh: the OpenRouter kill switch ──"
OR_ERR="$(bash "$S/run_reviewers.sh" --base main --out "$T/o_or" --reviewers glm 2>&1 >/dev/null || true)"
assert_contains "an explicitly requested OR seat is refused, with the reason" \
  "$OR_ERR" "CROSS_REVIEW_OPENROUTER=0"
assert_eq "and it never ran" "$([[ -f "$T/o_or/glm.meta.json" ]] && echo ran || echo skipped)" "skipped"
# CONTROL: the same request with the lane on must dispatch, or the assertion
# above would also pass on a build that simply broke the glm seat.
CROSS_REVIEW_OPENROUTER=1 bash "$S/run_reviewers.sh" --base main --out "$T/o_or2" --reviewers glm >/dev/null 2>&1 || true
assert_eq "control: the flag on dispatches the same seat" \
  "$([[ -f "$T/o_or2/glm.meta.json" ]] && echo ran || echo skipped)" "ran"

# The or_fallback rescue lane is part of the OpenRouter implementation, so the
# switch has to cover it too: a seat whose profile says or_fallback.enabled must
# NOT reach OpenRouter while the lane is off. kimi is that seat (its profile
# carries or_fallback), and the trigger has to be an ACCOUNT WALL, not any old
# failure — fallback_eligible.sh is deliberately narrow, so a shim that merely
# exits 1 would prove nothing in either direction (both arms would "stay down").
printf '#!/bin/sh\necho "insufficient balance for this account" >&2\nexit 1\n' >"$T/bin/kimi"; chmod +x "$T/bin/kimi"
bash "$S/run_reviewers.sh" --base main --out "$T/o_fb" --reviewers kimi >/dev/null 2>&1 || true
assert_eq "a failing baseline does not fall back to a disabled OpenRouter" \
  "$([[ -f "$T/o_fb/kimi.fallback.warning" ]] && echo fell-back || echo stayed-down)" "stayed-down"
CROSS_REVIEW_OPENROUTER=1 bash "$S/run_reviewers.sh" --base main --out "$T/o_fb2" --reviewers kimi >/dev/null 2>&1 || true
assert_eq "control: with the lane on it does fall back" \
  "$([[ -f "$T/o_fb2/kimi.fallback.warning" ]] && echo fell-back || echo stayed-down)" "fell-back"
rm -f "$T/bin/curl"

echo "── kimi: the binary without the subscription alias is not a ready baseline ──"
printf '[models."kimi-k27-code"]\nprovider = "kimi-moonshot"\n' >"$T/kimi_old.toml"
NOALIAS="$(CROSS_REVIEW_KIMI_CONFIG="$T/kimi_old.toml" bash "$S/detect_reviewers.sh" 2>"$T/noalias.err")"; noalias_rc=$?
assert_eq "a config without the pinned alias reports kimi unavailable" "$(jq -r .kimi <<<"$NOALIAS")" "false"
assert_eq "…and detection fails closed on the missing baseline" "$noalias_rc" "1"
assert_contains "…and says how to fix it" "$(cat "$T/noalias.err")" "kimi login"
assert_eq "no kimi config at all is the same answer" \
  "$(CROSS_REVIEW_KIMI_CONFIG="$T/does-not-exist.toml" bash "$S/detect_reviewers.sh" 2>/dev/null | jq -r .kimi)" "false"
assert_eq "with the baseline flagged off, a missing alias blocks nothing" \
  "$(CROSS_REVIEW_KIMI_BASELINE=0 CROSS_REVIEW_KIMI_CONFIG="$T/kimi_old.toml" bash "$S/detect_reviewers.sh" >/dev/null 2>&1; echo $?)" "0"
ROSTER_NOALIAS="$(CROSS_REVIEW_KIMI_CONFIG="$T/kimi_old.toml" CROSS_REVIEW_RUNLOG="$FIXLOG" bash "$S/select_roster.sh" --seed 99 2>/dev/null)"
assert_eq "select_roster.sh agrees: kimi is not drafted without the alias" \
  "$([[ ",$ROSTER_NOALIAS," == *",kimi,"* ]] && echo drafted || echo left-out)" "left-out"

echo "── kimi: the alias check reads the config the way the CLI does ──"
alias_ready() { ( source "$S/lib_flags.sh"; cr_kimi_alias_ready ) >/dev/null 2>&1 && echo ready || echo not-ready; }
printf '# [models."kimi-code/k3.1-pro"]\n[models."kimi-k27-code"]\n' >"$T/kimi_commented.toml"
assert_eq "a commented-out header is not a configured model" \
  "$(CROSS_REVIEW_KIMI_CONFIG="$T/kimi_commented.toml" alias_ready)" "not-ready"
printf "  [ models . 'kimi-code/k3.1-pro' ]   # subscription\n" >"$T/kimi_variant.toml"
assert_eq "single quotes, inner whitespace and a trailing comment still match" \
  "$(CROSS_REVIEW_KIMI_CONFIG="$T/kimi_variant.toml" alias_ready)" "ready"
printf '[models."kimi-code/k3.1-pro-max"]\n' >"$T/kimi_prefix.toml"
assert_eq "a longer alias sharing the prefix does not match" \
  "$(CROSS_REVIEW_KIMI_CONFIG="$T/kimi_prefix.toml" alias_ready)" "not-ready"
printf '[models."kimi-code/k3.1-pro"]\r\nprovider = "x"\r\n' >"$T/kimi_crlf.toml"
assert_eq "a CRLF config is the same config" \
  "$(CROSS_REVIEW_KIMI_CONFIG="$T/kimi_crlf.toml" alias_ready)" "ready"
printf '[models."kimi-code/k3.1-pro "]\n' >"$T/kimi_padded.toml"
assert_eq "whitespace inside the quoted key makes it a different key" \
  "$(CROSS_REVIEW_KIMI_CONFIG="$T/kimi_padded.toml" alias_ready)" "not-ready"
mkdir -p "$T/share_old"; cp "$T/kimi_old.toml" "$T/share_old/config.toml"
assert_contains "the warning names the config that was actually checked" \
  "$(env -u CROSS_REVIEW_KIMI_CONFIG KIMI_SHARE_DIR="$T/share_old" bash "$S/detect_reviewers.sh" 2>&1 >/dev/null)" "$T/share_old/config.toml"
mkdir -p "$T/share"; cp "$SKILL_DIR/tests/fixtures/kimi_config.toml" "$T/share/config.toml"
assert_eq "KIMI_SHARE_DIR is where the config is looked for when set" \
  "$(env -u CROSS_REVIEW_KIMI_CONFIG KIMI_SHARE_DIR="$T/share" bash -c 'source "$0/lib_flags.sh"; cr_kimi_alias_ready && echo ready || echo not-ready' "$S")" "ready"
assert_eq "…and an empty KIMI_SHARE_DIR dir is not ready" \
  "$(mkdir -p "$T/share_empty"; env -u CROSS_REVIEW_KIMI_CONFIG KIMI_SHARE_DIR="$T/share_empty" bash -c 'source "$0/lib_flags.sh"; cr_kimi_alias_ready && echo ready || echo not-ready' "$S")" "not-ready"
printf '{ not json' >"$T/bad_profiles.json"
assert_eq "a malformed profile file fails closed" \
  "$(CROSS_REVIEW_PROFILES_FILE="$T/bad_profiles.json" alias_ready)" "not-ready"
assert_eq "a missing profile file fails closed" \
  "$(CROSS_REVIEW_PROFILES_FILE="$T/nope.json" alias_ready)" "not-ready"
printf '{"kimi":{}}' >"$T/nopin_profiles.json"
assert_eq "a readable profile with no pinned alias has nothing to check" \
  "$(CROSS_REVIEW_PROFILES_FILE="$T/nopin_profiles.json" CROSS_REVIEW_KIMI_CONFIG="$T/does-not-exist.toml" alias_ready)" "ready"

echo "── kimi: inherited KIMI_* overrides cannot move the pinned model ──"
printf '#!/bin/sh\ncat >/dev/null 2>&1 || true\nprintf "base=%%s model=%%s key=%%s\\n" "${KIMI_BASE_URL:-unset}" "${KIMI_MODEL_NAME:-unset}" "${KIMI_API_KEY:-unset}" >"%s/kimi.env"\nprintf "## Findings\\nNo Critical, High, Medium or Low findings. Verdict: CLEAN.\\n"\n' "$T" >"$T/bin/kimi"; chmod +x "$T/bin/kimi"
KIMI_BASE_URL=https://elsewhere.example/v1 KIMI_MODEL_NAME=some-other-model KIMI_API_KEY=sk-test-shim \
  bash "$S/run_reviewers.sh" --base main --out "$T/o_env" --reviewers kimi >/dev/null 2>"$T/o_env.err" || true
assert_eq "the kimi CLI sees none of the inherited overrides" \
  "$(cat "$T/kimi.env" 2>/dev/null)" "base=unset model=unset key=unset"
assert_contains "…and the run says it dropped them" "$(cat "$T/o_env.err")" "ignoring inherited KIMI_BASE_URL"
assert_eq "no subshell wraps the kimi call (cleanup_pids must reach the CLI)" \
  "$(awk '/^run_kimi\(\)/,/^}/' "$S/run_reviewers.sh" | grep -c 'run_with_timeout "\$kimi_budget" env ')" "1"

echo "── run_reviewers.sh: a malformed flag stops the round ──"
BAD_RC=0
CROSS_REVIEW_OPENROUTER=ture bash "$S/run_reviewers.sh" --base main --out "$T/o_bad" --reviewers glm-coding >/dev/null 2>&1 || BAD_RC=$?
assert_eq "a typo'd flag fails the run instead of defaulting" "$BAD_RC" "2"

cd "$SKILL_DIR"
echo
echo "══ $PASS passed, $FAIL failed ══"
[[ "$FAIL" -eq 0 ]]
