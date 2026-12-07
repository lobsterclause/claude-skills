#!/usr/bin/env bash
# test_repeat_pass_guard.sh — offline fixture test for scripts/check_repeat_pass.sh.
# NO network, no reviewer CLIs, no git repo required: the guard takes the base
# and head SHAs as arguments so its logic can be exercised deterministically.
#
# What it pins: a pass >= 2 that reuses the SAME base as the previous pass is a
# full re-review of code already reviewed. SKILL.md's re-review loop mandates
# passing the previous pass's HEAD as --base; measured 2026-08-29, 29% of
# August's multi-pass rounds ignored it (43 PRs; 162,929 diff lines re-read).
# That rule was prose, so it was advisory. This guard makes it binding.
#
# Run:  bash tests/test_repeat_pass_guard.sh
# Exit: 0 all green, 1 any failure.

set -uo pipefail

SKILL_DIR="$(cd "$(dirname "$0")/.." && pwd)"
GUARD="$SKILL_DIR/scripts/check_repeat_pass.sh"

PASS=0
FAIL=0
ok()  { echo "  ok   $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL $1"; FAIL=$((FAIL + 1)); }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
STATE="$TMP/state"

[[ -x "$GUARD" || -f "$GUARD" ]] || { echo "FATAL: $GUARD missing"; exit 1; }

# run_guard <expected_rc> <label> [extra args...]
run_guard() {
  local want="$1" label="$2"; shift 2
  local out rc
  out="$(bash "$GUARD" --state-dir "$STATE" "$@" 2>&1)"; rc=$?
  if [[ "$rc" == "$want" ]]; then ok "$label"; else
    bad "$label (rc=$rc want=$want)"; echo "      out: ${out//$'\n'/ | }"
  fi
}

run_rebase_guard() {
  local want="$1" label="$2"; shift 2
  local out rc
  out="$(cd "$REBASE" && bash "$GUARD" --state-dir "$REBASE_STATE" \
    --project rebased --branch pr-42 "$@" 2>&1)"; rc=$?
  if [[ "$rc" == "$want" ]]; then ok "$label"; else
    bad "$label (rc=$rc want=$want)"; echo "      out: ${out//$'\n'/ | }"
  fi
  printf '%s' "$out"
}

BASE1=1111111111111111111111111111111111111111
BASE2=2222222222222222222222222222222222222222
HEAD1=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
HEAD2=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

echo "── first pass on a fresh branch is always allowed ──"
run_guard 0 "no prior state -> proceed" \
  --project demo --branch feat/x --base-sha "$BASE1" --head-sha "$HEAD1"

echo "── recording a pass ──"
run_guard 0 "--record writes state" \
  --record --project demo --branch feat/x --base-sha "$BASE1" --head-sha "$HEAD1"
if [[ -n "$(find "$STATE" -type f 2>/dev/null)" ]]; then ok "state file created"
else bad "state file created"; fi

echo "── the defect: pass 2 reusing pass 1's base ──"
run_guard 3 "same base + moved HEAD -> BLOCKED (full re-review)" \
  --project demo --branch feat/x --base-sha "$BASE1" --head-sha "$HEAD2"

echo "── the guard must not fire on legitimate shapes ──"
run_guard 3 "synthetic prior HEAD without git history fails closed" \
  --project demo --branch feat/x --base-sha "$HEAD1" --head-sha "$HEAD2"
run_guard 0 "same base + UNMOVED HEAD -> allowed (retry after a failed round)" \
  --project demo --branch feat/x --base-sha "$BASE1" --head-sha "$HEAD1"
run_guard 0 "different branch, same base -> allowed (every PR shares origin/develop)" \
  --project demo --branch feat/other --base-sha "$BASE1" --head-sha "$HEAD2"
run_guard 0 "different project, same branch+base -> allowed" \
  --project other --branch feat/x --base-sha "$BASE1" --head-sha "$HEAD2"
run_guard 3 "unrelated base without verifiable history fails closed" \
  --project demo --branch feat/x --base-sha "$BASE2" --head-sha "$HEAD2"

echo "── the escape hatch (SKILL.md: fixes structural enough to invalidate context) ──"
out="$(CROSS_REVIEW_ALLOW_FULL_REREVIEW=1 bash "$GUARD" --state-dir "$STATE" \
  --project demo --branch feat/x --base-sha "$BASE1" --head-sha "$HEAD2" 2>&1)"; rc=$?
if [[ "$rc" == 3 ]]; then ok "override cannot bypass unverifiable history"
else bad "override (rc=$rc want=3)"; fi
run_guard 3 "--allow-full-rereview cannot bypass unverifiable history" \
  --allow-full-rereview --project demo --branch feat/x --base-sha "$BASE1" --head-sha "$HEAD2"

echo "── a rebased pass uses the explicit target merge-base ──"
REBASE="$TMP/rebase_repo"; REBASE_STATE="$TMP/rebase_state"
mkdir -p "$REBASE"
(
  cd "$REBASE" || exit 1
  git init -q . && git config user.email test@example.invalid && git config user.name test
  echo target > target.txt && git add target.txt && git commit -qm target-base
  git branch target
  TARGET_OLD="$(git rev-parse HEAD)"
  git checkout -qb pr-42
  echo original > pr.txt && git add pr.txt && git commit -qm original-pr
  PRIOR_HEAD="$(git rev-parse HEAD)"
  bash "$GUARD" --state-dir "$REBASE_STATE" --project rebased --branch pr-42 \
    --record --base-sha "$TARGET_OLD" --head-sha "$PRIOR_HEAD" >/dev/null
  echo fix >> pr.txt && git commit -qam incremental-fix
  LINEAR_HEAD="$(git rev-parse HEAD)"
  git checkout -q target
  echo advanced >> target.txt && git commit -qam advance-target
  TARGET_NEW="$(git rev-parse HEAD)"
  git tag target refs/heads/target
  git checkout -q -B pr-42 refs/heads/target
  git cherry-pick "$PRIOR_HEAD" >/dev/null 2>&1
  REBASED_HEAD="$(git rev-parse HEAD)"
  printf '%s\n' "$TARGET_OLD" > "$TMP/target_old"
  printf '%s\n' "$TARGET_NEW" > "$TMP/target_new"
  printf '%s\n' "$PRIOR_HEAD" > "$TMP/prior_head"
  printf '%s\n' "$LINEAR_HEAD" > "$TMP/linear_head"
  printf '%s\n' "$REBASED_HEAD" > "$TMP/rebased_head"
) || { bad "rebase fixture setup"; exit 1; }
TARGET_OLD="$(cat "$TMP/target_old")"
TARGET_NEW="$(cat "$TMP/target_new")"
PRIOR_HEAD="$(cat "$TMP/prior_head")"
LINEAR_HEAD="$(cat "$TMP/linear_head")"
REBASED_HEAD="$(cat "$TMP/rebased_head")"

run_rebase_guard 0 "ordinary incremental delta accepts an ancestor prior HEAD" \
  --base-sha "$PRIOR_HEAD" --head-sha "$LINEAR_HEAD"
run_rebase_guard 3 "non-ancestor prior HEAD refuses when target ref is missing" \
  --base-sha "$PRIOR_HEAD" --head-sha "$REBASED_HEAD"
run_rebase_guard 3 "ambiguous short target ref is refused" \
  --base-sha "$TARGET_NEW" --head-sha "$REBASED_HEAD" --target-ref target
run_rebase_guard 3 "missing fully-qualified target ref is refused" \
  --base-sha "$TARGET_NEW" --head-sha "$REBASED_HEAD" \
  --target-ref refs/remotes/origin/missing
run_rebase_guard 0 "rebased pass accepts the explicit target merge-base" \
  --base-sha "$TARGET_NEW" --head-sha "$REBASED_HEAD" --target-ref refs/heads/target
run_rebase_guard 0 "structural override preserves a verified target merge-base" \
  --allow-full-rereview --base-sha "$TARGET_NEW" --head-sha "$REBASED_HEAD" \
  --target-ref refs/heads/target
run_rebase_guard 3 "stale prior HEAD is refused even with the target ref" \
  --base-sha "$PRIOR_HEAD" --head-sha "$REBASED_HEAD" --target-ref refs/heads/target
run_rebase_guard 3 "structural override cannot authorize stale prior HEAD" \
  --allow-full-rereview --base-sha "$PRIOR_HEAD" --head-sha "$REBASED_HEAD" \
  --target-ref refs/heads/target

echo "── stale state must not block forever ──"
run_guard 0 "record older than the window -> allowed" \
  --window-hours 0 --project demo --branch feat/x --base-sha "$BASE1" --head-sha "$HEAD2"

echo "── the block must name the base the caller should have used ──"
out="$(bash "$GUARD" --state-dir "$STATE" --project demo --branch feat/x \
  --base-sha "$BASE1" --head-sha "$HEAD2" 2>&1)"
if grep -q -- '--target-ref' <<< "$out"; then ok "message requires verifiable target history"
else bad "message requires target ref (got: ${out//$'\n'/ | })"; fi

echo "── a branch name with slashes must not escape the state dir ──"
run_guard 0 "--record with a slashed branch name" \
  --record --project demo --branch "feat/a/b/c" --base-sha "$BASE1" --head-sha "$HEAD1"
run_guard 3 "slashed branch key round-trips" \
  --project demo --branch "feat/a/b/c" --base-sha "$BASE1" --head-sha "$HEAD2"
if [[ -z "$(find "$STATE" -mindepth 2 -type d 2>/dev/null)" ]]; then
  ok "no nested directories created from the branch name"
else bad "branch name created nested directories"; fi

echo "── --pass-context: the pass number the effort ladder reads ──"
# pc <label> <want> [args...] — asserts the printed answer AND that a query
# never gates: --pass-context must exit 0 even where the gate would exit 3.
pc() {
  local label="$1" want="$2"; shift 2
  local got rc
  got="$(bash "$GUARD" --pass-context --state-dir "$STATE" "$@" 2>/dev/null)"; rc=$?
  if [[ "$got" == "$want" && "$rc" -eq 0 ]]; then ok "$label"
  else bad "$label (got='$got' rc=$rc want='$want' rc=0)"; fi
}

# It reports the round ABOUT TO RUN, not the one last recorded: feat/x has one
# recorded pass above, so the next round is pass 2.
pc "unreviewed branch -> 1"            1 --project demo --branch feat/never
pc "one recorded pass -> next is 2"    2 --project demo --branch feat/x
pc "a sibling branch is still 1"       1 --project demo --branch feat/other
pc "a different project is 1"          1 --project other --branch feat/x
# Staleness is the gate's own rule, reused: a record past the window is not
# evidence of a prior pass, so a revisit days later pays full effort again.
pc "a stale record -> 1"               1 --project demo --branch feat/x --window-hours 0
# The query must answer even for a branch the gate would BLOCK — the caller
# reads it on exactly that path, and an exit 3 here would abort the round.
pc "queries the blocked shape, does not block" 2 --project demo --branch feat/x
# A missing state dir must not make the query fail; effort just stays default.
pc "absent state dir -> 1, not an error" 1 --project demo --branch feat/x --state-dir "$TMP/nonexistent"

# The counter has to keep climbing across rounds — a dial that reads "2"
# forever would never reach the pass-3+ step where the measured waste is.
COUNT_STATE="$TMP/count_state"
pc_at() { bash "$GUARD" --pass-context --state-dir "$COUNT_STATE" --project c --branch feat/c 2>/dev/null; }
rec_at() { bash "$GUARD" --record --state-dir "$COUNT_STATE" --project c --branch feat/c \
             --base-sha "$1" --head-sha "$2" >/dev/null 2>&1; }
seq_got=""
for i in 1 2 3 4; do
  seq_got="$seq_got$(pc_at)"
  rec_at "base$i" "head$i"
done
if [[ "$seq_got" == "1234" ]]; then ok "the counter climbs across rounds (1,2,3,4)"
else bad "counter sequence (got='$seq_got' want='1234')"; fi

# ...but a ROUND is not a WRITE. SKILL.md step 3 tells the caller to dispatch a
# slow seat as a SEPARATE background run_reviewers.sh into the same run_dir, and
# step 6 lets the next pass begin while it trails, so two processes reach the
# `any_ok` record with IDENTICAL shas. next_pass() adds one to whatever is
# stored, so that counted one pass as two and the ladder served `medium` on a
# real pass 2 — stepping down early and silently, on exactly the large rounds
# that trail because they are large. codex, PR #173 round 1.
IDEM="$TMP/idem_state"
pc_i() { bash "$GUARD" --pass-context --state-dir "$IDEM" --project i --branch feat/i 2>/dev/null; }
rec_i() { bash "$GUARD" --record --state-dir "$IDEM" --project i --branch feat/i \
            --base-sha "$1" --head-sha "$2" >/dev/null 2>&1; }
rec_i B H1
first_i="$(pc_i)"
rec_i B H1                      # the trailing lane, same round, same shas
rec_i B H1                      # and again, for good measure
if [[ "$(pc_i)" == "$first_i" && "$first_i" == "2" ]]; then
  ok "a trailing lane re-recording the same round does not advance the counter"
else bad "idempotent record (first='$first_i' after-retries='$(pc_i)' want both 2)"; fi

# The other half of the same rule: collapsing repeats must not freeze the dial.
rec_i H1 H2
if [[ "$(pc_i)" == "3" ]]; then ok "…and a genuinely new round still increments"
else bad "new round after repeats (got='$(pc_i)' want 3)"; fi

# The record is written temp-and-rename, so a reader never sees a partial one
# and no scratch file is left behind for the next round to trip over.
# CHARACTERIZATION, not a regression pin: it is green against the pre-fix guard
# too (which wrote in place and so also left nothing). It exists to catch a
# future leak in the rename path, and it has never been red — said plainly
# because the two pins above it were verified red against 4b26352 and this one
# cannot make that claim.
if [[ -z "$(ls -A "$IDEM" 2>/dev/null | grep '\.tmp$')" ]]; then
  ok "record write leaves no temp file behind"
else bad "temp file left in $IDEM: $(ls -A "$IDEM" | tr '\n' ' ')"; fi

# A record written before the counter existed is still evidence of one pass.
# --state-dir is used verbatim (the /last_base suffix is only appended to the
# DEFAULT), so the record files sit directly in it.
LEGACY="$TMP/legacy_state"
mkdir -p "$LEGACY"
LK="$(ls "$COUNT_STATE" | head -1)"
printf '{"project":"c","branch":"feat/c","base_sha":"b","head_sha":"h","epoch":%s}\n' \
  "$(date +%s)" > "$LEGACY/$LK"
got="$(bash "$GUARD" --pass-context --state-dir "$LEGACY" --project c --branch feat/c 2>/dev/null)"
if [[ "$got" == "2" ]]; then ok "a record with no counter reads as one prior pass"
else bad "legacy record (got='$got' want='2')"; fi

# Garbage in the counter must not produce a garbage pass number.
printf '{"project":"c","branch":"feat/c","base_sha":"b","head_sha":"h","epoch":%s,"passes":"nope"}\n' \
  "$(date +%s)" > "$LEGACY/$LK"
got="$(bash "$GUARD" --pass-context --state-dir "$LEGACY" --project c --branch feat/c 2>/dev/null)"
if [[ "$got" == "2" ]]; then ok "a non-numeric counter falls back, not crashes"
else bad "corrupt counter (got='$got' want='2')"; fi

# ── integration: the guard must stop run_reviewers.sh BEFORE it dispatches ──
#
# Regression pin. The first wiring used `if ! bash "$guard"; then _grc=$?`,
# where $? is the NEGATED status (0), not the guard's exit code — so a blocked
# round printed "REFUSING", then reported "guard returned 0 — continuing", and
# dispatched every reviewer anyway. The unit tests above all passed while the
# integration was inert: the guard was correct and the caller ignored it.
#
# Offline by construction: if the guard works, no reviewer is ever reached.
# ── the guard has to work where cross-review actually runs: DETACHED ──
#
# This is the pin the whole --subject-id flag exists for. Cross-review reviews
# inside a worktree, and a worktree is on a detached HEAD, where
# `git branch --show-current` prints NOTHING and exits 0. With no branch there
# is no state key: the gate could not fire, --record wrote nothing, and
# --pass-context answered 1 forever, so the codex effort ladder sat at default
# effort on every pass. #166 and #168 both shipped inert in production for this
# reason, and every test passed the whole time — because tests run on a branch.
#
# So these run on a real detached HEAD. A test for a detached-HEAD bug that
# checks out a branch first is testing the case that already worked.
echo "── detached HEAD: identity must come from --subject-id, not from git ──"
DET="$TMP/detached"; mkdir -p "$DET"
(
  cd "$DET" || exit 1
  git init -q . && git config user.email t@t && git config user.name t
  echo a > f.txt && git add f.txt && git commit -qm one
  git checkout -q --detach HEAD
) >/dev/null 2>&1

if [[ "$(cd "$DET" && git branch --show-current 2>/dev/null; echo "rc=$?")" == "rc=0" ]]; then
  ok "precondition: git names no branch on a detached HEAD (and exits 0)"
else bad "precondition: detached HEAD fixture"; fi

DST="$TMP/det_state"
det() { (cd "$DET" && bash "$GUARD" --state-dir "$DST" "$@" 2>/dev/null); }

# Without an identity the guard cannot key anything — that is the bug, pinned
# so a future change cannot quietly reintroduce it while looking fixed.
det --record --base-sha aaa --head-sha bbb >/dev/null 2>&1
if [[ -z "$(ls "$DST" 2>/dev/null)" ]]; then
  ok "detached + no identity: nothing is recorded (the defect, pinned)"
else bad "detached + no identity should record nothing"; fi

# With one, everything works — and the counter must CLIMB, or the ladder can
# never reach its pass-3 step.
seq_det=""
for i in 1 2 3; do
  seq_det="$seq_det$(det --pass-context --branch pr-42)"
  det --record --branch pr-42 --base-sha "b$i" --head-sha "h$i" >/dev/null 2>&1
done
if [[ "$seq_det" == "123" ]]; then ok "detached + --subject-id: pass counter climbs 1,2,3"
else bad "detached counter (got='$seq_det' want='123')"; fi

# Two PRs reviewed detached must not share a key. This is why a literal
# "detached" would have been the wrong fix: they also share a base, so the
# guard would start refusing unrelated PRs.
if [[ "$(det --pass-context --branch pr-99)" == "1" ]]; then
  ok "a second subject on a detached HEAD gets its own key"
else bad "detached subjects must not collide"; fi

echo "── integration: run_reviewers.sh honours the block ──"
RR="$SKILL_DIR/scripts/run_reviewers.sh"
if [[ -f "$RR" ]] && command -v git >/dev/null 2>&1; then
  REPO="$TMP/repo"
  mkdir -p "$REPO"
  (
    cd "$REPO" || exit 1
    git init -q . && git config user.email t@t && git config user.name t
    echo one > f.txt && git add f.txt && git commit -qm base
    git rev-parse HEAD > "$TMP/base_sha"
    git checkout -qb feat/guard && echo two >> f.txt && git commit -qam fix1
    git rev-parse HEAD > "$TMP/head1"
  ) >/dev/null 2>&1
  B="$(cat "$TMP/base_sha")"; H1="$(cat "$TMP/head1")"

  export CROSS_REVIEW_STATE_DIR="$TMP/integ_state"
  # Derived, not --project: the key is whatever run_reviewers.sh will derive
  # from inside the repo (#259 changed it from the directory basename).
  (cd "$REPO" && bash "$GUARD" --record --branch feat/guard     --base-sha "$B" --head-sha "$H1") >/dev/null 2>&1
  # a fix commit lands, then the caller wrongly re-uses the original base
  (cd "$REPO" && echo three >> f.txt && git commit -qam fix2) >/dev/null 2>&1

  out="$(cd "$REPO" && timeout 60 bash "$RR" --base "$B" --out "$TMP/integ_out" \
        --reviewers codex 2>&1)"; rc=$?
  if [[ "$rc" -eq 3 ]]; then ok "run_reviewers.sh exits 3 on a blocked repeat pass"
  else bad "run_reviewers.sh exit (rc=$rc want=3)"; echo "      out: ${out//$'"'"'\n'"'"'/ | }"; fi

  if grep -q "repeat_pass_same_base" "$TMP/integ_out/run.meta.json" 2>/dev/null; then
    ok "run.meta.json preserves reason=repeat_pass_same_base"
  else bad "run.meta.json reason"; fi

  # The whole point: nothing was spent.
  if [[ -z "$(find "$TMP/integ_out" -name '*.stdout' 2>/dev/null)" ]]; then
    ok "no reviewer was dispatched"
  else bad "a reviewer was dispatched despite the block"; fi
  unset CROSS_REVIEW_STATE_DIR

  # ── the effort dial reaches the codex argv (not just the variable) ──
  #
  # The dial is worth nothing if it stops at a shell variable, so assert on
  # what codex is actually invoked with. A stub named `codex` on PATH records
  # its argv and exits 0; no network, no real reviewer.
  BIN="$TMP/bin"; mkdir -p "$BIN"
  cat > "$BIN/codex" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$CODEX_ARGV_OUT"
echo "Critical: stub finding at f.txt:1"
STUB
  chmod +x "$BIN/codex"
  FAKE_HOME="$TMP/effort_home"
  mkdir -p "$FAKE_HOME/.local/bin"
  ln -sf "$BIN/codex" "$FAKE_HOME/.local/bin/codex"

  effort_run() {  # effort_run <state_dir> <argv_out> [extra run_reviewers args]
    local sd="$1" argv_out="$2"; shift 2
    local log="$TMP/effort_last.log"
    local run_base="$B"
    local -a extra=()
    while [[ $# -gt 0 ]]; do
      if [[ "$1" == "--base" && $# -ge 2 ]]; then
        run_base="$2"; shift 2
      else
        extra+=("$1"); shift
      fi
    done
    # run_reviewers diffs the CURRENT repo — it must run from inside $REPO,
    # not from the harness's cwd, or it short-circuits before dispatching.
    (cd "$REPO" && HOME="$FAKE_HOME" NVM_DIR="$TMP/no-nvm" \
      CROSS_REVIEW_STATE_DIR="$sd" CODEX_ARGV_OUT="$argv_out" PATH="$BIN:/opt/homebrew/bin:/usr/bin:/bin" \
      timeout 120 bash "$RR" --base "$run_base" --out "$(mktemp -d)" \
        --reviewers codex --timeout-codex 30 ${extra[@]+"${extra[@]}"}) >"$log" 2>&1
    local rc=$?
    if [[ "$rc" -ne 0 ]]; then
      echo "effort_run rc=$rc for $argv_out: $(tr '\n' ' ' < "$log")" >&2
    fi
  }

  # Pass 1: no record for this branch, so nothing is pinned and codex inherits
  # ~/.codex/config.toml — the pre-existing behaviour, unchanged.
  effort_run "$TMP/eff_state1" "$TMP/argv1"
  if [[ -f "$TMP/argv1" ]] && ! grep -q model_reasoning_effort "$TMP/argv1"; then
    ok "pass 1 leaves reasoning effort to the config"
  else
    bad "pass 1 must not pin effort"; echo "      argv: $(tr '\n' ' ' < "$TMP/argv1" 2>/dev/null)"
  fi
  H1="$(cd "$REPO" && git rev-parse HEAD)"

  # Pass 2: the round above recorded this branch, so this is a repeat pass, and
  # the previous pass found a High issue: the ladder escalates to high
  # (2026-11-22: effort follows the previous pass's findings, not the pass number).
  (cd "$REPO" && echo four >> f.txt && git commit -qam fix3) >/dev/null 2>&1
  effort_run "$TMP/eff_state1" "$TMP/argv2" --base "$H1" --prev-severity High
  if grep -q 'model_reasoning_effort="high"' "$TMP/argv2" 2>/dev/null; then
    ok "pass 2 after a High finding escalates codex to high"
  else
    bad "pass 2 effort"; echo "      argv: $(tr '\n' ' ' < "$TMP/argv2" 2>/dev/null)"
  fi

  # Pass 3 after a clean pass: no escalation, codex inherits the config. A dial
  # stuck on `high` once escalated would spend on every later pass.
  (cd "$REPO" && echo five >> f.txt && git commit -qam fix4) >/dev/null 2>&1
  H2="$(cd "$REPO" && git rev-parse HEAD~1)"
  effort_run "$TMP/eff_state1" "$TMP/argv5" --base "$H2" --prev-severity none
  if [[ -f "$TMP/argv5" ]] && ! grep -q model_reasoning_effort "$TMP/argv5"; then
    ok "pass 3 after a clean pass inherits the config"
  else
    bad "pass 3 effort"; echo "      argv: $(tr '\n' ' ' < "$TMP/argv5" 2>/dev/null)"
  fi

  # Pass 4 after a Critical: escalates again — the pass number never caps it.
  (cd "$REPO" && echo six >> f.txt && git commit -qam fix5) >/dev/null 2>&1
  H3="$(cd "$REPO" && git rev-parse HEAD~1)"
  effort_run "$TMP/eff_state1" "$TMP/argv6" --base "$H3" --prev-severity Critical
  if grep -q 'model_reasoning_effort="high"' "$TMP/argv6" 2>/dev/null; then
    ok "pass 4 after a Critical escalates to high"
  else
    bad "pass 4 floor"; echo "      argv: $(tr '\n' ' ' < "$TMP/argv6" 2>/dev/null)"
  fi

  # ── end-to-end: does the ladder ENGAGE in a worktree-shaped run? ──
  #
  # The unit pins above prove the guard can key on --subject-id. This proves
  # run_reviewers.sh actually passes it, on a detached HEAD, all the way
  # through to codex's argv. Without the flag the ladder stays at default
  # effort forever no matter how many passes run; with it, pass 2 steps down.
  DREPO="$TMP/drepo"; mkdir -p "$DREPO"
  (
    cd "$DREPO" || exit 1
    git init -q . && git config user.email t@t && git config user.name t
    echo one > f.txt && git add f.txt && git commit -qm base
    git rev-parse HEAD > "$TMP/dbase"
    echo two >> f.txt && git commit -qam fix1
    git checkout -q --detach HEAD          # exactly how a cross-review worktree sits
  ) >/dev/null 2>&1
  DB="$(cat "$TMP/dbase")"

  det_run() {  # det_run <state_dir> <argv_out> [extra args...]
    local sd="$1" argv_out="$2"; shift 2
    (cd "$DREPO" && HOME="$FAKE_HOME" NVM_DIR="$TMP/no-nvm" \
      CROSS_REVIEW_STATE_DIR="$sd" CODEX_ARGV_OUT="$argv_out" PATH="$BIN:/opt/homebrew/bin:/usr/bin:/bin" \
      timeout 120 bash "$RR" --base "$DB" --out "$(mktemp -d)" \
        --reviewers codex --timeout-codex 30 "$@") >/dev/null 2>&1
  }

  # Two passes WITHOUT --subject-id: no identity, so no state, so pass 2 still
  # reads as pass 1 and the ladder never engages. The regression this
  # whole change exists to end.
  det_run "$TMP/det_s1" "$TMP/dargv1"
  (cd "$DREPO" && echo three >> f.txt && git commit -qam fix2) >/dev/null 2>&1
  # --prev-severity High: a real pass 2 would escalate, so no pin proves the
  # guard still read this as pass 1.
  det_run "$TMP/det_s1" "$TMP/dargv2" --prev-severity High
  if [[ -f "$TMP/dargv2" ]] && ! grep -q model_reasoning_effort "$TMP/dargv2"; then
    ok "detached without --subject-id: ladder never engages (the bug, pinned)"
  else
    bad "expected no effort pin"; echo "      argv: $(tr '\n' ' ' < "$TMP/dargv2" 2>/dev/null)"
  fi

  # The same two passes WITH it. Note pass 2 must use pass 1's HEAD as its
  # base: with an identity the guard is now live, and reusing pass 1's base
  # would be refused as a full re-review (exit 3, nothing dispatched). That
  # refusal is the guard working — it is also why the first draft of this test
  # failed, which is a better demonstration than the assertion below.
  det_run "$TMP/det_s2" "$TMP/dargv3" --subject-id pr-777
  DH1="$(cd "$DREPO" && git rev-parse HEAD)"
  (cd "$DREPO" && echo four >> f.txt && git commit -qam fix3) >/dev/null 2>&1
  det_run "$TMP/det_s2" "$TMP/dargv4" --subject-id pr-777 --base "$DH1" --prev-severity High
  if grep -q 'model_reasoning_effort="high"' "$TMP/dargv4" 2>/dev/null; then
    ok "detached with --subject-id: pass 2 after a High escalates to high"
  else
    bad "detached ladder engagement"; echo "      argv: $(tr '\n' ' ' < "$TMP/dargv4" 2>/dev/null)"
  fi

  # The env var is the same channel — the worktree flow may export rather than
  # pass a flag, and a channel that silently does nothing is worse than none.
  DH2="$(cd "$DREPO" && git rev-parse HEAD)"
  (cd "$DREPO" && echo five >> f.txt && git commit -qam fix4) >/dev/null 2>&1
  CROSS_REVIEW_SUBJECT_ID=pr-777 det_run "$TMP/det_s2" "$TMP/dargv5" --base "$DH2" --prev-severity High
  if grep -q model_reasoning_effort "$TMP/dargv5" 2>/dev/null; then
    ok "CROSS_REVIEW_SUBJECT_ID works as the flag does"
  else
    bad "env channel"; echo "      argv: $(tr '\n' ' ' < "$TMP/dargv5" 2>/dev/null)"
  fi

  # ── each pass in its OWN linked worktree, as worktree.sh runs them (#259) ──
  # The project half of the key came from the checkout's directory, which is a
  # new cr-<id>-<ts> worktree every pass, so pass 2 always read as pass 1.
  WT1="$TMP/cr-pr-888-1"; WT2="$TMP/cr-pr-888-2"
  (cd "$DREPO" && git worktree add -q --detach "$WT1" HEAD) >/dev/null 2>&1
  WH1="$(cd "$WT1" && git rev-parse HEAD)"
  (cd "$DREPO" && echo wt >> f.txt && git commit -qam wt2 && git worktree add -q --detach "$WT2" HEAD) >/dev/null 2>&1
  wt_run() {  # wt_run <worktree> <argv_out> [extra args...]
    local wt="$1" argv_out="$2"; shift 2
    (cd "$wt" && HOME="$FAKE_HOME" NVM_DIR="$TMP/no-nvm" \
      CROSS_REVIEW_STATE_DIR="$TMP/wt_state" CODEX_ARGV_OUT="$argv_out" PATH="$BIN:/opt/homebrew/bin:/usr/bin:/bin" \
      timeout 120 bash "$RR" --out "$(mktemp -d "$TMP/wt_out.XXXXXX")" --reviewers codex --timeout-codex 30 --subject-id pr-888 "$@") >/dev/null 2>&1
  }
  wt_run "$WT1" "$TMP/wargv1" --base "$DB"
  wt_run "$WT2" "$TMP/wargv2" --base "$WH1" --prev-severity High
  if grep -q 'model_reasoning_effort="high"' "$TMP/wargv2" 2>/dev/null; then
    ok "pass 2 in a NEW worktree of the same repo reads as pass 2 (ladder escalates)"
  else
    bad "pass 2 in a new worktree read as pass 1"; echo "      argv: $(tr '\n' ' ' < "$TMP/wargv2" 2>/dev/null)"
  fi
  got="$(cd "$WT2" && bash "$GUARD" --state-dir "$TMP/wt_state/last_base" --branch pr-888 --pass-context 2>/dev/null)"
  assert_pc="${got:-empty}"
  [[ "$assert_pc" == 3 ]] && ok "--pass-context from either worktree counts both passes (next = 3)" || bad "--pass-context from WT2: $assert_pc (want 3)"
  pj1="$(cd "$WT1" && bash "$GUARD" --state-dir "$TMP/wt_pj" --branch b --base-sha a --head-sha h1 --record >/dev/null 2>&1; ls "$TMP/wt_pj")"
  pj0="$(cd "$DREPO" && bash "$GUARD" --state-dir "$TMP/wt_pj0" --branch b --base-sha a --head-sha h1 --record >/dev/null 2>&1; ls "$TMP/wt_pj0")"
  [[ -n "$pj1" && "$pj1" == "$pj0" ]] && ok "a linked worktree and its main checkout share one key" || bad "worktree key '$pj1' != checkout key '$pj0'"

  # keyfile <dir> [env...]: the record file the guard writes from <dir>, no --project.
  keyfile() {
    local d="$1" sd; shift; sd="$(mktemp -d "$TMP/kf.XXXXXX")"
    (cd "$d" && env "$@" bash "$GUARD" --state-dir "$sd" --branch b --base-sha a --head-sha h1 --record) >/dev/null 2>&1
    ls "$sd"
  }
  mkrepo() { mkdir -p "$1" && (cd "$1" && git init -q . && git config user.email t@t && git config user.name t && echo x > f && git add f && git commit -qm i) >/dev/null 2>&1; }
  # Two unrelated repos that share a directory name must not share a key (#260 pass 1).
  mkrepo "$TMP/orga/api"; mkrepo "$TMP/orgb/api"
  ka="$(keyfile "$TMP/orga/api")"; kb="$(keyfile "$TMP/orgb/api")"
  [[ -n "$ka" && "$ka" != "$kb" ]] && ok "same-named repos (no remote) get different keys" || bad "same-named repos collide: $ka"
  (cd "$TMP/orga/api" && git remote add origin https://github.com/org-a/api.git; cd "$TMP/orgb/api" && git remote add origin git@github.com:org-b/api.git) >/dev/null 2>&1
  ka="$(keyfile "$TMP/orga/api")"; kb="$(keyfile "$TMP/orgb/api")"
  [[ -n "$ka" && "$ka" != "$kb" ]] && ok "same-named repos with different origins get different keys" || bad "same-named remotes collide: $ka"
  # A clone of org-a/api under another name shares org-a/api's key (identity, not directory).
  (git clone -q "$TMP/orga/api" "$TMP/elsewhere" && cd "$TMP/elsewhere" && git remote set-url origin https://github.com/org-a/api.git) >/dev/null 2>&1
  [[ "$(keyfile "$TMP/elsewhere")" == "$ka" ]] && ok "two clones of one origin share a key" || bad "clones of one origin differ"
  # A bare repo's linked worktrees share one key (gemini-pro, #260 pass 1).
  # No origin on these fixtures, so they exercise the path branch, not remote: (gemini-pro, #260 pass 2).
  (git clone -q --bare "$TMP/orga/api" "$TMP/bare.git" && git -C "$TMP/bare.git" remote remove origin && git -C "$TMP/bare.git" worktree add -q --detach "$TMP/cr-bare-1" && git -C "$TMP/bare.git" worktree add -q --detach "$TMP/cr-bare-2") >/dev/null 2>&1
  kb1="$(keyfile "$TMP/cr-bare-1")"; kb2="$(keyfile "$TMP/cr-bare-2")"
  [[ -n "$kb1" && "$kb1" == "$kb2" && "$kb1" != *cr-bare* ]] && ok "a bare repo's worktrees share one key" || bad "bare worktrees: '$kb1' vs '$kb2'"
  (git clone -q --bare "$TMP/orga/api" "$TMP/bare2.git" && git -C "$TMP/bare2.git" remote remove origin && git -C "$TMP/bare2.git" worktree add -q --detach "$TMP/cr-bare-1b") >/dev/null 2>&1
  kb3="$(keyfile "$TMP/cr-bare-1b")"
  [[ -n "$kb3" && "$kb3" != "$kb1" ]] && ok "two no-remote bare repos get different keys" || bad "no-remote bare repos collide: $kb3"
  # --separate-git-dir: the checkout and its linked worktrees share one key.
  (mkdir -p "$TMP/meta" && git clone -q --separate-git-dir "$TMP/meta/.git" "$TMP/orga/api" "$TMP/sep" && git -C "$TMP/sep" remote remove origin && git -C "$TMP/sep" worktree add -q --detach "$TMP/cr-sep-1") >/dev/null 2>&1
  ks0="$(keyfile "$TMP/sep")"; ks1="$(keyfile "$TMP/cr-sep-1")"
  [[ -n "$ks0" && "$ks0" == "$ks1" && "$ks0" != "$(keyfile "$TMP/orga/api")" ]] && ok "a --separate-git-dir checkout and its worktree share one key" || bad "separate git dir: '$ks0' vs '$ks1'"
  # A relative local origin names a different repo per checkout, so it is not an identity (codex, #260 pass 2).
  mkrepo "$TMP/x1/repo"; mkrepo "$TMP/x2/repo"
  (cd "$TMP/x1/repo" && git remote add origin ../upstream.git; cd "$TMP/x2/repo" && git remote add origin ../upstream.git) >/dev/null 2>&1
  kx1="$(keyfile "$TMP/x1/repo")"; kx2="$(keyfile "$TMP/x2/repo")"
  [[ -n "$kx1" && "$kx1" != "$kx2" ]] && ok "repos with the same relative local origin get different keys" || bad "relative local origins collide: $kx1"
  # CDPATH pointing at another checkout does not change the key (codex, #260 pass 1).
  [[ "$(keyfile "$TMP/orga/api" CDPATH="$TMP/orgb/api")" == "$(keyfile "$TMP/orga/api")" ]] && ok "CDPATH does not redirect the key" || bad "CDPATH changed the key"
  # The guard run by a RELATIVE path while CDPATH holds a decoy scripts/ dir still
  # finds its own library (codex + gemini-pro, #260 pass 2).
  mkrepo "$TMP/orgc/tool"; mkdir -p "$TMP/orgc/tool/scripts" "$TMP/decoy/scripts"
  cp "$GUARD" "$(dirname "$GUARD")/lib_project_namespace.sh" "$TMP/orgc/tool/scripts/"
  krel() { local sd; sd="$(mktemp -d "$TMP/kr.XXXXXX")"; (cd "$TMP/orgc/tool" && env "$@" bash scripts/check_repeat_pass.sh --state-dir "$sd" --branch b --base-sha a --head-sha h1 --record) >/dev/null 2>&1; ls "$sd"; }
  kr0="$(krel)"; kr1="$(krel CDPATH="$TMP/decoy")"
  [[ -n "$kr0" && "$kr0" == "$kr1" ]] && ok "a relative-path guard ignores a CDPATH decoy" || bad "relative guard under CDPATH: '$kr0' vs '$kr1'"
  # ...and its default state dir (skill_dir) is not redirected either (gemini-pro, #260 pass 3).
  (cd "$TMP/orgc/tool" && env -u CROSS_REVIEW_STATE_DIR CDPATH="$TMP/decoy" bash scripts/check_repeat_pass.sh --branch b --base-sha a --head-sha h1 --record) >/dev/null 2>&1
  [[ -n "$(ls "$TMP/orgc/tool/state/last_base" 2>/dev/null)" && ! -e "$TMP/decoy/state" ]] && ok "the default state dir ignores a CDPATH decoy" || bad "default state dir followed CDPATH"
  # run_reviewers.sh finds the guard and its siblings without consulting CDPATH (glm-coding, #260 pass 3).
  # Every script, every form (incl. "$(dirname "$0")/.."), not just one site (#262).
  _cdp="$(grep -nE 'cd (-- )?"\$\(dirname (-- )?"\$0"\)' "$SKILL_DIR"/scripts/*.sh | grep -v "CDPATH=''")"
  [[ -z "$_cdp" ]] && ok "no script resolves its dir through CDPATH" || { bad "CDPATH-sensitive dir resolution:"; echo "$_cdp" | sed 's/^/      /'; }
  # Git reads host:path as ssh only when no "/" precedes the ":"; FILE:// is a local URL in any case (codex + gemini-pro, #260 pass 3).
  for o in 'sub/a:b.git' 'FILE:///srv/x.git' 'file:/srv/x.git' 'file:../up.git'; do
    rm -rf "$TMP/y1" "$TMP/y2"; mkrepo "$TMP/y1/repo"; mkrepo "$TMP/y2/repo"
    git -C "$TMP/y1/repo" remote add origin "$o"; git -C "$TMP/y2/repo" remote add origin "$o"
    ky1="$(keyfile "$TMP/y1/repo")"; ky2="$(keyfile "$TMP/y2/repo")"
    [[ -n "$ky1" && "$ky1" != "$ky2" ]] && ok "local origin '$o' keys on the path" || bad "local origin '$o' collides: $ky1"
  done
  # A trailing newline is part of the path (codex, #260 pass 3).
  mkrepo "$TMP/nl/repo"; mkrepo "$TMP/nl/repo"$'\n'
  kn1="$(keyfile "$TMP/nl/repo")"; kn2="$(keyfile "$TMP/nl/repo"$'\n')"
  [[ -n "$kn1" && -n "$kn2" && "$kn1" != "$kn2" ]] && ok "a path with a trailing newline gets its own key" || bad "trailing-newline paths collide: '$kn1' vs '$kn2'"
  # Git before 2.36 has no 'worktree list -z'; with no worktree list at all the
  # common git dir keys it. Linked worktrees still share one key (codex + glm-coding, #260 pass 3).
  mkrepo "$TMP/og/repo"; git -C "$TMP/og/repo" worktree add -q --detach "$TMP/cr-og-1" >/dev/null 2>&1; git -C "$TMP/og/repo" worktree add -q --detach "$TMP/cr-og-2" >/dev/null 2>&1
  REALGIT="$(command -v git)"; mkdir -p "$TMP/shim-noz" "$TMP/shim-nowt"
  printf '#!/bin/bash\nfor a in "$@"; do [[ "$a" == -z ]] && { echo "unknown switch z" >&2; exit 129; }; done\nexec "%s" "$@"\n' "$REALGIT" > "$TMP/shim-noz/git"
  printf '#!/bin/bash\n[[ "$1" == worktree ]] && exit 1\nexec "%s" "$@"\n' "$REALGIT" > "$TMP/shim-nowt/git"
  chmod +x "$TMP/shim-noz/git" "$TMP/shim-nowt/git"
  kreal="$(keyfile "$TMP/cr-og-1")"
  k1="$(keyfile "$TMP/cr-og-1" PATH="$TMP/shim-noz:$PATH")"; k2="$(keyfile "$TMP/cr-og-2" PATH="$TMP/shim-noz:$PATH")"
  [[ -n "$k1" && "$k1" == "$k2" && "$k1" == "$kreal" ]] && ok "git without 'worktree list -z' gives the same key as -z" || bad "noz: '$k1' vs '$k2' (want '$kreal')"
  k1="$(keyfile "$TMP/cr-og-1" PATH="$TMP/shim-nowt:$PATH")"; k2="$(keyfile "$TMP/cr-og-2" PATH="$TMP/shim-nowt:$PATH")"
  [[ "$k1" == gitdir_* && "$k1" == "$k2" ]] && ok "with no worktree list at all, linked worktrees share a gitdir key" || bad "nowt: '$k1' vs '$k2'"
  # The record stays valid JSON when the path key has a newline or a quote (#262).
  mkrepo "$TMP/q\"d/repo"
  for d in "$TMP/nl/repo"$'\n' "$TMP/q\"d/repo"; do
    sdj="$(mktemp -d "$TMP/kj.XXXXXX")"
    (cd "$d" && bash "$GUARD" --state-dir "$sdj" --branch b --base-sha a --head-sha h1 --record) >/dev/null 2>&1
    jq -e . "$sdj"/*.json >/dev/null 2>&1 && ok "the record is valid JSON for an awkward path" || bad "invalid record JSON for $(printf %q "$d")"
  done
  # A relative GIT_DIR valid from the caller's directory keeps the repo's key (codex, #262).
  mkrepo "$TMP/gd/repo"; mkdir -p "$TMP/gd/repo/src"; git -C "$TMP/gd/repo" remote add origin https://github.com/org-gd/repo.git
  kgd0="$(keyfile "$TMP/gd/repo")"; kgd1="$(keyfile "$TMP/gd/repo/src" GIT_DIR=../.git)"
  [[ -n "$kgd0" && "$kgd0" == "$kgd1" ]] && ok "a relative GIT_DIR keeps the repo's key" || bad "relative GIT_DIR: '$kgd0' vs '$kgd1'"

  # An explicit flag outranks the derivation, in both directions.
  effort_run "$TMP/eff_state2" "$TMP/argv3" --codex-effort low
  if grep -q 'model_reasoning_effort="low"' "$TMP/argv3" 2>/dev/null; then
    ok "--codex-effort pins the level on a first pass"
  else
    bad "--codex-effort pin"; echo "      argv: $(tr '\n' ' ' < "$TMP/argv3" 2>/dev/null)"
  fi

  # A typo must not be handed to `-c`. Whether codex ignores an unknown level
  # or rejects it is unverified and beside the point — neither outcome is one
  # to discover in the middle of a round.
  effort_run "$TMP/eff_state3" "$TMP/argv4" --codex-effort xxhigh
  if [[ -f "$TMP/argv4" ]] && ! grep -q model_reasoning_effort "$TMP/argv4"; then
    ok "an unknown effort is dropped, not passed to codex"
  else
    bad "unknown effort must be dropped"; echo "      argv: $(tr '\n' ' ' < "$TMP/argv4" 2>/dev/null)"
  fi
  # The remaining integrations need the round to actually reach dispatch, so a
  # reviewer must LOOK installed. A stub `codex` keeps this offline and fast:
  # the real CLI is resolved through lib_path.sh (~/.local/bin + the nvm bin
  # dir), so $HOME and $NVM_DIR are redirected too, or the machine's own codex
  # would be found and a live review billed from a unit test.
  BIN_SBX="$TMP/bin_sandbox"; mkdir -p "$BIN_SBX" "$TMP/fakehome"
  cat > "$BIN_SBX/codex" <<'STUB'
#!/bin/sh
case " $* " in *--version*) echo "codex 0.0.0-stub"; exit 0 ;; esac
echo "no findings"
exit "${STUB_RC:-0}"
STUB
  chmod +x "$BIN_SBX/codex"
  # sandbox_rr <state_dir> <out_dir> <stub_rc> [extra run_reviewers args...]
  sandbox_rr() {
    local sd="$1" od="$2" src="$3"; shift 3
    (cd "$REPO" && timeout 90 env "PATH=$BIN_SBX:/opt/homebrew/bin:/usr/bin:/bin" "HOME=$TMP/fakehome" \
       "NVM_DIR=$TMP/no-nvm" "STUB_RC=$src" "CROSS_REVIEW_STATE_DIR=$sd" \
       bash "$RR" --base "$B" --out "$od" --reviewers codex "$@") >/dev/null 2>&1
  }

  # --allow-full-rereview is documented in SKILL.md as THE escape hatch, but
  # run_reviewers.sh never parsed it: the documented flag fell through to the
  # arg parser's `unknown arg` branch and killed the round (exit 2) instead of
  # allowing it. Same blocked state as above; only the flag differs.
  sandbox_rr "$TMP/integ_state" "$TMP/ovr_out" 0 --allow-full-rereview; rc=$?
  if [[ "$rc" -ne 2 && "$rc" -ne 3 ]]; then
    ok "run_reviewers.sh --allow-full-rereview is parsed and overrides the block"
  else bad "--allow-full-rereview (rc=$rc, want neither 2 nor 3)"; fi

  # A round where every lane failed reviewed NOTHING, so it must not be
  # recorded. Recording at dispatch time made the retry after a dead round
  # (quota exhaustion, timeout) look like a repeat pass, and the refusal then
  # pointed the caller at a base whose diff nobody had reviewed — turning a
  # cost guard into silent coverage loss.
  sandbox_rr "$TMP/fail_state" "$TMP/fail_out" 1
  if [[ -z "$(find "$TMP/fail_state" -type f 2>/dev/null)" ]]; then
    ok "a round with no successful reviewer records no state"
  else bad "a failed round poisoned the guard state"; fi
  (cd "$REPO" && echo four >> f.txt && git commit -qam fix3) >/dev/null 2>&1
  sandbox_rr "$TMP/fail_state" "$TMP/fail_out2" 1; rc=$?
  if [[ "$rc" -ne 3 ]]; then ok "retry after a failed round is not blocked"
  else bad "retry after a failed round was blocked (rc=3)"; fi

  # ...but a round that DID review must still be recorded, or the guard has
  # nothing to compare the next pass against and never fires again.
  sandbox_rr "$TMP/ok_state" "$TMP/ok_out" 0
  if [[ -n "$(find "$TMP/ok_state" -type f 2>/dev/null)" ]]; then
    ok "a round with a successful reviewer is recorded"
  else bad "a successful round was not recorded"; fi

  # Detached HEAD: `git branch --show-current` prints NOTHING and exits 0, so
  # the old `|| echo detached` fallback never fired and the guard exited 2 — a
  # usage error on every detached checkout, recording nothing and blocking
  # nothing. A literal "detached" key would be worse (every detached review of
  # a repo shares one key AND one base), so it must fail OPEN instead.
  echo "── detached HEAD has no branch identity: fail open, never exit 2 ──"
  (cd "$REPO" && git checkout -q --detach) >/dev/null 2>&1
  run_det() {
    local want="$1" label="$2"; shift 2
    local o r
    o="$(cd "$REPO" && bash "$GUARD" --state-dir "$TMP/det_state" "$@" 2>&1)"; r=$?
    if [[ "$r" == "$want" ]]; then ok "$label"
    else bad "$label (rc=$r want=$want)"; echo "      out: ${o//$'\n'/ | }"; fi
  }
  run_det 0 "detached check -> guard skipped, round allowed" --base-sha "$B" --head-sha "$H1"
  run_det 0 "detached --record -> no-op, not a usage error"   --record --base-sha "$B" --head-sha "$H1"
  run_det 2 "a missing --base-sha is still a usage error"     --project demo --branch feat/x

  # --pass-context is the SECOND way a detached HEAD disabled #168's effort
  # ladder: it has its own usage path (project+branch, no shas), so it exited 2
  # before reading any record, run_reviewers swallowed that as `|| echo 1`, and
  # every pass got default effort from round 1 onward -- independent of whether
  # the state record itself was repaired. Its contract is "always prints a
  # number"; a caller's `case ''` sanitizer inventing the same 1 is not the
  # script honouring a contract.
  pc="$(cd "$REPO" && bash "$GUARD" --state-dir "$TMP/det_state" --pass-context 2>/dev/null)"; rc=$?
  if [[ "$rc" -eq 0 && "$pc" == 1 ]]; then
    ok "detached --pass-context prints 1, does not fall silent or exit 2"
  else bad "detached --pass-context (rc=$rc out='$pc' want rc=0 out=1)"; fi
  (cd "$REPO" && git checkout -q feat/guard) >/dev/null 2>&1
else
  echo "  skip run_reviewers.sh integration (script or git unavailable)"
fi

echo "── a late writer from an earlier round does not replace the newer record ──"
# Ordered by dispatch time, not commit ancestry (works across rebase/rollback).
LW_STATE="$TMP/late_state"
lw() { bash "$GUARD" --state-dir "$LW_STATE" --project late --branch feat/l --base-sha b0 "$@"; }
lw --record --head-sha h1 --run-dir /runs/p1 --dispatched-at 1000 >/dev/null 2>&1
lw --record --head-sha h2 --run-dir /runs/p2 --dispatched-at 2000 >/dev/null 2>&1
lw --record --head-sha h1 --run-dir /runs/p1 --dispatched-at 1000 >/dev/null 2>&1   # pass 1's trailing seat
got="$(lw --prev-run-dir 2>/dev/null)"
if [[ "$got" == "/runs/p2" ]]; then ok "earlier dispatch's late record keeps the newer run_dir"
else bad "earlier dispatch's late record replaced run_dir (got: '$got')"; fi
got="$(lw --pass-context --head-sha h3 2>/dev/null)"
if [[ "$got" == "3" ]]; then ok "earlier dispatch's late record does not bump the pass count (next is 3, not 4)"
else bad "pass count after late earlier record (got: '$got')"; fi
# A rollback to an earlier head, dispatched later, is a real new round.
lw --record --head-sha h1 --run-dir /runs/p3 --dispatched-at 3000 >/dev/null 2>&1
got="$(lw --prev-run-dir 2>/dev/null)"
if [[ "$got" == "/runs/p3" ]]; then ok "a later-dispatched round on an earlier head is recorded (rollback)"
else bad "rollback round not recorded (got: '$got')"; fi
# A caller that does not pass --dispatched-at is never blocked.
lw --record --head-sha h4 --run-dir /runs/p4 >/dev/null 2>&1
got="$(lw --prev-run-dir 2>/dev/null)"
if [[ "$got" == "/runs/p4" ]]; then ok "a record without --dispatched-at is not blocked"
else bad "record without --dispatched-at blocked (got: '$got')"; fi

echo "── the record write waits for the record lock ──"
# A writer that reaches --record while another holds the lock must re-read the
# record AFTER the lock frees, so a newer record written meanwhile wins.
LK_STATE="$TMP/lock_state"
lk() { bash "$GUARD" --state-dir "$LK_STATE" --project lock --branch feat/k --base-sha b0 "$@"; }
lk --record --head-sha h1 --run-dir /runs/k1 --dispatched-at 1000 >/dev/null 2>&1
LK_REC="$(ls "$LK_STATE"/*.json | head -1)"
mkdir "$LK_REC.lock.d" && echo 999999 >"$LK_REC.lock.d/owner"
( lk --record --head-sha h1 --run-dir /runs/k1 --dispatched-at 1000 >/dev/null 2>&1 ) &
lk_pid=$!
sleep 1
kill -0 "$lk_pid" 2>/dev/null && ok "the second writer is still waiting on the held lock" || bad "the second writer did not wait for the lock"
lk_rec_tmp="$LK_REC.t"; sed 's/"run_dir":"[^"]*"/"run_dir":"\/runs\/k2"/; s/"dispatched_at":[0-9]*/"dispatched_at":2000/; s/"head_sha":"[^"]*"/"head_sha":"h2"/' "$LK_REC" >"$lk_rec_tmp" && mv "$lk_rec_tmp" "$LK_REC"
rm -f "$LK_REC.lock.d/owner"; rmdir "$LK_REC.lock.d"
wait "$lk_pid"
got="$(lk --prev-run-dir 2>/dev/null)"
if [[ "$got" == "/runs/k2" ]]; then ok "a writer blocked on the lock re-reads and keeps the newer record"
else bad "blocked writer overwrote the newer record (got: '$got')"; fi
[[ ! -d "$LK_REC.lock.d" ]] && ok "the record lock is released" || bad "record lock left behind"

echo
echo "══ $PASS passed, $FAIL failed ══"
[[ "$FAIL" -eq 0 ]]
