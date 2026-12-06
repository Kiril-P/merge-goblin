#!/usr/bin/env bash
# round.sh — one review round for an agent driving a review-and-fix loop.
#
#   goblin round <ref> [--repo owner/name] [--chain cursor,codex] [--avoid claude,gpt]
#                      [--effort E] [--keep]
#
# Reviews the PR privately (a preview: nothing is posted) with the first reviewer in the
# chain that is signed in, not resting after a usage limit, and not of a family the
# caller must avoid (the family that wrote the code, or the one about to fix it).
# A usage limit, a dropped connection or a timeout moves on to the next reviewer.
#
# Prints one JSON object, for the agent to act on:
#   {ok, clean, reviewer:{provider,model,family,effort}, counts, summary, findings:[…],
#    head, tried:[{provider, outcome, detail}], jobId}
# "clean" means no finding at or above rounds.blockAt (default "risk": a blocker or a
# risk). Conventions, nits and questions are listed and never block.
#
# Exit: 0 reviewed (clean or not) · 3 no reviewer was available · 1 the PR could not be
# reviewed (not found, skipped, bad input).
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

cmd_round() {
  local ref="" repo="" chain="" avoid="" effort="" keep=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo)   repo="${2:-}"; shift 2 ;;
      --chain)  chain="${2:-}"; shift 2 ;;
      --avoid)  avoid="${2:-}"; shift 2 ;;
      --effort) effort="${2:-}"; shift 2 ;;
      --keep)   keep=true; shift ;;
      -h|--help) sed -n '3,22p' "$LIB_DIR/round.sh" | sed 's/^# \{0,1\}//'; return 0 ;;
      -*) jq -nc --arg f "$1" '{ok:false, error:"bad_option", detail:("unknown option " + $f)}'; return 1 ;;
      *)  ref="$1"; shift ;;
    esac
  done
  [ -n "$ref" ] || { jq -nc '{ok:false, error:"bad_option", detail:"usage: goblin round <ref> [--repo owner/name] [--chain cursor,codex] [--avoid claude,gpt] [--effort E] [--keep]"}'; return 1; }

  local list
  if [ -n "$chain" ]; then list="$(printf '%s' "$chain" | tr ',' ' ')"
  else list="$(cfg_read | jq -r '(.rounds.chain // ["cursor","codex"])[]' 2>/dev/null | tr '\n' ' ')"; fi
  local avoid_l; avoid_l=" $(lc "$avoid" | tr ',' ' ') "
  local block_at; block_at="$(cfg_get '.rounds.blockAt' risk)"

  providers_load
  local tried='[]' p model fam eff probe out id ph dir err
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

    set -- review "$ref" --preview --json --provider "$p"
    [ -n "$repo" ]  && set -- "$@" --repo "$repo"
    [ -n "$model" ] && set -- "$@" --model "$model"
    [ -n "$eff" ]   && set -- "$@" --effort "$eff"
    out="$("$GOBLIN_APP/bin/$GOBLIN_SLUG" "$@" 2>/dev/null | tail -n 1)"
    id="$(printf '%s' "$out" | jq -r '.id // empty' 2>/dev/null)"
    if [ -z "$id" ]; then
      # refused before a job existed: a bad ref or a PR nobody can see — no reviewer fixes that
      [ -n "$out" ] || out='{}'
      printf '%s' "$out" | jq -c --argjson t "$tried" '{ok:false, error:(.error // "other"), detail:(.message // .detail // "the review did not start"), tried:$t}' 2>/dev/null \
        || jq -nc --argjson t "$tried" '{ok:false, error:"other", detail:"the review did not start", tried:$t}'
      return 1
    fi
    dir="$(job_dir_of "$id")"; ph="$(job_get "$id" phase)"
    case "$ph" in
      ready)
        tried="$(printf '%s' "$tried" | jq -c --arg p "$p" '. + [{provider:$p, outcome:"reviewed"}]')"
        jq -c --arg p "$p" --arg m "${model:-}" --arg f "$fam" --arg e "$eff" --arg id "$id" \
              --arg block "$block_at" --argjson t "$tried" --argjson kept "$keep" '
          def rank: {"blocker":0,"risk":1,"convention":2,"question":3,"nit":4}[.] // 5;
          ($block | rank) as $b
          | (.findings // []) as $fs
          | {ok:true,
             clean: ([ $fs[] | select((.severity | rank) <= $b) ] | length == 0),
             reviewer: {provider:$p, model:(if $m == "" then null else $m end), family:$f, effort:(if $e == "" then null else $e end)},
             counts: (reduce $fs[] as $x ({blocker:0,risk:0,convention:0,question:0,nit:0}; .[$x.severity] += 1)),
             summary: (.summary // ""),
             head: (.head // .headSha // .sha // null),
             findings: [ $fs[] | {severity, title, body, path, line} ],
             tried: $t,
             jobId: (if $kept then $id else null end)}' "$dir/preview/review.json"
        [ "$keep" = true ] || job_write "$id" '{"phase":"discarded"}'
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
          not_found|auth) jq -nc --arg k "$err" --arg d "$(job_get "$id" errorDetail)" --argjson t "$tried" '{ok:false, error:$k, detail:$d, tried:$t}'; return 1 ;;
        esac
        # quota (the engine has already rested the provider), transient, timeout, bad
        # output: another reviewer may well manage
        continue ;;
    esac
  done
  jq -nc --argjson t "$tried" '{ok:false, error:"no_reviewer", detail:"No reviewer in the chain could review: see tried.", tried:$t}'
  return 3
}
