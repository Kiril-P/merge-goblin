---
name: goblin-rounds
description: Run Merge Goblin review rounds on a pull request until it is clean and mergeable, on the user's always-on review server, never on their laptop. Use when the user says "goblin rounds", "run goblins", "get goblins to review", "goblin it", "review until clean", or asks to get a PR merge-ready. If they also say to merge ("then merge", "continue to merge", "merge when clean"), the rounds end with a merge.
---

# Goblin rounds

Goblins review a PR with Cursor or GPT models, a model from a different family fixes
what they find, and they review again, until the PR is clean and mergeable. All of it
runs on the review server. The laptop only hands the PR over.

**Where am I?** If `~/.goblin/server` exists, you are the conductor on the server: follow
**B**. Anywhere else (the user's laptop, another box): follow **A**.

The hand-off settings are local, never in this file:
`goblin config get .rounds.handoff` → `{environmentId, project, provider, model, effort,
fallbackProvider}`. If `environmentId` is empty, tell the user to set it
(`goblin config edit`) and stop.

## A. Hand the PR to the server

1. **Find the PR.** The one the user named, or the current branch's
   (`gh pr view --json url,number,headRefName`). No PR yet: open it first (normal
   rules: your own files only, a fresh branch from `origin/main`).
2. **Make sure the server sees the latest code.** Commit and push your own finished
   work on the PR branch. Uncommitted changes that aren't yours: stop and ask.
3. **Pick the mode from the user's words in this message.** `merge` only when they said
   to merge. Otherwise `ready`.
4. **Hand it over** with one `delegate_task` call:
   - `target`:
     - `environmentId`: `handoff.environmentId`
     - `projectId`: the project on that environment titled `handoff.project`
       (`t3_project_list` with that environmentId)
     - `providerInstanceId`: `handoff.provider`
     - `model`: `handoff.model`
     - `options`: `{effort: handoff.effort}`
   - `title`: `Goblins · <repo>#<n>`
   - `mode`: `async`
   - `task`: `Use the goblin-rounds skill as the conductor (section B). PR: <url>. Mode: <ready|merge>. Max rounds: 3.`

   If that provider is at its limit, use `handoff.fallbackProvider` instead.
5. **Tell the user in one line** that the goblins have it, then stop:
   - Don't push to that branch while they work.
   - Don't watch the PR yourself.
6. **When the result arrives,** relay it as the conductor wrote it: the first line, then
   at most 6 bullets. In `merge` mode, once it says merged, remove your local worktree
   and branch for that PR. If there are uncommitted changes, stop and tell the
   user instead.

## B. Conduct the rounds (on the server)

### Setup
- Work in `~/goblins/work/<owner>__<repo>-<n>`:
  - clone once into `~/goblins/repos/<owner>__<repo>`;
  - `git worktree add` the PR's head branch;
  - check it out with `gh pr checkout <n>` inside it.
- Refuse PRs the user didn't author, unless the task names that PR explicitly.
- **Author family:** read the PR's commit trailers (`gh pr view <n> --json commits`):
  - `Co-Authored-By: Claude…` → `claude`
  - Codex or GPT → `gpt`
  - Cursor → `cursor`
  - none → `unknown`

### A round
1. **Review,** rotating reviewers so the rounds see a range of models:
   ```bash
   goblin round <owner/repo#n> --avoid claude,<author family> --chain <order>
   ```
   - Odd rounds: `--chain cursor,codex`.
   - Even rounds: `--chain codex,cursor`.

   It prints one JSON object (fields: `clean`, `reviewer`, `counts`, `findings`, `tried`):
   - Claude is always avoided, because you fix.
   - Exit 3 means no reviewer outside those families was free. Retry once with only
     `--avoid claude`, and mention that the author's family reviewed.
   - Exit 3 again: stop. Every reviewer is at its limit; report `tried`.
2. **Clean?** If `clean` is true, go to **Finish**.
3. **Pick the fixer,** never the reviewer's family:
   - **GPT reviewed:** you fix (Claude).
   - **Cursor's own model reviewed:** Codex fixes:
     ```bash
     codex exec -s workspace-write -C <worktree> "<findings JSON + the rules below>"
     ```
     The sandbox has no network, so you run the checks afterwards.
     Then you check its diff before committing.
4. **Fix.** For each finding at blocker or risk level:
   - Check it against the code first.
   - Real: fix it in the PR's intended case. Prefer the fix that deletes or narrows code.
   - Not real, or not worth it: **decline it** with a one-line reason in your notes.
   - Conventions: fix only when trivial. Nits: never in the loop; list them at the end.
5. **Check.** Run the repo's own quick checks:
   - Its AGENTS.md or CLAUDE.md says which (lint, typecheck, the tests for what you
     touched).
   - One heavy command at a time; the box has 2 CPUs.
   - Never boot simulators or emulators. If a check needs a device, skip it and say so.
6. **Push.** Commit with a normal message (`Address goblin round <k>: …`, plus the
   attribution trailer), then `git push`. Never force-push. Never rebase. If the branch
   is behind, merge `origin/<base>`.
7. Rename your thread `Goblins · <repo>#<n> · R<k>/3 · <what is left>`, then start the
   next round.

### Rules
- **At most 3 review rounds.** If round 3 still isn't clean, stop and report what's left.
- **Clean** means no blocker and no risk finding (`rounds.blockAt`).
- **No ping-pong:**
  - Keep a list of what you declined, with reasons.
  - If a later round raises a declined finding again with no new evidence, decline it
    again. That alone doesn't block "clean".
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
1. **Wait for CI** with one long command (it ends on its own):
   ```bash
   ~/.claude/skills/babysit-pr/scripts/pr-wait <n> --repo <owner/repo> --until green
   ```
   - Red CI caused by your changes: fix it. That doesn't use up a round.
2. **Post one PR comment** (`gh pr comment`), headed `👺 Goblin rounds`, with:
   - rounds and reviewers (provider, model);
   - what was fixed, with commit links;
   - what was declined, and why;
   - leftover nits.

   This is the only thing the rounds post on GitHub.
3. **Mode `merge`:** merge only if the latest round is clean, CI is green, the PR is
   mergeable, it isn't behind, and nothing waits on a required human review.
   - Use `gh pr merge <n> --repo <owner/repo> --merge`. If the repo doesn't allow merge
     commits, use `--squash`.
   - Otherwise report why it didn't merge.
   - After merging, remove the server worktree.
4. **Mode `ready`:** report "ready to merge". Never merge.
5. **Final message:**
   - First line: `CLEAN · <repo>#<n> · <k> rounds · <ready|merged>`, or
     `STOPPED · <repo>#<n> · <why>`.
   - Then at most 6 short bullets: what each round found and fixed, declined items,
     and anything the user must do.
   - Rename the thread to that first line.
