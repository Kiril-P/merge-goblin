#!/usr/bin/env bash
# goblin cleanup — the review server removes worktrees and branches of PRs that are done.

cleanup_env() {
  GOBLIN_HOME="$(mktemp -d)"; export GOBLIN_HOME
  export GOBLIN_APP="$ROOT"
  export GOBLIN_PATH_FIRST="$ROOT/tests/fixtures/cleanup/bin:$ROOT/tests/fixtures/bin"
  export CLEANUP_FAKE_LOG="$GOBLIN_HOME/gh.log"
  unset CLEANUP_FAKE_STATES
  echo '{"schemaVersion":2,"identity":{"githubLogin":"me"},"provider":"claude","setupComplete":true}' > "$GOBLIN_HOME/config.json"
  CLONE="$GOBLIN_HOME/repos/acme__widgets"; WORK="$GOBLIN_HOME/work"
  mkdir -p "$CLONE" "$WORK"
  git -C "$CLONE" init -q && echo a > "$CLONE/a.txt" && git -C "$CLONE" add . \
    && git -C "$CLONE" -c user.name=t -c user.email=t@t commit -qm init
  local n
  for n in 11 12 13 14; do
    git -C "$CLONE" worktree add -q -b "feat/pr-$n" "$WORK/acme__widgets-$n" 2>/dev/null
    mkdir -p "$WORK/notes-$n"; echo "notes" > "$WORK/notes-$n/round-1.md"
  done
  G="$ROOT/bin/goblin"
}
cleanup_env_done() { rm -rf "$GOBLIN_HOME"; unset GOBLIN_PATH_FIRST CLEANUP_FAKE_STATES CLEANUP_FAKE_LOG; }

test_cleanup_removes_only_what_is_done() {
  cleanup_env
  # 11 merged, 12 open, 13 closed but someone left an edit in it, 14 GitHub won't say
  export CLEANUP_FAKE_STATES="11=MERGED 12=OPEN 13=CLOSED"
  echo "half-done" >> "$WORK/acme__widgets-13/a.txt"
  local out; out="$("$G" cleanup --work "$WORK" 2>/dev/null)" || { echo "exit $?: $out"; return 1; }
  eq "true" "$(printf '%s' "$out" | jq -r .ok)" || return 1
  eq "acme__widgets-11" "$(printf '%s' "$out" | jq -r '[.removed[].name] | join(",")')" || { echo "$out"; return 1; }
  eq "feat/pr-11" "$(printf '%s' "$out" | jq -r '.removed[0].branch')" || return 1
  [ -e "$WORK/acme__widgets-11" ] && { echo "merged worktree still there"; return 1; }
  [ -e "$WORK/notes-11" ] && { echo "merged PR's notes still there"; return 1; }
  git -C "$CLONE" show-ref --verify --quiet refs/heads/feat/pr-11 && { echo "merged branch still there: $out"; git -C "$CLONE" worktree list; return 1; }
  git -C "$CLONE" worktree list | grep -q 'widgets-11' && { echo "clone still lists the worktree"; return 1; }
  # the rest stay, each with a reason
  local d; for d in 12 13 14; do
    [ -d "$WORK/acme__widgets-$d" ] || { echo "removed $d"; return 1; }
    [ -d "$WORK/notes-$d" ] || { echo "removed notes-$d"; return 1; }
  done
  git -C "$CLONE" show-ref --verify --quiet refs/heads/feat/pr-12 || { echo "deleted an open PR's branch"; return 1; }
  eq "PR is open" "$(printf '%s' "$out" | jq -r '.kept[] | select(.name == "acme__widgets-12") | .why')" || return 1
  printf '%s' "$out" | jq -r '.kept[] | select(.name == "acme__widgets-13") | .why' | grep -q 'uncommitted changes: a.txt' \
    || { echo "dirty worktree not named: $out"; return 1; }
  printf '%s' "$out" | jq -r '.kept[] | select(.name == "acme__widgets-14") | .why' | grep -q 'did not say' || return 1
  grep -q 'pr view 11 --repo acme/widgets --json state' "$CLEANUP_FAKE_LOG" || { cat "$CLEANUP_FAKE_LOG"; return 1; }
  cleanup_env_done
}

test_cleanup_dry_run_touches_nothing() {
  cleanup_env
  export CLEANUP_FAKE_STATES="11=MERGED 12=MERGED 13=MERGED 14=MERGED"
  local out; out="$("$G" cleanup --work "$WORK" --dry-run 2>/dev/null)" || return 1
  eq "true" "$(printf '%s' "$out" | jq -r .dryRun)" || return 1
  eq 4 "$(printf '%s' "$out" | jq '.removed | length')" || { echo "$out"; return 1; }
  local d; for d in 11 12 13 14; do
    [ -d "$WORK/acme__widgets-$d" ] && [ -d "$WORK/notes-$d" ] || { echo "dry run removed $d"; return 1; }
  done
  eq 4 "$(git -C "$CLONE" branch --list 'feat/pr-*' | wc -l | tr -d ' ')" || return 1
  cleanup_env_done
}

test_cleanup_force_takes_a_dirty_done_worktree() {
  cleanup_env
  export CLEANUP_FAKE_STATES="13=CLOSED"
  echo "half-done" >> "$WORK/acme__widgets-13/a.txt"
  "$G" cleanup --work "$WORK" --force >/dev/null 2>&1 || return 1
  [ -e "$WORK/acme__widgets-13" ] && { echo "--force kept a closed PR's worktree"; return 1; }
  git -C "$CLONE" show-ref --verify --quiet refs/heads/feat/pr-13 && { echo "branch kept: $out"; return 1; }
  [ -d "$WORK/acme__widgets-12" ] || { echo "--force removed a PR GitHub did not answer for"; return 1; }
  cleanup_env_done
}

test_cleanup_leaves_strangers_and_clears_dead_links() {
  cleanup_env
  export CLEANUP_FAKE_STATES="11=OPEN 12=OPEN 13=OPEN 14=OPEN"
  mkdir -p "$WORK/scratch" "$WORK/acme__widgets-old"
  # links need a filesystem that has them (not Git Bash without developer mode)
  local links=true
  { ln -s "$WORK/acme__widgets-12" "$WORK/paired-12" && ln -s "$WORK/gone" "$WORK/paired-99" \
      && [ -L "$WORK/paired-99" ]; } 2>/dev/null || { links=false; rm -rf "$WORK/paired-12" "$WORK/paired-99"; }
  local out; out="$("$G" cleanup --work "$WORK" 2>/dev/null)" || return 1
  [ -d "$WORK/scratch" ] && [ -d "$WORK/acme__widgets-old" ] || { echo "removed a folder that is not a PR worktree"; return 1; }
  if [ "$links" = true ]; then
    [ -L "$WORK/paired-12" ] || { echo "removed a live link"; return 1; }
    [ -L "$WORK/paired-99" ] && { echo "kept a dead link"; return 1; }
    eq "dangling link" "$(printf '%s' "$out" | jq -r '.removed[] | select(.name == "paired-99") | .state')" || { echo "$out"; return 1; }
  fi
  # nothing to do and no work folder are both fine
  "$G" cleanup --work "$GOBLIN_HOME/nowhere" >/dev/null 2>&1 || { echo "a missing work folder is an error"; return 1; }
  "$G" cleanup --bogus >/dev/null 2>&1; eq 2 "$?" || return 1
  cleanup_env_done
}
