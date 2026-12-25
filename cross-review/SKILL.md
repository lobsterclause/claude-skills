---
name: cross-review
description: Run external AI code reviewers in parallel against the current branch's diff, synthesize deduped findings, auto-apply fixes, and iterate until clean. codex and kimi are fixed baselines; the rest of each round's roster (Gemini via agy, GLM/DeepSeek/MiMo/MiniMax/Qwen/Devstral/Laguna/KAT/North/Nemotron/Spark/Seed/Grok/LongCat/Inkling via OpenRouter, plus Kimi k2.7-code and Kimi K3 direct on Moonshot) rotates via a leaderboard-weighted random draw — every round has ≥3 reviewers. Use this skill whenever the user wants a second opinion on code, cross-review, swarm review, peer review, external review, or wants codex/antigravity/gemini/kimi/glm to look at changes before shipping — even if they don't explicitly name the CLIs. Also trigger on "have codex check this", "get a second pair of eyes", "cross-check my changes", "review before merge", "swarm review", "review this PR", or right after Claude creates a PR. Do NOT trigger for routine lint/test runs, style-only checks, or when the user wants Claude itself (not external CLIs) to review.
---

# cross-review

Orchestrates a rotating fleet of external AI reviewers to review the current branch's changes, consolidates their findings, applies fixes, and re-runs until the diff is clean or an iteration budget is exhausted. The goal is to catch things a single model would miss — different reviewers have different blind spots, so their overlap is signal and their disagreements are worth reading.

**Feature flags (2026-09-07).** Three environment flags decide which fleet you get. They live in `scripts/lib_flags.sh`, which `detect_reviewers.sh`, `select_roster.sh` and `run_reviewers.sh` all source, so detection, the draw and dispatch cannot disagree:

| Flag | Default | Effect |
| --- | --- | --- |
| `CROSS_REVIEW_GLM_BASELINE` | `1` (on) | `glm-coding` — GLM 5.3 on Gabriel's **GLM Coding Lite** plan, via Z.ai's coding endpoint — is a fixed baseline. |
| `CROSS_REVIEW_KIMI_BASELINE` | `1` (on) | `kimi` — Kimi K3.1 Pro on Gabriel's **Kimi Code subscription**, via the kimi CLI's managed provider (alias `kimi-code/k3.1-pro`) — is a fixed baseline alongside `glm-coding`. On since 2026-11-18; set to `0` to take it out. **Paused until 2026-12-24T23:55Z:** the plan's monthly limit is spent, so while the flag is unset the seat is off, and it comes back by itself at that time (`CR_KIMI_PAUSED_UNTIL` in `lib_flags.sh`). `=1` overrides the pause. |
| `CROSS_REVIEW_OPENROUTER` | `0` (off) | The **whole** OpenRouter implementation: the 15-seat rotation pool *and* the per-seat `or_fallback` rescue lane. |

Why: the kimi CLI baseline was metered Moonshot spend (~$20/day at its worst, see `docs/investigation-cr-model-cost-2026-08-29.md`) and the Coding Plan is flat-rate, so `glm-coding` reviews every round at no marginal cost. On 2026-11-18 the `kimi` seat moved off that metered key onto the flat-rate Kimi Code subscription and became a default baseline again. The OpenRouter lane is off "for now" — paused, not deleted. Restoring the pre-2026-09-07 roster shape (the kimi seat's model is pinned in `reviewer_profiles.json`, not by a flag):

```bash
CROSS_REVIEW_KIMI_BASELINE=1 CROSS_REVIEW_GLM_BASELINE=0 CROSS_REVIEW_OPENROUTER=1 <command>
```

A malformed flag value is a hard error (exit 2), never a silent default — a typo'd kill switch that quietly does nothing is the failure a kill switch exists to prevent.

**The fleet (baselines + rotation):** `codex` (OpenAI), `glm-coding` (GLM 5.3 on the Z.ai Coding Plan) and `kimi` (Kimi K3.1 Pro on the Kimi Code subscription) are **fixed baselines — on every round**, the last two each with an off switch (`CROSS_REVIEW_GLM_BASELINE=0`, `CROSS_REVIEW_KIMI_BASELINE=0`). With `CROSS_REVIEW_OPENROUTER=0` (the default) the rotation draw is the single `agy` Gemini seat, `gemini-pro`; the OpenRouter seats described below light up again when the flag is on. The rest of the roster rotates per round via `select_roster.sh`: a weighted random draw over `gemini-pro` (agy / Gemini 4 Argon or Hydrogen, model and level picked per round by a router) and the OpenRouter pool — `glm` (GLM 5.3, Zhipu), `deepseek` (DeepSeek V4 Pro), `mimo` (Xiaomi MiMo v2.5), `minimax` (MiniMax M3), `qwen` (Qwen3 Coder Next, Alibaba), `devstral` (Devstral 2, Mistral), `laguna` (Poolside Laguna M.1), `kat` (KAT-Coder-Pro V2.5, Kuaishou), `north` (Cohere North Mini Code, free tier), `nemotron` (NVIDIA Nemotron 3.5 Lightning, free tier), `spark` (Meta Muse Spark 1.2), `seed` (ByteDance Seed 2.0 Code, added 2026-08-14), `grok` (xAI Grok 4.6, added 2026-08-14), `longcat` (Meituan LongCat 2.0, added 2026-08-22), `inkling` (Thinking Machines Inkling, added 2026-08-22) — plus two seats on the **direct Moonshot platform API** (NOT an OpenRouter fallback, same billing rail as the kimi baseline): `kimi27` (Kimi k2.7-code, added 2026-07-03) and `kimi3` (Kimi K3, Moonshot's 2.8T-parameter flagship released 2026-07-16, added as a rotation seat 2026-07-18). Both carried a `draw_boost` while they were new; both are back to 1.0 (kimi27 on 2026-07-12, kimi3 on 2026-08-22). Same provider as the kimi baseline — kimi+kimi27+kimi3 agreement is ONE provider vote. Draw weights come from the `leaderboard.sh` score, with an exploration bonus for under-sampled reviewers and an optional per-reviewer `draw_boost` multiplier from `reviewer_profiles.json`. **Every round has at least 3 reviewers.** See "Leaderboard & rotation" below.

**On the Gemini seat:** there is ONE Gemini reviewer, `gemini-pro`, running through Google's `agy` (Antigravity) CLI, which replaced the standalone `gemini` CLI that stopped serving consumer requests on **2026-06-18**. `antigravity` (the Gemini 3.8 Flash lap) was **retired 2026-11-14** — owner: one Gemini seat is enough — so there is no longer a Flash↔Pro "one provider vote" case inside the fleet; gemini-pro is simply one Google vote. `--reviewers antigravity` is refused with a pointer here; its leaderboard/runlog history stays readable. **The seat is a router, not a pinned model:** `references/reviewer_profiles.json` (`gemini-pro.routes` + `.router`) maps pass number and diff size to a `<model>:<level>` route — pass 1 on a diff of 80+ lines → `neon:xhigh` (Gemini 4 Neon, **on trial until the 2027-01-07 review**, #253), pass 1 on a smaller diff → `hydrogen:xhigh` (Gemini 4 Argon dropped out of `agy models`, and #251 removed its routes on 2026-12-04), pass 2 → `hydrogen:high`, pass 3+ → `skip`: the seat sits the round out (owner, 2026-12-24; of 139 such laps, 106 hit the Google quota and 9 finished). `run_reviewers.sh` drops it from the roster itself and says so on stderr, so pass the roster as usual and do not count the missing seat as a failure. It stays, on the pass-2 route, when fewer than two other reviewers can start (one with no key or CLI does not count); a pinned route also runs it. The pass number is the same one codex's ladder reads. **The table is a starting guess, not a result**: `scripts/measure_gemini_route.sh --if-due` (step 1.5) raises a banner on `router.review_due` and prints per-route timeouts, latency, findings/run and CLEAN%. Pin a route with `--gemini-pro-route <model>:<level>` or `CROSS_REVIEW_GEMINI_PRO_ROUTE` (unknown values are refused and the seat stays on the profile's default model). The level rides in the `--model` display name; **never combine `--model` with agy's `--effort`** — agy rejects the pair. The route, the rule that fired, the pass and the diff size are recorded in `gemini-pro.meta.json` and the runlog. The seat shares one Google "Individual quota" (resets on a ~2-day cadence) — when it's exhausted, agy exits 0 with empty stdout in seconds and only the `.agy.log` says why; the wrapper detects this (`failure_kind: "quota_exhausted"` + an `agy.quota_exhausted` sentinel), which spares retries and the fact-check pass.

**First-party OpenRouter fallback (policy REVISED 2026-08-22, per Gabriel — supersedes the 2026-07-01 no-fallback rule):** a first-party lane that fails on an **account-level wall** may be re-run over OpenRouter against the **same model**, and it warns every time.

What forced the revision: on 2026-08-22 a round lost both baselines at once — `codex` to an OpenAI usage cap (5 days to reset) and `kimi` to a suspended Moonshot balance, which simultaneously killed `kimi27` and `kimi3` since all three bill against one account. Four seats, two accounts, and nothing to be done for days.

What the old policy was protecting, by its own note, was **honesty of the record** and the leaderboard's ability to notice a sick lane — not a technical constraint. Both survive here because the fallback is recorded rather than silent:

- **Opt-in per seat**, in `reviewer_profiles.json`: `"or_fallback": {"enabled": true, "model": "openai/gpt-6.2-sol"}`. Per-seat and not global on purpose — a fallback moves the diff onto a US router the direct lane never involved, which is a fine trade for some repos and not others, so it is a visible decision made where model ids already live.
- **The provider does not change.** `codex`-via-OpenRouter is still OpenAI and must never count as a second independent vote beside anything OpenAI. Nothing in the fallback touches `.provider`.
- **The primary's failure is preserved**, at `<slug>.primary-failed.*`. Otherwise a permanently-broken lane looks healthy forever because the fallback keeps answering.
- **The round is not scored as healthy.** `append_runlog.sh` classifies a fallback run as `status: "fallback"`, not `"ok"`, so `leaderboard.sh` reliability still drops and the seat is still visibly sick. Its findings keep their normal value credit.
- **Timeouts are never eligible.** A lane that burned its budget will burn it again; only account walls (usage cap, suspension, 401/403/429, agy quota, agy SIGSEGV panic) trigger it.

Every fallback prints a `WARN:` line and drops a `<slug>.fallback.warning` file — surface it to the user, because it means **the primary provider needs attention**. The OpenRouter pool reviewers require an OpenRouter key: `$OPENROUTER_API_KEY` env var or `~/.config/openrouter/key`.

## When to use this

- A PR has just been created by Claude and the user wants a second opinion before merge.
- The user asks to "cross-review", "swarm review", "get codex/antigravity/gemini/kimi to look at this".
- The user wants an agentic review loop that applies fixes rather than just listing them.

When in doubt, ask whether they want just findings or the full fix-and-iterate loop.

## Core workflow

The skill runs in this order. Do not skip steps — each produces state the next depends on.

### 1. Detect available reviewers

```bash
bash ~/.claude/skills/cross-review/scripts/detect_reviewers.sh
```

Prints JSON like `{"codex": true, "gemini-pro": true, "kimi": true, "glm-coding": true, "glm": true, "deepseek": true, "mimo": true, "minimax": true, "qwen": true, "devstral": true, "laguna": true, "kat": true, "north": true, "nemotron": true, "spark": true, "seed": true, "grok": true, "longcat": true, "inkling": true, "kimi27": true, "kimi3": true, "openrouter": true}`. Note that `gemini-pro` tracks the **`agy` binary** (and is reported available only when `agy models` lists a model on its routes), the fifteen OpenRouter-pool reviewers all track the **single `openrouter` condition** (key + curl), and `kimi27`/`kimi3` both track the **single Moonshot platform key**. If none are available, stop and tell the user how to install them:

- codex: `brew install codex-cli`
- gemini-pro (via `agy`): `curl -fsSL https://antigravity.google/cli/install.sh | bash`, then `agy login` once
- kimi: `curl -L code.kimi.com/install.sh | bash`, then `kimi login` once (Kimi Code subscription). The login is what writes the pinned alias (`kimi-code/k3.1-pro`) into `~/.kimi/config.toml`; without it the seat is reported unavailable even with the binary on PATH.
- glm-coding (GLM Coding Plan baseline — a key, not a CLI): `export ZAI_API_KEY=...` or `mkdir -p ~/.config/zai && (umask 077; printf '%s\n' '...' > ~/.config/zai/key)`. Endpoint override if the plan moves: `CROSS_REVIEW_ZAI_ENDPOINT`.
- OpenRouter pool (glm/deepseek/mimo/minimax/qwen/devstral/laguna/kat/north/nemotron/spark/seed/grok/longcat/inkling): create a key at openrouter.ai, then `export OPENROUTER_API_KEY=...` or `mkdir -p ~/.config/openrouter && (umask 077; printf '%s\n' 'sk-or-...' > ~/.config/openrouter/key)`
- kimi27 + kimi3 (Kimi k2.7-code and Kimi K3, direct Moonshot): `export MOONSHOT_API_KEY=...` or `mkdir -p ~/.config/moonshot && (umask 077; printf '%s\n' 'sk-...' > ~/.config/moonshot/key)` — same platform key the kimi baseline bills against

Do not proceed with zero reviewers. (The standalone `gemini` CLI is no longer used — it was retired in the 2026-06-18 Gemini-CLI consumer sunset; both Gemini reviewers now run on `agy`.)

#### Baselines fail closed

`codex` plus whichever baselines the flags select — `glm-coding` and `kimi` by
default, either one removable with its `=0` flag — are **fixed baselines**,
not rotating seats. If any of them is unavailable, `detect_reviewers.sh` prints
its JSON as usual and then **exits 1**. Callers must treat a non-zero exit as
"do not run a round."

For `glm-coding`, "unavailable" means **no key**, not a missing binary: put the
GLM Coding Plan key in `~/.config/zai/key` or export `ZAI_API_KEY`. Until you
do, every round refuses to start — which is the intended behaviour, not a
regression: it is the same fail-closed rule that caught nine baseline-less
rounds in 2026-08.

This used to be advisory — a missing baseline just reported `false` and the round
proceeded a reviewer short while looking perfectly healthy. On 2026-08-14 `codex`
fell off `$PATH` in kindred-mama-ai and **nine consecutive rounds ran without it**
before anyone noticed, because a missing verifier and a passing verification are
indistinguishable from the outside. The exit code is now the binding signal.

The usual cause is PATH, not a missing install. `codex` and `kimi` are npm globals
under `$NVM_DIR/versions/node/<version>/bin`, and nvm is a shell function from your
rc file that never runs in a non-interactive shell. The script resolves that
directory itself (via `alias/default`, falling back to the newest installed
version), so a correct install should just work — check `which codex` before
assuming otherwise.

To run degraded on purpose, make it explicit at the call site:

```bash
CROSS_REVIEW_ALLOW_MISSING_BASELINE=1 bash ~/.claude/skills/cross-review/scripts/detect_reviewers.sh
```

That downgrades the failure to a stderr warning. Use it for a deliberate
single-reviewer spot check, never as a default in a wrapper — a default there
recreates exactly the silence this replaced.

> **Do not retire the Gemini seats on a `gemini` CLI error.** Running `gemini` by hand now fails with `IneligibleTierError: This client is no longer supported for Gemini Code Assist for individuals` (`reasonCode: UNSUPPORTED_CLIENT`, `tierId: free-tier`). That is the **retired client** refusing to start — it says nothing about the seats this skill actually uses, and the error text itself names the migration target (`antigravity.google`) that `agy` already is. Verified live 2026-07-20: with `gemini` in that state, `agy -p` returns normal output and `agy models` lists Gemini 3.5/3.6/3.7 Flash + Gemini 3.1 Pro. **The only authority on Gemini-seat availability is `detect_reviewers.sh`** (which probes `agy`, never `gemini`). If it reports `"antigravity": true` / `"gemini-pro": true`, the seats are live — do not hand-drop the round to fewer reviewers.
>
> Corollary for the failure path: an agy lap that returns zero bytes is **not** automatically a dead seat. Check `failure_kind` in its `meta.json` — `headless_permission_denied` means the seat is authed and in quota but a tool confirmation was auto-denied; `print_timeout` (rc=1, stderr `Error: timeout waiting for response`) means agy's own `--print-timeout` expired and the remedy is a bigger `--timeout-<slug>`, since Gemini 3.1 Pro at High effort routinely needs 300-400s; `model_unrecognized` (rc=1 in seconds) means agy renamed or dropped the model, so update `gemini-pro.routes` from `agy models`; only bare `empty_output` points at expired `agy login`. Each attempt's artifacts are kept at `<slug>.attempt<N>.{stdout,stderr,meta.json,agy.log}` — read attempt 1's when a lap only succeeded on retry.

> **`command(echo)` must be allow-listed for the agy laps to work at all.** agy ≥1.1.3 kills a headless run at 0 bytes the instant the model asks for a "command" permission, and both Gemini models always reach for a shell. `run_reviewers.sh` neutralises that with a `PreToolUse` hook (`scripts/agy_shell_gate.sh`, installed as a temporary `<repo>/.agents/hooks.json` and removed on exit) that rewrites every command to a harmless `echo` — but the rewritten line is still permission-checked, so `~/.gemini/antigravity-cli/settings.json` needs:
>
> ```json
> { "permissions": { "allow": ["command(echo)", "unsandboxed(echo)"] } }
> ```
>
> Both rules are needed — agy asks for `command(<target>)` for an ordinary shell step and `unsandboxed(<target>)` when the model escalates outside the sandbox, and the escalation is the model's own choice (so missing the second rule reads as an intermittent flake). Those two rules are the whole global footprint — no `--dangerously-skip-permissions`, no broad read-only allow-list (tried; it fails on the first unlisted command). `run_reviewers.sh` prints a WARN when the rule is missing. Full write-up: `docs/investigation-agy-empty-output.md`.

### 1.5 Pre-run health check (recent runlog)

Before spending tokens on a fresh round, glance at the last 10 runs to see if any reviewer is currently degraded. The analyzer surfaces only what's actionable — silent in the common case.

```bash
bash ~/.claude/skills/cross-review/scripts/analyze_runlog.sh --recent 10 --mode warn
bash ~/.claude/skills/cross-review/scripts/validate_or_models.sh
bash ~/.claude/skills/cross-review/scripts/measure_codex_effort.sh --if-due
bash ~/.claude/skills/cross-review/scripts/measure_gemini_route.sh --if-due
```

`validate_or_models.sh` checks every `cli: "openrouter"` model slug in `reviewer_profiles.json` against OpenRouter's live catalog (24h cache) and WARNs about any that have been delisted. A dead slug otherwise costs a whole round: the seat 404s in about a second and drops out, which reads as reviewer flakiness rather than stale config — `poolside/laguna-m.1` did exactly that on 2026-08-03, and `mistralai/devstral-2512` was silently queued to do the same. Fix the `model` field in the profile (the ONLY place slugs live) and re-run. This step is also what warms the cache: `run_reviewers.sh` re-checks at dispatch with `--no-fetch`, so no HTTP ever runs in front of the reviewers.

If a warning prints (e.g. *"WARN: gemini-pro timed out 35% of last 10 runs — consider --timeout-gemini-pro 1100"*), surface it to the user and ask whether to apply the suggested override for this run. Do not auto-apply — surface-and-confirm only. If no warning, proceed silently.

`measure_gemini_route.sh --if-due` is the same mechanism for the gemini-pro router (silent until `router.review_due`, then a banner and a per-route table). `measure_codex_effort.sh --if-due` prints nothing until the codex effort ladder's review date, then prints a banner and a before/after table of what the effort ladder actually did — see the ladder table under step 6 (since 2026-11-22 it escalates to `high` after a pass that found a Critical/High; next review 2026-12-22). Both scripts count only rows from 2026-12-08 on by default: before #260 every pass was logged as pass 1, so escalation never fired and later passes were routed as first passes (owner, 2026-12-07). It is there because "check back in a month" is only a mechanism if something does the checking. When it fires, read it, decide (keep / change the escalation rule / revert), and move `REVIEW_DUE` in the script so it stops asking. Its `findings/run` and `CLEAN%` columns are proxies for review quality, not review quality — the script says so itself.

- **Ledger hygiene:** `bash ~/.claude/skills/cross-review/scripts/validate_ledgers.sh --json | jq .errors` — a non-zero count is worth surfacing to the user, but never blocks the run.

The analyzer has a separate `--mode report` that prints a full health snapshot; that's surfaced via `/cross-review --self-check`, not on every run.

### 2. Determine review scope and prepare an isolated worktree

Figure out what to review:

- **PR number given** (`/cross-review 123`): `gh pr view 123 --json baseRefName,headRefName,number,url` to get base branch, confirm current checkout matches head.
- **No PR number**: review current branch vs. its merge-base with `main` (or `origin/HEAD`). If there's no diff, stop and say so — nothing to review.

**Always run the review in an isolated worktree, never in the user's main checkout.** This avoids disturbing their uncommitted work and makes teardown trivial.

```bash
bash ~/.claude/skills/cross-review/scripts/worktree.sh start \
  --ref <pr-head-ref>      # e.g. origin/dq-22-empty-state-tab-bar or a SHA
  --id <slug>              # e.g. pr-213 or branch-dq-22
  --base <base-branch>     # defaults to origin/main
```

The script prints a single JSON line with:

- `worktree` — `/tmp/cr-<id>-<ts>/` — the detached checkout you `cd` into to run reviewers
- `run_dir` — `~/.cross-review/runs/<repo>-<id>-<ts>/` — **stable** output location that survives worktree teardown. All reviewer outputs, findings, and raw artifacts go here, not inside the worktree
- `size_files`, `size_lines` — diff size
- `warn_large_diff` — true if diff exceeds ~30 files or ~2000 lines
- `warn_secrets` — true if any changed path matches secret-like patterns (`.env`, `credentials`, `.pem`, `id_rsa`, keystores, etc.)
- `risky_files` — comma-separated list of the offenders (first 5)

**Pre-flight repo-state check.** Before dispatching reviewers, refuse to run on a dirty tree:

```bash
if git ls-files -u | grep -q . ; then
  echo "Working tree has unresolved merge conflicts. Resolve them or stash, then re-run." >&2
  exit 2
fi
if [ -n "$(git diff --check 2>/dev/null)" ]; then
  echo "Working tree has whitespace/conflict markers. Inspect with 'git diff --check' first." >&2
  exit 2
fi
```

Reviewers shown a half-resolved state will hallucinate confidently about the broken hunks.

**Before proceeding, check both warnings:**

- **On `warn_large_diff: true`**, stop and confirm with the user. Reviewers scale linearly with diff size; a big PR can easily cost 100k+ tokens per reviewer. Offer options: proceed anyway, narrow the scope to specific files via a custom prompt, or skip the run.
- **On `warn_secrets: true`**, show the flagged paths to the user and get explicit consent before sending the diff. All reviewers ingest the full diff (across three providers — OpenAI, Google, Moonshot) — even rotated-and-removed secrets would leave the machine. Path-based detection is a conservative first line; false positives (a file legitimately named `secret-sauce.md`) are fine, the user will wave them through.

If either warning fires, do **not** proceed silently. A skill that quietly sends sensitive content or bleeds tokens is worse than one that asks.

`worktree.sh start` writes that JSON to `$run_dir/context.json` itself — you do not need to. It records `head_sha` (the commit the worktree is actually on, which is what a later stamp must carry), plus `base_sha`, `ref`, `id`, `repo`, and `started_at`. It also records `wrapper_sha`/`wrapper_branch`/`wrapper_dirty` — the commit, branch, and dirty state of THIS SKILL'S OWN checkout (not the target repo's worktree) at the moment the round started, so a review launched from the shared symlinked install (`~/.claude/skills/cross-review` → this repo's `cross-review/`) records which wrapper actually did the reviewing, whether or not it was pushed. `cd` into `$worktree`; future steps use `$run_dir` for outputs and `$worktree` as cwd.

> This used to read "Save the JSON to `$run_dir/context.json`" — prose, which an agent can skip, and did. On 2026-08-11 six kindred-mama-ai PRs (#3214, #3252, #3264, #3269, #3276, #3280) had 68–676KB of real reviewer output on disk, no `context.json`, and no posted comment; nothing could tell them from PRs nobody reviewed. A run that never recorded its SHA cannot be reconciled afterwards at any price, so the script records it.

Mint `run_id="$(basename "$run_dir")"` now — `worktree.sh` already builds `run_dir` from a globally-unique `<repo>-<id>-<ts>-<pid>` name, so its basename is a ready-made join key. Every finding-lifecycle event (step 4/4.5) and the runlog entry (step 9.5) for this pass carry this same `run_id`, so they can be joined later.

#### 2b. Path-scoped rounds (`--paths`) — reviewing a huge change in focused rounds

A round normally reviews the whole `base...head` diff. When that diff is too big for one round (the `warn_large_diff` flag, or a monorepo change spanning unrelated areas), restrict the round to a set of git pathspecs instead of hand-building synthetic base/ref commits:

```bash
# 1. Ask for a split (offline, deterministic; JSON on stdout, a table on stderr)
bash ~/.claude/skills/cross-review/scripts/plan_rounds.sh --base <base> --ref <head> --max-lines 3000 [--group-by dir|top]

# 2. One round per suggested set — the round's `flags` string is ready to paste
bash ~/.claude/skills/cross-review/scripts/worktree.sh start --ref <head> --id <slug>-r1 --base <base> --paths 'apps/web/,docs/'
bash ~/.claude/skills/cross-review/scripts/run_reviewers.sh --base <base> --reviewers "$roster" \
  --subject-id <slug>-r1 --out "$run_dir/raw"          # --paths is read from $run_dir/context.json
```

- **`worktree.sh start --paths a/,b/*.ts`** (also repeatable `--path`, or `CROSS_REVIEW_PATHS`) records the normalised list (`paths`, `paths_hash`, `paths_mode: "filtered"`, `base_is_ancestor`) in `context.json` and computes `size_files`, `size_lines`, `warn_large_diff`, `warn_secrets` and `risky_files` over the **filtered diff only**. Pathspecs are repo-relative; absolute paths and `..` are refused; `a,b` and `b,a,a` are the same round. A scope lists what a round reviews, so git pathspec magic is refused too: no excludes (`:!x`, `:^x`, `:(exclude)x`), no `:(top)` or `:/`. The one accepted form is `:(literal)<path>`, which `plan_rounds.sh` emits for a filename that starts with `:` or contains a glob character. To leave something out, list the paths you do want. A comma cannot appear inside one `--paths` value — use repeated `--path`, whose value is one pathspec, commas included. A wildcard (`src/*.ts`) reaches git as written; it is never expanded against the caller's working directory.
- **`run_reviewers.sh`** reads `--paths`/`--path`/`CROSS_REVIEW_PATHS` or, by default, the `paths` in `context.json` next to `--out`, and applies it to every diff and file set it builds: the inlined `<diff>` (line caps unchanged), the whole-changed-files block, the `diff --stat` summary, the doc-narrative detection, the agy prompt, the tool loop. Every lane's prompt says **"Review ONLY changes in these paths; other files are context"** and lists the in-scope files. Tool-armed seats may still read any tracked file for surrounding context, but their prompt says findings must be about the in-scope paths. A `--snapshot-dir` snapshot is not filtered for you — build it from the same paths only; the prompt tells the seat that out-of-scope files in it are context only.
- **One run dir, one scope.** A run dir that `worktree.sh start --paths A` created stays scoped to A: its size and secret pre-flight covered A only, and the posted record and the run log describe the run dir by `context.json`. `run_reviewers.sh` refuses (exit 2, before any reviewer runs) a dispatch into it whose scope differs — `--no-paths`, `--paths B`, or a `CROSS_REVIEW_PATHS` that differs. For another scope start a new run dir, or pass an `--out` that is not inside this one. `--no-paths` still does its other job: outside a scoped run dir it turns `CROSS_REVIEW_PATHS` off for one full-diff dispatch.
- **codex caveat.** `codex exec review --base` does its own diffing and cannot be path-filtered, and `--base` and a positional prompt are mutually exclusive. With `--paths` set, codex therefore runs an **explicit prompt** (no `--base`) that embeds the filtered diff (same 8000-line budget) and is fed on stdin; the workspace-write sandbox and effort ladder are unchanged. `CROSS_REVIEW_CODEX_FORCE_BASE=1` (or `--codex-force-base`) restores the old unfiltered `--base` run — it then reviews the WHOLE diff and `paths_mode` records `base_unfiltered` (the runlog entry's `paths_mode` becomes `mixed`). The prompt is kept at `<out>/codex.prompt.txt`.
- **The descendant-base trap.** The diff is three-dot (`merge-base...ref`). A `--base` that is a *descendant* of `--ref` — what a hand-built "synthetic base commit" is — has `merge-base == ref`, so the diff is silently **empty** (`size_files 0, size_lines 0`) and reviewers would run on nothing. With `--paths`, `worktree.sh start`, `run_reviewers.sh` and `plan_rounds.sh` refuse that (exit 3 / 4 / 3) and also refuse an **empty filtered diff**; `--allow-non-ancestor-base` / `--allow-empty-paths` (or `CROSS_REVIEW_ALLOW_NON_ANCESTOR_BASE=1` / `CROSS_REVIEW_ALLOW_EMPTY_PATHS=1`) override. A base that merely *diverged* (the base branch moved on) is the normal PR shape: it is allowed and recorded as `base_is_ancestor: false`. Without `--paths` a descendant base still yields an empty diff, so pass a real ancestor.
- **A base with no merge base.** A `--base` that shares no history with the ref (unrelated histories, or a shallow clone cut below the fork point) has no three-dot diff at all; git exits 128 on it. `worktree.sh start` refuses it with exit 3 before it creates a worktree or run dir, and `run_reviewers.sh` with exit 4 (`run.meta.json` reason `base_no_merge_base`) before it dispatches. This holds **with or without `--paths`**, and neither `--allow-non-ancestor-base` nor `--allow-empty-paths` covers it: those accept an empty diff, and here there is no diff to be empty. Before this, `run_reviewers.sh` read git's 128 as "has a diff" and sent every lane an empty one. A `git diff` that fails for any other reason stops the round with exit 1.
- **Every `meta.json`** gets `paths` and `paths_mode` (`filtered`, or for codex `explicit_prompt` / `base_unfiltered`) when `--paths` is set; the runlog entry carries `paths`, `paths_hash` and `paths_mode` once (per-lane rows keep only `paths_mode`); `report_block.sh --paths <csv>` adds a `Paths:` line; `post_comment.sh` adds a visible **Scope** line and a `paths=<hash>` token on the marker, reading the scope from `context.json` or, when `run_reviewers.sh` was given `--paths` on its own, from the lanes' `meta.json` (in `raw/` or beside `findings.md`). `append_runlog.sh` reads the scope the same way: from `context.json`, or else the union of the lanes' `paths`, with `paths_hash` computed by the shared hasher (a lane stores none) and a round-level `paths_mode` of `filtered` or `mixed` — never a single lane's `explicit_prompt`. So a round scoped only by `run_reviewers.sh --paths` is logged with the same set and hash the posted record carries. One scoped lane makes the whole run dir scoped, so a full-diff round needs a fresh run dir; `run_reviewers.sh` warns, before it launches a full-diff round, when the run dir still holds a scoped lane in either layout (and refuses outright when the scope is in `context.json`, see above). These are additive fields (no `schema_version` bump, per `docs/decisions/2026-08-27-cross-review-ledger-schema-version-policy.md`); absent means the whole diff.
- **A path-scoped record is not a review of the whole PR, and it cannot clear a merge.** Both gates (`merge_preflight.sh` and `ci/cross-review-currency.sh`) pick a record by its `<!-- cross-review: sha=… -->` marker or the prose "Reviewed `<sha>`" and clear when that sha is the head; neither reads `paths=`. So `post_comment.sh` writes a scoped record that could clear something (verdict `CLEAN`, `FIXES_APPLIED`, or none) with neither stamp: its marker is `<!-- cross-review-scoped: sha=… pass=… paths=<hash> -->` (same fields, a tag no gate matches) and its prose says "Path-scoped review of `<sha>`". The gates then do not see it at all — it neither clears the merge nor hides the full-diff records. A scoped record whose verdict is `BLOCKED` or `NEEDS_DECISION` keeps the ordinary stamps, because it can only withhold a merge and should. This is enforced where the record is written so it also holds for older copies of the gate in other repos. Consequence: a PR reviewed **only** by scoped rounds never clears on its own — `merge_preflight.sh` reports `unbound` and the currency check reports a record with no SHA stamp. Finish a plan of scoped rounds with one full-diff round at the final head (or use the documented override). Pinned by `tests/test_post_comment_paths.sh`.
- **Repeat-pass guard / effort ladder.** The state key is `(project, subject-id)` — the project is the repository's identity: `derive_project` (the #39 rule) on the main worktree from `git worktree list`, i.e. `remote:<host>/<owner>/<repo>` with an origin, else the resolved main-worktree path, so every worktree a review's passes run in shares one key and same-named repos never do (#259) — plus, only when paths are set, a digest of the pathspec list, so a scoped round neither collides with a full-diff round of the same subject nor inherits its pass count (codex stays at full effort on the first pass of each scope). An origin that is a local path (`../upstream.git`, `/srv/x.git`, `file://`) is not an identity, so those repos key on the main-worktree path. #259 changed every key once, so pass counters restarted at 1 when it landed. Give each scope a distinct `--id`/`--subject-id` anyway when you can — it also keeps run dirs and PR comments apart.
- **`plan_rounds.sh --base <b> --ref <r> [--max-lines 3000] [--group-by dir|top] [--format both|json|table]`** reads the diff, groups changed files by top-level directory (`top`) or recursively splits any group over budget by its next path component (`dir`, default), packs the groups into balanced rounds under the line budget (least-loaded-first, deterministic), and prints each round's `--paths` set; an unsplittable unit over budget is flagged `over_budget`. Exit 3 on the descendant-base trap, 1 on an empty diff.

### 2.5. What the text-only seats can see (default: the whole changed files)

Most of the fleet cannot read files. `codex` roams the worktree as an agent and the two agy laps get the repository mounted with file-reading tools, but **everything else** — `kimi`, the OpenRouter pool, `kimi27`/`kimi3` — is a single chat completion with the diff pasted in and no tools. A seat that can only see a hunk is asked a question its input cannot answer, and every recurring false-P0 shape on record is a claim about code *outside* the hunk (a portability claim never run, "this invalidates the suite", a case the enclosing function already handles). Adjudicated precision on 2026-08-24 lined up with the tiers exactly: `codex` 25/26 with file access, `qwen` 0/4 and `deepseek` 0/3 without (issue #69).

So by default `run_reviewers.sh` appends the **whole post-change contents of every file the diff touches** after the `<diff>` in every text-only seat's prompt (`--context-mode files`, the default; deleted files and binaries omitted; ordered by churn; capped at `CROSS_REVIEW_CONTEXT_BUDGET_BYTES`, default 300000, with any file that does not fit omitted whole and **named in the prompt** so the seat knows where its view ends). The diff still says what changed; the files say what surrounds it. `--context-mode diff` (or `CROSS_REVIEW_CONTEXT_MODE=diff`) restores the hunk-only prompt if you need to compare, or when the budget is the bottleneck. Every seat's `meta.json` records what it could see as `context_access` (`agent` | `workspace_read` | `file_context` | `snapshot` | `diff_only`) — step 4's scorer reads that to weight convergence (see `--meta-dir` there).

The tradeoff is explicit: whole-file context costs more tokens per text-only seat, every round. It buys back the scarce resource — the adjudication attention a human or agent spends building context to discard a false P0.

### 2.5b. Tools for the chat-completions seats — the wrapper-owned tool loop (default: learned per seat)

"Text-only" was a choice, not a constraint. Checked 2026-08-27: every pinned OpenRouter model advertises `tools` in `supported_parameters`, Moonshot's endpoint is OpenAI-compatible, and the reasons the wrapper gave for running them single-shot were stale. Rather than teach each vendor CLI a permission dialect (the agy soft-deny saga; kimi's adapter quirks), **the wrapper is the harness** (`scripts/lib_tool_loop.sh`): `run_reviewers.sh` drives a bounded multi-turn conversation with a fixed toolset that it executes itself, in the parent's sandbox, identically for the whole OpenRouter pool, `kimi27`/`kimi3`, and every first-party lane that lands on OpenRouter as a `fallback` — which is how codex keeps its agent-ness when its own lane is down.

Three arms, `--tool-mode` / `CROSS_REVIEW_TOOL_MODE`:

| arm | what the seat gets | `context_access` |
|---|---|---|
| `off` | the pre-2026-08-27 single shot (diff + whole changed files) | `file_context` |
| `read` | `read_file` (a range of any tracked file, post-change), `search` (`git grep -n -E`), `list_files` | `tool_read` |
| `check` | `read` + `run_check` — runs the repository's **own** declared verify entrypoint (`CROSS_REVIEW_CHECK_CMD` → `.claude/verify.sh` → `package.json` `verify` → `Makefile verify`/`check`) once per round, cached across seats | `tool_check` |

**The model never chooses a command.** `run_check` is the repo's command or nothing; a repo with no entrypoint has no `check` arm (a request degrades to `read`, basis `…:no_check_entrypoint`) — and neither does a repo the operator has not vouched for: `run_check` executes a command the **reviewed branch** controls, in the wrapper's own environment (HOME, keys, network), so the learner may only pick `check` when `CROSS_REVIEW_TOOL_CHECK_TRUST=1` is set; an explicit `CROSS_REVIEW_TOOL_MODE=check` vouches for that round. Leave both unset for pull requests from strangers. The check runs under the smaller of `CROSS_REVIEW_CHECK_TIMEOUT_S` and what is left of the lane's budget. `read_file` serves tracked, non-symlink, text files inside the repo root only, capped per call (400 lines) and per seat (`CROSS_REVIEW_TOOL_READ_BUDGET_BYTES`, default 400000), refuses the `worktree.sh` secret-path pattern outright and redacts its secret-content pattern from what it returns. `search` takes the pattern as an argument (never eval'd), refuses a `path_glob` that matches the secret-path pattern, and drops every hit whose path matches it. The step budget (`CROSS_REVIEW_TOOL_MAX_STEPS`, default 8) ends with one forced final turn (`tool_choice: none`); so does the wall budget, as soon as two more turns as slow as the slowest so far would not fit (`tool_stats.wall_forced`). A tool-armed lane's wall budget is the seat's `timeout_s` plus `(max_steps + 1) × prompt_KB / wall_kb_per_s` seconds (every turn re-sends the whole prefix), capped at `wall_cap_s` and logged as `budget scaled`; an explicit `--timeout` / `--timeout-<seat>` is honoured verbatim (#159). Whole-file paste (step 2.5) stays on underneath by default — tools add on top; `CROSS_REVIEW_TOOL_CONTEXT=diff` drops it when tools are on. Every turn's request/response is kept (`<seat>.turn.<n>.*.json`) and every call is one line in `<seat>.tools.jsonl`.

**`auto` (the default) is self-learning, per seat.** `scripts/tool_policy.sh --reviewer <seat>` picks the arm from the ledgers this skill already keeps — `runlog.jsonl` (each run's `tool_stats.mode`, status, cost, findings counts) and `finding_events.jsonl` (unanchored findings) — the same way `leaderboard.sh` scores. Per (seat, arm): `reward = 0.6·r_q + 0.4·r_ok − cost_lambda·cost_usd`, where `r_q` is the run's precision proxy `(findings − dropped − 0.5·unanchored)/findings` (0.5 when the run found nothing — uninformative), then UCB `mean + ucb_c·√(ln(N+1)/(n+1))` with an optimistic prior for untried arms so each gets sampled, and a demotion rule (≥ `min_samples` runs and reliability < 0.5 → the loop breaks that model, arm out). Runs the provider never judged are not samples: `failure_kind` `provider_billing` / `provider_rate_limited` / `provider_auth` / `transport_error` / `quota_exhausted` (classified by `run_reviewers.sh` and the loop from the API error body — a 402 during an OpenRouter balance outage must not demote whichever arm was drawn) are reported as `excluded_runs` and skipped; a generic `provider_error` ("tools not supported on this route") *is* a sample, since that is what demotion is for. Ties go `read > check > off`. Deterministic, no hidden state: the decision and its basis (`override` | `pinned` | `learned` | `default`) are stamped into the seat's `meta.json` → runlog, so the next round sees it and `tool_policy.sh --reviewer <seat> --explain` (or `--all --mode table`) reproduces any decision. Historical single-shot rows are the `off` arm's samples, so the learner starts with a real baseline, not a blank.

**Tunables** live in `reviewer_profiles.json` `_synthesis_rules.tool_policy` (defaults for the numbers above, `default_mode`, `ucb_c`, `min_samples`, `cost_lambda`, `window`) and are overridden per run by the `CROSS_REVIEW_TOOL_*` / `CROSS_REVIEW_CHECK_*` env; a seat's own `tools: {mode, max_steps, read_budget_bytes}` pins it and stops learning for it. `--tool-mode off` reproduces the pre-feature round byte-for-byte.

`score_findings.sh` weights `tool_read`/`tool_check` at 1.0 — a seat that read the surrounding code or ran the suite is a full capability vote — and the scorer's independence rules (step 4) apply unchanged: two seats sharing a *model* still share a blind spot, tools or not.

**Optional: a `repomix-handoff` snapshot instead.** For a diff whose changed files blow the budget, or when a seat needs a curated slice (imports one hop out, a path-scoped view), build a token-budgeted snapshot and pass `--snapshot-dir "$run_dir"` to `run_reviewers.sh` (step 3): for each dispatched reviewer `<r>` it looks for `$run_dir/snapshot-<r>.md`, then `.xml`, then `.txt` (first match wins) and, if found, uses that file's contents as the code-context block **instead of** the diff and the whole-file block — a snapshot is the seat's entire view, so it is not doubled up. A reviewer with no matching file keeps the default path. This is a sibling skill, not a hard dependency; if `repomix-handoff` is missing, skip it.

```bash
# Detect availability — exits 0 if the sibling skill + repomix are both installed
if [ -x ~/.claude/skills/repomix-handoff/scripts/detect_repomix.sh ] && \
   ~/.claude/skills/repomix-handoff/scripts/detect_repomix.sh | grep -q '"available": true'; then
  # Loop over THIS ROUND'S roster, not the full fleet. handoff.sh's --reviewer
  # presets are codex|gemini|kimi|claude only — map every other seat onto the
  # preset with the matching context budget (an unknown --reviewer is a usage
  # error, exit 2, and the loop would produce nothing).
  for r in $(echo "$roster" | tr ',' ' '); do
    case "$r" in
      codex|kimi) preset="$r" ;;
      glm-coding) preset=kimi ;;   # 200k-class budget, same diff-only shape as kimi
      gemini-pro) preset=gemini ;;
      *) preset=kimi ;;   # OpenRouter pool / kimi27 / kimi3: 160–200k-class budgets
    esac
    bash ~/.claude/skills/repomix-handoff/scripts/handoff.sh \
      --reviewer "$preset" --base <base-branch> \
      --output "$run_dir/snapshot-$r.md" >/dev/null
  done
fi
```

**agy-lap size cap**: agy's `-p` is argv-only (no stdin/file prompt mode), so for gemini-pro a snapshot whose assembled prompt would exceed the 100KB argv guard is refused with a stderr WARN and that lap falls back to the raw diff — in practice keep agy snapshots under ~90KB, or accept the fallback. **codex is the one exception**: `codex exec review --base` does its own diffing internally and has no text-embedded diff to swap out, so a `snapshot-codex.*` file is ignored — if you need to bound codex's input too, drop `--base` and build a custom prompt by hand (see `references/cli_flags.md`).

| Reviewer | handoff preset | Style | Max tokens |
|---|---|---|---|
| codex       | codex  | XML      | 160k |
| gemini-pro  | gemini | Markdown | 1M   |
| kimi        | kimi   | Markdown | 200k |
| OpenRouter pool / kimi27 / kimi3 | kimi | Markdown | 200k |

**Skip the snapshot** if `warn_secrets: true` is still unresolved — bound or unbound, packed snapshots still contain whatever you pack. (The default whole-file block has the same property: it embeds the changed files as they are.)

### 2.6. (Optional) Enrich the reviewer prompt with `/impact` and `ast-grep scan`

Reviewers do better when they know what's affected and which project-specific rules already exist. Both checks are sibling skills / tools — degrade gracefully if missing.

**`/impact` — blast radius:** runs reverse-dep analysis to list affected files + recommended test files. Append to `$run_dir/context.md` so reviewers see it.

```bash
if [ -x ~/.claude/skills/impact/scripts/impact.sh ]; then
  bash ~/.claude/skills/impact/scripts/impact.sh --base "$base_branch" --json \
    > "$run_dir/impact.json" 2>/dev/null || true
fi
```

**`ast-grep scan` — project rules:** if the target repo has `sgconfig.yml` at its root, run a scan over the diff and surface findings. Catches violations of repo-specific architectural rules (e.g. "do not write to `memory_items` outside `FirestoreMemoryClient`") that reviewers wouldn't know to look for.

```bash
if [ -f "$worktree/sgconfig.yml" ] && command -v ast-grep >/dev/null; then
  ( cd "$worktree" && ast-grep scan --json=stream 2>/dev/null ) \
    > "$run_dir/sgscan.jsonl" || true
fi
```

When either file exists, generate the summary deterministically — do **not** summarize by hand and do **not** dump full JSON into the prompt:

```bash
bash ~/.claude/skills/cross-review/scripts/digest_context.sh \
  --sgscan "$run_dir/sgscan.jsonl" --impact "$run_dir/impact.json" \
  >> "$run_dir/context.md"
```

`digest_context.sh` emits a ≤20-line markdown digest (findings grouped by rule, top offending files, affected-file/test counts with overflow markers) — byte-identical for identical inputs. Splice its stdout into the reviewer prompt's preamble. Either flag may be omitted when that input doesn't exist.

### 3. Pick the roster and run reviewers in parallel

**Call `select_roster.sh` yourself first** (rather than leaving it to `run_reviewers.sh`'s internal default) so this round's draw gets a durable record instead of only a stderr line a human happens to read once:

```bash
bash ~/.claude/skills/cross-review/scripts/select_roster.sh --json --extras 2 \
  > "$run_dir/roster_decision.json"
roster="$(jq -r '.roster' "$run_dir/roster_decision.json")"

bash ~/.claude/skills/cross-review/scripts/run_reviewers.sh \
  --base <base-branch> \
  --reviewers "$roster" \
  --subject-id <the same --id you gave worktree.sh> \
  --out "$run_dir/raw"
```

**`--subject-id` is not optional in the worktree flow.** The repeat-pass guard and
the codex effort ladder key their state on (project, subject), and without a
subject there is no key. `run_reviewers.sh` falls back to asking git for the
branch, and inside a worktree git has no answer — a worktree sits on a detached
HEAD, where `git branch --show-current` prints nothing and exits 0. So the gate
never fires, `--record` writes nothing, and the pass counter answers 1 forever,
leaving codex at full effort on every pass. Both guards shipped inert in
production for exactly this reason (2026-08-30), and every test passed
throughout, because tests run on a branch.

Pass the **`--id`** you gave `worktree.sh start`, not the `--ref`. The id is a
stable per-review slug (`pr-213`): constant across the passes of one review,
distinct between reviews. `--ref` is documented as branch-or-sha and is a SHA in
the common flow, so keying on it would mint a fresh key every pass — the guard
would find no prior round and never fire, silently, looking exactly like the bug
this flag fixes. `CROSS_REVIEW_SUBJECT_ID` is the same channel if you would
rather export it.

Omit it when reviewing a plain checkout that is on a real branch; the git-derived
behaviour is unchanged there.

`select_roster.sh --json` picks codex + the flagged baselines (`glm-coding` and `kimi` by default) plus a leaderboard-weighted random draw from the rotation pool (default 2 picks, always ≥3 reviewers total), and its stdout carries the full decision record: `roster`, `baselines`, `selected`, `seed`, `policy_version`, and a `candidates` array (every pool member considered, with its score/weight/latest_status). The stderr candidate lines are still printed for the log tail — surface the roster line to the user same as before. Pass `--reviewers <comma-list>` directly to `run_reviewers.sh` (skipping `select_roster.sh` entirely) only when the user asks for specific reviewers or for the full fleet.

The wrapper handles the flag dialects:

- `codex exec review --base <branch> --full-auto`
  (with `--paths`: `codex exec review -` with an explicit prompt on stdin that embeds the filtered diff — see 2b)
- `agy --model "<route's display name, e.g. Gemini Hydrogen (XHigh)>" --sandbox -p '<prompt>'` — the **gemini-pro** reviewer (the one Gemini seat; model and level come from the router, never `--effort`)
- `kimi --plan --print --quiet` with the prompt piped via stdin — the diff (8000-line budget; over it, whole files are packed source first and the rest are named — `scripts/budget_diff.sh`) followed by the whole changed files (step 2.5; `--context-mode diff` to drop them)
- `curl` against the OpenRouter chat-completions API with the same diff + whole-changed-files prompt as kimi, plus the wrapper-owned tool loop when the seat's learned arm is `read`/`check` (step 2.5b) — the whole rotation pool: **glm** (`z-ai/glm-5.4`), **deepseek** (`deepseek/deepseek-v4-pro-0813`), **mimo** (`xiaomi/mimo-v2.5`), **minimax** (`minimax/minimax-m3`), **qwen** (`qwen/qwen3-coder-next`), **devstral** (`mistralai/mistral-large-2512`), **laguna** (`poolside/laguna-s-2.1`), **kat** (`kwaipilot/kat-coder-pro-v2.5`), **north** (`cohere/north-mini-code:free`), **nemotron** (`nvidia/nemotron-3.5-lightning:free`), **spark** (`meta/muse-spark-1.2`), **seed** (`bytedance-seed/seed-2.0-code`), **grok** (`x-ai/grok-4.6`), **longcat** (`meituan/longcat-2.0`), **inkling** (`thinkingmachines/inkling`)
- Same curl body against the **direct Moonshot** chat-completions endpoint — **kimi27** (`kimi-k2.7-code`, cli label `moonshot` in meta.json) and **kimi3** (`kimi-k3`, cli label `moonshot` in meta.json)

Outputs land at `<reviewer>.{stdout,stderr,meta.json}` (OpenRouter reviewers also write `request.json`/`response.json` for audit); each `meta.json` carries `model`, `cli`, and `context_access` (what the seat could see: `agent` for codex, `workspace_read` for the agy laps, `file_context` / `snapshot` / `diff_only` for the text-only lanes); the chat lanes also stamp `cost_usd`, `tokens_prompt` / `tokens_completion`, the prompt-cache counters `tokens_cached` / `tokens_cache_write`, and `upstream_provider` (the host OpenRouter routed to — see "Prompt caching" below) — and, for the agy laps, a `failure_kind` field (`quota_exhausted` | `agy_panic` | `empty_output` | null). A first-party lap that fails on an ACCOUNT wall is re-run over OpenRouter when its profile enables `or_fallback` (meta then carries a `fallback` object with `used`/`succeeded`); anything else drops out and its meta says why. The wrapper returns when all are done.


**Seat statuses and the empty-result rule.** The runlog stamps each seat `ok` | `fallback` | `quota` | `permission_denied` | `degenerate` (repetition loop) | `no_verdict` (preamble-only prose) | `empty_result` | `empty` | `timed_out` | `failed` | `skipped`. Only `ok` (and a succeeded `fallback`) counts toward the "≥3 reviewers" / CLEAN tally, and anything else is a reliability failure on the leaderboard. **`empty_result`** (`failure_kind: "empty_result"`, rc 5, retried once like other rc-5 failures) is a "clean" vote nobody earned: on nem-contracts #9 and nem-village #52/#53/#55 (2026-10-30) `glm-coding` returned `{"findings": []}` or `{}` after 1 turn and 0 tool calls, sometimes with a stub note ("Analysis pending tool verification"), and a "3-seat clean" round was really one or two reviewers. The exact rule (`output_empty_result` in `run_reviewers.sh`, applied to the OpenRouter/Z.ai lane and the kimi lane): the reply must parse as a JSON object (a ```json fence is fine; prose replies belong to `no_verdict`), then it is `empty_result` if (1) it is `{}`, or (2) `.findings` is an empty array and the other string fields are under 400 chars and contain a stub marker (`pending`, `awaiting`, `not yet`, `to be verified/confirmed/determined`, `unable to verify/complete`, `incomplete`, `placeholder`, `tool verification`), or (3) `.findings` is an empty array, tool-call telemetry exists (the tool loop ran) and recorded 0 calls, and the other string fields are under 200 chars. Never penalised: any non-empty `findings`, an empty-findings reply with 200+ chars of reasoning, and a bare `{"findings": []}` from a seat with no tool-call telemetry (tool arm off, CLI lanes) and no stub marker. When you tally a round, count `ok` seats only and say how many seats went `empty_result` in the summary; a round whose clean verdict rests on fewer than 3 `ok` seats is not a 3-seat clean.

**Modes:**
- **rotation** (default): baselines + weighted draw, as above.
- **swarm**: `--reviewers` with every reviewer the detect step found. Maximum coverage, maximum tokens — for release-critical reviews.
- **solo**: run just one (the fastest available). Useful when the user wants a quick sniff test.

**Round deadline + trailing reviewers (speed without quality loss).** A round should return in **~10 minutes**. Some reviewers legitimately need far longer on large diffs — kimi-k2.5's thinking mode runs ~500s per 1,000 diff lines (observed: 43 min on a 4.6k-line diff), and some OpenRouter models stream slowly on 300KB prompts. Do NOT block the round on them and do NOT truncate their input. Instead:

1. Before dispatching, estimate each roster member's duration: leaderboard `p50_duration_s`, plus kimi's size scaling (`~84s + 500s × diff_klines`).
2. Any reviewer predicted well past the deadline becomes **trailing**: dispatch it as a *separate* background `run_reviewers.sh --reviewers <r>` call into the same `$run_dir/raw`, and run the main round without it.
3. Synthesize, verify, and post the pass on time from the delivered reviews, noting `<r> trailing` in the report block and PR comment.
4. When the trailing reviewer lands, read its output; if it adds real findings, post a short addendum comment and fold them into the next pass's triage. Its meta is on disk, so the runlog entry for the pass can be appended after it lands (or note it as trailing).
5. On large diffs, add one extra fast rotation pick (`--extras 3`) so breadth compensates while depth trails.

The principle (Gabriel, 2026-07-01): **latency shapes scheduling — who is drawn, what trails — never the quality bar.** Baselines stay on every round, verification gates always run, no reviewer's input gets silently truncated.

The wrapper logs timing and exit codes per reviewer. If one fails, continue with the rest — a partial review is still useful. If all fail, stop and surface the errors.

### 4. Synthesize findings

**First, run the deterministic pre-pass.** The curl-lane reviewers (OpenRouter pool + kimi27/kimi3) are forced to answer in the findings-JSON schema (`response_format: json_object` + `references/json_findings_suffix.txt`), so their output needs no LLM extraction:

```bash
bash ~/.claude/skills/cross-review/scripts/merge_raw_findings.sh \
  --raw "$run_dir/raw" --out "$run_dir/findings.premerged.json" --emit-events "$run_id"
```

`--emit-events` appends one `duplicate_merged` event per reviewer that reported a (file, claim) pair already reported by an earlier reviewer this pass — so a seat that only echoes others is visible in `finding_events.jsonl` even before fingerprinting.

Every reviewer whose stdout parsed cleanly is folded into `findings.premerged.json` with `sources` tags; reviewers listed as `unparsed:` on stderr (the CLI prose lanes — codex, agy laps, kimi CLI — plus any curl-lane reviewer that ignored the schema) are yours to extract by hand. Then score the merged set deterministically:

```bash
bash ~/.claude/skills/cross-review/scripts/score_findings.sh \
  --findings "$run_dir/findings.json" --meta-dir "$run_dir/raw" \
  --out "$run_dir/findings.scored.json"
```

`score_findings.sh` computes `providers`, `provider_votes`, `context_access`, `capability_votes`, `convergent`, `disposition` (from the `skip_unless_convergent`/`high_precision`/`trust_if_convergent` priors), and `rank_score` — the provider-vote, capability and prior arithmetic below is encoded there; trust its output over head-math. **Pass `--meta-dir "$run_dir/raw"`**: that is where each seat's `meta.json` says what it could actually see this run (`context_access`). Without it the scorer assumes every text-only seat saw only the hunk, which under-counts — never over-trusts — and it prints a hint when that assumption changed a verdict.

Read the remaining **unparsed** files under `raw/` yourself — for those free-form outputs you (the model) are still the extractor. For each such file:

- Pull out concrete issues tied to specific files/lines when possible.
- Drop pure praise, filler, and anything not actionable.
- Note the reviewer (codex / gemini-pro / kimi / glm) so the user can see agreement vs. disagreement.

Produce a merged list at `$run_dir/findings.md` with this structure:

```markdown
# Cross-review findings — <branch> vs <base>

## Critical
- **[file:line]** <one-line title> (sources: codex, gemini-pro, kimi)
  <why it matters, concrete fix sketch if offered>

## High
- ...

## Medium
- ...

## Low / nits
- ... (can be batched; don't need individual treatment)
```

**Severity rubric** (borrow the reviewers' judgment when they offer one, otherwise apply yours):

- **Critical**: breaks correctness, leaks secrets, opens security hole, crashes in normal use.
- **High**: violates a project constraint from CLAUDE.md (e.g., hardcoded colors vs. design tokens, mocks in integration tests), wrong semantics that tests wouldn't catch, bad defaults.
- **Medium**: risky edge case, poor error handling at a boundary, unclear naming that will trip future readers.
- **Low / nit**: style, minor phrasing, minor optimization.

When multiple reviewers flag the same issue at different severities, take the highest one and note the disagreement. Convergence across providers is a very strong signal; a finding flagged by only one deserves more skepticism.

**Provider independence matters more than reviewer count.** Every profile in `reviewer_profiles.json` carries an explicit `provider` field (openai, google, moonshot, zhipu, deepseek, xiaomi, minimax, sakana, cohere, nvidia) — count convergence by distinct providers, not reviewer names. Weight a codex+gemini-pro+kimi agreement far above one from reviewers that share a provider, even though both are "two reviewers." (Historical runlog rows may still list `antigravity`, the retired Flash lap, as a second Google vote — count it with gemini-pro as one.) Routing wrinkle: the OpenRouter pool rides one router but each model is its own provider vote — OpenRouter is a router, not a provider. See `reviewer_profiles.json` `_synthesis_rules.provider_independence`.

**Capability is the second independence axis.** The provider rule exists because two seats sharing a model share a blind spot. Two seats sharing an *input truncation* share one for the same reason: if neither could see past the hunk, their agreement is the same inference from the same partial input, not corroboration — that is how the false portability Highs and the "this invalidates the suite" claims got as far as they did looking corroborated. `score_findings.sh` therefore weights each provider's vote by the best `context_access` among its seats (`agent` / `workspace_read` / `file_context` / `snapshot` / `tool_read` / `tool_check` = 1.0, `diff_only` = 0.5; `_synthesis_rules.context_access_weights`) and a finding is `convergent` only when `provider_votes >= 2` **and** `capability_votes >= 1.5` (`_synthesis_rules.convergence_min_capability`). In practice: codex + one hunk-only seat converges (1.5); two hunk-only seats do not (1.0), however many providers they are; three hunk-only seats do (1.5). Where the floor blocked an agreement the finding carries a `convergence_note` naming each seat's access — read it before treating that agreement as evidence. A seat's access comes from its dispatch lane (`prompt_style`), upgraded by what `run_reviewers.sh` recorded in `meta.json` for this run (step 2.5's whole-file block makes the text-only seats `file_context`), never from a hand-maintained field.

**Apply per-reviewer priors from `references/reviewer_profiles.json` when triaging:**

- A finding tagged `skip_unless_convergent` for that reviewer's severity should be dropped unless it is `convergent` in the scorer's sense above. Codex P3 nits and kimi Low/nit findings are the typical examples. (Antigravity backing gemini-pro doesn't lift a `skip_unless_convergent` finding, since they're one provider — and neither does a second hunk-only seat backing a first.)
- A finding tagged `high_precision` (codex P1 today) should rank as near-certain real even if solo.
- `trust_if_convergent` means: keep when the finding is `convergent`; downgrade or move to "verify" when it is not — solo, same-provider, or hunk-only agreement alike.
- When two reviewers disagree on severity, break the tie with `synthesis_weight` (higher weight wins).

These priors live in `reviewer_profiles.json` — read once at synthesis time, edit there (not inline) when tuning. The analyzer's `--mode report` will eventually suggest edits to these values based on observed convergence and precision rates.

**Also emit a structured `findings.json` sidecar** next to `findings.md` — this feeds the fingerprint step below, which in turn feeds the step 4.5 verification gate. One object per finding:

```json
{
  "base": "<base-ref>", "head": "HEAD",
  "findings": [
    { "id": "f1", "severity": "Critical|High|Medium|Low",
      "file": "path/relative/to/repo", "line": 42,
      "snippet": "the exact offending line(s) the reviewer quoted, verbatim",
      "claim": "one-line statement of what is wrong",
      "sources": ["codex", "gemini-pro"], "suggested_fix": "optional" }
  ]
}
```

The `id` here is just a local sequence number for this pass — `fingerprint_findings.sh` (next step) replaces it with a stable, content-derived id before anchor/fact-check run. The `snippet` field is load-bearing: it is what the anchor pass matches against the diff and what the fact-check pass falsifies. When a reviewer didn't quote the offending code, pull the line from the diff yourself; if you genuinely can't, leave `snippet` empty (that finding simply won't be anchorable).

**Fingerprint findings** — give each finding a stable id before anchor/fact-check touch it, so its lifecycle can be tracked across passes:

```bash
bash ~/.claude/skills/cross-review/scripts/fingerprint_findings.sh \
  --findings "$run_dir/findings.json" --repo-root "$worktree" \
  --out "$run_dir/findings.fingerprinted.json" --emit-events "$run_id"
```

Replaces each finding's `id` (the local "f1" sequence number, preserved as `local_id`) with a stable `f-<hash>` derived from `project|file|claim` — so the same real-world issue keeps the same id pass-to-pass, which nothing did before. `--emit-events` appends one `proposed` event per (finding × contributing reviewer) to `~/.claude/skills/cross-review/finding_events.jsonl`. Feed `findings.fingerprinted.json` — not the raw `findings.json` — into the anchor step below.

`--repo-root` derives the `project` namespace from repo IDENTITY (the `origin` remote, normalized — protocol/credentials/`.git`-suffix stripped, host lowercased — or the absolute repo path when there's no remote), not from the checkout's directory basename. This closes a real collision: two different repos checked out under the same directory name (two clones both named `api`, say) used to mint identical `f-<hash>` ids for a same-file/same-claim finding and merge their lifecycle events in the one global `finding_events.jsonl` (issue #39). `--project <literal>` still works as a raw override if you need one (tests, or a namespace you want to force).

**Namespace epoch, not a ledger rewrite:** this is a go-forward fix only. Nothing here rewrites your existing `~/.claude/skills/cross-review/finding_events.jsonl` — that's real production data and out of scope for a repo-level change. Findings fingerprinted before you pick up `--repo-root` keep whatever id they already have; only findings fingerprinted after get the new, collision-resistant id. If you have currently-open findings under the old basename-derived namespace that you want to keep tracking under their new id, run `scripts/migrate_finding_namespace.sh` by hand (it is never invoked automatically, and it never edits your ledger in place — it writes a remapped copy to `--out` for you to review and swap in yourself).

### 4.5 Verify findings — anchor + fact-check (recommended; required before auto-fix)

Two cheap passes that raise precision before any fix touches the tree. Lifted from open-code-review (see `docs/investigation-cr-ocr-ideas.md`). Run them in order on the `findings.fingerprinted.json` from the fingerprint step above:

**(a) Anchor — deterministic, no tokens.** Re-derive each finding's line by matching its `snippet` against the actual diff hunks:

```bash
bash ~/.claude/skills/cross-review/scripts/anchor_findings.sh \
  --findings "$run_dir/findings.fingerprinted.json" --base <base-branch> --repo "$worktree" \
  --out "$run_dir/findings.anchored.json" --emit-events "$run_id"
```

Each finding gains `anchor: {resolved, start_line, end_line, side}`; resolved findings get their `line` corrected. A finding with `anchor.resolved=false` (snippet found nowhere in the diff) is a strong **hallucinated-location** signal — mark it "⚠ unanchored" in `findings.md` and **do not auto-fix it without human confirmation**. Don't auto-drop it: a reviewer may legitimately cite an unchanged neighbouring line. `--emit-events` appends one `anchored` event per finding to `finding_events.jsonl`.

**(b) Fact-check — falsify-only LLM pass.** A cheap, diff-only reviewer removes findings the diff itself *disproves*:

```bash
bash ~/.claude/skills/cross-review/scripts/factcheck_findings.sh \
  --findings "$run_dir/findings.anchored.json" --base <base-branch> --repo "$worktree" \
  --reviewer agy --out "$run_dir/findings.verified.json" --emit-events "$run_id"
```

Each finding gains `factcheck: {verdict: "keep"|"drop", reason}`. The pass can **only drop a finding the diff actively contradicts** — it never invents findings and keeps anything it merely can't confirm (recall-safe by design; `references/factcheck_prompt.txt`). It is **fail-safe**: any error/timeout/unparseable response keeps every finding. When agy fails or returns empty (quota/panic/auth), the script retries once via `deepseek/deepseek-v4-flash` on OpenRouter only when `CROSS_REVIEW_OPENROUTER=1` is enabled; the flag defaults to `0`, so otherwise every finding stays kept. The explicit `--reviewer openrouter` route uses the same gate. (DeepSeek Flash, not OR-hosted Gemini: first-party models are never routed through OpenRouter by policy.) Exclude `verdict:"drop"` findings from the auto-fix triage and note them (struck through, with the veto reason) in `findings.md` and the record. `--emit-events` appends one `factcheck_kept`/`factcheck_dropped` event per finding to `finding_events.jsonl` — including on the fail-safe keep-all paths, so a "agy was down, kept everything" round still lands in the ledger.

**Parent direct-source verification may replace this pass entirely.** When you (the orchestrating session) have already verified each finding against the actual source files, test runs, or a live smoke test — evidence *stronger* than a diff-only LLM veto — running the LLM fact-check adds nothing: skip it. Two conditions bind: (1) the evidence gate still applies — every `verdict:"drop"` needs concrete falsification evidence in `factcheck.reason` (`append_runlog.sh` rejects reasonless drops regardless of who did the verifying); (2) record the substitution in the runlog `notes` (e.g. "factcheck replaced by parent direct-source verification") so the self-improvement loop can distinguish a skipped gate from a substituted one. This formalizes the de facto pattern from the 2026-07-03 rounds (PRs #2619–#2621).

For each finding you verify this way, emit the lifecycle event directly (there is no script for this — it's the parent's own verdict, not a script's):

```bash
bash ~/.claude/skills/cross-review/scripts/append_finding_event.sh \
  --event parent_verified_kept --finding-id "$finding_id" --run-id "$run_id" \
  --fields '{"reason": "confirmed against source at <file:line>"}'
# or, on a drop — a reason is mandatory here too, same rule as append_runlog.sh:
bash ~/.claude/skills/cross-review/scripts/append_finding_event.sh \
  --event parent_verified_dropped --finding-id "$finding_id" --run-id "$run_id" \
  --fields '{"reason": "<concrete falsification evidence, e.g. what you read/ran that disproves it>"}'
```

**(c) Runtime-behavior claims — smoke-test in BOTH directions.** When a finding, or your reason for *declining* one, rests on a claim about runtime behavior — coreutils/awk/bash semantics, what an API actually returns, how a CLI parses a flag — run the 5-second smoke test before acting, whichever way you lean. The history cuts both ways: convergent findings have been falsified by one command (the 137→124 remap on PR #21 — two providers shared the same wrong `timeout -k` assumption; the `node -e` argv "Critical" on PR #13), and a solo finding that pattern-matched "probable false positive" was **confirmed** the same way (the awk backslash `od` test on PR #23). Pattern-matching on which reviewer said it, or how many agreed, is not verification. Record the outcome where it binds: a drop's evidence goes in `factcheck.reason` — **`append_runlog.sh` rejects reasonless drops** — and a confirmed falsification becomes a code comment at the exact line plus a regression test, so the guarantee travels with the code instead of living in session memory.

This gate is **cheap** (anchor is free; fact-check is one Flash-tier call) and most valuable exactly when auto-fix is opted in. Skip it only for a quick report-only sniff test. The `convergent` count and `Top` in the report block (step 9) should reflect the post-verification set.

### 5. Triage and apply fixes (opt-in only)

**Default is report-only.** The skill does **not** modify files or create commits unless the caller has explicitly opted in — either by passing `--apply-fixes` to the invoking skill command, or because the user said "apply the fixes" / "fix these and re-review" / equivalent in prose. If neither signal is present, skip this section and jump to step 7 (post the record).

This default exists because (a) the fix loop has far less production exposure than the detection phase, (b) a wrong auto-fix commit on the user's branch is hard to undo cleanly, and (c) reviewers sometimes flag things that are not actually bugs (see the RewardCard PR where `hardcoded Colors.dark` was intentional). When in doubt, the cheaper path is to report and let the user decide.

**When auto-fix is opted in:** first run the step 4.5 verification gate if you haven't. Triage operates on the **verified** set — `factcheck.verdict:"drop"` findings are excluded outright, and `anchor.resolved:false` findings are held for human confirmation rather than auto-fixed.

Triage policy: fix Critical and High findings where the reviewer's suggested fix is unambiguous; surface Medium for the user; ignore Low/nits unless asked.

For each fix:
1. Read the relevant files to understand the real context. The anchor pass already corrected `line` to the real hunk line (`anchor.start_line`) — trust that over the reviewer's original claim, and treat any still-unanchored finding as suspect.
2. If the suggested fix depends on a design decision (e.g., "should this be null-coalesced or throw?", "should this be a union type or an enum?"), stop and ask the user. Don't guess on semantics — the point of opt-in auto-fix is to handle the mechanical cases, not make product decisions.
3. Apply the change to the working tree (edit the file directly). Do **not** stage or commit yet — the gate below inspects the real, unstaged diff, not a hypothetical one.
4. **Suspicious-fix gate.** Immediately after applying, capture the actual diff of just this edit and run it through `verify_fix_safety.sh` before it goes anywhere near a commit:
   ```bash
   fix_diff_file="$run_dir/fix-${finding_id}.diff"
   git diff -- <the file(s) you just edited> > "$fix_diff_file"
   bash ~/.claude/skills/cross-review/scripts/verify_fix_safety.sh \
     --diff "$fix_diff_file" --out "$run_dir/fix_safety.json" \
     --finding-id "$finding_id" --applied --emit-events "$run_id"
   ```
   `--applied` and `--emit-events` append `fix_applied` (the edit landed) and then `fix_verified`/`fix_failed` (this gate's own verdict) to `finding_events.jsonl` — pass `--applied` only after the edit is actually on disk, since it's the caller's own claim that the fix was applied, not something this script infers.
   `git diff` (unstaged, scoped to the touched paths) is what makes `fix_diff_file` real — it reflects exactly the edit that was just made, not a pre-apply guess. Anchor and factcheck verify the *finding* — where it points, and whether the diff contradicts the claim. Neither checks whether the reviewer's *suggested fix* is itself safe to auto-apply, which is exactly the gap a crafted diff can exploit: get reviewers to converge on a plausible-sounding but dangerous suggestion ("remove this redundant check", "this validation is now unnecessary", "this auth guard is dead code") and let it ride the already-verified pipeline straight to a commit. `verify_fix_safety.sh` is a deterministic, no-LLM pattern check over the fix's own diff — removed auth/permission guards, weakened input validation, disabled or deleted tests, broadened security-relevant regexes — and returns `{"safe": bool, "reason", "matched": [...]}`. On `safe:false`, treat it exactly like an `anchor.resolved:false` finding: **revert the edit** (`git checkout -- <the file(s)>` or equivalent, since nothing was staged), hold for human confirmation, do not auto-commit. Its fail-safe direction is the opposite of factcheck's — ambiguity (empty/unreadable diff) defaults to `safe:false`, since this gate exists specifically to catch the case where everything else in the pipeline already said "proceed."
5. On `safe:true`, keep the change and run local checks if cheap: `pnpm lint` on touched packages, relevant unit tests. Don't run the full suite between every fix — batch and run once at the end of the pass.

When all Critical/High fixes for the pass are in, commit:

```bash
git add -p  # or specific paths
git commit -m "$(cat <<'EOF'
fix: address cross-review findings (pass <N>)

- <terse summary of what changed>

<the Co-Authored-By line from this session's commit attribution guidance>
EOF
)"
```

### 6. Re-review loop

After committing, re-run steps 3–5 and include the prior pass's findings table in the prompt preamble with the ask "verify each fix landed; scan only these new hunks for regressions." Choose `--base` from the commit graph:

- If the previous pass's HEAD is still an ancestor of the current HEAD, use that previous HEAD as `--base`. This reviews the new fix commits.
- If a rebase or history rewrite moved current HEAD off the previous pass's history, do **not** use that stale HEAD. Fetch the PR's actual target branch, name it with a fully qualified local or remote ref, and use the merge-base of current HEAD and that target for `--base`:

  ```bash
  target_ref=refs/remotes/origin/<actual-pr-target-branch>
  git fetch origin <actual-pr-target-branch>
  review_base="$(git merge-base HEAD "$target_ref")"
  bash ~/.claude/skills/cross-review/scripts/run_reviewers.sh \
    --base "$review_base" --target-ref "$target_ref" --out "$run_dir" \
    --reviewers "$reviewers"
  ```

  Derive the target from this PR; do not assume a repository-wide default. If the target ref is missing, ambiguous, or has no merge-base with HEAD, stop and resolve the target before dispatching reviewers. The guard refuses an unverified rebase baseline.

Use `select_roster.sh --fast` for re-pass rotation picks. A full re-review is appropriate when the fixes were structural enough to invalidate the original review's context. `--allow-full-rereview` can authorize that intentional full review when the ordinary history is available; after a rebase, the supplied base must still be the verified target merge-base.

> **This is now enforced, not advised.** `run_reviewers.sh` calls
> `scripts/check_repeat_pass.sh` before dispatching anything: if this
> project+branch already had a round at the *same* base and HEAD has moved
> since, the round is refused (exit 3). It also checks that an incremental
> base is the previous HEAD when that commit remains an ancestor; after a
> rebase it requires `--target-ref` and the exact target merge-base. It was
> prose until 2026-08-29, and prose lost — 29% of
> August's multi-pass rounds re-reviewed the full diff anyway (43 PRs,
> 162,929 diff lines re-read; PR #2168 read ~23,600 lines to review ~200).
> For a deliberate full re-review, pass `--allow-full-rereview` (or set
> `CROSS_REVIEW_ALLOW_FULL_REREVIEW=1`) — the escape hatch this paragraph
> already allowed, now stated explicitly rather than assumed. The guard fails
> **open**: a missing or unreadable state record never blocks a round. If a
> prior record exists but its commit objects are unavailable, the guard fails
> closed unless the caller supplies a verifiable target merge-base.
>
> The same record also sets **codex's reasoning effort**. `~/.codex/config.toml`
> pins `model_reasoning_effort` globally (it was `xhigh` in August, tuned for interactive deep
> work, and every one of August's 1,426 review runs inherited it — including
> pass-3 confirmations on 39-line diffs returning a 15-byte "no findings"
> verdict. The record now carries a pass counter, and effort follows what the
> pass is actually doing.
>
> **Escalate on findings (owner decision, 2026-11-22).** The ladder used to step
> effort *down* on later passes (pass 2 `min(high, config)`, pass 3+
> `min(medium, config)`). Once the owner set the config to `medium` on
> 2026-11-14 that ran medium on every pass and did nothing, and the data did not
> support stepping down anyway: across 359 codex runs since 2026-09-01,
> findings per run were 0.75 on pass 1, 0.61 on pass 2 and 0.73 on pass 3+. The
> ladder now points the other way:
>
> | pass | previous pass's worst kept finding | effort | `effort_source` |
> | ---- | ---------------------------------- | ------ | --------------- |
> | 1 | — | the config level | `config` |
> | 2+ | Critical or High | `high` (or the config, if already ≥ high) | `escalated_on_findings` |
> | 2+ | Medium, Low, none, or unknown | the config level | `config` |
>
> It **never steps down**, and it never escalates past `high` on its own. The
> previous pass's severity comes from `--prev-severity <level>` /
> `CROSS_REVIEW_PREV_SEVERITY` when the caller knows it (pass it — you just
> synthesized the findings), otherwise from `scripts/prior_severity.sh` on the
> run dir the repeat-pass guard recorded for the previous pass. That script
> reads `findings.verified.json` and `findings.scored.json` (when both exist, a
> finding must survive both), then
> `findings.json`, then `findings.md` (struck-through bullets skipped), skipping
> anything scored or fact-checked as `drop`. A JSON file with no `findings`
> array is not evidence of a clean pass. Records are ordered by dispatch time:
> a trailing seat from an earlier dispatch cannot overwrite a later pass's
> record, and the read-compare-write runs under a per-record lock. When both
> verified and scored files exist, findings are matched on their findings.json
> id so each file's vetoes apply. An invalid or empty `--prev-severity` exits 2;
> an unknown
> `--codex-effort` is warned about and ignored. `findings.premerged.json`
> (curl lanes only) counts only as positive evidence. No evidence reads as
> `unknown`, which does not escalate — a missing file can cost a deeper look,
> never extra spend. The global config is the owner's (`medium`, set
> deliberately); never raise it to make a pass deeper. If the config cannot be
> read, an escalated pass runs at `high` and any other pass sends no effort flag,
> so codex uses its own default. The effort a run used, its pass, and the severity
> it acted on are recorded in `codex.meta.json` (`effort`, `effort_source`,
> `pass_context`, `prior_severity`, `prior_severity_source`) and the runlog;
> `measure_codex_effort.sh` prints the distribution per pass. The counter
> restarts when the record goes stale, so a branch revisited days later starts
> at pass 1 again. Pin the level with
> `--codex-effort <minimal|low|medium|high|xhigh>` or `CROSS_REVIEW_CODEX_EFFORT`
> — an explicit pin always wins over escalation.

Keep iterating until any of:

- No Critical or High findings remain.
- **Iteration cap: 3 passes.** If the reviewers are still finding Critical/High on pass 3, stop and hand to the user — something structural is wrong and more passes won't fix it. **The same cap covers the GitHub Codex loop** (`@codex review` → fix → `@codex review` on the new head): at most 3 Codex reviews per PR. After the third, fix or answer the open findings, reply on and resolve each thread, and merge on green CI pinned to the head — never a fourth request. `hooks/codex_round_cap.sh` enforces it (see "The Codex round cap" below).
- The same finding recurs across passes (reviewer doesn't accept the fix). Stop and ask the user.

Each pass's artifacts go in a new `run-<timestamp>/` so the record is preserved.

### 7. Post the record

Write a PR-level record so future Claude runs (or human reviewers) can see what happened. The record mode is configurable — the cheapest default is `summary`.

```bash
bash ~/.claude/skills/cross-review/scripts/post_comment.sh \
  --pr <pr-number> \
  --mode <summary|file|none> \
  --findings "$run_dir/findings.md" \
  --head-sha "$(jq -r .head_sha "$run_dir/context.json")" \
  --repo "$(jq -r .repo "$run_dir/context.json")" \
  --verdict "<CLEAN|FIXES_APPLIED|NEEDS_DECISION|BLOCKED>"
```

**`--verdict` is optional** and takes the same value step 9 below computes for
`report_block.sh --verdict` and `append_runlog.sh --verdict` — pass whichever
one this pass actually settled on once it is known, rather than tracking a
second copy of it. It is the fix for a real gap (kindred-mama-ai#3736): the
marker used to carry only the reviewed sha, so a record posted with
FIXES_APPLIED — fixes written *in response to* findings, not yet themselves
reviewed — read as an unconditional clearance to any consumer that only
checked "is the sha current". `scripts/cross-review-currency.sh` in
kindred-mama-ai now reads this field and reports a distinct `pending` status
for a matched sha whose verdict is not `CLEAN`, rather than `success`. Omitting
it, or passing an unrecognised value, changes nothing — `post_comment.sh`
drops it from the marker and posts exactly as it always has.

**`--head-sha` is required in `summary` mode, and the script now enforces it.**
It used to be optional with this paragraph asking nicely, which meant the stamp
was optional, which meant it was not a stamp. Omit it and `post_comment.sh`
exits 2 without posting; the findings stay on disk and `posted.json` records
`no-head-sha`, so re-running with the sha is the fix. `file` and `none` modes
are unaffected, because they write nothing to GitHub.

Read it from `context.json` (`jq -r .head_sha "$run_dir/context.json"`) rather
than re-resolving the ref, so the stamp matches what the reviewers actually saw.
Pass the full 40 characters. The script expands an abbreviation via
`git rev-parse` when it can, and warns and falls back to the prose stamp when it
cannot.

#### The marker contract

`post_comment.sh` writes two stamps into every posted comment. They are not
redundant; they have different readers.

```
<!-- cross-review: sha=<40-char-sha> pass=<n> -->     ← the gate reads this
_Automated review by codex + kimi. Reviewed `abc123def`._   ← people read this
```

The HTML comment is the contract. `scripts/cross-review-currency.sh` in
kindred-mama-ai matches it with `CR_MARKER_RE` and prefers it over the prose
whenever both are present, because the marker is machine-written and the prose
is not. Keep its shape byte-stable: single line, invisible in rendered
markdown, full 40-char sha, `pass=` second.

The gate still accepts the prose forms — both `` Reviewed `sha` `` and
`` Reviewed at `sha` `` — as a fallback, so comments posted before the marker
existed keep working. Do not rely on that when composing a comment by hand.
On 2026-08-14 a census of the ten most recent cross-review comments on open PRs
found four (#3376, #3374, #3371, #3362) that had been reviewed at their exact
current head and were rejected by the gate because a model had written
"Reviewed at" where the script writes "Reviewed", and four more (#3369, #3367,
#3363, #3073) carrying no sha at all. That is the whole reason the marker
exists: **post the comment through `post_comment.sh` rather than composing the
body yourself.** A hand-written comment carries no marker and is at the mercy of
one English word.

**Do not skip this step.** `post_comment.sh` writes `$run_dir/posted.json` on
every terminal path — `posted`, `gh-comment-failed`, `gh-unavailable-or-no-pr`,
`file-mode`, `mode-none` — so a drop is detectable afterwards. The absence of
`posted.json` means the run never reached this step at all, which is how six
real reviews went invisible. `scripts/reconcile.sh` reports those:

```bash
bash ~/.claude/skills/cross-review/scripts/reconcile.sh          # report only
bash ~/.claude/skills/cross-review/scripts/reconcile.sh --post   # opt-in, posts
```

It exits 1 when anything is droppable. Runs whose SHA was never recorded are
reported as `unattributable` and are **not** posted — re-posting one would mean
stamping a guessed commit, and the stamp's whole value is that it is not a
guess. Those need a fresh review. `--post` is never the default: posting a
comment is an outward-facing act, and a scan that does it as a side effect is
the wrong shape regardless of how good the classification is.

This exists because a review record is read long after it is posted, and
without the SHA it reads as authoritative about whatever the PR contains
*now*. On kindred-mama-ai#3207 the head moved four times in one session; one
push reverted a P1 that two independent providers had confirmed and deleted
its regression test, while the posted record still looked definitive. The same
PR was merged **19 minutes before its review finished**, so a reviewer opening
that comment had no way to see that every finding in it was already shipped.

**Prefer `summary` whenever you have a PR number.** The stamp can only be read
back off a comment that actually exists on GitHub — a review that lands only in
`$run_dir/findings.md` is invisible to the merge gate below, and to everyone who
was not in the session.

### 7b. The gate that reads the stamp

A stamp nothing reads is a sensor with nothing wired to it. Two readers exist:

```bash
# Is this PR's newest review record bound to the commit about to be merged?
bash ~/.claude/skills/cross-review/scripts/merge_preflight.sh --pr <n> [--json]
#   exit 0  clear · reviewed at head, or no record, or the check couldn't run
#   exit 1  STALE · a record exists and covers a different commit
#           PENDING · the record is at head but its verdict= is not CLEAN
```

The marker's `verdict=` (from `post_comment.sh --verdict`) is read by both
readers (#186): a FIXES_APPLIED, NEEDS_DECISION or BLOCKED record at the head
is `pending`, not a clearance, and the merge hook refuses it. A record with no
verdict predates the field and clears as before. In range coverage a
FIXES_APPLIED record still counts — its fixes land in later commits that later
records must cover — but a BLOCKED or NEEDS_DECISION record covers nothing.

`hooks/merge_gate.sh` makes that binding on the agent. Wire it once in
`~/.claude/settings.json` and `gh pr merge` is refused whenever the newest
record covers a different commit:

```json
{ "hooks": { "PreToolUse": [
    { "matcher": "Bash", "hooks": [
        { "type": "command",
          "command": "/Users/<you>/.claude/skills/cross-review/hooks/merge_gate.sh" } ] } ] } }
```

Two deliberate limits. It is **green when absent** — a PR with no cross-review
comment is not blocked, because this is a safety net over reviews you already
run, not a mandate that every PR be reviewed; making it a mandate is a policy
decision, not a default. And it **fails open** on every ambiguity (no `gh`, no
auth, API error, unparseable record), because a gate that blocks merges whenever
GitHub hiccups gets switched off within a day and then protects nothing.

When a stale merge is genuinely intended — the delta is a rebase, a lockfile, a
typo — prefix the command with `CROSS_REVIEW_MERGE_OVERRIDE=1`. That is an
**auditability** mechanism, not a security boundary: an agent could write it
unprompted, but it puts the bypass in the command the user approves instead of
leaving the agent with an instruction no command could express.

**On a `clear` verdict it still asks for one thing:** that the merge carry
`--match-head-commit <sha>`. A verdict is a statement about the head at read
time, and a push landing before GitHub handles the merge would be merged
unreviewed. Binding the merge makes GitHub itself refuse in that case — the
difference between "was true a moment ago" and a guarantee. It is required only
where there is something to bind to; an unreviewed PR is never forced to, or
green-when-absent would quietly become a review mandate.

`gh api ... repos/O/R/pulls/N/merge` is gated the same way. It merges a PR
without ever saying `gh pr merge`, which makes it the first thing a blocked
agent would reach for rather than an exotic edge case.

### The Codex round cap

`merge_gate.sh` holds a merge until every Codex thread is cleared, so each fix
invites another `@codex review`, and each round finds one narrower real issue.
Uncapped, that never converges: on 2026-10-04 firebird-minecraft #44 ran 19
rounds (24 findings, about 9.5 hours) and #78 ran 10 while the features waited.
The rule is the iteration cap above, **3 Codex reviews per PR**, and
`hooks/codex_round_cap.sh` makes it binding: a command that posts
`@codex review` on a PR (`gh pr comment …`, or `gh api …/issues/N/comments`) is
refused once the PR has 3 reviews by the Codex app. The denial says what to do
instead: clear the open threads and merge on green with `--match-head-commit`.
Wire it next to the merge gate:

```json
{ "matcher": "Bash", "hooks": [
    { "type": "command",
      "command": "/Users/<you>/.claude/skills/cross-review/hooks/codex_round_cap.sh" } ] }
```

`CODEX_ROUND_CAP=N` in the hook's environment changes the cap; there is no
per-command bypass, because a fourth round is the user's call. Like the merge
gate it fails open (no `gh`, API error, unresolvable PR) and reads only the
command text. Tests: `tests/test_codex_round_cap.sh`.

### The hook is only half of it — see `ci/`

Both limits above are consequences of *where* the hook runs. A `PreToolUse`
hook binds the agent that runs it and nothing else: it cannot see a merge
inside a shell script, a GraphQL `mergePullRequest` mutation, the web UI, or
automerge, and it never sees a human at all.

`ci/` ships the other half — a commit status computed from PR state, so it
covers all five. Three files (`cross-review-currency.sh`, its 115-case offline
harness, and a workflow), two env knobs, no hardcoded branch or org names. See
[ci/README.md](ci/README.md) to install it.

The two gates make **opposite** choices about absence, on purpose. The hook is
green when no record exists, because it is a net over reviews you already run.
The CI gate is red, because it is meant to be a required check and a required
check that says success when nothing ran does not report "unknown" — it reports
"fine". In the origin repo, 37 of 40 open PRs rendered at the merge button
exactly like the 2 that had genuinely been reviewed. Making it required is a
policy decision with an escape hatch (`ci/README.md`), and turning it on blocks
every unstamped PR at once.

Both read the same stamp, and `scripts/post_comment.sh` writes it:

```
<!-- cross-review: sha=<40 hex> pass=<n> -->
```

That literal is a contract. `ci/test-cross-review-currency.sh` greps it out of
`post_comment.sh` and renders it against the gate's regex, so the halves cannot
drift apart silently — and `tests/run_tests.sh` invokes that harness, so the
check is not advisory.

**What it still cannot see.** It reads the command text, so a merge inside a
shell script it cannot read, a GraphQL `mergePullRequest` mutation (the PR is a
node ID there, with nothing to resolve), and the GitHub web UI all go around
it — as does automerge, which is not an agent command at all.

The hook never rewrites commands. Another `PreToolUse` hook may return
`updatedInput` and two rewriters would fight — verified live here: rtk rewrites
`gh pr merge` to `rtk gh pr merge` and returns `permissionDecision: "allow"`.
Deny still wins over that allow (verified with an always-stale stub), and the
whitespace leading anchor is what keeps `rtk gh …` matching at all.

Those remaining gaps are why the hook should not be the only reader. A GitHub
status check running the same comparison on `pull_request` + `issue_comment`
covers every one of them, binds humans and automerge too, and — unlike a
review-hold label — keeps no state to leak and self-heals (push a commit → red;
re-review → green).

**Modes:**

- **summary** (default): one consolidated PR comment per pass via `gh pr comment`. Cheap (one API call), easy to scan in the PR timeline, good record for future Claude runs.
- **file**: no PR post; rely on the already-written `$run_dir/findings.md`. Zero GitHub cost, only useful locally.
- **none**: nothing posted, nothing saved beyond the in-memory turn. Don't use unless the user explicitly asks.

Inline-per-finding mode was considered and dropped: 5–10× the API calls, harder to scan at a glance, and the information is already in `summary` with file:line references. If you ever want inline, it's a conversation starter, not a default.

If no PR exists yet, `summary` falls back to `file` automatically — don't fail the run.

### 8. Tear down the worktree

After the record is posted (or the fix loop has exited one way or the other), remove the worktree. Run dirs under `~/.cross-review/runs/` are the permanent record and are **not** touched.

```bash
bash ~/.claude/skills/cross-review/scripts/worktree.sh end --worktree "$worktree"
```

Idempotent — safe to call even if something earlier already removed it. If teardown fails, surface the error but don't treat the run as failed; the user can manually `rm -rf /tmp/cr-*` or run the sweeper.

On any subsequent invocation of this skill (new or same session), start by running a sweep to garbage-collect orphaned worktrees from crashed or interrupted earlier runs:

```bash
bash ~/.claude/skills/cross-review/scripts/worktree.sh sweep
# removes /tmp/cr-*/ older than 24h; safe to run any time
```

This keeps `git worktree list` and `/tmp` clean without the user needing to remember cleanup.

### 9. Report back to the caller

Whoever invoked this skill — the user directly, or a parent agent (e.g., a `/pr` wrapper) — needs a decision-ready summary without reading the full `findings.md`. Generate the block deterministically rather than hand-formatting it:

```bash
bash ~/.claude/skills/cross-review/scripts/report_block.sh \
  --findings "$run_dir/findings.verified.json" --pass <N> \
  --verdict <CLEAN|FIXES_APPLIED|NEEDS_DECISION|BLOCKED> \
  --record "$run_dir/findings.md" --next <stop|re-review|ask-user|apply-fixes> \
  [--pr-url <url>] [--notes "<≤1 sentence>"] [--roster-decision "$run_dir/roster_decision.json"]
```

It excludes factcheck-dropped findings from counts, computes `convergent` by distinct provider, and picks `Top` per the selection rule below. At the end of **every pass**, emit its output verbatim as the last thing you say before yielding control:

```
── cross-review pass <N>/3 ──
Verdict: CLEAN | FIXES_APPLIED | NEEDS_DECISION | BLOCKED
Counts:  C:<n> H:<n> M:<n> L:<n>  (convergent: <n>)
Top:     <file:line> — <one-line title> [<severity>][sources, e.g. codex+gemini-pro+kimi | codex+glm | gemini-pro | kimi]
Record:  ~/.cross-review/runs/<repo>-<id>-<ts>/findings.md  (posted to PR: <url|—>)
Next:    stop | re-review | ask-user | apply-fixes
Notes:   <≤1 sentence if something non-obvious happened — reviewer disagreement, rate-limit retries, partial failure>
──────────────────────────────
```

**Verdict semantics:**

- **CLEAN** — No Critical/High after this pass. The skill is done; caller can merge.
- **FIXES_APPLIED** — Critical/High found *and auto-fixed* in this pass. Another pass will run to verify; caller should not intervene yet.
- **NEEDS_DECISION** — Critical/High found but requires human judgment (design decision, scope question, semantic ambiguity). Caller must respond before the skill can continue. Before yielding, emit `deferred` for every finding still open at this verdict (unfixed, un-dropped, waiting on the human) so the ledger shows it was surfaced, not silently forgotten:
  ```bash
  bash ~/.claude/skills/cross-review/scripts/append_finding_event.sh \
    --event deferred --finding-id "$finding_id" --run-id "$run_id" \
    --fields '{"reason": "awaiting human decision"}'
  ```
  If the user then declines a proposed fix outright (rather than just deferring), emit `human_rejected` instead, with the reason they gave:
  ```bash
  bash ~/.claude/skills/cross-review/scripts/append_finding_event.sh \
    --event human_rejected --finding-id "$finding_id" --run-id "$run_id" \
    --fields '{"reason": "<why the user declined>"}'
  ```
- **BLOCKED** — Cannot proceed: all reviewers failed, auth missing, iteration cap hit with findings still outstanding, same finding recurs across passes. Caller needs to investigate.

**Convergent** counts findings that two or more reviewers independently flagged on the same file/area — but weight by *provider*, not raw reviewer count (each profile's `provider` field is the truth). Agreement between `antigravity` and `gemini-pro` alone is one provider agreeing with itself, so discount it toward single-reviewer skepticism. Three-plus distinct-provider convergence (e.g. codex + a Gemini lap + kimi, or codex + kimi + a rotation pick) is the strongest signal of all — treat those findings as near-certain to be real.

**Top** is the single most important finding — Critical > all-provider-convergent High > two-provider convergent High > single-reviewer High. Pick one; surface the rest via the Record link.

**Next** is what the skill intends to do (or wants the caller to do):

- `stop` — clean, done.
- `re-review` — fixes committed, skill will run another pass automatically.
- `ask-user` — NEEDS_DECISION pending; skill yields until the caller responds.
- `apply-fixes` — skill is about to fix; report is mid-pass, not final. (Use only if your flow splits fix & report into separate turns.)

Keep the block exactly this shape — parent agents key off the field names. Anything else (longer analysis, reviewer prose) goes in `findings.md`, not in the report block.

### 9.5 Append runlog entry

**Phase timing (#119).** Since the runlog entry below accepts `--phases`, record where this pass's wall-clock actually went: `phase_start=$(date +%s)` right before starting step 2 (worktree setup), step 3 (reviewer dispatch), step 4.5a (anchor), step 4.5b (factcheck), step 4 (synthesis), step 5 (fix triage/apply, only if opted in), and step 7 (posting the record); at the end of each, fold that phase's elapsed seconds into `$run_dir/phases.json` under its key (`worktree_s`, `dispatch_s`, `anchor_s`, `factcheck_s`, `synthesis_s`, `fix_s`, `post_s`). A phase this pass skipped (no auto-fix opted in, so no `fix_s`) is simply absent — `append_runlog.sh` treats a missing key as "not measured," not zero. Example for one phase (repeat the pattern at each step boundary above):

```bash
dispatch_start=$(date +%s)
# ... step 3 work ...
dispatch_s=$(( $(date +%s) - dispatch_start ))
jq -n --slurpfile prev <(cat "$run_dir/phases.json" 2>/dev/null || echo '{}') \
  --argjson dispatch_s "$dispatch_s" '$prev[0] + {dispatch_s: $dispatch_s}' \
  > "$run_dir/phases.json.tmp" && mv "$run_dir/phases.json.tmp" "$run_dir/phases.json"
```

After the report block — and before worktree teardown — append a structured JSONL entry to `~/.claude/skills/cross-review/runlog.jsonl`. This is what the Phase 1.5 pre-run check and `/cross-review --self-check` read; without it, the self-improvement loop has no data.

```bash
bash ~/.claude/skills/cross-review/scripts/append_runlog.sh \
  --run-dir "$run_dir" \
  # ↑ The script auto-resolves $run_dir/raw/<reviewer>.meta.json (canonical
  # location, written by run_reviewers.sh step 3) and falls back to
  # $run_dir/<reviewer>.meta.json. Either path works.
  --project "$(basename "$(git -C "$worktree" rev-parse --show-toplevel)")" \
  --base "$base" \
  --pr "${pr:-"-"}" \
  --pass "$N" \
  --verdict "<CLEAN|FIXES_APPLIED|NEEDS_DECISION|BLOCKED>" \
  --convergent "<n>" \
  --top "<file:line — title [severity][sources]>" \
  --diff-files "<n>" --diff-lines "<n>" \
  --notes "<≤1 sentence on anything non-obvious>" \
  --findings "$run_dir/findings.verified.json" \
  --run-id "$run_id" \
  --roster-decision "$run_dir/roster_decision.json" \
  --phases "$run_dir/phases.json"
```

The script reads each `$run_dir/<reviewer>.meta.json` to fill in per-reviewer telemetry — duration, exit code, timed_out, output_bytes, attempt — so you only pass the high-level verdict and one-line summary. Pass `-` for `--pr` on branch-only runs (no GitHub PR).

`--run-id` and `--roster-decision` are both optional and purely additive — pass `--run-id "$run_id"` (minted in step 2) always, and `--roster-decision "$run_dir/roster_decision.json"` whenever that file exists (it will, if step 3 used the `select_roster.sh --json` invocation above). `--run-id` is load-bearing for scoring: `leaderboard.sh` joins the runlog entry to `finding_events.jsonl` by `run_id` and scores that round per-finding (severity-weighted, with unique-discovery credit — solo 1.0 / no-baseline corroboration 0.85 / baseline-corroborated 0.7, unanchored ×0.5, disproven 0). Entries without a `run_id` — or rounds run without `--emit-events` — fall back to the aggregate-count formula. `--roster-decision` isn't read by `leaderboard.sh` yet; it exists so a future pass can see exactly what each round's draw considered.

**Always pass `--findings` with the most-verified findings JSON you have** (note: it hard-rejects any `verdict:"drop"` finding whose `factcheck.reason` is empty — falsification evidence is mandatory, not advisory) (post-anchor, post-factcheck). It enriches each reviewer's entry with `findings_total` / `findings_convergent` / `findings_dropped` — the quality signals `leaderboard.sh` scores on. Skipping it starves the leaderboard: that reviewer's run scores on reliability alone.

Append once per pass (not once per multi-pass run). The runlog is JSONL: one line per pass, append-only, safe under concurrent splitstream rounds.

Every appended entry carries a `schema_version`; see `docs/decisions/2026-08-27-cross-review-ledger-schema-version-policy.md` for when that number is allowed to bump and what a reader must do about it.

`wrapper_sha`/`wrapper_dirty`/`wrapper_branch` need no flag either — the script copies them straight off `$run_dir/context.json` when `worktree.sh start` recorded them, so `analyze_runlog.sh --mode warn` can flag a round reviewed by a wrapper that is not on `origin/master` or was dirty at start time (#144).

## Reviewer-specific notes

- **codex**: Uses `codex exec review --base <branch> --full-auto`. Writes review output to stderr (we merge streams with `2>&1`). `--json` mode emits reasoning/command events but does **not** flush the final review summary — use plain-text mode. `--base` and a positional `[PROMPT]` are mutually exclusive; with `--base`, codex uses its own built-in review instructions.
- **antigravity** — RETIRED 2026-11-14 (owner: one Gemini seat is enough; the Hydrogen router on gemini-pro replaces both laps). Not drawn, not detected; `--reviewers antigravity` errors. Its auth/quota notes live on gemini-pro below.
- **gemini-pro** (the one Gemini seat; Gemini 4 Hydrogen via a router, see "On the Gemini seat"): `agy --model "<route display name>" --sandbox -p '<prompt>'` with a 900s default timeout (a one-word probe says nothing about review-sized latency on XHigh/Argon High — revisit from the measurement script; the profile supports a per-route `route_timeout_s`). `agy --model` accepts only the exact `agy models` display string and **silently falls back** on a typo — never errors; auth is `agy login` once. **Empty output has two causes:** `failure_kind` `quota_exhausted` (shared Google quota, ~2-day reset) vs `empty_output` (usually expired auth) — don't re-auth for a quota problem. Since 2026-08-22 a quota/auth wall re-runs the lap over OpenRouter against the same model family the router picked (`or_fallback.route_models`), recorded as `fallback`, never `ok`. Migrated off the standalone `gemini` CLI in the 2026-06-18 sunset. **Known upstream bug (agy ≤1.0.15):** a SIGSEGV panic in agy's `RunCommandHandler` — exit 2, ~20–45s, empty output, `panic: runtime error` in the `.agy.log`. Hits the Pro lap far more than Flash (Pro roams files/commands harder). Flaky, not deterministic: the wrapper retries agy once; since 2026-08-22 an `agy_panic` (like a quota/auth wall) then re-runs this lap over OpenRouter against the same model, recorded as status `fallback`, never `ok`. Without `or_fallback` configured it drops out of the round.
- **OpenRouter pool** (glm / deepseek / mimo / minimax / qwen / devstral / laguna / kat / north / nemotron / spark / seed / grok / longcat / inkling): No CLI — the wrapper `curl`s the OpenRouter chat-completions API with the diff inlined (8000-line budget, `<diff>` fencing and injection defusal identical to kimi) followed by the whole changed files in a `<files>` block (`--context-mode files`, the default since 2026-08-26 — see step 2.5). Since 2026-08-27 these seats also get the wrapper-owned tool loop (step 2.5b): `read_file`/`search`/`list_files`, and `run_check` where the repo declares a verify entrypoint, executed by the wrapper; the arm is learned per seat by `tool_policy.sh` and stamped into `meta.json` as `tool_policy`/`tool_stats`. A seat whose tool turns misbehave (malformed calls, loops) demotes itself back to single-shot after `min_samples` failed runs — check `tool_policy.sh --reviewer <seat> --explain` before blaming the provider. **Prompt caching** (2026-08-28): every host that caches does so on the exact request prefix, so the prompt is ordered stable-first — instructions, then the diff and whole files, then the per-round `diff --stat` summary and notes, then the JSON contract last — and the tool loop pins turns 2+ to the upstream host that answered turn 1 (`provider.order`, fallbacks allowed; `CROSS_REVIEW_TL_PIN_PROVIDER=0` disables) because a mid-loop re-route throws the cached prefix away (kimi k2.7 lost a 52k-token cache on turn 4 when OpenRouter moved it Ambient → Inceptron, PR #117). Measured before the change: turns ≥2 hit 93% on GPT-5.6 / 67% Grok / 53% Kimi; first turns ≈0% on every model because only the ~700-token header preceded the summary. `analyze_runlog.sh --mode report` now prints `cache_hit=<pct> (<n> runs)` per seat from `tokens_cached / tokens_prompt` — that column, not a hunch, is how to tell whether caching is working. Hosts that never cache (kat on StreamLake, minimax on Parasail, kimi-k3 on DigitalOcean at time of writing) will sit at 0% regardless; the Moonshot-direct lane reports no cache fields at all. All fifteen require `$OPENROUTER_API_KEY` or `~/.config/openrouter/key`. Each is its own provider vote: Zhipu, DeepSeek, Xiaomi, MiniMax, Alibaba, Mistral, Poolside, Kuaishou, Cohere, NVIDIA, Meta, ByteDance, xAI, Meituan, Thinking Machines Lab. Provenance caveats: glm/deepseek/mimo/minimax/qwen/kat are China-origin providers, devstral is France (Mistral), laguna is US (Poolside), north is Canada (Cohere), nemotron is US (NVIDIA), spark is US (Meta), seed is China (ByteDance), grok is US (xAI), longcat is China (Meituan), inkling is US (Thinking Machines Lab) — all routed through OpenRouter (US); surface for security-sensitive repos, same as the kimi caveat. `north` and `nemotron` are `:free` OpenRouter routes — zero marginal cost, but free routes can be rate-limited and may have different data-retention terms than paid. (`fugu` / Sakana Fugu Ultra held a trial seat here 2026-07-01→02; cut after 2 samples on cost: $5/M in, $30/M out — ~100× the pool — with hidden orchestration tokens billed as output. See PR notes. `qwen`/`devstral`/`laguna`/`kat` joined 2026-07-02 as rookies to restore lab diversity. `spark` — Meta Muse Spark 1.1 — joined 2026-07-19, per Gabriel. 2026-08-14 refresh: `seed` (ByteDance Seed 2.0 Code) and `grok` (xAI Grok 4.6) joined as `draw_boost` 2.5 rookies — both labs were unrepresented; `deepseek` moved V4 Flash → V4 Pro after the Flash seat scored 52 with 2 disproven findings, `kat` V2 → V2.5, `nemotron` Ultra 550B → 3.5 Lightning. Pre-2026-08-14 leaderboard rows for deepseek and nemotron describe different models. 2026-08-22 refresh: `longcat` (Meituan LongCat 2.0) and `inkling` (Thinking Machines Inkling) joined as `draw_boost` 2.5 rookies — both labs were unrepresented; `glm` moved 5.2 → 5.3, `spark` 1.1 → 1.2, and the `antigravity` lap Gemini 3.5 Flash → 3.7 Flash. Those three are point releases within the same model family, so they did NOT get a rookie `draw_boost` — unlike the 2026-08-14 deepseek/nemotron swaps, which changed tier and model outright. Rejected in the same sweep and worth not re-litigating: `stealth/ox-alpha` (free, coding-pitched, but a cloaked model cannot be certified independent — if it is a model already seated, two seats share one brain and their agreement reads as convergence) and `sakana/sakana-namazu` (built on Kimi K2.6, so it collides with the three Moonshot seats).)
- **kimi27** (Kimi k2.7-code, direct Moonshot): No CLI — same curl chat-completions body as the OpenRouter pool, but against `api.moonshot.ai/v1` with the Moonshot platform key (`MOONSHOT_API_KEY` or `~/.config/moonshot/key`; the same account the kimi baseline bills against — watch the shared balance). A deliberate rotation seat (2026-07-03, per Gabriel), NOT an OpenRouter fallback for the kimi baseline; carries `draw_boost: 1.0` in its profile (retired from 2.5 on 2026-07-12 after 10 sampled runs). **Same provider as kimi**: kimi+kimi27 agreement counts as one provider vote at synthesis. China-origin provider (Moonshot) — same caveat as kimi.
- **kimi3** (Kimi K3, direct Moonshot): Same lane as kimi27 — `api.moonshot.ai/v1`, model id `kimi-k3`, same Moonshot platform key and shared balance. Moonshot's flagship (2.8T MoE, 16/896 experts active, 1M context), released 2026-07-16; added as a rotation seat 2026-07-18 per Gabriel, two days later. Full open weights weren't out yet at add-time (expected 2026-07-27) — this seat hits the hosted API, not local weights. Carried `draw_boost: 2.5` while earning leaderboard data; **retired to 1.0 on 2026-08-22 per Gabriel** — enough samples gathered, same precedent as kimi27's retirement on 2026-07-12. **Same provider as kimi/kimi27**: kimi+kimi27+kimi3 agreement counts as one provider vote at synthesis. China-origin provider (Moonshot) — same caveat as kimi.
- **kimi** (Moonshot's Kimi Code CLI): Uses `kimi --plan --print --quiet` with the review prompt piped via stdin (NOT `-p`) — the same diff + whole-changed-files prompt as the OpenRouter pool (step 2.5). `--plan` is read-only; `--print` is non-interactive; `--quiet` trims to just the final assistant message. Prompt goes on stdin because argv has a 128KB-per-argument limit on Linux (`MAX_ARG_STRLEN`) and argv-based prompts also leak the diff via `ps` to other local users. The model is pinned by `kimi.cli_model_alias` in `reviewer_profiles.json` — `kimi-code/k3.1-pro` since 2026-11-18, an alias `kimi login` writes into `~/.kimi/config.toml` for the Kimi Code subscription (`managed:kimi-code` provider, OAuth, flat-rate). The metered Moonshot platform key (`openai_legacy` provider against `api.moonshot.ai/v1`) is no longer this seat's lane. Note: kimi sends code to a China-origin provider — surface that to the user for security-sensitive repos.

More detail on flags and gotchas lives in [references/cli_flags.md](references/cli_flags.md). Read it if a reviewer is behaving unexpectedly.

## Integration with /pr

If the user's PR workflow invokes a `/pr` skill, this skill should run as a late step in that flow — after the PR is opened, before merge. The `/pr` skill can call cross-review and wait for it to return clean before proceeding to squash merge.

This is not auto-invoked by the harness. To make it fire automatically after every `gh pr create`, a settings.json hook would need to be added via the `update-config` skill.

## Common failure modes

- **"No diff to review"**: branch has no commits past the base. Check `git log base..HEAD` — likely on the wrong branch.
- **Gemini laps both empty in ~5s**: the shared Google "Individual quota" is exhausted (429). The wrapper stamps `failure_kind: "quota_exhausted"` + the reset ETA in meta.json and writes an `agy.quota_exhausted` sentinel that spares retries and the factcheck pass (the concurrent sibling lap usually burns its own ~5s call first — 2s stagger vs ~5s detection). Both laps re-run over OpenRouter against the same Gemini models when `or_fallback` is enabled (status `fallback`, never `ok`), and otherwise drop out until the quota resets (~2-day cadence); report that honestly rather than re-running, and let rotation fill the roster. Do NOT `agy login` for this — it's not an auth problem. (The selector also down-weights a lap whose latest run was a quota failure.)
- **gemini-pro exits 2 in ~30s with empty output**: agy's SIGSEGV panic (upstream bug, `panic: runtime error` in the `.agy.log`). The wrapper retries agy once, then re-runs the lap over OpenRouter against the same Gemini model when the seat has `or_fallback` enabled (status `fallback`, never `ok`, with the primary-needs-attention warning); without it the lap drops out. The panic is matched structurally, not by text -- a client-side crash is one of the few failures a different rail genuinely fixes. If it recurs across runs, check for a newer agy release.
- **`agy models` hangs for minutes**: agy ignores SIGTERM while stuck in its quota-retry network loop. `select_roster.sh` guards this with a 6h-TTL cache + `timeout -k 5 15` hard-kill; if you probe agy manually, use the same.
- **Reviewer hangs**: any CLI can hang on auth or on first-run config prompts. The wrapper has a per-reviewer timeout (kimi/OpenRouter-pool 600s, codex/gemini-pro 900s by default — see `references/reviewer_profiles.json`; codex ran on 300s until 2026-08-14, when an 18-file diff consumed the whole budget in repo exploration and returned no review); if it fires, surface stderr so the user can re-auth. For the two `agy` reviewers, a hang is most often the shared `agy` auth — `agy login` once fixes both. Timeouts are not retried (a reviewer that used its budget will use it again on retry — that's a tuning signal, not a transient failure). If the same reviewer keeps timing out, the analyzer's `--mode warn` will surface a suggested bump on the next run.
- **Durations far past the budget with `status: ok` (or a whole round of timeouts at once)**: the machine slept mid-round. gtimeout/curl timers freeze during system sleep while wall-clock `date +%s` keeps counting — enforcement is intact (verify with `pmset -g log | grep -E "Sleep|Wake"`); observed 2026-07-03 when codex logged 1024s against a 300s budget with rc=0 during Dark Wake thermal churn. meta.json stamps `wall_over_budget: true` on such samples; `analyze_runlog.sh` reports them as `sleep_suspect` and keeps them out of tuning suggestions, and `leaderboard.sh` drops sleep-killed timeouts from reliability. Do NOT bump timeouts, cut reviewers, or trust a same-day degradation cluster on such rounds — re-evaluate on clean data.
- **kimi exits 127 in 0s ("timeout: failed to run command 'kimi': No such file or directory") while `command -v kimi` finds it**: the kimi-cli uv-tool venv's python interpreter is dead — a Homebrew python upgrade emptied the keg its symlink chain points at (`~/.local/bin/kimi` → uv venv shebang → `/opt/homebrew/opt/python@3.13/bin/python3.13`). PATH lookup succeeds (the symlink exists); exec fails with ENOENT (the interpreter doesn't). Repair: `uv tool install --reinstall --python <current> kimi-cli`. Caught 2026-07-03 after kimi logged failed=6 of 10 runs; diagnose with `head -1 $(command -v kimi)` and follow the chain before blaming PATH or the provider.
- **A diff-only reviewer reports a bug that turns out to be a pre-fix bug DESCRIBED in an in-diff investigation/postmortem doc, not a live defect**: devstral replayed 9 of 12 findings, and deepseek 4 of 5, straight from an investigation doc's prose on PR #350 (2026-07-05) — codex and kimi (file-reading tools) weren't fooled since they could check whether the described bug was actually still present. The wrapper now auto-injects a caution into the prompt for every text-only reviewer (kimi + the OpenRouter pool, incl. kimi27 and kimi3) whenever the diff touches a `.md`/`.mdx`/`.rst`/`.adoc` file (`doc_narrative_risk`/`doc_narrative_note` in `run_reviewers.sh`) — but a determined reviewer can still ignore it. Verify any finding sourced from a doc-heavy diff against the actual code hunks before trusting it.
- **Reviewer flags a tokens-vs-hardcoded issue that's actually fine**: Vibrant Punk / NativeWind contexts use tokens that look like hex to the reviewer. Check `constants/theme.ts` before "fixing" a perceived hardcoded color.
- **Same finding keeps coming back**: either the fix is wrong, or the reviewer has a stale mental model (e.g., you moved logic to another file and it still complains about the old location). Don't loop — stop and investigate.
- **Iteration 3 still dirty**: structural issue. Don't push through — ask the user whether to merge with known findings or take a different approach.

## Leaderboard & rotation

Two scripts turn the runlog into a self-tuning roster:

**`leaderboard.sh`** scores every reviewer from the last 40 structured runlog entries:

```bash
bash ~/.claude/skills/cross-review/scripts/leaderboard.sh              # human table
bash ~/.claude/skills/cross-review/scripts/leaderboard.sh --mode json  # for the selector
```

`score = 45% reliability + 35% finding value + 20% fact-check survival`. The finding-value and survival axes have two bases: for runlog entries that carry a `run_id` joinable to `finding_events.jsonl`, the score is computed **per-finding** — severity-weighted (Critical 5 / High 3 / Medium 2 / Low 1) with unique-discovery credit (provider-solo 1.0 > multi-provider-without-a-baseline 0.85 > baseline-corroborated 0.7; anchored `resolved=false` halves credit; `factcheck_dropped` zeroes it and drives survival). This is the fix for the old convergence-popularity loop: a solo-but-real Critical now outscores a pile of corroborated Lows. Reviewers with no window events fall back to the aggregate-count formula (`35% convergent/findings + 20% (1-dropped/findings)`), where the old caveat still applies: convergence rewards agreeing with the crowd, so read a low-signal reviewer's actual findings before cutting it. Each JSON row carries `score_basis` (`events`/`counts`/`telemetry`/`rookie`) so you can see which formula produced it. One events-path trade-off to watch: solo findings fact-check can't actively disprove keep full solo credit — eyeball `ev_solo` vs `ev_dropped` before trusting a solo-heavy score. Reviewers with telemetry but no findings data score `reliability × 0.75` (decaying — see the kat pin in `leaderboard.sh`); never-run reviewers get a rookie prior of 50 (optimistic initialization, so new models get drawn and earn real data). The count/event signals come from `append_runlog.sh --findings` + `--run-id` and the `--emit-events` flags in steps 6.5–7 — which is why step 9.5 says to always pass them.

**`select_roster.sh`** draws each round's roster:

```bash
bash ~/.claude/skills/cross-review/scripts/select_roster.sh            # → "codex,kimi,<pick>,<pick>"
bash ~/.claude/skills/cross-review/scripts/select_roster.sh --extras 3 --json  # more picks + decision record
```

codex + kimi are fixed baselines; `--extras` (default 2) rotation picks are drawn without replacement, weighted by `max(score, 15) × (1 + 0.5/√(attempts+1)) / (1 + p50/240) / (1 + avg_cost/$0.50) × draw_boost` (per-reviewer `draw_boost` from `reviewer_profiles.json`, default 1 — a manual seat-priority knob that shapes the DRAW only, never synthesis weighting; kimi27 rides 2.5 while it earns leaderboard data) — exploit the leaderboard, explore the under-sampled, prefer the fast and the cheap, never starve anyone. The cost divisor is the fugu lesson made structural: OR calls carry `usage: {include: true}`, per-call `cost_usd` lands in meta → runlog → leaderboard (`avg_cost_usd`), and a $0.50-per-run reviewer draws at half weight while first-party/free lanes divide by 1. A future 100×-priced model gets sampled occasionally but can never dominate the roster or the bill. **Latency, cost, and draw_boost only shape the draw** — at synthesis time a slow reviewer's findings weigh exactly the same. A reviewer whose latest run was a quota failure gets its weight ×0.1 (benched but occasionally probed so recovery is noticed). `--fast` drops candidates with recent p50 > 180s entirely (rookies pass) — use it for re-passes and quick loops. The roster is always ≥3; a missing baseline raises the draw count. `run_reviewers.sh` calls this automatically when `--reviewers` is omitted.

**Reading the leaderboard over time:** rookies enter at 50 and converge to their real score within ~10 sampled runs. Promote a consistently top-scoring rotation member to more frequent duty by raising its `synthesis_weight`/priors in `reviewer_profiles.json`; cut a consistent bottom-dweller by removing it from the pool in `select_roster.sh` and `run_reviewers.sh`.

**Mutation-recall ground truth (#116):** a planted (synthetic) defect is a known-answer drill — `plant_mutation.sh` mutates one added line of a real diff via a deterministic operator table (`references/mutation_operators.json`), and `grade_planted.sh --emit-events` scores which roster seats caught it by location, appending `planted`/`caught`/`missed` events to `finding_events.jsonl`. These rounds must never leak into production scoring: `append_runlog.sh --synthetic` stamps the runlog row `synthetic: true`, and — independently, so a forgotten flag can't slip through — both `append_runlog.sh` and `leaderboard.sh` auto-detect a `planted` event on the run_id and treat the row as synthetic either way (WARNing on stderr). `leaderboard.sh --mode report` prints a **mutation recall** section computed only from these rounds — per seat, `caught / (caught + missed)`, broken down by the planted operator's `class` plus an `all` bucket, with mean `severity_accuracy` over caught entries; `--include-recall <weight>` (0 < weight ≤ 1) optionally folds a seat's overall recall into its score everywhere, including the draw. A weekly CI job (`.github/workflows/cross-review-planted-weekly.yml`, `cross-review/ci/planted_round.sh`) runs one drill against the OpenRouter-only roster and uploads the ledger deltas as a build artifact — it does not commit them back; fold a drill's results into the live ledgers by hand if you want them counted.

## Self-check mode

When invoked as `/cross-review --self-check`, skip the review pipeline and emit a health snapshot of the reviewer fleet, plus the current leaderboard:

```bash
bash ~/.claude/skills/cross-review/scripts/analyze_runlog.sh --recent 20 --mode report
bash ~/.claude/skills/cross-review/scripts/leaderboard.sh
bash ~/.claude/skills/cross-review/scripts/validate_ledgers.sh
bash ~/.claude/skills/cross-review/scripts/audit_roster.sh --recent 40
```

The report shows per-reviewer reliability %, ok/timeout/empty/failed counts, p50/p95 duration, current timeout budget, and a list of suggested edits to `references/reviewer_profiles.json` (e.g. "bump gemini-pro.timeout_s from 900 → 1100 because timeout rate 25% over window"). Suggestions never apply themselves — the user (or Claude) edits the profile file with eyes on, the same way splitstream's pre-flight table needs explicit approval.

`validate_ledgers.sh` exits 1 when it finds ERROR-level problems (malformed lines, runlog entries missing `ts`) — a WARN-only run (unknown event names, orphan `run_id`s) still exits 0, so fix the ERRORs first and only then look at the WARNs; four legacy entries with no `ts` are expected today and tracked in #111, so don't chase those. `audit_roster.sh --recent 40` WARNs on over-drawn, under-drawn, or starved seats — treat a WARN as a prompt to check `reviewer_profiles.json`'s `draw_boost`/weights for that seat, not as a failure to fix immediately.

Use it: weekly, after a noticeably degraded round, before changing reviewer profiles, or when investigating "why did cross-review miss X?"

## Importing / consolidating runlogs

The runlog lives at `$skill_dir/runlog.jsonl` — a path relative to wherever the skill is installed. So the repo copy, the `~/.claude/skills` install, and the plugin cache each keep their **own** history, and a reinstall or sync starts from an empty log. To fold an old or sibling runlog into the current one without losing telemetry:

```bash
bash ~/.claude/skills/cross-review/scripts/import_runlog.sh \
  --from <old-runlog.jsonl | dir-containing-one> \
  [--from <another> ...] \
  [--into <dest runlog.jsonl>]   # defaults to this skill's runlog
  [--dry-run]
```

The merge is **idempotent** (exact-object dedup — re-importing the same source adds nothing), JSON-validated (non-JSON lines are counted and skipped, not written), chronologically sorted by `ts` (legacy entries without `ts` sort to the front), and written atomically under `flock`. Always safe to run before `--self-check` after a reinstall: `import_runlog.sh --from ~/.claude/skills/cross-review/runlog.jsonl --dry-run` shows what would be pulled in. This is the supported way to preserve history when syncing the skill between the repo and an install.

## Per-reviewer behavioral profiles

`references/reviewer_profiles.json` is the canonical source for per-reviewer config: timeout, retry policy, severity priors, synthesis weight, specialization. Three places read it:

- The wrapper (`run_reviewers.sh`) sources `timeout_s` and `retry_policy` from it. CLI flags override.
- The synthesis step (4) consults `severity_priors` and `synthesis_weight` when ranking findings. See "Apply per-reviewer priors..." in step 4.
- The analyzer (`analyze_runlog.sh`) reads the current `timeout_s` to suggest tuning bumps.

When tuning a reviewer's behavior — e.g. "kimi nits are wasting time, downweight them" — edit `reviewer_profiles.json`, not the wrapper or SKILL.md prose. Centralizing the config keeps the self-improvement loop honest: the analyzer's suggestions land in the same file humans edit by hand.

## Tests

`tests/run_tests.sh` is an offline fixture suite — no network, no reviewer CLIs (PATH shims), no tokens. It pins every behavior a real review round flagged on PR #18: leaderboard scoring branches, runlog status classification (`skipped`/`quota`) and findings enrichment, seeded selector determinism + the `--fast` floor fallback, kimi budget scaling + explicit-cap precedence, rc-137 timeout semantics, anchor resolution, and import idempotency. **Run it before editing any script**; in the skills repo, CI runs it on every PR plus a dual-copy identity check (root `cross-review/` must stay byte-identical to `plugins/cross-review/skills/cross-review/`).

## What this skill does not do

- It does not run lint/type/test suites as the reviewer. Those are Claude's own pre-PR checks — this skill layers on top.
- It does not replace human review. The goal is to raise the floor, not to auto-merge.
- It does not invent findings. If reviewers have nothing to say, report that honestly and stop.
