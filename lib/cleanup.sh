#!/usr/bin/env bash
# cleanup.sh — remove the review server's worktrees and branches for PRs that are done.
#
#   goblin cleanup [--work DIR] [--dry-run] [--force]
#
# Goblin rounds check each PR out into DIR/<owner>__<repo>-<n> (a git worktree of the
# clone in ~/goblins/repos) and keep notes in DIR/notes-<n>. Nothing removed them: on
# 2026-12-08 six merged PRs' worktrees held 18 GB of the server's 96 GB disk.
#
# For every worktree whose PR is merged or closed: remove the worktree, delete its local
# branch, prune, and remove that PR's notes folder. Open PRs, and anything whose state
# GitHub would not tell, are kept. A worktree with uncommitted changes is kept and named
# (someone may still want them) unless --force. Links to other repos' worktrees (paired
# PRs) are removed only when they point nowhere.
#
# Prints one JSON object: {ok, dryRun, removed:[{name, pr, state, branch, kb}],
#   kept:[{name, why}], freedKB}
# Exit: 0 (also when there was nothing to do) · 2 bad input.

cmd_cleanup() {
  local work="" dry=false force=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --work)    work="${2:-}"; shift 2 ;;
      --dry-run) dry=true; shift ;;
      --force)   force=true; shift ;;
      -h|--help) sed -n '3,19p' "$LIB_DIR/cleanup.sh" | sed 's/^# \{0,1\}//'; return 0 ;;
      *) jq -nc --arg o "$1" '{ok:false, error:"bad_option", detail:("unknown option " + $o)}'; return 2 ;;
    esac
  done
  [ -n "$work" ] || work="$(cfg_get '.rounds.workDir' "$HOME/goblins/work")"
  [ -d "$work" ] || { jq -nc --arg w "$work" --argjson d "$dry" '{ok:true, dryRun:$d, removed:[], kept:[], freedKB:0, detail:($w + " does not exist")}'; return 0; }

  local removed='[]' kept='[]' freed=0 d name owner repo n state common main branch berr kb dirty
  for d in "$work"/*; do
    [ -e "$d" ] || [ -L "$d" ] || continue
    name="$(basename "$d")"
    if [ -L "$d" ]; then
      if [ ! -e "$d" ]; then
        [ "$dry" = true ] || rm -f "$d"
        removed="$(printf '%s' "$removed" | jq -c --arg n "$name" '. + [{name:$n, state:"dangling link"}]')"
      fi
      continue
    fi
    case "$name" in notes-*) continue ;; esac
    # <owner>__<repo>-<n>; repo names may contain dashes, the number is the last part
    n="${name##*-}"; owner="${name%%__*}"; repo="${name#*__}"; repo="${repo%-*}"
    case "$n" in ''|*[!0-9]*) kept="$(cleanup_keep "$kept" "$name" "not a PR worktree")"; continue ;; esac
    [ "$owner" != "$name" ] && [ -n "$repo" ] || { kept="$(cleanup_keep "$kept" "$name" "not a PR worktree")"; continue; }

    state="$(gh pr view "$n" --repo "$owner/$repo" --json state -q .state 2>/dev/null)"
    case "$state" in
      MERGED|CLOSED) ;;
      OPEN) kept="$(cleanup_keep "$kept" "$name" "PR is open")"; continue ;;
      *) kept="$(cleanup_keep "$kept" "$name" "GitHub did not say whether the PR is done")"; continue ;;
    esac
    dirty="$(git -C "$d" status --porcelain 2>/dev/null | head -5 | cut -c4- | tr '\n' ' ')"
    if [ -n "$dirty" ] && [ "$force" != true ]; then
      kept="$(cleanup_keep "$kept" "$name" "PR is $(lc "$state") but has uncommitted changes: ${dirty% } (--force removes it)")"
      continue
    fi
    kb="$(du -sk "$d" 2>/dev/null | cut -f1)"; case "$kb" in ''|*[!0-9]*) kb=0 ;; esac
    branch="$(git -C "$d" symbolic-ref --quiet --short HEAD 2>/dev/null)"
    common="$(git -C "$d" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"
    # the clone this worktree belongs to: the first entry `worktree list` prints
    main="$(git -C "$d" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | head -1)"
    berr=""
    if [ "$dry" != true ]; then
      if [ -n "$common" ] && [ -n "$main" ] \
         && [ "$(git -C "$d" rev-parse --path-format=absolute --git-dir 2>/dev/null)" != "$common" ]; then
        # a worktree: let its clone remove it, so the clone forgets it too
        git -C "$main" worktree remove --force "$d" >/dev/null 2>&1 || rm -rf "$d"
        git -C "$main" worktree prune >/dev/null 2>&1
        if [ -n "$branch" ]; then
          if ! berr="$(git -C "$main" branch -D "$branch" 2>&1 >/dev/null)"; then
            [ -n "$berr" ] || berr="branch -D failed"
          else
            berr=""
          fi
        fi
      else
        rm -rf "$d"
      fi
      rm -rf "$work/notes-$n"
    fi
    freed=$((freed + kb))
    removed="$(printf '%s' "$removed" | jq -c --arg n "$name" --argjson pr "$n" --arg s "$(lc "$state")" \
      --arg b "${branch:-}" --argjson kb "$kb" --arg be "$berr" \
      '. + [{name:$n, pr:$pr, state:$s, branch:(if $b == "" then null else $b end), kb:$kb}
            + (if $be == "" then {} else {branchKept:$be} end)]')"
  done
  jq -nc --argjson r "$removed" --argjson k "$kept" --argjson f "$freed" --argjson d "$dry" \
    '{ok:true, dryRun:$d, removed:$r, kept:$k, freedKB:$f}'
}

cleanup_keep() {   # <kept-json> <name> <why>
  printf '%s' "$1" | jq -c --arg n "$2" --arg w "$3" '. + [{name:$n, why:$w}]'
}
