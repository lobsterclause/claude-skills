---
name: pr-drain
description: >
  Drain a backlog of open PRs through a review → fix → verify → CI → merge pipeline with
  durable state in a GitHub checklist issue. Use this whenever the user asks to "drain the
  PR pool/backlog", "merge the open PRs", "work through the PR queue", "babysit these PRs
  to merge", or points at a checklist issue of PRs to land — even if they don't say
  "drain". Also use it when the user asks to resume or check on a previous drain. Supports
  a dry-run mode (report intended actions without pushing, merging, or editing issues) —
  use dry-run when the user asks "what would it take to merge these" or wants a plan.
---

# pr-drain — pipelined PR-backlog merge orchestrator

Drains a list of PRs to merged, one merge at a time, with reviews and fixes pipelined into
the CI dead-time. Built from a 25-PR overnight drain (2026-08-15, kindred-mama-ai) that hit
zero incidents; every rule below earns its place by a specific failure it prevents.

## Inputs

- **Checklist issue number** (required): a GitHub issue whose body is `- [ ] #<pr> — <title>`
  lines. This issue is the ONLY durable position state. If the user has no issue yet, offer
  to create one from `gh pr list`.
- **Dry-run** (optional): if the user asks for a plan, a simulation, or says dry-run, set
  `PR_DRAIN_DRY_RUN=1` for every script call and NEVER run push / merge / issue-edit /
  comment commands — print what each would be instead.

## Hand-off from issue-drain

A unit that issue-drain parked at the review gate cannot be resumed: `parked` is terminal in its state log, and a new issue-drain intake skips any issue that has an open PR. Drain those PRs here instead. Create the checklist issue from the parked PRs, fix the findings in detached worktrees, and merge serially. Per-PR notes on what the unit left open come from the unit's `result.json` and the PR's review comments. (2026-12-10: four parked PRs drained in one session this way.)

Writing the result back to issue-drain does not work yet (issue-drain #109). `state record --unit <n> --state merged` refuses a unit that is `parked` or `blocked`, since those states are terminal, and it also refuses a unit that has no `units/<n>/` folder, which happens when the unit was parked before `unit-prepare` ran. `post-merge` then closes nothing. So put `Closes #<issue>` in the body of each hand-finished PR, and the merge closes the unit's issue. If a PR merges without one, ask the user before closing the issue: post a comment through `issue-drain gh-write comment`, then close it. (2026-12-17: U6 closed through `Closes`; U10 needed the manual close.)

The unit's review passes were posted by the drain's GitHub App, and `cross-review-currency.sh` counts no record from a bot. A parked PR with a CLEAN pass from the App therefore still shows `cross-review/current` red. Read those passes and the diff, then post your own record on the current head and say whose passes it rests on. (Three PRs in the 2026-12-25 drain.)

## Architecture: run inline

You do all three jobs — orchestrate, review, fix. Context stays hot across PRs
and the refutation library accumulates in your head, which is where it is most
useful.

Station subagents (`references/station-agents.md`) were designed for scale and
have now sat unused across **four consecutive drains** (2026-08-15, 08-16,
08-24, 08-29). Adjudication is the expensive part of this work and it does not
split: handing a claim to another agent costs more context than it returns.
Treat the stations file as an archived idea, not an option to weigh each time.

## Durable state: three layers

1. **The checklist issue** — position of record. Re-read it at the start of EVERY
   iteration (`gh issue view <n> --json body`); never trust conversation memory for
   position. Chat context gets compacted mid-drain; the issue doesn't.
2. **Event log** — `scripts/queue.sh append <pr> <state> <sha> [note]` writes one JSON
   line to `<workdir>/events.jsonl`. States: `QUEUED REVIEWING FIXING VERIFYING CI
   MERGED BLOCKED`. `queue.sh status` prints each PR's latest state. After a compaction,
   `queue.sh status` + the issue fully reconstruct the pipeline; log every transition.
   **Every script needs `PR_DRAIN_WORKDIR` set to an absolute path** — use
   `$HOME/.pr-drain/<repo>-<checklist-issue>` and pass it on every call. The scripts
   refuse (exit 2) without it. They used to default to a cwd-relative `.pr-drain`, and
   since each tool call starts in whatever directory it starts in, that gave every call
   site its own log. The 2026-09-17 drain wrote 1 event to its named workdir and 44 to
   the repo checkout's `.pr-drain`, so the resume and the retro both read the
   near-empty one. An 08-19 retro-done stamp ended up in the skill's own directory.
   Two lock callers in different directories never saw each other's locks.
   (`pr-drain/tests/workdir-required.test.sh` pins this.)
3. **GitHub artifacts** — stamped review comments and PR comments hold the working notes.
   The checklist issue stays a bare checklist; notes go on the PR, never the issue.

## Locks (one mutating thing at a time)

`scripts/lock.sh acquire|release <name>` — flock-free lockfile with stale-PID reaping.
Two locks exist and both matter:

- `verify` — never two verify/vitest runs at once. Concurrent worker pools from two
  worktrees have caused false 5-minute timeouts that read as real failures.
- `review` — one cross-review round at a time. Reviewer fleets share provider quotas;
  two concurrent rounds double the burn and can kill the remaining seats for days.

**The lock was decorative until 2026-09-03.** `lock.sh` recorded its own pid, which is
dead the instant it exits, so the next caller's stale-pid reaper removed every live
lock. Two `pnpm verify` runs overlapped and one went red on a test that writes a fixed
`/tmp` path (kindred-mama-ai #3737) — exactly the false red the lock exists to
prevent. It now records `$PPID`; acquire and release in the SAME shell invocation so
that pid stays alive across the critical section, and `grep HOLDER_PID lock.sh` before
trusting a lock in a fresh session.

**In an agent harness where each tool call is its own shell, that instruction cannot
be followed** — `$PPID` dies the moment the acquiring call returns, so the next
caller's stale-pid reaper removes the lock and it protects nothing. Observed
2026-09-19: locks were acquired and released across separate calls all drain, i.e.
decoratively. Do not let a held lock substitute for the real guarantee, which is
sequencing your OWN calls: run one verify and one review round at a time because you
chose to, not because a file says you may. The lock earns its place only between
separate processes (a backgrounded chain, a peer session) — pass
`PR_DRAIN_LOCK_PID=$$` from inside the long-running script there, and treat a lock
acquired in a one-shot tool call as advisory at best.

## Per-PR sequence (stop at the first failing step)

1. **Mergeability**: `gh pr view <n> --json mergeable,mergeStateStatus`. UNKNOWN → re-poll
   once after 5s. CONFLICTING → rebase onto the base branch in a dedicated worktree
   (a CONFLICTING PR runs ZERO checks, so an empty check list is not green). Do not
   rebase merely to be current unless base-branch protection requires it.
   **When it does (`strict: true`), each merge puts every other PR on the same base
   BEHIND, unless its head already contains the new base tip.** Update a PR only when it
   is next to merge, not all at once, or every merge costs every queued PR another CI
   cycle. `gh pr update-branch <n>` merges the base on GitHub's side, with no local hooks
   and no worktree (in a dry run, print it instead). It moves the head, so a local verify
   of the old head no longer covers it; the required checks on the new head are what
   count (`poll-ci.sh` reads them on the head SHA). To carry the review stamp forward, prove the new head is only a base merge of
   the reviewed commit. Run these in a worktree (`git -C <wt> ...`): the shared-checkout
   hook blocks `git merge-tree` there. Fetch both refs into explicit names, since a bare
   fetch can leave `origin/<base>` or `FETCH_HEAD` pointing somewhere else:
   `git fetch origin +refs/heads/<base>:refs/remotes/origin/<base> +refs/heads/<head branch>:refs/remotes/origin/pr-<n>`.
   Fetch the head branch, not `refs/pull/<n>/head`: that ref can trail a push by minutes, and
   then you prove or review the old commit. Check the result against `headRefOid`.
   A PR from a fork has no head branch on `origin`: use `refs/pull/<n>/head` there, and fetch
   again until it matches `headRefOid`.
   Resolve full names, so a local tag or branch of the same name cannot stand in:
   `H=$(git rev-parse refs/remotes/origin/pr-<n>)`, `B=$(git rev-parse refs/remotes/origin/<base>)`.
   Check that `git rev-parse $H^1` is the reviewed SHA, that
   `$H` has exactly two parents (`git rev-parse -q --verify $H^3` fails), that
   `git merge-base --is-ancestor $H^2 $B` exits 0, that the base SHA the review was
   diffed against is an ancestor of `$H^2` (a retargeted or rewritten base would put
   unreviewed commits into the PR's diff), and that
   `git merge-tree --write-tree $H^1 $H^2` prints `git rev-parse $H^{tree}`.
   The last check is what rules out extra edits: a hand-made merge with the right parents
   could carry them, but its tree would differ from the recomputed clean merge. Quote the
   SHAs and both trees in the stamp. (Tested 2026-12-03: GitHub's update-branch merge on
   kma #4984 passes; the same parents with one extra file fail the tree check.)
   A head that passes adds base changes and nothing else, so the stamp still covers the
   PR's own changes. It says nothing about how they interact with the new base: a clean
   merge can still break behaviour. That interaction is what the required checks on the
   new head test, so the stamp carries forward and CI decides. The proof holds for the
   base it was made against: if the PR is retargeted afterwards, it is void, so redo it.
   (2026-12-02 drain #4988: 6 updates, no local merge needed for any of them.)
   A script that runs these steps can stop between the update and the stamp, for example when
   its session ends. The next run then finds a head with no CLEAN record. Before you order a
   new review, run the proof above from the last reviewed commit: if it passes, post the
   carried stamp and go on. (kindred-mama-ai #5545, 2027-01-02.)
   When the base changed a file that the PR also changes, the gate may refuse to carry the
   stamp. Run a review round on the new head then. A CLEAN record you write yourself, with no
   reviewer behind it, is refused as undermining oversight (kindred-mama-ai #5476, 2026-12-28).
   A PR with no shared files can merge while that round runs.
2. **Review currency**: read the repo's review-currency status (e.g. `cross-review/current`).
   A green status whose description says "no review record" is NOT a review. No record or
   an older SHA → run the review station. Description matches current `headRefOid` → step 4.
3. **Triage findings — verify the claim against reality FIRST.** In a 35-PR live drain,
   five of eight Critical/High claims were false, and every false one was a misread of
   *existing* code: a green CI run already disproved the "test can never pass" claim, the
   "missing permissions block" existed at the cited line, the "broken" expression did the
   opposite of the description. So before applying or rejecting anything, check the claim
   against the file and the live CI state — one grep or one check-run lookup kills most
   false P0s. Then the fixer station applies what survives; reviewer consensus is not
   correctness in either direction. (A second drain: 8 of 16 P0/P1 claims refuted. The
   base rate is ~50%; budget for it.)

   **Named false-P0 patterns, cheapest check first.** Run down this list before spending
   real effort:
   - **Self-refuting** — the finding's own closing sentence says "no correctness bug
     here". Read to the end before acting. (Twice in one drain, same reviewer.)
   - **Reasoned about output never executed** — "this command prints `X: y (y)`" when
     running it prints a bare line. Convergent across two independent providers and still
     wrong; convergence is not evidence. The same family covers "flag A makes flag B
     silently ignored": run the command with a deliberately-bogus value for the flag in
     question — a control that returns 0 rows proves the flag is honored (probes need a
     PASSING control, or a broken probe is indistinguishable from a confirmed claim).
   - **Wrong library major** — four reviewers called a Terraform stack syntactically
     invalid using provider v4 syntax against a v5 pin; `tofu validate` → Success. Check
     the pinned version before believing a "this cannot even parse" claim.
   - **Wrong unit for a setting** — two providers read `FUNCTIONS_DISCOVERY_TIMEOUT=60` as
     60 milliseconds. The installed firebase-tools multiplies it by 1000. Open the line in
     the installed package that parses the setting before you believe either reading.
   - **Permission borrowed from a sibling method** — "the provider calls
     `projects.getBillingInfo`, which needs `billing.resourceAssociations.list`". The
     call was real; the permission belongs to `billingAccounts.projects.list`, a different
     method of the same API. `getBillingInfo`'s own doc names only
     `resourcemanager.projects.get` (kindred-mama-ai #4333, 2026-10-07). For an IAM
     claim, read the docstring of the exact method named. The installed gcloud SDK's
     `generated_clients/apis/<api>/*_client.py` carries them offline.
   - **Premise absent from the build** — an argument from CSS Cascade Level 5 layer
     precedence, where `grep -c '@layer'` on the *compiled* output returns 0.
   - **Contradicted at the cited line** — "no try/catch around this read" when the cited
     lines are exactly that. Open the file at the line number given.
   - **"Import/module missing" on a refactor diff** — diff-only reviewers see new
     symbols without seeing the import hunk or the (pre-existing) module and file
     Criticals. 7 of 10 refuted claims on one reskin PR were this shape. One grep for
     the import plus one `ls` of the module kills the whole family — and a green
     type-checking CI run at that head already disproves it wholesale.
   - **CI-adjudicable claim** — "this mock crashes the test env", "this import order
     fails lint": the claim predicts a gate outcome, and the gate has already run.
     A green run at the reviewed head refutes the whole family in one lookup
     (2026-08-19b: a gemini-pro Critical fell to a 30-minute green mobile lane).
     Check the live check-run BEFORE reading the code the claim cites.
   - **Snippet-scoped reading** — "flag `--repo` is missing", where the flag sits on
     the continuation line the reviewer's own snippet stopped at. The tell is a
     finding whose quoted `snippet` ends in `\` or mid-expression. `sed -n '<line>,+3p'`
     settles it. Four of one reviewer's seven claims on one PR were this shape, and
     it is the dominant failure mode of the low-precision seats — see
     `claims.sh prior`.
   - **A panic predicted in a consumer that does not exist** — "this span is a
     char count, so slicing it panics on multi-byte UTF-8", where nothing in the
     repo slices by that span. Both of 2026-09-19's refutations had this shape
     (the other: a NaN panic in `f32::clamp`, which panics only when *min/max* is
     NaN). The claim is always about a downstream consumer, so **grep for the
     consumer before reasoning about the semantics** — if nothing calls it that
     way, the argument is moot however correct its language lawyering.
   - **Claim that would invalidate a passing suite** — "the quoted pattern makes this
     comparison literal, so staleness is NEVER detected". If true, a dozen existing
     tests would be lying. A finding that implies the whole suite is vacuous is
     almost always the reviewer misreading, not the suite being fake — but it is
     cheap to settle, so settle it with one probe rather than dismissing it.
   - **Refutable by a five-line probe** — a claim about language or API
     semantics ("this descriptor is non-configurable, so re-stubbing breaks").
     Two independent providers raised the same P1 on one PR and both were
     wrong: `writable: true` permits *assignment* even when
     `configurable: false`, and assignment is what the test framework actually
     does. Convergence is not correctness — and a claim of this shape is
     usually settled faster by running `node -e` than by reading the code it
     cites. Check whether the claim also predicts a gate outcome first: a green
     run at the reviewed head kills it for free.
   - **Right conclusion, wrong mechanism** — the finding's stated cause is
     false but a narrower true case exists ("a MISSING `githubRepo` errors" —
     it does not; jq returns null; only a SCALAR one errors, and the reviewer's
     suggested fix does not handle that either). Adjudicate the stated
     mechanism, not just the conclusion, and record WHICH you verified: log it
     APPLIED with the real cause, or REFUTED with the disproof, never a vague
     "partially right". The mirror case also happens — a reviewer asks you to
     justify something that a linked issue already mandates.
   - **Guard-purpose inversion** — a change that is more correct in isolation is
     wrong for what the guard is FOR. Resolving `export { type A as B }` to `B`
     is correct alias parsing and wrong for a runtime-reachability check, where
     recording a type as a value export lets a dormant module pass. Before
     judging a parser/matcher change, ask what the caller DOES with the result.
     (I made this error myself and a reviewer caught it — the direction of the
     catch is not the point; asking the question earlier is.)
   - **Design-intent inversion** — the reviewer reads a deliberate guard as the bug
     ("this equality fails when there are multiple failures" — yes: that inequality IS
     the only-failure condition). Check whether the "broken" case has a test pinning
     it as intended before applying.
   - **Claim about configuration that does not exist** — "the `${var-default}` is
     defeated if the workflow maps it from an undefined `vars.*`". One grep of the
     workflow for the variable name settles it: count 0 means nobody maps it, and the
     claim is about a future edit, not this diff. Log it NOTED for whoever adds the
     mapping; do not fix a hypothetical. (gemini-pro on #3650, 2026-09-03.)
   - **Mirror-image finding** — the reviewer's P1 is the inversion of a P1 you applied
     on the same PR two rounds ago: the `-y` adjective suffix admitted "toy chest"
     (removed), then its absence missed "dirty face" (flagged). Both are true. Neither
     is a bug in the fix; the class is open-ended and a regex list cannot bound it. This
     is not a triage verdict, it is a STOP signal — see stop conditions. (#3362, 2026-09-03,
     passes 6-8: 45 P0/P1 applied, 0 refuted, still oscillating.)
   - **A passing test's expected output read as the failure** — `--log-failed` on a
     red Dagger run printed `[audit] FAIL: 1 dead glob(s) … renamed-away.ts`, and I
     diagnosed a wiki-audit fixture bug for two turns. That line was subtest 62's
     EXPECTED output; the run was red for a `tsc` error 1,300 lines later. Read the
     job's `Error:` / non-zero exit line first, then grep backwards from it — never
     grep the whole log for `FAIL` and trust the first hit. (#3362, 2026-09-03.)

   **A green that was never computed is the most dangerous result in a drain.** It is not
   one bug, it is a family, and four distinct members showed up in a single night. Ask of
   every green: *what would have made this red, and did that path actually run?*
   - A review round that completes but writes no findings/record — reviewer output exists
     only as raw files on disk; the stamp is absent or says "no review record". A green
     status whose description says "no review record" is NOT a review.
   - A test file no runner invokes (`*.test.mjs` under a vitest project globbing only
     `*.test.ts`; a `node --test` file nothing calls). Confirm the runner's glob actually
     matches the file before believing its pass count.
   - A test that passes with the thing it tests DELETED — e.g. asserting `/500/` against a
     whole file where "500MB" also appears in a comment, or a whole-file `includes()`
     instead of an assertion about the specific key.
   - **A gate that passes because it cannot see.** #4013's secrets-binding gate was green
     on CI and on develop only because its declaration regex could not match the repo's
     prettier-wrapped `defineSecret(\n  "NAME",\n)` form. Once it could see those
     declarations it failed develop on a real unbound secret. When a review fixes a
     gate's blind spot, run the gate against the real tree before pushing. A newly red
     tree means the gate works, and it makes the PR a decision for its author rather
     than a merge. (2026-09-24.)
   - A mutation probe that silently matches nothing and reports a clean pass — which is
     indistinguishable from "the gate cannot fail". **Before trusting any mutation result,
     red or green, confirm the mutant landed via `git diff --numstat`.** This bit two
     independent agents in one drain.
     Read the result from the runner's own output in the same call. A JSON report left by
     an earlier run looks like a fresh pass (kindred-mama-ai #5563, 2027-01-02).
   - **A wrapper that announces its own success.** A harness ending in
     `run X; echo "ROUND COMPLETE"` prints that banner even when X rejected its
     arguments and did nothing. Observed: a cross-review round launched with an
     unknown flag ran ZERO reviewers, printed COMPLETE, exited 0, and left a run
     dir containing only `context.json`. Stamping from that notification would have
     posted a clean review record for a review that never happened. **Prove a round
     by its artifacts — `ls "$run_dir" | grep -c stdout` — never by a banner or an
     exit code.** The banner is your own string; it knows nothing.
   - **An orphaned test double.** Delete the code that made a call and its stub arm
     survives, so reintroducing the call is silently satisfied by a stale fake.
     Remove fixtures in the same commit as the capability, or make the dead arm log
     and `exit 1` so reintroduction is loud.
   - **A comment-only fix.** The commit says "re-sampled per run", the assignment is
     still outside the loop, and the file now documents behaviour it does not have.
     Prose is not a check. If a fix is worth a comment claiming it, it is worth an
     assertion that fails when the comment stops being true.
   - **A stale base read as a missing dependency.** "The callable strips `attribution`"
     was true of the PR branch and false of `origin/develop`, where the dependency had
     already merged (#4341 vs #4343, 2026-10-28; #4342 had the same shape). When a
     finding says a producer/consumer/field does not exist, check it on
     `origin/develop` before the branch: a branch 80+ commits behind develop makes
     every merged neighbour look absent. The fix is a develop merge, not a code change.
   When a fix claims to make a gate binding, require a control: break it, watch it go red,
   restore it, watch it go green. "The tests pass" is not evidence that a gate works.

   **A rising pass count is not rising coverage.** Deleting four real cases and adding
   four duplicates moves the number in the reassuring direction. When the count changes
   for a structural reason, say so in the commit.

   **Fixing one bound moves the binding constraint to its neighbour.** Five consecutive
   rounds on one PR: per-call timeouts made their sum matter, the sum made the scan's
   share matter, the scan bound made its ordering matter. This is not the reviewer
   nitpicking and it is not the design failing — it is what bounding a system looks
   like. Fix it at the level that closes the class (clamp inside the shared helper, not
   at each call site), or the next round finds the next instance.

   **Log every P0/P1 verdict**: `scripts/claims.sh log <reviewer> <severity>
   APPLIED|REFUTED|OUT_OF_DIFF|NOTED <pr> "<claim>" ["<evidence>"]` (REFUTED requires the
   disproving one-liner). Before spending real verification effort on a claim, check
   `claims.sh prior <reviewer>` — a reviewer whose past Criticals rarely survive earns a
   cheap first-pass check, not deep investigation. The ledger accumulates across drains
   (`~/.pr-drain/claims.jsonl`); it is how the skill's triage gets smarter without anyone
   editing it. Re-run review only for non-trivial fixes; for a trivial
   delta (develop merge + small mechanical fix), post an updated stamp on the new SHA
   explaining exactly what changed since the reviewed SHA.
4. **Verify**: repo's verify entrypoint green in the PR's worktree (under the `verify`
   lock) before any push. Fresh-worktree runs are cold-cache — budget 3-4× the warm time.
   **Do not verify on a loaded laptop.** On 2026-10-28 a Mac at load 50-60 turned real
   suites into "Timeout waiting for worker" reds for hours, each retry another 15 minutes.
   `scripts/remote-verify.sh <worktree> <name> <firebird|thunderbird>` runs the same
   `pnpm verify` in a Docker container on a homelab box (~8-15 min, results as
   `rv-<name>.out`). Its traps are in the script header (user mapping, `TMPDIR` on the
   same mount, tool-complete image). firebird shares its cores with CI, so a verify there
   gets 6 CPUs (`RV_CPUS`, 1-32, overrides on either box) and first waits until the
   1-minute load is below 20 and no other `rv-*` container runs. The log says what it is
   waiting for. After an hour (`RV_WAIT_SECONDS`) it exits 95: nothing was verified, so
   rerun later or use thunderbird, and don't read it as a red. `RV_NO_WAIT=1` skips the
   wait. Allow for the wait in any timeout around the script. Only a verify of the exact commit you push counts.
   **Do not reach for `SKIP_PREPUSH=1` or `--no-verify` when a hook fails in a fresh
   worktree.** Under auto mode the permission classifier refuses both as undermining
   oversight, even with a green remote verify (2026-12-02). Make the worktree real first,
   running every command against the worktree, not the main checkout. In kindred-mama-ai:
   `.claude/scripts/worktree-bootstrap.sh <wt>`, then
   `pnpm -C <wt> install --frozen-lockfile` (the bootstrap clones the main checkout's
   `node_modules`, which can be older than develop: a missing vendored
   `@not-every-mom/contracts` showed up as 14 functions-core `tsc` errors), then build what
   the hooks typecheck against: `pnpm -C <wt> --filter @kindred-mama/shared build` and
   `pnpm -C <wt> --filter @not-every-mom/ui build`. Other repos need their own equivalent.
   That takes about two minutes. **If the hook still fails after that, diagnose it as a
   real failure.** Read the error before deciding whether the change, a missing tool or
   a timeout caused it; skipping the hook is still not the answer.
5. **Push and watch CI**: launch `scripts/poll-ci.sh <repo> <pr> <sha>` as a background
   task — it watches required checks and auto-merges on all-green with
   `--match-head-commit`. **A poller's merge does NOT go through the Codex-thread merge
   gate** (the hook only guards your own `gh pr merge` calls), so before arming one list
   unresolved review threads (`reviewThreads` where `isResolved=false`), check each
   against the current head, reply with the fix or the reason, and resolve. On 2026-10-28
   twelve poller merges landed with eleven open threads between them; most were stale-fixed,
   a few were real and had to become a follow-up issue. Before reading ANY check result, confirm its SHA equals the PR's
   current `headRefOid`. **Verify the poller is actually alive** (`pgrep -f poll-ci.sh`)
   after launching, and re-check each turn: a `nohup ... &` inside a backgrounded shell
   dies with its wrapper, and a poller you believe is armed but isn't leaves PRs sitting
   CLEAN and unmerged indefinitely. Polling by hand each turn beats a dead daemon.
   **A poller cannot outlive the session that launched it.** On 2026-09-17 the last
   events for #3924, #3949 and #3951 read "poller watching" at 22:32. The session then
   ended and all three sat CLEAN until someone found the dead pollers at 14:24 the next
   day: about 16 hours for three merges that needed nothing. Before a turn that may be
   the session's last, name the armed PRs and say plainly that they will NOT merge
   once the session closes, so the user can decide to keep it open or merge them by
   hand.

   **An empty OR SUSPICIOUSLY SHORT check list is a mergeability question, not a CI
   one.** A CONFLICTING PR cannot build `refs/pull/N/merge`, so every
   `pull_request`-triggered workflow silently never queues — while
   `pull_request_target` ones keep firing normally. With even one such workflow in the
   repo the PR shows exactly one check, which reads as an Actions hiccup rather than as
   zero. `gh pr view N --json mergeable` settles it in one call;
   `git merge-tree --write-tree origin/<base> HEAD` settles it with no network. The
   conflict can be trivial — two additive stanzas in `.gitignore` took a PR's required
   checks to zero while it still reported BLOCKED.

   **Read a failing check's DURATION before diagnosing it.** An infra death (missing
   runner externals, lost communication, container exec failure) fails in seconds at
   Checkout; a real scan or build takes minutes. Same check name, opposite response:
   rerun the fast one, read the findings of the slow one. Note WHICH runner it landed on —
   a single broken runner in a shared label pool fails jobs at random across every PR in
   the repo, and each casualty reads as a code failure to whoever sees the red X.

   **And read an IN_PROGRESS check's AGE.** A required check running far past its
   historical duration (~2× is the alarm line) is presumed wedged, not slow: a runner can
   accept a job and idle silently forever, and nothing turns red while it does. Compare
   the run's `createdAt` to now before assuming CI is merely busy; the remedy is
   cancel + rerun, which reschedules across runners. (2026-08-20: a Dagger run sat
   IN_PROGRESS 5 hours on a light runner while 20 heavy runners idled; the rerun landed
   on a heavy box and went green in 12 minutes.)

   **Your own re-pushes multiply CI load unless the repo cancels superseded runs.**
   Check once, early, for a `concurrency` group in the workflows
   (`grep -rn concurrency .github/workflows/`). Without one, every fix push leaves
   the previous SHA's entire job set running to completion on a commit nobody will
   merge — and a drain that pushes fixes is the worst case for this. On 2026-09-19
   a 3-runner pool had one runner burning a 13-minute `contracts` job on a SHA two
   pushes stale while the live SHA's jobs queued behind it. **After any second push
   to a PR, cancel the prior SHA's runs yourself** (`gh run cancel`), because the
   SHA-pinned merge rule already makes their results unusable to you. **`gh run
   cancel` is a GitHub mutation — never in dry-run**, where it is reported like any
   other. Recommending the `concurrency` group is a repo change and belongs in its
   own PR, not in the drain.

   **A short required job queues behind long ones in an undifferentiated pool.**
   Where every job carries the same labels, a 53-second check sits behind
   13-minute ones with no way to jump; a PR one trivial job from CLEAN can wait
   half an hour. That is saturation, not breakage — confirm by reading the job's
   `status` (`queued`, not `in_progress`) before suspecting a wedged runner, and
   do not "fix" it by re-running, which only adds load.

   **If runners are idle and a check stays queued, read the run's status, not the job's.**
   The run can be `pending`: GitHub still holds it in its concurrency group although the run
   before it is already cancelled. The job says `queued`, and a sandbox dispatcher that
   lists `?status=queued` never sees it. On 2026-12-25 a PR left draft and got a push within
   five seconds. Nine workflows started twice, and two of the second runs stayed `pending`
   for 11 minutes. `gh api 'repos/<owner>/<repo>/actions/runs?status=pending'` finds them.
   Cancel and rerun those runs.

   **A security-scanner artifact's result COUNT is not its blocking count.** Semgrep SARIF
   keeps `nosemgrep`-suppressed findings in `runs[0].results`, annotated
   `"suppressions": [{"kind": "inSource"}]`, and excludes them from the `--error` exit
   code. Gate on the exit code, or filter out results carrying `suppressions`. (Counting
   raw results reported 3 blockers where there was 1, and produced a confident, wrong
   theory about why two working suppressions had "stopped working".)
   **And the scanner's upload error is not its failure.** A Semgrep job whose last error
   line is `Code Security must be enabled` failed EARLIER, in the scan step (exit 123 =
   blocking findings). The SARIF upload runs anyway and fails for an unrelated reason.
   On #3996 Jules read the upload error and called the red check infrastructure for four
   days while a real `unsafe-formatstring` finding sat in the report. Read the failing
   STEP's name first (`gh api .../actions/jobs/<id> --jq '.steps[] |
   select(.conclusion=="failure")'`), then the SARIF, before calling a scanner red
   "infra".
6. **Merge** happens via the poller (or manually: `gh pr merge <n> --squash
   --match-head-commit <sha>`). The SHA binding is non-negotiable: it is the only thing
   that prevents merging a head some concurrent process force-pushed under you.
7. **Read the deploy that the merge starts.** On 2026-12-25 an update of development tools
   passed every check, and the deploy it started then failed. firebase-tools gives the
   functions 10 seconds to load, they needed 6 to 7 on a quiet runner, and this one was
   busy. Compare the failed step's timing with earlier good runs before you blame the diff.
   Rerun a deploy only while its commit is still the base tip. After that, a rerun puts old
   code over new.

## Dependency PRs (Dependabot)

These rules come from the 2026-12-25 drain.

- **Merge them back to back when the base is `strict`.** A merge that changes the lockfile
  makes Dependabot rebase its other open PRs within minutes, and each rebase starts a full
  CI run. A merge that leaves the package files alone causes no rebase, so do not wait for
  one: those PRs only fall behind. (One repo, 12-18 to 12-25: nine merges without a
  lockfile change and no rebase, one with it and three.) Merging a PR of your own in
  between wastes the runs the last rebase paid for.
- **When the next one is only behind, run `gh pr update-branch`.** It keeps the versions you
  checked, and the merge proof in step 1 applies. Do it only on the PR that merges next:
  Dependabot stops rebasing a PR once someone else has pushed to it.
- **A rebase replaces the head, and can change what the PR installs.** The new head is one
  fresh commit, so the merge proof does not apply. Dependabot resolves again, so indirect
  packages can move to versions published hours ago. Compare the lockfile entries (name,
  version, hash) of the old and new head. If they match, your earlier check still holds. If
  not, check each new entry's hash against the registry, whether it has an install script,
  and its publish date, and read the diff of anything less than a day old.
- **Green can mean that nobody installed it.** One PR dropped a package that another one
  needs on the image's Python version. Every check passed, because CI never built that
  image. Find the job that installs this lockfile. If there is none, install it
  yourself on the same runtime version, in a throwaway container.
- **Bumping a tool that your workflows run changes those workflows.** List what they rely
  on: output text they search for, flags, exit codes, internals that a script copies. Then
  compare those files in the two published packages. One PR in that drain moved
  firebase-tools, which runs every deploy of its repo. The deploy step searches its output
  for one exact sentence, and no test would have caught a rewording.

## The fleet and the toolchain can fail mid-drain (each cost a round-trip)

**Never construct a SHA — read it.** A short SHA is not a prefix you can
complete. Passing a fabricated 40-char SHA to a pinned merge makes it report
`HEAD_MOVED`, which is a *lie*: the head never moved, and you will go hunting a
concurrent writer that does not exist. Read it at the moment of use —
`gh pr view <n> --json headRefOid -q .headRefOid`, or `git rev-parse HEAD` —
and pass the variable. `--oneline` output is for humans, never an input. When a
pinned tool reports HEAD_MOVED, diff the two values character by character
first: a shared prefix with a divergent tail is bad input, not a race.

**Provider billing dies without warning, and `detect_reviewers.sh` cannot see
it.** Detection probes for a key, not a balance. Mid-drain the Moonshot account
was suspended for insufficient balance (killing the `kimi` BASELINE plus
`kimi27`/`kimi3`) and the OpenRouter fallback then failed too on exhausted
credits — which takes the entire OpenRouter pool with it. Two providers left.
The tells are `<slug>.fallback.warning` and `<slug>.primary-failed.*` in the run
dir, and `failure_kind: "provider_billing"`. When it happens: keep going if the
surviving seats genuinely cover the diff, but **say the round was degraded in
the stamp** — never let a 2-of-4 round read as a full fleet — and surface the
billing failure to the user, because it blocks every future round, not just
this one.

**Flat-rate plans have usage windows, and a drain can burn through one.** On
2026-09-24, four review rounds of 200-300 KB each within about ninety minutes
exhausted the Z.ai GLM Coding plan's 5-hour window (`Usage limit reached for 5
hour`, `failure_kind: provider_error`). The shared agy quota was already gone, so
the last two rounds ran on codex alone. A single-reviewer round is still worth
posting, since it is the record, but say so in the stamp. Do not treat it as
clearance on a data-path PR. Hand those back for a full-fleet pass rather than
fixing on one opinion.

**A bare worktree has no `node_modules`, so the git hooks abort and you will
reach for `--no-verify`.** That removes the check, not the requirement. Both CI
round-trips in the 08-29 drain came from this: prettier flagged files the
pre-commit hook would have formatted, and a required interface field was missing
from web test mocks the pre-push suite would have caught. Before committing in a
worktree, run the repo's own formatter and the suites that actually cover your
edit — including the app you did NOT edit if it mocks what you changed.

**A CI red that fails in seconds at a POLICY step is not infra and not code.**
`Refuse hosted pipeline for benched agent PRs` fails in ~5s with every later
step skipped, and reads exactly like a checkout death. It means an agent PR
touches CI-privileged paths without the approval label. **Never apply that label
yourself** — the gate exists so a human reads a privileged diff, and an agent
self-approving to unblock itself defeats the control it encodes. Recovery needs
a NEW event after labeling (`git commit --allow-empty`); a plain re-run replays
the frozen payload and cannot see the label. Read the failing STEP NAME before
the duration, and the duration before the logs.

**When a PR waits on an approval label, read the gate's rules before handing off.**
Three checks, from a drain on 2026-12-15 where one PR waited on a label:
1. The label exists (`gh label list`). A gate can ship before anyone creates its label,
   and then the person you asked has nothing to apply.
2. What the label covers. Some gates approve one head, so a label added before
   `gh pr update-branch` is void. Update the branch first, read the gated diff at the
   new head, then label.
3. Who may apply it: some gates refuse the PR's author or a bot. You apply it only when
   the user tells you to in chat for this PR, and a PR comment says so. Post that comment
   after reading the label back, not before.

**Typecheck with every tsconfig the verify script uses, not only the build one.**
In kindred-mama-ai the evals and tests are covered by `functions-core/tsconfig.test.json`
alone. On #5323 (2026-12-24) the build config was clean and a homelab verify then
failed on one `role: string`. `grep tsc7 .claude/verify.sh` lists them.

**A test that fails only in pre-push, never on the homelab box, may be a difference
between the two checkouts.** The worktree bootstrap clones `ci/node_modules`; the
homelab copy has only tracked files. On #5323 two `ci/__tests__` files started a nested
vitest that found `ci/`'s lockfile and deleted the outer run's module cache
(`ENOTEMPTY`). The first fix cost a verify and a push because the second file had the
same bug. When a failure comes from something shared (a cache, a port, a fixed path),
find every test that touches it and probe each one before pushing again.

**Run the repo's security scanner on the files you changed before pushing a fix,
test fixtures included.** A `<script>` literal in a test file cost a full CI cycle.

**Verify once, after the review settles, when findings are likely.** A homelab
verify takes about ten minutes and covers one exact commit. On kindred-mama-ai #5129
(2026-12-12) three verifies ran for one push, because each started beside a review
pass that then changed the commit. For a hook, gate or CI PR, where a clean first pass
is rare, run the covering test files locally during the fix rounds and start the full
verify only when a pass comes back clean. Never kill a superseded remote verify to
save time: the container keeps running on the box, and the next one overlaps it.

**A gate that tests the working copy is asked, round after round, how the working
copy can differ from the pushed commit.** #5129's pre-push check drew that question
seven times: uncommitted edits, untracked files, assume-unchanged and skip-worktree
flags, HEAD moving during earlier stages, an input outside the scanned directory,
edits made while the test ran, an ignored local file. Each was real. List the
members of the class yourself before the first review (index flags, HEAD, ignore
rules, every file the test opens, the window while it runs), or decide up front to
test an isolated checkout of the commit. This is the "fixing one bound" rule above,
applied to hooks.

**Split the gate out of a content PR when the gate is what keeps drawing findings.**
#5026 (a generated document plus the hook that checks it) went eleven passes, nearly
all on the hook. Split into the document (merged the same day) and #5129 (the hook),
the content stopped waiting on the gate. Ask the owner before splitting someone's PR.

**A generated-file gate goes red under an open PR when the base changes its inputs.**
CI tests the merge ref, so the red needs a base merge plus regeneration; a verify of
the pre-merge commit proves nothing about it. After `gh pr update-branch`, when the
base touched the PR's own files, `git patch-id --stable` of the PR diff before and
after is a cheap extra proof beside the merge-tree check. A local `git merge` in a
kindred-mama-ai worktree also runs the post-merge hook's full test run on the Mac;
prefer `update-branch`.

**A background chain must gate its push on the verify EXIT STATUS.** `pnpm verify |
tail | grep passed` keeps going when verify fails — one chain pushed an unverified
head on 2026-09-03 (the rerun was green, by luck). Capture `vrc=$?` from the verify
itself and `exit 1` before the push. In the same family: a wait loop of the shape
`until ! pgrep -f 'pnpm verify'` matches its OWN command line and never exits — the
chain sat wedged for 20 minutes. Wait on a lock or a file, not on a process-name grep.

**A poll loop that hides its errors looks like waiting.** `x=$(gh api ... 2>/dev/null) ||
{ sleep 10; continue; }` with a mistake in its `--jq` filter fails on every pass and
prints nothing. On 2026-12-25 one did that for two minutes while the job it was meant to
restart ran on. Keep the error text, stop after a few failed reads in a row, and run the
loop once against a finished run before you rely on it.

**The merge-gate hook inspects your COMMAND TEXT before it runs.** A PreToolUse hook
rejects any Bash call containing `gh pr merge N` while the newest review record for N
is stale — and it evaluates the whole command string BEFORE any of it executes. So
"post the record, then merge" in ONE Bash call is refused every time: the record that
would have made it current has not been posted yet when the hook looks. Post in one
call, merge in the next. Same family: the shared main checkout blocks any command text
containing `git merge`, `git merge-tree` or `git merge-base` even behind a `cd` — run
those as `git -C <your-worktree> …`. The hook also needs a literal repository: `gh pr merge N -R
$R` is refused, `gh pr merge N -R owner/name` is not (2026-12-24).

**The author can merge a PR out from under your fix.** #3687 merged (by Gabriel, at the
reviewed head) while its pass-2 fixes were being written on its branch. The push then
landed on a branch whose PR was closed, and a `cherry-pick` onto develop from that
branch produced NOTHING — silently, because the branch was behind develop and the
pick resolved to an empty commit. Before pushing a fix, re-read `gh pr view N --json
state`; if MERGED, branch from `origin/develop`, apply the change as a `git diff
<old> <new> -- <paths> | git apply` (not a cherry-pick of a commit whose parent is
stale), and open a follow-up PR that says `Refs #N` and why. Check the remote ref
after every push (`git ls-remote`) — a pre-push hook refusal prints in the same
place as success.

**`GOOGLE_APPLICATION_CREDENTIALS` pins a service account over the user's ADC.** A
`tofu init` 403 naming `claude-dev-automation@…` on a bucket the user can read is that
env var, not a missing login. `env -u GOOGLE_APPLICATION_CREDENTIALS tofu …` uses the
`authorized_user` ADC file; check `${GOOGLE_APPLICATION_CREDENTIALS:-unset}` before
asking anyone to log in. And when a plan is supposed to be "just one output", read
the `Plan: N to add` line before applying — the bootstrap plan carried a WIF provider
develop had declared but never applied, and that needed its own approval.

**`${var:-default}` is not "default when unset".** It also fires on an explicitly EMPTY
value, so a test that sets `AGENT_AUTHORS=""` to mean "no agent authors" silently got
the default back. `${var-default}` is the unset-only form. The pre-push suite caught
it; the first push did not reach the remote.

## Pipelining (depth 2, no deeper)

**Pass N of a review round reviews the delta since the last reviewed head — unless you
merged develop in between.** Then the merge-base of the old head and the new fix is the
old head, and the diff carries every develop commit: on 2026-09-03 a pass-4 round
shipped 7,688 lines to kimi (50-minute budget) and gemini-pro reviewed develop's
contrast test instead of the fix. Use the MERGE COMMIT as `--base`, and read
`size_lines` from `worktree.sh` before dispatching — a pass-N diff an order of
magnitude larger than the fix commit is a wrong base, and the round should be killed,
not read.

**Measured 2026-09-03:** review rounds were the drum-beat again — ~10 minutes each,
eight rounds on each of two PRs, while 33 heavy runners sat idle. OpenRouter credits
were exhausted from the first round, so every rotation seat failed with
`provider_billing` and rounds ran on codex, kimi and the Gemini laps (2-3 seats). Say
the seat count in every stamp; a two-seat round is not a fleet.

Whichever of CI and the review round is currently waiting is your dead time — fill it
with the other lane's work on the next PR. Mechanical work (a conflict rebase, a
stale-base develop merge) slots into review waits especially well — it needs neither
lock. Do NOT go depth 3: a third lane just queues behind the locks and burns quota.

**MEASURE the drum-beat before assuming it.** Which lane gates throughput is a property
of the fleet that night, not a constant, and guessing wrong wastes the whole drain's
pipelining. Two commands settle it:

    gh api orgs/<org>/actions/runners --jq '.runners[] | "\(.name) busy=\(.busy) [\([.labels[].name]|join(","))]"'
    gh run list --limit 30 --json status,name -q '[.[]|select(.status=="queued" or .status=="in_progress")]|length'

If the heavy/required-check label resolves to ONE non-busy-capable runner, CI is the
drum-beat and no amount of review pipelining helps — run reviews far ahead instead, so a
freed CI slot always meets an already-stamped PR. (2026-08-16: a 12-PR drain assumed
reviews were the constraint because "PRs that sat open arrive green". All 12 arrived with
`cross-review/current` RED, and once stamped, throughput was ~1 PR/hour behind a single
`heavy`-labeled runner doing 56-minute Dagger runs — one PR waited 76 min for a slot.)

**The drum-beat can become YOU.** Measured on 2026-08-29: review currency
gated the first half exactly as the dry-run predicted, with 30+ runners idle
and CI hidden inside review waits. The second half was gated by self-inflicted
CI round-trips — two full ~8-minute Dagger cycles burned on a prettier failure
and a stale test mock, both of which the git hooks I bypassed would have
caught. A round-trip you cause costs the same wall-clock as one you wait for,
and unlike a queued runner it does not clear on its own. Budget the formatter
and the covering suites into the fix step, not into CI.

- Merges stay strictly serial and in checklist order.
- **Overlapping-surface PRs stay serial relative to each other**: before pipelining N+1,
  check `gh pr view --json files` overlap with N. If they touch the same files, hold N+1
  until N merges (its review would be against a base about to move).
- An issue-drain driver on the same repo merges on its own schedule, and under
  `strict: true` each of its merges puts your PR BEHIND (#5323 fell behind twice on
  2026-12-24). Your waiter must exit on BEHIND, not only on pass or fail.
- When N merges, the base advances under N+1. Don't auto-rebase; re-check before
  finalizing: if a reviewer flags a "deletion you didn't make", suspect stale base, not
  your diff — and check overlap with the PR you just merged before trusting any finding
  about a file both touch.
- **Diff against the MERGE-BASE, never two-dot `git diff origin/<base>`.** A branch a few
  commits behind shows the base's own advances as deletions in your PR. Observed at 84
  files / 5028 deletions where the true diff was 19 files / 1979 insertions / 0
  deletions. Confirm with `git merge-tree --write-tree` before believing a revert
  finding, and dispatch reviewers against the merge-base so the fleet can't repeat it.

## Safety invariants (each one paid for by a real incident)

1. **No git mutation in the user's main checkout, ever.** All branch work happens in
   dedicated worktrees. Shared checkouts get their HEAD moved by concurrent sessions;
   commits land on the wrong branch and force-pushes can drop other people's work.
   **A worktree you did not create is presumed CONTESTED.** Finding one already checked
   out at the PR's head SHA is not luck — it usually means another session is mid-task in
   it. Before adopting any worktree, probe it: `git status --porcelain` (dirty?), mtime of
   the dirty files (written in the last minutes?), `git rev-list --count origin/<br>..HEAD`
   (unpushed commits?). Every fixer's step 0 must re-assert HEAD == expected SHA and a
   clean tree, and ABORT rather than edit. Re-verify each PR's `headRefOid` against GitHub
   every iteration; never trust a local SHA you read earlier.
   (2026-08-16: 8 concurrent sessions in one repo; 11 of 12 worktrees were already
   checked out at the right SHAs, one was being written 6 seconds before the fixer looked,
   and 3 PR heads moved mid-drain. The step-0 check is the only thing that prevented a
   race.)
1b. **Create every worktree with `--detach <sha>`, never by branch name.** A local
   branch sharing the PR's name can be stale — `git worktree add <wt> <branch>`
   then checks out that stale ref, and step 0's SHA assertion reports a MISMATCH
   that reads exactly like "the head moved under me". On 2026-09-19 a local
   `worktree-worktree-issue-212-pdf-inspector` sat 3 commits behind the PR head
   and nearly sent the drain hunting a concurrent writer that did not exist. The
   PR's `headRefOid` is the only ref that means anything; `git fetch` then
   `git worktree add --detach <that sha>`. When a SHA assertion fails, check
   whether the LOCAL ref is stale before concluding anything about the remote.

2. **Force-pushes use `--force-with-lease=<branch>:<expected-sha>`**, and before any
   force-push, diff the old and new commit lists (`git log --oneline old..new` + patch-id
   compare). A replay that emits fewer commits than it consumed dropped work — the lease
   will NOT catch that. If a force-push would drop commits: STOP, tag the old head
   (`git tag salvage/...`), and hand it to the user.
3. **Never claim green against a stale SHA.** Every check result, every merge, every
   "done" is verified against the current `headRefOid` at that moment.
   **And never hand-type a SHA.** Twice in one drain (2026-08-19) a stamp was posted
   against a 40-char SHA whose tail the orchestrator had confabulated from a 9-char
   display prefix — the currency gate caught both as impossible self-mismatches
   ("reviewed X, head is X"). A SHA in a command must be pasted from a tool result in
   the same turn (`headRefOid`, `context.json`, `git rev-parse`), never recalled.
3b. **A live-agent PR is contested until its authoring session is dead — and maybe
   after.** Jules' CI Fixer blind-reverted a review fix ("trigger CI") when its PR
   went red, and pushed the same re-add AGAIN after its session was archived. Rule:
   archive the session BEFORE the first fix push; if the head still moves under you
   after that, do not loop — either accept the bot's head when the delta is trivial
   and fully read (re-stamp it, let the SHA-pinned merge race the bot), or block the
   PR for a human. Two pushes by you against the same bot = you are the loop.
   **Archive through the API, not the browser:** `POST
   https://jules.googleapis.com/v1alpha/sessions/<id>:archive` with an empty `{}` body
   and header `X-Goog-Api-Key`. The id is the number in the PR body's
   `jules.google.com/task/<id>` link. Judge the result by `GET .../sessions/<id>`
   returning `"archived": true`, never by the status code. The key's location is in
   memory (`jules_agent_tiers_and_api`). On 2026-10-03 the drain clicked through the
   web UI because that memory had no index line, and the user asked why.
3c. **cwd does not survive between orchestrator tool calls.** A `cd <worktree>` in
   one Bash call is gone in the next; one drain contaminated the main checkout with
   a `git checkout -- <file>` and verified claims against the wrong tree because of
   this. Every git/test command in worktree work carries `git -C <wt>` or an
   absolute path — a bare command that "should" run in the worktree is a bug.
4. **No bare `git stash`** — the stash stack is repo-global across worktrees; concurrent
   bare pops swap contents between tasks. Use a WIP commit, or `stash push -m <tag>` and
   apply by SHA.
5. **A failure in a file your PR doesn't touch = stale base. Merge the base branch in;
   do not debug the file.** This is the single most valuable diagnostic in the skill: in
   the live drain it appeared three times (two racing merge-ref type errors, one phantom
   prettier failure that stalled two automated takeover attempts for 90 minutes and fell
   in 10 once recognized). Two PRs that each passed CI can break the base once both land.
   Fix in-branch with a base-branch merge and a clearly-labeled commit. Track
   same-check-twice fairly: the first failure was the base's, so a second, different
   failure is attempt one for the PR itself — say so explicitly in the log.
   The stale base can be CI's own, not the branch's. kindred-mama-ai's skipped-test
   ratchet diffs `refs/pull/N/merge` against the event's `base.sha`. Once develop moves
   past the PR's last push, it lists OTHER PRs' test files as "changed" and fails with
   `/baseline/test-results.json contains no test results (0 assertions)`. That message
   names no file at all, so read the step's "changed test files:" line. Pushing a
   develop merge resets `base.sha` and clears it (#4297, 2026-10-03).

6. **A merge watcher gates on EVERY check, not only `--required`.** In a repo with no
   required checks, `gh pr checks --required --watch` returns at once with nothing to
   wait on, and "nothing failed" reads as green. nem-workspace-mcp #5 merged on
   2026-11-08 while both CodeQL jobs were still running, and CodeQL then went red on
   the base. Wait until no check is PENDING, QUEUED or IN_PROGRESS, then require every
   check to be SUCCESS, SKIPPED or NEUTRAL, with zero unresolved threads. The same
   watcher caught a late codex thread on nem-app #83, which is the point.
7. **Pass the review base as `origin/<base>`, never the bare branch name.** The
   reviewer worktree resolves a bare `main` against the LOCAL branch, which can be
   commits behind. One round on 2026-11-08 sent reviewers a 12-file diff for a 3-file PR.
   Before trusting a round, compare its `size_files` with
   `gh pr diff <n> --name-only | wc -l`, and kill the round if they differ.
8. **A destructive script verified only in `--dry-run` is unverified.** A GC script
   whose dry runs passed on both boxes would have aborted every real run: under
   `set -e`, `tag="$([[ $DRY_RUN == 1 ]] && echo x)"` exits 1 when the test is false
   (nem-runner-bootstrap #190, 2026-11-08). Require a real-mode test against stubbed
   commands that record their calls, and assert the destructive calls are reached. Also
   check that config files cannot override an explicit `--dry-run` (the next review
   round found exactly that).

## Wake discipline (event-driven, not polling)

- `poll-ci.sh` background tasks are the primary wake signal for CI.
- Station agents message the orchestrator on completion (SendMessage) — no polling them.
- Keep a long fallback heartbeat (20-30 min) armed via ScheduleWakeup if running inside a
  /loop; its only job is surviving a hung poller. Re-arm it EVERY turn, and never claim a
  heartbeat is armed without checking its scheduled time is actually in the future — a
  lapsed wakeup that you believe is armed leaves the loop with no fallback at all (this
  happened once in the live drain; the user caught it, not the process).
- **A sleeping Mac stops every watcher, and nothing says so.** On 2026-12-25 a 60-second
  wait took 17 minutes: the Mac was plugged in and fully charged, and it went to sleep after
  one idle minute. A gap between two timestamps is the tell, and
  `pmset -g log | grep 'Entering Sleep'` confirms it. Start watchers with
  `caffeinate -s -i <command>`, or attach it to a running one with
  `caffeinate -s -i -w <pid>`. Either way it ends when the watcher does. `-i` alone is not
  enough: the Mac slept five more times that morning with it running. `-s` only works on
  power, not on battery.
- A poller that exits on "runner lost communication with the server" is an infra death,
  not a code failure — Dagger Check may have already passed. Rerun the failed job once,
  relaunch the poller on the same SHA, and note which step the runner died in (a new
  resource-heavy step can be what killed the box).
  If the job dies after the same number of minutes each time, its host stopped it. A
  sandbox dispatcher can cap a container's age below the job's `timeout-minutes`. On
  2026-12-25 one stopped any PR job that reached 20 minutes, and GitHub showed only "lost
  communication with the server". Rerun it when the box is quieter. Raising
  `timeout-minutes` changes nothing. The cap counts the container's age, idle time included,
  so a short job can be stopped too. Its later steps then show as failed because checkout
  never finished, which reads like a broken rule (kindred-mama-ai #5425, PR Guards).

  If a job keeps running into its own time limit, list the last 30 runs of that workflow
  with the runner each one landed on, before you read the diff. On 2026-12-25 one PR's
  Semgrep run was cancelled twice at 15 minutes. On one host all 20 finished scans had
  passed in 74 to 132 seconds; on the other, 8 of 15 had hit the limit. The same commit
  scanned in 21 seconds on the Mac. Restart the run until it lands on the healthy host.
- **Arm a poller only once the rerun is visible.** `gh run rerun --failed` returns before
  the new attempt registers. A poller started in that window reads the old `failure`
  conclusion at the same SHA and exits `TERMINAL_FAIL` on its first poll (#4222,
  2026-10-03). Wait until `gh run view <id> --json status` reads `queued` or
  `in_progress` before arming. A poller that dies on POLL 1 right after a rerun read the
  old result, so don't conclude CI failed again from it.
- **A station agent that stalls twice on the same task gets taken over inline.** On the
  first stall (stream watchdog, no progress), snapshot the worktree state (`git status
  --porcelain`, HEAD SHA, held locks) and resume the agent WITH that snapshot so it
  can't re-do or double-apply work. On the second stall, stop resuming: do the task
  inline — the third resume costs more wall-clock than the fix itself, and the recorded
  worktree state makes an inline takeover safe. (2026-08-20: fixer stalled 3× on one
  PR; the inline takeover shipped in ~25 min while three resume cycles had burned ~35.)

## Write-back (mandatory per iteration — an untracked iteration is a lost one)

- **Merged**: tick the PR's line in the checklist issue (`- [ ]` → `- [x]`), append a
  `MERGED` event. Nothing else changes in the issue.
- **Blocked**: create a `pr-drain`-labeled issue (what was tried, exact failing check +
  SHA, smallest next action), append ` — blocked by #<new>` to the PR's line, label the
  PR `needs-human`, append a `BLOCKED` event. When the blocker is an already-open PR or
  issue, reference that instead of filing a redundant one.
- Working notes → PR comments.

**A blocked line has no wake signal, so a resume starts by re-probing every blocker.**
#3983 was blocked on a human applying `agent-ci-approved`. The human applied it and
Dagger went green on 2026-09-20 at 14:12, then the PR sat mergeable for 3.6 days
because nothing watches for a label. On resume, before touching any unticked
unblocked line, re-read each BLOCKED line's PR (`labels`, `mergeStateStatus`, required
checks and review currency at the current head). The human may have acted days ago.
When you block a PR on a human action, the PR comment should also say that the drain
will not notice the action by itself.

**Gates that read comments usually anchor on the comment's FIRST line.**
kindred-mama-ai's `cross-review-currency.sh` matches `^Cross-review exemption:` against
the whole comment body. A comment that starts with context and puts the exemption line
further down is silently ignored, and the gate keeps asking for re-affirmation (#4211,
2026-10-03). Post each gate-readable line as its own comment, starting with the marker,
and put the context in a separate comment.

**Editing the checklist body is a read-modify-write on a document another session may
be editing too, and the race's failure mode is a blank issue, not a conflict.** On
2026-09-04 a tick script asserted its line was still unticked (a peer had ticked it 13
seconds earlier), the `$(...)` assignment came back empty, `set -e` did not fire, and
`gh issue edit --body "$new"` replaced an 11 KB body with nothing. Write the new body
to a file, `test -s` it and check its line count against the original, then pass
`--body-file`. Never tick a line another session owns; tell them and wait. If a body
is ever blank, GraphQL `userContentEdits(first:N).nodes[].diff` holds the last good
version (`first` is newest; `last` is the OLDEST edits).

**Check every queued PR for an EMPTY diff before reviewing it, and defuse its auto-close
reference.** `gh pr view <n> --json changedFiles,additions,deletions` plus a tree
comparison (`git rev-parse <sha>^{tree}` vs `<sha>^^{tree}` — identical trees prove an
empty commit) settles it in one call. An agent-authored PR can claim implemented work,
green tests, and `Closes #N` while containing zero commits of content; its checks all pass
*vacuously* because every one is exercising the base branch. Merging it closes a live
requirement and delivers nothing, and the next person finds a closed issue and assumes the
work is done.

Do not merge it, and do not silently close it either — closing someone's PR is the user's
call. Instead: rewrite the body's closing keyword to a plain reference (`Closes #N` →
`Refs #N`), label `needs-human`, annotate the checklist line, and surface it. **Sweep the
whole queue for closing keywords once, up front** — one `gh pr view --json body` per PR.
And when you write the explanatory note, do not restate the literal keyword in it: writing
"the original `Closes #N` was changed" re-arms the parser you just disarmed. Grep the
final body to confirm zero closing keywords remain rather than trusting the edit.
**Check first whether the repo re-arms the keyword itself.** kindred-mama-ai's
`pr-issue-autoclose` workflow prepends `Closes #N` to any `agent/issue-<N>-*` PR, taking
N from the branch name, and your body edit is the event that triggers it. The keyword is
back seconds later, after your grep has passed. There, the defusal is not merging: label
`needs-human` and say in the PR comment that a merge closes #N (#3998, 2026-09-24).

**The same up-front sweep catches the opposite case: a NET-DESTRUCTIVE diff.** Jules'
#3984 (`+632/−9778`, 130 files) claimed to "extract" a primitive. Its branch deleted
tests, docs and 250 lines of `dagger.yml` that had landed on develop through the
stacked PR #3982 while #3984 was open. A PR whose deletions dwarf its additions, and
which does not say it removes anything, gets one check before any review:
`git ls-tree --name-only <merge-base> <paths>` against `<head>` and `origin/<base>`.
Files present at the merge-base and on the base but missing at the head mean merging
reverts landed work. Block it the same way as an empty diff (`needs-human`, a PR
comment with the evidence, never a silent close). Its red CI is a symptom here. Do
not start a fix loop on it.

**And a CLAIM/DIFF MISMATCH: the body describes work the diff does not contain.** On
2026-09-24 four of ten queued agent PRs did less than they said:
- #3998 described edits to `agentReason.ts`, `utils.ts` and `promptBuilder.ts` and
  contained only test-mock changes.
- #3997 was "calibrated rubric scores", which its issue defines as a Jev swap, and
  delivered prompt anchor text.
- #3989 and #3996 shipped features that could not run: flags that were never
  registered, and lookups by hashed ids.

All four had green CI, and two carried CLEAN review stamps. A diff can be fine on
its own terms and still not be the PR. Two cheap checks before any review:
1. Diff the file paths the body names against `gh pr view <n> --json files`. A named
   file missing from the diff is a stop.
2. Read the linked issue's acceptance criteria against the diff. On
   `agent/issue-<N>-*` branches a merge closes #N no matter what the body says,
   because the repo re-arms the keyword. So whether the PR delivers #N is a merge
   question, not a review nicety.

## Stop conditions (comment the reason on the checklist issue, then stop)

- 3 consecutive iterations with no merge.
- Any force-push that would drop commits.
- CI red on 3+ different PRs → infra problem, not code.
- Same PR fails the same check twice (honoring invariant 5's attribution rule).
- **A round's P1s are mirror images of P1s you applied earlier on the same PR** — the
  defect class is open-ended (regex over English noun phrases, idioms, speech frames)
  and another list will not close it. Post the residual list on the PR with a
  structural recommendation and hand off. Declare the hand-off pass number in advance
  and HOLD it: on 2026-09-03 the drain declared pass 6 for #3362 and ran to pass 8,
  each round's fixes seeding the next round's findings. Contrast #3734 the same day,
  where each of eight rounds closed a real structural gap in an AST walker and the
  eighth came back clean — same round count, opposite signal; the test is whether the
  fixes are inversions of each other, not how many rounds there were.
- All lines ticked or blocker-linked → run the retrospective (below), THEN close the
  issue with a summary and notify the user.

## Retrospective (mandatory close-gate — this is how the skill self-improves)

A drain is not finished when the last PR merges; it is finished when its lessons are
extracted. Before closing the checklist issue:

1. Run `scripts/retro.sh` — it computes the drain's numbers (per-PR wall time, merged vs
   blocked, P0/P1 applied/refuted with the refutation evidence) and prints five
   questions: bottleneck reality-check, new failure classes, false-P0 patterns,
   distillation (which rule did NO work — three idle drains → cut it), and a regression
   re-run of the dry-run evals after any SKILL.md edit.
2. Answer them by DOING: edit SKILL.md where reality diverged from it, write one memory
   file per new failure class, file issues for anything bigger. An unanswered retro
   question is a lesson the next drain pays for again.
3. `scripts/retro.sh --mark-done` — only after the edits are made or queued. Closing the
   checklist issue without the `retro-done` stamp is a protocol violation; if you notice
   it missing at close time, the retro was skipped — go back.

The retro exists because the improvement loop ran exactly once by luck (a user asked
"reflect on the results") before it was made structural. Data the drain already writes
(events.jsonl, claims.jsonl) makes it nearly free; the only real cost is honesty.

## Dry-run mode

With `PR_DRAIN_DRY_RUN=1`: all reads run normally (issue body, PR state, check runs,
diffs); every GITHUB mutation (push, merge, issue edit, comment, label, review dispatch,
**run cancel**) is printed as `DRY-RUN: would <command>` instead of executed. Local state still writes:
the event log and claims ledger are the dry-run's own deliverables, not mutations. The deliverable is a per-PR
plan: current state, what step it's at, what would happen next, and expected wall time.
`poll-ci.sh` honors the same variable (reports instead of merging).
