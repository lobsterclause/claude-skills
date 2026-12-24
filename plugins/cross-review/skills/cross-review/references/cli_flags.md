# Reviewer CLI flag reference

Consult this file when a reviewer is misbehaving or when deciding whether a new flag should be added to `scripts/run_reviewers.sh`.

## codex

Binary: `codex` (codex-cli, Homebrew). Verify with `codex --version`.

Invocation used by this skill:

```bash
codex exec review \
  --base <branch> \
  --full-auto 2>&1
```

Why these flags:

- `exec review` — dedicated non-interactive review subcommand. No TUI, no approvals.
- `--base <branch>` — tells codex which base to diff against. Without it, codex picks up whatever its own heuristic decides, which can be wrong in monorepos. When `--base` is set, codex uses its own built-in review instructions; a positional `[PROMPT]` is mutually exclusive with `--base` and is not passed.
- `--full-auto` — equivalent to `-a on-request --sandbox workspace-write`. Required for headless runs: no approval prompts, writes confined to the workspace. We don't want codex editing files during review — its sandbox is a safety net, not a feature we use.
- `2>&1` — codex writes both its progress trace and the final review summary to stderr in plain-text mode; we merge streams so everything lands in `codex.stdout`.

Flags we deliberately do not use:

- `--dangerously-bypass-approvals-and-sandbox` — skips all safety. Only for externally-sandboxed CI, which isn't our case.
- `-m/--model` — we let codex pick its default. Pin a model only if results become inconsistent across runs.
- `--commit <sha>` / `--uncommitted` — we always want branch-vs-base for cross-review, not commit-scoped.
- `--json` — JSONL event stream; omits the final review summary in `exec review` mode (only emits reasoning/command events). Plain-text + stream-merge is the only reliable way to capture the review.

**Important gotcha**: `codex exec review --base <branch>` and a positional `[PROMPT]` are **mutually exclusive** — passing both fails with `the argument '--base <BRANCH>' cannot be used with '[PROMPT]'`. If you need custom review instructions for codex, you have to omit `--base` and describe the branch-vs-base setup inside the prompt itself.

Auth: codex uses its own login (`codex login`). If the first run hangs on auth, that's almost always it. Re-run `codex login` interactively once, then headless runs work.

## gemini-pro (via `agy`; antigravity retired 2026-11-14)

Binary: `agy` (Google Antigravity CLI). Verify with `agy --version`. Install: `curl -fsSL https://antigravity.google/cli/install.sh | bash` (lands at `~/.local/bin/agy`). Auth: `agy login` once interactively (Google OAuth); state persists for headless runs.

> **One Gemini seat on `agy`.** As of the **2026-06-18 Gemini-CLI consumer sunset**, the standalone `gemini` CLI no longer serves free/Pro/Ultra requests. Google's replacement is Antigravity (`agy`), which hosts the Gemini lineup *and* exposes `--model`. The one Gemini reviewer, `gemini-pro`, rides `agy`; a router picks the `--model` per round:
>
> | Route | `--model` display name |
> |---|---|
> | `neon:xhigh` (pass 1, diff of 80+ lines; trial to 2027-01-07) | `Gemini Neon (XHigh)` |
> | `hydrogen:xhigh` (pass 1, smaller diff) | `Gemini Hydrogen (XHigh)` |
> | `hydrogen:high` (pass 2) | `Gemini Hydrogen (High)` |
> | `skip` (pass 3+) | none: the seat sits out unless fewer than two other reviewers are in the round, which keeps it on the pass 2 route |
>
> The table lives in `reviewer_profiles.json` (`gemini-pro.routes` / `.router`); default timeout 900s. `antigravity` (Gemini 3.8 Flash) was retired 2026-11-14. **Do not add agy's `--effort`:** probed 2026-11-14 on agy 1.5.9, `--model "Gemini 4 Hydrogen (Low)" --effort high` is rejected (`--effort is not supported for model`); the level is part of the display name.

Invocation used by this skill (see `run_agy_reviewer()`):

```bash
agy \
  --model "Gemini Hydrogen (XHigh)" \
  --sandbox \
  --print-timeout <budget>s \
  --log-file <out>/<slug>.agy.log \
  -p "<prompt>" </dev/null
```

Why these flags:

- `--model "<exact display name>"` — pins the model. **The value MUST match an `agy models` display name string exactly** (e.g. `Gemini Hydrogen (XHigh)`, *with* the parenthesized reasoning tier). On an unrecognized string, `agy` 1.6.1 exits 1 with `invalid model selection`, and the wrapper records `failure_kind: "model_unrecognized"` and does not retry. Older versions (verified on 1.0.9, 2026-06-18) silently served their default (`Gemini 3.5 Flash`) instead, which is why the wrapper still reads the resolved model back from the log. Google renames these: on 2026-12-19 "Gemini 4 Neon (XHigh)" became "Gemini Neon (XHigh)" while its slug stayed `gemini-4-neon-xhigh`. Run `agy models` to see the current valid strings; keep them in sync with `reviewer_profiles.json` `.model` and `.routes`.
- `--sandbox` — enables terminal/shell sandbox restrictions (the closest thing `agy` has to a read-only mode). We also prompt-instruct "do not edit/write/commit" as a backstop.
- `--print-timeout <dur>` — `agy`'s own in-CLI timeout (Go duration syntax, e.g. `600s`). Set just under the wrapper's `timeout` budget so `agy` exits cleanly and flushes partial output rather than being hard-killed mid-write.
- `-p <prompt>` — non-interactive single-shot. Aliases: `--print`, `--prompt`. Without it, `agy` launches its agent TUI and blocks forever in a pipeline.
- `--log-file <path>` — pins `agy`'s own log next to our outputs for post-mortem.
- `</dev/null` on stdin — keep stdin closed so `agy` doesn't block waiting on it.

Flags we deliberately do not use:

- `--dangerously-skip-permissions` — auto-approves every tool call including writes. A reviewer that can auto-approve edits defeats the purpose.
- `-i / --prompt-interactive`, `-c / --continue`, `--conversation <id>` — interactive/session-resume modes; we want one clean single-shot per pass.

Auth/empty-output gotcha: if `agy` returns empty stdout, suspect expired auth (re-run `agy login`) — that is **not** a timeout to bump. The wrapper records `output_bytes` in `<slug>.meta.json` so the runlog can tell "ran but produced nothing" (auth) from "ran and produced findings".

Subcommands worth knowing: `agy models` (list valid `--model` strings), `agy update` (self-update), `agy changelog` (release notes — check it when a flag stops behaving).

## kimi

Binary: `kimi` (Moonshot's Kimi Code CLI, installed via `curl -L code.kimi.com/install.sh | bash`, which `uv tool install`s `kimi-cli`). Verify with `kimi --version`.

Invocation used by this skill:

```bash
kimi \
  --plan \
  --print \
  --quiet \
  <<<"<prompt-with-full-diff-inline>"
```

**Invocation mode: single-turn, no-tools.** Unlike codex and gemini, we do *not* let kimi roam the repo with file-reading tools. Instead, the full `git diff <base>...HEAD` is embedded in the prompt and we instruct the model "do not use any tools." This is a deliberate design choice — see the rationale below.

Why these flags:

- `--plan` — read-only plan mode. Defense in depth; even if kimi decides to call a write tool despite the prompt instruction, it can't edit anything.
- `--print` — non-interactive mode; exits after the single turn. Without it, kimi launches its TUI and blocks forever in a pipeline. `--print` implicitly sets `--yolo`, harmless under `--plan`.
- `--quiet` — alias for `--print --output-format text --final-message-only`. Prints only the final assistant message.
- **stdin** (via here-string) carries the prompt. **Do not** use `-p` — argv has a hard 128KB-per-argument limit on Linux (`MAX_ARG_STRLEN`), which the inlined diff can easily exceed; argv-based prompts also expose the full diff via `ps` to other users on the machine. kimi reads stdin as the prompt when `--print` is set and no `-p` is given. The wrapper caps the diff at 8000 lines (well under k2.5's 256K-token context) and injects a truncation warning into the prompt when exceeded.

Why single-turn no-tools (the real story):

- **The adapter bug.** `kimi-k2.5` + thinking mode + multi-turn tool calls require the `openai_legacy` provider to thread `reasoning_content` between turns. It doesn't — the second tool-call turn fails with `400 — thinking is enabled but reasoning_content is missing in assistant tool call message at index 2`. This is documented in Moonshot's K2.5 tool-use compatibility notes.
- **Why we don't just disable thinking.** We tried `--no-thinking` to sidestep the bug. It works, but you lose the reasoning quality that's the whole reason to use K2.5 as a reviewer — at that point you may as well run K2-turbo.
- **Why single-turn is actually fine for review.** Code review is fundamentally a single-turn task: the diff IS the input. codex and gemini already handle the agentic file-roaming niche; kimi's job here is deep reasoning on the diff as given. That's complementary, not duplicative.
- **If you ever switch to the native `api.kimi.com` provider** (via `kimi login` OAuth + Kimi Coding subscription), kimi-cli's native `type = "kimi"` adapter preserves `reasoning_content` correctly and you can drop the "no tools" instruction and enable agent-style review.

Flags we deliberately do not use:

- `--thinking` / `--no-thinking` — we let the config default win (thinking enabled for k2.5). The inline-diff approach avoids the tool-call bug that would otherwise force `--no-thinking`.
- `-m/--model` — we set the default model in `~/.kimi/config.toml` once and let every invocation use it. Pin per-call only if you need to A/B between models.
- `--yolo` (explicitly) — already implied by `--print`; no reason to add it.
- `--agent okabe` — a specialized "okabe" built-in agent exists; we use the default because reviewer tasks don't benefit from the okabe specialization.

Auth: kimi uses a TOML config file at `~/.kimi/config.toml`. For the Moonshot platform key (from [platform.moonshot.ai](https://platform.moonshot.ai)), configure an `openai_legacy` provider pointing at `https://api.moonshot.ai/v1`:

```toml
default_model = "kimi-moonshot"

[models.kimi-moonshot]
provider = "kimi-moonshot"
model = "kimi-k2.5"
max_context_size = 262144

[providers.kimi-moonshot]
type = "openai_legacy"
base_url = "https://api.moonshot.ai/v1"
api_key = "sk-..."
```

Valid model IDs on the Moonshot endpoint (as of 2026-04): `kimi-k2.5`, `kimi-k2-thinking`, `kimi-k2-thinking-turbo`, `kimi-k2-0905-preview`, `kimi-k2-turbo-preview`, `kimi-k2-0711-preview`, `moonshot-v1-{8k,32k,128k}`, `moonshot-v1-auto`, plus `-vision-preview` variants. `kimi-k2.5` (256K ctx, thinking mode default) is the best reviewer.

**The `kimi` baseline runs on the Kimi Code subscription as of 2026-11-18**: `reviewer_profiles.json` pins `cli_model_alias` to `kimi-code/k3.1-pro`, an alias `kimi login` writes into `~/.kimi/config.toml` under the `managed:kimi-code` provider (`type = "kimi"`, `https://api.kimi.com/coding/v1`, OAuth). The Moonshot-platform config above is the old metered lane. If the user has a `code.kimi.com/coding/v1` subscription key instead of a Moonshot platform key, run `kimi login` interactively once — kimi-cli handles that provider natively (`type = "kimi"`, no manual config needed).

## glm-coding (GLM Coding Plan — no CLI)

The fixed non-codex baseline since 2026-09-07, gated by `CROSS_REVIEW_GLM_BASELINE` (default on). There is **no binary to install**: the lane is `curl` against Z.ai's OpenAI-compatible coding endpoint, driven by the same `run_openrouter_reviewer` body the OpenRouter pool uses, with a different endpoint, key and bill.

```bash
POST https://api.z.ai/api/coding/paas/v4/chat/completions
Authorization: Bearer $ZAI_API_KEY        # header reaches curl on stdin, never argv
{"model": "glm-5.4", "messages": [{"role": "user", "content": "<prompt+diff>"}], "stream": false}
```

- **Key**: `$ZAI_API_KEY`, else `$Z_AI_API_KEY` (what Z.ai's own docs print), else `~/.config/zai/key` (single line, `chmod 600`). No key → the baseline is unavailable and the round refuses to start (fail-closed, same rule as a missing `codex`).
- **Endpoint**: overridable with `$CROSS_REVIEW_ZAI_ENDPOINT` — Z.ai serves plan traffic from more than one base depending on region and tier, and a plan change should not need a code change.
- **Model**: pinned in `reviewer_profiles.json` (`glm-coding.model`, currently `glm-5.4` since 2026-12-07), like every other model id in the fleet. Note the slug has **no `z-ai/` prefix** — that prefix is OpenRouter's namespacing, not Z.ai's.
- **No `X-Title` header.** That is OpenRouter-specific attribution metadata; sending it to other endpoints is noise (kimi27's first sampled finding).
- **Not covered by the OpenRouter kill switch.** `CROSS_REVIEW_OPENROUTER=0` disables the pool and the `or_fallback` rescue lane; `glm-coding` talks to Z.ai directly and keeps running. That separation is the point of the seat.
- **Same provider as the `glm` rotation seat** (Zhipu, and the same GLM 5.3 weights). If both ever run in one round, their agreement is **one** provider vote, not two.
- **Cost**: flat-rate subscription, so `pricing` is `0/0` in the profile — genuinely zero marginal cost per round, not "unknown". The API response carries **no `cost` field** (unlike OpenRouter's `usage.include`), so `meta.cost_usd` is `null` and `leaderboard.sh` estimates from `pricing` → $0.
- **Verified live 2026-09-07**: a real round on this repo returned 4 structured findings in 178s (8,783 prompt / 12,111 completion tokens), `cli: "zai"`, `model: "glm-5.3"`. The endpoint and slug above are measured, not inferred.

## Known issues and gotchas

- **All CLIs can cold-start slowly** on first run of the day (30–60s). Per-reviewer timeouts default to codex=300s, gemini-pro=900s, kimi=600s; if one hits its cap, it's usually auth or network, not actual work.
- **codex may emit warnings about rate limits** on the free tier; they show up in stderr and do not fail the run. The final JSONL event will still contain the review.
- **`agy --model` fails silently on a bad model string** — it falls back to Flash instead of erroring (see the gemini-pro section above). If `gemini-pro` results look suspiciously fast/shallow, confirm the model string still matches an `agy models` entry.
- **gemini-pro's `agy` auth + rate limit is a shared Google quota.** Empty stdout usually means the auth expired (`agy login` once) or the quota is exhausted (check `failure_kind`).
- **kimi will print "To resume this session: kimi -r <uuid>" at the end** of every `--print` run (to stderr). Harmless, just noise in the log. Don't confuse it with an error.
- **codex and the agy reviewer will read files in the repo** (kimi runs diff-only, no tools). If the repo contains untrusted input (e.g., fixture data for a parser), be aware that this is being sent to external providers — OpenAI (codex), Google (agy), and Moonshot (kimi, a China-origin provider). Worth flagging for security-sensitive or export-controlled work.

## codex with `--paths` (path-scoped rounds)

`codex exec review --base <branch>` runs its own diff and cannot be restricted to a set of paths. When `run_reviewers.sh` is given `--paths`, it drops `--base` and runs

```
codex exec review -c 'approval_policy="never"' -c 'sandbox_mode="workspace-write"' [-m <model>] [-c model_reasoning_effort=...] -   < prompt
```

where `prompt` is `references/review_prompt.txt` plus the scope statement and the **filtered** diff (`<diff>…</diff>`, 8000-line budget, packed by priority — see `scripts/budget_diff.sh`) — the "omit `--base` and describe the setup in the prompt" pattern from the gotcha above. The trailing `-` reads the prompt from stdin so a large diff never rides in argv. Workspace access is unchanged. `CROSS_REVIEW_CODEX_FORCE_BASE=1` / `--codex-force-base` goes back to `--base` (unfiltered; `paths_mode: "base_unfiltered"`). The stdin-prompt form is exercised only against a PATH shim in `tests/test_paths.sh`; confirm it against a real codex-cli before relying on it.
