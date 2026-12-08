#!/usr/bin/env bash
# cmd_ctl.sh — the small control verbs. Every mutation writes config AND status
# so the panel reflects it instantly, even when the agent is booted out and
# therefore cannot write status itself.

cmd_ctl() {
  local cmd="$1"; shift 2>/dev/null || true
  cfg_ensure

  case "$cmd" in
    off|disable-agent)
      cfg_set '.enabled=false'
      # enabled=false already stops every run; say so if the scheduler itself refused.
      agent_off || echo "warning: the scheduler refused to turn off; runs still stop because enabled=false" >&2
      status_set '{"state":"disabled","pausedReason":"manual","activity":""}'
      echo "$GOBLIN_EMOJI the $GOBLIN_SHORT has left his post (stays off across reboots — '$GOBLIN_SLUG on' to recall him)" ;;

    on|enable-agent)
      cfg_set '.enabled=true | .snoozeUntil=0'; agent_on
      status_set '{"state":"idle","pausedReason":"","activity":""}'
      echo "$GOBLIN_EMOJI the $GOBLIN_SHORT is on duty" ;;

    pause)
      cfg_set '.enabled=false'; agent_stop
      status_set '{"state":"paused","pausedReason":"manual","activity":""}'
      echo "paused (temporary — returns at next login; use '$GOBLIN_SLUG off' for a hard stop)" ;;

    resume)
      cfg_set '.enabled=true | .snoozeUntil=0'; agent_start
      status_set '{"state":"idle","pausedReason":"","activity":""}'
      echo "resumed" ;;

    dismiss-failures)
      # "I've seen it." Failures and stuck PRs up to now stop turning the icon red; a
      # new failure brings the warning back. Nothing is retried or forgotten: stuck PRs
      # still get their next try, and the log and Recent keep every failure.
      cfg_set --argjson t "$(now_epoch)" '.failuresDismissedAt = $t'
      status_set '{}'
      echo "failure warning dismissed until something new fails" ;;

    toggle|toggle-power)
      if agent_disabled || [ "$(cfg_get '.enabled' true)" != "true" ]; then cmd_ctl on; else cmd_ctl off; fi ;;

    snooze|snooze1h|snoozetomorrow|clearsnooze)
      local until_ts
      case "${cmd}:${1:-}" in
        snooze1h:*)                   until_ts=$(( $(now_epoch) + 3600 )) ;;
        snoozetomorrow:*)             until_ts="$(tomorrow_epoch)" ;;
        clearsnooze:*)                until_ts=0 ;;
        snooze:1h)                    until_ts=$(( $(now_epoch) + 3600 )) ;;
        snooze:tomorrow)              until_ts="$(tomorrow_epoch)" ;;
        snooze:clear|snooze:)         until_ts=0 ;;
        *)                            until_ts=$(( $(now_epoch) + ${1:-3600} )) ;;
      esac
      cfg_set ".snoozeUntil=${until_ts}"
      if [ "$until_ts" -gt 0 ]; then
        status_set "$(jq -nc --argjson u "$until_ts" '{state:"snoozed",pausedReason:"snoozed",snoozeUntil:$u,activity:""}')"
        echo "snoozed until $(fmt_epoch "$until_ts" '+%H:%M')"
      else
        status_set '{"state":"idle","pausedReason":"","activity":""}'
        echo "snooze cleared"
      fi ;;

    budget|set-budget|budgetoff|budget2|budget5|budget10)
      local v
      case "$cmd" in
        budgetoff) v=0 ;; budget2) v=2 ;; budget5) v=5 ;; budget10) v=10 ;;
        *) v="${1:-show}" ;;
      esac
      if [ "$v" = "show" ]; then
        echo "daily budget: \$$(cfg_get '.budgetCapUsd' 0)  ·  spent today: \$$(today_spend)"
      else
        [ "$v" = "off" ] && v=0
        cfg_set ".budgetCapUsd=$(printf '%s' "$v" | jq -R 'tonumber? // 0')"
        status_set '{}'
        echo "daily budget set to \$$(cfg_get '.budgetCapUsd' 0)"
      fi ;;

    repos|repo)
      local sub="${1:-list}"; shift 2>/dev/null || true
      case "$sub" in
        list|"") cfg_read | jq -r '.repos[]? | "\(if .enabled != false then "on " else "off" end)  \(.slug)\(if (.provider // "") != "" then "  (\(.provider)\(if (.model // "") != "" then "/" + .model else "" end))" else "" end)"' ;;
        search)  . "$LIB_DIR/discover.sh"; cmd_repos_search "$@" ;;
        add)     cfg_repo_add "$1"; status_set '{}'; echo "added $1" ;;
        rm)      cfg_repo_rm "$1";  status_set '{}'; echo "removed $1" ;;
        enable)  cfg_repo_enable "$1" true;  status_set '{}'; echo "enabled $1" ;;
        disable) cfg_repo_enable "$1" false; status_set '{}'; echo "disabled $1" ;;
        provider)
          # goblin repo provider <slug> <claude|codex|cursor|default> [model]
          local rs="${1:-}" rp="${2:-}" rmodel="${3:-}" rc
          if [ -z "$rs" ] || [ -z "$rp" ]; then
            echo "usage: $GOBLIN_SLUG repo provider <owner/name> <claude|codex|cursor|default> [model]" >&2; return 2
          fi
          cfg_repo_set_provider "$rs" "$rp" "$rmodel"; rc=$?
          case "$rc" in
            0) status_set '{}'
               case "$rp" in default) echo "$rs follows the global provider again" ;;
                 *) echo "$rs is reviewed with $rp${rmodel:+/$rmodel}" ;; esac ;;
            1) echo "$rs is not a watched repo (add it first: $GOBLIN_SLUG repos add $rs)" >&2; return 1 ;;
            *) echo "refused: provider must be claude, codex, cursor or default; model letters, digits and . _ : - only" >&2; return 2 ;;
          esac ;;
        *) echo "usage: $GOBLIN_SLUG repos [list|search|add SLUG|rm SLUG|enable SLUG|disable SLUG|provider SLUG PROVIDER [MODEL]]" >&2; return 2 ;;
      esac ;;

    provider)
      local sub="${1:-which}"; shift 2>/dev/null || true
      . "$LIB_DIR/providers.sh"
      case "$sub" in
        list)
          # The app asks for --json (and --refresh); the text report ignored both, the
          # app could not parse it, and the panel said "no AI CLIs found" with three
          # of them installed and signed in. Probes are live — there is no cache to
          # refresh — so --refresh is accepted and means nothing.
          case "${1:-}" in
            --json|--refresh)
              providers_probe_all | jq -c --arg cur "$(cfg_get '.provider' claude)" \
                --argjson models "$(cfg_get_json '.providers | with_entries(.value |= (.model // ""))' '{}')" \
                'map(. + {current: (.name == $cur), model: ($models[.name] // "")})' ;;
            *) providers_report ;;
          esac ;;
        models) providers_models "${1:-}" "${2:-}" ;;
        use)   providers_set "$1" ;;
        which|"") echo "$(cfg_get '.provider' claude) ($(cfg_get ".providers.$(cfg_get '.provider' claude).model" 'default model'))" ;;
        *) echo "usage: $GOBLIN_SLUG provider [list|models <id>|use <id>|which]" >&2; return 2 ;;
      esac ;;

    fleet)
      local sub="${1:-list}"; shift 2>/dev/null || true
      case "$sub" in
        list|"") cfg_read | jq -r '.fleet[]?' ;;
        add) cfg_set --arg l "$1" 'if (.fleet | index($l)) then . else .fleet += [$l] end'; echo "fleet: $(cfg_read | jq -r '.fleet | join(", ")')" ;;
        rm)  cfg_set --arg l "$1" '.fleet |= map(select(. != $l))'; echo "fleet: $(cfg_read | jq -r '.fleet | join(", ")')" ;;
        status) . "$LIB_DIR/fleet.sh"; cmd_fleet_status "$@" ;;
        *) echo "usage: $GOBLIN_SLUG fleet [list|add LOGIN|rm LOGIN|status [--json] [--refresh]]" >&2; return 2 ;;
      esac ;;

    config)
      local sub="${1:-path}"; shift 2>/dev/null || true
      case "$sub" in
        path|"") echo "$CONFIG" ;;
        get)     cfg_read | jq -r "${1:-.}" ;;
        set)     cfg_set "$1 = $(printf '%s' "$2" | jq -R 'tonumber? // (if . == "true" then true elif . == "false" then false else . end)')" && cfg_read | jq -r "$1" ;;
        edit)    "${EDITOR:-open}" "$CONFIG" ;;
        *) echo "usage: $GOBLIN_SLUG config [get <jq-path>|set <jq-path> <value>|edit|path]" >&2; return 2 ;;
      esac ;;

    log)
      case "${1:-}" in
        -f) tail -f "$LOG" ;;
        -n) tail -n "${2:-50}" "$LOG" ;;
        *)  tail -n 50 "$LOG" ;;
      esac ;;

    agent)
      case "${1:-status}" in
        status) echo "label:    $AGENT_LABEL"
                echo "plist:    $AGENT_PLIST"
                echo "running:  $(agent_running && echo yes || echo no)"
                echo "disabled: $(agent_disabled && echo yes || echo no)" ;;
        install) if agent_install; then echo "scheduled every $(cfg_get '.intervalSeconds' 300)s ($AGENT_LABEL)"
                 else echo "the scheduler did not load — try: $GOBLIN_SLUG doctor" >&2; return 1; fi ;;
        start)  agent_start;  echo "started" ;;
        stop)   agent_stop;   echo "stopped" ;;
        reload) agent_reload; echo "reloaded" ;;
        label)  echo "$AGENT_LABEL" ;;
        *) echo "usage: $GOBLIN_SLUG agent [status|install|start|stop|reload|label]" >&2; return 2 ;;
      esac ;;

    fix-account)
      local want; want="$(goblin_login)"
      [ -z "$want" ] && { echo "no login configured" >&2; return 1; }
      gh auth switch --user "$want" >/dev/null 2>&1 && echo "active github account is now $want"
      status_set '{}' ;;

    run-now)
      nohup "$GOBLIN_APP/bin/$GOBLIN_SLUG" run --scheduled >/dev/null 2>&1 &
      echo "started a run in the background" ;;

    *) echo "$GOBLIN_SLUG: unknown control verb '$cmd'" >&2; return 2 ;;
  esac
}
