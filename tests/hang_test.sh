#!/usr/bin/env bash
# goblin fix and goblin ci-wait — the two steps of a review-and-fix loop that used to hang.

fix_env() {
  GOBLIN_HOME="$(mktemp -d)"; export GOBLIN_HOME
  export GOBLIN_APP="$ROOT"
  export GOBLIN_PATH_FIRST="$ROOT/tests/fixtures/fix/bin:$ROOT/tests/fixtures/bin"
  unset CODEX_FAKE_ARGS_OUT CODEX_FAKE_PROMPT_OUT CODEX_FAKE_SLOW CODEX_FAKE_EDIT
  echo '{"schemaVersion":2,"identity":{"githubLogin":"me"},"provider":"codex","setupComplete":true}' > "$GOBLIN_HOME/config.json"
  WT="$GOBLIN_HOME/wt"; mkdir -p "$WT/src"
  git -C "$WT" init -q && echo "a" > "$WT/src/a.js" && git -C "$WT" add . \
    && git -C "$WT" -c user.name=t -c user.email=t@t commit -qm init
  printf '%s' '{"ok":true,"clean":false,"findings":[{"severity":"risk","title":"Unbounded retry","body":"This can retry forever.","path":"src/a.js","line":1}]}' \
    > "$GOBLIN_HOME/round.json"
  G="$ROOT/bin/goblin"
}
fix_env_done() { rm -rf "$GOBLIN_HOME"; unset GOBLIN_PATH_FIRST CI_FAKE_DIR CI_FAKE_HEADS; }

test_fix_never_waits_on_the_callers_stdin() {
  # On the server, `codex exec "<prompt>"` from an agent's shell sat on "Reading
  # additional input from stdin..." until the 10-minute tool limit: the shell's stdin
  # was a pipe nobody closed. Here the caller's stdin is exactly that.
  fix_env
  local fifo="$GOBLIN_HOME/stdin" out="$GOBLIN_HOME/out.json" holder fixer i=0
  mkfifo "$fifo" || return 1
  sleep 300 > "$fifo" & holder=$!
  "$G" fix "$WT" --findings "$GOBLIN_HOME/round.json" < "$fifo" > "$out" 2>/dev/null & fixer=$!
  while [ "$i" -lt 90 ] && kill -0 "$fixer" 2>/dev/null; do sleep 1; i=$((i + 1)); done
  if kill -0 "$fixer" 2>/dev/null; then
    kill "$fixer" "$holder" 2>/dev/null; echo "goblin fix was still waiting on stdin after 90s"; return 1
  fi
  kill "$holder" 2>/dev/null
  eq "true" "$(jq -r .ok "$out")" || { cat "$out"; return 1; }
  eq "false" "$(jq -r .timedOut "$out")" || return 1
  fix_env_done
}

test_fix_stops_a_fixer_that_hangs() {
  fix_env
  export CODEX_FAKE_SLOW=120
  local out rc t0; t0="$(date +%s)"
  out="$("$G" fix "$WT" --findings "$GOBLIN_HOME/round.json" --timeout 2 < /dev/null 2>/dev/null)"; rc=$?
  eq 124 "$rc" || { echo "$out"; return 1; }
  eq "true" "$(printf '%s' "$out" | jq -r .timedOut)" || return 1
  [ $(( $(date +%s) - t0 )) -lt 60 ] || { echo "took too long to stop"; return 1; }
  fix_env_done
}

test_fix_edits_only_the_worktree_and_reports_them() {
  fix_env
  export CODEX_FAKE_EDIT="src/a.js" CODEX_FAKE_ARGS_OUT="$GOBLIN_HOME/args" CODEX_FAKE_PROMPT_OUT="$GOBLIN_HOME/prompt"
  local out; out="$("$G" fix "$WT" --findings "$GOBLIN_HOME/round.json" --note "Product rule: retries stop at 3." < /dev/null 2>/dev/null)"
  eq "true" "$(printf '%s' "$out" | jq -r .ok)" || { echo "$out"; return 1; }
  eq '["src/a.js"]' "$(printf '%s' "$out" | jq -c .changed)" || return 1
  eq "10 5" "$(printf '%s' "$out" | jq -r '"\(.tokens.in) \(.tokens.out)"')" || return 1
  grep -qx 'workspace-write' "$GOBLIN_HOME/args" || { echo "not sandboxed to the worktree"; return 1; }
  grep -qx -- '-C' "$GOBLIN_HOME/args" || return 1
  grep -q 'Do not commit' "$GOBLIN_HOME/prompt" || return 1
  grep -q 'AGENTS.md' "$GOBLIN_HOME/prompt" || { echo "the fixer is not told to read the area's rules"; return 1; }
  grep -q 'Unbounded retry' "$GOBLIN_HOME/prompt" || return 1
  grep -q 'retries stop at 3' "$GOBLIN_HOME/prompt" || return 1
  # never commits
  eq "1" "$(git -C "$WT" rev-list --count HEAD)" || return 1
  fix_env_done
}

test_fix_refuses_bad_input() {
  fix_env
  echo '{"nope":1}' > "$GOBLIN_HOME/bad.json"
  local out rc; out="$("$G" fix "$WT" --findings "$GOBLIN_HOME/bad.json" < /dev/null 2>/dev/null)"; rc=$?
  eq 1 "$rc" || return 1
  eq "bad_findings" "$(printf '%s' "$out" | jq -r .error)" || return 1
  out="$("$G" fix "$GOBLIN_HOME/nowhere" --findings "$GOBLIN_HOME/round.json" < /dev/null 2>/dev/null)"; rc=$?
  eq 1 "$rc" || return 1
  eq "bad_worktree" "$(printf '%s' "$out" | jq -r .error)" || return 1
  fix_env_done
}

# --- ci-wait ---------------------------------------------------------------------

ci_env() {
  fix_env
  export GOBLIN_PATH_FIRST="$ROOT/tests/fixtures/ci/bin:$ROOT/tests/fixtures/bin"
  CI_FAKE_DIR="$GOBLIN_HOME/ci"; mkdir -p "$CI_FAKE_DIR"; export CI_FAKE_DIR
  unset CI_FAKE_HEADS
}
ci_checks() { # <n> <json> — what the n-th poll sees
  printf '%s' "$2" > "$CI_FAKE_DIR/checks-$1.json"
}

test_ci_wait_green_after_pending() {
  ci_env
  ci_checks 1 '[{"name":"CI / test","state":"IN_PROGRESS","bucket":"pending","link":"l"}]'
  ci_checks 2 '[{"name":"CI / test","state":"SUCCESS","bucket":"pass","link":"l"},{"name":"CodeRabbit","state":"SKIPPED","bucket":"skipping","link":"l"}]'
  local out rc; out="$("$G" ci-wait 2456 --repo acme/widgets --interval 1 --timeout 60 2>/dev/null)"; rc=$?
  eq 0 "$rc" || { echo "$out"; return 1; }
  eq "green" "$(printf '%s' "$out" | jq -r .state)" || return 1
  fix_env_done
}

test_ci_wait_red_says_which() {
  ci_env
  ci_checks 1 '[{"name":"CI / test","state":"IN_PROGRESS","bucket":"pending","link":"l"}]'
  ci_checks 2 '[{"name":"CI / test","state":"FAILURE","bucket":"fail","link":"https://ci/1"},{"name":"lint","state":"IN_PROGRESS","bucket":"pending","link":"l"}]'
  local out rc; out="$("$G" ci-wait 2456 --repo acme/widgets --interval 1 --timeout 60 2>/dev/null)"; rc=$?
  eq 1 "$rc" || { echo "$out"; return 1; }
  eq "red" "$(printf '%s' "$out" | jq -r .state)" || return 1
  eq "CI / test" "$(printf '%s' "$out" | jq -r '.failed[0].name')" || return 1
  fix_env_done
}

test_ci_wait_has_a_deadline() {
  # pr-wait --until green never ended on a repo whose only check never finished
  ci_env
  ci_checks 1 '[{"name":"Vercel","state":"PENDING","bucket":"pending","link":"l"}]'
  local out rc; out="$("$G" ci-wait 2456 --repo acme/widgets --interval 1 --timeout 3 2>/dev/null)"; rc=$?
  eq 124 "$rc" || { echo "$out"; return 1; }
  eq "timeout" "$(printf '%s' "$out" | jq -r .state)" || return 1
  eq '["Vercel"]' "$(printf '%s' "$out" | jq -c .pending)" || return 1
  fix_env_done
}

test_ci_wait_ignores_a_named_check() {
  ci_env
  ci_checks 1 '[{"name":"Vercel – Preview","state":"PENDING","bucket":"pending","link":"l"},{"name":"CI / test","state":"SUCCESS","bucket":"pass","link":"l"}]'
  local out rc; out="$("$G" ci-wait 2456 --repo acme/widgets --interval 1 --timeout 30 --ignore 'Vercel*' 2>/dev/null)"; rc=$?
  eq 0 "$rc" || { echo "$out"; return 1; }
  fix_env_done
}

test_ci_wait_no_checks_is_not_a_hang() {
  ci_env
  local out rc; out="$("$G" ci-wait 2456 --repo acme/widgets --interval 1 --grace 0 --timeout 30 2>/dev/null)"; rc=$?
  eq 0 "$rc" || { echo "$out"; return 1; }
  eq "none" "$(printf '%s' "$out" | jq -r .state)" || return 1
  fix_env_done
}

test_ci_wait_only_counts_the_expected_head() {
  # Right after a push GitHub can still show the old head, whose checks were green.
  ci_env
  export CI_FAKE_HEADS="0000000ffffff aaaaaaa1111111"
  ci_checks 1 '[{"name":"CI / test","state":"SUCCESS","bucket":"pass","link":"l"}]'
  local out rc; out="$("$G" ci-wait 2456 --repo acme/widgets --head aaaaaaa --interval 1 --timeout 60 2>/dev/null)"; rc=$?
  eq 0 "$rc" || { echo "$out"; return 1; }
  eq "aaaaaaa1111111" "$(printf '%s' "$out" | jq -r .head)" || return 1
  eq "1" "$(cat "$CI_FAKE_DIR/polls")" || { echo "read the checks of the old head"; return 1; }
  fix_env_done
}
