#!/usr/bin/env bash
# select_roster.sh — pick this round's reviewer roster.
#
# Contract (2026-07-01, per Gabriel; baselines re-flagged 2026-09-07):
#   - codex plus ONE flagged partner are FIXED BASELINES — always on when
#     available. The partner is glm-coding by default (GLM Coding Plan) and
#     kimi when CROSS_REVIEW_KIMI_BASELINE=1. See lib_flags.sh.
#   - Every round has AT LEAST 3 reviewers.
#   - The rest rotate: a weighted random draw over the available pool
#     (agy Gemini laps + the OpenRouter fleet), so we're not paying for every
#     provider on every run but every provider keeps earning leaderboard data.
#
# Weighting (exploit + explore + speed, bandit-style):
#   weight = max(score, 15) * (1 + 0.5/sqrt(attempts+1)) / (1 + p50/240) / (1 + avg_cost/0.50) * draw_boost
#     - score comes from leaderboard.sh (rookies get an optimistic 50, so new
#       models are drawn early and earn real data)
#     - the sqrt term is an exploration bonus that decays as a reviewer
#       accumulates runs
#     - the floor (15) keeps a slumping reviewer from starving forever
#     - the p50 divisor makes latency shape WHO IS DRAWN, never how findings
#       are scored — quality weighting at synthesis is latency-free (Gabriel's
#       speed-without-quality-loss constraint, 2026-07-01)
#   If a reviewer's LATEST attempt in the window was a quota failure, its
#   weight is multiplied by 0.1 — quota outages last ~2 days, so keep it
#   mostly benched but give it an occasional probe so recovery is noticed.
#
# Usage:
#   select_roster.sh [--extras <n>] [--seed <n>] [--json] [--fast]
#     --extras <n>  rotation picks beyond the baselines (default 2; auto-raised
#                   to keep the roster at ≥3 if a baseline is missing)
#     --seed <n>    deterministic draw (tests); default seeds from $RANDOM
#     --json        emit the full decision record as JSON on stdout instead of
#                   the comma list (comma list then goes to stderr). Adds a
#                   `candidates` array (one object per pool member considered:
#                   reviewer, score, attempts, latest_status, p50_duration_s,
#                   cost_usd, draw_boost, weight, selected) and a
#                   `policy_version` string (bump only if the weight formula
#                   below changes) — a durable record of what this round's
#                   draw actually saw, previously only printed to stderr and
#                   discarded. NOTE: a candidate's logged `weight` is its raw
#                   draw weight, NOT its true unconditional selection
#                   probability — this is sampling WITHOUT replacement, so
#                   each pick renormalizes over the shrinking remaining total.
#                   weight + seed + policy_version are enough to reconstruct
#                   the draw later (replay the same weighted-sampling logic
#                   over the logged weights), but don't treat weight/total as
#                   a marginal probability, and don't rely on bit-exact
#                   cross-host seed replay — awk's rand()/srand() are libc/
#                   implementation-defined beyond POSIX minimums (BSD awk on
#                   macOS vs gawk/mawk elsewhere are not guaranteed to agree).
#     --fast        drop pool candidates whose recent p50 exceeds 180s
#                   (rookies pass — unknown speed is worth one probe). For
#                   quick loops and incremental re-review passes.
#
# stdout: comma-separated roster, e.g. "codex,kimi,gemini-pro,minimax"
# stderr: the decision detail (weights, exclusions) for the log.

set -uo pipefail

extras=2
seed=""
emit_json=0
fast_max=0

need_val() {
  if [[ "$2" -lt 2 ]]; then
    echo "missing value for $1" >&2
    exit 2
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --extras) need_val "$1" "$#"; extras="$2"; shift 2 ;;
    --seed)   need_val "$1" "$#"; seed="$2";   shift 2 ;;
    --json)   emit_json=1; shift ;;
    --fast)   fast_max=180; shift ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

command -v jq >/dev/null 2>&1 || { echo "select_roster: jq required" >&2; exit 1; }
[[ -z "$seed" ]] && seed=$(( (RANDOM << 15) | RANDOM ))

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"

# Shared with detect_reviewers.sh and run_reviewers.sh. This file used to carry
# only the ~/.local/bin half, so `command -v codex` below missed an nvm-installed
# npm global and dropped the baseline from every draw while detect_reviewers.sh
# reported it available. See lib_path.sh.
# shellcheck source=lib_path.sh
. "$script_dir/lib_path.sh"
# shellcheck source=lib_agy_routes.sh
. "$script_dir/lib_agy_routes.sh"
# Baseline/OpenRouter feature flags — shared with detect_reviewers.sh and
# run_reviewers.sh so the three cannot disagree about who exists.
# shellcheck source=lib_flags.sh
. "$script_dir/lib_flags.sh"

has_openrouter() {
  # The flag comes FIRST and covers the whole lane: with
  # CROSS_REVIEW_OPENROUTER off (the default since 2026-09-07) there is no
  # OpenRouter pool even on a machine with a valid key. Gating here rather
  # than at the POOL+= line means every caller of has_openrouter -- present
  # and future -- inherits the switch.
  cr_openrouter_on || return 1
  command -v curl >/dev/null 2>&1 || return 1
  [[ -n "${OPENROUTER_API_KEY:-}" || -s "$HOME/.config/openrouter/key" ]]
}

has_zai() {
  # glm-coding's availability probe: a key, not a binary. Deliberately NOT
  # routed through has_openrouter -- the Coding Plan endpoint is a different
  # provider on a different bill, and the OpenRouter kill switch must not take
  # the baseline down with it.
  command -v curl >/dev/null 2>&1 || return 1
  [[ -n "${ZAI_API_KEY:-}" || -n "${Z_AI_API_KEY:-}" || -s "$HOME/.config/zai/key" ]]
}

has_moonshot() {
  command -v curl >/dev/null 2>&1 || return 1
  [[ -n "${MOONSHOT_API_KEY:-}" || -s "$HOME/.config/moonshot/key" ]]
}

# --- availability ------------------------------------------------------------
BASELINES=()
missing_baselines=()
# WHICH seats are baselines comes from lib_flags.sh, so this script and
# detect_reviewers.sh cannot answer differently. Availability is still checked
# per seat and in the seat's own currency: a binary on PATH for the CLI lanes,
# a key for the curl lane.
for _b in $(cr_baseline_names); do
  case "$_b" in
    codex)
      if command -v codex >/dev/null 2>&1; then BASELINES+=(codex); else missing_baselines+=(codex); fi ;;
    glm-coding)
      if has_zai; then BASELINES+=(glm-coding); else missing_baselines+=(glm-coding); fi ;;
    kimi)
      # Binary AND the pinned subscription alias (cr_kimi_alias_ready) -- the
      # same answer detect_reviewers.sh gives.
      if command -v kimi >/dev/null 2>&1 && cr_kimi_alias_ready; then BASELINES+=(kimi); else missing_baselines+=(kimi); fi ;;
  esac
done

# Fail closed, exactly as detect_reviewers.sh does. A missing baseline used to
# be a stderr WARN plus a silently raised rotation count, which produces a
# normal-looking four-seat roster with no codex in it -- a missing verifier and
# a passing verification are indistinguishable from the outside, which is the
# whole reason detect_reviewers.sh exits 1 here. This script is a second entry
# point into the same decision and must answer the same way.
#
# Same escape hatch, same name: set it at the call site for a deliberate
# degraded run, never as a wrapper default.
if [[ ${#missing_baselines[@]} -gt 0 ]]; then
  if [[ "${CROSS_REVIEW_ALLOW_MISSING_BASELINE:-0}" == "1" ]]; then
    echo "select_roster: WARN baseline(s) not installed: ${missing_baselines[*]} (allowed via CROSS_REVIEW_ALLOW_MISSING_BASELINE)" >&2
  else
    echo "select_roster: baseline(s) unavailable: ${missing_baselines[*]}" >&2
    echo "  Do not run a round without them. For the CLI baselines this is usually" >&2
    echo "  PATH, not a missing install: codex and kimi are npm globals under the" >&2
    echo "  nvm bin dir, and nvm is a shell function that never runs in a" >&2
    echo "  non-interactive shell." >&2
    case " ${missing_baselines[*]} " in
      *" glm-coding "*)
        echo "  glm-coding is a KEY, not an install: ~/.config/zai/key or \$ZAI_API_KEY." >&2
        echo "  Or go back to kimi: CROSS_REVIEW_GLM_BASELINE=0 CROSS_REVIEW_KIMI_BASELINE=1" >&2 ;;
    esac
    echo "  Check 'command -v codex'; set CROSS_REVIEW_ALLOW_MISSING_BASELINE=1" >&2
    echo "  only for a deliberate degraded spot check." >&2
    exit 3   # dedicated: run_reviewers.sh must not read this as "selector unavailable"
  fi
fi

POOL=()
# antigravity (the Flash lap) was retired 2026-11-14: one Gemini seat is enough.
# gemini-pro is the only agy seat in the draw.
if command -v agy >/dev/null 2>&1; then
  # The Pro-availability probe (`agy models`) can hang for MINUTES on a cold
  # start when the Google quota is exhausted (agy retries its network
  # handshake). An availability check must never cost that, so: 6h TTL cache,
  # 15s hard timeout on refresh, and on probe failure assume Pro exists (agy
  # is installed; the silent-Flash-fallback rename risk is rare and already
  # documented in run_reviewers.sh).
  models_cache="${CROSS_REVIEW_AGY_MODELS_CACHE:-$HOME/.cross-review/cache/agy_models.txt}"
  cache_dir="$(dirname "$models_cache")"
  mkdir -p "$cache_dir"
  if [[ ! -s "$models_cache" || -n "$(find "$models_cache" -mmin +360 2>/dev/null)" ]] \
     && [[ -z "$(find "$models_cache.probe_failed" -mmin -10 2>/dev/null)" ]]; then
    # PID-suffixed temp: concurrent selector runs (splitstream rounds) would
    # interleave writes into a shared .tmp before the atomic mv (kimi finding,
    # PR #18 pass 1).
    models_tmp="$models_cache.tmp.$$"
    TIMEOUT_BIN=""
    command -v timeout  >/dev/null 2>&1 && TIMEOUT_BIN="timeout"
    [[ -z "$TIMEOUT_BIN" ]] && command -v gtimeout >/dev/null 2>&1 && TIMEOUT_BIN="gtimeout"
    if [[ -z "$TIMEOUT_BIN" ]]; then
      # Background/cron PATHs often lack homebrew — probe standard locations.
      for _tb in /opt/homebrew/bin/gtimeout /usr/local/bin/gtimeout; do
        if [[ -x "$_tb" ]]; then TIMEOUT_BIN="$_tb"; break; fi
      done
    fi
    if [[ -n "$TIMEOUT_BIN" ]]; then
      # -k 5: agy ignores SIGTERM while stuck in its quota-retry network loop
      # (observed 2026-07-01: a plain 15s timeout never fired and the probe
      # hung for minutes) — escalate to SIGKILL 5s after TERM.
      # A failure leaves a marker so run_reviewers.sh does not repeat the
      # probe straight away (#255 pass 3).
      # Empty output is a failed probe too (#256), as in run_reviewers.sh.
      if "$TIMEOUT_BIN" -k 5 15 agy models >"$models_tmp" 2>/dev/null && [[ -s "$models_tmp" ]]; then
        mv "$models_tmp" "$models_cache"; rm -f "$models_cache.probe_failed" 2>/dev/null || true
      else
        rm -f "$models_tmp" 2>/dev/null || true; { : >"$models_cache.probe_failed"; } 2>/dev/null || true
      fi
    fi
    # No timeout binary anywhere → do NOT probe unbounded (an unhealthy agy
    # can hang for minutes and block every review at roster selection —
    # codex P2, PR #18 pass 2). Fall through to the assume-Pro path below.
  fi
  # A list past the 6h TTL that the probe could not replace is unknown, not
  # authoritative: it must not drop gemini-pro from the draw (#257).
  if [[ -s "$models_cache" && -z "$(find "$models_cache" -mmin +360 2>/dev/null)" ]]; then
    # Slug or display name — see detect_reviewers.sh (agy 1.1.10 switched).
    # Available when any model on the profile's gemini-pro routes is listed.
    agy_routes_listed "$models_cache" "${CROSS_REVIEW_PROFILES_FILE:-$script_dir/../references/reviewer_profiles.json}" && POOL+=(gemini-pro)
  else
    echo "  note: agy models probe unavailable — assuming gemini-pro exists" >&2
    POOL+=(gemini-pro)
  fi
fi
if has_openrouter; then
  POOL+=(glm deepseek mimo minimax qwen devstral laguna kat north nemotron spark seed grok longcat inkling)
fi
# Both direct-Moonshot rotation seats (kimi27 = k2.7-code, added 2026-07-03;
# kimi3 = the K3 flagship, added 2026-07-18) are now BENCHED. Neither is an
# OpenRouter fallback for the kimi baseline -- they rode the platform API on
# the same billing rail, gated by has_moonshot.
#
# kimi27 BENCHED 2026-08-22 (per Gabriel: "drop to only 3 and the kimi code
# variant"). The kimi BASELINE runs kimi-k2.7-code itself via cli_model_alias
# -- with tools, which the curl seats do not have -- so a separate diff-only
# k2.7-code seat was pure redundancy on a provider that already votes once.
#
# kimi3 BENCHED 2026-09-01 (per Gabriel: "let's turn off kimi3 for now"), on
# the cost read in docs/investigation-cr-model-cost-2026-08-29.md. Same
# redundancy argument as kimi27 -- Moonshot votes once whether one seat
# answers or three -- plus the price: the seat defaults to think_efforts "max"
# and cost ~$0.16/run against kimi27's $0.050, for 4 kept findings over 131
# runs (~$5.20 per kept finding, ~13x kimi27's ~$0.41). Its null `pricing`
# had been hiding that from the cost divisor in the draw weight below.
#
# Benched rather than deleted: both seats are referenced across the wrapper,
# profiles, and test fixtures, and sit near the fail-closed baseline path, so
# removal is a refactor with real regression risk and no coverage gain. The
# seat definitions, detection, and leaderboard history are all retained --
# only the draw is gone. To bring a seat back, append its name to POOL under a
# has_moonshot guard here -- write the line, do not paste a seat name into this
# comment: tests/run_tests.sh detects the bench by scanning every line matching
# POOL+= for the seat name, so a commented-out example reads as a live entry.

if [[ ${#BASELINES[@]} -eq 0 && ${#POOL[@]} -eq 0 ]]; then
  echo "select_roster: no reviewers available at all" >&2
  exit 1
fi

# ≥3 total: raise the draw count when a baseline is missing.
need=$(( 3 - ${#BASELINES[@]} ))
[[ "$extras" -lt "$need" ]] && extras="$need"
[[ "$extras" -gt ${#POOL[@]} ]] && extras=${#POOL[@]}

# --- weights from the leaderboard ---------------------------------------------
# lines: "<name> <score> <attempts> <latest_status> <p50> <avg_cost_usd> <draw_boost>"
lb_json="$(bash "$script_dir/leaderboard.sh" --mode json 2>/dev/null || echo '[]')"

# Per-reviewer draw_boost from reviewer_profiles.json (default 1): a manual
# multiplier on the draw weight only — synthesis weighting is untouched. Used
# to make a deliberately-seated reviewer (kimi27, 2026-07-03) come up
# frequently while it earns leaderboard data; retire boosts once real scores
# accumulate.
# CROSS_REVIEW_PROFILES_FILE overrides the profile path for fixture tests only,
# same contract as CROSS_REVIEW_RUNLOG and CROSS_REVIEW_FINDING_EVENTS. It
# exists so the draw_boost semantics (0 = never drawn, garbage = default 1)
# can be pinned against a synthetic profile instead of mutating the real one.
profile_file="${CROSS_REVIEW_PROFILES_FILE:-$script_dir/../references/reviewer_profiles.json}"
draw_boost_of() {
  [[ -f "$profile_file" ]] || { echo 1; return; }
  jq -r --arg r "$1" '.[$r].draw_boost // 1' "$profile_file" 2>/dev/null || echo 1
}

weight_lines=""
for r in "${POOL[@]}"; do
  line="$(printf '%s' "$lb_json" | jq -r --arg r "$r" --arg boost "$(draw_boost_of "$r")" '
    (map(select(.reviewer == $r)) | first) as $s
    | if $s == null then "\($r) 50 0 never_run 0 0 \($boost)"
      else "\($r) \($s.score) \($s.attempts) \($s.latest_status) \($s.p50_duration_s // 0) \($s.avg_cost_usd // 0) \($boost)"
      end
  ')"
  weight_lines="$weight_lines$line"$'\n'
done

# COST_PIVOT_USD tunes the cost divisor (weight /= 1 + avg_cost/pivot).
# Guard the knob: zero, negative, or non-numeric would make awk divide by
# zero (or invert the penalty) and could draw an empty pool — coerce any
# invalid value back to the 0.50 default (codex, PR #28 pass 2).
# Strict decimal shape FIRST: awk -v treats "0.0.1" as a STRING, and
# `p > 0` string-compares to true while the later numeric coercion yields
# zero — divide-by-zero (codex, PR #28 pass 3; falsified kimi's contrary
# assumption by smoke test). `p + 0` forces numeric for the positivity check.
cost_pivot="${COST_PIVOT_USD:-0.50}"
if ! [[ "$cost_pivot" =~ ^[0-9]+(\.[0-9]+)?$ ]] || ! awk -v p="$cost_pivot" 'BEGIN{exit !(p + 0 > 0)}'; then
  cost_pivot="0.50"
fi

# --- weighted sample without replacement (awk: proper float math, seedable) ---
draw_picks() {
  # $1 = fastmax (0 disables the speed filter)
  # $2 = optional path to write one JSON line per considered candidate
  #      (truncated fresh on every call, including a zero-candidate call, so
  #      a later --fast-fallback redraw's file always reflects the draw that
  #      actually produced $selected — never a stale earlier attempt's).
  printf '%s' "$weight_lines" | awk -v k="$extras" -v seed="$seed" -v fastmax="$1" -v costpivot="$cost_pivot" -v cand_out="${2:-}" '
  BEGIN { srand(seed) }
  NF >= 4 {
    p50 = (NF >= 5 ? $5 + 0 : 0)
    if (fastmax > 0 && p50 > fastmax) {
      printf "  candidate %-12s SKIPPED (--fast: p50 %ss > %ss)\n", $1, p50, fastmax > "/dev/stderr"
      next
    }
    n++
    name[n] = $1
    score = $2 + 0
    attempts = $3 + 0
    latest = $4
    cost = (NF >= 6 ? $6 + 0 : 0)
    # draw_boost: 0 is a LEGITIMATE value meaning "never draw this seat" — a
    # retired seat that stays fully wired (see the nemotron bench_note). The
    # previous guard was `if (boost <= 0) boost = 1`, which silently gave a
    # seat pinned to 0 FULL weight — the exact opposite of what the profile
    # says, and undetectable except by counting draws over many rounds.
    # Garbage still must default to 1, because `$7 + 0` coerces a typo like
    # "abc" to 0 and would otherwise bench a seat by accident. So validate the
    # SHAPE first and only then coerce: a well-formed non-negative decimal is
    # taken at face value (0 included); anything else — negative, non-numeric,
    # empty — is garbage and falls back to 1.
    boost_raw = (NF >= 7 ? $7 : "1")
    if (boost_raw !~ /^[0-9]+(\.[0-9]+)?$/) boost_raw = "1"
    boost = boost_raw + 0
    # exploit * explore / latency / cost * boost — latency and COST shape the
    # draw, never the synthesis-time weighting of findings. The cost divisor is
    # the fugu lesson made structural (PR #20: $4.74/call, 94.9% of a week'"'"'s OR
    # spend): a $0.50-per-run reviewer draws at half weight, fugu-priced ones
    # at ~1/10 — expensive-but-good still gets sampled, runaway spend cannot
    # dominate the roster. Free/first-party lanes have cost 0 (no divisor).
    # draw_boost (reviewer_profiles.json, default 1) is a manual seat-priority
    # multiplier — kimi27 (2026-07-03, per Gabriel) rides it while earning
    # leaderboard data; it scales the DRAW only, never synthesis weighting.
    w = (score > 15 ? score : 15) * (1 + 0.5 / sqrt(attempts + 1)) / (1 + p50 / 240) / (1 + cost / costpivot) * boost
    if (latest == "quota") w *= 0.1
    weight[n] = w
    total += w
    # Snapshot everything needed for the candidates JSON before the pick loop
    # mutates weight[] to zero out chosen candidates (without-replacement).
    oname[n] = $1; oscore[n] = score; oattempts[n] = attempts; olatest[n] = latest
    op50[n] = p50; ocost[n] = cost; oboost[n] = boost; origw[n] = w
    printf "  candidate %-12s score=%-4s attempts=%-3s latest=%-10s p50=%-5ss cost=$%-7.4f boost=%s weight=%.1f\n", $1, $2, $3, $4, p50, cost, boost, w > "/dev/stderr"
  }
  END {
    if (cand_out != "") printf "" > cand_out   # truncate/create even if n==0
    for (pick = 0; pick < k && total > 0.0001; pick++) {
      r = rand() * total
      acc = 0
      for (i = 1; i <= n; i++) {
        if (weight[i] <= 0) continue
        acc += weight[i]
        if (r <= acc) {
          print name[i]
          picked[i] = 1
          total -= weight[i]
          weight[i] = 0
          break
        }
      }
    }
    if (cand_out != "") {
      for (i = 1; i <= n; i++) {
        sel = (i in picked) ? "true" : "false"
        printf "{\"reviewer\":\"%s\",\"score\":%s,\"attempts\":%s,\"latest_status\":\"%s\",\"p50_duration_s\":%s,\"cost_usd\":%s,\"draw_boost\":%s,\"weight\":%.4f,\"selected\":%s}\n", \
          oname[i], oscore[i], oattempts[i], olatest[i], op50[i], ocost[i], oboost[i], origw[i], sel > cand_out
      }
    }
  }
'
}

# cand_tmp only exists in --json mode — the candidates array is a --json-only
# concern, no reason to pay a mktemp on every plain-stdout invocation.
cand_tmp=""
if [[ "$emit_json" -eq 1 ]]; then
  cand_tmp="$(mktemp)"
  trap 'rm -f "$cand_tmp"' EXIT
fi

selected="$(draw_picks "$fast_max" "$cand_tmp")"
# --fast can filter the pool below what the roster needs (kimi+deepseek
# convergent, PR #18 pass 3; partial-filter case codex P2, pass 4): the floor
# check counts what was actually drawn, not just emptiness — with a missing
# baseline, a partially-filtered draw can be non-empty yet still leave the
# roster under 3. A slow rotation pick beats a missing one.
if [[ "$fast_max" -gt 0 ]]; then
  sel_n="$(printf '%s\n' "$selected" | grep -c '^.' || true)"
  if (( ${#BASELINES[@]} + sel_n < 3 )); then
    echo "  note: --fast left the roster below the 3-reviewer floor (${#BASELINES[@]} baselines + $sel_n picks) — redrawing without the speed filter" >&2
    selected="$(draw_picks 0 "$cand_tmp")"
  fi
fi

# --- assemble ------------------------------------------------------------------
roster=""
for b in ${BASELINES[@]+"${BASELINES[@]}"}; do roster="$roster,$b"; done
while IFS= read -r s; do [[ -n "$s" ]] && roster="$roster,$s"; done <<<"$selected"
roster="${roster#,}"

n_total=$(printf '%s' "$roster" | awk -F',' '{print NF}')
{
  [[ ${#missing_baselines[@]} -gt 0 ]] && echo "  WARN: baseline(s) not installed: ${missing_baselines[*]} — raised rotation draw to keep roster ≥3"
  echo "  roster ($n_total reviewers, seed=$seed): $roster"
} >&2

if [[ "$n_total" -lt 3 ]]; then
  echo "  WARN: only $n_total reviewer(s) available — below the 3-reviewer floor; proceeding with what exists" >&2
fi

if [[ "$emit_json" -eq 1 ]]; then
  sel_json="$(printf '%s\n' "$selected" | jq -R 'select(length > 0)' | jq -s .)"
  base_json="$(printf '%s\n' ${BASELINES[@]+"${BASELINES[@]}"} | jq -R 'select(length > 0)' | jq -s .)"
  cand_json="[]"
  if [[ -n "$cand_tmp" && -s "$cand_tmp" ]]; then
    cand_json="$(jq -s . "$cand_tmp" 2>/dev/null || echo '[]')"
  fi
  jq -nc --arg roster "$roster" --arg seed "$seed" \
     --argjson baselines "$base_json" --argjson selected "$sel_json" \
     --argjson candidates "$cand_json" \
     '{roster: $roster, baselines: $baselines, selected: $selected, seed: ($seed | tonumber),
       candidates: $candidates, policy_version: "weighted-draw-v1"}'
  echo "$roster" >&2
else
  echo "$roster"
fi
