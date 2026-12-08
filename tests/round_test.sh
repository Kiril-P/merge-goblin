#!/usr/bin/env bash
# goblin round — one private review round for an agent's review-and-fix loop.

test_round_reviews_privately_and_reports() {
  review_env
  local out rc; out="$("$G" round 2456 --repo acme/widgets --chain claude 2>/dev/null)"; rc=$?
  eq 0 "$rc" || { echo "$out"; return 1; }
  eq "true"  "$(printf '%s' "$out" | jq -r .ok)" || return 1
  eq "false" "$(printf '%s' "$out" | jq -r .clean)" || { echo "a blocker must not be clean"; return 1; }
  eq "claude" "$(printf '%s' "$out" | jq -r .reviewer.family)" || return 1
  eq "1 1" "$(printf '%s' "$out" | jq -r '"\(.counts.blocker) \(.counts.nit)"')" || return 1
  eq "src/a.js" "$(printf '%s' "$out" | jq -r '.findings[0].path')" || return 1
  # nothing reached GitHub, and the preview does not wait in Ready to read
  [ -s "$REVIEW_FAKE_POSTED" ] && { echo "a round posted"; return 1; }
  eq "discarded" "$(jq -r .phase "$GOBLIN_HOME/jobs/$(review_job_id)/job.json")" || return 1
  review_env_done
}

test_round_never_uses_an_avoided_family() {
  review_env
  local out rc; out="$("$G" round 2456 --repo acme/widgets --chain claude --avoid claude 2>/dev/null)"; rc=$?
  eq 3 "$rc" || { echo "$out"; return 1; }
  eq "avoided" "$(printf '%s' "$out" | jq -r '.tried[0].outcome')" || return 1
  [ -d "$GOBLIN_HOME/jobs" ] && [ -n "$(ls "$GOBLIN_HOME/jobs")" ] && { echo "a review ran anyway"; return 1; }
  review_env_done
}

test_round_skips_a_resting_reviewer() {
  # Cursor at its usage limit: the next reviewer in the chain takes the round.
  review_env
  printf '{"cursor": %s}\n' "$(( $(date +%s) + 3600 ))" > "$GOBLIN_HOME/provider-cooldown.json"
  local out; out="$("$G" round 2456 --repo acme/widgets --chain cursor,claude 2>/dev/null)"
  eq "resting" "$(printf '%s' "$out" | jq -r '.tried[0].outcome')" || { echo "$out"; return 1; }
  eq "claude"  "$(printf '%s' "$out" | jq -r '.reviewer.provider')" || return 1
  review_env_done
}

test_round_blocking_threshold() {
  # rounds.blockAt "blocker": a risk alone is clean; the fake's blocker still is not.
  review_env
  jq '.rounds.blockAt = "blocker"' "$GOBLIN_HOME/config.json" > "$GOBLIN_HOME/c" && mv "$GOBLIN_HOME/c" "$GOBLIN_HOME/config.json"
  eq "false" "$("$G" round 2456 --repo acme/widgets --chain claude 2>/dev/null | jq -r .clean)" || return 1
  review_env_done
}

test_round_family_of_each_model() {
  setup
  . "$ROOT/lib/round.sh"
  eq "gpt"    "$(round_family codex '')" || return 1
  eq "claude" "$(round_family claude sonnet)" || return 1
  eq "cursor" "$(round_family cursor composer-2.5)" || return 1
  eq "gpt"    "$(round_family cursor gpt-6.2-sol-high)" || return 1
  eq "claude" "$(round_family cursor claude-opus-5-5-thinking)" || return 1
  teardown
}

# --- a verdict never leaves anything out (2026-12-08 audit) ---------------------

test_round_a_posted_blocker_that_stands_still_blocks() {
  # A Goblin review posted this blocker earlier, nobody declined it, and the code still
  # has it. Incremental review drops findings already posted, which is right for a
  # posted review and made the round's verdict "clean".
  review_env
  export REVIEW_FAKE_PRIOR="0000000aaaaaaa"
  printf '%s' '[{"id":101,"user":{"login":"me","type":"User"},"path":"src/a.js","line":3,"in_reply_to_id":null,
    "body":"<!-- goblin:finding {\"id\":\"04029454caa9\",\"severity\":\"blocker\"} -->\n🔴 blocker **Unchecked input**\n\nThe new line trusts its input.\n"}]' \
    > "$GOBLIN_HOME/comments.json"
  export REVIEW_FAKE_COMMENTS="$GOBLIN_HOME/comments.json"
  local out; out="$("$G" round 2456 --repo acme/widgets --chain claude 2>/dev/null)"
  eq "false" "$(printf '%s' "$out" | jq -r .clean)" || { echo "$out" | head -c 600; return 1; }
  eq "1" "$(printf '%s' "$out" | jq -r .counts.blocker)" || return 1
  review_env_done
}

test_round_a_declined_finding_stays_out() {
  # The author replied "intentional": that one is theirs to decide, rounds included.
  review_env
  export REVIEW_FAKE_PRIOR="0000000aaaaaaa"
  printf '%s' '[{"id":101,"user":{"login":"me","type":"User"},"path":"src/a.js","line":3,"in_reply_to_id":null,
    "body":"<!-- goblin:finding {\"id\":\"04029454caa9\",\"severity\":\"blocker\"} -->\n🔴 blocker **Unchecked input**\n\nThe new line trusts its input.\n"},
    {"id":102,"user":{"login":"alice","type":"User"},"in_reply_to_id":101,"path":"src/a.js","body":"This is intentional, the input is validated upstream."}]' \
    > "$GOBLIN_HOME/comments.json"
  export REVIEW_FAKE_COMMENTS="$GOBLIN_HOME/comments.json"
  local out; out="$("$G" round 2456 --repo acme/widgets --chain claude 2>/dev/null)"
  eq "true" "$(printf '%s' "$out" | jq -r .clean)" || { echo "$out" | head -c 600; return 1; }
  review_env_done
}

test_round_never_caps_findings() {
  # maxFindings 1 (posted reviews) kept the convention, cut the risk, and the round came
  # back clean: conventions never block.
  review_env
  jq '.maxFindings = 1' "$GOBLIN_HOME/config.json" > "$GOBLIN_HOME/c" && mv "$GOBLIN_HOME/c" "$GOBLIN_HOME/config.json"
  export CLAUDE_FAKE_FINDINGS='[
    {"severity":"convention","title":"Use the logger","body":"The repo bans console.log.","path":"src/a.js","line":3,"side":"RIGHT"},
    {"severity":"risk","title":"Unbounded retry","body":"This can retry forever.","path":"src/a.js","line":2,"side":"RIGHT"}]'
  local out; out="$("$G" round 2456 --repo acme/widgets --chain claude 2>/dev/null)"
  eq "false" "$(printf '%s' "$out" | jq -r .clean)" || { echo "$out" | head -c 600; return 1; }
  eq "2" "$(printf '%s' "$out" | jq -r '.findings | length')" || return 1
  review_env_done
}

test_round_cap_is_enforced() {
  review_env
  local out rc; out="$("$G" round 2456 --repo acme/widgets --chain claude --round 4 2>/dev/null)"; rc=$?
  eq 4 "$rc" || { echo "$out"; return 1; }
  eq "round_cap" "$(printf '%s' "$out" | jq -r .error)" || return 1
  [ -d "$GOBLIN_HOME/jobs" ] && [ -n "$(ls "$GOBLIN_HOME/jobs")" ] && { echo "a review ran past the cap"; return 1; }
  out="$("$G" round 2456 --repo acme/widgets --chain claude --round 4 --past-cap 2>/dev/null)"; rc=$?
  eq 0 "$rc" || { echo "$out"; return 1; }
  eq "4 3" "$(printf '%s' "$out" | jq -r '"\(.round) \(.maxRounds)"')" || return 1
  review_env_done
}

test_round_reviews_only_the_expected_head() {
  # The conductor just pushed bbbbbbb; GitHub still shows aaaaaaa. A verdict on aaaaaaa
  # would be a verdict on code that is no longer the PR.
  review_env
  export GOBLIN_HEAD_WAIT_SECS=0
  local out rc; out="$("$G" round 2456 --repo acme/widgets --chain claude --expect-head bbbbbbb 2>/dev/null)"; rc=$?
  eq 1 "$rc" || { echo "$out"; return 1; }
  eq "stale_head" "$(printf '%s' "$out" | jq -r .error)" || { echo "$out"; return 1; }
  out="$("$G" round 2456 --repo acme/widgets --chain claude --expect-head aaaaaaa 2>/dev/null)"; rc=$?
  eq 0 "$rc" || { echo "$out"; return 1; }
  eq "aaaaaaa1111111" "$(printf '%s' "$out" | jq -r .head)" || return 1
  review_env_done
}

test_round_reports_what_it_saw_and_what_it_cost() {
  review_env
  local out; out="$("$G" round 2456 --repo acme/widgets --chain claude 2>/dev/null)"
  eq "true" "$(printf '%s' "$out" | jq -r 'has("complete") and has("sawCheckout") and has("diffTruncated") and has("openThreads")')" \
    || { echo "$out" | head -c 600; return 1; }
  eq "false" "$(printf '%s' "$out" | jq -r .diffTruncated)" || return 1
  # complete follows what the reviewer saw; a false must not read as missing
  eq "boolean" "$(printf '%s' "$out" | jq -r '.sawCheckout | type')" || return 1
  eq "$(printf '%s' "$out" | jq -r .sawCheckout)" "$(printf '%s' "$out" | jq -r .complete)" || return 1
  # a diff cut short: the reviewer saw part of the change, so the round is not complete
  jq '.maxDiffBytes = 20' "$GOBLIN_HOME/config.json" > "$GOBLIN_HOME/c.json" && mv "$GOBLIN_HOME/c.json" "$GOBLIN_HOME/config.json"
  local cut; cut="$("$G" round 2456 --repo acme/widgets --chain claude 2>/dev/null)"
  eq "true false" "$(printf '%s' "$cut" | jq -r '"\(.diffTruncated) \(.complete)"')" || { echo "$cut" | head -c 600; return 1; }
  eq "1 1" "$(printf '%s' "$out" | jq -r '"\(.tokens.in) \(.tokens.out)"')" || { echo "$out" | head -c 600; return 1; }
  # and the event log keeps the run's tokens and time, so cost can be measured later
  eq "1" "$(jq -s '[.[] | select(.status == "previewed")][0].tokensIn' "$GOBLIN_HOME/events.jsonl")" || return 1
  review_env_done
}
