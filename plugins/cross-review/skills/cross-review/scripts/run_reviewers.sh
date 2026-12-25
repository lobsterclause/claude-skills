#!/usr/bin/env bash
# run_reviewers.sh — run codex, glm-coding, antigravity, gemini-pro, kimi and/or
# the OpenRouter pool in parallel against the current diff.
#
# FEATURE FLAGS (lib_flags.sh — read that file, not this paragraph, for the
# authoritative contract):
#   CROSS_REVIEW_GLM_BASELINE=1   glm-coding (GLM Coding Plan) is a baseline
#   CROSS_REVIEW_KIMI_BASELINE=1  the kimi CLI baseline (Kimi Code subscription), on since 2026-11-18
#   CROSS_REVIEW_OPENROUTER=0     the whole OpenRouter lane, pool AND the
#                                 or_fallback rescue, off since 2026-09-07
#
# Gemini reviewer (ONE seat, via Google's `agy` Antigravity CLI):
#   gemini-pro  — `agy --model "<Gemini 4 Argon|Hydrogen (<Level>)>"`. A ROUTER
#                 picks model AND level per round from references/reviewer_profiles.json
#                 (`routes` + `router`): pass number (the same one codex's ladder
#                 uses) and diff size. Override: --gemini-pro-route <model>:<level>
#                 / CROSS_REVIEW_GEMINI_PRO_ROUTE. NEVER pair --model with agy's
#                 --effort flag: agy rejects the combination (see the router block).
#   antigravity — RETIRED 2026-11-14 (owner: one Gemini seat is enough; the
#                 Argon/Hydrogen router replaces both laps). `--reviewers antigravity`
#                 is refused with a pointer at gemini-pro.
#   Install agy: `curl -fsSL https://antigravity.google/cli/install.sh | bash`
#                (lands at ~/.local/bin/agy). Auth: `agy login` once interactively.
#
# OpenRouter lane (rotating single-turn reviewers — NO fallbacks):
#   glm (Zhipu), deepseek (DeepSeek), mimo (Xiaomi), minimax (MiniMax),
#   qwen (Alibaba), devstral (Mistral), laguna (Poolside), kat (Kuaishou),
#   north (Cohere, free), nemotron (NVIDIA, free), spark (Meta),
#   seed (ByteDance), grok (xAI), longcat (Meituan),
#   inkling (Thinking Machines Lab).
#   Model IDs are DELIBERATELY not repeated here — see the note above
#   `model_backed_reviewers` below: they live only in reviewer_profiles.json,
#   because a slug list in a comment rots silently and misleads whoever comes
#   to fix a rename. (It did: this block still named the delisted
#   `mistralai/devstral-2512` and `poolside/laguna-m.1` months after the
#   profile moved off them — caught by kat+grok, cross-review PR #55.)
#   All are single-turn diff-inline reviews (same niche as kimi), each an
#   independent provider vote. Key resolution: $OPENROUTER_API_KEY env var,
#   else ~/.config/openrouter/key. No key → all thirteen are skipped.
#
#   POLICY (2026-07-01, per Gabriel): first-party reviewers (codex, the agy
#   Gemini laps, kimi) do NOT fall back to OpenRouter — when agy hits its
#   shared "Individual quota" (observed: exits 0 with empty stdout in ~5s and
#   only the .agy.log says RESOURCE_EXHAUSTED), the lap fails HONESTLY with
#   failure_kind=quota_exhausted and drops out of the round. Roster rotation
#   (select_roster.sh) compensates by drawing other providers.
#
#   Typical rounds run codex + glm-coding (fixed baselines) plus 2 rotation
#   picks — see select_roster.sh, which weights picks by the leaderboard.sh
#   score. Before 2026-09-07 the second baseline was kimi and the rotation pool
#   was mostly OpenRouter; both moved behind flags (see the top of this file),
#   so with the defaults the picks come from the agy Gemini laps.
#
# glm-coding (the GLM Coding Plan baseline, added 2026-09-07):
#   Single-turn diff-inline review on GLM 5.3 over Z.ai's OpenAI-compatible
#   coding endpoint — the same runner as the OpenRouter pool, a different
#   endpoint, key and bill. Key: $ZAI_API_KEY / $Z_AI_API_KEY / ~/.config/zai/key.
#   It does NOT route through OpenRouter, so CROSS_REVIEW_OPENROUTER=0 leaves it
#   running; that is the point of it.
#
# GOTCHA: `agy --model` takes the EXACT display-name string `agy models` prints
# (e.g. "Gemini Hydrogen (High)"). On an unrecognized string agy 1.6.1 exits 1
# with "invalid model selection" (failure_kind model_unrecognized); older
# versions silently served their default (Gemini 3.5 Flash) instead. Keep the
# routes in reviewer_profiles.json in sync with `agy models`.
#
# Usage:
#   run_reviewers.sh --base <ref> --out <dir> [--target-ref <fully-qualified-ref>]
#                    [--reviewers codex,glm-coding,gemini-pro,kimi,glm,deepseek,mimo,minimax,qwen,devstral,laguna,kat,north,nemotron,spark,seed,grok,longcat,inkling]
#                    [--timeout <sec>]
#                    [--timeout-codex <sec>] 
#                    [--timeout-gemini-pro <sec>] [--timeout-kimi <sec>]
#                    [--timeout-glm <sec>] [--timeout-glm-coding <sec>]
#                    [--snapshot-dir <dir>]
#                    [--context-mode files|diff]
#                    [--tool-mode auto|off|read|check]
#
# No --reviewers → select_roster.sh chooses the round's roster (codex + the
# flagged baseline, ≥3 total, leaderboard-weighted rotation picks). Explicit
# --reviewers bypasses rotation entirely.
#
# Per-reviewer timeouts override the global --timeout. antigravity/gemini-pro/
# kimi do deep reasoning and need headroom; codex roams the repo agentically
# before it writes anything, so it needs headroom for a different reason.
# Default policy: codex=900, antigravity=600, gemini-pro=900, kimi=600. The
# previous 300s blanket cap truncated dense-logic diffs (see PR #1985
# postmortem), and codex's own 300s tightening was retired 2026-08-14 after it
# spent the entire budget exploring an 18-file diff and returned no review.
#
# --snapshot-dir <dir>: for each dispatched reviewer <r> that builds its own
# text prompt (kimi, the OpenRouter pool, and the two agy laps), if
# <dir>/snapshot-<r>.md, .xml, or .txt exists (first match wins, in that
# order), that reviewer's code-context block uses the snapshot file's
# contents INSTEAD OF the raw git diff — no 8000-line cap, passed whole
# (snapshots are already token-budgeted upstream, e.g. by repomix-handoff).
# Reviewers without a matching file keep the raw-diff path unchanged. codex
# is exempt: `codex exec review --base` does its own diffing internally and
# never gets a text-embedded diff to swap out (see the review_prompt note
# above run_codex). agy-lap exception (antigravity/gemini-pro): agy's -p is
# argv-only, so a snapshot whose ASSEMBLED prompt would exceed the 100KB
# argv guard is refused with a stderr WARN and that lap falls back to the
# raw diff — never silently truncated (in practice keep agy snapshots under
# ~90KB; see the size gate in run_agy_reviewer). Omitting --snapshot-dir
# reproduces today's behavior byte-for-byte.
#
# --context-mode files|diff (default: files; env CROSS_REVIEW_CONTEXT_MODE):
# what the TEXT-ONLY lanes (kimi, the OpenRouter pool, the Moonshot seats —
# every reviewer with no file-reading tools and no workspace) get to look at
# besides the diff. `files` appends the whole post-change contents of every
# file the diff touches (deleted files and binaries omitted, ordered by
# churn, capped at CROSS_REVIEW_CONTEXT_BUDGET_BYTES — default 300000 — with
# the omitted files NAMED in the prompt so the reviewer knows what it cannot
# see). `diff` is the pre-2026-08-26 behaviour: the hunk and nothing around
# it. The default flipped to `files` because a seat that can only see a hunk
# is asked a question its input cannot answer — every recurring false P0
# shape on record (portability claims never run, "this invalidates the
# suite", findings the enclosing function already handles) is a claim about
# code OUTSIDE the hunk (issue #69; adjudicated precision 2026-08-24: codex
# 25/26 with file access, qwen 0/4 and deepseek 0/3 without). A per-reviewer
# snapshot (--snapshot-dir) still wins over both modes for that reviewer.
# codex (agentic, own diffing) and the agy laps (workspace mounted) are
# unaffected — they can already read files.
#
# --tool-mode auto|off|read|check (default: auto; env CROSS_REVIEW_TOOL_MODE):
# the wrapper-owned TOOL LOOP for the chat-completions lanes (the OpenRouter
# pool, kimi27/kimi3, and any first-party lane rescued over OpenRouter) —
# scripts/lib_tool_loop.sh. `read` gives the seat read_file / search /
# list_files, executed HERE with path, size and secret guards; `check` adds
# run_check, which runs the repository's OWN declared verify entrypoint
# (CROSS_REVIEW_CHECK_CMD → .claude/verify.sh → package.json "verify" →
# Makefile verify/check) once per round, cached across seats — the model can
# ask for it, never say what it is. `off` is the pre-2026-08-27 single shot.
# `auto` asks scripts/tool_policy.sh, which learns the arm PER SEAT from the
# runlog + finding-events ledgers (UCB over reward = precision proxy +
# reliability − cost; see its header) — every decision is stamped into
# meta.json so the next round sees it. A seat's profile `tools.mode` pins
# it. Tunables (env, profile `_synthesis_rules.tool_policy` supplies the
# defaults): CROSS_REVIEW_TOOL_MAX_STEPS, CROSS_REVIEW_TOOL_READ_BUDGET_BYTES,
# CROSS_REVIEW_TOOL_CALL_CAP_BYTES, CROSS_REVIEW_CHECK_TIMEOUT_S,
# CROSS_REVIEW_TOOL_CONTEXT=files|diff (keep or drop the whole-file paste when
# tools are on; default files — tools add on top), CROSS_REVIEW_TOOL_WALL_KB_PER_S
# / CROSS_REVIEW_TOOL_WALL_CAP_S (a tool-armed lane's wall budget grows with
# prompt size × turns unless --timeout/--timeout-<seat> is explicit, #159).
#
# Writes:
#   <out>/codex.stdout         — codex review (stderr merged)
#   <out>/codex.meta.json      — {exit_code, duration_s}
#   <out>/antigravity.stdout   — antigravity (agy / Flash) review output
#   <out>/antigravity.stderr
#   <out>/antigravity.meta.json
#   <out>/gemini-pro.stdout    — gemini-pro (agy / Pro) review output
#   <out>/gemini-pro.stderr
#   <out>/gemini-pro.meta.json
#   <out>/kimi.stdout          — kimi review text (final assistant message)
#   <out>/kimi.stderr
#   <out>/kimi.meta.json
#   <out>/<or>.stdout          — each OpenRouter reviewer (glm, deepseek, mimo,
#   <out>/<or>.stderr            minimax, qwen, devstral, laguna, kat,
#   <out>/<or>.meta.json         north, nemotron, spark, seed,
#                              grok, longcat, inkling) writes
#                                stdout/stderr/meta plus request.json and
#                                response.json for audit
#   <out>/glm-coding.*         — the GLM Coding Plan baseline (same
#                                request/response/meta shape as the OR pool,
#                                Z.ai endpoint, cli "zai" in meta.json)
#   <out>/kimi27.*, kimi3.*    — direct-Moonshot rotation seats (same
#                                request/response/meta shape as the OR pool,
#                                different endpoint — see run_openrouter_reviewer)
#   <out>/agy.quota_exhausted  — sentinel: agy hit the shared Individual quota
#                                this run (contains the reset ETA). Spares
#                                retries and any lap that starts AFTER detection
#                                (~5s in); the concurrent sibling usually burns
#                                its own doomed call first (2s stagger). No
#                                fallback — the lap drops out of the round.
#   <out>/codex.quota_exhausted — sentinel: codex hit its usage cap; carries the
#                                 reset ETA from the wall message (#61). Spares
#                                 retries; unlike agy, codex may still be
#                                 rescued via or_fallback, else it drops out.
#   <out>/run.meta.json        — overall run metadata (skipped reason, etc.)
#
# meta.json extras: agy laps carry `failure_kind` (quota_exhausted | agy_panic |
# model_unrecognized | empty_output | null) and `quota_resets_in`; OpenRouter runs carry
# `cli: "openrouter"` and the exact `model` slug. EVERY lane's meta.json
# carries `context_access` — what that seat could actually see this run:
#   agent          — codex: roams the worktree with its own tools
#   workspace_read — agy laps: repository mounted, file-reading tools on
#   file_context   — text-only lane, diff + whole changed files (default)
#   snapshot       — text-only lane, a --snapshot-dir file replaced the diff
#   diff_only      — text-only lane, the hunk and nothing else
#   tool_read      — chat lane ran the tool loop with file tools (--tool-mode)
#   tool_check     — chat lane ran the tool loop with file tools + run_check
# score_findings.sh --meta-dir reads this to weight convergence by what the
# agreeing seats could see (issue #70); analyze_runlog/leaderboard can split
# precision by it. Text-only lanes also carry `context_files` (count
# embedded) and `context_files_omitted` (count dropped by the byte budget).
# Chat lanes carry `tool_policy` {mode, basis} (what tool_policy.sh decided
# and why: override | pinned | learned | default) and `tool_stats` {mode,
# steps, turns, calls{read_file,search,list_files,run_check,unknown},
# read_bytes, budget_exhausted, check_ran, check_rc, rf_dropped, wall_forced,
# turn_max_s, wall_scaled} — the learner's own input next round, and
# analyze_runlog's split-by-arm.
#
# Exit codes:
#   0 — at least one reviewer succeeded, OR run was skipped intentionally (empty diff)
#   1 — all requested reviewers failed, or none were available
#   2 — usage / argument error

set -uo pipefail

# Background/cron shells often run with a PATH that lacks the user-level bin
# dirs where reviewer CLIs live (kimi → ~/.local/bin; codex/agy → homebrew).
# rc=127 "command not found" then masquerades as reviewer unreliability —
# kimi logged failed=6 of 10 runs before this was caught (2026-07-03; a
# background-dispatched round hit `timeout: failed to run command 'kimi'`).
# Same failure class as the TIMEOUT_BIN homebrew probe further down.
# Iterate in REVERSE precedence order — each dir is prepended, so the last
# one wins the front of PATH. Forward order left ~/.local/bin THIRD when all
# three were missing, letting a stale homebrew kimi/agy shadow the intended
# user-level install (codex P2, PR #27 pass 2; smoke-tested both orders).
for _d in /usr/local/bin /opt/homebrew/bin "$HOME/.local/bin"; do
  [[ -d "$_d" && ":$PATH:" != *":$_d:"* ]] && PATH="$_d:$PATH"
done
export PATH

base=""
target_ref=""
# --paths (see the "PATH-SCOPED ROUNDS" block after argument parsing). ps_args
# is spliced after every `git diff <base>...HEAD`; empty = the whole diff.
paths_raw=()
no_paths=0
ps_args=()
paths_list=""
paths_hash=""
paths_note=""
allow_empty_paths="${CROSS_REVIEW_ALLOW_EMPTY_PATHS:-0}"
allow_non_ancestor="${CROSS_REVIEW_ALLOW_NON_ANCESTOR_BASE:-0}"
# codex cannot be path-filtered through `codex exec review --base`. With paths
# set it runs an explicit prompt that embeds the filtered diff ("prompt");
# CROSS_REVIEW_CODEX_FORCE_BASE=1 / --codex-force-base restores the old
# unfiltered --base run ("base"), recorded as paths_mode=base_unfiltered.
codex_paths_mode="prompt"
[[ "${CROSS_REVIEW_CODEX_FORCE_BASE:-0}" == 1 ]] && codex_paths_mode="base"
allow_full_rereview="${CROSS_REVIEW_ALLOW_FULL_REREVIEW:-0}"
out=""
# Empty default: no per-reviewer snapshots. When set via --snapshot-dir, a
# reviewer whose slug has a matching $snapshot_dir/snapshot-<r>.{md,xml,txt}
# file gets that file's contents as its code-context block INSTEAD of the
# raw diff (see snapshot_for() below and SKILL.md step 2.5). Reviewers
# without a matching file keep the raw-diff path unchanged.
snapshot_dir=""
# What the text-only lanes see besides the diff — see the --context-mode
# header note. `files` by default; `diff` restores hunk-only prompts.
context_mode="${CROSS_REVIEW_CONTEXT_MODE:-files}"
context_budget_bytes="${CROSS_REVIEW_CONTEXT_BUDGET_BYTES:-300000}"
# Tool arm for the chat lanes — see the --tool-mode note above. Resolved to
# an exported CROSS_REVIEW_TOOL_MODE so tool_policy.sh (a child process per
# seat) sees the same override the flag set.
tool_mode="${CROSS_REVIEW_TOOL_MODE:-auto}"
# Empty default: resolved after arg parsing. If --reviewers is not passed,
# select_roster.sh picks the round's roster (codex+kimi baselines + weighted
# rotation picks); if the selector is missing, fall back to the fixed classic
# fleet. Passing --reviewers explicitly always wins.
reviewers=""
# Global timeout default: 600s. Codex widens to 900s below (it was tightened to
# 300s until 2026-08-14 on a "returns fast or fails fast" read that its agentic
# roaming disproved). Antigravity/kimi keep 600s, gemini-pro gets 900s — the
# dense-logic diff in PR #1985 (postmortem in plans/the-miss-on-pr-eager-pond.md)
# blew through 300s on the prior gemini Flash reviewer, so we keep the bumped
# budget on its agy replacements.
# Track explicitness so CLI flags can override profile values: a user passing
# `--timeout 30` for a smoke run must beat the profile's 600s default.
timeout_s_default=600
timeout_s=""               # set when --timeout is explicitly passed
timeout_codex=""
# Reasoning effort for the codex lane. Empty = derive it (see the resolution
# block below the repeat-pass guard); an explicit value pins it.
codex_effort="${CROSS_REVIEW_CODEX_EFFORT:-}"
# Worst severity the previous pass found (critical|high|medium|low|none). Empty
# = read it from the previous pass's run dir. Drives the codex effort ladder.
prev_severity="${CROSS_REVIEW_PREV_SEVERITY:-}"
codex_prev_severity=""; codex_prev_severity_source=""; prev_severity_flag=0
# Route for the gemini-pro seat, "<model>:<level>" (e.g. argon:high). Empty =
# derive it from pass number + diff size via the profile's `router` table.
gemini_pro_route="${CROSS_REVIEW_GEMINI_PRO_ROUTE:-}"
# Subject identity for the repeat-pass guard's state key. Empty = let the
# guard derive it from git, which is right for a plain checkout and useless in
# a worktree — see the note above the guard block.
subject_id="${CROSS_REVIEW_SUBJECT_ID:-}"
timeout_gemini_pro=""
timeout_kimi=""
timeout_glm=""
timeout_glm_coding=""

# MODEL IDS LIVE IN EXACTLY ONE PLACE: references/reviewer_profiles.json
# `.model`. This script deliberately keeps NO fallback copy. It used to carry a
# literal per reviewer that the profile then overrode — so the literals were
# never actually used, silently rotted, and reading them misled anyone trying to
# fix a model rename here. Both `poolside/laguna-m.1` and
# `mistralai/devstral-2512` were delisted upstream while still named in this
# file (PR #41). A missing `.model` now skips that reviewer loudly; a stale one
# is worse than none, because agy silently serves its default on an unknown
# string and OpenRouter answers 404 mid-round.
#
# The names below are the API-lane reviewers whose model comes from the profile.
# Resolution happens after profile_get is defined, further down.
model_backed_reviewers=(gemini-pro glm-coding glm deepseek mimo
                        minimax qwen
                        devstral laguna kat north nemotron spark seed grok
                        longcat inkling kimi27 kimi3)

# Shared with detect_reviewers.sh and select_roster.sh: ~/.local/bin for agy,
# plus the nvm bin dir for the codex and kimi npm globals. This file used to
# carry only the ~/.local/bin half, so a round dispatched to codex or kimi from
# a non-interactive shell could not execute them at all -- the EXECUTION half of
# the same drift that made select_roster.sh drop them from the draw. See
# lib_path.sh.
# shellcheck source=lib_path.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib_path.sh"
# Baseline / OpenRouter feature flags. Same reasoning as lib_path.sh: the three
# scripts that decide who reviews must read one file, or detection advertises a
# fleet the runner will not dispatch. See lib_flags.sh for each flag.
# shellcheck source=lib_flags.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib_flags.sh"
# --paths: parsing / normalisation / hashing shared with worktree.sh and
# plan_rounds.sh (one definition of "the same set of paths").
# shellcheck source=lib_paths.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib_paths.sh"
# shellcheck source=lib_agy_routes.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib_agy_routes.sh"

need_val() {
  local flag="$1"
  local argc="$2"
  if [[ "$argc" -lt 2 ]]; then
    echo "missing value for $flag" >&2
    exit 2
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --base)               need_val --base               "$#"; base="$2";               shift 2 ;;
    --target-ref)         need_val --target-ref         "$#"; target_ref="$2";         shift 2 ;;
    # Documented in SKILL.md's re-review loop as the escape hatch for a
    # deliberate full re-review. It was documented but never parsed, so the
    # only way past the guard was the env var and the documented flag killed
    # the round with "unknown arg".
    --allow-full-rereview) allow_full_rereview=1;                                         shift ;;
    --out)                need_val --out                "$#"; out="$2";                shift 2 ;;
    --reviewers)          need_val --reviewers          "$#"; reviewers="$2";          shift 2 ;;
    --timeout)            need_val --timeout            "$#"; timeout_s="$2";          shift 2 ;;
    --timeout-codex)      need_val --timeout-codex      "$#"; timeout_codex="$2";      shift 2 ;;
    --gemini-pro-route)   need_val --gemini-pro-route   "$#"; gemini_pro_route="$2";   shift 2 ;;
    --codex-effort)       need_val --codex-effort       "$#"; codex_effort="$2";       shift 2 ;;
    --prev-severity)      need_val --prev-severity      "$#"; prev_severity="$2"; prev_severity_flag=1; shift 2 ;;
    --subject-id)        need_val --subject-id        "$#"; subject_id="$2";        shift 2 ;;
        --timeout-gemini-pro) need_val --timeout-gemini-pro "$#"; timeout_gemini_pro="$2"; shift 2 ;;
    --timeout-kimi)       need_val --timeout-kimi       "$#"; timeout_kimi="$2";       shift 2 ;;
    --timeout-glm)        need_val --timeout-glm        "$#"; timeout_glm="$2";        shift 2 ;;
    --timeout-glm-coding) need_val --timeout-glm-coding "$#"; timeout_glm_coding="$2"; shift 2 ;;
    --snapshot-dir)       need_val --snapshot-dir       "$#"; snapshot_dir="$2";       shift 2 ;;
    --context-mode)       need_val --context-mode       "$#"; context_mode="$2";       shift 2 ;;
    --tool-mode)          need_val --tool-mode          "$#"; tool_mode="$2";          shift 2 ;;
    # --paths is a comma list; --path is ONE pathspec, comma and all (see
    # lib_paths.sh). paths_raw holds newline-separated pathspecs either way.
    --paths)              need_val "$1"                 "$#"; paths_raw+=("$(cr_paths_csv "$2")"); shift 2 ;;
    --path)               need_val "$1"                 "$#"; paths_raw+=("$2");       shift 2 ;;
    --no-paths)           no_paths=1;                                                  shift ;;
    --allow-empty-paths)  allow_empty_paths=1;                                         shift ;;
    --allow-non-ancestor-base) allow_non_ancestor=1;                                   shift ;;
    --codex-force-base)   codex_paths_mode="base";                                     shift ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

# Validate the effort inputs BEFORE the ladder reads them. A malformed
# --prev-severity is a hard error: read as "unknown" it would silently switch
# escalation off, the failure a flag like this exists to prevent. An unknown
# --codex-effort keeps its old warn-and-ignore behaviour, but now before the
# ladder, so a typo no longer counts as an override that suppresses escalation.
# (kimi, cross-review of claude-skills PR #228, pass 2.)
# An explicitly empty flag (`--prev-severity "$unset_var"`) is a caller bug,
# not "look it up": refuse it like any other bad value.
if [[ "$prev_severity_flag" == 1 && -z "$prev_severity" ]]; then
  echo "run_reviewers: --prev-severity was given an empty value" >&2
  exit 2
fi
if [[ -n "$prev_severity" ]]; then
  prev_severity="$(printf '%s' "$prev_severity" | tr '[:upper:]' '[:lower:]')"
  case "$prev_severity" in
    critical|high|medium|low|none) ;;
    *) echo "run_reviewers: --prev-severity / CROSS_REVIEW_PREV_SEVERITY '$prev_severity' is not one of critical|high|medium|low|none" >&2
       exit 2 ;;
  esac
fi
case "$codex_effort" in
  ''|minimal|low|medium|high|xhigh) ;;
  *) echo "run_reviewers: ignoring unknown --codex-effort '$codex_effort' (want minimal|low|medium|high|xhigh)" >&2
     codex_effort="" ;;
esac
# When this round was dispatched. The guard keeps the record of the LATEST
# dispatch, so a trailing seat from an earlier round cannot overwrite it.
_dispatched_at="$(date +%s)"

if [[ -z "$base" || -z "$out" ]]; then
  echo "usage: $0 --base <ref> --out <dir> [--target-ref refs/remotes/<remote>/<branch>] [--reviewers codex,glm-coding,gemini-pro,kimi,glm,deepseek,mimo,minimax,qwen,devstral,laguna,kat,north,nemotron,spark,seed,grok,longcat,inkling] [--timeout <sec>] [--timeout-codex <sec>] [--timeout-gemini-pro <sec>] [--timeout-kimi <sec>] [--timeout-glm <sec>] [--timeout-glm-coding <sec>] [--snapshot-dir <dir>] [--context-mode files|diff] [--paths <a,b>] [--path <p>]...  [--no-paths] [--allow-empty-paths] [--allow-non-ancestor-base] [--codex-force-base] [--codex-effort <level>] [--prev-severity critical|high|medium|low|none]" >&2
  exit 2
fi
case "$context_mode" in
  files|diff) ;;
  *) echo "--context-mode must be 'files' or 'diff' (got '$context_mode')" >&2; exit 2 ;;
esac
case "$tool_mode" in
  auto|off|read|check) export CROSS_REVIEW_TOOL_MODE="$tool_mode" ;;
  *) echo "--tool-mode must be auto, off, read or check (got '$tool_mode')" >&2; exit 2 ;;
esac
case "$context_budget_bytes" in
  ''|*[!0-9]*) echo "CROSS_REVIEW_CONTEXT_BUDGET_BYTES must be a non-negative integer (got '$context_budget_bytes')" >&2; exit 2 ;;
esac

# Roster resolution: no --reviewers → ask select_roster.sh (weighted rotation,
# codex + the flagged baseline). The selector prints a comma list on stdout and
# its reasoning on stderr (passed through so the user sees why the roster is
# what it is). Missing/failed selector → classic fixed fleet.
#
# The fallback fleet is DERIVED from the flags rather than written out: a
# hardcoded "codex,gemini-pro,kimi,glm" would quietly resurrect
# both the retired kimi baseline and an OpenRouter seat on exactly the path
# taken when the selector is broken -- i.e. it would spend on a lane the
# operator switched off, at the moment nobody is watching.
fallback_fleet="codex,gemini-pro"
cr_glm_baseline_on  && fallback_fleet="$fallback_fleet,glm-coding"
cr_kimi_baseline_on && fallback_fleet="$fallback_fleet,kimi"
cr_openrouter_on    && fallback_fleet="$fallback_fleet,glm"
if [[ -z "$reviewers" ]]; then
  selector="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/select_roster.sh"
  if [[ -x "$selector" ]]; then
    # The selector's fail-closed exit (3: a baseline is not installed) is a
    # verdict, not an outage. Treating every nonzero as "selector unavailable"
    # substituted the fixed fleet, skipped the missing baselines at dispatch,
    # and ran the exact baseline-less round the guard exists to stop (codex +
    # glm convergent, PR #68 review).
    sel_rc=0; reviewers="$(bash "$selector")" || sel_rc=$?
    if [[ $sel_rc -eq 3 ]]; then
      echo "run_reviewers: select_roster.sh refused the round (baseline missing) — not substituting a roster. Fix PATH or set CROSS_REVIEW_ALLOW_MISSING_BASELINE=1 for a deliberate degraded run." >&2
      exit 1
    fi
    if [[ $sel_rc -eq 0 && -n "$reviewers" ]]; then
      echo "roster (select_roster.sh): $reviewers" >&2
    else
      reviewers="$fallback_fleet"
      echo "roster: selector failed (rc=$sel_rc) — using fixed fallback fleet: $reviewers" >&2
    fi
  else
    reviewers="$fallback_fleet"
    echo "roster: selector unavailable — using fixed fallback fleet: $reviewers" >&2
  fi
fi

# antigravity (the Gemini 3.8 Flash lap) was retired 2026-11-14: one Gemini seat
# is enough and the Argon/Hydrogen router replaces both laps. An explicit request is
# refused loudly rather than silently dropped, so a stale script or muscle-memory
# `--reviewers codex,antigravity` cannot quietly run a roster without the seat
# the caller thought they had.
# Compared on the whitespace-stripped list, because the dispatch loop below
# strips spaces around commas (`--reviewers "codex, antigravity"` is accepted
# there) — checking the raw string let that spelling past the guard and ran the
# round one seat short. (gemini-pro, cross-review of PR #196, pass 1.)
case ",${reviewers//[[:space:]]/}," in
  *,antigravity,*)
    echo "run_reviewers: reviewer 'antigravity' is retired (2026-11-14: one Gemini seat is enough). Use 'gemini-pro' — it now runs the Gemini 4 Argon/Hydrogen router." >&2
    exit 2 ;;
esac

# Per-reviewer timeout precedence (CLI > config > built-in default):
#   1. --timeout-<reviewer>      (per-reviewer CLI flag, explicit)
#   2. --timeout                 (global CLI flag, explicit)
#   3. references/reviewer_profiles.json `.timeout_s`
#   4. timeout_s_default (with codex widened to 900s, gemini-pro to 900s)
# This matches standard Unix conventions — explicit CLI always wins. The
# previous order put profile above --timeout, which silently broke
# `--timeout 30` smoke runs (caught by codex review on PR #10).
# CROSS_REVIEW_PROFILES_FILE overrides the location for tests, so a fixture
# can drop or alter a seat without mutating the live profile in place.
profile_file="${CROSS_REVIEW_PROFILES_FILE:-$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)/references/reviewer_profiles.json}"
profile_get() {
  # Usage: profile_get <reviewer> <key>; prints the string value from the
  # profile, or empty string if jq/file/key absent.
  local r="$1" k="$2"
  [[ -f "$profile_file" ]] || { echo ""; return; }
  command -v jq >/dev/null 2>&1 || { echo ""; return; }
  jq -r --arg r "$r" --arg k "$k" '.[$r][$k] // empty' "$profile_file" 2>/dev/null
}
profile_timeout() { profile_get "$1" timeout_s; }

profile_path() {
  # Usage: profile_path <reviewer> <jq-path-after-the-reviewer>
  # e.g. profile_path codex '.or_fallback.model'
  local r="$1" path="$2"
  [[ -f "$profile_file" ]] || { echo ""; return; }
  command -v jq >/dev/null 2>&1 || { echo ""; return; }
  jq -r --arg r "$r" "(.[\$r]${path} // empty)" "$profile_file" 2>/dev/null
}

profile_map_get() {
  # Usage: profile_map_get <reviewer> <map-key> <entry-key>
  # e.g. profile_map_get gemini-pro routes argon:high
  # The entry key arrives via `jq --arg`, never by interpolation into the filter:
  # it can come from a caller-supplied override (--gemini-pro-route), and a `"`
  # in it must not be able to rewrite the jq program. (gemini-pro, #196 pass 3.)
  local r="$1" m="$2" k="$3"
  [[ -f "$profile_file" ]] || { echo ""; return; }
  command -v jq >/dev/null 2>&1 || { echo ""; return; }
  jq -r --arg r "$r" --arg m "$m" --arg k "$k" '(.[$r][$m][$k] // empty)' "$profile_file" 2>/dev/null
}

profile_flag() {
  # Usage: profile_flag <reviewer> <key> <default-true|false>
  # Booleans CANNOT go through profile_get: it uses jq's `//`, and `false //
  # empty` yields empty -- an explicit false would be indistinguishable from a
  # missing key, which is the opposite of what a per-seat opt-OUT needs. Use
  # has() so an explicitly-false flag survives.
  local r="$1" k="$2" dflt="$3"
  [[ -f "$profile_file" ]] || { echo "$dflt"; return; }
  command -v jq >/dev/null 2>&1 || { echo "$dflt"; return; }
  jq -r --arg r "$r" --arg k "$k" --arg d "$dflt" \
    'if (.[$r] | type) == "object" and (.[$r] | has($k))
       then (.[$r][$k] | tostring) else $d end' "$profile_file" 2>/dev/null \
    || echo "$dflt"
}

# Tool-loop tunables: the profile's _synthesis_rules.tool_policy supplies the
# defaults, the environment overrides per run, lib_tool_loop.sh reads the
# resolved environment when sourced. One source of truth for the numbers.
_tp_default() {  # _tp_default <ENV_NAME> <profile-key>
  [[ -n "${!1:-}" ]] && return 0
  local v
  v="$(jq -r --arg k "$2" '((._synthesis_rules // {}).tool_policy // {})[$k] // empty' "$profile_file" 2>/dev/null)"
  [[ -n "$v" ]] && export "$1=$v"
  return 0
}
_tp_default CROSS_REVIEW_TOOL_MAX_STEPS          max_steps
_tp_default CROSS_REVIEW_TOOL_MAX_CALLS_PER_TURN max_calls_per_turn
_tp_default CROSS_REVIEW_TOOL_READ_BUDGET_BYTES  read_budget_bytes
_tp_default CROSS_REVIEW_TOOL_CALL_CAP_BYTES     call_cap_bytes
_tp_default CROSS_REVIEW_CHECK_TIMEOUT_S         check_timeout_s
_tp_default CROSS_REVIEW_TOOL_CONTEXT            tool_context
_tp_default CROSS_REVIEW_TOOL_WALL_KB_PER_S       wall_kb_per_s
_tp_default CROSS_REVIEW_TOOL_WALL_CAP_S          wall_cap_s
# shellcheck source=lib_tool_loop.sh
source "$(dirname "$0")/lib_tool_loop.sh"
tool_context="${CROSS_REVIEW_TOOL_CONTEXT:-files}"
case "$tool_context" in files|diff) ;; *) echo "CROSS_REVIEW_TOOL_CONTEXT must be files|diff (got '$tool_context')" >&2; exit 2 ;; esac

# Resolve every model string from the profile — the single source of truth (see
# the note at the top of this file). A reviewer whose profile has no `.model`
# ends up with an empty variable; run_agy_reviewer/run_openrouter_reviewer then
# refuse to run it and say which file to edit, rather than guessing.
for _r in "${model_backed_reviewers[@]}"; do
  printf -v "${_r//-/_}_model" '%s' "$(profile_get "$_r" model)"
done

codex_profile="$(profile_timeout codex)"
gemini_pro_profile="$(profile_timeout gemini-pro)"
kimi_profile="$(profile_timeout kimi)"
glm_profile="$(profile_timeout glm)"
glm_coding_profile="$(profile_timeout glm-coding)"
deepseek_profile="$(profile_timeout deepseek)"
mimo_profile="$(profile_timeout mimo)"
minimax_profile="$(profile_timeout minimax)"
qwen_profile="$(profile_timeout qwen)"
devstral_profile="$(profile_timeout devstral)"
laguna_profile="$(profile_timeout laguna)"
kat_profile="$(profile_timeout kat)"
north_profile="$(profile_timeout north)"
nemotron_profile="$(profile_timeout nemotron)"
spark_profile="$(profile_timeout spark)"
seed_profile="$(profile_timeout seed)"
grok_profile="$(profile_timeout grok)"
longcat_profile="$(profile_timeout longcat)"
inkling_profile="$(profile_timeout inkling)"
kimi27_profile="$(profile_timeout kimi27)"
kimi3_profile="$(profile_timeout kimi3)"
codex_timeout="${timeout_codex:-${timeout_s:-${codex_profile:-$(( timeout_s_default > 900 ? timeout_s_default : 900 ))}}}"
# gemini-pro defaults to a longer budget than the 600s baseline: deep reasoning
# routinely runs 2-3x longer on the same diff. 900s is kept for the router (no measurement yet says XHigh needs more; revisit from the runlog's
# gemini-pro duration_s / wall_over_budget rows once pass-1 XHigh data exists).
gemini_pro_timeout="${timeout_gemini_pro:-${timeout_s:-${gemini_pro_profile:-900}}}"
kimi_timeout="${timeout_kimi:-${timeout_s:-${kimi_profile:-$timeout_s_default}}}"
glm_timeout="${timeout_glm:-${timeout_s:-${glm_profile:-$timeout_s_default}}}"
glm_coding_timeout="${timeout_glm_coding:-${timeout_s:-${glm_coding_profile:-900}}}"
# The other OpenRouter reviewers share the glm flag-less pattern: global
# --timeout, else profile timeout_s, else the 600s default. Per-reviewer
# tuning belongs in reviewer_profiles.json, not new CLI flags.
deepseek_timeout="${timeout_s:-${deepseek_profile:-$timeout_s_default}}"
mimo_timeout="${timeout_s:-${mimo_profile:-$timeout_s_default}}"
minimax_timeout="${timeout_s:-${minimax_profile:-$timeout_s_default}}"
qwen_timeout="${timeout_s:-${qwen_profile:-$timeout_s_default}}"
devstral_timeout="${timeout_s:-${devstral_profile:-$timeout_s_default}}"
laguna_timeout="${timeout_s:-${laguna_profile:-$timeout_s_default}}"
kat_timeout="${timeout_s:-${kat_profile:-$timeout_s_default}}"
north_timeout="${timeout_s:-${north_profile:-$timeout_s_default}}"
nemotron_timeout="${timeout_s:-${nemotron_profile:-$timeout_s_default}}"
spark_timeout="${timeout_s:-${spark_profile:-$timeout_s_default}}"
seed_timeout="${timeout_s:-${seed_profile:-$timeout_s_default}}"
grok_timeout="${timeout_s:-${grok_profile:-$timeout_s_default}}"
longcat_timeout="${timeout_s:-${longcat_profile:-$timeout_s_default}}"
inkling_timeout="${timeout_s:-${inkling_profile:-$timeout_s_default}}"
kimi27_timeout="${timeout_s:-${kimi27_profile:-$timeout_s_default}}"
kimi3_timeout="${timeout_s:-${kimi3_profile:-$timeout_s_default}}"

mkdir -p "$out"
# A quota sentinel left by an earlier run in a reused dir is not this run's
# evidence. Cleared once, here, before any lane starts: clearing per seat
# inside retry_reviewer would race the sibling Gemini lap (#191 pass 3).
rm -f "$out"/*.quota_exhausted

# Validate the base ref up front. Without this, `git diff --quiet` below
# would return 128 on a missing ref — which bash treats as non-zero (same as
# "has diff") and the script would spawn reviewers against a broken
# comparison, wasting tokens and inviting hallucinated findings. Fail loud
# so the caller can retry with a valid --base instead of silently wrong.
if ! git rev-parse --verify --quiet "$base^{commit}" >/dev/null; then
  echo "invalid or unknown base ref: $base" >&2
  echo "  hint: try 'git fetch origin' or pass --base <ref> explicitly" >&2
  exit 1
fi

# A base that resolves can still have no merge base with HEAD: unrelated
# histories, or a shallow clone cut off below the fork point. Every diff below
# is three-dot (merge-base...HEAD), and without a merge base git exits 128 on
# each of them. `git diff --quiet` returning 128 was read as "has a diff", so
# the round was dispatched and every lane got an empty diff. Refused for
# full-diff and path-scoped rounds alike; --allow-non-ancestor-base does not
# cover it (that flag accepts an EMPTY diff, and here there is none to be
# empty).
_pb="$(git rev-parse "$base^{commit}")"; _ph="$(git rev-parse HEAD)"
if ! git merge-base "$_pb" "$_ph" >/dev/null 2>&1; then
  printf '{"skipped": true, "reason": "base_no_merge_base", "base": "%s"}\n' "$base" > "$out/run.meta.json"
  echo "ERROR: --base ($base) and HEAD have no merge base, so the three-dot diff (merge-base...HEAD) cannot be computed and reviewers would run on nothing. Pass a --base that shares history with HEAD; in a shallow clone, fetch more history first (git fetch --unshallow)." >&2
  exit 4
fi

# Empty-diff short-circuit: burning 5 min + tens of thousands of tokens on a
# no-op branch produces nothing real (and sometimes invites hallucinated
# findings). Reviewers also can't diff what they can't see.
# (`git diff --quiet` answers 0 for no diff and 1 for a diff. Anything higher
# is git failing, and is treated as that below, never as "has a diff".)
# ── PATH-SCOPED ROUNDS (--paths) ────────────────────────────────────────────
# A round may be restricted to a set of git pathspecs so a huge change can be
# reviewed in focused rounds (plan_rounds.sh suggests the split). Precedence:
# --paths/--path flags, then CROSS_REVIEW_PATHS, then the `paths` that
# worktree.sh start recorded in context.json (read from --out or its parent,
# i.e. a run dir). --no-paths turns the last two off: it asks for the full diff
# whatever the environment says, and in a run dir that was started with a scope
# it is refused (see ONE RUN DIR, ONE SCOPE below). Resolved ONCE here into ps_args, which is
# spliced after every `git diff <base>...HEAD` below -- the inlined <diff>, the
# whole-file block, --stat, doc_narrative_risk and the agy/codex prompts all
# read the same filtered set, so no lane can see a file another lane was told
# is out of scope.
#
# The scope the run dir was started with, if any, is read first and kept: it is
# both the default and what this dispatch is checked against further down.
_ctx_file=""; _ctx_paths=""
for _cj in "$out/context.json" "$out/../context.json"; do
  if [[ -f "$_cj" ]] && _cj_paths="$(jq -r 'if (.paths | type) == "array" and (.paths | length) > 0 then (.paths | join("\n")) else empty end' "$_cj" 2>/dev/null)" && [[ -n "$_cj_paths" ]]; then
    _ctx_file="$_cj"; _ctx_paths="$_cj_paths"
    break
  fi
done
if [[ "$no_paths" != 1 && ${#paths_raw[@]} -eq 0 && -n "${CROSS_REVIEW_PATHS:-}" ]]; then
  paths_raw=("$(cr_paths_csv "$CROSS_REVIEW_PATHS")")
fi
if [[ "$no_paths" != 1 && ${#paths_raw[@]} -eq 0 && -n "$_ctx_paths" ]]; then
  paths_raw=("$_ctx_paths")
  echo "paths: using the pathspecs recorded in $_ctx_file" >&2
fi
if [[ ${#paths_raw[@]} -gt 0 ]]; then
  # _lines, not the comma-splitting entry point: every element is already one
  # pathspec per line, and the context.json route above hands back recorded
  # pathspecs that may legitimately contain a comma.
  paths_list="$(cr_paths_normalise_lines "${paths_raw[@]}")" || exit 2
fi

# ONE RUN DIR, ONE SCOPE. A run dir that `worktree.sh start --paths A` created
# is scoped to A for good: the size and secret pre-flight covered the filtered
# diff only, and post_comment.sh and append_runlog.sh describe the whole run
# dir by the scope in its context.json. A dispatch into it with another scope
# (`--no-paths`, `--paths B`, or a CROSS_REVIEW_PATHS that differs) sent
# reviewers files nobody screened and was then recorded as a review of A. So
# it is refused here, before a reviewer is spent. The recorded list is put
# through the same normaliser when it parses, and compared as written when it
# does not (a context.json from an older copy), so the same set always matches.
if [[ -n "$_ctx_paths" ]]; then
  _ctx_list="$(cr_paths_normalise_lines "$_ctx_paths" 2>/dev/null)" \
    || _ctx_list="$(printf '%s\n' "$_ctx_paths" | sed '/^[[:space:]]*$/d' | LC_ALL=C sort -u)"
  if [[ "$_ctx_list" != "$paths_list" ]]; then
    _ctx_csv="$(printf '%s' "$_ctx_list" | tr '\n' ',' | sed 's/,$//')"
    if [[ -n "$paths_list" ]]; then
      _this_scope="the paths $(printf '%s' "$paths_list" | tr '\n' ',' | sed 's/,$//')"
    else
      _this_scope="the full diff"
    fi
    echo "ERROR: this run dir is scoped to $_ctx_csv (recorded in $_ctx_file), and this dispatch would review $_this_scope." >&2
    echo "  One run dir holds one scope: its pre-flight (size, secret paths) covered the recorded paths only, and the posted record and the run log describe the run dir by them." >&2
    echo "  For a different scope start a new run dir (worktree.sh start, with the --paths you want or none), or pass an --out that is not inside this one." >&2
    exit 2
  fi
fi

if [[ -n "$paths_list" ]]; then
  while IFS= read -r _pp; do ps_args+=("$_pp"); done <<<"$paths_list"
  ps_args=(-- "${ps_args[@]}")
  paths_hash="$(printf '%s\n' "$paths_list" | cr_paths_hash)"

  # The descendant-base trap (see worktree.sh): the diff is three-dot, so a
  # --base that is a DESCENDANT of HEAD has merge-base == HEAD and an empty
  # diff. Without this the empty-diff short-circuit below read it as "nothing
  # to review" and exited 0.
  # (No merge base at all was refused above, for every round.)
  if ! git merge-base --is-ancestor "$_pb" "$_ph" 2>/dev/null; then
    _mb="$(git merge-base "$_pb" "$_ph" 2>/dev/null || true)"
    if [[ "$_mb" == "$_ph" ]]; then
      _why="--base ($base) is a descendant of HEAD"
      if [[ "$allow_non_ancestor" == 1 ]]; then
        echo "WARN: $_why — the three-dot diff will be empty (allowed by --allow-non-ancestor-base)" >&2
      else
        printf '{"skipped": true, "reason": "base_not_ancestor", "base": "%s"}\n' "$base" > "$out/run.meta.json"
        echo "ERROR: $_why, so the three-dot diff (merge-base...HEAD) is EMPTY and reviewers would run on nothing. Pass a --base that is an ancestor of HEAD, or --allow-non-ancestor-base." >&2
        exit 4
      fi
    fi
  fi
  git diff --quiet "$base"...HEAD ${ps_args[@]+"${ps_args[@]}"}; _dq=$?
  if [[ "$_dq" -gt 1 ]]; then
    echo "ERROR: git diff failed (exit $_dq) for $base...HEAD with --paths, so there is no telling what the round would review. Not dispatching." >&2
    exit 1
  fi
  if [[ "$_dq" -eq 0 ]]; then
    if [[ "$allow_empty_paths" == 1 ]]; then
      echo "WARN: no changed files match --paths against $base (allowed by --allow-empty-paths) — skipping reviewers" >&2
      printf '{"skipped": true, "reason": "no_diff_in_paths", "base": "%s"}\n' "$base" > "$out/run.meta.json"
      exit 0
    fi
    printf '{"skipped": true, "reason": "no_diff_in_paths", "base": "%s"}\n' "$base" > "$out/run.meta.json"
    echo "ERROR: no changed files match --paths ($(printf '%s' "$paths_list" | tr '\n' ',' | sed 's/,$//')) against $base — the filtered diff is empty. Exiting non-zero rather than reviewing nothing (--allow-empty-paths to override)." >&2
    exit 4
  fi

  # The scope statement every text lane (and codex's explicit prompt) carries.
  # Tool-armed lanes may still READ any tracked file for surrounding context --
  # what is scoped is where a FINDING may land -- so the in-scope files are
  # listed by name, capped so a huge round cannot bloat the prompt.
  _scope_files="$(git -c core.quotePath=false diff --name-only "$base"...HEAD "${ps_args[@]}" 2>/dev/null)"
  _scope_n="$(printf '%s\n' "$_scope_files" | sed '/^$/d' | wc -l | tr -d ' ')"
  _scope_list="$(printf '%s\n' "$_scope_files" | sed '/^$/d' | head -60 | sed 's/^/  - /')"
  [[ "$_scope_n" -gt 60 ]] && _scope_list="$_scope_list
  - ... and $((_scope_n - 60)) more"
  paths_note="SCOPE: this is a PATH-SCOPED review round. Review ONLY changes in these paths; other files are context.
Pathspecs:
$(printf '%s\n' "$paths_list" | sed 's/^/  - /')
Changed files in scope ($_scope_n):
$_scope_list
Report findings only about changes in these paths. You may read or cite code outside them as evidence for a finding about an in-scope change, but do not report problems whose primary location is outside the scope, and do not assume the diff you were given is the whole change. If a code-context snapshot is supplied instead of the diff, apply the same rule: files in it that are not in scope are context only."
  echo "paths: round scoped to $_scope_n file(s) via $(printf '%s' "$paths_list" | tr '\n' ',' | sed 's/,$//') (hash $paths_hash)" >&2
else
  git diff --quiet "$base"...HEAD; _dq=$?
  if [[ "$_dq" -gt 1 ]]; then
    echo "ERROR: git diff failed (exit $_dq) for $base...HEAD, so there is no telling what the round would review. Not dispatching." >&2
    exit 1
  fi
  if [[ "$_dq" -eq 0 ]]; then
    printf '{"skipped": true, "reason": "no_diff_against_base", "base": "%s"}\n' "$base" > "$out/run.meta.json"
    echo "no diff against $base — skipping reviewers" >&2
    exit 0
  fi
fi

# Repeat-pass guard. A pass >= 2 that reuses the previous pass's base re-reads
# every line already reviewed (SKILL.md's re-review loop asks for the previous
# pass's HEAD instead). That rule was prose and was ignored on 29% of August's
# multi-pass rounds — 162,929 diff lines re-read. check_repeat_pass.sh makes it
# binding, and prints the base the caller should have used.
#
# Placed AFTER the empty-diff short-circuit so a no-op round neither blocks nor
# records, and BEFORE any reviewer is dispatched so nothing is spent. It fails
# OPEN by design: a missing or unreadable state record allows the round.
# WHY --subject-id EXISTS.
#
# The guard keys its state on (project, branch), and without a branch there is
# no key. It falls back to git for the branch, and in a cross-review worktree
# git has no answer: worktrees run on a DETACHED HEAD, where
# `git branch --show-current` prints nothing. So the gate never fired, --record
# wrote nothing, and (since #168) --pass-context answered 1 forever, leaving
# codex at full effort on every pass. Both the repeat-pass guard and the effort
# ladder were merged inert in the only environment cross-review actually runs
# in, and every test passed throughout because tests run on a branch.
#
# The fix is to be TOLD the identity rather than to guess it. Deliberately a
# plain string and not a read of the worktree's context.json: run_reviewers.sh
# works fine against a plain checkout today, and reaching into a worktree
# artifact would bind it to a worktree-shaped invocation to fix a worktree-
# shaped bug. The worktree flow fills this in (SKILL.md step 2); a plain
# checkout omits it and keeps the git-derived behaviour unchanged.
#
# PASS worktree.sh's --id, NOT its --ref. The id is a stable per-PR slug
# ("pr-213"), which is what the key needs: constant across the passes of one
# review, distinct between reviews. --ref is documented as "branch-or-sha" and
# is a SHA in the common flow — keying on it would mint a fresh key every pass,
# so the guard would find no prior round and never fire. That failure is
# silent and looks exactly like the bug being fixed here.
#
# A per-round ref is also the only *safe* key. Substituting a literal like
# "detached" would collide every detached review of a repo onto one key — and
# since they also share a base, the guard would start refusing unrelated PRs.
# Reasoning-effort helpers for the codex ladder. effort_rank orders the levels
# (minimal < low < medium < high < xhigh); unknown prints -1. codex_config_effort
# prints the top-level model_reasoning_effort codex itself would inherit from
# ${CODEX_HOME:-$HOME/.codex}/config.toml, or nothing when it cannot be read
# (no file, no top-level key, or a value outside the known set).
effort_rank() {
  case "$1" in minimal) echo 0 ;; low) echo 1 ;; medium) echo 2 ;; high) echo 3 ;; xhigh) echo 4 ;; *) echo -1 ;; esac
}
codex_config_effort() {
  local f="${CODEX_HOME:-$HOME/.codex}/config.toml" v
  [[ -r "$f" ]] || return 0
  # Top-level keys only: stop at the first [table] header.
  v="$(awk '/^[[:space:]]*\[/ { exit }
            /^[[:space:]]*model_reasoning_effort[[:space:]]*=/ {
              sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]*#.*$/, ""); gsub(/["'"'"'[:space:]]/, ""); print; exit }' "$f" 2>/dev/null)"
  [[ "$(effort_rank "$v")" -ge 0 ]] && printf '%s' "$v"
  return 0
}

_guard_id_args=()
[[ -n "$subject_id" ]] && _guard_id_args=(--branch "$subject_id")
# A path-scoped round is a different review from the full diff of the same
# subject (and from a round over other paths): scope the guard's state key, and
# with it the codex effort ladder's pass count, by the pathspec digest. Only
# when paths are set -- every full-diff key is unchanged.
[[ -n "$paths_hash" ]] && _guard_id_args+=(--paths-hash "$paths_hash")

_guard="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/check_repeat_pass.sh"
_base_sha="$(git rev-parse --verify --quiet "$base^{commit}" 2>/dev/null || echo "")"
_head_sha="$(git rev-parse --verify --quiet HEAD 2>/dev/null || echo "")"
if [[ -f "$_guard" && -n "$_base_sha" && -n "$_head_sha" ]]; then
  # Capture the status DIRECTLY. Inside `if ! cmd; then`, `$?` is the negated
  # result (0), not the guard's exit code — which silently turned every block
  # into a "guard returned 0 — continuing" and dispatched the round anyway.
  # Caught by the integration test in tests/test_repeat_pass_guard.sh.
  _guard_args=(${_guard_id_args[@]+"${_guard_id_args[@]}"} --base-sha "$_base_sha" --head-sha "$_head_sha")
  [[ -n "$target_ref" ]] && _guard_args+=(--target-ref "$target_ref")
  [[ "$allow_full_rereview" == 1 ]] && _guard_args+=(--allow-full-rereview)
  bash "$_guard" "${_guard_args[@]}"
  _grc=$?
  if [[ "$_grc" -ne 0 ]]; then
    # 3 = blocked. Any other non-zero is a guard malfunction (usage error,
    # unreadable state) and must NOT cost the caller a round — fail open.
    if [[ "$_grc" -eq 3 ]]; then
      printf '{"skipped": true, "reason": "repeat_pass_same_base", "base": "%s"}\n' "$base" > "$out/run.meta.json"
      exit 3
    fi
    echo "check_repeat_pass: guard returned $_grc — continuing (fail open)" >&2
  fi
  # Reasoning effort for codex, decided BEFORE the record below flips this
  # branch's answer from "first" to "repeat".
  #
  # codex's own config (${CODEX_HOME:-~/.codex}/config.toml) sets
  # model_reasoning_effort, and run_codex() never overrode it for pass 1 — so a
  # pass-3 confirmation on a 39-line incremental diff that returns a 15-byte
  # "no findings" verdict was billed at the same effort as the first full
  # review. Measured 2026-08-29, when the config said "xhigh": 1,426 review
  # runs, all at xhigh; 90 of them fell through to metered OpenRouter on
  # account_limit. The cost of a repeat pass is what took codex out of the
  # fleet for five days on 2026-08-22.
  #
  # The ladder ESCALATES ON FINDINGS (owner decision 2026-11-22). It used to
  # step DOWN by pass number (pass 2 min(high, config), pass 3+ min(medium,
  # config)) on the projection that later passes only confirm earlier verdicts.
  # The measurement says otherwise: with every pass at medium, pass 3+ found
  # 0.73 findings/run against pass 1's 0.75 (359 codex runs since 2026-09-01).
  # Later passes are still finding real problems, so effort now follows what
  # the PREVIOUS pass found, not the pass number:
  #
  #   pass 1                                   the config level (inherited)
  #   pass 2+, previous pass found Crit/High   max(high, config)
  #   pass 2+, anything else                   the config level (inherited)
  #
  # (order: minimal < low < medium < high < xhigh). At a medium config that is
  # medium, then high only after a Critical/High pass. "Anything else" includes
  # "unknown" — no findings file from the previous pass — which keeps the
  # owner's level: missing evidence never spends more.
  #
  # The previous pass's worst severity comes from, in order:
  #   --prev-severity / CROSS_REVIEW_PREV_SEVERITY   the caller knows it
  #   scripts/prior_severity.sh on the run dir the guard recorded for that pass
  #
  # INCIDENT 2026-11-14 still binds: nothing here lowers effort BELOW the
  # owner's config, and only a Critical/High finding raises it. When the config
  # cannot be read, an escalation passes high and anything else inherits.
  # --codex-effort / CROSS_REVIEW_CODEX_EFFORT pin the level absolutely.
  # The pass number is computed ONCE and shared with the gemini-pro router
  # below, so both seats agree on which pass this is.
  # Always computed, even when both seats are pinned by an override: the pass
  # is also what the meta/runlog record, and an override must not make a pass-3
  # round stamp itself pass 1. (gemini-pro, cross-review of PR #196, pass 1.)
  _pc="$(bash "$_guard" ${_guard_id_args[@]+"${_guard_id_args[@]}"} --pass-context 2>/dev/null || echo 1)"
  case "$_pc" in ''|*[!0-9]*) _pc=1 ;; esac
  codex_effort_source="config"
  if (( _pc >= 2 )); then
    if [[ -n "$prev_severity" ]]; then
      codex_prev_severity="$(printf '%s' "$prev_severity" | tr '[:upper:]' '[:lower:]')"
      codex_prev_severity_source="caller"
    else
      _prev_dir="$(bash "$_guard" ${_guard_id_args[@]+"${_guard_id_args[@]}"} --prev-run-dir 2>/dev/null || true)"
      codex_prev_severity="$(bash "$(dirname "$_guard")/prior_severity.sh" "$_prev_dir" 2>/dev/null || echo unknown)"
      codex_prev_severity_source="${_prev_dir:+run_dir}"
      codex_prev_severity_source="${codex_prev_severity_source:-none}"
    fi
    case "$codex_prev_severity" in critical|high|medium|low|none|unknown) ;; *) codex_prev_severity="unknown" ;; esac
  fi
  if [[ -n "$codex_effort" ]]; then
    codex_effort_source="override"
  elif (( _pc >= 2 )) && [[ "$codex_prev_severity" == critical || "$codex_prev_severity" == high ]]; then
    _cx_cfg="$(codex_config_effort)"
    if [[ -n "$_cx_cfg" ]] && (( $(effort_rank "$_cx_cfg") >= $(effort_rank high) )); then
      : # the config is already at or above high: inherit it
    else
      codex_effort="high"; codex_effort_source="escalated_on_findings"
    fi
  fi

  # The record is written AFTER the lanes finish, and only if a reviewer
  # actually produced a review — see the `any_ok` block at the end of this
  # script. Recording at dispatch poisoned the state when a round died (quota
  # exhaustion, timeout): the next attempt saw base=B/head-moved and was
  # refused, and the refusal told the caller to re-base onto a HEAD whose diff
  # NOBODY had reviewed, silently dropping that coverage.
fi

# An unknown --codex-effort was already dropped (with a warning) right after
# argument parsing, before the ladder could treat it as an override.
# What the codex lane will actually run at, for the meta/runlog (measure_codex_effort.sh
# reads `effort`): the pinned/ladder level, else whatever the config gives pass 1.
if [[ -z "$codex_effort" ]]; then codex_effort_source="config"
elif [[ -z "${codex_effort_source:-}" ]]; then codex_effort_source="override"; fi
codex_effort_used="${codex_effort:-$(codex_config_effort)}"
codex_pass="${_pc:-1}"

# openrouter_key: resolve the OpenRouter API key. Env var wins; the key file
# (~/.config/openrouter/key, single line, chmod 600) is the persistent home.
# Prints the key and returns 0, or returns 1 when neither source exists —
# callers use it both as a getter and as an availability probe.
openrouter_key() {
  # CROSS_REVIEW_OPENROUTER off (the default since 2026-09-07) means the lane
  # does not exist for this run, key or no key. Enforced in the KEY GETTER
  # rather than at the dispatch case because every OpenRouter path -- the
  # rotation pool, the or_fallback rescue, a hand-passed --reviewers glm --
  # goes through here, and a switch that only covered the roster would still
  # let an explicit or a fallback dispatch spend money on it.
  cr_openrouter_on || return 1
  if [[ -n "${OPENROUTER_API_KEY:-}" ]]; then
    printf '%s' "$OPENROUTER_API_KEY"
    return 0
  fi
  local f="$HOME/.config/openrouter/key"
  if [[ -s "$f" ]]; then
    tr -d '[:space:]' <"$f"
    return 0
  fi
  return 1
}

# moonshot_key: same getter/probe contract as openrouter_key, for the direct
# Moonshot platform API (the kimi27 rotation seat and the kimi baseline share
# this billing rail). Env var wins; ~/.config/moonshot/key (single line,
# chmod 600) is the persistent home.
moonshot_key() {
  if [[ -n "${MOONSHOT_API_KEY:-}" ]]; then
    printf '%s' "$MOONSHOT_API_KEY"
    return 0
  fi
  local f="$HOME/.config/moonshot/key"
  if [[ -s "$f" ]]; then
    tr -d '[:space:]' <"$f"
    return 0
  fi
  return 1
}

# zai_key: same getter/probe contract again, for the Z.ai Coding Plan lane that
# serves the glm-coding baseline. $ZAI_API_KEY (or $Z_AI_API_KEY, which is what
# Z.ai's own docs print) wins; ~/.config/zai/key (single line, chmod 600) is the
# persistent home. Deliberately NOT gated on CROSS_REVIEW_OPENROUTER: this lane
# talks to Z.ai directly, and killing OpenRouter must not kill the baseline.
zai_key() {
  if [[ -n "${ZAI_API_KEY:-}" ]]; then
    printf '%s' "$ZAI_API_KEY"
    return 0
  fi
  if [[ -n "${Z_AI_API_KEY:-}" ]]; then
    printf '%s' "$Z_AI_API_KEY"
    return 0
  fi
  local f="$HOME/.config/zai/key"
  if [[ -s "$f" ]]; then
    tr -d '[:space:]' <"$f"
    return 0
  fi
  return 1
}

# seat_can_start <reviewer>: would the dispatch loop launch this seat? Mirrors that
# loop's own checks; keep the two in step. Not asked about gemini-pro itself.
seat_can_start() {
  case "$1" in
    codex|kimi) command -v "$1" >/dev/null 2>&1 ;;
    glm-coding) command -v curl >/dev/null 2>&1 && zai_key >/dev/null 2>&1 ;;
    kimi27|kimi3) command -v curl >/dev/null 2>&1 && moonshot_key >/dev/null 2>&1 ;;
    glm|deepseek|mimo|minimax|qwen|devstral|laguna|kat|north|nemotron|spark|seed|grok|longcat|inkling)
      command -v curl >/dev/null 2>&1 && openrouter_key >/dev/null 2>&1 ;;
    *) echo "run_reviewers: seat_can_start does not know '$1'; not counting it" >&2; return 1 ;;
  esac
}

# gemini-pro ROUTER: picks the agy model AND its level for this round.
#
# The DATA lives in the profile (`routes`: "<model>:<level>" -> exact `agy
# models` display name; `router`: thresholds and which route each rule picks);
# model names are kept out of this script. Inputs are the pass number (the same
# ${_pc} the codex ladder just used; 1 when no pass context exists) and the diff
# size in lines. The table is a STARTING GUESS to be measured, not a result:
# scripts/measure_gemini_route.sh --if-due raises a banner when the review date
# in `router.review_due` passes.
#
#   pass 1, diff >= router.small_diff_lines   router.pass1        (neon:xhigh, trial)
#   pass 1, diff <  router.small_diff_lines   router.pass1_small  (hydrogen:xhigh)
#   pass 1, size unknown                      router.pass1
#   pass 2                                    router.pass2        (hydrogen:high)
#   pass 3+                                   router.pass3_plus   (skip)
#
# pass3_plus is a route like the others, or the word "skip" (owner, 2026-12-24):
# the seat sits the round out. Of 139 pass-3+ laps since 2026-12-08, 106 hit the
# shared Google quota and 9 finished, and those laps spent quota that passes 1
# and 2 then lacked. The skip is said on stderr and leaves no gemini-pro meta,
# so no ledger row reads as a review or a failure. Two things keep the seat, on
# the pass-2 route: fewer than two OTHER seats that can start (a name with no key
# or CLI does not count), or a pinned --gemini-pro-route, which runs as pinned.
#
# If a later pass is ever routed again, medium is the floor: nothing measured
# says a confirmation pass at `low` still catches regressions.
#
# WHY Neon takes the big first look, for now: Argon took it until agy stopped
# listing it (2026-12-04, #251), then Hydrogen. Gemini 4 Neon, listed
# 2026-11-18 and described as a fast, mid-priced model built for coding and
# agentic work, is on trial at XHigh until the 2027-01-07 review (#253). The
# other passes stay on Hydrogen, so measure_gemini_route.sh can compare
# neon:xhigh with hydrogen:xhigh on ok runs.
#
# WHY the level rides in the --model display name and NEVER in agy's --effort:
# probed 2026-11-14 on agy 1.5.9, `--model "Gemini 4 Hydrogen (Low)" --effort
# high` exits with "--effort is not supported for model ..." (and a bare
# "Gemini 4 Hydrogen" is refused the same way). The two are conflicting, not
# redundant; the display name is the only dial.
#
# An unknown --gemini-pro-route is ignored with a warning and the seat stays on
# the profile's `.model` (the pass-1 default): a typo must not silently change
# what a round costs. Fail closed against the profile's `routes` keys.
gemini_pro_route_reason=""
gemini_pro_diff_lines=""
gemini_pro_pass="${_pc:-1}"
case "$gemini_pro_pass" in ''|*[!0-9]*) gemini_pro_pass=1 ;; esac
(( gemini_pro_pass < 1 )) && gemini_pro_pass=1
# Diff size, measured the same way whether the route is pinned or routed and
# on every pass, so measure_gemini_route.sh can band runs in one unit and
# decide pass-1 eligibility from the logged round, not pass_context (#256, #257).
# A failed `git diff` must read as "size unknown" (-> router.pass1), not as
# 0 lines (-> pass1_small): `| wc -l` would print 0 and hide the failure.
# (gemini-pro, #196 pass 3.)
# ps_args: on a --paths round, size the diff the seat is sent, not the
# whole branch.
# Only when gemini-pro is in the round (a codex-only pass needs no count), and
# streamed with --no-ext-diff --no-textconv --submodule=short so no external
# diff driver or textconv helper runs or holds the round, nested submodule
# diffs included (#257 passes 2-3).
if [[ ",${reviewers//[[:space:]]/}," == *,gemini-pro,* ]]; then
  gemini_pro_diff_lines="$(git diff --no-ext-diff --no-textconv --submodule=short "$base"...HEAD ${ps_args[@]+"${ps_args[@]}"} 2>/dev/null | wc -l; exit "${PIPESTATUS[0]}")" \
    || gemini_pro_diff_lines=""
  gemini_pro_diff_lines="${gemini_pro_diff_lines//[[:space:]]/}"
  case "$gemini_pro_diff_lines" in ''|*[!0-9]*) gemini_pro_diff_lines="" ;; esac
fi
if [[ -n "$gemini_pro_route" ]]; then
  gemini_pro_route="$(printf '%s' "$gemini_pro_route" | tr '[:upper:]' '[:lower:]')"
  if [[ -n "$(profile_map_get gemini-pro routes "$gemini_pro_route")" ]]; then
    gemini_pro_route_reason="override"
  else
    echo "run_reviewers: ignoring unknown --gemini-pro-route '$gemini_pro_route' (allowed: $(jq -r '.["gemini-pro"].routes // {} | keys | join(", ")' "$profile_file" 2>/dev/null))" >&2
    gemini_pro_route="" ; gemini_pro_route_reason="default(bad_override)"
    # Stay on .model (a typo must not move the round onto the pass rule), but
    # as the route that names it, so the availability check below still runs:
    # otherwise an unlisted default is dispatched unchecked (#255 pass 1).
    gemini_pro_route="$(jq -r --arg m "$(profile_path gemini-pro '.model')" \
      '.["gemini-pro"].routes // {} | to_entries[] | select(.value == $m) | .key' "$profile_file" 2>/dev/null | head -1)"
  fi
elif [[ -n "$(profile_path gemini-pro '.router.pass1')" ]]; then
  if (( gemini_pro_pass >= 3 )); then
    gemini_pro_route="$(profile_path gemini-pro '.router.pass3_plus')"; gemini_pro_route_reason="pass3_plus(pass=$gemini_pro_pass)"
    if [[ "$gemini_pro_route" == skip && ",${reviewers//[[:space:]]/}," != *,gemini-pro,* ]]; then
      gemini_pro_route=""   # not in this round: nothing to decide, roster untouched
    elif [[ "$gemini_pro_route" == skip ]]; then
      # Decided here, before the model probe below, so a seat that sits out
      # costs nothing. Counted over the distinct names, trimmed at the ends only,
      # as dispatch reads them: a misspelled name must still reach its check.
      _gp_others=0; _gp_rest=""
      while IFS= read -r _gp_r; do
        [[ -z "$_gp_r" || "$_gp_r" == gemini-pro ]] && continue
        _gp_rest="$_gp_rest,$_gp_r"
        seat_can_start "$_gp_r" && _gp_others=$((_gp_others + 1))
      done < <(printf '%s\n' "$reviewers" | tr ',' '\n' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' | awk '!seen[$0]++')
      if (( _gp_others >= 2 )); then
        echo "run_reviewers: gemini-pro sits out pass $gemini_pro_pass (router.pass3_plus is skip; pin --gemini-pro-route to run it)" >&2
        reviewers="${_gp_rest#,}"
        gemini_pro_route=""
      else
        echo "run_reviewers: gemini-pro stays for pass $gemini_pro_pass: only $_gp_others other seat(s) can start" >&2
        gemini_pro_route="$(profile_path gemini-pro '.router.pass2')"
        gemini_pro_route_reason="pass3_plus_kept(pass=$gemini_pro_pass)"
      fi
      unset _gp_others _gp_rest _gp_r
    fi
  elif (( gemini_pro_pass == 2 )); then
    gemini_pro_route="$(profile_path gemini-pro '.router.pass2')"; gemini_pro_route_reason="pass2"
  else
    _gp_small="$(profile_path gemini-pro '.router.small_diff_lines')"
    case "$_gp_small" in ''|*[!0-9]*) _gp_small=0 ;; esac
    if [[ -n "$gemini_pro_diff_lines" ]] && (( gemini_pro_diff_lines < _gp_small )); then
      gemini_pro_route="$(profile_path gemini-pro '.router.pass1_small')"
      gemini_pro_route_reason="pass1_small(lines=$gemini_pro_diff_lines<$_gp_small)"
    else
      gemini_pro_route="$(profile_path gemini-pro '.router.pass1')"
      gemini_pro_route_reason="pass1(lines=${gemini_pro_diff_lines:-unknown})"
    fi
  fi
fi
# AVAILABILITY of the route that will actually run. detect_reviewers.sh /
# select_roster.sh admit gemini-pro when ANY routed model is listed by
# `agy models`; with only Hydrogen listed the router could still pick argon:high
# and dispatch an unavailable model. When the cached model list is present and
# the picked model is not in it, move to the first LISTED route among the
# router's own picks (all >= medium; never a low route), else warn loudly and
# keep the pick (agy then fails visibly). No cache = unknown = proceed.
if [[ -n "$gemini_pro_route" && ",${reviewers//[[:space:]]/}," == *,gemini-pro,* ]]; then
  _gp_cache="${CROSS_REVIEW_AGY_MODELS_CACHE:-$HOME/.cross-review/cache/agy_models.txt}"
  _gp_pick="$(profile_map_get gemini-pro routes "$gemini_pro_route")"
  # A cache older than the selector's 6h TTL is not authoritative (an explicit
  # --reviewers run bypasses select_roster.sh, which is what refreshes it):
  # treat it as unknown rather than rerouting off a stale list.
  # A missing or stale cache is refreshed with the same bounded probe
  # select_roster.sh uses (15s, SIGKILL 5s later: agy can hang for minutes
  # on a quota wall and ignores SIGTERM), so an explicit --reviewers run does
  # not dispatch an unlisted trial model unchecked (#255 pass 2). No timeout
  # binary, or a failed probe: unknown, proceed as before.
  # A probe that failed in the last 10 minutes (here or in select_roster.sh,
  # which leaves the same marker) is not repeated: on a quota hang each try
  # costs up to 20s before any reviewer starts (#255 pass 3).
  if [[ ! -s "$_gp_cache" || -n "$(find "$_gp_cache" -mmin +360 2>/dev/null)" ]] && command -v agy >/dev/null 2>&1 \
     && [[ -z "$(find "$_gp_cache.probe_failed" -mmin -10 2>/dev/null)" ]]; then
    _gp_tb=""
    for _gp_t in timeout gtimeout /opt/homebrew/bin/gtimeout /usr/local/bin/gtimeout; do
      command -v "$_gp_t" >/dev/null 2>&1 && { _gp_tb="$_gp_t"; break; }
    done
    if [[ -n "$_gp_tb" ]] && mkdir -p "$(dirname "$_gp_cache")" 2>/dev/null; then
      if "$_gp_tb" -k 5 15 agy models >"$_gp_cache.tmp.$$" 2>/dev/null && [[ -s "$_gp_cache.tmp.$$" ]]; then
        mv "$_gp_cache.tmp.$$" "$_gp_cache"; rm -f "$_gp_cache.probe_failed" 2>/dev/null || true
      else
        rm -f "$_gp_cache.tmp.$$"; { : >"$_gp_cache.probe_failed"; } 2>/dev/null || true
      fi
    fi
  fi
  [[ -n "$(find "$_gp_cache" -mmin +360 2>/dev/null)" ]] && _gp_cache=""
  if [[ -s "$_gp_cache" && -n "$_gp_pick" ]] && ! agy_model_listed "$_gp_cache" "$_gp_pick"; then
    _gp_alt=""
    # Same model family first (a missing Hydrogen tier must not pull a
    # confirmation pass onto a trial model, #255 pass 1), then any router pick.
    for _gp_fam in "${gemini_pro_route%%:*}" ""; do
      for _gp_k in pass1 pass1_small pass2 pass3_plus; do
        _gp_r="$(profile_path gemini-pro ".router.$_gp_k")"
        [[ -n "$_gp_r" ]] || continue
        [[ -z "$_gp_fam" || "${_gp_r%%:*}" == "$_gp_fam" ]] || continue
        _gp_n="$(profile_map_get gemini-pro routes "$_gp_r")"
        if [[ -n "$_gp_n" ]] && agy_model_listed "$_gp_cache" "$_gp_n"; then _gp_alt="$_gp_r"; break 2; fi
      done
    done
    if [[ -n "$_gp_alt" ]]; then
      echo "run_reviewers: gemini-pro route '$gemini_pro_route' ($_gp_pick) is not in \`agy models\`; using listed route '$_gp_alt'" >&2
      gemini_pro_route="$_gp_alt"; gemini_pro_route_reason="${gemini_pro_route_reason}+unlisted_fallback"
    else
      echo "run_reviewers: WARNING gemini-pro route '$gemini_pro_route' ($_gp_pick) is not in \`agy models\` and no router route is listed; dispatching anyway (agy will refuse it, or on old versions silently serve its default model)" >&2
      gemini_pro_route_reason="${gemini_pro_route_reason}+unlisted_no_alternative"
    fi
  fi
  unset _gp_cache _gp_pick _gp_alt _gp_k _gp_r _gp_n _gp_fam _gp_tb _gp_t
fi
gemini_pro_route_used=""
if [[ -n "$gemini_pro_route" ]]; then
  _gp_m="$(profile_map_get gemini-pro routes "$gemini_pro_route")"
  if [[ -n "$_gp_m" ]]; then
    gemini_pro_model="$_gp_m"
    gemini_pro_route_used="$gemini_pro_route"
    # Optional per-route timeout (profile `route_timeout_s`), below an explicit
    # --timeout-gemini-pro / --timeout. No route needs one yet: the 2026-11-14
    # smoke probe (a one-word prompt) says nothing about review-sized latency.
    _gp_rt="$(profile_map_get gemini-pro route_timeout_s "$gemini_pro_route")"
    case "$_gp_rt" in ''|*[!0-9]*) ;; *) [[ -z "${timeout_gemini_pro:-}" && -z "${timeout_s:-}" ]] && gemini_pro_timeout="$_gp_rt" ;; esac
  else
    echo "run_reviewers: gemini-pro router picked '$gemini_pro_route' but the profile has no such route — using .model" >&2
    gemini_pro_route_reason="default(route_missing:$gemini_pro_route)"
  fi
fi
[[ -z "$gemini_pro_route_used" && -z "$gemini_pro_route_reason" ]] && gemini_pro_route_reason="default(no_router)"

# Whole-file context for the text-only lanes (--context-mode files). Built
# ONCE here, before dispatch, because every text-only seat gets the identical
# block and the lanes run as parallel background jobs. Lanes `cat` the file;
# the sidecar meta tells them (and the runlog) how much was embedded.
#
#   <out>/context.files.txt        — the block, or absent in --context-mode diff
#   <out>/context.files.meta.json  — {included, omitted, bytes, budget_bytes,
#                                     omitted_paths}
#
# Ordering is by churn (numstat added+deleted, descending) so when the budget
# bites it drops the file the diff touched least. A file that does not fit in
# what is left of the budget is skipped, not truncated — half a file invites
# the same out-of-hunk inference this block exists to remove, and the prompt
# names every omitted path so the reviewer knows the boundary of its view.
context_files_path=""
context_files_included=0
context_files_omitted=0
if [[ "$context_mode" == "files" ]]; then
  context_files_path="$out/context.files.txt"
  : >"$context_files_path"
  _ctx_used=0
  _ctx_omitted_json='[]'
  # numstat: "<added>\t<deleted>\t<path>"; binaries show "-\t-". Renames
  # print "old => new" braces in the path column, so resolve names from
  # --name-only (rename-clean: it prints the post-change path) and use
  # numstat only for the churn key.
  # core.quotePath=false: git otherwise octal-escapes and double-quotes any
  # path with non-ASCII bytes, `git show HEAD:"\303\274.txt"` then fails and
  # the file would vanish from the block as neither included nor omitted
  # (codex, PR #71 pass 1).
  # -z: git ALWAYS C-quotes a path containing `"` or a control character,
  # whatever core.quotePath says, and a quoted name cannot be `git show`n.
  # NUL-delimited output is never quoted; NUL→LF keeps the rest of this loop
  # line-based (a path containing a newline is the one shape not supported).
  _ctx_paths="$(git -c core.quotePath=false diff -z --name-only --diff-filter=d "$base"...HEAD ${ps_args[@]+"${ps_args[@]}"} 2>/dev/null | tr '\0' '\n' || true)"
  _ctx_order="$(git -c core.quotePath=false diff --numstat "$base"...HEAD ${ps_args[@]+"${ps_args[@]}"} 2>/dev/null \
    | awk -F'\t' '$1 != "-" { print ($1 + $2) "\t" $3 }' | sort -t $'\t' -k1,1nr | cut -f2- || true)"
  # Walk churn order first, then anything --name-only knows that numstat did
  # not surface in a resolvable form (renames); a path is embedded once.
  _ctx_seen=$'\n'
  while IFS= read -r _p; do
    [[ -n "$_p" ]] || continue
    # numstat renders renames as "a/{old => new}.ext" or "old => new"; the
    # --name-only pass below embeds those under their real post-change path.
    [[ "$_p" == *" => "* ]] && continue
    printf '%s' "$_ctx_paths" | grep -qxF -- "$_p" || continue
    [[ "$_ctx_seen" == *$'\n'"$_p"$'\n'* ]] && continue
    _ctx_seen+="$_p"$'\n'
    # Size first, from the object header, BEFORE reading the blob: a
    # generated bundle that is going to be omitted anyway must not be pulled
    # into a shell variable first (kimi, PR #71 pass 1). The budget charges
    # the whole serialized entry — path attribute, tags, newlines — not just
    # the blob, so many tiny files cannot overrun the advertised cap
    # (codex + kimi, PR #71 pass 1).
    _ctx_size="$(git cat-file -s "HEAD:$_p" 2>/dev/null)" || {
      echo "context: cannot read HEAD:$_p — skipped" >&2
      continue
    }
    # Binary guard: numstat filters "-\t-" out of the churn order, but the
    # --name-only pass has no such filter, and a text-looking file can still
    # carry NULs (fixtures, minified bundles). Compare byte counts with and
    # without NULs on the raw blob — $(...) would already have dropped them,
    # so the check has to run on the stream, not on the variable. It streams
    # (never lands in a variable) and runs BEFORE the budget check, so a
    # binary is never reported as "omitted by the budget".
    if [[ "$_ctx_size" != "$(git show "HEAD:$_p" 2>/dev/null | tr -d '\000' | wc -c | tr -d ' ')" ]]; then
      continue
    fi
    # Attribute escaping covers & " < > — a filename may legally contain
    # '<', and an unescaped '</files>' IN THE PATH would reproduce the outer
    # fence (codex + kimi, PR #71 pass 2).
    # bash >= 5.2 enables `patsub_replacement`, under which a bare `&` in a
    # ${x//pat/rep} replacement expands to the MATCHED text — "&quot;" would
    # become "\"quot;" and the escape would silently not happen on the ubuntu
    # CI runner while passing on macOS bash 3.2 (codex, PR #71 pass 3). Turn
    # it off for this scope; the shopt is unknown (and harmless) on older bash.
    shopt -u patsub_replacement 2>/dev/null || true
    _ctx_path_attr="${_p//&/&amp;}"; _ctx_path_attr="${_ctx_path_attr//\"/&quot;}"
    _ctx_path_attr="${_ctx_path_attr//</&lt;}";  _ctx_path_attr="${_ctx_path_attr//>/&gt;}"
    # Pre-read check is a LOWER bound (blob bytes + wrapper bytes, path
    # measured in bytes not locale characters); the binding check is on the
    # serialized entry below, because defusing can add bytes
    # (codex + kimi + seed, PR #71 pass 2).
    _ctx_overhead=$(( $(printf '%s' "$_ctx_path_attr" | wc -c | tr -d ' ') + 24 ))   # <file path="">\n … \n</file>\n
    if [[ $(( _ctx_used + _ctx_size + _ctx_overhead )) -gt "$context_budget_bytes" ]]; then
      context_files_omitted=$((context_files_omitted + 1))
      _ctx_omitted_json="$(printf '%s' "$_ctx_omitted_json" | jq -c --arg p "$_p" '. + [$p]' 2>/dev/null || printf '%s' "$_ctx_omitted_json")"
      continue
    fi
    _ctx_blob="$(git show "HEAD:$_p" 2>/dev/null)" || continue
    # Defuse BOTH closing tags inside untrusted file content — </file> ends
    # one entry, </files> ends the whole block — same prompt-injection guard
    # as </diff> and </snapshot> (codex + kimi, PR #71 pass 1).
    # The replacement side is NOT escaped: bash 3.2 (macOS /bin/bash) keeps
    # a literal backslash from `< \/file>`, rendering `< \/file>` — still
    # defused, but test_file_context's expectations then depend on which
    # bash is first on PATH (2 fails on 3.2, green on brew bash 5). Same for
    # the </diff> and </snapshot> sites below.
    _ctx_blob="${_ctx_blob//<\/file>/< /file>}"
    _ctx_blob="${_ctx_blob//<\/files>/< /files>}"
    # $(...) strips the trailing newline the format string adds; write it
    # back with exactly one — no blank line between entries (kimi, pass 2).
    _ctx_entry="$(printf '<file path="%s">\n%s\n</file>' "$_ctx_path_attr" "$_ctx_blob")"$'\n'
    _ctx_entry_len="$(printf '%s' "$_ctx_entry" | wc -c | tr -d ' ')"
    if [[ $(( _ctx_used + _ctx_entry_len )) -gt "$context_budget_bytes" ]]; then
      context_files_omitted=$((context_files_omitted + 1))
      _ctx_omitted_json="$(printf '%s' "$_ctx_omitted_json" | jq -c --arg p "$_p" '. + [$p]' 2>/dev/null || printf '%s' "$_ctx_omitted_json")"
      continue
    fi
    printf '%s' "$_ctx_entry" >>"$context_files_path"
    _ctx_used=$(( _ctx_used + _ctx_entry_len ))
    context_files_included=$((context_files_included + 1))
  done <<<"$_ctx_order"$'\n'"$_ctx_paths"
  if [[ "$context_files_omitted" -gt 0 ]]; then
    echo "context: embedded $context_files_included changed file(s) whole (${_ctx_used}B); $context_files_omitted omitted by the ${context_budget_bytes}B budget (CROSS_REVIEW_CONTEXT_BUDGET_BYTES)" >&2
  fi
  printf '{"included": %d, "omitted": %d, "bytes": %d, "budget_bytes": %d, "omitted_paths": %s}\n' \
    "$context_files_included" "$context_files_omitted" "$_ctx_used" "$context_budget_bytes" "$_ctx_omitted_json" \
    >"$out/context.files.meta.json"
fi

# context_files_block — prints the prompt section a text-only lane appends
# after its <diff>: the whole-file block plus the list of files the budget
# left out. Empty in --context-mode diff. Callers must NOT use this when a
# --snapshot-dir file replaced the diff (a snapshot is its own context).
context_files_block() {
  [[ "$context_mode" == "files" && -n "$context_files_path" ]] || return 0
  local omitted_note=""
  if [[ "$context_files_omitted" -gt 0 ]]; then
    omitted_note="
Omitted by the size budget (you can NOT see these files whole — do not assert anything about their contents beyond their diff hunks): $(jq -r '.omitted_paths | join(", ")' "$out/context.files.meta.json" 2>/dev/null)"
  fi
  if [[ "$context_files_included" -eq 0 ]]; then
    [[ -n "$omitted_note" ]] && printf '%s\n' "$omitted_note"
    return 0
  fi
  printf '%s\n' "
Whole-file contents (post-change) of the files this diff touches, so you can check each hunk against the code AROUND it — the enclosing function, its callers in the same file, the imports, the existing guards. Before reporting anything that depends on code outside a hunk (an unhandled case, a missing check, a portability claim, \"this breaks the tests\"), find the evidence for it in these files; if the surrounding code already handles it, do not report it. Deleted files and binaries are not included.${omitted_note}
<files>
$(cat "$context_files_path")
</files>"
}

# Timeout shim: macOS has no `timeout` by default. `gtimeout` ships with
# coreutils (brew install coreutils). Pick whichever is on PATH — and when
# PATH doesn't have it, probe the standard homebrew install locations before
# giving up: background/cron shells often run with a PATH that lacks
# /opt/homebrew/bin, and on 2026-07-01 that silently ran EVERY reviewer
# unbounded (kimi went 42min against a 600s budget; only the never-read
# warning below knew why).
TIMEOUT_BIN=""
if command -v timeout >/dev/null 2>&1; then
  TIMEOUT_BIN="timeout"
elif command -v gtimeout >/dev/null 2>&1; then
  TIMEOUT_BIN="gtimeout"
else
  for _tb in /opt/homebrew/bin/gtimeout /usr/local/bin/gtimeout /opt/homebrew/bin/timeout /usr/local/bin/timeout; do
    [[ -x "$_tb" ]] && { TIMEOUT_BIN="$_tb"; break; }
  done
fi
# Fixture-test override: force the bash-watchdog fallback path even on
# machines that have coreutils. Production callers never set it.
[[ "${CROSS_REVIEW_FORCE_NO_TIMEOUT_BIN:-}" == "1" ]] && TIMEOUT_BIN=""

if [[ -z "$TIMEOUT_BIN" ]]; then
  echo "warning: neither 'timeout' nor 'gtimeout' is available (checked PATH + homebrew paths) — falling back to a bash watchdog for the ${timeout_s_default}s cutoff. Install coreutils (brew install coreutils) for the real thing." >&2
fi

run_with_timeout() {
  # Usage: run_with_timeout <secs> <cmd...>
  # Runs cmd with timeout if available; otherwise just exec.
  # -k 10: several reviewer CLIs (agy observed; wedged node CLIs generally)
  # ignore SIGTERM — without KILL escalation a wedged reviewer hangs the
  # subshell forever and the round never closes.
  local secs="$1"; shift
  if [[ -n "$TIMEOUT_BIN" ]]; then
    "$TIMEOUT_BIN" -k 10 "$secs" "$@"
    return
  fi
  # No coreutils: bash-watchdog fallback so a reviewer can never run
  # unbounded (issue #7 — a stalled auth prompt in a headless environment
  # used to hang the round forever and burn API budget). TERM at the
  # deadline, KILL 10s later, exit codes mapped to coreutils semantics
  # (124 timeout, 137 KILL escalation) so meta.timed_out and the retry
  # policy behave identically on both paths.
  # Job control (set -m) puts each background job in its own process group so
  # the watchdog can signal the whole reviewer process TREE, not just the
  # top-level PID — GNU timeout signals the child's group the same way, and
  # without this a reviewer's child process would survive the "timeout" and
  # keep burning CPU/API budget (codex P2, PR #21 pass 1).
  local had_m=0; [[ $- == *m* ]] && had_m=1
  set -m
  "$@" &
  local cmd_pid=$!
  ( sleep "$secs" && kill -TERM -- "-$cmd_pid" 2>/dev/null
    sleep 10 && kill -KILL -- "-$cmd_pid" 2>/dev/null ) &
  local wd_pid=$!
  [[ $had_m -eq 0 ]] && set +m
  local rc=0
  wait "$cmd_pid" 2>/dev/null || rc=$?
  if kill -0 "$wd_pid" 2>/dev/null; then
    # Command beat the deadline — group-kill the watchdog so its in-flight
    # `sleep $secs` dies with it instead of lingering (kimi, PR #21 pass 1).
    kill -TERM -- "-$wd_pid" 2>/dev/null || true
    wait "$wd_pid" 2>/dev/null || true
  fi
  # 128+SIGTERM → coreutils timeout exit. 137 (KILL escalation) passes
  # through UNMAPPED on purpose: coreutils `timeout -k` also exits 137 in
  # that case and every meta call-site classifies `124 || 137` as timed_out —
  # a convergent laguna+qwen "map 137→124" finding on pass 1 was falsified
  # against the call sites (see feedback_convergent_not_correct).
  [[ $rc -eq 143 ]] && rc=124
  return "$rc"
}

# retry_reviewer: run a reviewer function once, retry once on nonzero exit
# with a jittered 5-15s backoff. Applied only to antigravity/gemini-pro/kimi,
# which get flaky under concurrent or quick-succession runs (rate limits,
# auth handshake races). Codex has been reliable — don't wrap it.
#
# Timeout (rc=124, the convention used by both `timeout` and `gtimeout`) is
# explicitly NOT retried. A reviewer that just used its full budget of
# reasoning tokens will use the same budget on attempt 2 and time out again,
# which only doubles the cost. PR #1985 postmortem caught this — the cure
# for "needs more time" is a longer per-reviewer timeout, not a retry. True
# transient failures (rc=1, network errors) still retry.
#
# Exports CROSS_REVIEW_ATTEMPT so the reviewer fn can include it in its
# meta output. An exported env var (vs. bash dynamic scoping on a `local`)
# survives callees that declare their own `local attempt`, which is a
# reasonable future refactor that would otherwise silently break the
# retry telemetry.
# --- first-party OpenRouter fallback (policy revised 2026-08-22, per Gabriel) --
#
# The 2026-07-01 policy was: first-party lanes (codex, the agy laps, kimi) NEVER
# fall back to OpenRouter; a failed lap drops out and rotation covers the gap.
# What that policy was protecting, per its own note, was HONESTY OF THE RECORD
# and the leaderboard's ability to notice a lane was sick -- not a technical
# constraint. Both survive here, because the fallback is recorded rather than
# silent.
#
# What forced the revision: on 2026-08-22 a review round lost BOTH baselines at
# once -- codex to an OpenAI usage cap (5 days to reset) and kimi to a suspended
# Moonshot balance, which simultaneously killed kimi27 and kimi3 since all three
# bill against the same account. Four seats, two accounts, no reviewers. The
# round produced no baseline coverage at all and there was nothing to be done
# about it for days.
#
# Three properties this MUST preserve, or it recreates the problem the old
# policy prevented:
#   1. The provider does NOT change. codex-via-OpenRouter is still OpenAI, and
#      must never count as a second independent vote next to anything OpenAI.
#      Nothing here touches `.provider`.
#   2. The record says it happened. meta.json carries a `fallback` object, a
#      warning file lands next to it, and stderr says so every single time.
#      "Warn each time" is only a guarantee if it outlives the terminal.
#   3. The PRIMARY lane's failure is preserved, not overwritten. Its artifacts
#      move to <slug>.primary-failed.* so the next round can still see that the
#      real lane is sick. Otherwise a permanently-broken lane looks healthy
#      forever because the fallback keeps answering -- exactly the blindness the
#      2026-07-01 policy existed to prevent.
#
# Opt-in per seat, in reviewer_profiles.json:
#     "or_fallback": { "enabled": true, "model": "openai/gpt-6.2-sol" }
# Per-seat and not global on purpose: a fallback moves the diff onto a US
# router that the direct lane did not involve. That is a fine trade for this
# repo and possibly not for someone else's, so it is a visible decision made
# where model ids already live.
maybe_or_fallback() {
  # $1 = reviewer name, $2 = final rc. Echoes the new rc on stdout.
  local name="$1" rc="$2"
  local enabled fb_model reason
  # The or_fallback rescue lane IS the OpenRouter implementation, so the kill
  # switch covers it too. Checked before the profile is even read: a profile
  # that still says or_fallback.enabled=true is not a request to spend on a
  # disabled provider, it is the seat's standing config for when the lane is on.
  if ! cr_openrouter_on; then echo "$rc"; return; fi
  enabled="$(profile_path "$name" '.or_fallback.enabled')"
  fb_model="$(profile_path "$name" '.or_fallback.model')"
  # A routed seat (gemini-pro) falls back to the OpenRouter slug of the model the
  # router actually picked, so "same model over OpenRouter" holds whichever
  # family ran. `or_fallback.route_models` maps the route's model prefix
  # (argon|hydrogen) to a slug; absent -> the plain `.model` above.
  if [[ -n "${gemini_pro_route_used:-}" && "$name" == "gemini-pro" ]]; then
    _fb_rm="$(jq -r --arg r "$name" --arg k "${gemini_pro_route_used%%:*}" '(.[$r].or_fallback.route_models[$k] // empty)' "$profile_file" 2>/dev/null)"
    [[ -n "$_fb_rm" ]] && fb_model="$_fb_rm"
  fi
  [[ "$enabled" == "true" && -n "$fb_model" ]] || { echo "$rc"; return; }
  reason="$(bash "$script_dir/fallback_eligible.sh" --name "$name" --rc "$rc" --out "$out")" \
    || { echo "$rc"; return; }
  [[ -n "$reason" ]] || { echo "$rc"; return; }

  local warn="$name: PRIMARY LANE FAILED ($reason) — falling back to OpenRouter ($fb_model). THE PRIMARY PROVIDER NEEDS ATTENTION; this is not a healthy round for $name."
  echo "WARN: $warn" >&2
  printf '%s\n' "$warn" >"$out/$name.fallback.warning"

  # Preserve the primary failure. Without this the fallback's own meta would
  # overwrite the evidence that the real lane is down.
  local ext moved=()
  for ext in stdout stderr meta.json agy.log; do
    if [[ -f "$out/$name.$ext" ]]; then
      mv -f "$out/$name.$ext" "$out/$name.primary-failed.$ext"
      moved+=("$ext")
    fi
  done

  local tvar="${name//-/_}_timeout"
  local tmo="${!tvar:-$timeout_s_default}"
  run_openrouter_reviewer "$name" "$fb_model" "$tmo"
  local frc=$?

  # If the fallback bailed before writing anything (no OpenRouter key, no model),
  # the primary's artifacts have already been moved aside -- so its failure_kind
  # telemetry would be lost and a quota/panic lane would degrade to a generic
  # "failed" with no reason. Put them back and report the ORIGINAL failure.
  # (glm, PR #66.)
  if [[ ! -f "$out/$name.meta.json" ]]; then
    for ext in "${moved[@]}"; do
      [[ -f "$out/$name.primary-failed.$ext" ]] && mv -f "$out/$name.primary-failed.$ext" "$out/$name.$ext"
    done
    echo "WARN: $name: fallback could not run (rc=$frc) — primary failure preserved, lane drops out" >&2
    # A vacuous rc=0 that was eligible but could not be rescued must not
    # read as "ok" — not to the caller, and not in the restored meta.json that
    # append_runlog.sh scores from: the lane reviewed nothing (cross-review
    # pass 2 of #113).
    if [[ "$rc" -eq 0 ]]; then
      local drop_rc="${frc:-5}"
      [[ "$drop_rc" -ne 0 ]] || drop_rc=5
      if [[ -f "$out/$name.meta.json" ]] && command -v jq >/dev/null 2>&1; then
        local stamped
        stamped="$(jq --argjson ec "$drop_rc" --arg r "$reason" \
          '. + {exit_code: $ec, failure_kind: (.failure_kind // "vacuous_success"), fallback: {used: false, reason: $r, warning: "fallback could not run"}}' \
          "$out/$name.meta.json" 2>/dev/null)" && [[ -n "$stamped" ]] && printf '%s\n' "$stamped" >"$out/$name.meta.json" || true
      fi
      echo "$drop_rc"
    else
      echo "$rc"
    fi
    return
  fi

  # Stamp the record. The provider is deliberately NOT touched.
  if [[ -f "$out/$name.meta.json" ]] && command -v jq >/dev/null 2>&1; then
    local pk="null"
    [[ -f "$out/$name.primary-failed.meta.json" ]] && \
      pk="$(jq -c '{exit_code, failure_kind, model, cli}' "$out/$name.primary-failed.meta.json" 2>/dev/null || echo null)"
    # `succeeded` is NOT decorative. Stamping used:true unconditionally recorded
    # a FAILED fallback as a successful one -- and append_runlog keys the
    # "fallback" status off `used`, so a dead lane whose rescue also died was
    # scored as a rescued round. Observed live in this very round: kimi's
    # fallback returned rc=5 with 0 bytes and still wrote used:true.
    # (codex, PR #66.)
    local fsucc="false"
    [[ "$frc" -eq 0 ]] && fsucc="true"
    jq --arg r "$reason" --arg m "$fb_model" --argjson p "${pk:-null}" --arg w "$warn" \
      --argjson ok "$fsucc" \
      '. + {fallback: {used: true, succeeded: $ok, reason: $r, via_model: $m, primary: $p, warning: $w}}' \
      "$out/$name.meta.json" >"$out/$name.meta.json.tmp" 2>/dev/null \
      && mv -f "$out/$name.meta.json.tmp" "$out/$name.meta.json" \
      || rm -f "$out/$name.meta.json.tmp"
  fi
  echo "$frc"
}

fallback_only() {
  # Run a reviewer ONCE, then offer it the OpenRouter fallback -- no retry.
  #
  # codex is the only lane dispatched outside retry_reviewer (`run_codex &`
  # directly). There is no recorded reason; it reads as an artefact of codex
  # predating retry_reviewer and never being migrated. Left that way on
  # purpose here rather than "fixed" as a side effect of adding fallback: a
  # codex retry would re-spend a budget that defaults to 900s, and changing
  # that is a separate decision from letting a dead account reach a live rail.
  local fn="$1" name="$2"
  export CROSS_REVIEW_ATTEMPT=1
  "$fn"
  local rc=$?
  # Unconditional: a vacuous rc=0 (banner only, wall in the text) is exactly
  # what fallback_eligible.sh's rc=0 carve-out exists for, and gating this
  # call on rc≠0 made that path unreachable in production (cross-review of
  # #113). maybe_or_fallback echoes rc unchanged when the lane is not eligible.
  rc="$(maybe_or_fallback "$name" "$rc")"
  unset CROSS_REVIEW_ATTEMPT
  return "$rc"
}

retry_reviewer() {
  local fn="$1"
  local name="$2"
  export CROSS_REVIEW_ATTEMPT=1
  "$fn"
  local rc=$?
  # rc=3 (agy quota exhausted) is also not retried: the shared Individual
  # quota resets on a ~2-day cadence, so attempt 2 is guaranteed to hit the
  # same wall. Since 2026-08-22 the lap is instead offered the OpenRouter
  # fallback below (same Gemini model, recorded as status "fallback"); it drops
  # out of the round only when that seat has no or_fallback configured.
  if [[ $rc -eq 3 ]]; then
    echo "$name: agy quota exhausted — not retrying (the shared quota resets on a ~2-day cadence)" >&2
    rc="$(maybe_or_fallback "$name" "$rc")"
    unset CROSS_REVIEW_ATTEMPT
    return "$rc"
  fi
  # Any other lane that hit a plan/usage wall says so with a
  # <name>.quota_exhausted sentinel (codex's usage cap, Z.ai's 1308/1310 for
  # glm-coding). Those reset hours or days later, so attempt 2 is a doomed
  # call 5-15s on — go straight to the fallback offer instead (codex +
  # antigravity, #191 pass 1).
  if [[ $rc -ne 0 && -f "$out/$name.quota_exhausted" ]]; then
    local q_info; q_info="$(cat "$out/$name.quota_exhausted" 2>/dev/null)"
    if [[ -z "$q_info" || "$q_info" == "reset time not reported" ]]; then
      echo "$name: plan/usage limit — not retrying (reset time not reported)" >&2
    else
      echo "$name: plan/usage limit — not retrying (resets $q_info)" >&2
    fi
    rc="$(maybe_or_fallback "$name" "$rc")"
    unset CROSS_REVIEW_ATTEMPT
    return "$rc"
  fi
  # A model name agy refuses is refused again on attempt 2 (#273).
  if [[ $rc -ne 0 ]] && grep -q '"failure_kind": "model_unrecognized"' "$out/$name.meta.json" 2>/dev/null; then
    echo "$name: unrecognised model name — not retrying" >&2
    rc="$(maybe_or_fallback "$name" "$rc")"
    unset CROSS_REVIEW_ATTEMPT
    return "$rc"
  fi
  if [[ $rc -ne 0 && $rc -ne 124 && $rc -ne 137 ]]; then
    local backoff=$((5 + RANDOM % 11))
    echo "$name: attempt 1 failed (rc=$rc), retrying in ${backoff}s" >&2
    sleep "$backoff"
    export CROSS_REVIEW_ATTEMPT=2
    "$fn"
    rc=$?
    if [[ $rc -eq 0 ]]; then
      echo "$name: attempt 2 succeeded" >&2
    elif [[ $rc -eq 124 || $rc -eq 137 ]]; then
      echo "$name: attempt 2 timed out (rc=$rc)" >&2
    else
      echo "$name: attempt 2 also failed (rc=$rc)" >&2
    fi
  elif [[ $rc -eq 124 || $rc -eq 137 ]]; then
    # 137 = timeout's -k SIGKILL after an ignored SIGTERM (codex P2, PR #18
    # pass 3) — same retry semantics as 124: the budget was consumed and a
    # retry would just consume it again.
    echo "$name: attempt 1 timed out (rc=$rc), not retrying — bump the timeout if this recurs" >&2
  fi
  # Unconditional for the same reason as fallback_only (cross-review of #113).
  rc="$(maybe_or_fallback "$name" "$rc")"
  unset CROSS_REVIEW_ATTEMPT
  return "$rc"
}

# Helper: compute output bytes for a reviewer's primary stdout file. Used in
# meta.json so the runlog can distinguish "ran but produced nothing" (silent
# fail) from "ran and produced findings".
output_bytes_of() {
  local f="$1"
  if [[ -f "$f" ]]; then
    wc -c <"$f" | tr -d ' '
  else
    echo 0
  fi
}

# output_degenerate <file> — detect pathological repetition (a model stuck in
# a token loop: glm produced 145KB of "wait wait wait…" with exit 0 on PR #25
# pass 3, and the leaderboard counted it as a reliable run). Detector: gzip
# compression ratio. Calibration against 2026-07-02's real outputs: the
# degenerate file compressed 69:1; every healthy output — including codex's
# 182KB structured session logs — sat at 2:1–3:1. Threshold 15:1 leaves ~5×
# margin on both sides. Only meaningful past 512 bytes (header amortization);
# no gzip on PATH → not degenerate (detector is best-effort, never a gate on
# healthy runs).
output_degenerate() {
  local f="$1" raw comp
  command -v gzip >/dev/null 2>&1 || return 1
  raw=$(output_bytes_of "$f")
  [[ "$raw" -ge 512 ]] || return 1
  comp=$(gzip -c "$f" 2>/dev/null | wc -c | tr -d ' ')
  [[ "${comp:-0}" -gt 0 ]] || return 1
  [[ $(( comp * 15 )) -lt "$raw" ]]
}

# output_empty_result <file> [tool_calls] — detect a "clean" verdict nobody
# earned: a structured reply whose findings list is empty AND which shows no
# sign of work. glm-coding returned {"findings": []} / {} after 1 turn and 0
# tool calls on nem-contracts #9 and nem-village #52/#53/#55 (2026-10-30),
# sometimes with a stub note ("Analysis pending tool verification"), and the
# round counted it as an `ok` seat — a "3-seat clean" round was really one or
# two reviewers. Exit 0 = degenerate (caller classifies it failed).
#
# The exact rule (conservative; anything not matching stays a real verdict).
# The body must parse as a JSON object (a ```json fence is tolerated); prose
# replies are out of scope (output_no_verdict owns those). Then, with
# `text` = all string values in the object outside `.findings`, joined:
#   1. `{}` — an object with no keys at all                      -> degenerate
#   2. .findings is an empty array AND `text` matches a stub marker
#      (pending|awaiting|not yet|to be verified/confirmed/determined|
#      unable to (verify|complete)|incomplete|placeholder|tool verification)
#      AND is under 400 chars                                    -> degenerate
#   3. .findings is an empty array AND tool-call telemetry exists
#      (tool_calls given, i.e. a tool-arm run) AND tool_calls == 0
#      AND `text` is under 200 chars                             -> degenerate
# Never degenerate: a non-empty findings array; an object with other keys but
# no .findings; an empty-findings reply with >=200 chars of reasoning; and an
# empty-findings reply with NO telemetry (tool arm off, CLI lanes) and no stub
# marker — a short "no findings" there is a legitimate verdict. Telemetry is
# absent (arg omitted/empty) whenever the tool loop did not run, so an
# off-arm seat is never penalised for making no tool calls.
output_empty_result() {
  local f="$1" calls="${2:-}" body
  [[ -s "$f" ]] || return 1
  body="$(sed -e '/^[[:space:]]*```/d' "$f" 2>/dev/null)"
  printf '%s' "$body" | jq -e 'type=="object"' >/dev/null 2>&1 || return 1
  printf '%s' "$body" | jq -e --arg calls "$calls" '
    def txt: [ to_entries[] | select(.key != "findings") | .value | .. | strings ] | join(" ");
    (txt) as $t
    | if length == 0 then true
      elif (.findings | type) != "array" or (.findings | length) > 0 then false
      elif ($t | length) < 400
           and ($t | test("pending|awaiting|not yet|to be (verified|confirmed|determined)|unable to (verify|complete)|incomplete|placeholder|tool verification"; "i")) then true
      elif ($calls | test("^[0-9]+$")) and (($calls | tonumber) == 0) and ($t | length) < 200 then true
      else false end' >/dev/null 2>&1
}

# output_no_verdict <file> — detect a preamble-only response: rc=0 with a tiny
# output carrying neither a severity rank nor an explicit clean verdict. kimi
# delivered a 161-byte "I will now review…" preamble on PR #2620 (2026-07-03)
# that logged status ok — synthesis silently lost the vote while the
# leaderboard counted a reliable run. The gzip gate can't catch short
# non-repetitive text, so this is its < 512-byte complement.
# A legitimate clean review is often SHORT but always SAYS so ("no findings",
# "looks correct", severity headings…) — require one marker below 512 bytes;
# at ≥512 bytes assume real prose and stay out of the way. False positives are
# cheap: rc=5 gets one retry_reviewer swing and an honest failure_kind — and
# synthesis reads the raw stdout regardless, so a real finding phrased without
# any marker still reaches triage. The review prompt mandates Critical/High/
# Medium/Low ranking, so compliant reviews always carry a marker; markers are
# English-only, same as the review prompt and the current pool.
output_no_verdict() {
  local f="$1" raw
  raw=$(output_bytes_of "$f")
  [[ "$raw" -gt 0 && "$raw" -lt 512 ]] || return 1
  # A curl-lane JSON reply is an explicit verdict by construction: a parseable
  # object with a top-level findings array says "clean" via [] — 16 bytes,
  # zero marker words. The marker-word regex below is for prose lanes only.
  if jq -e 'type=="object" and has("findings") and (.findings|type=="array")' "$f" >/dev/null 2>&1; then
    return 1
  fi
  # NOTE: no empty alternatives — `(a |b |)` is invalid POSIX ERE and BSD
  # grep silently fails the whole pattern; use `( … )?` optional groups.
  ! grep -qiE 'critical|high|medium|low|no (significant |material )?(issues?|findings?|problems?|concerns?)|looks (good|correct|fine)|lgtm|approved|no regressions|\[P[0-9]\]' "$f"
}

# doc_narrative_risk <name_status_lines> — true when the diff touches
# doc/markdown files, which often narrate PAST bugs in prose (investigation
# docs, postmortems, changelogs). A text-only reviewer (no file-reading
# tools) can mistake a document description of a PRE-FIX bug for a live
# finding: devstral replayed 9 of 12 findings, and deepseek 4 of 5, straight
# from an in-diff investigation doc on PR #350 (2026-07-05) — codex and kimi
# (which roam files) were not fooled, since they could check whether the
# described bugs were actually still present. Detection is by file EXTENSION
# only, not prose content — content-sniffing for bug language needs
# unbounded phrasing coverage and is the same fragile-heuristic trap
# output_no_verdict already warns against; knowing a file CAN narrate
# history is caution enough.
#
# Takes `git diff --name-status` output (one change per line, tab-separated:
# "M\tpath" / "A\tpath" / "R083\told\tnew" for a rename), NOT `--stat` or
# `--name-only`:
#   - `--stat` compresses a rename as "docs/{old.txt => new.md} | 1 +" (the
#     extension check misses it — ".md" is followed by "}", not
#     whitespace/EOL) and is capped at 50 lines by the caller elsewhere for
#     prompt display, which would truncate a doc file past the cutoff on a
#     >50-file diff (codex P2/P3, PR #30 pass 1).
#   - `--name-only` reports ONLY the destination path on a rename — a doc
#     renamed AWAY to a non-doc extension with edits (e.g.
#     investigation.md => notes.txt) drops out of detection entirely, even
#     though the diff hunk still carries every line of the original doc's
#     prose as context/removed lines (codex P2, PR #30 pass 2).
# `--name-status` reports BOTH paths on a rename (tab-separated), uncapped,
# no brace compression — the same extension regex now checks source AND
# destination; a tab is `[[:space:]]` so the mid-line source column still
# matches.
doc_narrative_risk() {
  grep -qiE '\.(md|mdx|markdown|rst|adoc)([[:space:]]|$)' <<<"$1"
}

# doc_narrative_note <name_status_lines> — the caution text to splice into a
# text-only reviewer prompt when doc_narrative_risk fires; empty otherwise.
# Injected only for kimi and the OpenRouter-pool runner (this function is
# NOT called from run_codex/run_agy_reviewer): those reviewers have
# file-reading tools and can verify a claim against the live repo instead of
# trusting prose.
doc_narrative_note() {
  if doc_narrative_risk "$1"; then
    printf '\n\n[NOTE: this diff touches documentation/markdown files. Such files often describe PAST bugs, root causes, or pre-fix behavior in prose - that description is not itself a code change. Do NOT report a finding based on a document narrative of a historical bug unless the actual CODE hunks in the diff below show the described defect PRESENTLY exists. A document stating that a bug used to happen is not evidence it is still happening.]'
  fi
}

# wall_over_budget <duration_s> <budget_s> — "true" when the wall-clock
# duration overran the enforced budget by >60s. That cannot happen when
# enforcement works (TERM/KILL lag ≤10s; curl fires at --max-time exactly)
# UNLESS the machine slept mid-run: gtimeout/curl timers freeze during system
# sleep while date +%s keeps counting (observed 2026-07-03 — codex logged
# 1024s against a 300s budget with rc=0 during pmset Dark Wake churn).
# Stamped into meta.json so analyze_runlog/leaderboard can discount the sample.
wall_over_budget() {
  local dur="$1" budget="$2"
  if [[ "$dur" -gt $(( budget + 60 )) ]]; then echo "true"; else echo "false"; fi
}

# context_mode_json <context_access> — maps a lane's context_access to the
# `context_mode` value ("tools" | "files" | "diff") for a JSON meta.json
# field, quoted and ready for printf %s. MUST agree exactly with
# append_runlog.sh's enrich_with_context_and_profile fallback derivation
# (#93) — that function keeps the SAME mapping for older meta.json rows
# written before this field existed; this is that same table, stamped at
# dispatch time instead of inferred later.
context_mode_json() {
  case "$1" in
    agent|workspace_read|tool_read|tool_check) printf '"tools"' ;;
    file_context|snapshot)          printf '"files"' ;;
    *)                               printf '"diff"' ;;
  esac
}

# intended_context_mode_json <reviewer-slug> — the context_mode a text-only
# lane WOULD have been given, for meta.json rows written before the prompt is
# built (the no_model_configured early exit). Same table as context_mode_json,
# resolved from the inputs instead of the outcome: a snapshot file for the
# slug wins, then --context-mode files, else diff. Stamping a constant there
# misreported --context-mode files rounds as "diff" (cross-review of #130).
intended_context_mode_json() {
  if snapshot_for "$1" >/dev/null; then printf '"files"'
  elif [[ "$context_mode" == "files" ]]; then printf '"files"'
  else printf '"diff"'
  fi
}

# snapshot_for <reviewer-slug> — prints the path to that reviewer's
# repomix-handoff snapshot under $snapshot_dir (checked in .md, .xml, .txt
# order — first match wins) and returns 0, or returns 1 with nothing printed
# when --snapshot-dir wasn't passed or no file matches. Callers (run_kimi,
# run_agy_reviewer, run_openrouter_reviewer) use this to decide whether to
# embed the snapshot instead of the raw diff. codex is deliberately not a
# caller — see the review_prompt note above run_codex for why.
snapshot_for() {
  local r="$1" ext f
  [[ -n "$snapshot_dir" ]] || return 1
  for ext in md xml txt; do
    f="$snapshot_dir/snapshot-$r.$ext"
    if [[ -f "$f" ]]; then
      printf '%s' "$f"
      return 0
    fi
  done
  return 1
}

# build_review_background — assembles the short PR/issue/commit-log context
# block substituted into {{BACKGROUND}} in review_prompt.txt, so reviewers can
# check the "semantic drift" question (does the change do what it claims?)
# against something concrete instead of the diff alone (issue #75).
#
# Sourcing order:
#   1. `gh pr view --json title,body` for the current branch, plus the issue
#      it closes/fixes/resolves if one is linked in the title or body.
#   2. Fallback: `git log` subjects for <base>..HEAD (the common case for
#      local-branch runs of this skill, where there is no open PR yet).
#   3. Fallback: a harmless static sentence — never an empty string.
#
# MUST fail open in every failure mode: no `gh` binary, no network, `gh`
# non-zero, no PR, empty body. A background lookup must never fail a review
# round, so every gh/git call here is guarded with `|| true` / `2>/dev/null`
# and this function never propagates a nonzero exit under `set -uo pipefail`.
#
# Cap: 4000 bytes (documented here; far below the 100KB argv-truncation guard
# further down), elided at the last newline before the cap so we never cut
# mid-sentence.
build_review_background() {
  local cap=4000
  local text=""
  local gh_timeout=()
  [[ -n "${TIMEOUT_BIN:-}" ]] && gh_timeout=("$TIMEOUT_BIN" 10)

  if command -v gh >/dev/null 2>&1; then
    local pr_json title body issue_num issue_json
    pr_json="$("${gh_timeout[@]}" gh pr view --json title,body 2>/dev/null)" || pr_json=""
    if [[ -n "$pr_json" ]] && command -v jq >/dev/null 2>&1; then
      title="$(printf '%s' "$pr_json" | jq -r '.title // ""' 2>/dev/null || true)"
      body="$(printf '%s' "$pr_json" | jq -r '.body // ""' 2>/dev/null || true)"
      if [[ -n "$title" || -n "$body" ]]; then
        text="PR title: $title"$'\n\n'"PR description:"$'\n'"$body"
        # Best-effort linked-issue lookup: "closes/fixes/resolves #NN" in the
        # title or body. Never fatal if this finds nothing or gh fails.
        issue_num="$(printf '%s\n%s' "$title" "$body" \
          | grep -Eio '(clos|fix|resolv)(e[sd]?|ing)?[[:space:]]+#[0-9]+' \
          | grep -Eo '[0-9]+' | head -1 || true)"
        if [[ -n "$issue_num" ]]; then
          issue_json="$("${gh_timeout[@]}" gh issue view "$issue_num" --json title,body 2>/dev/null)" || issue_json=""
          if [[ -n "$issue_json" ]]; then
            local ititle ibody
            ititle="$(printf '%s' "$issue_json" | jq -r '.title // ""' 2>/dev/null || true)"
            ibody="$(printf '%s' "$issue_json" | jq -r '.body // ""' 2>/dev/null || true)"
            if [[ -n "$ititle" || -n "$ibody" ]]; then
              text="$text"$'\n\n'"Linked issue #$issue_num: $ititle"$'\n'"$ibody"
            fi
          fi
        fi
      fi
    fi
  fi

  if [[ -z "$text" ]]; then
    local log
    log="$(git log --pretty=format:'- %s' "$base"..HEAD 2>/dev/null | head -n 50 || true)"
    [[ -n "$log" ]] && text="Commit messages on this branch (no PR found):"$'\n'"$log"
  fi

  [[ -z "$text" ]] && text="No PR, issue, or commit-log context is available for this change."

  # Defuse a literal placeholder in untrusted PR/issue text so it can never
  # re-open the substitution point (same class of guard as the </diff> defuse
  # further down in run_kimi).
  text="${text//\{\{BACKGROUND\}\}/[BACKGROUND]}"

  if [[ "${#text}" -gt "$cap" ]]; then
    text="${text:0:$cap}"
    [[ "$text" == *$'\n'* ]] && text="${text%$'\n'*}"
    text="$text"$'\n'"[... background truncated at ${cap} bytes]"
  fi

  printf '%s' "$text"
}

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"

# budgeted_diff <cap_lines>
# The branch diff (path-filtered when --paths is set) fitted to <cap_lines>.
# Sets BD_DIFF (the text to show), BD_TOTAL (lines in the full diff) and
# BD_NOTE (empty when the diff fits; otherwise two newlines and a bracketed
# warning that names what was left out).
#
# Over the cap, scripts/budget_diff.sh packs whole files by priority, source
# first, so a lockfile that sorts ahead of src/ no longer uses up the budget.
# If that helper is missing or fails, this falls back to the first <cap_lines>
# lines, which is what every lane did before.
budgeted_diff() {
  local cap="$1" full_file="" note_file note=""
  # budget_diff.sh reads plain `diff --git a/… b/…` headers, so the user's
  # color.ui, diff.noprefix, diff.mnemonicPrefix and external diff driver are
  # overridden here. diff.submodule is left alone: a submodule's inline patch
  # is part of the change, and budget_diff.sh reads its "Submodule" lines.
  # The diff goes to a file, not a variable: only the part that will be shown
  # is held in memory. The file is in $bd_scratch, which cleanup_run removes,
  # so a cancelled round leaves no patch behind.
  local -a gd=(git -c diff.noprefix=false -c diff.mnemonicPrefix=false diff --no-color --no-ext-diff
    --src-prefix=a/ --dst-prefix=b/ "$base"...HEAD)
  if [[ -z "${bd_scratch:-}" ]] \
    || ! full_file="$(mktemp "$bd_scratch/diff.XXXXXX" 2>/dev/null)" \
    || ! "${gd[@]}" ${ps_args[@]+"${ps_args[@]}"} >"$full_file" 2>/dev/null; then
    # No temp file, or the write failed (a full disk): a partial file must
    # not pass for the whole diff. Do what the lanes did before: count the
    # lines and keep the first <cap>, both streamed, so the whole diff is
    # never held in memory.
    [[ -n "${full_file:-}" ]] && rm -f "$full_file"
    BD_DIFF=""; BD_NOTE=""
    BD_TOTAL="$("${gd[@]}" ${ps_args[@]+"${ps_args[@]}"} 2>/dev/null | wc -l | tr -d ' ' || true)"
    BD_TOTAL="${BD_TOTAL:-0}"
    [[ "$BD_TOTAL" -gt 0 ]] || return 0
    BD_DIFF="$("${gd[@]}" ${ps_args[@]+"${ps_args[@]}"} 2>/dev/null | head -n "$cap" || true)"
    [[ "$BD_TOTAL" -gt "$cap" ]] || return 0
    BD_NOTE="

[WARNING: diff truncated to first $cap of $BD_TOTAL lines. Your review will be INCOMPLETE — the tail of the patch is not shown. Note this limitation in your findings.]"
    return 0
  fi
  if [[ ! -s "$full_file" ]]; then
    rm -f "$full_file"
    BD_DIFF=""; BD_TOTAL=0; BD_NOTE=""
    return 0
  fi
  BD_TOTAL="$(wc -l <"$full_file" | tr -d ' ')"
  if [[ "${BD_TOTAL:-0}" -le "$cap" ]]; then
    BD_DIFF="$(cat "$full_file")"; BD_NOTE=""
    rm -f "$full_file"
    return 0
  fi
  note_file="$(mktemp "$bd_scratch/note.XXXXXX")"
  if BD_DIFF="$(bash "$script_dir/budget_diff.sh" "$cap" "$note_file" "$full_file" 2>/dev/null)" \
    && [[ -n "$BD_DIFF" && -s "$note_file" ]]; then
    note="$(cat "$note_file")"
  else
    BD_DIFF="$(head -n "$cap" "$full_file" || true)"
    note="[WARNING: diff truncated to first $cap of $BD_TOTAL lines. Your review will be INCOMPLETE — the tail of the patch is not shown. Note this limitation in your findings.]"
  fi
  rm -f "$note_file" "$full_file"
  BD_NOTE="

$note"
}
prompt_file="$script_dir/../references/review_prompt.txt"

# Note: review_prompt is used by antigravity, gemini-pro, AND kimi (all three
# consume the `$review_prompt` variable below — see run_gemini_pro,
# run_gemini_pro, run_kimi). codex exec review --base <ref> applies codex's
# own built-in review instructions (which already rank findings with
# [P1]/[P2]/[P3] labels — equivalent to High/Medium/Low — and cover
# correctness, security, and semantic drift). Forcing our prompt into codex
# would require dropping --base and reconstructing the diff setup in text,
# which is more complexity for negligible gain.
#
# IMPORTANT: keep references/review_prompt.txt GENERIC. It is read verbatim
# and passed to multiple reviewers; PR-specific text in this file will cause
# every review across every PR to hallucinate the wrong context (this
# happened in the 2026-05-19 round when a stale PR-#2181 Village-rules
# prompt was left in this file — all 6 PRs reviewed in that round saw
# the reviewers confabulate Village-rules findings).
default_prompt="Review the changes on the current branch against '$base'. \
Focus on correctness, security, and whether the change achieves its stated intent. \
Flag concrete issues tied to file paths and line numbers where possible. \
Rank findings as Critical / High / Medium / Low. Skip pure style nits."

if [[ -f "$prompt_file" ]]; then
  review_prompt="$(cat "$prompt_file")"
  # bash >= 5.2 enables `patsub_replacement`, under which a bare `&` in a
  # ${x//pat/rep} replacement expands to the MATCHED text. The background
  # block is attacker-adjacent free text (a PR title, an issue body): a PR
  # called "R&D support" would substitute the placeholder back into itself
  # and ship a literal {{BACKGROUND}} to every reviewer, on bash 5.2 only.
  # Same defence as the file-context attribute escaping above; harmless
  # (unknown option) on older bash. Covers {{BASE}} too — a branch name may
  # legally contain '&'.
  shopt -u patsub_replacement 2>/dev/null || true
  review_prompt="${review_prompt//\{\{BASE\}\}/$base}"
  review_prompt="${review_prompt//\{\{BACKGROUND\}\}/$(build_review_background)}"
else
  review_prompt="$default_prompt"
fi
# The scope statement rides in review_prompt, which every lane that builds its
# own prompt (kimi, the agy laps, the OpenRouter/Moonshot/Z.ai pool, codex's
# explicit prompt) already starts from.
[[ -n "$paths_note" ]] && review_prompt="$review_prompt

$paths_note"

# Review worktrees are `git worktree add` checkouts with no install step, so a
# JS repo here has no node_modules. Agentic reviewers do not know that and will
# try to run the suite -- reasonably, since "do the tests pass" is a good
# question. It just cannot be answered here.
#
# Measured 2026-08-26 (kindred-mama-ai #3582, a two-file test diff): codex spent
# its entire 600s budget chasing an unresolvable module, emitted 194KB of
# transcript and ZERO verdict markers, and the round lost both baselines. The
# retry at 1500s produced a verdict in 694s -- most of it still spent on the
# same dead end.
#
# Appended after the prompt is resolved so a custom --prompt-file gets it too,
# and gated on the condition actually holding: claiming deps are missing when
# they are installed would be its own bad instruction.
# Anchored to the repo root, not the cwd (kimi + glm); Yarn PnP zero-install
# repos have usable deps without node_modules (.pnp.cjs) and are exempt
# (codex); the note claims only what was checked (glm).
NO_DEPS_NOTE=""
_nd_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
if [[ -f "$_nd_root/package.json" && ! -d "$_nd_root/node_modules" && ! -f "$_nd_root/.pnp.cjs" && ! -f "$_nd_root/.pnp.js" ]]; then
  NO_DEPS_NOTE="ENVIRONMENT: dependencies are NOT installed in this checkout \
(package.json is present, node_modules is absent). Do not run tests, builds, \
linters or typecheckers: they fail on missing modules, and that failure tells \
you nothing about the diff. Review by reading the code."
  review_prompt="$review_prompt

$NO_DEPS_NOTE"
fi
unset _nd_root

# json_findings_suffix: schema-mandate text appended ONLY in the curl lane
# (run_openrouter_reviewer — the OpenRouter pool plus direct-Moonshot seats
# like kimi27/kimi3). Those reviewers have no downstream tool loop of their
# own; merge_raw_findings.sh depends on them answering with exactly the
# findings.json shape documented in SKILL.md step 4, so their prompt must
# demand it explicitly. The CLI reviewers (codex, the agy laps, kimi CLI)
# deliberately do NOT get this suffix — they keep free-prose output for the
# existing LLM-driven synthesis step; do not source this file from
# run_codex/run_agy_reviewer/run_kimi.
json_suffix_file="$script_dir/../references/json_findings_suffix.txt"
json_findings_suffix=""
if [[ -f "$json_suffix_file" ]]; then
  json_findings_suffix="$(cat "$json_suffix_file")"
fi

# codex_output_has_verdict_marker <file> — true when the transcript carries a
# review verdict/severity marker (fallback_eligible.sh's vocabulary) once the
# startup banner's metadata lines are removed. Used by the quota gate above.
CODEX_VACUOUS_MAX_BYTES=1024
codex_output_has_verdict_marker() {
  grep -viE '^(reasoning (effort|summaries)|model|provider|approval|sandbox|workdir|session id):' "$1" 2>/dev/null \
    | grep -qiE '(^|[^[:alnum:]])(critical|high|medium|low)([^[:alnum:]]|$)|no (significant |material )?(issues?|findings?|problems?|concerns?|regressions?)|looks (good|correct|fine)|lgtm|approved|\[P[0-9]\]|findings?:|reviewed [0-9]|"findings"'
}

# ── AGENTS.md carrier for the no-deps note (codex lane) ──────────────────────
# State is script-global so the EXIT/INT/TERM trap can undo it: a signal
# during the codex run used to leave the note in the user's file for good
# (minimax + spark + codex, #68 pass 2). Rules: the file is the REPO ROOT's
# (kimi + spark); a symlink is never followed (codex); nothing is appended
# until a backup is verified — a failed mktemp/cp left the note permanently
# or restored an EMPTY file (kimi Critical, minimax, spark); the backup lives
# beside the file with `cp -p` so mode/ownership survive the round trip
# (codex); a lock dir keeps two overlapping runs from restoring each other's
# state (codex).
CR_AGENTS_MD=""; CR_AGENTS_BAK=""; CR_AGENTS_CREATED=0; CR_AGENTS_LOCK=""
cr_agents_inject() {
  [[ -n "${NO_DEPS_NOTE:-}" ]] || return 0
  local root; root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
  local f="$root/AGENTS.md" lock="$root/.AGENTS.md.cross-review.lock"
  if [[ -L "$f" ]]; then echo "codex: AGENTS.md is a symlink — not injecting the environment note" >&2; return 0; fi
  if ! mkdir "$lock" 2>/dev/null; then
    # Same stale-lock reclaim as _agy_gate_lock: a run killed with SIGKILL
    # leaves the dir behind and every later run would skip the note for good
    # (kimi + minimax, #68 pass 3). Rename-then-delete so two reclaimers
    # cannot remove each other's fresh lock.
    if [[ -n "$(find "$lock" -maxdepth 0 -mmin +10 2>/dev/null)" ]] && mv "$lock" "$lock.stale.$$" 2>/dev/null; then
      rm -rf "$lock.stale.$$" 2>/dev/null || true
    fi
    if ! mkdir "$lock" 2>/dev/null; then echo "codex: another cross-review run holds AGENTS.md — not injecting the environment note" >&2; return 0; fi
  fi
  CR_AGENTS_LOCK="$lock"
  # Re-checked under the lock: the entry could have become a symlink between
  # the first test and mkdir (spark, #68 pass 3).
  if [[ -L "$f" ]]; then echo "codex: AGENTS.md is a symlink — not injecting the environment note" >&2; rmdir "$lock" 2>/dev/null; CR_AGENTS_LOCK=""; return 0; fi
  if [[ -e "$f" ]]; then
    local bak
    if bak="$(mktemp "$root/.AGENTS.md.cross-review.XXXXXX" 2>/dev/null)" && cp -p "$f" "$bak" 2>/dev/null && cmp -s "$f" "$bak"; then
      CR_AGENTS_BAK="$bak"
    else
      [[ -n "${bak:-}" ]] && rm -f "$bak"
      echo "codex: could not back up AGENTS.md — not injecting the environment note" >&2
      rmdir "$lock" 2>/dev/null; CR_AGENTS_LOCK=""; return 0
    fi
  else
    CR_AGENTS_CREATED=1
  fi
  # State is complete BEFORE the write: a partial append that fails must
  # still be undone (a created file removed, a backup restored) — codex +
  # spark, #68 pass 3.
  CR_AGENTS_MD="$f"
  if ! printf '\n\n## cross-review environment note\n\n%s\n' "$NO_DEPS_NOTE" >>"$f" 2>/dev/null; then
    echo "codex: could not write AGENTS.md — restoring it" >&2
    cr_agents_restore; return 0
  fi
}
cr_agents_restore() {
  if [[ -n "$CR_AGENTS_BAK" ]]; then
    local _tgt="${CR_AGENTS_MD:-${CR_AGENTS_BAK%/.AGENTS.md.cross-review.*}/AGENTS.md}"
    # A restore that fails is loud and leaves the backup where the user can
    # find it (codex + minimax, #68 pass 3): mv, then cp -p, then WARN.
    if ! mv -f "$CR_AGENTS_BAK" "$_tgt" 2>/dev/null; then
      if cp -p "$CR_AGENTS_BAK" "$_tgt" 2>/dev/null; then rm -f "$CR_AGENTS_BAK"
      else echo "WARN: could not restore $_tgt — your original is at $CR_AGENTS_BAK" >&2
      fi
    fi
  elif [[ "$CR_AGENTS_CREATED" == 1 && -n "$CR_AGENTS_MD" ]]; then
    rm -f "$CR_AGENTS_MD"
  fi
  [[ -n "$CR_AGENTS_LOCK" ]] && rmdir "$CR_AGENTS_LOCK" 2>/dev/null
  CR_AGENTS_MD=""; CR_AGENTS_BAK=""; CR_AGENTS_CREATED=0; CR_AGENTS_LOCK=""
}

run_codex() {
  local start end rc
  start=$(date +%s)
  # codex exec review runs the built-in review prompt against the branch diff.
  # approval_policy=never + sandbox_mode=workspace-write: what --full-auto used
  # to expand to. codex-cli 0.153.x dropped --full-auto from `exec review`
  # (2026-09-07: "unexpected argument '--full-auto'"), and the -c form is
  # accepted by both the old and new CLIs.
  # IMPORTANT: --base and a positional [PROMPT] are mutually exclusive — if you
  # want a custom prompt, you must drop --base and put the base reference inside
  # the prompt itself.
  # NO --json: the JSONL stream omits the final review summary for `exec review`.
  # Plain-text mode flushes the review after the "codex" marker; we merge
  # stderr→stdout (2>&1) because codex writes progress trace AND the final
  # review to stderr while stdout is empty in this mode.
  #
  # Godot projects: Godot 4.x segfaults at startup (RotatedFileLogger
  # null-deref) when it cannot create user://logs, and codex's workspace-write
  # seatbelt denies ~/Library/Application Support/Godot. Whitelist that root so
  # codex can run `godot --headless` to verify runtime claims instead of
  # guessing (it guessed wrong on chain-racing PR #42). Verified empirically
  # via `codex sandbox macos` 2026-06-10 on codex-cli 0.128.0.
  local -a codex_cfg=()
  # Empty = inherit ~/.codex/config.toml, which is the pass-1 behaviour.
  [[ -n "$codex_effort" ]] && codex_cfg+=(-c "model_reasoning_effort=\"$codex_effort\"")
  if [[ -f project.godot ]]; then
    codex_cfg+=(-c "sandbox_workspace_write.writable_roots=[\"$HOME/Library/Application Support/Godot\"]")
  fi
  # codex's model was, like kimi's before cli_model_alias, pinned nowhere in
  # this repo -- it came from ~/.codex/config.toml. That made SKILL.md's
  # "the fallback re-runs the SAME model" guarantee an unverified guess that
  # would break silently the moment the CLI default moved. `cli_model` pins it
  # here, and a test asserts it agrees with or_fallback.model. (glm, PR #66.)
  # `codex exec review --base` never sees $review_prompt, so the no-deps note
  # reaches codex through AGENTS.md — injected by the PARENT before this
  # function is dispatched (see the codex case in the dispatch loop) and
  # restored by the parent's trap; nothing here may touch it.
  local codex_model codex_model_args=()
  codex_model="$(profile_get codex cli_model)"
  if [[ -n "$codex_model" ]]; then
    codex_model_args=(-m "$codex_model")
  fi
  if [[ -n "$paths_list" && "$codex_paths_mode" == "prompt" ]]; then
    # PATH-SCOPED ROUND. `codex exec review --base` does its own diffing and
    # cannot be path-filtered, and --base and a positional PROMPT are mutually
    # exclusive. So: drop --base, embed the FILTERED diff (same 8000-line
    # budget as the other lanes) in an explicit prompt and feed it on stdin (`-`), the
    # pattern SKILL.md / cli_flags.md describe. Workspace access is unchanged:
    # same sandbox/approval config, so codex still reads surrounding files.
    local cx_diff cx_note="" cx_prompt_file
    budgeted_diff 8000
    cx_diff="$BD_DIFF"
    if [[ -n "$BD_NOTE" ]]; then
      cx_note="$BD_NOTE

[Read the in-scope changes that are not shown yourself with: git diff $base...HEAD ${ps_args[*]}]"
    fi
    cx_diff="${cx_diff//<\/diff>/< /diff>}"
    cx_prompt_file="$(mktemp)"
    printf '%s\n\nYou are reviewing the branch at HEAD against the base %s (merge-base diff). Base your review on the filtered diff below, checking it against the surrounding code in the workspace.\n\n<diff>\n%s\n</diff>%s\n\nChanged files (diff --stat against %s, path-filtered):\n%s\n\nRank findings [P1]/[P2]/[P3] (P1 most severe).\n' \
      "$review_prompt" "$base" "$cx_diff" "$cx_note" "$base" "$(git diff --stat "$base"...HEAD ${ps_args[@]+"${ps_args[@]}"} 2>/dev/null | head -50 || true)" >"$cx_prompt_file"
    run_with_timeout "$codex_timeout" codex exec review \
      -c 'approval_policy="never"' -c 'sandbox_mode="workspace-write"' \
      ${codex_model_args[@]+"${codex_model_args[@]}"} \
      ${codex_cfg[@]+"${codex_cfg[@]}"} \
      - <"$cx_prompt_file" \
      >"$out/codex.stdout" 2>&1
    rc=$?
    cp "$cx_prompt_file" "$out/codex.prompt.txt" 2>/dev/null || true
    rm -f "$cx_prompt_file"
  else
    if [[ -n "$paths_list" ]]; then
      echo "codex: --paths is set but codex is forced onto 'exec review --base' (CROSS_REVIEW_CODEX_FORCE_BASE / --codex-force-base) — it will review the UNFILTERED diff" >&2
    fi
    run_with_timeout "$codex_timeout" codex exec review \
      --base "$base" \
      -c 'approval_policy="never"' -c 'sandbox_mode="workspace-write"' \
      ${codex_model_args[@]+"${codex_model_args[@]}"} \
      ${codex_cfg[@]+"${codex_cfg[@]}"} \
      >"$out/codex.stdout" 2>&1
    rc=$?
  fi
  end=$(date +%s)
  local timed_out="false"
  [[ $rc -eq 124 || $rc -eq 137 ]] && timed_out="true"  # 137 = timeout -k SIGKILL escalation (codex P2, PR #18 pass 3)
  local bytes
  bytes=$(output_bytes_of "$out/codex.stdout")
  local fk_json="null"
  # Quota exhaustion reads as an ordinary rc=1 failure, which is how codex
  # dropped out of NINE consecutive rounds on 2026-08-14 and seven more on
  # 08-15 while `detect_reviewers.sh` kept reporting it available (it is on
  # PATH; it just has no credits). Stamp it so the selector can bench the
  # seat and the operator sees the reset time instead of a mystery rc=1.
  # Gated like run_agy_reviewer's quota block: a successful review (rc=0,
  # >=512B) that merely QUOTES these phrases — this repo's own diffs do —
  # must never self-classify (glm High + codex M, PR #61 review). A wall is
  # a failed run or a near-empty one.
  # rc=0 arm aligned with fallback_eligible.sh: a wall can carry codex's
  # startup banner (measured 485-564 B), so the cut is CODEX_VACUOUS_MAX_BYTES
  # (1024, = fallback_eligible's VACUOUS_MAX_BYTES) AND no verdict/severity
  # marker — a real review is never this short without one (codex + kimi +
  # antigravity, #61 pass 2). The banner's own `reasoning effort: high` line
  # is metadata, not a verdict: it is dropped before the marker scan (codex,
  # #61 pass 3). Vocabulary is fallback_eligible's, `reviewed [0-9]` included.
  if { [[ $rc -ne 0 ]] || { [[ "$bytes" -lt "$CODEX_VACUOUS_MAX_BYTES" ]] && ! codex_output_has_verdict_marker "$out/codex.stdout"; }; } \
     && grep -qiE "hit your usage limit|purchase more credits|usage limit reached" "$out/codex.stdout" 2>/dev/null; then
    local reset_eta
    reset_eta="$(grep -oiE "try again at [^.]*" "$out/codex.stdout" 2>/dev/null | head -1)"
    printf '%s\n' "${reset_eta:-reset time not reported}" >"$out/codex.quota_exhausted"
    echo "codex: usage limit reached — baseline drops out of this round (${reset_eta:-reset time not reported})" >&2
    fk_json='"quota_exhausted"'
    # rc=0 wall → 5, never 3: rc=3 is agy's quota signal and
    # fallback_eligible.sh treats it as agy-only (#113), so a 3 disqualified
    # codex from its own OpenRouter rescue. 5 keeps the lane a failure even
    # when no fallback is configured, and stays eligible for the rescue
    # (glm + codex, PR #61 review).
    [[ $rc -eq 0 ]] && rc=5
  elif [[ $rc -eq 0 && "$bytes" -gt 0 ]] && output_degenerate "$out/codex.stdout"; then
    echo "codex: output is a degenerate repetition loop (gzip ratio >15:1) — classifying as failed" >&2
    fk_json='"degenerate_output"'
    rc=5
  elif [[ $rc -eq 0 && "$bytes" -gt 0 ]] && output_no_verdict "$out/codex.stdout"; then
    echo "codex: output is preamble-only (<512B, no severity or clean-verdict marker) — classifying as failed" >&2
    fk_json='"no_verdict_output"'
    rc=5
  fi
  printf '{"exit_code": %d, "duration_s": %d, "timed_out": %s, "output_bytes": %s, "attempt": 1, "timeout_budget_s": %d, "failure_kind": %s, "wall_over_budget": %s, "context_access": "agent", "context_mode": "tools", "effort": %s, "effort_source": "%s", "pass_context": %s, "prior_severity": %s, "prior_severity_source": %s}\n' \
    "$rc" "$((end - start))" "$timed_out" "$bytes" "$codex_timeout" "$fk_json" "$(wall_over_budget "$((end - start))" "$codex_timeout")" \
    "$([[ -n "${codex_effort_used:-}" ]] && printf '"%s"' "$codex_effort_used" || printf null)" "${codex_effort_source:-config}" "${codex_pass:-1}" \
    "$([[ -n "${codex_prev_severity:-}" ]] && printf '"%s"' "$codex_prev_severity" || printf null)" \
    "$([[ -n "${codex_prev_severity_source:-}" ]] && printf '"%s"' "$codex_prev_severity_source" || printf null)" >"$out/codex.meta.json"
  # IMPORTANT: return $rc so the caller's `wait "$pid"` sees the real exit code.
  # Previous version ended with `printf` whose success (exit 0) masked every
  # upstream reviewer failure.
  return "$rc"
}

# The Coding Plan's OpenAI-compatible chat-completions endpoint. Overridable
# because Z.ai serves plan traffic from more than one base (region and tier),
# and a plan change must not require a code change to follow it.
zai_endpoint="${CROSS_REVIEW_ZAI_ENDPOINT:-https://api.z.ai/api/coding/paas/v4/chat/completions}"

# run_openrouter_reviewer: single-turn, diff-inline review via the OpenRouter
# chat-completions API. No agentic tools — the diff IS the input (same niche
# and prompt shape as run_kimi, and the same stdin/argv reasoning: the prompt
# body goes through a temp file + jq --rawfile, never argv). This is the shared
# runner for the whole OpenRouter rotation pool (glm, deepseek, mimo, minimax,
# qwen, devstral, laguna, kat, north, nemotron, spark, seed, grok, longcat,
# inkling) — each an
# independent provider
# vote. It is NOT a fallback lane for the
# first-party reviewers (policy: no OR fallbacks for codex/gemini/kimi).
# Args:
#   $1 slug           (glm | deepseek | mimo | minimax | qwen | devstral |
#                      laguna | kat | north | nemotron | spark | seed | grok |
#                      longcat | inkling | kimi27 | kimi3)
#   $2 model          (model id, e.g. z-ai/glm-5.3 or kimi-k2.7-code)
#   $3 timeout_budget (seconds)
#   $4 endpoint       (optional; default OpenRouter chat-completions. kimi27/
#                      kimi3 pass the direct Moonshot endpoint — the API is
#                      OpenAI-compatible, so the whole body is shared)
#   $5 cli label      (optional; default "openrouter" — selects the key
#                      source and is recorded verbatim in meta.json)
run_openrouter_reviewer() {
  local slug="$1" model="$2" timeout_budget="$3"
  local endpoint="${4:-https://openrouter.ai/api/v1/chat/completions}"
  local cli="${5:-openrouter}"
  # Model strings come only from reviewer_profiles.json; an empty one means the
  # profile is missing `.model`. Fail loudly here instead of POSTing "" and
  # reading a 404 as reviewer unreliability.
  if [[ -z "$model" ]]; then
    echo "$slug: no model configured — add \"model\" to references/reviewer_profiles.json (this script keeps no fallback copy)" >&2
    printf '{"exit_code": 2, "duration_s": 0, "timed_out": false, "output_bytes": 0, "attempt": %d, "timeout_budget_s": %d, "model": "", "cli": "%s", "failure_kind": "no_model_configured", "context_mode": %s}\n' \
      "${CROSS_REVIEW_ATTEMPT:-1}" "$timeout_budget" "$cli" "$(intended_context_mode_json "$slug")" >"$out/${slug}.meta.json"
    return 2
  fi
  local key
  if [[ "$cli" == "moonshot" ]]; then
    if ! key="$(moonshot_key)"; then
      echo "$slug: no Moonshot key (set MOONSHOT_API_KEY or ~/.config/moonshot/key)" >&2
      return 5
    fi
  elif [[ "$cli" == "zai" ]]; then
    if ! key="$(zai_key)"; then
      echo "$slug: no Z.ai Coding Plan key (set ZAI_API_KEY or ~/.config/zai/key)" >&2
      return 5
    fi
  elif ! key="$(openrouter_key)"; then
    if ! cr_openrouter_on; then
      echo "$slug: OpenRouter is disabled (CROSS_REVIEW_OPENROUTER=0) — set CROSS_REVIEW_OPENROUTER=1 to re-enable the lane" >&2
    else
      echo "$slug: no OpenRouter key (set OPENROUTER_API_KEY or ~/.config/openrouter/key)" >&2
    fi
    return 5
  fi
  local start end rc
  start=$(date +%s)
  local diff_summary diff_full total_lines truncation_note truncated
  diff_summary="$(git diff --stat "$base"...HEAD ${ps_args[@]+"${ps_args[@]}"} 2>/dev/null | head -50 || true)"
  # Same line-based cap as run_kimi, for the same reasons (UTF-8 safety,
  # context budget). GLM 5.2 and the OpenRouter Gemini models all take 200k+
  # tokens; 8000 diff lines stays well inside that.
  local diff_line_cap=8000
  local snapshot_path="" using_snapshot=false
  if snapshot_path="$(snapshot_for "$slug")"; then
    using_snapshot=true
  fi
  if [[ "$using_snapshot" == true ]]; then
    # Pre-built by repomix-handoff and already token-budgeted upstream — skip
    # the line cap and truncation note, pass it whole (SKILL.md step 2.5).
    diff_full="$(cat "$snapshot_path" 2>/dev/null || true)"
    total_lines=0
    truncated=false
    truncation_note=""
  else
    budgeted_diff "$diff_line_cap"
    diff_full="$BD_DIFF"
    total_lines="$BD_TOTAL"
    truncation_note="$BD_NOTE"
    if [[ -n "$BD_NOTE" ]]; then truncated=true; else truncated=false; fi
  fi
  local context_label context_tag_open context_tag_close context_intro
  if [[ "$using_snapshot" == true ]]; then
    # Defuse a literal closing tag inside untrusted snapshot content (same
    # prompt-injection guard as the raw-diff </diff> defuse below).
    diff_full="${diff_full//<\/snapshot>/< /snapshot>}"
    context_label="Code context snapshot (from $(basename "$snapshot_path"), pre-built by repomix-handoff):"
    context_tag_open="<snapshot>"
    context_tag_close="</snapshot>"
    context_intro="Base your review ONLY on the code context snapshot below."
  else
    # Defuse a literal </diff> inside untrusted patch content (same
    # prompt-injection guard as run_kimi).
    diff_full="${diff_full//<\/diff>/< /diff>}"
    context_label="Full diff:"
    context_tag_open="<diff>"
    context_tag_close="</diff>"
    context_intro="Base your review ONLY on the diff below."
    if [[ "$context_mode" == "files" ]]; then
      context_intro="Base your review on the diff below, checked against the whole-file contents that follow it."
    fi
  fi
  # Whole changed files after the diff (--context-mode files, the default).
  # Never alongside a snapshot: a snapshot is already the reviewer's whole
  # view, and doubling it would blow the budget the snapshot was built to.
  local files_block="" context_access="diff_only"
  if [[ "$using_snapshot" == true ]]; then
    context_access="snapshot"
  elif [[ "$context_mode" == "files" ]]; then
    files_block="$(context_files_block)"
    context_access="file_context"
  fi
  # Tool arm for this seat (lib_tool_loop.sh / tool_policy.sh — see the
  # --tool-mode note in the header). Decided per seat, per round, from the
  # ledgers; the decision and its basis are stamped into meta.json below so
  # the learner sees its own history next round. A snapshot seat stays
  # single-shot: the snapshot IS its whole view by contract.
  local repo_root_tl tool_decision tl_mode="off" tl_basis="snapshot"
  repo_root_tl="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
  if [[ "$using_snapshot" != true ]]; then
    tool_decision="$(bash "$(dirname "$0")/tool_policy.sh" --reviewer "$slug" --repo-root "$repo_root_tl" 2>>"$out/${slug}.stderr")" || tool_decision=""
    if [[ -n "$tool_decision" ]] && jq -e . <<<"$tool_decision" >/dev/null 2>&1; then
      tl_mode="$(jq -r '.mode // "off"' <<<"$tool_decision")"
      tl_basis="$(jq -r '.basis // "unknown"' <<<"$tool_decision")"
      local _ms _rb
      _ms="$(jq -r '.max_steps // empty' <<<"$tool_decision")"; [[ "$_ms" =~ ^[0-9]+$ ]] && TL_MAX_STEPS="$_ms"
      _rb="$(jq -r '.read_budget_bytes // empty' <<<"$tool_decision")"; [[ "$_rb" =~ ^[0-9]+$ ]] && TL_READ_BUDGET_BYTES="$_rb"
    else
      tl_basis="policy_error"
      echo "$slug: tool_policy.sh failed — running single-shot (off)" >>"$out/${slug}.stderr"
    fi
    case "$tl_mode" in off|read|check) ;; *) tl_mode="off"; tl_basis="policy_error" ;; esac
  fi
  local tools_intro="You have no file-reading or shell tools."
  if [[ "$tl_mode" != "off" ]]; then
    context_access="tool_$tl_mode"
    if [[ "$tool_context" == "diff" ]]; then
      # The intro above promised whole files after the diff; they are not
      # coming. Say so, or the model skips the reads this mode exists for.
      files_block=""
      context_intro="Base your review on the diff below. The changed files are NOT pasted — read the surrounding code with your tools before relying on anything outside a hunk."
    fi
    tools_intro="You have tools: read_file (a range of any tracked file, post-change), search (git grep -E across the repo) and list_files. Before reporting anything that depends on code outside a hunk — an unhandled case, a missing check, a caller you assume exists, a portability claim — READ the surrounding code or SEARCH for it and cite what you found; if the code already handles it, do not report it. Keep tool use focused: a few targeted reads beat reading every file. Your tool budget is limited; when it runs out, answer with what you have and mark unverified claims as such."
    if [[ -n "$paths_note" ]]; then
      tools_intro="$tools_intro Your tools can read ANY tracked file for surrounding context, but this round is path-scoped: report findings only about changes in the in-scope paths listed in the SCOPE note above; code outside them is context, not a review target."
    fi
    if [[ "$tl_mode" == "check" ]]; then
      tools_intro="$tools_intro You also have run_check, which runs this repository's own verification entrypoint once (cached for the round): call it at most once, only when a finding turns on runtime behaviour (\"this breaks the tests\", \"this fails to compile\"), and report what it actually printed."
    fi
    echo "$slug: tool loop on (mode=$tl_mode, basis=$tl_basis, max_steps=$TL_MAX_STEPS, read_budget=${TL_READ_BUDGET_BYTES}B, context=$tool_context)" >&2
  fi
  local doc_note doc_file_list
  # Uncapped, rename-clean, and source-path-preserving by construction — see
  # doc_narrative_risk's comment for why --name-status, not the capped/
  # brace-compressing --stat display used for the prompt body, nor
  # --name-only (which drops a rename's source path).
  doc_file_list="$(git diff --name-status "$base"...HEAD ${ps_args[@]+"${ps_args[@]}"} 2>/dev/null || true)"
  doc_note="$(doc_narrative_note "$doc_file_list")"
  # PROMPT ORDER IS A CACHE DECISION. Every host that prompt-caches does so
  # on the exact request prefix, so the stable text goes first and anything
  # that changes between rounds goes AFTER the diff: the --stat summary
  # changes with every fix, and with it the truncation/doc notes. Before
  # 2026-08-28 the summary sat between the instructions and the diff, so the
  # cacheable prefix was the ~700-token header and nothing else — round 2
  # of a review re-paid the whole diff on every model (measured: first-turn
  # cached_tokens 0 on GPT-5.6, 256–800 on Kimi/Grok, across 40 runs).
  # Now round 2 shares the prefix with round 1 up to the first hunk the
  # fixes touched. The JSON suffix stays LAST on purpose — it is the output
  # contract and weaker models follow the most recent instruction.
  local full_prompt
  full_prompt="$review_prompt

$tools_intro ${context_intro}

$context_label
$context_tag_open
$diff_full
$context_tag_close${files_block}

Changed files (diff --stat against $base):
$diff_summary${truncation_note}${doc_note}

$json_findings_suffix"

  local body_file="$out/${slug}.request.json" prompt_tmp
  prompt_tmp="$(mktemp)"
  printf '%s' "$full_prompt" >"$prompt_tmp"
  # usage:{include:true} is an OPENROUTER extension (per-call cost for the
  # findings-per-dollar leaderboard). Moonshot tolerates it today (live-probed
  # 2026-07-03: normal completion + token usage returned) but it buys nothing
  # there and a stricter OpenAI-compatible endpoint could reject it — build
  # the body per cli, same hygiene as the X-Title gate below (codex P2,
  # PR #29 pass 1; the "fails when selected" wording was falsified by the
  # live probe, the cross-provider-leakage hygiene stands).
  #
  # response_format:{type:"json_object"} forces machine-parseable output on
  # BOTH branches (OpenRouter's own extension, and Moonshot's identical
  # OpenAI-compatible field) — merge_raw_findings.sh depends on this lane
  # answering in the findings.json shape rather than free prose. This does
  # NOT touch the CLI reviewers (codex/agy/kimi CLI), which have no
  # request-body concept at all.
  #
  # NOT EVERY MODEL ACCEPTS IT. bytedance-seed/seed-2.0-code hard-400s with
  # `InvalidParameter: response_format.type ... json_object is not supported by
  # this model`. The `seed` seat was added 2026-08-14 and failed rc=1 with zero
  # bytes on all 6 dispatches it ever got -- for 8 days, while carrying
  # draw_boost 2.5, so it was PREFERENTIALLY drawn into rounds it could not
  # contribute to. It read as reviewer flakiness; it was an unsupported request
  # field. Seats that reject it set `"supports_json_object": false` in the
  # profile and get the field omitted; the JSON findings suffix is still in the
  # prompt, so they usually answer in-shape anyway, and merge_raw_findings.sh
  # already lists anything unparseable as `unparsed:` for manual extraction
  # rather than losing it. (Found by the PR #64 cross-review round.)
  local want_json; want_json="$(profile_flag "$slug" supports_json_object true)"
  local rf_args=()
  if [[ "$want_json" == "true" ]]; then
    rf_args=(--argjson rf '{"type":"json_object"}')
  elif [[ "$want_json" == "false" ]]; then
    rf_args=(--argjson rf 'null')
    echo "$slug: response_format omitted (profile says this model rejects json_object)" >&2
  else
    # Anything that is neither true nor false is a typo, not an opt-out. Silently
    # treating it as one would drop the JSON contract for a seat whose author
    # thought they had enabled it. (kimi, PR #64 delta round.)
    rf_args=(--argjson rf '{"type":"json_object"}')
    echo "WARN: $slug: supports_json_object is '$want_json' (expected true/false) — treating as true" >&2
  fi
  local resp_file="$out/${slug}.response.json"
  local tl_used=false api_failure_kind=""
  if [[ "$tl_mode" != "off" ]]; then
    # ── tool loop (lib_tool_loop.sh) ── multi-turn; the library owns the
    # request/response files per turn and leaves <slug>.request.json /
    # <slug>.response.json pointing at the last turn. Usage is summed over
    # every turn into TL_COST/TL_TOKP/TL_TOKC — the last response alone would
    # under-bill the seat on the leaderboard.
    # rf_args is (--argjson rf <value>): the value is index 2, not 1. Reading
    # index 1 compared the literal name "rf" against "null", never matched,
    # and shipped response_format to every tool-loop seat — including seed,
    # whose profile opts out and which OpenRouter 400s on it. The single-shot
    # branch below was never affected (it passes the array to jq whole).
    # Found by the PR #99 cross-review round, 2026-08-27.
    local rf_json='{"type":"json_object"}'
    [[ "${rf_args[2]:-}" == "null" ]] && rf_json="null"
    # Wall budget for a tool-armed lane (#159). The seat's timeout_s is a
    # single-shot number; the loop makes up to max_steps+1 calls and each one
    # re-sends the whole prefix, so on a big prompt the flat budget runs out
    # with steps to spare (deepseek on #154 pass 1: 299 KB prompt, 9 turns,
    # 600 s, no output) and the learner demotes the arm for the wrong reason.
    # Same shape as the kimi rule: add per-turn time proportional to prompt
    # size, cap it, and honour an explicit --timeout / --timeout-<seat> verbatim
    # (a smoke run or CI hard cap must win). Profile _synthesis_rules.tool_policy
    # holds the numbers: wall_kb_per_s (prompt KB per extra second per turn,
    # default 4 ≈ 1 s per ~1k tokens) and wall_cap_s.
    local tl_wall_scaled=false _seat_flag="timeout_${slug//-/_}"
    if [[ -z "$timeout_s" && -z "${!_seat_flag:-}" ]]; then
      local _pb _kbps="${CROSS_REVIEW_TOOL_WALL_KB_PER_S:-4}" _cap="${CROSS_REVIEW_TOOL_WALL_CAP_S:-3000}" _scaled
      _pb="$(wc -c <"$prompt_tmp" | tr -d ' ')"
      [[ "$_kbps" =~ ^[0-9]+$ && "$_kbps" -gt 0 ]] || _kbps=4
      [[ "$_cap" =~ ^[0-9]+$ ]] || _cap=3000
      _scaled=$(( timeout_budget + (TL_MAX_STEPS + 1) * (_pb / 1024 / _kbps) ))
      (( _scaled > _cap )) && _scaled=$_cap
      if (( _scaled > timeout_budget )); then
        echo "$slug: $(( _pb / 1024 )) KB prompt × $(( TL_MAX_STEPS + 1 )) turns — budget scaled ${timeout_budget}s → ${_scaled}s" >&2
        timeout_budget=$_scaled; tl_wall_scaled=true
      fi
    fi
    tool_loop_run "$slug" "$model" "$cli" "$endpoint" "$key" "$timeout_budget" \
      "$prompt_tmp" "$rf_json" "$tl_mode" "$out" "$repo_root_tl"
    rc=$?
    tl_used=true
    api_failure_kind="${TL_FAILURE_KIND:-}"
    rm -f "$prompt_tmp"
  else
  if [[ "$cli" == "openrouter" ]]; then
    jq -n --rawfile p "$prompt_tmp" --arg m "$model" "${rf_args[@]}" \
      '{model: $m, messages: [{role: "user", content: $p}], stream: false,
        usage: {include: true}}
       + (if $rf == null then {} else {response_format: $rf} end)' >"$body_file"
  else
    jq -n --rawfile p "$prompt_tmp" --arg m "$model" "${rf_args[@]}" \
      '{model: $m, messages: [{role: "user", content: $p}], stream: false}
       + (if $rf == null then {} else {response_format: $rf} end)' >"$body_file"
  fi
  rm -f "$prompt_tmp"

  # The Authorization header reaches curl on STDIN — never argv, never disk.
  #
  # Not argv: that is world-visible via `ps` for the duration of the call, same
  # rationale as the kimi stdin-prompt rule (kimi finding, PR #18 pass 1).
  #
  # Not disk: it previously went through a 0600 `--config` file removed right
  # after curl returned, which covers every path except the one that matters.
  # When the lap is KILLED mid-call the `rm` never runs, and a live bearer
  # token stays in the run dir indefinitely. Found 2026-08-10 after a failed
  # kimi3 lap left one behind; 14 had accumulated across historical run dirs.
  # Cleaning up more carefully was the smaller fix — writing the secret to a
  # temp file at all is the failure mode, so stdin removes it outright.
  # X-Title is OpenRouter-specific attribution metadata — don't send it to
  # other OpenAI-compatible endpoints (kimi27 Low, its first sampled finding).
  local -a title_header=()
  [[ "$cli" == "openrouter" ]] && title_header=(-H "X-Title: cross-review")
  printf 'header = "Authorization: Bearer %s"\n' "$key" \
  | curl -sS --max-time "$timeout_budget" \
    --config - \
    -H "Content-Type: application/json" \
    ${title_header[@]+"${title_header[@]}"} \
    -d @"$body_file" \
    "$endpoint" \
    >"$resp_file" 2>"$out/${slug}.stderr"
  rc=$?
  # curl exits 28 on --max-time; normalize to 124 so meta.timed_out and the
  # retry policy treat it exactly like a coreutils timeout.
  [[ $rc -eq 28 ]] && rc=124
  # Same classification as the tool loop (lib_tool_loop.sh
  # tl_classify_api_error): the learner must not read a billing outage as
  # the off arm failing either.
  [[ $rc -ne 0 && $rc -ne 124 ]] && api_failure_kind="transport_error"
  if [[ $rc -eq 0 ]]; then
    local api_error
    api_error="$(jq -r '.error.message // empty' "$resp_file" 2>/dev/null)"
    if [[ -n "$api_error" ]]; then
      echo "$slug: $cli API error: $api_error" >>"$out/${slug}.stderr"
      api_failure_kind="$(tl_classify_api_error "$resp_file")"
      rc=1
    else
      jq -r '.choices[0].message.content // empty' "$resp_file" >"$out/${slug}.stdout" 2>>"$out/${slug}.stderr" || rc=1
    fi
  fi
  fi  # tool loop / single shot
  end=$(date +%s)
  local timed_out="false"
  [[ $rc -eq 124 || $rc -eq 137 ]] && timed_out="true"  # 137 = timeout -k SIGKILL escalation (codex P2, PR #18 pass 3)
  local bytes
  bytes=$(output_bytes_of "$out/${slug}.stdout")
  # rc=0 with empty content is still a failure (filtered/refused/odd response)
  # — rc=5 keeps it out of any_ok and lets retry_reviewer take one more swing.
  [[ $rc -eq 0 && "$bytes" -eq 0 ]] && rc=5
  local fk_json="null"
  if [[ $rc -eq 0 && "$bytes" -gt 0 ]] && output_degenerate "$out/${slug}.stdout"; then
    echo "$slug: output is a degenerate repetition loop (gzip ratio >15:1) — classifying as failed" >&2
    fk_json='"degenerate_output"'
    rc=5
  elif [[ $rc -eq 0 && "$bytes" -gt 0 ]] && output_empty_result "$out/${slug}.stdout" \
         "$([[ "$tl_used" == true ]] && echo $(( TL_C_READ + TL_C_SEARCH + TL_C_LIST + TL_C_CHECK + TL_C_UNKNOWN )))"; then
    echo "$slug: empty-findings reply with no work shown (stub/{}/0 tool calls) — classifying as failed, not a clean vote" >&2
    fk_json='"empty_result"'
    rc=5
  elif [[ $rc -eq 0 && "$bytes" -gt 0 ]] && output_no_verdict "$out/${slug}.stdout"; then
    echo "$slug: output is preamble-only (<512B, no severity or clean-verdict marker) — classifying as failed" >&2
    fk_json='"no_verdict_output"'
    rc=5
  elif [[ $rc -ne 0 && "$timed_out" == false && -n "$api_failure_kind" ]]; then
    fk_json="\"$api_failure_kind\""
    # A plan wall (Z.ai 1308/1310 for glm-coding, a fixed baseline) is said
    # out loud, with its reset time, exactly like codex's — otherwise a round
    # that lost a baseline reads as a quiet one. The message is read from the
    # tool loop's TL_API_ERROR or the single-shot response, whichever ran.
    if [[ "$api_failure_kind" == "quota_exhausted" ]]; then
      local q_msg="" q_reset
      # TL_API_ERROR is global and never cleared on the single-shot arm, so
      # it is read only when the tool loop actually ran this call.
      [[ "$tl_used" == true ]] && q_msg="${TL_API_ERROR:-}"
      [[ -n "$q_msg" ]] || q_msg="$(jq -r '.error.message // empty' "$resp_file" 2>/dev/null)"
      q_reset="$(printf '%s' "$q_msg" | grep -oiE 'resets? at [^."]+' | head -1 | sed -E 's/^[Rr][Ee][Ss][Ee][Tt][Ss]? [Aa][Tt] //')"
      printf '%s\n' "${q_reset:-reset time not reported}" >"$out/${slug}.quota_exhausted"
      echo "$slug: plan limit reached — drops out of this round (resets ${q_reset:-at an unreported time})" >&2
    fi
  fi
  # Cost accounting (fugu lesson, PR #20): usage:{include:true} makes OR
  # return authoritative per-call cost; recording it in meta → runlog lets
  # the leaderboard weight findings-per-dollar, so a 100x-priced reviewer
  # is visible in telemetry instead of only on a billing dashboard. Null
  # (older entries, failed calls, providers that omit usage) degrades to 0.
  local cost_json="null" tokp_json="null" tokc_json="null"
  local tokcached_json="null" tokcw_json="null" provider_json="null"
  if [[ -s "$resp_file" ]]; then
    # jq type check instead of a permissive bash regex (nemotron, PR #28
    # pass 1): anything non-numeric — strings, objects, corrupt provider
    # output — degrades to null. Field is `.usage.cost` per a REAL captured
    # response (fugu, runs/…-pr18…/raw/fugu.response.json), not total_cost.
    cost_json="$(jq -r '.usage.cost | if type=="number" then tostring else "null" end' "$resp_file" 2>/dev/null || echo null)"
    tokp_json="$(jq -r '.usage.prompt_tokens | if type=="number" then tostring else "null" end' "$resp_file" 2>/dev/null || echo null)"
    tokc_json="$(jq -r '.usage.completion_tokens | if type=="number" then tostring else "null" end' "$resp_file" 2>/dev/null || echo null)"
    # Prompt-cache hit/write counters (usage.prompt_tokens_details, the
    # OpenRouter-normalised shape every host reports; absent → null) and the
    # upstream host that answered. These are what "is caching working" is
    # measured from — before 2026-08-28 the numbers sat in every response
    # file and nothing recorded them (analysis had to jq the raw dir by hand).
    tokcached_json="$(jq -r '.usage.prompt_tokens_details.cached_tokens | if type=="number" then tostring else "null" end' "$resp_file" 2>/dev/null || echo null)"
    tokcw_json="$(jq -r '.usage.prompt_tokens_details.cache_write_tokens | if type=="number" then tostring else "null" end' "$resp_file" 2>/dev/null || echo null)"
    provider_json="$(jq -c '.provider | if type=="string" then . else null end' "$resp_file" 2>/dev/null || echo null)"
    # A response file that is non-empty but holds NO JSON value — the
    # whitespace keepalives a streaming provider sends before curl's 600s
    # timeout fires — makes jq print NOTHING and exit 0, so `|| echo null`
    # never runs and the printf below splices `"cost_usd": ,` into meta.json.
    # Every consumer then fails to parse the one sample the leaderboard most
    # needs (a timeout). Observed twice 2026-08-26 (deepseek, nemotron); #74.
    cost_json="${cost_json:-null}"; tokp_json="${tokp_json:-null}"; tokc_json="${tokc_json:-null}"
    tokcached_json="${tokcached_json:-null}"; tokcw_json="${tokcw_json:-null}"; provider_json="${provider_json:-null}"
  fi
  if [[ "$tl_used" == true ]]; then
    cost_json="${TL_COST:-null}"; tokp_json="${TL_TOKP:-null}"; tokc_json="${TL_TOKC:-null}"
    tokcached_json="${TL_TOKCACHED:-null}"; tokcw_json="${TL_TOKCW:-null}"
    provider_json="$(jq -n --arg p "${TL_PROVIDER:-null}" 'if $p == "null" or $p == "" then null else $p end')"
  fi
  # A retried attempt overwrites meta — but attempt 1's spend was real money
  # (a charged response classified degenerate/no-verdict still billed).
  # Accumulate across attempts so the leaderboard sees true per-run cost
  # (codex P2, PR #28 pass 1).
  if [[ "${CROSS_REVIEW_ATTEMPT:-1}" -gt 1 && -f "$out/${slug}.meta.json" ]]; then
    local prior_cost
    prior_cost="$(jq -r '.cost_usd | if type=="number" then tostring else "0" end' "$out/${slug}.meta.json" 2>/dev/null || echo 0)"
    if [[ "$prior_cost" != "0" ]]; then
      if [[ "$cost_json" == "null" ]]; then
        cost_json="$prior_cost"
      else
        cost_json="$(awk -v a="$cost_json" -v b="$prior_cost" 'BEGIN{printf "%.6f", a + b}')"
      fi
    fi
    # The token counters accumulate the same way, or a retried run's
    # cache-hit rate is computed from the second prompt alone — which is
    # exactly the one most likely to have hit the cache attempt 1 wrote
    # (codex P2, cache-telemetry PR). Integer sums; null + null stays null.
    local _k _prior _cur
    for _k in tokens_prompt tokens_completion tokens_cached tokens_cache_write; do
      _prior="$(jq -r --arg k "$_k" '.[$k] | if type=="number" then tostring else "null" end' "$out/${slug}.meta.json" 2>/dev/null || echo null)"
      _prior="${_prior:-null}"
      [[ "$_prior" == "null" ]] && continue
      case "$_k" in
        tokens_prompt)      _cur="$tokp_json" ;;
        tokens_completion)  _cur="$tokc_json" ;;
        tokens_cached)      _cur="$tokcached_json" ;;
        tokens_cache_write) _cur="$tokcw_json" ;;
      esac
      if [[ "$_cur" == "null" ]]; then _cur="$_prior"; else _cur=$(( ${_cur%%.*} + ${_prior%%.*} )); fi
      case "$_k" in
        tokens_prompt)      tokp_json="$_cur" ;;
        tokens_completion)  tokc_json="$_cur" ;;
        tokens_cached)      tokcached_json="$_cur" ;;
        tokens_cache_write) tokcw_json="$_cur" ;;
      esac
    done
  fi
  # tool_policy {mode, basis} is what tool_policy.sh decided and why;
  # tool_stats is what the loop actually did. Both are the learner's input
  # next round (an "off" run is an explicit off-arm sample, not a gap).
  local tool_stats_json tool_policy_json
  tool_policy_json="$(jq -n -c --arg m "$tl_mode" --arg b "$tl_basis" '{mode:$m, basis:$b}')"
  if [[ "$tl_used" == true ]]; then
    tool_stats_json="$(jq -n -c --arg m "$tl_mode" --argjson steps "${TL_STEPS:-0}" --argjson turns "${TL_TURNS:-0}" \
      --argjson calls "$(tl_calls_json)" --argjson rb "${TL_READ_BYTES:-0}" --argjson be "${TL_BUDGET_EXHAUSTED:-false}" \
      --argjson cr "${TL_CHECK_RAN:-false}" --argjson crc "${TL_CHECK_RC:-null}" --argjson rfd "${TL_RF_DROPPED:-false}" \
      --argjson wf "${TL_WALL_FORCED:-false}" --argjson tmax "${TL_TURN_MAX_S:-0}" --argjson wsc "${tl_wall_scaled:-false}" \
      '{mode:$m, steps:$steps, turns:$turns, calls:$calls, read_bytes:$rb, budget_exhausted:$be, check_ran:$cr, check_rc:$crc, rf_dropped:$rfd, wall_forced:$wf, turn_max_s:$tmax, wall_scaled:$wsc}')"
  else
    tool_stats_json='{"mode":"off"}'
  fi
  # The whole-file paste count only applies when the paste happened: in
  # CROSS_REVIEW_TOOL_CONTEXT=diff the tool arms drop it.
  local ctx_n=0 ctx_o=0
  if [[ "$context_access" == file_context || ( "$tl_mode" != off && "$tool_context" == files && "$context_mode" == files ) ]]; then
    ctx_n="$context_files_included"; ctx_o="$context_files_omitted"
  fi
  printf '{"exit_code": %d, "duration_s": %d, "timed_out": %s, "output_bytes": %s, "truncated": %s, "total_diff_lines": %d, "attempt": %d, "timeout_budget_s": %d, "model": "%s", "cli": "%s", "failure_kind": %s, "wall_over_budget": %s, "cost_usd": %s, "tokens_prompt": %s, "tokens_completion": %s, "tokens_cached": %s, "tokens_cache_write": %s, "upstream_provider": %s, "context_access": "%s", "context_files": %d, "context_files_omitted": %d, "tool_policy": %s, "tool_stats": %s, "context_mode": %s}\n' \
    "$rc" "$((end - start))" "$timed_out" "$bytes" "$truncated" "${total_lines:-0}" "${CROSS_REVIEW_ATTEMPT:-1}" "$timeout_budget" "$model" "$cli" "$fk_json" "$(wall_over_budget "$((end - start))" "$timeout_budget")" "$cost_json" "$tokp_json" "$tokc_json" \
    "$tokcached_json" "$tokcw_json" "$provider_json" \
    "$context_access" "$ctx_n" "$ctx_o" "$tool_policy_json" "$tool_stats_json" "$(context_mode_json "$context_access")" >"$out/${slug}.meta.json"
  return "$rc"
}

# agy_soft_denied <agy_log> <stderr_file> — true when agy produced nothing
# because headless print mode auto-denied a tool confirmation it could not
# prompt for (agy >=1.1.3). Matched on ASCII-only substrings: agy's stderr
# renders an em-dash mid-sentence, so anchoring on the punctuation would be
# encoding-fragile. Either channel alone is sufficient — which one carries the
# message varies by agy build.
agy_soft_denied() {
  local log="$1" err="$2"
  [[ -f "$log" ]] && grep -q 'soft-denying tool confirmation' "$log" 2>/dev/null && return 0
  [[ -f "$err" ]] && grep -q 'permission that headless mode cannot prompt for' "$err" 2>/dev/null && return 0
  [[ -f "$log" ]] && grep -q 'permission that headless mode cannot prompt for' "$log" 2>/dev/null && return 0
  return 1
}

# NOTE ON THE STRING MATCHERS BELOW: agy_soft_denied/agy_print_timeout key off
# agy's human-readable output, verified against agy 1.1.8-1.1.10. A future
# wording change does not break the run — it degrades that failure back to the
# generic empty_output/failed bucket, which reads as "re-auth" when the truth is
# something else. If a lap starts failing with a null failure_kind, diff agy's
# current stderr against these strings before believing the bucket (kimi Low,
# PR #41 pass 1).
# agy_print_timeout <stderr_file> — true when agy gave up waiting for the model
# and exited on its OWN --print-timeout rather than being killed by the wrapper.
# Signature (verified 2026-08-03, agy 1.1.8): rc=1, 0 bytes stdout, stderr is
# exactly `Error: timeout waiting for response`, and coreutils `timeout` never
# fires (so rc is 1, not 124, and the old code left failure_kind=null). This is
# the gemini-pro "attempt 1 empty, attempt 2 fine" flake: Gemini Pro-class models at High
# effort routinely needs 300-400s on a 100KB prompt, so a budget whose internal
# timeout lands near that mark loses the race intermittently. The remedy is a
# bigger --timeout-gemini-pro, NOT re-auth — which is exactly what the
# empty_output bucket would have told the operator to do.
agy_print_timeout() {
  local err="$1"
  [[ -f "$err" ]] && grep -q 'timeout waiting for response' "$err" 2>/dev/null && return 0
  return 1
}

# agy_model_unrecognized <stderr_file> — true when agy refused the --model string.
# Signature (verified 2026-12-21, agy 1.6.1): rc=1 in ~2s, 0 bytes stdout, stderr
# `error: invalid model selection (--model "..." --effort ""): model ... is not
# recognized as a known model or custom model in settings`. Both halves must be
# on one line: agy's "--effort is not supported" refusal shares the first half.
agy_model_unrecognized() {
  local err="$1"
  [[ -f "$err" ]] && grep -Eq 'invalid model selection.*is not recognized' "$err" 2>/dev/null
}

# run_agy_reviewer: the agy lane body. Since 2026-11-14 only gemini-pro uses it
# (antigravity retired); it stays parameterised by slug/--model/timeout.
# POLICY: no OpenRouter fallback for first-party laps — on quota/panic the lap
# fails honestly and roster rotation covers the gap on subsequent runs. Args:
#   $1 slug   (gemini-pro)
#   $2 model  (exact `agy models` display name)
#   $3 timeout_budget (seconds)
run_agy_reviewer() {
  local slug="$1" model="$2" timeout_budget="$3"

  if [[ -z "$model" ]]; then
    echo "$slug: no model configured — add \"model\" to references/reviewer_profiles.json (this script keeps no fallback copy)" >&2
    printf '{"exit_code": 2, "duration_s": 0, "timed_out": false, "output_bytes": 0, "attempt": %d, "timeout_budget_s": %d, "model": "", "cli": "%s", "failure_kind": "no_model_configured", "context_mode": "tools"}\n' \
      "${CROSS_REVIEW_ATTEMPT:-1}" "$timeout_budget" "agy" >"$out/${slug}.meta.json"
    return 2
  fi

  # Quota sentinel: the Google "Individual quota" resets on a ~2-day cadence —
  # it will NOT recover within this run. If an earlier attempt already hit the
  # wall, don't burn another agy call.
  if [[ -f "$out/agy.quota_exhausted" ]]; then
    echo "$slug: agy quota already exhausted this run ($(cat "$out/agy.quota_exhausted" 2>/dev/null)) — skipping agy" >&2
    printf '{"exit_code": 3, "duration_s": 0, "timed_out": false, "output_bytes": 0, "attempt": %d, "timeout_budget_s": %d, "model": "%s", "cli": "agy", "failure_kind": "quota_exhausted", "agy_call_skipped": true, "context_mode": "tools"}\n' \
      "${CROSS_REVIEW_ATTEMPT:-1}" "$timeout_budget" "$model" >"$out/${slug}.meta.json"
    return 3
  fi
  # Real flag surface (from `agy --help`, agy 1.0.9):
  #   -p / --print / --prompt        : non-interactive single-shot mode.
  #   --model <name>                 : exact display name from `agy models`.
  #                                    Unknown name => exit 1, "invalid model
  #                                    selection" (agy 1.6.1); older versions
  #                                    silently served their default (Flash).
  #   --print-timeout <dur>          : in-CLI timeout (default 5m), Go duration
  #                                    syntax. Set just under the wrapper timeout
  #                                    so agy exits cleanly rather than being
  #                                    hard-killed mid-write (losing partial out).
  #   --sandbox                      : terminal restrictions enabled (closest
  #                                    thing to read-only; restricts the shell
  #                                    tool sandbox). We also prompt-instruct
  #                                    "no edits" as a backstop.
  #   --dangerously-skip-permissions : NOT used — a reviewer that auto-approves
  #                                    writes defeats the point.
  #   --log-file <path>              : pin agy's own log next to our outputs.
  # Auth: one-time `agy login` (or any interactive `agy -p`) in a TTY; OAuth
  # state persists. Empty stdout usually means auth expired — re-auth, don't
  # bump the timeout.
  local start end rc
  start=$(date +%s)
  # --add-dir (below): agy's sandbox starts the model in its OWN scratch dir
  # (~/.gemini/antigravity-cli/scratch), NOT the repo. Without the repo in the
  # workspace the model can't see any file and goes hunting with `find` /
  # `git rev-parse` — a "command" permission request that headless mode
  # soft-denies, killing the whole run at 0 bytes (2026-07-31 repro; see
  # docs/investigation-agy-empty-output.md). Handing it the repo root removes
  # the reason to shell out at all.
  local repo_root
  repo_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
  local diff_summary diff_full
  diff_summary="$(git diff --stat "$base"...HEAD ${ps_args[@]+"${ps_args[@]}"} 2>/dev/null | head -50 || true)"
  local snapshot_path="" using_snapshot=false
  if snapshot_path="$(snapshot_for "$slug")"; then
    using_snapshot=true
  fi
  # Context block uses the same XML-ish <snapshot>/<diff> tag scheme as
  # run_kimi and run_openrouter_reviewer, with the closing-tag defuse: a
  # markdown fence closes early when the embedded content itself contains a
  # triple-backtick line — which diffs and snapshots legitimately do — and an
  # early-closed fence doubles as a prompt-injection surface (cross-review
  # 2026-08-03, kimi+nemotron convergent Medium).
  #
  # The while-loop is the agy-only snapshot size gate. agy's -p is argv-only
  # (no stdin or prompt-file mode — references/cli_flags.md; stdin must stay
  # closed or agy blocks), and the argv guard below truncates the assembled
  # prompt at 100KB. Silently truncating a snapshot would break
  # --snapshot-dir's "passed whole" contract (cross-review 2026-08-03, codex
  # High), so the gate measures the FULL assembled prompt — not the snapshot
  # file against an assumed scaffolding headroom, which both refuses
  # snapshots that actually fit and admits ones the guard then silently
  # truncates (pass-2, codex P1) — and on overflow refuses the snapshot
  # LOUDLY, then loops once more to rebuild on the raw-diff path, whose
  # truncation behavior is pre-existing and documented. Runs at most twice.
  local context_label context_tag_open context_tag_close context_intro
  local full_prompt prompt_bytes
  while :; do
  if [[ "$using_snapshot" == true ]]; then
    diff_full="$(cat "$snapshot_path" 2>/dev/null || true)"
    # Defuse a literal closing tag inside untrusted snapshot content — same
    # guard as run_kimi/run_openrouter_reviewer.
    diff_full="${diff_full//<\/snapshot>/< /snapshot>}"
    context_label="Code context snapshot (from $(basename "$snapshot_path"), pre-built by repomix-handoff):"
    context_tag_open="<snapshot>"
    context_tag_close="</snapshot>"
    context_intro="A pre-built code context snapshot is included above (already token-budgeted upstream)."
  else
    # Embed the actual diff instead of just making the model go fetch it: agy
    # 1.1.3+ soft-denies Bash/RunCommand tool confirmations in headless print
    # mode (see docs/investigation-agy-empty-output.md) — a reviewer told to
    # "use your file-reading tools to inspect the actual changes" reaches for
    # `git diff` via Bash, gets silently denied, and the conversation ends with
    # zero output (rc=0, 0 bytes — classified downstream as empty_output/rc=5).
    # We already have full shell permission here, so fetch the diff ourselves
    # and hand it over as text. This doesn't require guessing agy's
    # permissions.allow syntax and doesn't touch its global settings.json.
    # unified=50 keeps real context without ballooning the argv-guard below;
    # a reviewer that still wants more (a file's surrounding code, imports)
    # can use its native Read/Glob tools — those are a different permission
    # category than "command" and aren't gated the same way in headless mode.
    diff_full="$(git diff --unified=50 "$base"...HEAD ${ps_args[@]+"${ps_args[@]}"} 2>/dev/null || true)"
    # Defuse a literal </diff> inside untrusted patch content — same guard as
    # run_kimi/run_openrouter_reviewer.
    diff_full="${diff_full//<\/diff>/< /diff>}"
    context_label="Full diff (unified context, against $base):"
    context_tag_open="<diff>"
    context_tag_close="</diff>"
    context_intro="The full diff is included above."
  fi
  # Stable text first, per-round text after the diff — Gemini's implicit
  # cache is prefix-based too (same reasoning as run_openrouter_reviewer).
  full_prompt="$review_prompt

$context_label
$context_tag_open
$diff_full
$context_tag_close

Changed files (diff --stat against $base):
$diff_summary

$context_intro HARD CONSTRAINT: you are running headless with no interactive permission prompt, so ANY shell/terminal command you attempt that is not pre-approved is auto-denied and immediately terminates your run with zero output — the whole review is lost. Do NOT run git, jq, printf, echo, or any other shell command, not even to orient yourself or to validate your own output, and do NOT go looking for the repository — it is already mounted in your workspace at $repo_root. If you need broader context (surrounding code, imports, related logic outside the diff hunks), use your file-reading tools (read/view/search-file) only — those are a different permission category and are not gated this way. Do NOT edit, write, or commit any files — this is a read-only review. Return your findings as prose, organized by severity."

  # ${#var} counts CHARACTERS under a UTF-8 locale, but argv limits are BYTE
  # limits — multibyte-heavy content undercounts by up to 4× (cross-review
  # pass-3, codex P1). Both this gate and the argv guard below measure bytes.
  prompt_bytes="$(printf %s "$full_prompt" | wc -c | tr -d ' ')"
  if [[ "$using_snapshot" == true && "${prompt_bytes:-0}" -gt 100000 ]]; then
    echo "$slug: snapshot $(basename "$snapshot_path") makes the assembled prompt ${prompt_bytes} bytes — exceeds the 100KB argv guard (agy -p is argv-only; MAX_ARG_STRLEN), falling back to the raw diff" >&2
    using_snapshot=false
    continue
  fi
  break
  done

  # argv guard (issue #7): Linux caps a single argv element at ~128KB
  # (MAX_ARG_STRLEN). Embedding the full diff (not just --stat) makes this
  # guard load-bearing rather than defensive-only on large diffs — it still
  # truncates loudly instead of dying opaquely on E2BIG.
  if [[ "${prompt_bytes:-0}" -gt 100000 ]]; then
    echo "$slug: prompt is ${prompt_bytes} bytes — truncating to 100KB to stay under the argv limit (trim references/review_prompt.txt)" >&2
    full_prompt="$(printf %s "$full_prompt" | head -c 100000)

[NOTE: prompt truncated at 100KB by the argv-size guard — the tail of the instructions above may be missing; the cut may split a multibyte character.]"
  fi

  # In-CLI timeout runs 15s UNDER the wrapper budget so agy exits cleanly and
  # flushes partial output instead of being hard-killed by coreutils `timeout`
  # at the same instant. (The old code set them EQUAL — a race the comment
  # above claimed was already avoided.)
  local agy_internal_timeout
  if [[ "$timeout_budget" -gt 30 ]]; then
    agy_internal_timeout="$((timeout_budget - 15))s"
  else
    agy_internal_timeout="${timeout_budget}s"
  fi

  # Per-attempt artifacts: retry_reviewer re-runs this function in place, so a
  # single canonical path means attempt 2 overwrites the only evidence of why
  # attempt 1 failed. Write the agy log to an attempt-stamped path and copy
  # stdout/stderr/log alongside it, then mirror the log to the canonical name
  # the classifier below greps.
  local attempt_n="${CROSS_REVIEW_ATTEMPT:-1}"
  local agy_log_path="$out/${slug}.attempt${attempt_n}.agy.log"
  # A linked worktree's .git is a pointer to <repo>/.git/worktrees/<name>/,
  # OUTSIDE --add-dir "$repo_root". With the shell gated to echo, a model that
  # wants HEAD reads that pointer and follows it, and headless agy auto-denies
  # the read and kills the lap at 0 bytes (#185 pass 1). Add only this
  # worktree's own gitdir — never the common .git — so the workspace stays
  # narrow. "Linked worktree" is "the gitdir is not the common dir": an
  # ordinary checkout's gitdir is the common dir (inside repo_root, or
  # outside it under --separate-git-dir, where mounting it would expose the
  # whole repository's metadata — codex P2, #187).
  local -a agy_dirs=(--add-dir "$repo_root")
  local wt_gitdir wt_common
  wt_gitdir="$(git rev-parse --absolute-git-dir 2>/dev/null || true)"
  wt_common="$(cd "$(git rev-parse --git-common-dir 2>/dev/null || echo /nonexistent)" 2>/dev/null && pwd -P || true)"
  if [[ -n "$wt_gitdir" && -d "$wt_gitdir" && -n "$wt_common" \
        && "$(cd "$wt_gitdir" && pwd -P)" != "$wt_common" ]]; then
    agy_dirs+=(--add-dir "$wt_gitdir")
  fi
  run_with_timeout "$timeout_budget" agy \
    --model "$model" \
    --sandbox \
    "${agy_dirs[@]}" \
    --print-timeout "$agy_internal_timeout" \
    --log-file "$agy_log_path" \
    -p "$full_prompt" \
    >"$out/${slug}.stdout" 2>"$out/${slug}.stderr" </dev/null
  rc=$?
  cp -f "$agy_log_path" "$out/${slug}.agy.log" 2>/dev/null || true
  cp -f "$out/${slug}.stdout" "$out/${slug}.attempt${attempt_n}.stdout" 2>/dev/null || true
  cp -f "$out/${slug}.stderr" "$out/${slug}.attempt${attempt_n}.stderr" 2>/dev/null || true
  end=$(date +%s)
  local timed_out="false"
  [[ $rc -eq 124 || $rc -eq 137 ]] && timed_out="true"  # 137 = timeout -k SIGKILL escalation (codex P2, PR #18 pass 3)
  local bytes
  bytes=$(output_bytes_of "$out/${slug}.stdout")

  # Silent-fallback guard. agy 1.6.1 refuses a string it does not recognise
  # (agy_model_unrecognized below), but older versions quietly served the
  # default (Flash), so there a renamed model would
  # turn the deep Pro lap into a second Flash lap with nobody the wiser and the
  # round would lose the provider diversity it is paying for. agy 1.1.10 already
  # renamed the `agy models` listing out from under the detection grep, so this
  # is a live risk, not a hypothetical. Read back what agy actually resolved;
  # only warn when the log names a DIFFERENT model, so a future log-format
  # change degrades to silence rather than false alarms.
  local resolved_model=""
  if [[ -f "$agy_log_path" ]]; then
    resolved_model="$(grep -o 'Resolving model .*' "$agy_log_path" 2>/dev/null | tail -1 | sed 's/^Resolving model //')"
    if [[ -n "$resolved_model" && "$resolved_model" != "$model" ]]; then
      echo "WARN: $slug asked agy for \"$model\" but agy resolved \"$resolved_model\" — agy silently falls back to its default on an unrecognised model string. Check \`agy models\` and update the model strings in run_reviewers.sh." >&2
    fi
  fi

  # Classify the failure from agy's own log. On the observed failure modes
  # (2026-07-01) stdout AND stderr are both empty — the .agy.log is the only
  # place agy says what actually happened:
  #   quota_exhausted — "RESOURCE_EXHAUSTED (code 429): Individual quota
  #                     reached ... Resets in Nh" AND agy exits 0 with empty
  #                     stdout in ~5s. Without this check the run counted as
  #                     "ok" and synthesis silently lost the Gemini vote.
  #                     (Quota lines can also appear in the log of a run that
  #                     still produced output — intermittent 429s — so quota
  #                     only classifies when the run produced nothing.)
  #   agy_panic       — Go SIGSEGV in agy's RunCommandHandler (upstream bug,
  #                     seen on agy ≤1.0.15); exit 2, ~20-45s, empty output.
  #                     Flaky, so the agy retry is still worth one attempt.
  #   headless_permission_denied
  #                   — rc=0, 0 bytes, and agy's own log/stderr names the
  #                     cause: a Bash/RunCommand tool confirmation was
  #                     soft-denied because headless print mode can't prompt
  #                     (agy ≥1.1.3). stderr: `jetski: no output produced — a
  #                     tool required the "command" permission that headless
  #                     mode cannot prompt for`; log:
  #                     `Print mode: soft-denying tool confirmation`. See
  #                     docs/investigation-agy-empty-output.md. The PreToolUse
  #                     gate installed before dispatch exists precisely so this
  #                     can never fire — if it does, the gate failed to install
  #                     (check the WARN about `command(echo)` in
  #                     ~/.gemini/antigravity-cli/settings.json) rather than
  #                     re-running `agy login`. Split out from empty_output
  #                     (2026-07-20) because the two have opposite remedies
  #                     and conflating them got the Gemini seats written off
  #                     as dead when they were merely gagged.
  #   model_unrecognized
  #                   — rc=1 in seconds, 0 bytes, stderr "invalid model
  #                     selection ... is not recognized". agy renamed or
  #                     dropped the model: update `routes` in
  #                     reviewer_profiles.json from `agy models`. Not retried,
  #                     the answer cannot change (#273).
  #   print_timeout   — rc=1, 0 bytes, stderr `Error: timeout waiting for
  #                     response`. agy's OWN --print-timeout expired, so
  #                     coreutils `timeout` never fired and rc is 1 rather than
  #                     124. Remedy is a bigger budget, not re-auth; meta marks
  #                     timed_out=true so the runlog's timeout-rate warning
  #                     picks it up.
  #   empty_output    — rc=0, 0 bytes, no quota line, no permission line.
  #                     THIS is the one that usually means expired `agy
  #                     login` auth. Re-auth before suspecting anything else.
  local failure_kind="" quota_resets_in=""
  local agy_log="$out/${slug}.agy.log"
  if [[ $rc -eq 0 && "$bytes" -eq 0 || $rc -ne 0 ]]; then
    # Quota is checked on ANY failure, not just empty output: a nonzero-exit
    # run with partial output whose real cause is quota must still classify
    # and write the sentinel (nemotron finding, PR #18 pass 1). Successful
    # runs (rc=0, bytes>0) never reach this block, so stray intermittent 429
    # lines in a good run's log can't misclassify it.
    if [[ -f "$agy_log" ]] && grep -q 'Individual quota reached' "$agy_log" 2>/dev/null; then
      failure_kind="quota_exhausted"
      quota_resets_in="$(grep -o 'Resets in [0-9hms]*' "$agy_log" 2>/dev/null | tail -1 | sed 's/Resets in //')"
      printf 'resets in %s (observed by %s at %s)\n' "${quota_resets_in:-unknown}" "$slug" "$(date '+%Y-%m-%dT%H:%M:%S')" >"$out/agy.quota_exhausted"
      rc=3
    elif [[ $rc -ne 0 && -f "$agy_log" ]] && grep -q 'panic: runtime error' "$agy_log" 2>/dev/null; then
      failure_kind="agy_panic"
    elif [[ $rc -ne 0 && "$bytes" -eq 0 ]] && agy_model_unrecognized "$out/${slug}.stderr"; then
      failure_kind="model_unrecognized"
      # A cached list that still names this model predates the rename. Drop it,
      # or detection trusts it for the rest of its 6h TTL (#274 pass 1).
      local models_cache="${CROSS_REVIEW_AGY_MODELS_CACHE:-$HOME/.cross-review/cache/agy_models.txt}"
      if agy_model_listed "$models_cache" "$model"; then rm -f "$models_cache" 2>/dev/null || true; fi
      echo "$slug: agy does not recognise the model \"$model\" — it was renamed or dropped. Compare \`agy models\` with gemini-pro.routes in references/reviewer_profiles.json" >&2
    elif [[ "$bytes" -eq 0 ]] && agy_print_timeout "$out/${slug}.stderr"; then
      # agy hit its own --print-timeout. Report it as a timeout (it is one) so
      # the runlog's timeout-rate warning fires and the operator raises the
      # budget, instead of chasing an auth problem that does not exist.
      failure_kind="print_timeout"
      timed_out="true"
      echo "$slug: agy gave up at its internal print-timeout (${agy_internal_timeout}) with no output — raise --timeout-${slug} if this recurs (Gemini Hydrogen at XHigh effort often needs 300-400s)" >&2
    elif [[ $rc -eq 0 && "$bytes" -eq 0 ]] && agy_soft_denied "$agy_log" "$out/${slug}.stderr"; then
      # Gagged, not dead: the seat is authed and in quota, but a tool call it
      # made couldn't be confirmed in headless mode. Distinct remedy from
      # empty_output — see the classification comment above.
      failure_kind="headless_permission_denied"
      rc=5
    elif [[ $rc -eq 0 && "$bytes" -eq 0 ]]; then
      failure_kind="empty_output"
      rc=5
    fi
  elif output_degenerate "$out/${slug}.stdout"; then
    # rc=0 with content that is a repetition loop — same class as glm's
    # PR #25 pass-3 output; do not let it count as a reliable run.
    echo "$slug: output is a degenerate repetition loop (gzip ratio >15:1) — classifying as failed" >&2
    failure_kind="degenerate_output"
    rc=5
  elif output_no_verdict "$out/${slug}.stdout"; then
    # rc=0 with a tiny preamble and no verdict — kimi's PR #2620 class.
    echo "$slug: output is preamble-only (<512B, no severity or clean-verdict marker) — classifying as failed" >&2
    failure_kind="no_verdict_output"
    rc=5
  fi
  local fk_json="null" qr_json="null" rm_json="null" rt_json="null" rr_json="null" dl_json="null"
  # Which route (model:level) the router picked, and which rule fired, so
  # measure_gemini_route.sh can compare routes later. Null off the router.
  if [[ "$slug" == "gemini-pro" ]]; then
    [[ -n "${gemini_pro_route_used:-}" ]] && rt_json="\"$gemini_pro_route_used\""
    [[ -n "${gemini_pro_route_reason:-}" ]] && rr_json="\"$gemini_pro_route_reason\""
    [[ -n "${gemini_pro_diff_lines:-}" ]] && dl_json="$gemini_pro_diff_lines"
  fi
  [[ -n "$resolved_model" ]] && rm_json="\"$resolved_model\""
  [[ -n "$failure_kind" ]] && fk_json="\"$failure_kind\""
  [[ -n "$quota_resets_in" ]] && qr_json="\"$quota_resets_in\""
  printf '{"exit_code": %d, "duration_s": %d, "timed_out": %s, "output_bytes": %s, "attempt": %d, "timeout_budget_s": %d, "model": "%s", "cli": "agy", "failure_kind": %s, "quota_resets_in": %s, "wall_over_budget": %s, "model_resolved": %s, "context_access": "workspace_read", "context_mode": "tools", "route": %s, "route_reason": %s, "pass_context": %s, "diff_lines": %s}\n' \
    "$rc" "$((end - start))" "$timed_out" "$bytes" "${CROSS_REVIEW_ATTEMPT:-1}" "$timeout_budget" "$model" "$fk_json" "$qr_json" "$(wall_over_budget "$((end - start))" "$timeout_budget")" "$rm_json" "$rt_json" "$rr_json" "${gemini_pro_pass:-1}" "$dl_json" >"$out/${slug}.meta.json"
  cp -f "$out/${slug}.meta.json" "$out/${slug}.attempt${attempt_n}.meta.json" 2>/dev/null || true
  # No fallback: a failed agy lap stays failed (failure_kind says why). Roster
  # rotation compensates across runs; the leaderboard's reliability signal
  # naturally down-weights a quota-dead lap until it recovers.
  return "$rc"
}

run_gemini_pro() {
  # The one Gemini seat: agy on the router-picked Gemini 4 Argon/Hydrogen model
  # ($gemini_pro_model, resolved from the profile ladder after the codex effort
  # block).
  run_agy_reviewer gemini-pro "$gemini_pro_model" "$gemini_pro_timeout"
}

# The OpenRouter rotation pool — one thin wrapper per slug so retry_reviewer
# (which takes a function name) can drive each identically.
run_glm()      { run_openrouter_reviewer glm      "$glm_model"      "$glm_timeout"; }
run_deepseek() { run_openrouter_reviewer deepseek "$deepseek_model" "$deepseek_timeout"; }
run_mimo()     { run_openrouter_reviewer mimo     "$mimo_model"     "$mimo_timeout"; }
run_minimax()  { run_openrouter_reviewer minimax  "$minimax_model"  "$minimax_timeout"; }
run_qwen()     { run_openrouter_reviewer qwen     "$qwen_model"     "$qwen_timeout"; }
run_devstral() { run_openrouter_reviewer devstral "$devstral_model" "$devstral_timeout"; }
run_laguna()   { run_openrouter_reviewer laguna   "$laguna_model"   "$laguna_timeout"; }
run_kat()      { run_openrouter_reviewer kat      "$kat_model"      "$kat_timeout"; }
run_north()    { run_openrouter_reviewer north    "$north_model"    "$north_timeout"; }
run_nemotron() { run_openrouter_reviewer nemotron "$nemotron_model" "$nemotron_timeout"; }
run_spark()    { run_openrouter_reviewer spark    "$spark_model"    "$spark_timeout"; }
run_seed()     { run_openrouter_reviewer seed     "$seed_model"     "$seed_timeout"; }
run_grok()     { run_openrouter_reviewer grok     "$grok_model"     "$grok_timeout"; }
run_longcat()  { run_openrouter_reviewer longcat  "$longcat_model"  "$longcat_timeout"; }
run_inkling()  { run_openrouter_reviewer inkling  "$inkling_model"  "$inkling_timeout"; }
# glm-coding: the GLM Coding Plan baseline. Same OpenAI-compatible single-turn
# body as the pool, pointed at Z.ai's coding endpoint with cli label "zai" (which
# selects zai_key and is recorded verbatim in meta.json, so a round's cost
# analysis can tell the flat-rate lane apart from the metered `glm` seat).
run_glm_coding() { run_openrouter_reviewer glm-coding "$glm_coding_model" "$glm_coding_timeout" \
                     "$zai_endpoint" zai; }
# kimi27: same OpenAI-compatible single-turn body, direct Moonshot endpoint +
# key. cli label "moonshot" selects the key source and lands in meta.json.
run_kimi27()   { run_openrouter_reviewer kimi27   "$kimi27_model"   "$kimi27_timeout" \
                   "https://api.moonshot.ai/v1/chat/completions" moonshot; }
# kimi3: same direct-Moonshot lane as kimi27, pointed at the K3 flagship
# (released 2026-07-16; added as a rotation seat 2026-07-18).
run_kimi3()    { run_openrouter_reviewer kimi3    "$kimi3_model"    "$kimi3_timeout" \
                   "https://api.moonshot.ai/v1/chat/completions" moonshot; }

run_kimi() {
  local start end rc
  start=$(date +%s)
  # kimi (Moonshot's Kimi Code CLI) against Moonshot's OpenAI-compatible endpoint.
  #
  # We deliberately run kimi in single-turn, no-tools mode: pipe the full diff
  # inline and instruct the model not to call any tools. Why:
  #   (a) kimi-k2.5's thinking mode + multi-turn tool calls requires threading
  #       `reasoning_content` between turns, and the `openai_legacy` adapter
  #       doesn't preserve it — the second turn fails with "thinking is enabled
  #       but reasoning_content is missing".
  #   (b) Single-turn with thinking-on gives better review quality than
  #       multi-turn with thinking-off.
  #   (c) Code review is fundamentally a single-turn task: the diff IS the
  #       input. codex and antigravity already do the agentic file-roaming;
  #       kimi fills a different niche — deep reasoning on the diff as given.
  #
  # --plan: defense in depth (can't edit files even if it tried).
  # --print: non-interactive. Implies --yolo.
  # --quiet: final assistant message only (drops tool-trace noise).
  # Prompt is piped via stdin, NOT argv. Reasons:
  #   - Linux MAX_ARG_STRLEN is 128KB per argument; argv-based prompts would
  #     crash with E2BIG on any diff larger than that (macOS tolerates ~1MB,
  #     which hid the bug in smoke tests).
  #   - Putting the full diff in argv also exposes it via `ps` to other local
  #     users for the duration of the kimi run — a privacy regression vs.
  #     codex/antigravity which don't have this issue.
  # kimi reads stdin as the prompt when --print is set and no -p is given
  # (confirmed: `echo "..." | kimi --print --quiet` works).
  local diff_summary diff_full diff_line_cap truncation_note truncated
  diff_summary="$(git diff --stat "$base"...HEAD ${ps_args[@]+"${ps_args[@]}"} 2>/dev/null | head -50 || true)"
  # Line-based cap (not byte-based): a byte cut can split mid-codepoint and
  # produce invalid UTF-8. 8000 lines keeps us well under k2.5's 256K-token
  # context even for verbose diffs. Over the cap, budgeted_diff packs whole
  # files by priority instead of keeping the first 8000 lines.
  diff_line_cap=8000
  local snapshot_path="" using_snapshot=false
  if snapshot_path="$(snapshot_for kimi)"; then
    using_snapshot=true
  fi
  local total_lines
  if [[ "$using_snapshot" == true ]]; then
    # Pre-built by repomix-handoff and already token-budgeted upstream — skip
    # the line cap and truncation note, pass it whole (SKILL.md step 2.5).
    diff_full="$(cat "$snapshot_path" 2>/dev/null || true)"
    total_lines=0
    truncated=false
    truncation_note=""
  else
    budgeted_diff "$diff_line_cap"
    diff_full="$BD_DIFF"
    total_lines="$BD_TOTAL"
    truncation_note="$BD_NOTE"
    if [[ -n "$BD_NOTE" ]]; then truncated=true; else truncated=false; fi
  fi
  # Wrap the context block in an XML-ish tag rather than a markdown fence.
  # Diffs (and snapshots built from them) can legitimately contain
  # triple-backtick lines (e.g. doc changes that add a fenced code block),
  # which close a markdown fence prematurely and corrupt the prompt.
  # <diff>...</diff> / <snapshot>...</snapshot> has no such collision surface.
  local context_label context_tag_open context_tag_close context_intro
  if [[ "$using_snapshot" == true ]]; then
    # Defuse a literal closing tag inside untrusted snapshot content so it
    # can't close the fence early and inject instructions — same guard as
    # the raw-diff </diff> defuse below (prompt-injection "inj").
    diff_full="${diff_full//<\/snapshot>/< /snapshot>}"
    context_label="Code context snapshot (from $(basename "$snapshot_path"), pre-built by repomix-handoff):"
    context_tag_open="<snapshot>"
    context_tag_close="</snapshot>"
    context_intro="Base your review ONLY on the code context snapshot below."
  else
    # Defuse a literal </diff> inside untrusted patch content so a malicious
    # diff can't close the fence early and inject instructions.
    diff_full="${diff_full//<\/diff>/< /diff>}"
    context_label="Full diff:"
    context_tag_open="<diff>"
    context_tag_close="</diff>"
    context_intro="Base your review ONLY on the diff below."
    if [[ "$context_mode" == "files" ]]; then
      context_intro="Base your review on the diff below, checked against the whole-file contents that follow it."
    fi
  fi
  # Whole changed files after the diff (--context-mode files, the default).
  # Never alongside a snapshot: a snapshot is already the reviewer's whole
  # view, and doubling it would blow the budget the snapshot was built to.
  local files_block="" context_access="diff_only"
  if [[ "$using_snapshot" == true ]]; then
    context_access="snapshot"
  elif [[ "$context_mode" == "files" ]]; then
    files_block="$(context_files_block)"
    context_access="file_context"
  fi
  local doc_note doc_file_list
  # Uncapped, rename-clean, and source-path-preserving by construction — see
  # doc_narrative_risk's comment for why --name-status, not the capped/
  # brace-compressing --stat display used for the prompt body, nor
  # --name-only (which drops a rename's source path).
  doc_file_list="$(git diff --name-status "$base"...HEAD ${ps_args[@]+"${ps_args[@]}"} 2>/dev/null || true)"
  doc_note="$(doc_narrative_note "$doc_file_list")"
  local full_prompt
  # Stable text first, per-round text after the diff — same cache reasoning
  # as run_openrouter_reviewer's prompt block.
  full_prompt="$review_prompt

Do NOT use any file-reading or shell tools. ${context_intro}

$context_label
$context_tag_open
$diff_full
$context_tag_close${files_block}

Changed files (diff --stat against $base):
$diff_summary${truncation_note}${doc_note}

Return your findings as prose, organized by severity (Critical / High / Medium / Low). Reference files and line numbers from the diff headers."

  # kimi-k2.5 thinking mode scales hard with diff size: ~84s p50 on small
  # diffs, but 32-43 min OBSERVED on ~4k-line diffs (2026-07-01, PR #18).
  # Scale the budget rather than truncate the input — quality first; the
  # speed-aware roster draw and incremental re-reviews keep big-diff rounds
  # rare. Empirical rate ≈500s per 1000 diff lines beyond the first 1000.
  local kimi_budget="$kimi_timeout"
  # Scale ONLY when the caller didn't set an explicit cap: --timeout-kimi or
  # --timeout means a smoke run / CI hard cap and must be honored verbatim
  # (codex P2, PR #18 pass 3). Ceiling division per north's pass-3 nit.
  if [[ -z "$timeout_kimi" && -z "$timeout_s" && "${total_lines:-0}" -gt 1000 ]]; then
    kimi_budget=$(( kimi_timeout + 500 * ( (total_lines - 1000 + 999) / 1000 ) ))
    [[ "$kimi_budget" -gt 3000 ]] && kimi_budget=3000
    echo "kimi: ${total_lines}-line diff — budget scaled ${kimi_timeout}s → ${kimi_budget}s" >&2
  fi
  # WHICH MODEL the kimi baseline runs was, until now, the ONE model id in the
  # whole fleet that lived outside this repo: the CLI reads ~/.kimi/config.toml,
  # so reviewer_profiles.json had no `.model` for kimi at all. The baseline's
  # model was therefore invisible to the repo, unpinned by any test, and
  # silently different on any other machine -- the same blind spot that left
  # antigravity on Gemini 3.5 for weeks. `cli_model_alias` pins it here.
  #
  # The value is a config KEY from ~/.kimi/config.toml ([models.<alias>]), not
  # a raw slug -- `kimi -m` resolves aliases, and an unknown one fails fast with
  # "LLM not set" rather than silently running the default. PORTABILITY: the
  # alias must exist in that user's config; when it does not, the lane fails and
  # (with or_fallback enabled) drops to the OpenRouter route for the same model.
  local kimi_alias kimi_model_args=()
  kimi_alias="$(profile_get kimi cli_model_alias)"
  if [[ -n "$kimi_alias" ]]; then
    kimi_model_args=(-m "$kimi_alias")
  fi
  # The kimi CLI applies KIMI_BASE_URL / KIMI_API_KEY / KIMI_MODEL_NAME (and the
  # two KIMI_MODEL_* shape vars) AFTER resolving `-m`, for any provider of type
  # "kimi" -- which the managed Kimi Code provider is. Inherited from an
  # interactive shell they would send the diff to another endpoint or run
  # another model while meta.json still names the pinned alias (codex P2,
  # PR #202). A pin that an env var can move is not a pin: drop them for this
  # one invocation. Via `env -u`, NOT a subshell: env execs the CLI, so the
  # process tree stays worker -> timeout -> kimi and cleanup_pids (which kills
  # the worker's immediate children) still stops the review on INT/TERM. A
  # subshell here put kimi one level deeper and orphaned it (codex P2 + kimi
  # Medium, PR #202 pass 2).
  local kimi_env_drop=() _kv
  if [[ -n "$kimi_alias" ]]; then
    for _kv in KIMI_BASE_URL KIMI_API_KEY KIMI_MODEL_NAME KIMI_MODEL_MAX_CONTEXT_SIZE KIMI_MODEL_CAPABILITIES; do
      if [[ -n "${!_kv:-}" ]]; then
        echo "kimi: ignoring inherited $_kv for this review (the seat is pinned to $kimi_alias)" >&2
        kimi_env_drop+=(-u "$_kv")
      fi
    done
  fi
  run_with_timeout "$kimi_budget" env ${kimi_env_drop[@]+"${kimi_env_drop[@]}"} kimi \
    "${kimi_model_args[@]}" \
    --plan \
    --print \
    --quiet \
    >"$out/kimi.stdout" 2>"$out/kimi.stderr" <<<"$full_prompt"
  rc=$?
  end=$(date +%s)
  # truncated is reported in metadata so downstream synthesizers don't treat a
  # partial review as complete. Convergent finding from both codex and kimi
  # itself in pass 2 of cross-reviewing this skill.
  local timed_out="false"
  [[ $rc -eq 124 || $rc -eq 137 ]] && timed_out="true"  # 137 = timeout -k SIGKILL escalation (codex P2, PR #18 pass 3)
  local bytes
  bytes=$(output_bytes_of "$out/kimi.stdout")
  local fk_json="null"
  # Kimi Code usage limit: the CLI prints a 429 with error type
  # exceeded_current_quota_error and writes no review. Stamp it like codex's
  # wall (sentinel + quota_exhausted) so the retry loop skips the doomed
  # attempt 2 and downstream tools see a failure_kind. Gated on a failed or
  # empty run so a review that merely quotes "429" never self-classifies.
  # Only the quota-specific error type counts: a bare 429 can be a transient
  # throttle, which stays on the normal retry path. The token must sit in the
  # provider's error object ("type": "..."), so a partial review that merely
  # mentions it does not count. grep reads the files
  # itself; piping through cat lets grep -q exit early and SIGPIPE cat, which
  # pipefail turns into a miss.
  if { [[ $rc -ne 0 ]] || [[ "$bytes" -eq 0 ]]; } \
     && grep -qsiE "[\"']type[\"'][[:space:]]*:[[:space:]]*[\"']exceeded_current_quota_error" "$out/kimi.stdout" "$out/kimi.stderr"; then
    printf '%s\n' "reset time not reported" >"$out/kimi.quota_exhausted"
    echo "kimi: usage limit reached (429 exceeded_current_quota_error) — classifying as quota_exhausted" >&2
    fk_json='"quota_exhausted"'
    [[ $rc -eq 0 ]] && rc=5
  elif [[ $rc -eq 0 && "$bytes" -gt 0 ]] && output_degenerate "$out/kimi.stdout"; then
    echo "kimi: output is a degenerate repetition loop (gzip ratio >15:1) — classifying as failed" >&2
    fk_json='"degenerate_output"'
    rc=5
  elif [[ $rc -eq 0 && "$bytes" -gt 0 ]] && output_empty_result "$out/kimi.stdout"; then
    echo "kimi: empty-findings reply with no work shown (stub/{}) — classifying as failed, not a clean vote" >&2
    fk_json='"empty_result"'
    rc=5
  elif [[ $rc -eq 0 && "$bytes" -gt 0 ]] && output_no_verdict "$out/kimi.stdout"; then
    echo "kimi: output is preamble-only (<512B, no severity or clean-verdict marker) — classifying as failed" >&2
    fk_json='"no_verdict_output"'
    rc=5
  fi
  printf '{"exit_code": %d, "duration_s": %d, "timed_out": %s, "output_bytes": %s, "truncated": %s, "total_diff_lines": %d, "diff_line_cap": %d, "attempt": %d, "timeout_budget_s": %d, "failure_kind": %s, "wall_over_budget": %s, "context_access": "%s", "context_files": %d, "context_files_omitted": %d, "context_mode": %s}\n' \
    "$rc" "$((end - start))" "$timed_out" "$bytes" "$truncated" "${total_lines:-0}" "$diff_line_cap" "${CROSS_REVIEW_ATTEMPT:-1}" "$kimi_budget" "$fk_json" "$(wall_over_budget "$((end - start))" "$kimi_budget")" \
    "$context_access" "$([[ "$context_access" == file_context ]] && echo "$context_files_included" || echo 0)" "$([[ "$context_access" == file_context ]] && echo "$context_files_omitted" || echo 0)" \
    "$(context_mode_json "$context_access")" \
    >"$out/kimi.meta.json"
  return "$rc"
}

pids=()
ran=()

# Clean up background reviewers on interrupt. Without this, Ctrl+C on the
# orchestrator exits the parent shell but leaves codex/agy/kimi orphaned,
# burning tokens against APIs nobody is reading any more.
cleanup_pids() {
  [[ ${#pids[@]} -gt 0 ]] || return 0
  local p
  for p in "${pids[@]}"; do
    # Kill the subshell's children first (the `timeout`/CLI process); coreutils
    # `timeout` then signals the actual reviewer binary. Killing only the
    # subshell (as before) left codex/agy/kimi reparented and burning tokens on
    # a programmatic SIGTERM (Ctrl+C happened to work via the tty process group).
    pkill -P "$p" 2>/dev/null || true
    kill "$p" 2>/dev/null || true
  done
}

# ---- agy shell gate ---------------------------------------------------------
# agy ≥1.1.3 soft-denies any "command" permission it cannot prompt for in
# headless mode, and ONE soft-denied command ends the conversation at 0 bytes —
# the whole review is lost. Both Gemini laps reliably reach for a shell
# (`git rev-parse`, `find`, `printf | jq`, `git diff > /tmp/x.patch`,
# `bash tests/run_tests.sh` were all observed on 2026-07-31), so a
# settings.json allow-list is whack-a-mole: the first command outside it is
# fatal. Instead we install a PreToolUse hook that answers every `run_command`
# with allow + an overwrite that swaps the command line for a harmless `echo`.
# No permission is ever requested (the run survives) and no reviewer-authored
# command ever executes (the read-only guarantee holds, unlike
# --dangerously-skip-permissions).
#
# agy discovers hooks at <workspace-root>/.agents/hooks.json ONLY — a temp cwd
# is not scanned (verified: "loaded 0 named hooks") — so the file has to live in
# the repo under review for the duration of the laps. It is installed once
# before dispatch (both laps run concurrently and share it) and removed by the
# same trap that reaps the reviewer pids.
agy_gate_repo_root=""
agy_gate_file=""
agy_gate_backup=""
agy_gate_made_dir=""
agy_gate_lockdir=""
agy_gate_holders=""

# The gate file is shared repo state, so install/remove are reference-counted
# under a lock. Without that, two runs against the SAME repo corrupt each other:
# run A installs, run B backs up A's temporary gate as if it were the user's
# file, A exits and restores the real original (killing B's gate mid-review),
# then B exits and restores A's temporary gate PERMANENTLY — leaving a stale
# hook that rewrites every command to `echo` for every agy session in that repo.
# (codex P2, PR #41 pass 1. Ordinary rounds each get their own worktree so the
# repo root differs, but direct invocations and splitstream shards sharing a
# checkout are exposed.) The lock is an atomic mkdir — flock is not portable to
# the macOS default bash. The holders file names the live runs; the last one out
# restores. Both files live beside hooks.json so any holder can finish the job
# if the run that installed died.
_agy_gate_lock() {
  local n=0
  until mkdir "$agy_gate_lockdir" 2>/dev/null; do
    # Reclaim a lock abandoned by a crashed run rather than blocking forever.
    if [[ -n "$(find "$agy_gate_lockdir" -maxdepth 0 -mmin +10 2>/dev/null)" ]]; then
      # Rename, then delete. `mv` of a directory is atomic, so when two runs
      # both see the same stale lock exactly one wins the rename; the loser
      # falls back to waiting instead of deleting a lock the winner has just
      # re-taken (kimi Medium, PR #41 pass 2). Deleting in place would have
      # that second run remove a live lock.
      if mv "$agy_gate_lockdir" "$agy_gate_lockdir.stale.$$" 2>/dev/null; then
        rm -rf "$agy_gate_lockdir.stale.$$" 2>/dev/null || true
      fi
      continue
    fi
    sleep 0.2
    n=$((n + 1))
    [[ $n -gt 150 ]] && return 1   # 30s
  done
  return 0
}

_agy_gate_unlock() { rmdir "$agy_gate_lockdir" 2>/dev/null || true; }

# Drop PIDs whose process is gone — a crashed holder must not pin the gate in
# the repo forever.
_agy_gate_live_holders() {
  local pid
  while read -r pid; do
    [[ -n "$pid" ]] || continue
    kill -0 "$pid" 2>/dev/null && printf '%s\n' "$pid"
  done <"$1" 2>/dev/null
}

# Emit the gate hooks.json. With jq (always, not just when merging — the
# heredoc path used to interpolate $gate into JSON unescaped, so a path with a
# quote or backslash produced invalid JSON and the gate silently failed to
# install: kimi27 Medium, PR #41 pass 1). The heredoc survives only as the
# no-jq fallback, where that limitation is unavoidable and now documented.
_agy_gate_write() {
  local gate="$1" dest="$2" merge_from="${3:-}"
  local rule='{"cross-review-shell-gate": {"PreToolUse": [{"matcher": "run_command", "hooks": [{"type": "command", "command": $cmd, "timeout": 10}]}]}}'
  if command -v jq >/dev/null 2>&1; then
    if [[ -n "$merge_from" && -f "$merge_from" ]]; then
      jq --arg cmd "$gate" ". + $rule" "$merge_from" >"$dest" 2>/dev/null && return 0
      cp "$merge_from" "$dest" 2>/dev/null || true
      return 1
    fi
    jq -n --arg cmd "$gate" "$rule" >"$dest" 2>/dev/null && return 0
    return 1
  fi
  case "$gate" in
    *'"'*|*'\'*)
      echo "WARN: no jq and the gate path contains a quote or backslash ($gate) — cannot emit valid hooks.json; the agy laps will fail with headless_permission_denied. Install jq." >&2
      return 1 ;;
  esac
  cat >"$dest" <<EOF
{
  "cross-review-shell-gate": {
    "PreToolUse": [
      {
        "matcher": "run_command",
        "hooks": [
          { "type": "command", "command": "$gate", "timeout": 10 }
        ]
      }
    ]
  }
}
EOF
}

install_agy_shell_gate() {
  local gate
  gate="$script_dir/agy_shell_gate.sh"
  if [[ ! -x "$gate" ]]; then
    echo "agy shell gate not found/executable at $gate — the agy laps will die on their first tool call" >&2
    return 0
  fi
  # The gate rewrites every command to `echo`, but agy still permission-checks
  # the rewritten line — so `echo` has to be allow-listed or the laps die at 0
  # bytes exactly as before. BOTH rule kinds are required: agy asks for
  # `command(<target>)` for an ordinary shell step and `unsandboxed(<target>)`
  # when the model escalates outside the sandbox. Missing the second one is
  # what produced the "gemini-pro fails, retry sometimes works" flake — the
  # escalation is the model's choice, so it only bites some runs (verified
  # 2026-08-03: stderr `a tool required the "unsandboxed" permission`). Warn
  # loudly rather than editing a global config behind the user's back.
  local agy_settings="$HOME/.gemini/antigravity-cli/settings.json"
  if [[ -f "$agy_settings" ]]; then
    local missing_rules=""
    grep -q 'command(echo)' "$agy_settings" 2>/dev/null || missing_rules="command(echo)"
    if ! grep -q 'unsandboxed(echo)' "$agy_settings" 2>/dev/null; then
      missing_rules="${missing_rules:+$missing_rules, }unsandboxed(echo)"
    fi
    if [[ -n "$missing_rules" ]]; then
      echo "WARN: $agy_settings is missing permissions.allow rule(s): $missing_rules — agy laps will fail with failure_kind=headless_permission_denied. Add: {\"permissions\": {\"allow\": [\"command(echo)\", \"unsandboxed(echo)\"]}}" >&2
    fi
  fi
  agy_gate_repo_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
  local agents_dir="$agy_gate_repo_root/.agents"
  agy_gate_file="$agents_dir/hooks.json"
  if [[ ! -d "$agents_dir" ]]; then
    mkdir -p "$agents_dir" 2>/dev/null || { agy_gate_file=""; return 0; }
    agy_gate_made_dir=1
  fi
  agy_gate_lockdir="$agents_dir/.cross-review-gate.lock"
  agy_gate_holders="$agents_dir/.cross-review-gate.holders"
  agy_gate_backup="$agents_dir/.cross-review-gate.orig"

  if ! _agy_gate_lock; then
    echo "WARN: another cross-review run has held the agy gate lock at $agy_gate_lockdir for 30s — skipping gate install; the agy laps in this round will likely fail with headless_permission_denied" >&2
    agy_gate_file=""
    return 0
  fi

  local live=""
  [[ -f "$agy_gate_holders" ]] && live="$(_agy_gate_live_holders "$agy_gate_holders")"
  if [[ -z "$live" ]]; then
    # First live holder. THE ORDER MATTERS: when every registered holder has
    # crashed, hooks.json is that dead run's GATE and .orig is the user's real
    # file. Treating the on-disk hooks.json as the original there would copy the
    # gate over the only backup, and this run's own cleanup would then restore
    # the gate permanently — reintroducing the exact bug the refcount fixes
    # (codex P1, PR #41 pass 2). An existing .orig always wins.
    # Which file is the user's? Decide from CONTENT, not from the mere presence
    # of a backup: after a crash the user may have repaired hooks.json
    # themselves, and blindly preferring the orphaned .orig would restore the
    # older file over their newer one (codex P1, PR #41 pass 3). The on-disk
    # file is the stale gate only if it still carries our rule.
    local current_is_gate=""
    if [[ -f "$agy_gate_file" ]] && grep -q 'cross-review-shell-gate' "$agy_gate_file" 2>/dev/null; then
      current_is_gate=1
    fi
    if [[ -f "$agy_gate_backup" && ( -n "$current_is_gate" || ! -f "$agy_gate_file" ) ]]; then
      # Crashed holder: hooks.json is its gate (or it removed the file), so
      # .orig is still the user's real content. Keep the backup as-is.
      _agy_gate_write "$gate" "$agy_gate_file" "$agy_gate_backup" || \
        echo "WARN: could not install the agy shell gate at $agy_gate_file — the agy laps will fail with headless_permission_denied" >&2
    elif [[ -f "$agy_gate_file" ]]; then
      # The current file is the user's — including the case where they edited
      # it after a crash left an orphaned .orig behind. It becomes the original.
      cp "$agy_gate_file" "$agy_gate_backup" || { _agy_gate_unlock; agy_gate_file=""; return 0; }
      _agy_gate_write "$gate" "$agy_gate_file" "$agy_gate_backup" || \
        echo "WARN: could not install the agy shell gate at $agy_gate_file — the agy laps will fail with headless_permission_denied" >&2
    else
      # A failed write here is silent otherwise, and an absent gate means every
      # agy lap dies at 0 bytes (deepseek Medium, PR #41 pass 2).
      _agy_gate_write "$gate" "$agy_gate_file" || \
        echo "WARN: could not install the agy shell gate at $agy_gate_file — the agy laps will fail with headless_permission_denied" >&2
    fi
  fi
  printf '%s\n%s\n' "$live" "$$" | grep -v '^$' >"$agy_gate_holders" 2>/dev/null || true
  _agy_gate_unlock
}

remove_agy_shell_gate() {
  [[ -n "$agy_gate_file" ]] || return 0
  local file="$agy_gate_file"
  agy_gate_file=""   # idempotent: a second call is a no-op even if we bail below
  _agy_gate_lock || {
    echo "WARN: could not take the agy gate lock to clean up $file — remove it by hand if it is still there" >&2
    return 0
  }
  local live="" me="$$"
  [[ -f "$agy_gate_holders" ]] && live="$(_agy_gate_live_holders "$agy_gate_holders" | grep -v "^${me}$" || true)"
  if [[ -n "$live" ]]; then
    # Another run is still reviewing — leave its gate alone.
    printf '%s\n' "$live" >"$agy_gate_holders" 2>/dev/null || true
    _agy_gate_unlock
    return 0
  fi
  rm -f "$agy_gate_holders" 2>/dev/null || true
  if [[ -f "$agy_gate_backup" ]]; then
    # A failed restore silently leaves the user's hooks.json replaced by the
    # gate, so fall back to cp and say so rather than swallowing it (kimi Low,
    # PR #41 pass 1).
    if ! mv "$agy_gate_backup" "$file" 2>/dev/null; then
      cp "$agy_gate_backup" "$file" 2>/dev/null && rm -f "$agy_gate_backup" 2>/dev/null || \
        echo "WARN: could not restore your original $file — a copy is at $agy_gate_backup" >&2
    fi
  else
    rm -f "$file" 2>/dev/null || true
    [[ -n "$agy_gate_made_dir" ]] && rmdir "$agy_gate_repo_root/.agents" 2>/dev/null || true
  fi
  _agy_gate_unlock
}

cleanup_run() {
  cleanup_pids
  remove_agy_shell_gate
  cr_agents_restore
  [[ -n "${bd_scratch:-}" ]] && rm -rf "$bd_scratch"
}
trap cleanup_run EXIT INT TERM
# Where budgeted_diff spools the branch diff. Made here, after the trap is
# set, so every exit removes it. Empty when it cannot be made: budgeted_diff
# then streams the diff and cuts it at the cap.
bd_scratch="$(mktemp -d 2>/dev/null || true)"

IFS=',' read -ra raw_requested <<<"$reviewers"
# Dedup. Without this, `--reviewers codex,codex` spawns two processes writing
# to the same $out/codex.* files concurrently, producing interleaved garbage.
# Bash 3.2 (macOS default /bin/bash) lacks associative arrays — use a
# delimited string instead.
requested=()
seen=","
for r in "${raw_requested[@]}"; do
  # Strip surrounding whitespace — `--reviewers "codex, antigravity"` with a
  # space after the comma used to produce " antigravity" which failed to
  # match any case.
  r="${r#"${r%%[![:space:]]*}"}"
  r="${r%"${r##*[![:space:]]}"}"
  [[ -z "$r" ]] && continue
  [[ "$seen" == *",$r,"* ]] && continue
  seen="$seen$r,"
  requested+=("$r")
done

# Stagger spawns by 2s. Launching all reviewers at t=0 means concurrent
# auth handshakes and simultaneous first requests against shared upstream
# endpoints, which reliably flakes the Gemini-family and kimi clients.
# A small offset lets each initial handshake settle before the next starts.
# NOTE: gemini-pro hits Google via agy (antigravity, the second agy lap, was
# retired 2026-11-14); the stagger still softens the handshake against the
# codex/kimi/OpenRouter lanes starting alongside it.
stagger_s=2

# Warn about model slugs that have been delisted upstream before spending a
# round on them. Advisory and cached (24h) — a dead slug otherwise shows up as a
# 1-second 404 that reads like reviewer flakiness rather than stale config.
for r in "${requested[@]}"; do
  case "$r" in
    glm|deepseek|mimo|minimax|qwen|devstral|laguna|kat|north|nemotron|spark|seed|grok|longcat|inkling)
      bash "$script_dir/validate_or_models.sh" --no-fetch 2>&1 >/dev/null | head -5 >&2 || true
      break ;;
  esac
done

# A full-diff round into an --out that an earlier path-scoped round used.
# post_comment.sh posts a run dir as scoped when any lane in it carries `paths`
# (it cannot tell a leftover from a deliberate single-lane re-run), so such a
# round is kept off the merge gate by a lane it never ran.
#
# stale_scoped_lanes prints those lanes, comma-separated. It looks where
# post_comment.sh looks: with `--out <run-dir>/raw` that is --out and its
# parent, with `--out <run-dir>` it is --out and raw/ under it.
stale_scoped_lanes() {
  local d pre mf found=""
  local dirs=("$out|" "$out/raw|raw/")
  [[ "$(basename "$out")" == raw ]] && dirs+=("$(dirname "$out")|../")
  for d in "${dirs[@]}"; do
    pre="${d#*|}"; d="${d%|*}"
    for mf in "$d"/*.meta.json; do
      [[ -f "$mf" ]] || continue
      jq -e '(.paths? // empty) | arrays | length > 0' "$mf" >/dev/null 2>&1 || continue
      found="${found:+$found, }$pre$(basename "$mf")"
    done
  done
  printf '%s' "$found"
}
# Said here, before any reviewer is launched, because this is the last point at
# which the round can still be stopped and pointed at a fresh --out. It names
# the roster's own lanes too: a roster lane's name on a file does not mean this
# round replaces it (the lane may be skipped or die before writing, and an
# attempt file outlives a run that needs no retry), so nothing is assumed
# replaced. The check after the round says what was actually left.
if [[ -z "$paths_list" ]]; then
  _stale_scoped="$(stale_scoped_lanes)"
  if [[ -n "$_stale_scoped" ]]; then
    echo "WARN: $out holds lane output from a path-scoped round ($_stale_scoped). Whatever this full-diff round does not rewrite makes post_comment.sh post the run as path-scoped, off the merge gate. For a full-diff record, stop and dispatch into a fresh --out." >&2
  fi
fi

# Install the PreToolUse gate before dispatch if the Gemini seat is in the
# roster.
for r in "${requested[@]}"; do
  if [[ "$r" == "gemini-pro" ]] && command -v agy >/dev/null 2>&1; then
    install_agy_shell_gate
    break
  fi
done

for r in "${requested[@]}"; do
  case "$r" in
    codex)
      if command -v codex >/dev/null 2>&1; then
        [[ ${#pids[@]} -gt 0 ]] && sleep "$stagger_s"
        # The no-deps note rides in AGENTS.md for codex (see cr_agents_inject).
        # Injected HERE, in the parent: run_codex runs as a background job, and
        # state set in that subshell is invisible to the parent's EXIT/INT/TERM
        # trap — a killed parent left the note behind (codex+kimi+spark, #68
        # pass 3). Restored by cleanup_run at exit.
        cr_agents_inject
        fallback_only run_codex codex &
        pids+=($!)
        ran+=("codex")
      else
        echo "codex not installed — skipping" >&2
      fi
      ;;
    gemini-pro)
      if command -v agy >/dev/null 2>&1; then
        [[ ${#pids[@]} -gt 0 ]] && sleep "$stagger_s"
        retry_reviewer run_gemini_pro gemini-pro &
        pids+=($!)
        ran+=("gemini-pro")
      else
        echo "gemini-pro (agy CLI on Gemini 4 Argon/Hydrogen) not installed — skipping. Install: curl -fsSL https://antigravity.google/cli/install.sh | bash" >&2
      fi
      ;;
    kimi)
      if command -v kimi >/dev/null 2>&1; then
        [[ ${#pids[@]} -gt 0 ]] && sleep "$stagger_s"
        retry_reviewer run_kimi kimi &
        pids+=($!)
        ran+=("kimi")
      else
        echo "kimi not installed — skipping" >&2
      fi
      ;;
    glm-coding)
      # The GLM Coding Plan baseline. Skipped loudly on a missing key rather
      # than silently: this is a BASELINE, and a round that quietly runs
      # without one is the failure detect_reviewers.sh fails closed to prevent.
      if ! command -v curl >/dev/null 2>&1; then
        echo "glm-coding: curl not available — skipping" >&2
      elif zai_key >/dev/null 2>&1; then
        [[ ${#pids[@]} -gt 0 ]] && sleep "$stagger_s"
        retry_reviewer run_glm_coding glm-coding &
        pids+=($!)
        ran+=("glm-coding")
      else
        echo "glm-coding (GLM Coding Plan baseline) unavailable — set ZAI_API_KEY or put the key in ~/.config/zai/key. Skipping." >&2
      fi
      ;;
    glm|deepseek|mimo|minimax|qwen|devstral|laguna|kat|north|nemotron|spark|seed|grok|longcat|inkling)
      if ! command -v curl >/dev/null 2>&1; then
        echo "$r: curl not available — skipping" >&2
      elif openrouter_key >/dev/null 2>&1; then
        [[ ${#pids[@]} -gt 0 ]] && sleep "$stagger_s"
        retry_reviewer "run_$r" "$r" &
        pids+=($!)
        ran+=("$r")
      elif ! cr_openrouter_on; then
        echo "$r (OpenRouter reviewer) skipped — the OpenRouter lane is disabled (CROSS_REVIEW_OPENROUTER=0). Set CROSS_REVIEW_OPENROUTER=1 to re-enable it." >&2
      else
        echo "$r (OpenRouter reviewer) unavailable — set OPENROUTER_API_KEY or put the key in ~/.config/openrouter/key. Skipping." >&2
      fi
      ;;
    kimi27)
      if ! command -v curl >/dev/null 2>&1; then
        echo "$r: curl not available — skipping" >&2
      elif moonshot_key >/dev/null 2>&1; then
        [[ ${#pids[@]} -gt 0 ]] && sleep "$stagger_s"
        retry_reviewer run_kimi27 kimi27 &
        pids+=($!)
        ran+=("kimi27")
      else
        echo "kimi27 (direct-Moonshot reviewer) unavailable — set MOONSHOT_API_KEY or put the key in ~/.config/moonshot/key. Skipping." >&2
      fi
      ;;
    kimi3)
      if ! command -v curl >/dev/null 2>&1; then
        echo "$r: curl not available — skipping" >&2
      elif moonshot_key >/dev/null 2>&1; then
        [[ ${#pids[@]} -gt 0 ]] && sleep "$stagger_s"
        retry_reviewer run_kimi3 kimi3 &
        pids+=($!)
        ran+=("kimi3")
      else
        echo "kimi3 (direct-Moonshot reviewer) unavailable — set MOONSHOT_API_KEY or put the key in ~/.config/moonshot/key. Skipping." >&2
      fi
      ;;
    *)
      echo "unknown reviewer: $r" >&2
      ;;
  esac
done

if [[ ${#pids[@]} -eq 0 ]]; then
  echo "no reviewers available or requested" >&2
  exit 1
fi

# Wait for each; track individual status. Since run_codex/run_gemini_pro/
# run_gemini_pro/run_kimi all `return "$rc"`, wait sees the real reviewer
# exit code.
any_ok=0
for i in "${!pids[@]}"; do
  pid="${pids[$i]}"
  name="${ran[$i]}"
  if wait "$pid"; then
    any_ok=1
    echo "$name: ok" >&2
  else
    # stderr file location varies per reviewer; codex merges stderr into
    # stdout. Point the user at the right file.
    case "$name" in
      codex)       echo "$name: failed (see $out/codex.stdout and $out/codex.meta.json)" >&2 ;;
      antigravity|gemini-pro)
        # stdout/stderr are usually EMPTY on agy failures — meta.json's
        # failure_kind and the .agy.log tail are where the answer lives.
        echo "$name: failed (check failure_kind in $out/$name.meta.json; agy's own log: $out/$name.agy.log)" >&2 ;;
      kimi)        echo "$name: failed (see $out/kimi.stderr and $out/kimi.meta.json)" >&2 ;;
      glm|deepseek|mimo|minimax|qwen|devstral|laguna|kat|north|nemotron|spark|seed|grok|longcat|inkling|kimi27|kimi3)
        echo "$name: failed (see $out/$name.stderr, $out/$name.response.json, $out/$name.meta.json)" >&2 ;;
      *)           echo "$name: failed (see $out/$name.* )" >&2 ;;
    esac
  fi
done

# Stamp `paths` / `paths_mode` into every lane's meta.json (attempt files and
# the fallback's primary-failed copy included) so analyze_runlog / leaderboard /
# append_runlog can tell a path-scoped round from a full-diff one. Only when
# --paths is set: a full-diff round's meta.json stays byte-identical.
#   paths_mode: filtered        the lane saw only the filtered diff
#               explicit_prompt codex, filtered diff embedded in its own prompt
#               base_unfiltered codex forced onto `exec review --base`
if [[ -n "$paths_list" ]]; then
  _paths_json="$(printf '%s\n' "$paths_list" | cr_paths_json)"
  for _mf in "$out"/*.meta.json; do
    [[ -f "$_mf" ]] || continue
    case "$(basename "$_mf")" in context.files.meta.json|run.meta.json) continue ;; esac
    case "$(basename "$_mf")" in
      codex.*) if [[ "$codex_paths_mode" == "prompt" ]]; then _pm="explicit_prompt"; else _pm="base_unfiltered"; fi ;;
      *)       _pm="filtered" ;;
    esac
    jq -c --argjson p "$_paths_json" --arg m "$_pm" '. + {paths: $p, paths_mode: $m}' "$_mf" >"$_mf.tmp" 2>/dev/null \
      && mv -f "$_mf.tmp" "$_mf" || rm -f "$_mf.tmp"
  done
else
  # The same check as before dispatch, now over what is actually on disk: this
  # round's own lanes were just rewritten without `paths`, so anything still
  # scoped is a lane this round did not replace (a leftover, an attempt file,
  # or a roster lane that died before writing its meta.json).
  _stale_scoped="$(stale_scoped_lanes)"
  if [[ -n "$_stale_scoped" ]]; then
    echo "WARN: $out still holds lane output from a path-scoped round ($_stale_scoped). post_comment.sh will post this run as path-scoped, off the merge gate. For a full-diff record, dispatch into a fresh --out." >&2
  fi
fi

# Record this round for the repeat-pass guard now that a reviewer has actually
# reviewed something. A round where every lane failed leaves no record, so the
# retry after it is treated as a first pass rather than a repeat.
#
# THIS CALL NEEDS $_guard_id_args, and it is the easy one to forget: it sits
# ~2400 lines from the gate and --pass-context, which pass the same identity.
# Drop it here and the round records under a git-derived branch (nothing, in a
# worktree) while the gate keyed on --subject-id, so the guard reads its own
# writes and finds none — inert again, silently, exactly the bug this flag
# fixes. It was lost once already, in the rebase that brought these two changes
# together, and caught only because the detached end-to-end test went red.
if [[ "$any_ok" -eq 1 && -f "${_guard:-}" && -n "${_base_sha:-}" && -n "${_head_sha:-}" ]]; then
  _out_abs="$(CDPATH="" cd -- "$out" 2>/dev/null && pwd || true)"
  bash "$_guard" ${_guard_id_args[@]+"${_guard_id_args[@]}"} --record --base-sha "$_base_sha" --head-sha "$_head_sha" \
    ${_out_abs:+--run-dir "$_out_abs"} --dispatched-at "$_dispatched_at" || true
fi

[[ "$any_ok" -eq 1 ]] || exit 1
exit 0
