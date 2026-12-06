#!/usr/bin/env bash
# Rogue Security - OpenCode installer (V1 `opencode`, V2 `opencode2`).
# Per user: writes <config>/plugins/rogue-security.js, which both lines load, and the bridge folder
# <config>/rogue-security. <config> is $OPENCODE_CONFIG_DIR, else $XDG_CONFIG_HOME/opencode, else
# ~/.config/opencode. Skipped when the managed copy is installed.
# --managed (root): copies the bridge, the plugin (id rogue.managed) and its own rogue-hook binary to
# <managed>/rogue-security and adds "./rogue-security/plugin" to the "plugin" list of the managed
# opencode.json(c), merged into an existing file. Removes a per-user copy from each home it finds.
# <managed> is /Library/Application Support/opencode or /etc/opencode ($OPENCODE_TEST_MANAGED_CONFIG_DIR in tests).
# Both need rogue-hook at least the version pinned in rogue-hook.json; it is installed or updated when
# older, and the installer fails without it.
#
# Usage: bash install.sh [--managed] [--uninstall | --status]
set -u

MODE=install; MANAGED=0
ENTRY='"./rogue-security/plugin"'

die() { echo "$*" >&2; exit 1; }

for arg in "$@"; do
  case "$arg" in
    --managed) MANAGED=1 ;;
    --status|--uninstall) MODE="$arg" ;;
    *) die "usage: bash install.sh [--managed] [--uninstall | --status]" ;;
  esac
done
case "$(uname -s)" in Darwin|Linux) ;; *) die "Use install.ps1 on Windows." ;; esac

SOURCE="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"
PIN="$(sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([0-9][0-9.]*\)".*/\1/p' "$SOURCE/rogue-hook.json" 2>/dev/null | head -n 1)"
[ -n "$PIN" ] || die "Missing or unreadable $SOURCE/rogue-hook.json"

if [ -n "${OPENCODE_TEST_MANAGED_CONFIG_DIR:-}" ]; then MANAGED_DIR="$OPENCODE_TEST_MANAGED_CONFIG_DIR"
elif [ "$(uname -s)" = Darwin ]; then MANAGED_DIR="/Library/Application Support/opencode"
else MANAGED_DIR=/etc/opencode; fi
MANAGED_ROOT="$MANAGED_DIR/rogue-security"

if [ "$MANAGED" = 1 ]; then
  CONFIG_DIR="$MANAGED_DIR"
  ROOT="$MANAGED_ROOT"
  BIN="$ROOT/bin/rogue-hook"
else
  if [ -n "${OPENCODE_CONFIG_DIR:-}" ]; then CONFIG_DIR="$OPENCODE_CONFIG_DIR"
  else CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"; fi
  ROOT="$CONFIG_DIR/rogue-security"
  PLUGIN_FILE="$CONFIG_DIR/plugins/rogue-security.js"
  BIN="$HOME/.rogue/bin/rogue-hook"
fi
case "$CONFIG_DIR" in /*) ;; *) die "The OpenCode config directory must be an absolute path: $CONFIG_DIR" ;; esac

bin_version() { "$1" --version 2>/dev/null </dev/null | sed -n 's/^rogue-hook \([0-9][0-9.]*\).*/\1/p' | head -n 1; }
# version_at_least <version> <minimum>, numeric on each of the three parts.
version_at_least() {
  awk -v a="$1" -v b="$2" 'BEGIN { split(a, x, "."); split(b, y, "."); for (i = 1; i <= 3; i++) { if (x[i] + 0 > y[i] + 0) exit 0; if (x[i] + 0 < y[i] + 0) exit 1 } exit 0 }'
}
binary_ok() { local v; v="$(bin_version "$1")"; [ -n "$v" ] && version_at_least "$v" "$PIN"; }
# Root runs an existing managed binary only when root owns it and no one else can write it.
root_owned() { [ -n "$(find "$1" -prune -user 0 ! -perm -020 ! -perm -002 2>/dev/null)" ]; }
# rogue_dir_chain_is_protected: no other user can swap a directory from here up to /.
. "$SOURCE/scripts/env-file.sh" || die "Missing $SOURCE/scripts/env-file.sh"

# The managed config file: the existing opencode.json or opencode.jsonc, else a new opencode.json.
managed_config() {
  local f
  for f in "$MANAGED_DIR/opencode.json" "$MANAGED_DIR/opencode.jsonc"; do [ -f "$f" ] && { echo "$f"; return; }; done
  echo "$MANAGED_DIR/opencode.json"
}

# Adds ENTRY to the top-level "plugin" list of a JSON or JSONC file, keeping everything else as written.
add_entry() {
  awk -v entry="$ENTRY" 'BEGIN { RS = "\001" } { t = t $0 } END {
    n = length(t); d = 0; str = 0; esc = 0; lc = 0; bc = 0; open = 0; arr = 0; key = ""; colon = ""; afterkey = 0
    for (i = 1; i <= n; i++) {
      c = substr(t, i, 1)
      if (lc) { if (c == "\n") lc = 0; continue }
      if (bc) { if (c == "*" && substr(t, i + 1, 1) == "/") { bc = 0; i++ } continue }
      if (str) {
        if (esc) esc = 0
        else if (c == "\\") esc = 1
        else if (c == "\"") { str = 0; if (d == 1) { key = substr(t, start + 1, i - start - 1); afterkey = 1 } }
        continue
      }
      if (c == "/" && substr(t, i + 1, 1) == "/") { lc = 1; i++; continue }
      if (c == "/" && substr(t, i + 1, 1) == "*") { bc = 1; i++; continue }
      if (c == "\"") { str = 1; start = i; continue }
      if (c ~ /[ \t\r\n]/) continue
      if (c == ":") { colon = (d == 1 && afterkey) ? key : ""; afterkey = 0; continue }
      if (c == "{" || c == "[") {
        if (d == 0 && c == "{" && !open) open = i
        if (d == 1 && c == "[" && colon == "plugin" && !arr) arr = i
        d++; colon = ""; afterkey = 0; continue
      }
      if (c == "}" || c == "]") d--
      colon = ""; afterkey = 0
    }
    if (arr) { at = arr; ins = entry (substr(t, arr + 1) ~ /^[ \t\r\n]*\]/ ? "" : ", ") }
    else if (open) { at = open; ins = "\n  \"plugin\": [" entry "]" (substr(t, open + 1) ~ /^[ \t\r\n]*\}/ ? "\n" : ",") }
    else exit 2
    printf "%s%s%s", substr(t, 1, at), ins, substr(t, at + 1)
  }' "$1"
}

# Removes ENTRY, and the "plugin" line add_entry put before other keys. A list that was there keeps its "[]".
remove_entry() {
  awk -v entry="$ENTRY" 'BEGIN { RS = "\001" } { t = t $0 } END {
    e = entry; gsub(/[.\/]/, "\\\\&", e)
    gsub("\n  \"plugin\": \\[" e "\\],", "", t)
    gsub(e "[ \t\r\n]*,[ \t]*", "", t)
    gsub(",[ \t\r\n]*" e, "", t)
    gsub(e, "", t)
    printf "%s", t
  }' "$1"
}

# The config loads the plugin; a commented-out entry doesn't.
# JSONC without its comments; strings are copied whole so a "//" inside one survives.
strip_comments() {
  awk 'BEGIN { RS = "\001" } {
    n = length($0); i = 1; out = ""
    while (i <= n) {
      c = substr($0, i, 1); two = substr($0, i, 2)
      if (c == "\"") {
        j = i + 1
        while (j <= n && substr($0, j, 1) != "\"") j += (substr($0, j, 1) == "\\") ? 2 : 1
        out = out substr($0, i, j - i + 1); i = j + 1
      } else if (two == "//") {
        while (i <= n && substr($0, i, 1) != "\n") i++
      } else if (two == "/*") {
        k = index(substr($0, i + 2), "*/"); i = k ? i + k + 3 : n + 1
      } else { out = out c; i++ }
    }
    printf "%s", out
  }' "$1"
}
registered() { [ -f "$1" ] && strip_comments "$1" 2>/dev/null | grep -qF "$ENTRY"; }
# The managed copy counts only while it is complete and the managed config still loads it.
managed_present() { [ -f "$MANAGED_ROOT/plugin/index.js" ] && [ -x "$MANAGED_ROOT/bin/rogue-hook" ] && registered "$(managed_config)"; }

# Per-user copies under every home this root can see, unless a path component is a link. Tests: $HOME only.
remove_user_copies() {
  local h c
  if [ -n "${OPENCODE_TEST_MANAGED_CONFIG_DIR:-}" ]; then set -- "$HOME"; else set -- /Users/* /home/* /root; fi
  for h in "$@"; do
    c="$h/.config/opencode"
    [ -d "$c" ] && [ ! -L "$h/.config" ] && [ ! -L "$c" ] || continue
    if [ -f "$c/plugins/rogue-security.js" ] && [ ! -L "$c/plugins" ] && grep -q '^const ID = "rogue-security"$' "$c/plugins/rogue-security.js"; then
      rm -f "$c/plugins/rogue-security.js" && echo "Removed the per-user copy in $c (the managed copy covers it)."
      [ -L "$c/rogue-security" ] || rm -rf "$c/rogue-security"
    fi
  done
}

if [ "$MODE" = --status ]; then
  if [ "$MANAGED" = 0 ] && managed_present; then
    echo "The managed OpenCode copy is installed in $MANAGED_ROOT; the per-user copy is not used. Run --managed --status."
    exit 0
  fi
  [ -r "$ROOT/plugin.json" ] || die "Missing $ROOT/plugin.json"
  if [ "$MANAGED" = 1 ]; then
    grep -q '^const ID = "rogue.managed"$' "$ROOT/plugin/index.js" 2>/dev/null || die "Missing or modified $ROOT/plugin/index.js"
    registered "$(managed_config)" || die "$(managed_config) does not load $ENTRY"
  else
    grep -q '^const ID = "rogue-security"$' "$PLUGIN_FILE" 2>/dev/null || die "Missing or modified $PLUGIN_FILE"
  fi
  # Root runs the managed binary only when no other user can have replaced it.
  [ "$MANAGED" = 0 ] || { root_owned "$BIN" && rogue_dir_chain_is_protected "${BIN%/*}"; } || die "$BIN or a folder above it can be changed by users other than root."
  binary_ok "$BIN" || die "$BIN is missing or older than rogue-hook $PIN."
  echo "OpenCode protection installed ($([ "$MANAGED" = 1 ] && echo managed || echo per user), rogue-hook $(bin_version "$BIN")). Start a new OpenCode session."
  exit 0
fi

if [ "$MANAGED" = 1 ]; then
  [ "$(id -u)" = 0 ] || die "--managed must run as root."
  # Every user's OpenCode reads the managed config and runs the binary, whatever root's umask.
  umask 022
elif [ "$MODE" = install ] && managed_present; then
  echo "The managed OpenCode copy is installed in $MANAGED_ROOT, so no per-user copy is installed."
  exit 0
fi

mkdir -p "$CONFIG_DIR" || die "Cannot create $CONFIG_DIR"
# Every user loads the managed folder's config, so no other user may add files to it or swap it or a folder above it.
[ "$MANAGED" = 0 ] || { root_owned "$CONFIG_DIR" && rogue_dir_chain_is_protected "$CONFIG_DIR"; } || die "$CONFIG_DIR or a folder above it can be changed by users other than root."
# One installer at a time, so a concurrent run cannot lose the bridge's env file.
LOCK="$CONFIG_DIR/.rogue-security.lock"
# A lock left by a killed run is taken over after 10 minutes, so Fleet retries and updates are not stuck behind it.
[ -z "$(find "$LOCK" -maxdepth 0 -mmin +10 2>/dev/null)" ] || rm -rf "$LOCK"
mkdir "$LOCK" 2>/dev/null || die "Another OpenCode installer is running, or a previous run was interrupted. If none is running, remove $LOCK and retry."
NEW="$CONFIG_DIR/.rogue-security.new-$$"
TMP="$CONFIG_DIR/.rogue-security.tmp-$$"
OUTCOME="$CONFIG_DIR/.rogue-security.outcome-$$"
MHOME="$CONFIG_DIR/.rogue-security.home-$$"
# Until the new bridge is published, a failure puts the previous one back.
PUBLISHED=0
cleanup() {
  if [ "$PUBLISHED" = 0 ] && [ -d "$NEW.old" ]; then
    { rm -rf "$ROOT" && mv "$NEW.old" "$ROOT"; } || echo "Could not restore $ROOT; the previous bridge is kept in $NEW.old." >&2
  fi
  [ -d "$NEW.old" ] && [ "$PUBLISHED" = 0 ] || rm -rf "$NEW.old"
  rm -rf "$NEW" "$TMP" "$OUTCOME" "$MHOME" "$LOCK"
}
trap cleanup EXIT

if [ "$MODE" = --uninstall ]; then
  if [ "$MANAGED" = 1 ]; then
    CONFIG="$(managed_config)"
    # A config a user created or may write is removed, not rewritten: a root-owned copy would promote it.
    if [ -f "$CONFIG" ] && ! root_owned "$CONFIG"; then rm -f "$CONFIG" || die "Cannot remove $CONFIG"
    elif [ -f "$CONFIG" ] && registered "$CONFIG"; then
      { remove_entry "$CONFIG" > "$TMP" && chmod 644 "$TMP" && mv -f "$TMP" "$CONFIG"; } || die "Cannot update $CONFIG"
      # A config this installer created holds nothing else.
      case "$(tr -d ' \t\r\n' < "$CONFIG")" in '{}' | '{"plugin":[]}') rm -f "$CONFIG" ;; esac
    fi
  else
    rm -f "$PLUGIN_FILE" || die "Cannot remove $PLUGIN_FILE"
  fi
  rm -rf "$ROOT" || die "Cannot remove $ROOT"
  echo "Removed Rogue OpenCode protection from $CONFIG_DIR; ~/.rogue-env, /etc/rogue/env and the rogue-hook binary preserved."
  exit 0
fi

[ ! -e "$ROOT" ] || [ -d "$ROOT" ] || die "Refusing non-directory: $ROOT"
# Stage beside the destination, then swap, so OpenCode never loads a half-copied bridge.
mkdir "$NEW" && cp -R "$SOURCE/plugin.json" "$SOURCE/rogue-hook.json" "$SOURCE/rogue-security.js" "$SOURCE/scripts" "$NEW/" || die "Cannot copy the bridge to $NEW"
# An update keeps a credential file placed in the bridge folder.
# The managed copy reads its key only from the system env file, so it keeps no env from a folder it didn't create.
[ "$MANAGED" = 1 ] || [ ! -f "$ROOT/env" ] || cp -p "$ROOT/env" "$NEW/env" || die "Cannot keep $ROOT/env"

if [ "$MANAGED" = 1 ]; then
  mkdir -p "$NEW/plugin" "$NEW/bin" || die "Cannot create $NEW/plugin"
  sed 's/^const ID = "rogue-security"$/const ID = "rogue.managed"/' "$SOURCE/rogue-security.js" > "$NEW/plugin/index.js"
  grep -q '^const ID = "rogue.managed"$' "$NEW/plugin/index.js" || die "Cannot mark $NEW/plugin/index.js as the managed copy"
  # The managed binary is updated only here, from the pin, and never from the user's home.
  if root_owned "$BIN" && rogue_dir_chain_is_protected "${BIN%/*}" && binary_ok "$BIN"; then cp -p "$BIN" "$NEW/bin/rogue-hook" || die "Cannot keep $BIN"
  else
    # sudo can keep the admin's HOME; the download stages in a root-owned folder instead.
    mkdir -m 700 "$MHOME" || die "Cannot create $MHOME"
    HOME="$MHOME" ROGUE_NATIVE_BRIDGE_DIR="$NEW/bin" ROGUE_NATIVE_BRIDGE_RETRY=0 ROGUE_NATIVE_BRIDGE_OUTCOME="$OUTCOME" sh "$NEW/scripts/native-bridge-install.sh" "$NEW" "$NEW/bin" </dev/null
  fi
  CHECK="$NEW/bin/rogue-hook"
else
  # A missing binary is installed from the pin; an older one updates itself from the Rogue API.
  if [ ! -e "$BIN" ]; then
    ROGUE_NATIVE_BRIDGE_RETRY=0 ROGUE_NATIVE_BRIDGE_OUTCOME="$OUTCOME" sh "$NEW/scripts/native-bridge-install.sh" "$NEW" "${BIN%/*}" </dev/null
  elif ! binary_ok "$BIN"; then
    env -u ROGUE_PLUGIN_ROOT -u CLAUDE_PLUGIN_ROOT "$BIN" self-update claude </dev/null >/dev/null 2>&1
  fi
  CHECK="$BIN"
fi
if ! binary_ok "$CHECK"; then
  why="$(sed 's/;.*//' "$OUTCOME" 2>/dev/null)"
  case "$why" in
    *"not served to this organization"*) die "OpenCode protection needs the Rogue native bridge (rogue-hook), which this organization is not entitled to. Nothing was installed." ;;
  esac
  die "OpenCode protection needs rogue-hook $PIN or later at $CHECK (found: $(bin_version "$CHECK" | grep . || echo none)${why:+; $why}). Nothing was installed."
fi

if [ "$MANAGED" = 1 ]; then chown -R 0:0 "$NEW" || die "Cannot hand $NEW to root"; else chmod -R go-w "$NEW"; fi
if [ -d "$ROOT" ]; then mv "$ROOT" "$NEW.old" || die "Cannot replace $ROOT"; fi
[ ! -e "$ROOT" ] && mv "$NEW" "$ROOT" || die "Cannot install $ROOT"

if [ "$MANAGED" = 1 ]; then
  CONFIG="$(managed_config)"
  # A config other users can change is replaced, not merged: its settings would load for every user.
  if [ ! -f "$CONFIG" ] || ! root_owned "$CONFIG"; then
    printf '{\n  "plugin": [%s]\n}\n' "$ENTRY" > "$TMP" || die "Cannot write $TMP"
  elif ! registered "$CONFIG"; then
    add_entry "$CONFIG" > "$TMP" || die "$CONFIG has no top-level object to add the plugin to. Add $ENTRY to its \"plugin\" list by hand."
  fi
  # OpenCode reads the config as written, so it appears complete, by rename.
  if [ -f "$TMP" ]; then { chmod 644 "$TMP" && mv -f "$TMP" "$CONFIG"; } || die "Cannot write $CONFIG"; fi
  PUBLISHED=1
  remove_user_copies
  [ -f /etc/rogue/env ] || echo "/etc/rogue/env is missing; the managed hooks stay silent until it holds ROGUE_API_KEY." >&2
  echo "Installed Rogue OpenCode protection for every user ($ROOT, registered in $CONFIG). Start a new OpenCode session."
else
  mkdir -p "$CONFIG_DIR/plugins" || die "Cannot create $CONFIG_DIR/plugins"
  { cp "$SOURCE/rogue-security.js" "$TMP" && chmod 644 "$TMP" && mv -f "$TMP" "$PLUGIN_FILE"; } || die "Cannot write $PLUGIN_FILE"
  PUBLISHED=1
  echo "Installed Rogue OpenCode protection in $PLUGIN_FILE (bridge in $ROOT). Start a new OpenCode session."
fi
