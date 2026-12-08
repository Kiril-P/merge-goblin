#!/usr/bin/env bash
# ciwait.sh — wait for a pull request's checks, with a deadline, and say how it ended.
#
#   goblin ci-wait <ref> [--repo owner/name] [--head SHA] [--timeout SECS] [--interval SECS]
#                  [--grace SECS] [--required] [--ignore NAME]...
#
# Polls `gh pr checks` until every check on the head has passed (or was skipped), one
# has failed, or the deadline passes. Prints one JSON object:
#   {ok, state: green|red|none|timeout|error, head, failed:[{name,link}], pending:[names],
#    checks:{pass,fail,pending,skipping}, waitedSecs}
#
#   --head SHA     the commit that must be the PR's head (the one just pushed); checks of
#                  an older head never count
#   --timeout      give up after this long (default rounds.ciTimeoutSecs, 1800)
#   --grace        how long "no checks at all" may last before it means "this repo runs
#                  none" rather than "they have not registered yet" (default 120)
#   --required     only the checks the base branch requires
#   --ignore NAME  leave out a check by name (glob), e.g. an advisory bot that never ends
#
# Exit: 0 green (or none) · 1 red · 124 timeout · 2 GitHub could not be read or bad input.
#
# Why: the loop used to wait on a watcher with no deadline (`pr-wait --until green`); on a
# repo whose only check was an advisory bot it never ended, and piping it into `tail`
# hid its exit code, so "red" read the same as "green".

# --ignore takes names with * as a wildcard; a check is left out when its name matches.
# Matched piecewise (split on *) rather than as a regex, so a name's own punctuation
# never means anything.
ciwait_drop_ignored='
  def globmatch($g):
    ($g | split("*")) as $parts
    | if ($parts | length) == 1 then . == $g
      else startswith($parts[0]) and endswith($parts[-1])
        and (reduce $parts[1:-1][] as $p ({rest: .[($parts[0] | length):]};
               if .rest == null then . else
                 (.rest | index($p)) as $i
                 | if $i == null then {rest:null} else {rest: .rest[($i + ($p | length)):]} end
               end) | .rest != null)
      end;
  [ .[] | select(.name as $n | ($ig | any(.[]; . as $g | $n | globmatch($g))) | not) ]'

ciwait_bucket_counts='reduce .[] as $c ({pass:0, fail:0, pending:0, skipping:0};
  .[(if ($c.bucket | IN("pass","fail","pending","skipping")) then $c.bucket
     elif $c.bucket == "cancel" then "fail" else "pending" end)] += 1)'

cmd_ci_wait() {
  local ref="" repo="" head="" to="" interval=20 grace=120 required=false ignore='[]'
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo)     repo="${2:-}"; shift 2 ;;
      --head)     head="${2:-}"; shift 2 ;;
      --timeout)  to="${2:-}"; shift 2 ;;
      --interval) interval="${2:-}"; shift 2 ;;
      --grace)    grace="${2:-}"; shift 2 ;;
      --required) required=true; shift ;;
      --ignore)   ignore="$(printf '%s' "$ignore" | jq -c --arg n "${2:-}" '. + [$n]')"; shift 2 ;;
      -h|--help)  sed -n '3,25p' "$LIB_DIR/ciwait.sh" | sed 's/^# \{0,1\}//'; return 0 ;;
      -*) jq -nc --arg o "$1" '{ok:false, state:"error", error:"bad_option", detail:("unknown option " + $o)}'; return 2 ;;
      *)  ref="$1"; shift ;;
    esac
  done
  [ -n "$ref" ] || { jq -nc '{ok:false, state:"error", error:"bad_option", detail:"usage: goblin ci-wait <ref> [--repo owner/name] [--head SHA] [--timeout SECS]"}'; return 2; }
  [ -n "$to" ] || to="$(cfg_get '.rounds.ciTimeoutSecs' 1800)"
  local n
  for n in "$to" "$interval" "$grace"; do
    case "$n" in ''|*[!0-9]*) jq -nc '{ok:false, state:"error", error:"bad_option", detail:"--timeout, --interval and --grace take seconds"}'; return 2 ;; esac
  done
  [ "$interval" -ge 1 ] || interval=1
  ref_resolve_or_fail "$ref" "$repo" true >/dev/null || { jq -nc --arg r "$ref" '{ok:false, state:"error", error:"bad_ref", detail:("cannot tell which pull request " + $r + " is; pass --repo")}'; return 2; }
  local slug="$REF_SLUG" pr="$REF_NUM"

  local t0 now waited=0 errors=0 raw cur_head checks state="" counts
  t0="$(now_epoch)"
  while :; do
    now="$(now_epoch)"; waited=$((now - t0))
    cur_head="$(gh pr view "$pr" --repo "$slug" --json headRefOid -q .headRefOid 2>/dev/null)"
    if [ -z "$cur_head" ]; then
      errors=$((errors + 1))
    elif [ -n "$head" ] && ! ciwait_same_commit "$cur_head" "$head"; then
      errors=0; state="wrong_head"
    else
      errors=0
      set -- pr checks "$pr" --repo "$slug" --json name,state,bucket,link
      [ "$required" = true ] && set -- "$@" --required
      # gh exits 8 while checks are pending and 1 when one failed, JSON or not: the
      # output decides, not the exit code.
      raw="$(gh "$@" 2>/dev/null)"
      if printf '%s' "$raw" | jq -e 'type == "array"' >/dev/null 2>&1; then
        checks="$(printf '%s' "$raw" | jq -c --argjson ig "$ignore" "$ciwait_drop_ignored")"
        counts="$(printf '%s' "$checks" | jq -c "$ciwait_bucket_counts")"
        if [ "$(printf '%s' "$counts" | jq '.fail')" -gt 0 ]; then state="red"
        elif [ "$(printf '%s' "$checks" | jq 'length')" -eq 0 ]; then
          state="empty"
        elif [ "$(printf '%s' "$counts" | jq '.pending')" -eq 0 ]; then state="green"
        else state="pending"; fi
      else
        # "no checks reported" comes back as an error, not an empty list
        checks='[]'; counts='{"pass":0,"fail":0,"pending":0,"skipping":0}'; state="empty"
      fi
      case "$state" in
        red|green) break ;;
        empty) [ "$waited" -ge "$grace" ] && { state="none"; break; } ;;
      esac
    fi
    if [ "$errors" -ge 5 ]; then state="error"; break; fi
    if [ "$waited" -ge "$to" ]; then state="timeout"; break; fi
    sleep "$interval"
  done

  [ -n "${checks:-}" ] || checks='[]'
  [ -n "${counts:-}" ] || counts='{"pass":0,"fail":0,"pending":0,"skipping":0}'
  jq -nc --arg st "$state" --arg h "${cur_head:-}" --argjson c "$checks" --argjson n "$counts" \
     --argjson w "$(( $(now_epoch) - t0 ))" --arg want "$head" '
    {ok: ($st == "green" or $st == "none"), state: $st, head: (if $h == "" then null else $h end),
     failed: [ $c[] | select(.bucket == "fail" or .bucket == "cancel") | {name, link} ],
     pending: [ $c[] | select(.bucket == "pending") | .name ],
     checks: $n, waitedSecs: $w}
    + (if $st == "timeout" and $want != "" and ($h | startswith($want) | not) then {detail:("the head never became " + $want)} else {} end)
    + (if $st == "error" then {detail:"GitHub could not be read five times in a row"} else {} end)
    + (if $st == "none" then {detail:"no checks ran on this head"} else {} end)'
  case "$state" in
    green|none) return 0 ;;
    red) return 1 ;;
    timeout) return 124 ;;
    *) return 2 ;;
  esac
}

ciwait_same_commit() {   # <head> <expected> — the expected sha may be abbreviated
  case "$(lc "$1")" in "$(lc "$2")"*) return 0 ;; esac
  return 1
}
