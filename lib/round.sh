#!/usr/bin/env bash
# round.sh — one review round for an agent driving a review-and-fix loop.
#
#   goblin round <ref> [--repo owner/name] [--chain cursor,codex] [--avoid claude,gpt]
#                      [--round K] [--expect-head SHA] [--effort E] [--keep] [--past-cap]
#
# Reviews the PR privately (a preview: nothing is posted) with the first reviewer in the
# chain that is signed in, not resting after a usage limit, and not of a family the
# caller must avoid (the family that wrote the code, or the one about to fix it).
# A usage limit, a dropped connection or a timeout moves on to the next reviewer.
#
# --round K        the round number; past rounds.maxRounds (3) is refused (exit 4) unless
#                  --past-cap, which only the user asking for more rounds justifies
# --expect-head S  review exactly commit S (the one just pushed): waits briefly for GitHub
#                  to show it, else fails with error "stale_head"
#
# Prints one JSON object, for the agent to act on:
#   {ok, clean, complete, round, maxRounds, reviewer:{provider,model,family,effort}, counts,
#    summary, findings:[…], head, sawCheckout, diffTruncated, filesWithoutDiff,
#    openThreads, tokens, durationSecs, tried:[{provider, outcome, detail}], jobId}
# "clean" means no finding at or above rounds.blockAt (default "risk": a blocker or a
# risk). Conventions, nits and questions are listed and never block. It is a verdict on
# `head` only: any commit after it is unreviewed. "complete" is false when the reviewer
# had no checkout or the diff was cut short: then "clean" covers part of the change.
# Nothing is capped and findings already posted on the PR still count (see --verdict in
# review.sh): a verdict must never leave anything out.
#
# Exit: 0 reviewed (clean or not) · 3 no reviewer was available · 4 past the round cap ·
# 1 the PR could not be reviewed (not found, skipped, stale head, bad output).
#
# The preview job is discarded afterwards so it doesn't wait in "Ready to read";
# --keep leaves it (then `goblin post <job>` would publish it).

# round_family <provider> <model> — who made the model: claude, gpt, or cursor (its own).
# Cursor serves other vendors' models too; those count as their maker's family.
round_family() {
  local p="$1" m; m="$(lc "${2:-}")"
  case "$p" in
    claude) echo claude ;;
    codex)  echo gpt ;;
    cursor)
      case "$m" in
        *gpt*|*o3*|*o4*|*codex*) echo gpt ;;
        *claude*|*opus*|*sonnet*|*haiku*|*fable*) echo claude ;;
        *gemini*) echo gemini ;;
        *grok*) echo grok ;;
        *) echo cursor ;;
      esac ;;
    *) echo "$p" ;;
  esac
}

round_model_for() {   # <provider> — rounds.models.<p>.model, else the provider's own
  local p="$1" m
  m="$(cfg_get ".rounds.models.$p.model" '')"
  [ -n "$m" ] || m="$(cfg_get ".providers.$p.model" '')"
  printf '%s' "$m"
}

# round_open_threads <slug> <pr> — unresolved review threads on the PR (people's and bots'),
# which a verdict review is told not to repeat; empty when GitHub could not be asked.
ROUND_THREADS_QUERY='query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){reviewThreads(first:100){nodes{isResolved}}}}}'
round_open_threads() {
  gh api graphql -f query="$ROUND_THREADS_QUERY" -f owner="${1%%/*}" -f name="${1#*/}" -F number="$2" 2>/dev/null \
    | jq -r '[.data.repository.pullRequest.reviewThreads.nodes[]? | select(.isResolved == false)] | length' 2>/dev/null
}

round_fail() {   # <error> <detail> <tried-json> [extra-json] — one failure object on stdout
  local t="${3:-}" x="${4:-}"
  [ -n "$t" ] || t='[]'
  [ -n "$x" ] || x='{}'
  jq -nc --arg e "$1" --arg d "$2" --argjson t "$t" --argjson x "$x" \
    '{ok:false, error:$e, detail:$d, tried:$t} + $x'
}

cmd_round() {
  local ref="" repo="" chain="" avoid="" effort="" keep=false round="" expect_head="" past_cap=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo)   repo="${2:-}"; shift 2 ;;
      --chain)  chain="${2:-}"; shift 2 ;;
      --avoid)  avoid="${2:-}"; shift 2 ;;
      --effort) effort="${2:-}"; shift 2 ;;
      --round)  round="${2:-}"; shift 2 ;;
      --expect-head) expect_head="${2:-}"; shift 2 ;;
      --past-cap) past_cap=true; shift ;;
      --keep)   keep=true; shift ;;
      -h|--help) sed -n '3,32p' "$LIB_DIR/round.sh" | sed 's/^# \{0,1\}//'; return 0 ;;
      -*) round_fail bad_option "unknown option $1"; return 1 ;;
      *)  ref="$1"; shift ;;
    esac
  done
  [ -n "$ref" ] || { round_fail bad_option "usage: goblin round <ref> [--repo owner/name] [--chain cursor,codex] [--avoid claude,gpt] [--round K] [--expect-head SHA] [--effort E] [--keep]"; return 1; }

  # The cap lives here, not only in a prompt: a conductor once ran five rounds against a
  # cap of three, and each extra round is a review, a fix, the checks and a CI run.
  local max_rounds; max_rounds="$(cfg_get '.rounds.maxRounds' 3)"
  case "$max_rounds" in ''|*[!0-9]*) max_rounds=3 ;; esac
  if [ -n "$round" ]; then
    case "$round" in ''|*[!0-9]*|0) round_fail bad_option "--round takes a round number (1, 2, …)"; return 1 ;; esac
    if [ "$round" -gt "$max_rounds" ] && [ "$past_cap" != true ]; then
      round_fail round_cap "Round $round is past the cap of $max_rounds. Stop and report what is left; only the user asking for more rounds justifies --past-cap." '[]' \
        "$(jq -nc --argjson r "$round" --argjson m "$max_rounds" '{round:$r, maxRounds:$m}')"
      return 4
    fi
  fi

  local list
  if [ -n "$chain" ]; then list="$(printf '%s' "$chain" | tr ',' ' ')"
  else list="$(cfg_read | jq -r '(.rounds.chain // ["cursor","codex"])[]' 2>/dev/null | tr '\n' ' ')"; fi
  local avoid_l; avoid_l=" $(lc "$avoid" | tr ',' ' ') "
  local block_at; block_at="$(cfg_get '.rounds.blockAt' risk)"

  providers_load
  local tried='[]' p model fam eff probe out id ph dir err slug num threads result
  for p in $list; do
    case " $GOBLIN_PROVIDERS " in *" $p "*) ;; *)
      tried="$(printf '%s' "$tried" | jq -c --arg p "$p" '. + [{provider:$p, outcome:"unknown"}]')"; continue ;;
    esac
    model="$(round_model_for "$p")"
    fam="$(round_family "$p" "$model")"
    case "$avoid_l" in *" $fam "*)
      tried="$(printf '%s' "$tried" | jq -c --arg p "$p" --arg f "$fam" '. + [{provider:$p, outcome:"avoided", detail:("same family as the author or fixer: " + $f)}]')"; continue ;;
    esac
    if provider_cooling "$p"; then
      tried="$(printf '%s' "$tried" | jq -c --arg p "$p" --arg u "$(fmt_epoch "$(provider_cooldown_until "$p")" '+%H:%M')" \
        '. + [{provider:$p, outcome:"resting", detail:("at its usage limit until " + $u)}]')"; continue
    fi
    probe="$("provider_${p}_probe" 2>/dev/null)"
    if [ "$(printf '%s' "$probe" | jq -r '.available and .authed' 2>/dev/null)" != "true" ]; then
      tried="$(printf '%s' "$tried" | jq -c --arg p "$p" --arg n "$(printf '%s' "$probe" | jq -r '.note // "not ready"')" \
        '. + [{provider:$p, outcome:"not_ready", detail:$n}]')"; continue
    fi
    eff="$effort"; [ -n "$eff" ] || eff="$(cfg_get ".rounds.models.$p.effort" '')"
    provider_effort_valid "$p" "$eff" || eff=""

    set -- review "$ref" --preview --json --verdict --provider "$p"
    [ -n "$repo" ]  && set -- "$@" --repo "$repo"
    [ -n "$model" ] && set -- "$@" --model "$model"
    [ -n "$eff" ]   && set -- "$@" --effort "$eff"
    [ -n "$expect_head" ] && set -- "$@" --expect-head "$expect_head"
    out="$("$GOBLIN_APP/bin/$GOBLIN_SLUG" "$@" 2>/dev/null | tail -n 1)"
    id="$(printf '%s' "$out" | jq -r '.id // empty' 2>/dev/null)"
    if [ -z "$id" ]; then
      # refused before a job existed: a bad ref or a PR nobody can see — no reviewer fixes that
      [ -n "$out" ] || out='{}'
      printf '%s' "$out" | jq -c --argjson t "$tried" '{ok:false, error:(.error // "other"), detail:(.message // .detail // "the review did not start"), tried:$t}' 2>/dev/null \
        || round_fail other "the review did not start" "$tried"
      return 1
    fi
    dir="$(job_dir_of "$id")"; ph="$(job_get "$id" phase)"
    case "$ph" in
      ready)
        tried="$(printf '%s' "$tried" | jq -c --arg p "$p" '. + [{provider:$p, outcome:"reviewed"}]')"
        # A review that left no readable result must never read as clean: an empty stdout
        # with exit 0 is what a caller would most easily take for "nothing found".
        if ! jq -e 'type == "object" and (.findings | type) == "array"' "$dir/preview/review.json" >/dev/null 2>&1; then
          round_fail bad_output "The review finished but its result could not be read." "$tried"
          [ "$keep" = true ] || job_write "$id" '{"phase":"discarded"}'
          return 1
        fi
        slug="$(jq -r '.slug // ""' "$dir/preview/review.json")"; num="$(jq -r '.pr // ""' "$dir/preview/review.json")"
        threads=""; [ -n "$slug" ] && [ -n "$num" ] && threads="$(round_open_threads "$slug" "$num")"
        result="$(jq -c --arg p "$p" --arg m "${model:-}" --arg f "$fam" --arg e "$eff" --arg id "$id" \
              --arg block "$block_at" --argjson t "$tried" --argjson kept "$keep" \
              --arg round "$round" --argjson max "$max_rounds" --arg threads "$threads" '
          def rank: {"blocker":0,"risk":1,"convention":2,"question":3,"nit":4}[.] // 5;
          # not `.k // d`: that turns a false into the default
          def field($k; $d): if has($k) and .[$k] != null then .[$k] else $d end;
          ($block | rank) as $b
          | (.findings // []) as $fs
          | {ok:true,
             clean: ([ $fs[] | select((.severity | rank) <= $b) ] | length == 0),
             complete: (field("sawCheckout"; true) and (field("diffTruncated"; false) | not)),
             round: ($round | tonumber? // null), maxRounds: $max,
             reviewer: {provider:$p, model:(if $m == "" then null else $m end), family:$f, effort:(if $e == "" then null else $e end)},
             counts: (reduce $fs[] as $x ({blocker:0,risk:0,convention:0,question:0,nit:0}; .[$x.severity] += 1)),
             summary: (.summary // ""),
             head: (.head // .headSha // .sha // null),
             sawCheckout: field("sawCheckout"; null), diffTruncated: field("diffTruncated"; null),
             filesWithoutDiff: field("filesWithoutDiff"; null),
             openThreads: ($threads | tonumber? // null),
             tokens: (if ((.tokensIn // 0) + (.tokensOut // 0)) > 0 then {in:.tokensIn, out:.tokensOut} else null end),
             durationSecs: (if (.durationMs // 0) > 0 then ((.durationMs / 1000) | floor) else null end),
             findings: [ $fs[] | {severity, title, body, path, line} ],
             tried: $t,
             jobId: (if $kept then $id else null end)}' "$dir/preview/review.json" 2>/dev/null)"
        [ "$keep" = true ] || job_write "$id" '{"phase":"discarded"}'
        if [ -z "$result" ]; then
          round_fail bad_output "The review finished but its result could not be read." "$tried"; return 1
        fi
        printf '%s\n' "$result"
        return 0 ;;
      skipped)
        jq -nc --arg r "$(job_get "$id" reasonDetail)" --arg r2 "$(job_get "$id" reason)" --argjson t "$tried" \
          '{ok:false, error:"skipped", detail:(if $r != "" then $r else $r2 end), tried:$t}'
        return 1 ;;
      *)
        err="$(job_get "$id" error)"
        tried="$(printf '%s' "$tried" | jq -c --arg p "$p" --arg k "${err:-other}" --arg d "$(job_get "$id" errorDetail)" \
          '. + [{provider:$p, outcome:"failed", kind:$k, detail:$d}]')"
        case "$err" in
          # no other reviewer fixes a PR nobody can see, a sign-in, or a head GitHub
          # has not caught up with
          not_found|auth|stale_head)
            round_fail "$err" "$(job_get "$id" errorDetail)" "$tried" \
              "$(jq -c '{expectedHead:(.expectedHead // null), head:(.head // null)} | with_entries(select(.value != null))' "$dir/job.json" 2>/dev/null || echo '{}')"
            return 1 ;;
        esac
        # quota (the engine has already rested the provider), transient, timeout, bad
        # output: another reviewer may well manage
        continue ;;
    esac
  done
  round_fail no_reviewer "No reviewer in the chain could review: see tried." "$tried"
  return 3
}
