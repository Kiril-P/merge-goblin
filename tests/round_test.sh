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
