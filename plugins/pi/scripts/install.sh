#!/usr/bin/env bash
# Rogue Security - Pi (pi.dev) installer.
# Pi has no hook config: Rogue's extension is the hook. This installs, in order:
#   1. the native bridge ~/.rogue/bin/rogue-hook, from the Rogue API, checked against rogue-hook.json
#      (kept when it already runs a version with Pi support);
#   2. ~/.rogue/plugins/pi/plugin.json, the version the bridge reports, and the folder the extension
#      passes as ROGUE_PLUGIN_ROOT;
#   3. the extension, as <agent dir>/extensions/rogue-security.js. The agent dir is
#      $PI_CODING_AGENT_DIR (~ expanded, as Pi does), else ~/.pi/agent.
# A failed step exits non-zero; the extension is written last, so Pi never loads it without a bridge.
#
# Usage: bash install.sh [--uninstall | --status]
set -u

MODE=install
MIN_BRIDGE=0.3.0
die() { echo "$*" >&2; exit 1; }

for arg in "$@"; do
  case "$arg" in
    --status|--uninstall) MODE="$arg" ;;
    *) die "usage: bash install.sh [--uninstall | --status]" ;;
  esac
done
case "$(uname -s)" in Darwin|Linux) ;; *) die "Use install.ps1 on Windows." ;; esac

case "$HOME" in /*) ;; *) die "HOME must be an absolute path: $HOME" ;; esac
AGENT_DIR="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"
case "$AGENT_DIR" in "~") AGENT_DIR="$HOME" ;; "~/"*) AGENT_DIR="$HOME/${AGENT_DIR#\~/}" ;; esac
case "$AGENT_DIR" in /*) ;; *) die "PI_CODING_AGENT_DIR must be an absolute path: $AGENT_DIR" ;; esac
EXT="$AGENT_DIR/extensions/rogue-security.js"
ROOT="$HOME/.rogue/plugins/pi"
BIN="$HOME/.rogue/bin/rogue-hook"
SOURCE="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"

sha256() { { sha256sum "$1" 2>/dev/null || shasum -a 256 "$1" 2>/dev/null; } | cut -d ' ' -f 1; }
# Prints the version a working bridge reports, or nothing.
bridge_version() { [ -f "$BIN" ] && [ ! -L "$BIN" ] && "$BIN" --version 2>/dev/null | sed -n 's/^rogue-hook \([0-9][0-9.]*\)$/\1/p'; }
# at_least A B: version A >= B.
at_least() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -t . -k1,1n -k2,2n -k3,3n | head -n 1)" = "$2" ]; }
# The extension trusts the bridge only when it and its folder are the user's and nobody else can write them.
# Fails closed: a symlink, or a mode stat can't read, is not owned.
owned() {
  local mode
  [ ! -L "$1" ] && [ -O "$1" ] || return 1
  mode="$(stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null)"
  case "$mode" in ''|*[!0-7]*) return 1 ;; esac
  [ "$(( 0$mode & 022 ))" = 0 ]
}
# Trust before running it: a regular file, no symlinks, nobody else can write it or its folders.
usable_bridge() {
  local v
  [ -f "$BIN" ] && [ ! -L "$BIN" ] && [ ! -L "$HOME/.rogue/bin" ] && [ ! -L "$HOME/.rogue" ] && owned "$HOME/.rogue" && owned "$HOME/.rogue/bin" && owned "$BIN" || return 1
  v="$(bridge_version)" && [ -n "$v" ] && at_least "$v" "$MIN_BRIDGE"
}
# Whether Pi's discovery skips Rogue's file: an extensions folder with its own entry point loads only
# that, and the folder's .gitignore, .ignore and .fdignore can leave the file out.
shadowed() {
  local d="$AGENT_DIR/extensions" f line neg ignored=1 listed=2
  # ponytail: needs node to read package.json, as Pi does; without node the manifest is not read.
  if [ -f "$d/package.json" ] && ! command -v node >/dev/null 2>&1; then
    echo "Warning: node is not on PATH, so $d/package.json was not checked. If it lists Pi extensions, Pi loads only those." >&2
  elif [ -f "$d/package.json" ]; then
    # 0: entries that skip Rogue's file, 1: entries that load it, 2: no entries.
    node -e 'const fs = require("fs"), path = require("path"), d = process.argv[1];
      try {
        const e = JSON.parse(fs.readFileSync(path.join(d, "package.json"), "utf8").replace(/^﻿/, "")).pi?.extensions;
        const real = (p) => { try { return fs.realpathSync(p); } catch { return null; } };
        const found = Array.isArray(e) && e.every((x) => typeof x === "string") ? e.map((x) => real(path.resolve(d, x))).filter(Boolean) : [];
        process.exit(found.length === 0 ? 2 : found.includes(real(path.join(d, "rogue-security.js"))) ? 1 : 0);
      } catch { process.exit(2); }' "$d" 2>/dev/null
    listed=$?
  fi
  [ "$listed" = 2 ] || return "$listed"
  if [ -e "$d/index.ts" ] || [ -e "$d/index.js" ]; then return 0; fi
  # gitignore rules for a file at the folder's root, in Pi's order; the last match wins.
  for f in .gitignore .ignore .fdignore; do
    [ -f "$d/$f" ] || continue
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%$'\r'}"
      line="${line%"${line##*[! ]}"}"
      case "$line" in ''|'#'*) continue ;; esac
      neg=0
      case "$line" in '!'*) neg=1; line="${line#!}" ;; '\'*) line="${line#\\}" ;; esac
      line="${line#/}"
      while [ "${line#\*\*/}" != "$line" ]; do line="${line#\*\*/}"; done
      case "$line" in */*) continue ;; esac
      # shellcheck disable=SC2194,SC2254
      case rogue-security.js in $line) ignored=$neg ;; esac
    done < "$d/$f"
  done
  return "$ignored"
}
SHADOWED="Pi would skip $EXT: $AGENT_DIR/extensions has its own entry point (index.ts, index.js or package.json pi.extensions), or an ignore file there leaves it out. Move that extension into its own folder or fix the ignore file, then run the installer again."
# The bridge's own order: the first trusted file holding a key, else the environment.
load_credentials() {
  local f
  . "$SOURCE/scripts/env-file.sh"
  for f in "${ROGUE_TEST_SYSTEM_ENV_FILE:-/etc/rogue/env}" "$HOME/.rogue-env"; do
    # The bridge reads its URL from the same file, else its default.
    if rogue_env_is_trusted "$f" && rogue_env_has_key "$f"; then unset ROGUE_BASE_URL; . "$f"; return 0; fi
  done
}

if [ "$MODE" = --status ]; then
  usable_bridge || die "No usable rogue-hook $MIN_BRIDGE+ at $BIN: missing, older, or writable by someone else."
  [ -r "$ROOT/plugin.json" ] || die "Missing $ROOT/plugin.json"
  [ -f "$EXT" ] || die "Missing $EXT"
  cmp -s "$EXT" "$ROOT/rogue-security.js" || die "$EXT was modified; run the installer again."
  ! shadowed || die "$SHADOWED"
  echo "Pi protection installed: $EXT, rogue-hook $(bridge_version). Start a new pi session to verify live traffic."
  exit 0
fi

if [ "$MODE" = --uninstall ]; then
  rm -f "$EXT" || die "Cannot remove $EXT"
  rm -rf "$ROOT" || die "Cannot remove $ROOT"
  echo "Removed Rogue's Pi extension. ~/.rogue/bin/rogue-hook stays: other agents may use it."
  exit 0
fi

! shadowed || die "$SHADOWED"
tmp=""
trap '[ -z "$tmp" ] || rm -f "$tmp" "$tmp.sig"' EXIT
umask 022
mkdir -p "$HOME/.rogue/bin" "$HOME/.rogue/updates" "$AGENT_DIR/extensions" || die "Cannot create Rogue or Pi folders"
chmod go-w "$HOME/.rogue" "$HOME/.rogue/bin" "$HOME/.rogue/updates" 2>/dev/null
# The download is run (--version) from updates/, so nobody else may swap it after the hash check.
for d in "$HOME/.rogue" "$HOME/.rogue/bin" "$HOME/.rogue/updates"; do
  owned "$d" || die "$d must be yours and not writable by others."
done

install_bridge() {
  local want version os arch platform base answer url sig got
  version="$(sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$SOURCE/rogue-hook.json" 2>/dev/null | head -n 1)"
  [ -n "$version" ] || die "This Pi plugin build pins no rogue-hook release (rogue-hook.json is missing)."
  case "$(uname -s)-$(uname -m)" in
    Darwin-*) os=darwin arch=arm64 platform=darwin-universal ;;
    Linux-x86_64|Linux-amd64) os=linux arch=amd64 platform=linux-amd64 ;;
    Linux-aarch64|Linux-arm64) os=linux arch=arm64 platform=linux-arm64 ;;
    *) die "Unsupported platform $(uname -s)-$(uname -m)" ;;
  esac
  want="$(sed -n "s/^[[:space:]]*\"$platform\"[[:space:]]*:[[:space:]]*\"\([0-9a-f]*\)\".*/\1/p" "$SOURCE/rogue-hook.json" | head -n 1)"
  [ -n "$want" ] || die "rogue-hook.json pins no sha256 for $platform"
  command -v curl >/dev/null 2>&1 || die "curl is required."
  base="${ROGUE_BASE_URL:-https://api.rogue.security}"
  # The key goes through stdin so it never shows in the process list.
  answer="$(printf 'x-rogue-api-key: %s\n' "$ROGUE_API_KEY" | curl -sS --max-time 30 -w ' %{http_code}' -H @- \
    "${base%/}/api/v1/hooks/download?version=$version&os=$os&arch=$arch")" || die "Cannot reach ${base%/}"
  case "${answer##* }" in
    2??) answer="${answer% *}" ;;
    404) case "$answer" in
           *"for this organization"*) die "Rogue does not serve the rogue-hook binary to your organization yet. Ask Rogue support to turn it on, then retry." ;;
           *) die "rogue-hook $version is not published for $platform." ;;
         esac ;;
    *) die "The Rogue API answered ${answer##* } to the rogue-hook download." ;;
  esac
  url="$(printf '%s' "$answer" | sed -n 's/.*"url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | sed 's/\\u0026/\&/g')"
  sig="$(printf '%s' "$answer" | sed -n 's/.*"signature"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
  [ -n "$url" ] || die "The Rogue API sent no download URL."
  # Staged on the same volume as the bridge, so the rename is atomic.
  tmp="$HOME/.rogue/updates/rogue-hook.pi.$$"
  curl -fsS --max-time 120 -o "$tmp" "$url" || die "rogue-hook download failed."
  got="$(sha256 "$tmp")"
  [ "$got" = "$want" ] || die "rogue-hook sha256 mismatch: got $got, pinned $want."
  chmod 755 "$tmp"
  [ "$("$tmp" --version 2>/dev/null)" = "rogue-hook $version" ] || die "The downloaded rogue-hook does not run on this machine."
  # The macOS endpoint's protection denies renames into ~/.rogue/bin and installs a release whose signature lies beside it.
  [ -z "$sig" ] || printf '%s' "$sig" > "$tmp.sig"
  mv -f "$tmp" "$BIN" 2>/dev/null || [ "$(sha256 "$BIN")" = "$want" ] || die "Cannot install $BIN."
}

# Without a key the bridge answers nothing, so Pi would look protected and not be.
load_credentials
[ -n "${ROGUE_API_KEY:-}" ] || die "No ROGUE_API_KEY: run the Rogue installer with --api-key, or set it in ~/.rogue-env."
# A bridge that already knows Pi stays: it updates itself.
usable_bridge || install_bridge
usable_bridge || die "rogue-hook at $BIN is not usable: it must be $MIN_BRIDGE or newer, yours, and not writable by others."

mkdir -p "$ROOT" && cp "$SOURCE/plugin.json" "$SOURCE/rogue-security.js" "$ROOT/" || die "Cannot write $ROOT"
# Pi loads every .js in its extensions folder, so the file appears complete, by rename.
TMP="$AGENT_DIR/extensions/.rogue-security.js.tmp-$$"
{ cp "$SOURCE/rogue-security.js" "$TMP" && chmod 644 "$TMP" && mv -f "$TMP" "$EXT"; } || { rm -f "$TMP"; die "Cannot write $EXT"; }
echo "Installed Rogue Security for Pi: $EXT (rogue-hook $(bridge_version)). Start a new pi session, or /reload in a running one."
