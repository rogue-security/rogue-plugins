#!/usr/bin/env bash
# Rogue Security - Grok CLI (Grok Build) hook installer.
# Per user: copies the bridge to $GROK_HOME/rogue-security (default ~/.grok) and writes
# $GROK_HOME/hooks/rogue-security.json, which Grok loads beside the user's own hook files.
# --managed (root, macOS/Linux): copies the bridge to a root-owned folder and writes the
# hooks into /etc/grok/managed_config.toml, which Grok runs before folder trust and under
# allow_managed_hooks_only. That file is written only when absent or already Rogue's.
#
# Usage: bash install.sh [--managed] [--uninstall | --status]
set -u

EVENTS="SessionStart UserPromptSubmit PreToolUse PostToolUse PostToolUseFailure Stop SubagentStart SubagentStop"
MARKER='# Managed by Rogue Security. install.sh --grok-build --managed rewrites this file; keep other hooks elsewhere.'
MODE=install; MANAGED=0

die() { echo "$*" >&2; exit 1; }

for arg in "$@"; do
  case "$arg" in
    --managed) MANAGED=1 ;;
    --status|--uninstall) MODE="$arg" ;;
    *) die "usage: bash install.sh [--managed] [--uninstall | --status]" ;;
  esac
done
case "$(uname -s)" in Darwin|Linux) ;; *) die "Grok CLI hook installation supports macOS and Linux only; use install.ps1 on Windows" ;; esac

if [ "$MANAGED" = 1 ]; then
  case "$(uname -s)" in Darwin) ROOT=/Library/Rogue/grok-bridge ;; *) ROOT=/opt/rogue/grok-bridge ;; esac
  CONFIG=/etc/grok/managed_config.toml
  # Fixed PATH and no BASH_ENV/ENV, so a user's environment cannot redirect the managed hooks.
  RUNNER='/usr/bin/env -u BASH_ENV -u ENV PATH=/usr/bin:/bin:/usr/sbin:/sbin ROGUE_HOOK_SOURCE=managed /bin/sh'
else
  GROK_DIR="${GROK_HOME:-$HOME/.grok}"
  case "$GROK_DIR" in /*) ;; *) die "GROK_HOME must be an absolute path: $GROK_DIR" ;; esac
  ROOT="$GROK_DIR/rogue-security"
  CONFIG="$GROK_DIR/hooks/rogue-security.json"
  RUNNER='sh'
fi
# The bridge path lands quoted inside JSON or TOML strings, and Grok expands $VAR in hook commands.
case "$ROOT" in *[\"\\\$\`]*|*[[:cntrl:]]*) die "Unsupported character in $ROOT" ;; esac

render_json() {
  local sep='' e
  printf '{\n  "hooks": {'
  for e in $EVENTS; do
    printf '%s\n    "%s": [{"hooks": [{"type": "command", "command": "%s \\"%s/scripts/hook.sh\\" %s", "timeout": 15}]}]' "$sep" "$e" "$RUNNER" "$ROOT" "$e"
    sep=','
  done
  printf '\n  }\n}\n'
}

render_toml() {
  local e
  for e in $EVENTS; do
    printf "\n[[hooks.%s]]\nhooks = [{ type = \"command\", command = '%s \"%s/scripts/hook.sh\" %s', timeout = 15 }]\n" "$e" "$RUNNER" "$ROOT" "$e"
  done
}

render() { if [ "$MANAGED" = 1 ]; then printf '%s\n' "$MARKER"; render_toml; else render_json; fi; }
# The per-user hooks file is Rogue's by its name; the shared managed file only by its first line.
rogue_owned() { [ "$MANAGED" = 0 ] || [ ! -e "$CONFIG" ] || head -n 1 "$CONFIG" | grep -q '^# Managed by Rogue Security'; }

if [ "$MODE" = --status ]; then
  for f in plugin.json scripts/hook.sh scripts/install-id.sh scripts/env-file.sh scripts/actor.sh scripts/git-identity.sh scripts/ship-logs.sh; do
    [ -r "$ROOT/$f" ] || die "Missing $ROOT/$f"
  done
  [ -f "$CONFIG" ] || die "Missing $CONFIG"
  render | cmp -s - "$CONFIG" || die "Missing or modified Rogue hooks in $CONFIG"
  if [ "$MANAGED" = 1 ]; then
    echo "Grok CLI managed hooks installed in $CONFIG. Start a new grok session to verify live traffic."
  else
    echo "Grok CLI hooks installed in $CONFIG. Interactive sessions run them only in folders you trust (/hooks-trust); grok -p and your home folder count as trusted."
  fi
  exit 0
fi

[ "$MANAGED" = 0 ] || [ "$(id -u)" = 0 ] || die "--managed must run as root."
PARENT="$(dirname "$ROOT")"
# Every user's grok reads the managed hooks and runs the bridge, whatever root's umask.
[ "$MANAGED" = 0 ] || umask 022
mkdir -p "$PARENT" "$(dirname "$CONFIG")" || die "Cannot create $PARENT or $(dirname "$CONFIG")"
# One installer at a time, so a concurrent run cannot lose the bridge's env file.
LOCK="$PARENT/.rogue-security.lock"
mkdir "$LOCK" 2>/dev/null || die "Another Grok CLI installer is running, or a previous run was interrupted. If none is running, remove $LOCK and retry."
NEW="$PARENT/.rogue-security.new-$$"
TMP="$(dirname "$CONFIG")/.rogue-security.tmp-$$"
trap 'rm -rf "$NEW" "$NEW.old" "$TMP" "$LOCK"' EXIT

if [ "$MODE" = --uninstall ]; then
  if rogue_owned; then rm -f "$CONFIG" || die "Cannot remove $CONFIG"
  else echo "Left $CONFIG: it is not Rogue's. Remove Rogue's hook entries from it by hand." >&2; fi
  rm -rf "$ROOT" || die "Cannot remove $ROOT"
  echo "Removed Rogue Grok CLI hooks and their bridge; ~/.rogue-env, /etc/rogue/env and Grok settings preserved."
  exit 0
fi

SOURCE="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
[ ! -e "$ROOT" ] || [ -d "$ROOT" ] || die "Refusing non-directory: $ROOT"
if [ "$SOURCE" != "$ROOT" ]; then
  # Stage beside the destination, then swap, so Grok never runs a half-copied bridge.
  umask 022
  mkdir "$NEW" && cp -R "$SOURCE/plugin.json" "$SOURCE/scripts" "$NEW/" || die "Cannot copy the bridge to $NEW"
  if [ "$MANAGED" = 1 ]; then chown -R 0:0 "$NEW" || die "Cannot hand $NEW to root"; else chmod -R go-w "$NEW"; fi
  # An update keeps a credential file placed in the bridge folder.
  [ ! -f "$ROOT/env" ] || cp -p "$ROOT/env" "$NEW/env" || die "Cannot keep $ROOT/env"
  if [ -d "$ROOT" ]; then mv "$ROOT" "$NEW.old" || die "Cannot replace $ROOT"; fi
  [ ! -e "$ROOT" ] && mv "$NEW" "$ROOT" || { [ -d "$NEW.old" ] && [ ! -e "$ROOT" ] && mv "$NEW.old" "$ROOT"; die "Cannot install $ROOT"; }
fi

if ! rogue_owned; then
  { echo "$CONFIG exists and is not Rogue's, so it was left unchanged. The bridge is in $ROOT."
    echo "Merge these hooks into $CONFIG, then start a new grok session:"
    render_toml; } >&2
  exit 1
fi
# Grok reads every *.json in its hooks folder and managed_config.toml as written, so the file appears complete, by rename.
{ render > "$TMP" && chmod 644 "$TMP" && mv -f "$TMP" "$CONFIG"; } || die "Cannot write $CONFIG"
echo "Installed Rogue Grok CLI hooks in $CONFIG (bridge in $ROOT). Start a new grok session."
