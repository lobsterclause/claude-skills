#!/usr/bin/env bash
# post_comment.sh — post the synthesized findings to a PR, or save locally.
#
# Usage:
#   post_comment.sh --pr <n> --mode <summary|file|none> --findings <path> [--pass <n>]
#                   [--head-sha <sha>] [--verdict <CLEAN|FIXES_APPLIED|NEEDS_DECISION|BLOCKED>]
#
# --verdict is OPTIONAL and additive (kindred-mama-ai#3736). It carries the
# same value SKILL.md's step 9 already computes for report_block.sh and
# append_runlog.sh, so nothing extra has to be tracked to pass it here. When
# given and valid it is appended to the marker as `verdict=<VALUE>`, exactly
# like `wrapper=`/`base=`/`digest=` below — an unknown or absent value simply
# omits the field, so every existing caller keeps working unchanged. Consumers
# such as kindred-mama-ai's scripts/cross-review-currency.sh can then tell "this
# exact commit was reviewed and found CLEAN" apart from "this exact commit was
# reviewed and the answer was not yet" (FIXES_APPLIED/NEEDS_DECISION/BLOCKED) —
# a distinction the sha-only marker could not make, and the gap that let a
# FIXES_APPLIED record at a matching sha read as a clean review on PR #3362
# pass 5.
#
# --head-sha stamps the record with the commit that was actually reviewed, and
# compares it against the PR's live head at post time. Without it a review
# comment reads as authoritative about whatever the PR contains *now*, which is
# how a confirmed finding got silently discarded: on kindred-mama-ai#3207 the
# head moved four times in one session, one push reverted a two-provider P1 fix
# and deleted its regression test, and the posted record never said which
# commit it covered. The same PR was merged 19 minutes BEFORE its review
# posted, so this also flags an already-merged PR.
#
# - summary:  one consolidated `gh pr comment` on the PR conversation
# - file:     write only; no GitHub call (findings already on disk at --findings path)
# - none:     no-op
#
# If no PR number is given or `gh` can't reach it, falls back to `file` mode.

set -uo pipefail

# --paths hashing shared with worktree.sh and run_reviewers.sh, so a scope read
# back from lane metadata gets the hash those two would have recorded.
# shellcheck source=lib_paths.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib_paths.sh"

pr=""
repo=""
mode="summary"
findings=""
pass="1"
pass_explicit=0
head_sha=""
base_sha=""
digest=""
verdict=""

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
    --pr)       need_val --pr       "$#"; pr="$2";       shift 2 ;;
    --repo)     need_val --repo     "$#"; repo="$2";     shift 2 ;;
    --mode)     need_val --mode     "$#"; mode="$2";     shift 2 ;;
    --findings) need_val --findings "$#"; findings="$2"; shift 2 ;;
    --pass)     need_val --pass     "$#"; pass="$2"; pass_explicit=1; shift 2 ;;
    --head-sha) need_val --head-sha "$#"; head_sha="$2"; shift 2 ;;
    --base-sha) need_val --base-sha "$#"; base_sha="$2"; shift 2 ;;
    --digest)   need_val --digest   "$#"; digest="$2";   shift 2 ;;
    --verdict)  need_val --verdict  "$#"; verdict="$2";  shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

# Validate against the skill's own vocabulary (SKILL.md step 9). An unknown
# value is not an error — this flag is additive and best-effort — it just
# doesn't reach the marker, the same tolerance an unparseable --digest gets a
# few lines below. A caller passing a typo'd verdict still gets its comment
# posted; it just posts without the field, same as if it had never passed one.
if [[ -n "$verdict" ]]; then
  case "$verdict" in
    CLEAN|FIXES_APPLIED|NEEDS_DECISION|BLOCKED) ;;
    *) echo "WARN: --verdict '$verdict' is not one of CLEAN|FIXES_APPLIED|NEEDS_DECISION|BLOCKED — omitting it from the marker" >&2
       verdict="" ;;
  esac
fi

if [[ -z "$findings" ]]; then
  echo "usage: $0 --pr <n> --mode <summary|file|none> --findings <path> [--pass <n>] [--head-sha <sha>] [--repo owner/name] [--verdict <CLEAN|FIXES_APPLIED|NEEDS_DECISION|BLOCKED>]" >&2
  exit 2
fi

if [[ ! -f "$findings" ]]; then
  echo "findings file not found: $findings" >&2
  exit 2
fi

# Every terminal path below records what happened to the record, in the run dir
# next to findings.md. Absence of posted.json then means something specific and
# useful: the run never reached post_comment.sh at all. That is the exact state
# six kindred-mama-ai PRs were in on 2026-08-11 (#3214, #3252, #3264, #3269,
# #3276, #3280) — real reviewer output on disk, nothing on GitHub, and no way to
# tell them apart from PRs nobody reviewed. A reconciliation pass needs "meant
# to post and didn't" to be distinguishable from "deliberately file-only", so
# the reason is recorded rather than inferred.
#
# Fails open: an unwritable run dir must never cost the user a posted review.
run_dir="$(dirname "$findings")"

# A stamp that records only the HEAD can answer one question -- "is this record
# current?" -- and no other. It cannot say what a record COVERS, so a re-review
# of a 300-line delta looks exactly like no review at all, and every fix that
# answers a finding invalidates the record containing it. Recording the RANGE
# (base..head) plus a digest of the reviewed content is what lets the union of
# several records cover a PR no single record covers.
#
# Both are optional and derived, never required: worktree.sh already wrote
# base_sha into context.json, and the digest is computable whenever the two
# refs resolve locally. A record that cannot determine them still posts with
# the old head-only marker -- degrading to the previous behaviour, not failing.
if [[ -z "$base_sha" && -f "$run_dir/context.json" ]] && command -v jq >/dev/null 2>&1; then
  base_sha="$(jq -r '.base_sha // ""' "$run_dir/context.json" 2>/dev/null || true)"
fi
# base must be a full sha BEFORE the digest is derived from it, or the marker
# ends up with digest= and no base= (kimi, PR #67 review); an abbreviated base
# is expanded first, like head_sha. An explicit --digest is validated too
# (spark): a malformed one would look authoritative and verify nothing.
if [[ -n "$base_sha" && ! "$base_sha" =~ ^[0-9a-f]{40}$ ]] && command -v git >/dev/null 2>&1; then
  base_sha="$(git rev-parse --verify -q "$base_sha^{commit}" 2>/dev/null || true)"
fi
[[ "$base_sha" =~ ^[0-9a-f]{40}$ ]] || base_sha=""
[[ -z "$digest" || "$digest" =~ ^[0-9a-f]{64}$ ]] || { echo "post_comment: ignoring malformed --digest" >&2; digest=""; }
sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; }
if [[ -z "$digest" && -n "$base_sha" && -n "$head_sha" ]] && command -v git >/dev/null 2>&1; then
  # Content, not commit ids: a rebase rewrites every sha while changing nothing
  # a reviewer read. Digesting the diff is what lets a record survive one.
  # `git diff base head` (two-dot) is the tree-to-tree comparison, which is what
  # the reviewers were actually shown.
  if git rev-parse --verify -q "$base_sha^{commit}" >/dev/null 2>&1 \
     && git rev-parse --verify -q "$head_sha^{commit}" >/dev/null 2>&1; then
    digest="$(git diff "$base_sha" "$head_sha" 2>/dev/null | sha256 2>/dev/null | cut -d" " -f1)"
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || digest=""
  fi
fi
# Only well-formed values reach the marker; a half-written stamp is worse than
# an absent one, because it reads as authoritative.
[[ "$base_sha" =~ ^[0-9a-f]{40}$ ]] || base_sha=""
jsonesc() { printf '%s' "${1:-}" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\000-\037'; }
# Without --repo, `gh pr view 3280` resolves the number against whatever
# repository the CALLER happens to be standing in. reconcile.sh scans a runs
# root spanning many repos, so a reconciled post could land on a same-numbered
# PR in the wrong project entirely. (codex P1, PR #53.)
gh_repo=()
[[ -n "$repo" ]] && gh_repo=(--repo "$repo")

write_posted() {  # <true|false> <reason> [comment_url]
  if [[ ! -d "$run_dir" || ! -w "$run_dir" ]]; then
    # Say so. A silently absent marker is indistinguishable from "never tried
    # to post", which is exactly what reconcile.sh reads as droppable — so an
    # unwritable run dir could make it re-post a comment that already exists.
    # (qwen M, codex P2, PR #53.)
    echo "WARN: cannot write $run_dir/posted.json — this run's posting outcome will not be recorded" >&2
    return 0
  fi
  # verdict rides along so reconcile.sh can re-post a failed record WITH it;
  # without it a recovered FIXES_APPLIED record reads as clean. (codex P2, #185.)
  printf '{"posted": %s, "reason": "%s", "pr": "%s", "repo": "%s", "pass": "%s", "head_sha": "%s", "mode": "%s", "comment_url": "%s", "verdict": "%s", "posted_at": "%s"}\n' \
    "$1" "$(jsonesc "$2")" "$(jsonesc "$pr")" "$(jsonesc "$repo")" "$(jsonesc "$pass")" "$(jsonesc "$head_sha")" \
    "$(jsonesc "$mode")" "$(jsonesc "${3:-}")" "$(jsonesc "$verdict")" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    >"$run_dir/posted.json" 2>/dev/null || true
}

if [[ "$mode" == "none" ]]; then
  write_posted false "mode-none"
  exit 0
fi

# Fall back to file mode when there's no PR or no gh auth.
# Remember WHY: a review that was meant to post and couldn't is a different
# thing from one the caller asked to keep local, and only the first is worth
# reconciling later.
file_reason="file-mode"
if [[ "$mode" == "summary" ]]; then
  if [[ -z "$pr" ]] || ! command -v gh >/dev/null 2>&1 || ! gh auth status >/dev/null 2>&1; then
    echo "gh unavailable or no PR number — falling back to file mode" >&2
    mode="file"
    file_reason="gh-unavailable-or-no-pr"
  fi
fi

# --head-sha is REQUIRED to post. It used to be optional, which meant the
# stamp was optional, which meant it was not a stamp: half the sampled review
# comments on 2026-08-14 carried no sha at all, and a review record that cannot
# say which commit it covered is indistinguishable from no review. Refusing to
# post is the right failure — the findings are still on disk at $findings, and
# the caller re-runs with the sha rather than leaving an unverifiable record on
# a PR someone will merge past.
#
# Scoped to `summary`. `file` and `none` modes write nothing to GitHub, so they
# create no unstampable record and keep working exactly as before.
if [[ "$mode" == "summary" && -z "$head_sha" ]]; then
  write_posted false "no-head-sha"
  echo "ERROR: --head-sha is required to post a review comment." >&2
  echo "  A record with no commit stamp cannot be verified by scripts/cross-review-currency.sh," >&2
  echo "  and reads as authoritative about whatever the PR contains later." >&2
  echo "  Re-run with: --head-sha \"\$(git rev-parse HEAD)\"" >&2
  echo "  Findings preserved at: $findings" >&2
  exit 2
fi

# The marker contract is a full 40-char sha. Callers that pass an abbreviation
# are not wrong — the prose stamp has always accepted one, and the gate still
# does — so expand it when git can, and degrade to prose-only rather than
# refusing to post. Backward compatibility matters here: this script is shared
# by concurrent sessions and an abbreviated sha must not start failing runs.
if [[ -n "$head_sha" && ! "$head_sha" =~ ^[0-9a-f]{40}$ ]]; then
  expanded="$(git rev-parse "$head_sha" 2>/dev/null || true)"
  if [[ "$expanded" =~ ^[0-9a-f]{40}$ ]]; then
    head_sha="$expanded"
  else
    echo "WARN: --head-sha '$head_sha' is not a full 40-char sha and could not be expanded — posting with the prose stamp only" >&2
  fi
fi

# Derive the pass number from what is already on the PR, unless told.
#
# `pass` defaulted to 1 and nothing computed it, so every caller that forgot
# `--pass` stamped `pass=1` no matter how many rounds had run. On
# kindred-mama-ai#3399 the second round posted a comment headed "pass 1" with
# `pass=1` in the marker while its own body said "pass 2" — the prose was
# written by a model that knew the round number, and the two machine-readable
# fields were the ones that lied. A default that is silently wrong is worse
# than a required flag, and worse than a derived value: the caller has no
# reason to suspect it.
#
# Count the markers already posted and take the next number. Only the marker
# counts — the prose heading is model-composed and has drifted before, which is
# the whole reason the marker exists. Fails OPEN to the current default: if
# `gh` or `jq` is unavailable, or the PR cannot be read, a wrong pass number
# must never cost the user a posted review.
if [[ "$mode" == "summary" && "$pass_explicit" -eq 0 && -n "$pr" ]] &&
  command -v jq >/dev/null 2>&1; then
  # Field-tolerant on purpose. This capture used to anchor pass= directly
  # between sha= and the closing -->, so adding base=/digest= to the marker
  # silently broke it -- max() fell to 0 and every subsequent record would have
  # been labelled pass=1 again, quietly destroying the ordering that the
  # newest-record-wins rule depends on. Match the field, not its position.
  # (A comment placed INSIDE the line continuation below swallows the --jq
  # argument entirely and produces exactly that failure -- done live, caught by
  # the pass-numbering test.)
  prior="$(gh pr view "$pr" ${gh_repo[@]+"${gh_repo[@]}"} --json comments \
    --jq '[.comments[].body | capture("<!-- cross-review(-scoped)?:[^>]* pass=(?<n>[0-9]+)").n | tonumber] | max // 0' \
    2>/dev/null || true)"
  if [[ "$prior" =~ ^[0-9]+$ ]]; then
    pass="$((prior + 1))"
  fi
fi

case "$mode" in
  summary)
    # Template + rc check (issue #7 nit): BSD/GNU mktemp default templates
    # differ, and an unchecked failure would send an empty --body-file.
    body_file="$(mktemp -t cr-comment.XXXXXX)" || { echo "mktemp failed" >&2; exit 1; }
    # Ensure the body file is always cleaned up, even if gh call fails or the
    # script is interrupted. Previous version only rm'd on the happy path.
    trap 'rm -f "$body_file"' EXIT
    # Derive the roster from the run dir's meta files — under rotation the
    # fleet varies per round, so a hardcoded list is frequently wrong (fugu
    # finding, PR #18 pass 1). findings.md lives at $run_dir/findings.md and
    # the wrapper writes $run_dir/raw/<reviewer>.meta.json per reviewer ran.
    roster_line=""
    raw_dir="$(dirname "$findings")/raw"
    # The set of real reviewer names, from the profile. Empty when jq or the
    # profile is unavailable, in which case the suffix skips above still apply.
    known_reviewers=""
    _kr_profile="$(CDPATH='' cd -- "$(dirname -- "$0")/.." 2>/dev/null && pwd)/references/reviewer_profiles.json"
    if command -v jq >/dev/null 2>&1 && [[ -f "$_kr_profile" ]]; then
      known_reviewers="$(jq -r 'to_entries[] | select(.value | type == "object") | select(.key | startswith("_") | not) | .key' "$_kr_profile" 2>/dev/null | tr '\n' ' ')"
    fi
    if [[ -d "$raw_dir" ]]; then
      for m in "$raw_dir"/*.meta.json; do
        [[ -f "$m" ]] || continue
        n="$(basename "$m" .meta.json)"
        [[ "$n" == *.agy-failed ]] && continue
        # Same exclusion merge_raw_findings.sh makes, for the same reason: a
        # retried agy lap leaves <slug>.attempt<N>.meta.json beside <slug>'s as
        # forensic evidence, and counting both inflates the roster with a
        # reviewer that never existed. PR #41 fixed this in the findings
        # merger; the roster line kept the bug and credited PR #50's review to
        # "antigravity.attempt1 + antigravity + codex + glm + kimi" — five
        # names for four reviewers.
        [[ "$n" == *.attempt[0-9]* ]] && continue
        # ...and <slug>.primary-failed.meta.json, left by a first-party lane
        # that fell back to OpenRouter (2026-08-22). THIRD suffix to hit this
        # exact bug, so stop enumerating suffixes: a reviewer is a name that
        # appears in reviewer_profiles.json, and anything else in this
        # directory is an artifact. That covers whatever the next forensic
        # suffix turns out to be, without another round of this.
        [[ "$n" == *.primary-failed ]] && continue
        if [[ -n "$known_reviewers" ]]; then
          case " $known_reviewers " in
            *" $n "*) ;;
            *) continue ;;
          esac
        fi
        roster_line="${roster_line:+$roster_line + }$n"
      done
    fi
    [[ -z "$roster_line" ]] && roster_line="external reviewers"

    # --paths scope (additive, optional): a path-scoped round reviewed only part
    # of the diff, and a record that says "Reviewed <sha>" alone reads as full
    # coverage. Carried as a trailing `paths=<hash>` marker token plus a visible
    # Scope line; absent on every full-diff round, so those comments are
    # byte-identical to before.
    paths_hash_tok=""; paths_scope_line=""
    if [[ -f "$run_dir/context.json" ]] && command -v jq >/dev/null 2>&1; then
      _ph="$(jq -r '.paths_hash // empty' "$run_dir/context.json" 2>/dev/null)"
      [[ "$_ph" =~ ^[0-9a-f]{8,64}$ ]] && paths_hash_tok="$_ph"
      _pc="$(jq -r 'if (.paths | type) == "array" and (.paths | length) > 0 then (.paths | map("`" + (. | gsub("[`\\n]"; "")) + "`") | join(", ")) else empty end' "$run_dir/context.json" 2>/dev/null)"
      [[ -n "$_pc" ]] && paths_scope_line="**Scope: path-scoped round — only changes in ${_pc} were reviewed; this is NOT a review of the whole diff.**"
    fi
    # context.json is not the only place a scope is recorded. worktree.sh start
    # writes it there, but run_reviewers.sh takes --paths on its own, and then
    # the only record is the `paths` array it stamps into every lane's
    # raw/<reviewer>.meta.json. Reading context.json alone, such a round was
    # posted as a full-diff record and a CLEAN verdict over two directories
    # cleared the merge — the hole the block below exists to close, open on
    # this route. So when context.json names no scope, ask the lanes.
    #
    # Any lane that carries `paths` makes the record scoped: the mistake that
    # costs something is calling a partial review complete, not the reverse.
    # Each file is read on its own so one unreadable meta.json cannot hide the
    # rest, and the hash is the one worktree.sh would have recorded for the
    # same set (lib_paths.sh).
    #
    # That includes a lane left behind by an earlier scoped round when the run
    # dir was reused for a full-diff one. From the files alone it cannot be
    # told apart from one lane re-run by itself after the rest were scoped, and
    # reading that second case as a full review would clear a merge on a
    # partial one. So both stay off the gate; run_reviewers.sh warns when a
    # full-diff dispatch leaves a dir in that state.
    #
    # Both layouts are read. SKILL.md dispatches with `--out "$run_dir/raw"`
    # and, on the rebased-history route, `--out "$run_dir"`, which puts the
    # lanes beside findings.md with no raw/ at all.
    if [[ -z "$paths_hash_tok" && -z "$paths_scope_line" ]] && command -v jq >/dev/null 2>&1; then
      _lane_paths=""
      for m in "$raw_dir"/*.meta.json "$run_dir"/*.meta.json; do
        [[ -f "$m" ]] || continue
        _lp="$(jq -r '(.paths? // empty) | arrays | .[] | strings' "$m" 2>/dev/null)" || continue
        [[ -n "$_lp" ]] && _lane_paths+="$_lp"$'\n'
      done
      # Already normalised by run_reviewers.sh; sort -u only merges the lanes.
      # Deliberately not re-validated: a scope this script cannot parse is
      # still a scope, and dropping it would put the record back on the gate.
      _lane_paths="$(printf '%s' "$_lane_paths" | sed '/^[[:space:]]*$/d' | LC_ALL=C sort -u)"
      if [[ -n "$_lane_paths" ]]; then
        paths_hash_tok="$(printf '%s\n' "$_lane_paths" | cr_paths_hash)"
        _pc="$(printf '%s\n' "$_lane_paths" | jq -R . | jq -sr 'map("`" + gsub("`"; "") + "`") | join(", ")' 2>/dev/null)"
        [[ -n "$_pc" ]] || _pc="the paths recorded in this run's lane metadata"
        paths_scope_line="**Scope: path-scoped round — only changes in ${_pc} were reviewed; this is NOT a review of the whole diff.**"
      fi
    fi

    # A PATH-SCOPED RECORD MUST NOT CLEAR A MERGE.
    #
    # Both gates (scripts/merge_preflight.sh and ci/cross-review-currency.sh,
    # plus the copies of that CI script other repos carry) pick a record by one
    # of two stamps — the `<!-- cross-review: sha=<40> ` marker or the prose
    # "Reviewed `<sha>`" — and clear the merge when that sha is the head. The
    # Scope line is prose no gate reads, and `paths=` is a token no gate reads,
    # so a clean round over two files cleared a forty-file PR.
    #
    # So a scoped record carries NEITHER stamp. Its marker is spelled
    # `cross-review-scoped:` and its prose "Path-scoped review of". Every gate,
    # including one written before --paths existed, then does not see it as a
    # record and decides on the full-diff records alone. Writer-side on
    # purpose: a reader-side rule protects only the gates that were updated.
    #
    # One exception, in the direction that can only withhold a merge: a scoped
    # round that ended BLOCKED or NEEDS_DECISION keeps the ordinary stamps.
    # Both gates read those verdicts as `pending` at the head and as covering
    # nothing in range coverage, so a problem found in part of the diff still
    # stops the merge. FIXES_APPLIED does not qualify — range coverage counts
    # it as reviewed — and neither does a record with no verdict.
    scoped_off_gate=0
    if [[ -n "$paths_hash_tok" || -n "$paths_scope_line" ]]; then
      case "$verdict" in
        BLOCKED|NEEDS_DECISION) ;;
        *) scoped_off_gate=1
           [[ -n "$paths_scope_line" ]] && paths_scope_line+=" **It does not count toward the merge gate — a full-diff round is still required.**" ;;
      esac
    fi
    reviewed_phrase="Reviewed"
    [[ "$scoped_off_gate" -eq 1 ]] && reviewed_phrase="Path-scoped review of"

    # Provenance + staleness. A review record is read long after it is posted,
    # so it must say what it covered. Every query below fails OPEN: if `gh` or
    # `jq` is unavailable the comment still posts, just without the banner.
    provenance=""
    [[ -n "$head_sha" ]] && provenance="${reviewed_phrase} \`${head_sha:0:9}\`."

    # THE MACHINE-WRITTEN STAMP.
    #
    # The provenance line above is for people, and for a while it was also the
    # only thing scripts/cross-review-currency.sh could read. Prose drifts: on
    # 2026-08-14 four open PRs (#3376, #3374, #3371, #3362) carried "Reviewed
    # at `<sha>`" — composed by a model rather than by this script — and the
    # gate rejected all four over the word "at", while each one was reviewed at
    # its exact current head. Four more (#3369, #3367, #3363, #3073) carried no
    # sha at all.
    #
    # So the record now also carries a marker no one writes by hand. One line,
    # full 40-char sha, invisible in rendered markdown. The gate reads this
    # first and falls back to the prose only for comments posted before it
    # existed. Keep the shape byte-stable: CR_MARKER_RE in
    # scripts/cross-review-currency.sh matches it literally.
    # Only a full-width sha earns a marker; an unexpandable abbreviation was
    # warned about above and rides on the prose stamp, which the gate still
    # accepts. Emitting a short sha here would produce a marker the gate's
    # regex rejects, which is worse than not emitting one.
    staleness=""
    if command -v jq >/dev/null 2>&1; then
      pr_meta="$(gh pr view "$pr" ${gh_repo[@]+"${gh_repo[@]}"} --json headRefOid,state 2>/dev/null || true)"
      if [[ -n "$pr_meta" ]]; then
        cur_sha="$(printf '%s' "$pr_meta" | jq -r '.headRefOid // ""' 2>/dev/null || true)"
        pr_state="$(printf '%s' "$pr_meta" | jq -r '.state // ""' 2>/dev/null || true)"
        if [[ "$pr_state" == "MERGED" ]]; then
          staleness+="> [!WARNING]"$'\n'"> **This PR was already merged before the review finished.** Any finding below is describing code that is already on the base branch — it needs a follow-up PR, not a change here."$'\n\n'
        elif [[ "$pr_state" == "CLOSED" ]]; then
          staleness+="> [!WARNING]"$'\n'"> **This PR was closed before the review finished.**"$'\n\n'
        fi
        if [[ -n "$head_sha" && -n "$cur_sha" && "$cur_sha" != "$head_sha" ]]; then
          staleness+="> [!WARNING]"$'\n'"> **Stale: the head moved during this review.** ${reviewed_phrase} \`${head_sha:0:9}\`, current head is \`${cur_sha:0:9}\`. Findings below may describe code that no longer exists, and fixes confirmed here may have been overwritten. Re-review before trusting this record."$'\n\n'
        fi
      fi
    fi

    # THE MACHINE-READABLE STAMP. Keep this literal byte-for-byte: the merge
    # gate (cross-review/ci/cross-review-currency.sh) matches
    #   <!-- cross-review: sha=[0-9a-f]{40} ...
    # and its harness greps THIS line out of THIS file and renders it, so the
    # two cannot drift apart silently.
    #
    # Why a marker at all, when `provenance` below already says "Reviewed
    # `<sha>`": prose drifts. A census of the 10 most recent review comments
    # found four written by hand as "Reviewed at `<sha>`" instead of
    # "Reviewed `<sha>`" — one English word, and a working gate read four
    # correctly-reviewed PRs as unreviewed. The marker is the form nobody
    # composes by hand, and it carries the FULL 40 characters, so it is also
    # free of the prefix ambiguity a 9-char abbreviation has.
    #
    # Emitted only for a full-width sha. An abbreviation here would be worse
    # than nothing: the gate's regex would reject it and the prose fallback
    # would then be the only stamp, which is the state this marker exists to
    # get out of.
    #
    # wrapper_sha (#144): which checkout of THIS skill did the reviewing, read
    # straight from $run_dir/context.json when worktree.sh start recorded one.
    # Appended as a trailing `wrapper=<sha>` token on the SAME marker line
    # rather than changing its existing shape: CR_MARKER_RE in
    # cross-review/ci/cross-review-currency.sh is
    # '<!-- cross-review: sha=[0-9a-f]{40} ' (an unanchored, prefix-only
    # match) and the sha-extraction sed is
    # 's/.*<!-- cross-review: sha=([0-9a-f]{40}) .*/\1/p' (greedy `.*` after
    # the captured sha) — both tolerate anything appended after "sha=<sha> ",
    # so this token cannot break the currency gate. Omitted entirely when
    # context.json has no wrapper_sha (older runs, or a caller that never
    # went through worktree.sh) — never fabricated.
    wrapper_sha=""
    if [[ -f "$run_dir/context.json" ]] && command -v jq >/dev/null 2>&1; then
      wrapper_sha="$(jq -r '.wrapper_sha // empty' "$run_dir/context.json" 2>/dev/null)"
      [[ "$wrapper_sha" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || wrapper_sha=""
    fi
    marker=""
    # Field order is `sha= pass= [wrapper=] [base=] [digest=] [verdict=] [paths=]`: the
    # `sha=<40> pass=<n>` prefix is byte-stable (pinned by #148's
    # test_wrapper_sha and CR_MARKER_RE); every parser (read_stamp.sh,
    # post_comment's pass capture, the currency CI) matches fields by name.
    # `verdict=` (kindred-mama-ai#3736) follows the same rule as the three
    # before it: appended only when known, never required, and the currency
    # gate's extraction is field-name-based so this can ride anywhere in the
    # line without touching CR_MARKER_RE's sha/pass prefix match.
    if [[ "$head_sha" =~ ^[0-9a-f]{40}$ ]]; then
      marker="<!-- cross-review: sha=${head_sha} pass=${pass}"
      # Off the gate (see scoped_off_gate above): same fields, a tag no gate matches.
      [[ "$scoped_off_gate" -eq 1 ]] && marker="<!-- cross-review-scoped: sha=${head_sha} pass=${pass}"
      [[ -n "$wrapper_sha" ]] && marker+=" wrapper=${wrapper_sha}"
      [[ -n "$base_sha" ]] && marker+=" base=${base_sha}"
      [[ -n "$digest" ]] && marker+=" digest=${digest}"
      [[ -n "$verdict" ]] && marker+=" verdict=${verdict}"
      [[ -n "$paths_hash_tok" ]] && marker+=" paths=${paths_hash_tok}"
      marker+=" -->"
    fi

    {
      printf '## Cross-review — pass %s\n\n' "$pass"
      [[ -n "$marker" ]] && printf '%s\n\n' "$marker"
      [[ -n "$staleness" ]] && printf '%s' "$staleness"
      printf '_Automated review by %s.%s See the "Findings" collapsible for specifics._\n\n' "$roster_line" "${provenance:+ $provenance}"
      [[ -n "$paths_scope_line" ]] && printf '%s\n\n' "$paths_scope_line"
      printf '<details><summary>Findings</summary>\n\n'
      cat "$findings"
      printf '\n</details>\n'
    } >"$body_file"
    # If `gh pr comment` itself fails (network blip, rate limit, PR closed
    # mid-run, transient GitHub outage), degrade gracefully to file mode
    # rather than failing the whole review run. The findings.md is already
    # on disk at $findings — the user still has the record.
    # Capture the URL gh prints so posted.json can point at the actual comment;
    # stderr still passes through untouched, and the URL is re-echoed so the
    # caller sees exactly what it saw before.
    comment_url="$(gh pr comment "$pr" ${gh_repo[@]+"${gh_repo[@]}"} --body-file "$body_file")"
    rc=$?
    [[ -n "$comment_url" ]] && printf '%s\n' "$comment_url"
    if [[ "$rc" -eq 0 ]]; then
      # gh prints the comment URL on success. Record it only if it looks like
      # one — a garbled value sends anyone reading posted.json to a link that
      # isn't there. Deliberately NOT a downgrade to posted=false: the comment
      # did post, and calling that a failure would make reconcile.sh post it a
      # second time. A missing URL costs a click; a duplicate review comment
      # costs trust in the record. (kimi, PR #53 — accepted in weaker form.)
      [[ "$comment_url" =~ ^https://[^[:space:]]+$ ]] || comment_url=""
      write_posted true "posted" "$comment_url"
      exit 0   # posted OK
    else
      # Non-zero exit (issue #7 nit): a silent 0 here masked real auth/rate
      # problems. The findings file is the fallback record either way.
      write_posted false "gh-comment-failed"
      echo "ACTION REQUIRED: gh pr comment failed (auth? rate limit? closed PR?) — findings preserved at: $findings" >&2
      exit 1
    fi
    ;;
  inline)
    # Removed in favor of summary: 5–10× API calls for little extra signal.
    # If reintroduced, post via `gh api repos/{owner}/{repo}/pulls/{pr}/comments`
    # per finding, keyed off <!-- file:... line:... --> sentinels in findings.md.
    echo "'inline' mode was removed — use 'summary' instead. File:line refs already live in the summary body." >&2
    exit 2
    ;;
  file)
    # Findings file already exists at $findings — nothing to do.
    write_posted false "$file_reason"
    echo "findings saved to: $findings" >&2
    exit 0
    ;;
  *)
    echo "unknown mode: $mode" >&2
    exit 2
    ;;
esac