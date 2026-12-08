#!/usr/bin/env bash
#
# install.sh — put the Merge Goblin on duty. Safe to re-run; that's the upgrade path.
#
#   ./install.sh                       interactive
#   ./install.sh --non-interactive     accept all defaults
#   ./install.sh --no-agent            don't schedule it
#   ./install.sh --no-app              skip the control panel app
#   ./install.sh --home <dir>          state somewhere other than ~/.goblin

set -uo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SRC/lib/brand.sh"

INTERACTIVE=true; WITH_AGENT=true; WITH_MENU=true
# Off macOS (a headless server) there is no menu bar app, and the schedule is a
# systemd user timer instead of launchd.
IS_MAC=true; [ "$(uname -s)" = "Darwin" ] || { IS_MAC=false; WITH_MENU=false; }
# Git Bash on Windows: the schedule is a Task Scheduler task, and there are no symlinks.
IS_WIN=false; case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) IS_WIN=true ;; esac
GOBLIN_HOME="${GOBLIN_HOME:-$HOME/.$GOBLIN_SLUG}"
while [ $# -gt 0 ]; do
  case "$1" in
    --non-interactive|-y) INTERACTIVE=false; shift ;;
    --no-agent) WITH_AGENT=false; shift ;;
    --no-menu|--no-app) WITH_MENU=false; shift ;;
    --home)     GOBLIN_HOME="$2"; shift 2 ;;
    -h|--help)  sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

# The app is installed into GOBLIN_HOME/app rather than run from the clone: launchd
# cannot read ~/Documents, ~/Desktop and friends under macOS TCC, so a checkout
# there would work by hand and silently fail on a schedule.
APP="$GOBLIN_HOME/app"
export GOBLIN_HOME GOBLIN_APP="$APP"

say()  { printf '%s\n' "$*"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
err()  { printf '  \033[31m✗\033[0m %s\n' "$*"; }
ask() { # ask <prompt> <default>
  [ "$INTERACTIVE" = false ] && { printf '%s' "$2"; return; }
  local a; printf '%s [%s]: ' "$1" "$2" > /dev/tty; read -r a < /dev/tty || true
  printf '%s' "${a:-$2}"
}

printf '\n  %s — %s\n  installing to %s\n\n' "$GOBLIN_NAME" "$GOBLIN_TAGLINE" "$GOBLIN_HOME"

# --- 1. dependencies ------------------------------------------------------
say "dependencies"
missing=""
for c in gh jq git; do
  if command -v "$c" >/dev/null 2>&1; then ok "$c"; else err "$c missing"; missing="$missing $c"; fi
done
if [ -n "$missing" ]; then
  if [ "$IS_MAC" = true ]; then err "install first:  brew install$missing"
  elif [ "$IS_WIN" = true ]; then err "install first:  winget install jqlang.jq GitHub.cli   (git: Git for Windows)"
  else err "install first:  sudo apt install$missing   (gh: https://cli.github.com)"; fi
  exit 1
fi
if ! gh auth status >/dev/null 2>&1; then
  err "gh is not logged in — run: gh auth login"
  exit 1
fi

# --- 2. an AI provider ----------------------------------------------------
say ""; say "ai providers (the Goblin uses a subscription you already have)"
found=""
command -v claude       >/dev/null 2>&1 && { ok "claude";       found="$found claude"; }
command -v codex        >/dev/null 2>&1 && { ok "codex";        found="$found codex"; }
command -v cursor-agent >/dev/null 2>&1 && { ok "cursor-agent"; found="$found cursor"; }
if [ -z "$found" ]; then
  err "no AI CLI found. install at least one:"
  say  "      claude  →  https://claude.ai/code"
  say  "      codex   →  npm i -g @openai/codex   (then: codex login)"
  say  "      cursor  →  curl https://cursor.com/install -fsS | bash"
  exit 1
fi
DEFAULT_PROVIDER="$(printf '%s' "$found" | awk '{print $1}')"

# --- 3. copy the app ------------------------------------------------------
say ""; say "installing"
mkdir -p "$GOBLIN_HOME" "$APP" || { err "cannot create $GOBLIN_HOME"; exit 1; }
# The engine (what launchd runs) lives here, outside ~/Documents where launchd cannot
# read a clone — that TCC restriction is the whole reason it is copied at all. The
# menu bar app carries its own copy of the engine inside the bundle.
# ${APP:?} so an empty APP can never turn this into `rm -rf /lib`.
rm -rf "${APP:?}/lib" "${APP:?}/bin" "${APP:?}/share" "${APP:?}/templates" \
       "${APP:?}/skills" "${APP:?}/app" "${APP:?}/app-tests"
cp -R "$SRC/lib" "$SRC/bin" "$SRC/share" "$SRC/templates" "$SRC/skills" "$APP/" 2>/dev/null
chmod +x "$APP/bin/$GOBLIN_SLUG"
ok "app  → $APP"

# CLI on PATH. ~/.local/bin doesn't need sudo and is on modern macOS PATHs.
BINDIR="$HOME/.local/bin"; mkdir -p "$BINDIR"
if [ "$IS_WIN" = true ]; then
  # Without Developer Mode, Git Bash's `ln -s` silently copies the file, and a copied
  # bin/goblin cannot find the lib/ next to it. A two-line launcher works everywhere.
  rm -f "$BINDIR/$GOBLIN_SLUG"
  { echo '#!/usr/bin/env bash'; printf 'exec bash %q "$@"\n' "$APP/bin/$GOBLIN_SLUG"; } > "$BINDIR/$GOBLIN_SLUG"
  chmod +x "$BINDIR/$GOBLIN_SLUG"
else
  ln -sf "$APP/bin/$GOBLIN_SLUG" "$BINDIR/$GOBLIN_SLUG"
fi
ok "cli  → $BINDIR/$GOBLIN_SLUG"
case ":$PATH:" in
  *":$BINDIR:"*) ;;
  *) warn "$BINDIR is not on your PATH — add to ~/.zshrc:"
     say  "        export PATH=\"\$HOME/.local/bin:\$PATH\"" ;;
esac

# Agent skills (goblin-rounds): linked into every agent's skills folder that exists, so
# "run goblin rounds" works from Claude Code (any account) and Codex alike.
for d in "$HOME/.claude/skills" "$HOME"/.claude-*/skills "$HOME/.agents/skills"; do
  [ -d "$d" ] || continue
  for s in "$APP"/skills/*/; do
    [ -f "$s/SKILL.md" ] || continue
    if [ "$IS_WIN" = true ]; then
      # No symlinks: a copy, replaced whole on every install so it never goes stale.
      # Only a copy this installer made (it carries .goblin-managed) is replaced; a
      # folder of the same name from anywhere else is moved out of the skills folders
      # (where agents would still find it) into GOBLIN_HOME, never deleted.
      dest="$d/$(basename "$s")"
      if [ -e "$dest" ] && [ ! -f "$dest/.goblin-managed" ]; then
        bak="$GOBLIN_HOME/skill-backups/$(basename "$(dirname "$d")")-$(basename "$s")-$(date +%Y%m%d%H%M%S)"
        if mkdir -p "$GOBLIN_HOME/skill-backups" && mv "$dest" "$bak"; then
          warn "skill $(basename "$s"): your own copy in $d is kept at $bak"
        else
          err "skill $(basename "$s"): $dest exists and is not ours — left alone"; continue
        fi
      fi
      rm -rf "${dest:?}"
      cp -R "${s%/}" "$dest" && : > "$dest/.goblin-managed" && ok "skill $(basename "$s") → $d (copy)"
    else
      ln -sfn "${s%/}" "$d/$(basename "$s")" && ok "skill $(basename "$s") → $d"
    fi
  done
done

# --- 4. config ------------------------------------------------------------
. "$APP/lib/paths.sh"; . "$APP/lib/core.sh"; . "$APP/lib/config.sh"
. "$APP/lib/agent.sh"; . "$APP/lib/state.sh"
cfg_ensure; cfg_backfill_defaults

say ""; say "configuration"
CUR_LOGIN="$(cfg_get '.identity.githubLogin' '')"
[ -z "$CUR_LOGIN" ] && CUR_LOGIN="$(gh api user --jq .login 2>/dev/null)"
LOGIN="$(ask "  github login to review as" "$CUR_LOGIN")"
cfg_set --arg l "$LOGIN" '.identity.githubLogin = $l'
ok "reviewing as @$LOGIN"

PROVIDER="$(ask "  which subscription should review" "$(cfg_get '.provider' "$DEFAULT_PROVIDER")")"
cfg_set --arg p "$PROVIDER" '.provider = $p'
ok "provider: $PROVIDER"

if [ -z "$(cfg_repos_enabled)" ]; then
  GUESS=""
  if git rev-parse --git-dir >/dev/null 2>&1; then
    GUESS="$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null || true)"
  fi
  REPO="$(ask "  repo to watch (owner/name, blank to skip)" "$GUESS")"
  [ -n "$REPO" ] && { cfg_repo_add "$REPO"; ok "watching $REPO"; }
fi

# --- 5. migrate -----------------------------------------------------------
if [ -f "$HOME/conductor/prauto.config.json" ] && [ ! -f "$GOBLIN_HOME/.migrated" ]; then
  say ""
  if [ "$(ask "  import history from the old prauto setup? (y/n)" y)" = "y" ]; then
    "$APP/bin/$GOBLIN_SLUG" migrate || true
  fi
fi

# --- 6. scheduler ---------------------------------------------------------
if [ "$WITH_AGENT" = true ]; then
  say ""; say "scheduler"
  INTERVAL="$(cfg_get '.intervalSeconds' 300)"
  if [ "$IS_MAC" = false ]; then
    if [ "$IS_WIN" = true ]; then SCHED_KIND="Task Scheduler task \"$AGENT_TASK\""
    else SCHED_KIND="systemd user timer $AGENT_UNIT.timer"; fi
    if agent_install; then ok "scheduled every ${INTERVAL}s ($SCHED_KIND)"
    else err "the scheduler did not load — try: $GOBLIN_SLUG agent install   then: $GOBLIN_SLUG doctor"; fi
  else
  mkdir -p "$HOME/Library/LaunchAgents"
  sed -e "s|__LABEL__|$AGENT_LABEL|g" \
      -e "s|__CLI__|$APP/bin/$GOBLIN_SLUG|g" \
      -e "s|__GOBLIN_HOME__|$GOBLIN_HOME|g" \
      -e "s|__GOBLIN_APP__|$APP|g" \
      -e "s|__INTERVAL__|$INTERVAL|g" \
      "$APP/templates/launchd.plist.tmpl" > "$AGENT_PLIST"
  if plutil -lint "$AGENT_PLIST" >/dev/null 2>&1; then
    # agent_on retries through the asynchronous bootout (see lib/agent.sh); check
    # the real state afterwards rather than trusting either call.
    agent_stop; agent_on
    if agent_running; then ok "scheduled every ${INTERVAL}s ($AGENT_LABEL)"
    else
      err "the scheduler did not load — nothing will be reviewed until it does"
      say "        try:  $GOBLIN_SLUG agent start     then:  $GOBLIN_SLUG doctor"
    fi
  else
    err "generated plist is invalid: $AGENT_PLIST"
  fi
  fi
fi

# --- 7. menu bar app ------------------------------------------------------
# Built from this checkout with build.sh and swapped into ~/Applications whole, so a
# running app is never modified underneath itself. Ad-hoc signed on this machine:
# no Gatekeeper prompt. (Prefer the notarised download from the releases page if you
# do not want a Swift toolchain.)
if [ "$WITH_MENU" = true ]; then
  say ""; say "menu bar app"
  # shellcheck source=lib/app.sh
  . "$APP/lib/app.sh"
  export GOBLIN_SRC="$SRC"
  if app_install; then
    ok "app  → $APP_BUNDLE"
  else
    warn "the menu bar app did not build — the CLI and 'goblin ui' work without it"
  fi
fi

# --- 8. checkup -----------------------------------------------------------
say ""
"$APP/bin/$GOBLIN_SLUG" doctor || true

cat <<EOF

  $GOBLIN_EMOJI  $GOBLIN_NAME is on duty.

    $GOBLIN_SLUG ui             open the control panel — everything is in there
    $GOBLIN_SLUG status         where things stand
    $GOBLIN_SLUG run --plan     dry run: see what it would post, post nothing
    $GOBLIN_SLUG off / $GOBLIN_SLUG on   master switch
    $GOBLIN_SLUG doctor         diagnose anything odd

  $GOBLIN_NAME reviews as @$LOGIN using your $PROVIDER subscription, posts one
  clearly-labelled automated review per PR, and never approves or blocks.

EOF
