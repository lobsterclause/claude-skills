#!/usr/bin/env bash
# lib_flags.sh — the fleet's feature flags, resolved in ONE place.
#
# WHY A SHARED LIB AND NOT AN `if` IN EACH SCRIPT.
#
# Three scripts have to agree about which reviewers exist: detect_reviewers.sh
# (reports availability), select_roster.sh (draws the round), run_reviewers.sh
# (spends the money). Every time that agreement lived in three places it
# drifted -- lib_path.sh exists because the PATH half drifted and detection
# reported codex available while the selector dropped it from every roster.
# A flag that switches a BASELINE on and off is the same shape of decision, so
# it gets the same treatment: one file, sourced by all three.
#
# Flags are read from the environment, never from a config file. They are meant
# to be set at a call site for a deliberate choice, and to be visible in the
# process that made it.
#
# ---------------------------------------------------------------------------
# CROSS_REVIEW_GLM_BASELINE   (default 1 -- ON)
#   The GLM Coding Plan seat (`glm-coding`, GLM 5.3 on Z.ai's coding endpoint)
#   is a FIXED BASELINE: every round includes it. Added 2026-09-07 when Gabriel
#   subscribed to the GLM Coding Lite quarterly plan; it replaces the kimi
#   baseline, whose CLI lane was burning ~$20/day of metered Moonshot spend
#   (see docs/investigation-cr-model-cost-2026-08-29.md). The Coding Plan is
#   flat-rate, so this seat costs the same whether it reviews once a day or
#   thirty times.
#
# CROSS_REVIEW_KIMI_BASELINE  (default 1 -- ON since 2026-11-18)
#   The kimi CLI baseline. It was OFF from 2026-09-07 to 2026-11-18 because the
#   lane ran on the metered Moonshot platform key. On 2026-11-18 the seat moved
#   to the Kimi Code subscription (cli_model_alias kimi-code/k3.1-pro, the
#   kimi CLI's managed provider), which is flat-rate like the GLM Coding Plan,
#   so it is a fixed baseline again alongside glm-coding.
#   `CROSS_REVIEW_KIMI_BASELINE=0` takes it back out.
#   PAUSED BY DATE: while the clock is before CR_KIMI_PAUSED_UNTIL (below) an
#   unset flag means OFF; from that moment it means ON again, with nothing to
#   run or remember. An explicit CROSS_REVIEW_KIMI_BASELINE wins either way.
#
# CROSS_REVIEW_OPENROUTER     (default 0 -- OFF)
#   The whole OpenRouter implementation: the 15-seat rotation pool (glm,
#   deepseek, mimo, minimax, qwen, devstral, laguna, kat, north, nemotron,
#   spark, seed, grok, longcat, inkling) AND the per-seat `or_fallback` rescue
#   lane for first-party reviewers. Disabled 2026-09-07 per Gabriel ("let's
#   disable the OR implementation for now"). Gating it HERE rather than
#   deleting the pool keeps one switch for both halves: a flag that turned off
#   the draw but left or_fallback live would still spend on OpenRouter, which
#   is the opposite of what "disabled" means. `CROSS_REVIEW_OPENROUTER=1`
#   restores every OpenRouter behaviour unchanged.
#
# Restoring the pre-2026-09-07 fleet (kimi then ran on the metered key; the
# seat's model pin lives in reviewer_profiles.json, not in a flag):
#   CROSS_REVIEW_KIMI_BASELINE=1 CROSS_REVIEW_GLM_BASELINE=0 \
#   CROSS_REVIEW_OPENROUTER=1 <command>
# ---------------------------------------------------------------------------

# cr_flag <ENV_NAME> <default 0|1> -> prints 0 or 1
#
# Unset means the default. A set-but-unparseable value is a HARD ERROR, not a
# silent fall back to the default: `CROSS_REVIEW_OPENROUTER=ture` must not read
# as "off, as it happens" in one script and "on" in another, and a typo'd flag
# that quietly does nothing is exactly the failure mode a flag is supposed to
# prevent.
cr_flag() {
  local name="$1" dflt="$2" raw="${!1:-}"
  if [[ -z "$raw" ]]; then printf '%s' "$dflt"; return 0; fi
  case "$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')" in
    1|true|yes|on)   printf '1' ;;
    0|false|no|off)  printf '0' ;;
    *)
      echo "cross-review: $name must be 1|0 (also accepts true/false, yes/no, on/off) — got '$raw'" >&2
      return 2 ;;
  esac
}

# Predicates. Each returns 0 (shell true) when the feature is ON, and exits the
# calling script on a malformed flag -- the same fail-loud contract as
# cr_flag, hoisted so call sites read as plain conditionals.
cr_glm_baseline_on() {
  local v; v="$(cr_flag CROSS_REVIEW_GLM_BASELINE 1)" || exit 2
  [[ "$v" == 1 ]]
}

# CR_KIMI_PAUSED_UNTIL: the epoch second the kimi baseline comes back by itself.
# The subscription's monthly limit was spent on 2026-12-16 and resets at
# 2026-12-25T00:00:00Z (the kimi usage endpoint). Until then the seat can only
# fail, in every round. 1798156500 is 2026-12-24T23:55:00Z, five minutes before
# the reset. To pause again, set a new epoch; a past one pauses nothing.
# CROSS_REVIEW_KIMI_PAUSED_UNTIL overrides it (0 = not paused), and a value that
# is not a plain number is a hard error, like any other malformed flag here.
CR_KIMI_PAUSED_UNTIL=1798156500

cr_kimi_paused() {
  local until="${CROSS_REVIEW_KIMI_PAUSED_UNTIL:-$CR_KIMI_PAUSED_UNTIL}"
  if [[ ! "$until" =~ ^(0|[1-9][0-9]{0,11})$ ]]; then
    echo "cross-review: CROSS_REVIEW_KIMI_PAUSED_UNTIL must be an epoch second (0 = not paused) — got '$until'" >&2
    exit 2
  fi
  [[ "$(date +%s)" -lt "$until" ]]
}

cr_kimi_baseline_on() {
  local v dflt=1
  # Asked only when the flag is unset: an explicit choice ignores the pause.
  if [[ -z "${CROSS_REVIEW_KIMI_BASELINE:-}" ]] && cr_kimi_paused; then dflt=0; fi
  v="$(cr_flag CROSS_REVIEW_KIMI_BASELINE "$dflt")" || exit 2
  [[ "$v" == 1 ]]
}
cr_openrouter_on() {
  local v; v="$(cr_flag CROSS_REVIEW_OPENROUTER 0)" || exit 2
  [[ "$v" == 1 ]]
}

# cr_kimi_alias_ready: is the kimi seat's pinned model alias actually configured
# on this machine? The seat pins `kimi.cli_model_alias` (kimi-code/k3.1-pro, an
# alias `kimi login` writes for the Kimi Code subscription). A `kimi` binary on
# PATH says nothing about that: an install set up only for the Moonshot platform
# key, or one never logged in, passes a PATH check and then dies at dispatch
# with "LLM not set" -- a fixed baseline that contributes no review while
# preflight said it was fine (codex P2 + kimi Low, PR #202). So availability is
# "binary AND alias in the config". No pinned alias -> nothing to check.
#
# Three details, each a pass-2 finding on PR #202:
#   - the lookup FAILS CLOSED: an unreadable/malformed profile file is "not
#     ready", not "no alias pinned" -- only a successful read with the key
#     absent means there is nothing to check;
#   - only an ACTIVE table header counts. A commented-out `# [models."x"]`
#     is not a configured model, and TOML allows `[models.'x']` and
#     `[ models . "x" ]`, which are;
#   - the config lives where the CLI reads it: $KIMI_SHARE_DIR/config.toml
#     when that is set (kimi_cli/share.py), else ~/.kimi/config.toml.
# CROSS_REVIEW_KIMI_CONFIG overrides the config path (tests).
# cr_kimi_config_path is that resolution, shared with the warning that names it.
cr_kimi_config_path() {
  printf '%s\n' "${CROSS_REVIEW_KIMI_CONFIG:-${KIMI_SHARE_DIR:-$HOME/.kimi}/config.toml}"
}

cr_kimi_alias_ready() {
  local profiles alias cfg
  profiles="${CROSS_REVIEW_PROFILES_FILE:-$(dirname "${BASH_SOURCE[0]}")/../references/reviewer_profiles.json}"
  [[ -r "$profiles" ]] || return 1
  alias="$(jq -er 'if type == "object" then (.kimi.cli_model_alias // "") else error("not an object") end' "$profiles" 2>/dev/null)" || return 1
  [[ -z "$alias" ]] && return 0
  cfg="$(cr_kimi_config_path)"
  [[ -r "$cfg" ]] || return 1
  # Whitespace is ignored only OUTSIDE the quoted key (`[models."x "]` is a
  # different key), and a CRLF file is the same file (both pass 3, PR #202).
  CR_KIMI_ALIAS="$alias" awk '
    BEGIN { a = ENVIRON["CR_KIMI_ALIAS"]; dq = "\"" a "\""; sq = "\047" a "\047"; n = length(dq) }
    {
      line = $0
      sub(/\r$/, "", line)
      if (!sub(/^[ \t]*\[[ \t]*models[ \t]*\.[ \t]*/, "", line)) next
      key = substr(line, 1, n)
      if (key != dq && key != sq) next
      if (substr(line, n + 1) ~ /^[ \t]*\][ \t]*(#.*)?$/) found = 1
    }
    END { exit found ? 0 : 1 }
  ' "$cfg"
}

# cr_baseline_names: the round's fixed baselines, in dispatch order, space
# separated. codex is unconditional; the other seat is whichever baseline flags
# are on. Callers that enforce baselines (detect_reviewers.sh, select_roster.sh)
# read this so there is exactly one answer to "what is a baseline right now".
cr_baseline_names() {
  local names="codex"
  cr_glm_baseline_on  && names="$names glm-coding"
  cr_kimi_baseline_on && names="$names kimi"
  printf '%s' "$names"
}

# cr_flags_json: the resolved flag state, for meta.json / runlog stamping. A
# round's roster is only interpretable next to the flags that produced it --
# "no OpenRouter seats" means something different in a round where the pool was
# off than in one where the key was missing.
cr_flags_json() {
  printf '{"glm_baseline": %s, "kimi_baseline": %s, "openrouter": %s}' \
    "$(cr_glm_baseline_on  && echo true || echo false)" \
    "$(cr_kimi_baseline_on && echo true || echo false)" \
    "$(cr_openrouter_on    && echo true || echo false)"
}

# Resolve every flag once in the shell that sources this file, so a malformed
# value stops the script here. The predicates exit 2, but most callers read them
# through $(...), where that ends only the subshell: `for b in
# $(cr_baseline_names)` then loops over nothing and the script carries on with
# no baselines at all (#267 review).
cr_glm_baseline_on  || :
cr_kimi_baseline_on || :
cr_openrouter_on    || :
