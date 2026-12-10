#!/usr/bin/env bash
# agent.sh — scheduler control (launchd on macOS, a systemd user timer on Linux)
# + gh account helpers.

agent_running() { launchctl print "gui/$(id -u)/${AGENT_LABEL}" >/dev/null 2>&1; }

# Installed is not the same as running, and the menu bar icon depends on the
# difference: "a schedule exists but did not load" is a fault worth a red glyph,
# whereas "no schedule was ever installed" is just a machine that hasn't been set
# up, which doctor already reports. Without this the icon cried wolf on every
# --no-agent install.
agent_installed() { [ -f "$AGENT_PLIST" ]; }

# A persistent `disable` override survives reboots/logins — unlike a plain
# bootout, which the plist re-loads at next login. This is what makes "off"
# actually mean off.
agent_disabled() {
  launchctl print-disabled "gui/$(id -u)" 2>/dev/null \
    | grep -qE "\"${AGENT_LABEL}\"[[:space:]]*=>[[:space:]]*disabled"
}

# Returns non-zero if the job is not loaded when this returns, so callers can say
# so instead of reporting a success that did not happen.
#
# `launchctl bootout` is ASYNCHRONOUS: it returns 0 while the job is still being
# torn down, and a `bootstrap` that lands in that window fails with
#
#     Bootstrap failed: 5: Input/output error
#
# install.sh does stop-then-start on every re-run — which is the documented upgrade
# path — so this raced every single time, and because the error was swallowed with
# `|| true` the installer went on to report the scheduler as installed while the
# machine had no scheduler at all. Reviews then silently stopped until someone
# noticed and ran `goblin agent start` by hand. Retry until the old job is really
# gone rather than guessing at a sleep.
agent_start() {
  local uid i=0; uid="$(id -u)"
  launchctl enable "gui/$uid/${AGENT_LABEL}" 2>/dev/null || true
  while [ "$i" -lt 25 ]; do
    launchctl bootstrap "gui/$uid" "$AGENT_PLIST" 2>/dev/null && return 0
    # Already loaded is a success, not a failure: bootstrap refuses a label that is
    # present, and a caller asking for "started" wants exactly that state.
    agent_running && return 0
    sleep 0.2; i=$((i + 1))
  done
  return 1
}

agent_stop() {
  launchctl bootout "gui/$(id -u)/${AGENT_LABEL}" 2>/dev/null \
    || launchctl bootout "gui/$(id -u)" "$AGENT_PLIST" 2>/dev/null || true
}

agent_off() { agent_stop; launchctl disable "gui/$(id -u)/${AGENT_LABEL}" 2>/dev/null || true; }
agent_on()  { launchctl enable "gui/$(id -u)/${AGENT_LABEL}" 2>/dev/null || true; agent_start; }
# No sleep here any more: agent_start waits for the bootout to finish and retries,
# which is both more reliable than one second and faster when the job is already gone.
agent_reload() { agent_stop; agent_start; }

# agent_install — write the launchd plist for THIS copy of the engine and load it.
#
# install.sh does the same for a source install. This exists for everyone else: the
# app, a Homebrew cask and a downloaded disk image carry the engine inside the bundle
# and never run install.sh, so without it nothing would ever watch their repos.
# The plist points at wherever this engine lives. For an app in /Applications that
# path survives updates (the bundle is replaced whole); an app run from ~/Downloads
# or ~/Documents may be unreadable to launchd, which is why doctor checks it.
agent_install() {
  local cli="$GOBLIN_APP/bin/$GOBLIN_SLUG" interval
  [ -f "$TEMPLATE_DIR/launchd.plist.tmpl" ] || { echo "launchd template missing" >&2; return 1; }
  interval="$(cfg_get '.intervalSeconds' 300)"
  mkdir -p "$(dirname "$AGENT_PLIST")" || return 1
  sed -e "s|__LABEL__|$AGENT_LABEL|g" \
      -e "s|__CLI__|$cli|g" \
      -e "s|__GOBLIN_HOME__|$GOBLIN_HOME|g" \
      -e "s|__GOBLIN_APP__|$GOBLIN_APP|g" \
      -e "s|__INTERVAL__|$interval|g" \
      "$TEMPLATE_DIR/launchd.plist.tmpl" > "$AGENT_PLIST"
  if ! plutil -lint "$AGENT_PLIST" >/dev/null 2>&1; then
    rm -f "$AGENT_PLIST"; echo "generated plist is invalid" >&2; return 1
  fi
  agent_stop; agent_on
  agent_running
}

# --- Linux: a systemd user timer ---------------------------------------------
# Same verbs, same meaning: "off" is `disable` (survives reboots), "pause" is a stop.
# The timer only runs while the user has a systemd instance: on a server that nobody
# stays logged into, `loginctl enable-linger $USER` once (doctor says so).
if [ "$(uname -s)" != "Darwin" ]; then
  _agent_sd() { systemctl --user "$@" 2>/dev/null; }
  agent_running()  { _agent_sd is-active --quiet "${AGENT_UNIT}.timer"; }
  agent_disabled() { [ -f "$AGENT_PLIST" ] && ! _agent_sd is-enabled --quiet "${AGENT_UNIT}.timer"; }
  agent_start()    { _agent_sd daemon-reload; _agent_sd start "${AGENT_UNIT}.timer"; agent_running; }
  agent_stop()     { _agent_sd stop "${AGENT_UNIT}.timer"; return 0; }
  agent_off()      { _agent_sd disable --now "${AGENT_UNIT}.timer"; return 0; }
  agent_on()       { _agent_sd daemon-reload; _agent_sd enable --now "${AGENT_UNIT}.timer"; agent_running; }
  agent_install() {
    local cli="$GOBLIN_APP/bin/$GOBLIN_SLUG" interval dir
    interval="$(cfg_get '.intervalSeconds' 300)"
    case "$interval" in ''|*[!0-9]*) interval=300 ;; esac
    dir="$(dirname "$AGENT_PLIST")"; mkdir -p "$dir" || return 1
    # %h is systemd's home directory; the paths are quoted for spaces.
    cat > "$dir/${AGENT_UNIT}.service" <<UNIT
[Unit]
Description=$GOBLIN_NAME: review pull requests

[Service]
Type=oneshot
# The installer's PATH, so the timer finds the same claude / codex / cursor-agent the
# person does (npm and ~/.local installs are not on systemd's default PATH).
Environment="GOBLIN_HOME=$GOBLIN_HOME" "GOBLIN_APP=$GOBLIN_APP" "PATH=$PATH"
ExecStart=/bin/bash "$cli" run --scheduled
Nice=10
IOSchedulingClass=idle
StandardOutput=append:$GOBLIN_HOME/scheduler.log
StandardError=append:$GOBLIN_HOME/scheduler.log
UNIT
    cat > "$AGENT_PLIST" <<UNIT
[Unit]
Description=$GOBLIN_NAME: every ${interval}s

[Timer]
OnBootSec=120
OnUnitActiveSec=$interval
Persistent=true

[Install]
WantedBy=timers.target
UNIT
    agent_on
  }
fi

# --- Windows (Git Bash): a Task Scheduler task -------------------------------
# The task runs `conhost --headless bash <launcher>`: headless so no console window
# flashes over whatever the person is doing every few minutes, and a launcher because
# Task Scheduler starts with the Windows PATH, which has no /usr/bin and none of the
# person's npm or ~/.local installs. "off" disables the task (survives reboots).
# There is no separate pause: `goblin pause` sets enabled=false, which the run obeys.
# `schedulerWrapper` (e.g. "heavy", a machine-wide slot limiter) prefixes the run when
# a review may be due and the wrapper is on PATH; otherwise the run goes unwrapped.
if goblin_is_windows; then
  _agent_ps() { # _agent_ps <powershell script> — values travel in GOBLIN_TASK* env vars
    # Any error stops the script, so a change Windows refuses exits nonzero, and that
    # status is returned: "off" must never report success while the task still runs.
    local out rc
    out="$(GOBLIN_TASK="$AGENT_TASK" MSYS2_ARG_CONV_EXCL='*' \
      powershell.exe -NoProfile -NonInteractive -Command "\$ErrorActionPreference = 'Stop'; $1" 2>/dev/null)"
    rc=$?
    out="${out//$'\r'/}"
    [ -n "$out" ] && printf '%s\n' "$out"
    return "$rc"
  }
  _agent_state() {
    _agent_ps '(Get-ScheduledTask -TaskName $env:GOBLIN_TASK -ErrorAction SilentlyContinue).State'
  }
  agent_running()  { case "$(_agent_state)" in Ready|Running|Queued) return 0 ;; esac; return 1; }
  agent_disabled() { [ -f "$AGENT_PLIST" ] && [ "$(_agent_state)" = "Disabled" ]; }
  agent_start()    { _agent_ps 'Enable-ScheduledTask -TaskName $env:GOBLIN_TASK | Out-Null' >/dev/null || return 1; agent_running; }
  agent_stop()     { return 0; }
  agent_off()      { _agent_ps 'Disable-ScheduledTask -TaskName $env:GOBLIN_TASK | Out-Null' >/dev/null; }
  agent_on()       { agent_start; }
  # _agent_precheck — prints goblin_nothing_due for the launcher: true only when every
  # enabled repo was listed and no open PR passes the engine's free gates (draft,
  # ledger, reviewMine, fleet review request; any non-draft when fleetAssignment is
  # off) unreviewed. Anything uncertain (no config, gh or jq failing) is "may be due".
  _agent_precheck() {
    cat <<'PRECHECK'
goblin_nothing_due() {
  local cfg="$GOBLIN_HOME/config.json" ledger="$GOBLIN_HOME/ledger" slugs slug prs keys k
  [ -f "$cfg" ] && command -v jq >/dev/null 2>&1 && command -v gh >/dev/null 2>&1 || return 1
  slugs="$(jq -r '.repos[]? | select(.enabled) | .slug' "$cfg")" || return 1
  for slug in $slugs; do
    prs="$(gh pr list --repo "$slug" --state open --limit 100 \
        --json number,headRefOid,isDraft,author,reviewRequests 2>/dev/null)" || return 1
    jq -e 'type == "array"' <<< "$prs" >/dev/null 2>&1 || return 1
    keys="$(jq -r --slurpfile c "$cfg" '
          ($c[0]) as $c | ($c.identity.githubLogin // "") as $me
          | (($c.fleet // []) | if length == 0 then [$me] else . end) as $fleet
          | (($c.reviewMine // "off") | . == "hold" or . == "post") as $mine
          | .[] | (.author.login // "") as $a
          | (($me != "" and $a == $me) and $mine) as $own
          | select((.isDraft | not) or ($own and ($c.reviewMineDrafts == true)))
          | select($own or ($c.fleetAssignment == false)
              or any(.reviewRequests[]?; .__typename == "Team"
                     or ((.login // "") as $l | $l != $a and ($fleet | index($l)))))
          | "\(.number):\(.headRefOid)"' <<< "$prs")" || return 1
    while IFS= read -r k; do
      [ -z "$k" ] && continue
      grep -qxF "$k" "$ledger" 2>/dev/null || return 1
    done <<< "$keys"
  done
  return 0
}
PRECHECK
  }
  agent_install() {
    local cli="$GOBLIN_APP/bin/$GOBLIN_SLUG" interval wrap prev off=""
    interval="$(cfg_get '.intervalSeconds' 300)"
    case "$interval" in ''|*[!0-9]*) interval=300 ;; esac
    # Task Scheduler repeats every 1 minute to 31 days; anything outside is clamped.
    [ "$interval" -lt 60 ] && interval=60
    [ "$interval" -gt 2678400 ] && interval=2678400
    wrap="$(cfg_get '.schedulerWrapper' '')"
    mkdir -p "$(dirname "$AGENT_PLIST")" || return 1
    # The new launcher goes live only once Windows accepts the task, so a refused
    # reinstall leaves the running task with the launcher it had.
    {
      echo '#!/usr/bin/env bash'
      echo "# Written by '$GOBLIN_SLUG agent install'. Task Scheduler (\"$AGENT_TASK\") runs this every ${interval}s."
      printf 'export GOBLIN_HOME=%q GOBLIN_APP=%q\n' "$GOBLIN_HOME" "$GOBLIN_APP"
      printf 'export PATH=%q\n' "$PATH"
      if [ -n "$wrap" ]; then
        # Waiting for a wrapper slot only pays when a review is due, so a free precheck
        # (one `gh pr list` per repo) decides; it errs toward the wrapper. A wrapper
        # missing from PATH is skipped rather than failing every run.
        _agent_precheck
        printf 'if command -v %q >/dev/null 2>&1 && ! goblin_nothing_due; then\n' "${wrap%% *}"
        echo '  echo "[$(date "+%F %T")] scheduler: a review may be due, waiting for the wrapper" >> "$GOBLIN_HOME/scheduler.log"'
        # A wrapper may be a native program, so bash goes by its Windows path.
        printf '  exec %s "$(cygpath -w "$BASH" 2>/dev/null || echo "$BASH")" %q run --scheduled >> "$GOBLIN_HOME/scheduler.log" 2>&1\n' "$wrap" "$cli"
        echo 'fi'
      fi
      printf 'exec "$BASH" %q run --scheduled >> "$GOBLIN_HOME/scheduler.log" 2>&1\n' "$cli"
    } > "$AGENT_PLIST.new" || { rm -f "$AGENT_PLIST.new"; return 1; }
    # Re-installing (to apply a new interval or wrapper) must not undo `goblin off`.
    prev="$(_agent_state)"; [ "$prev" = "Disabled" ] && off=1
    GOBLIN_TASK_BASH="$(cygpath -w "$BASH")" GOBLIN_TASK_SCRIPT="$(cygpath -w "$AGENT_PLIST")" \
    GOBLIN_TASK_EVERY="$interval" GOBLIN_TASK_OFF="$off" \
    GOBLIN_TASK_DESC="$GOBLIN_NAME: review pull requests every ${interval}s" \
      _agent_ps '
        $a = New-ScheduledTaskAction -Execute "conhost.exe" -Argument ("--headless `"" + $env:GOBLIN_TASK_BASH + "`" `"" + $env:GOBLIN_TASK_SCRIPT + "`"")
        $t = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Seconds ([int]$env:GOBLIN_TASK_EVERY))
        $s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 2)
        if ($env:GOBLIN_TASK_OFF -eq "1") { $s.Enabled = $false }
        Register-ScheduledTask -TaskName $env:GOBLIN_TASK -Description $env:GOBLIN_TASK_DESC -Action $a -Trigger $t -Settings $s -Force | Out-Null' >/dev/null \
      || { rm -f "$AGENT_PLIST.new"; echo "Task Scheduler refused the task \"$AGENT_TASK\"" >&2; return 1; }
    mv -f "$AGENT_PLIST.new" "$AGENT_PLIST" || return 1
    [ -n "$off" ] && return 0   # registered, and still off as the person left it
    agent_running
  }
  # agent_remove — unregister the task (uninstall.sh), so Windows stops trying to run it.
  agent_remove() {
    _agent_ps 'Unregister-ScheduledTask -TaskName $env:GOBLIN_TASK -Confirm:$false -ErrorAction SilentlyContinue' >/dev/null
  }
fi

# --- github identity ------------------------------------------------------

# The account gh would use by default. Read offline from hosts.yml — no network,
# safe to call on every menu render.
gh_active_account() {
  awk '/^github\.com:/{f=1; next} /^[^[:space:]]/{f=0} f && $1=="user:"{print $2; exit}' \
    "$HOME/.config/gh/hosts.yml" 2>/dev/null
}

# Pin GH_TOKEN to OUR login rather than whatever account happens to be active.
# A second gh account becoming active silently makes `@me` resolve to the wrong
# user and every run finds nothing — this happened three times before the pin.
gh_pin_token() {
  local want="${1:-}"
  [ -z "$want" ] && want="$(goblin_login)"
  local tok
  tok="$(gh auth token --user "$want" 2>/dev/null)"
  [ -z "$tok" ] && tok="$(gh auth token 2>/dev/null)"
  [ -z "$tok" ] && return 1
  export GH_TOKEN="$tok"
  GOBLIN_LOGIN="$want"
  return 0
}

# Verify the pinned token really is who we think, so we never review as someone else.
gh_assert_identity() {
  local want="${1:-$GOBLIN_LOGIN}" actual
  actual="$(gh api user --jq .login 2>/dev/null)"
  [ -z "$want" ] && return 0
  [ "$actual" = "$want" ]
}

# Pin the token and confirm the identity, without any of the engine's git
# plumbing. Read-only commands — `inbox`, the panel's queries — need a correctly
# scoped token but have no business exporting a GIT_CONFIG URL rewrite into their
# environment, and they must not have to source the whole engine to get one.
engine_auth_lite() {
  command -v gh >/dev/null 2>&1 || return 1
  GOBLIN_LOGIN="$(goblin_login)"
  gh_pin_token "$GOBLIN_LOGIN" || return 1
  gh_assert_identity "$GOBLIN_LOGIN" || return 1
  return 0
}
