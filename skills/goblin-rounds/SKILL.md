---
name: goblin-rounds
description: Run Merge Goblin review rounds on a pull request until it is clean and mergeable, on the user's always-on conductor box, never on their laptop. Use when the user says "goblin rounds", "run goblins", "get goblins to review", "goblin it", "review until clean", or asks to get a PR merge-ready. If they also say to merge ("then merge", "continue to merge", "merge when clean"), the rounds end with a merge.
---

# Goblin rounds

Goblins review a PR with Cursor or GPT models, a model from a different family fixes
what they find, and they review again, until the PR is clean and mergeable. All of it
runs on a conductor box. The laptop only hands the PR over.

There can be up to three conductor boxes, tried in this order: an optional preferred
one that is fast but not always on, the main always-on box (since Dec 2026 a 16-thread,
24 GB desktop), and an always-on fallback (a small 2-CPU server). Prefer the big boxes:
on the 2-CPU server a PR's rounds took a median 47 minutes (Dec 2026), and its link
asked for approval mid-run.

**Where am I?** Follow **B** (conduct) when any of these is true, otherwise **A**:
- the task you were given says to use this skill as the conductor (section B), which is
  how every hand-off from **A** reads;
- `~/.goblin/server` exists on this machine;
- this machine's `hostname` matches, ignoring case, an entry of
  `goblin config get .rounds.conductorHosts`.

A box with none of these hands the PR over instead, even when it has `goblin`
installed.

The hand-off settings are local, never in this file:
`goblin config get .rounds.handoff` → `{preferEnvironmentId, environmentId,
fallbackEnvironmentId, project, provider, providerByOwner, model, effort,
fallbackProvider}`. If all three environment ids are empty, tell the user to set them
(`goblin config edit`) and stop.

## A. Hand the PR to a conductor box

1. **Find the PR.** The one the user named, or the current branch's
   (`gh pr view --json url,number,headRefName`). No PR yet: open it first (normal
   rules: your own files only, a fresh branch from `origin/main`).
2. **Make sure the conductor sees the latest code.** Commit and push your own finished
   work on the PR branch. Uncommitted changes that aren't yours: stop and ask.
3. **Pick the mode from the user's words in this message.** `merge` only when they said
   to merge. Otherwise `ready`.
4. **Pick the box.** `t3_environment_links`, then take the first of
   `handoff.preferEnvironmentId`, `handoff.environmentId`, `handoff.fallbackEnvironmentId`
   that is set and listed `reachable` (the environment you are on has no link to check;
   it is reachable). If none is, tell the user no conductor box is on and stop. Say
   which box in the one-line reply, and say so when it is the fallback.
5. **Hand it over** with one `delegate_task` call:
   - `target`:
     - `environmentId`: the box from step 4
     - `projectId`: the project on that environment titled `handoff.project`
       (`t3_project_list` with that environmentId)
     - `providerInstanceId`: the `handoff.providerByOwner` entry whose key equals the
       repo owner ignoring case, when there is one (an org whose work must stay on its
       own account), else `handoff.provider`
     - `model`: `handoff.model`
     - `options`: `{effort: handoff.effort}`
   - `title`: `Goblins · <repo>#<n>`
   - `mode`: `async`
   - `runtimeMode`: `full-access` when the link's `access` is `full-access` (or the box
     is this one), so the conductor never stops to ask; leave it out otherwise
   - `task`: `Use the goblin-rounds skill as the conductor (section B). PR: <url>. Mode: <ready|merge>. Max rounds: 3.`

   If that provider is at its limit, use `handoff.fallbackProvider` instead, but never
   for an owner listed in `providerByOwner`: wait for its own account instead.
6. **Tell the user in one line** that the goblins have it, then stop:
   - Don't push to that branch while they work.
   - Don't watch the PR yourself.
7. **When the result arrives,** relay it as the conductor wrote it: the first line, then
   at most 6 bullets. In `merge` mode, once it says merged, remove your local worktree
   and branch for that PR. If there are uncommitted changes, stop and tell the
   user instead.

## B. Conduct the rounds (on the conductor box)

A verdict of CLEAN is a promise that every commit on the PR's head was reviewed and
nothing blocking is left. Never say it when that isn't true. Saying STOPPED with the
reason is always fine.

### Setup
- **Account pin, before anything touches the repo:** take the owner from the PR URL in
  the task. If `goblin config get .rounds.handoff.providerByOwner` has a key equal to it
  ignoring case, and you are not running on that provider, don't clone, check out or
  clean up. Hand the PR to that provider on this box (A, step 5, with this environment)
  and stop.
- `goblin cleanup` first. It removes the worktrees, branches and notes of PRs that are
  merged or closed, and keeps anything with uncommitted changes. Leftovers filled 18 GB
  of the disk by 2026-12-08.
- Work in `<rounds.workDir>/<owner>__<repo>-<n>` (default `~/goblins/work`):
  - clone once into `<rounds.workDir>/../repos/<owner>__<repo>`;
  - `git worktree add` the PR's head branch;
  - check it out with `gh pr checkout <n>` inside it.
- **On Windows** run `goblin` from Git Bash (`bash <install>/bin/goblin`). The Cursor
  CLI installs as `.cmd`/`.ps1` launchers that Git Bash can't call by name and that
  mangle long prompts, so `cursor-agent` must be a bash shim on `PATH` that runs the
  newest `versions/*/node.exe index.js` directly. Wrap repo test suites in the box's
  slot limiter if it has one (`heavy`).
- Refuse PRs the user didn't author, unless the task names that PR explicitly.
- **Author family:** read the PR's commit trailers (`gh pr view <n> --json commits`):
  - `Co-Authored-By: Claude…` → `claude`
  - Codex or GPT → `gpt`
  - Cursor → `cursor`
  - none → `unknown`
- Read the repo's AGENTS.md or CLAUDE.md once, and the PR description. You are the only
  one who knows the PR's intent, so you judge the findings against it.

### A round
1. **Review the commit that is on the branch now:**
   ```bash
   goblin round <owner/repo#n> --round <k> --expect-head "$(git -C <worktree> rev-parse HEAD)" \
     --avoid claude,<author family> --chain <order>
   ```
   - Round 1: `--chain codex,cursor`. Codex finds the most: 5.6 blocking findings a
     round against Cursor's 1.3 (Dec 2026), so it goes first and the fixes land together.
   - Round 2: `--chain cursor,codex`. Cursor checks the fixes, at half Codex's time.
   - Round 3: `--chain codex,cursor` if the fixes since round 1 were large or touched
     money, auth or data paths (one more Codex pass found real gaps there); otherwise
     `--chain cursor,codex`.

   It prints one JSON object. The fields you act on:
   - `clean`: no blocker or risk finding (`rounds.blockAt`). Conventions, nits and
     questions never block.
   - `head`: the commit it reviewed. The verdict covers that commit only.
   - `complete`: false when the reviewer had no checkout or the diff was cut short. Then
     the review saw part of the change, so it can't make the PR clean. Say so and stop.
   - `openThreads`: unresolved review threads on the PR (people's and bots'). Read them;
     they are findings too.
   - `findings`, `counts`, `reviewer`, `tried`, `tokens`, `durationSecs`.

   Exit codes:
   - 3: no reviewer outside those families was free. Retry once with only
     `--avoid claude`, and mention that the author's family reviewed. Exit 3 again:
     stop. Every reviewer is at its limit; report `tried`.
   - 4: past the cap of 3 rounds. Stop and report what's left. `--past-cap` is only for
     when the user asked for more rounds, or for the one check after a CI fix (Finish).
   - 1 with `error: "stale_head"`: GitHub doesn't show your last push yet, or someone
     else pushed. Look at `head`; if it isn't yours, stop and ask.
2. **Clean and complete?** Go to **Finish**.
3. **Triage.** For each finding at blocker or risk level, and each open thread:
   - Check it against the code and the PR's intent first.
   - Real: fix it in the PR's intended case. Prefer the fix that deletes or narrows code.
   - Not real, or not worth it: **decline it** with a one-line reason in your notes.
   - Conventions: fix only when trivial. Nits: never in the loop; list them at the end.
   - "Verify on a device" can't be done here. List it as a device check for the user.
4. **Fix.** Pick the fixer, never the reviewer's family:
   - **GPT reviewed:** you fix (Claude).
   - **Cursor's own model reviewed:** Codex fixes:
     ```bash
     goblin fix <worktree> --findings <round.json> --note "<what you declined and why; the PR's intent>"
     ```
     It runs `codex exec` with stdin closed and a 15-minute limit (exit 124 when it hits
     it), never commits, and prints `{changed, diffStat, message, timedOut}`. Don't call
     `codex exec` yourself: from a shell its stdin stays open and it waits on "Reading
     additional input from stdin" until the tool limit. If you must, add `< /dev/null`
     and `timeout 900`.
   - Then check the diff yourself. Codex doesn't load path-scoped rules on its own
     (e.g. a folder that bans an animation library), so look for rules next to the
     changed files and run that folder's guard tests.
5. **Check.** Run the repo's own quick checks for what changed:
   - Its AGENTS.md or CLAUDE.md says which (lint, typecheck, the tests for what you
     touched). Only the tests for what you touched: checks were the biggest share of
     round time (2.2 of 11 hours, Dec 2026).
   - Wrap every heavy command (test suite, typecheck, build) in the box's slot limiter
     when it has one: `heavy <command>`. The main box has 16 threads and 24 GB but is
     shared by other agents and limits heavy runs with `heavy`; never bypass it. On the
     2-CPU fallback server, one heavy command at a time. TypeScript on a big repo needs
     `NODE_OPTIONS=--max-old-space-size=6144`.
   - **Never pipe a check that gates a push.** `bun run check 2>&1 | tail -4 && git push`
     pushes on red, because the pipe's exit is `tail`'s. Do this instead:
     ```bash
     bun run check > /tmp/check.log 2>&1; rc=$?; tail -20 /tmp/check.log; [ "$rc" -eq 0 ] && git push
     ```
     or `set -o pipefail` first.
   - Never boot simulators or emulators. If a check needs a device, skip it and say so.
6. **Push.** Commit with a normal message (`Address goblin round <k>: …`, plus the
   attribution trailer), then `git push`. Never force-push. Never rebase. If the branch
   is behind and must catch up, merge `origin/<base>` (see Finish for whether you must).
7. Rename your thread `Goblins · <repo>#<n> · R<k>/3 · <what is left>`, then start the
   next round with `--round <k+1>`.

### Rules
- **At most 3 review rounds.** `goblin round` enforces it (exit 4).
- **The verdict is bound to a commit.** CLEAN needs a clean, complete round whose
  `head` is the PR's head when you finish. Two PRs were reported CLEAN in Dec 2026 with
  a commit pushed after the last review (a test fix, a round-3 fix). Any commit after
  the clean round needs another round, with one exception: a merge of the base branch
  that touched none of the PR's files
  (`git diff --name-only <clean head> HEAD` shares no file with `gh pr diff <n> --name-only`).
  Say so in the report when you use it.
- **No ping-pong:**
  - Keep a list of what you declined, with reasons.
  - If a later round raises a declined finding again with no new evidence, decline it
    again. Codex does this often. It doesn't block, but the verdict then says
    `CLEAN (<n> declined)` and the report lists each one, so the user can disagree.
  - If it comes back with new evidence, or two different reviewers both insist, stop
    and ask the user.
  - From round 2 on, a new blocker needs a realistic trigger. If it's contrived, treat
    it as a nit.
  - A reviewer that keeps arguing what a feature should *be* (naming, semantics, scope)
    is raising a product question. Stop and ask; don't redesign the PR.
- **Stop and ask the user when:**
  - a fix needs a product decision;
  - a fix would touch files outside the PR's purpose;
  - CI fails for reasons your changes didn't cause;
  - the branch conflicts and the right resolution isn't obvious;
  - someone else pushes to the branch mid-round.
- **Never** approve, never request changes, and never use `gh pr merge --admin`.

### Finish
1. **Wait for CI on the head you'll report:**
   ```bash
   goblin ci-wait <owner/repo#n> --head "$(git -C <worktree> rev-parse HEAD)"
   ```
   It ends on its own (30 minutes at most) and prints `{state, failed, pending, head}`:
   exit 0 green (or no checks), 1 red (`failed` names the checks), 124 out of time,
   2 GitHub didn't answer. Don't use `pr-wait`; it once sat until the tool limit.
   - Red CI caused by your changes: fix it, then run one more round on the new head
     (`--past-cap` if this is past round 3). A CI fix is a commit like any other.
   - Red for other reasons: stop and ask.
2. **Post one PR comment** (`gh pr comment`), headed `👺 Goblin rounds`, with:
   - the commit the verdict covers (short SHA);
   - rounds and reviewers (provider, model);
   - what was fixed, with commit links;
   - what was declined, and why;
   - leftover nits and device checks.

   This is the only thing the rounds post on GitHub.
3. **Mode `merge`:** merge only if the verdict is CLEAN on the current head, CI is green,
   the PR is mergeable, no review thread is open, and nothing waits on a required human
   review.
   - **Behind the base:** if the repo requires up-to-date branches, merge `origin/<base>`,
     push, and apply the verdict rule above. If it doesn't, being behind is fine when
     `git merge-tree --write-tree origin/<base> HEAD` succeeds and GitHub's
     `mergeStateStatus` is `CLEAN`.
   - **Merge queue** (the repo has one when `gh pr merge` says so, or when the base
     branch's rules list one): enqueue it,
     ```bash
     id=$(gh pr view <n> --repo <owner/repo> --json id -q .id)
     gh api graphql -f query='mutation($id:ID!){enqueuePullRequest(input:{pullRequestId:$id}){mergeQueueEntry{position}}}' -f id="$id"
     ```
     then poll `gh pr view <n> --json state,mergedAt` every 2 minutes, for 45 minutes
     at most. Report merged, or dequeued and why.
   - No queue: `gh pr merge <n> --repo <owner/repo> --merge`. If the repo doesn't allow
     merge commits, use `--squash`.
   - Otherwise report why it didn't merge.
   - After merging, run `goblin cleanup`.
4. **Mode `ready`:** report "ready to merge". Never merge.
5. **Final message:**
   - First line: `CLEAN · <repo>#<n> · <k> rounds · <sha7> · <ready|merged>`, with
     `CLEAN (<n> declined)` when declines remain, or
     `STOPPED · <repo>#<n> · <why>`.
   - Then at most 6 short bullets: what each round found and fixed, declined items,
     device checks, and anything the user must do.
   - Rename the thread to that first line.
