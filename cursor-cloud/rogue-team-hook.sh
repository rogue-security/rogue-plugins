#!/bin/sh
# Rogue AIDR for Cursor Cloud Agents on Linux: a Cursor team hook.
#
# Cloud Agents run no plugin hooks, only repository hooks and, on Enterprise, the team hooks an
# admin adds in the Cursor dashboard. Add this script there once for each event that README.md
# lists, for Linux. The event comes from the payload, so every entry gets the same script.
#
# Team hooks also run on every member's desktop, where the Rogue plugin already sends the events.
# This script acts only on a Cursor-managed cloud VM, which serves agent metadata on a socket.
#
# It reads ROGUE_API_KEY (and optionally ROGUE_BASE_URL) from the Cloud Agents secrets. On the
# first event of a VM it downloads the rogue-hook version pinned below through the Rogue API,
# installs it only if its sha256 matches the pin, then hands every event to
# `~/.rogue/bin/rogue-hook cursor <event>`, which updates itself from then on. The download serves
# only organizations with the rogue-hook binary turned on. Every failure answers {} and exits 0,
# so the agent goes on (fail open), and is logged to ~/.rogue/hook-binary.log.

# The first download's pin. tests/test_cursor_cloud_sh.sh fails until it matches plugins/pi/rogue-hook.json.
VERSION=0.3.0
SHA256_LINUX_AMD64=5ed2cb1e9b19e195c4aaa50e8453b8cb3b46b5eda0e9ea74900a412e5b44bf20
SHA256_LINUX_ARM64=d1189c06bf4662ae3ae759003441ce87f38313cb27050055d833fa099e6168eb

# rogue-hook answers within its own 10 second API budget; a stuck one is stopped and the event fails open.
BRIDGE_TIMEOUT=30

pass() { printf '{}'; exit 0; }

[ -S "${CURSOR_AGENT_SOCKET:-/run/cursor/api.sock}" ] || pass
[ -n "${ROGUE_API_KEY:-}" ] && [ -n "${HOME:-}" ] || pass

# Files this hook and rogue-hook create under ~/.rogue are for this user only.
umask 077
# The x keeps the payload's trailing newlines, so rogue-hook gets the bytes Cursor sent.
PAYLOAD="$(cat; printf x)"
PAYLOAD="${PAYLOAD%x}"
# Prints the string value of a top-level payload field. A field inside tool input or file content
# must not change the event or the actor. Escaped characters are removed first, so every quote
# left starts or ends a string, and raw newlines can only be whitespace in valid JSON.
root_string() {
  printf '%s' "$PAYLOAD" | LC_ALL=C awk -v want="$1" 'BEGIN { RS = "\001" } {
    gsub(/[\r\n]/, " "); gsub(/\\\\/, ""); gsub(/\\"/, "")
    n = split($0, part, "\"")
    for (k = 1; k <= n; k++) {
      if (k % 2) { t = part[k]; depth += gsub(/[{[]/, "", t); depth -= gsub(/[]}]/, "", t) }
      else if (depth == 1 && k > 2 && part[k - 2] == want && part[k - 1] ~ /^[ \t]*:[ \t]*$/) { print part[k]; exit }
    }
  }'
}
EVENT="$(root_string hook_event_name)"
case "$EVENT" in
  beforeSubmitPrompt|preToolUse|postToolUse|postToolUseFailure|beforeShellExecution|afterShellExecution|\
  beforeReadFile|afterFileEdit|subagentStart|subagentStop|preCompact|afterAgentResponse|afterAgentThought|stop) ;;
  *) pass ;;
esac

BIN="$HOME/.rogue/bin/rogue-hook"
LOG="$HOME/.rogue/hook-binary.log"
STAMP="$HOME/.rogue/.native-bridge-attempt"
say() { printf '%s rogue-hook %s: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$VERSION" "$1" >> "$LOG" 2>/dev/null; }

install_bridge() {
  [ -x "$BIN" ] && return 0
  # A failed attempt waits 15 minutes, so an organization without the binary pays one request.
  NOW="$(date -u +%s)"
  LAST="$(head -n 1 "$STAMP" 2>/dev/null)"
  case "$LAST" in ''|*[!0-9]*) ;; *) [ "${#LAST}" -le 18 ] && [ "$LAST" -le "$NOW" ] && [ $((NOW - LAST)) -lt 900 ] && return 1 ;; esac
  printf '%s\n' "$NOW" > "$STAMP" 2>/dev/null
  case "$(uname -m)" in
    x86_64|amd64) ARCH=amd64 WANT="$SHA256_LINUX_AMD64" ;;
    aarch64|arm64) ARCH=arm64 WANT="$SHA256_LINUX_ARM64" ;;
    *) say "unsupported architecture $(uname -m)"; return 1 ;;
  esac
  command -v curl >/dev/null 2>&1 || { say "no curl"; return 1; }
  BASE="${ROGUE_BASE_URL:-https://api.rogue.security}"
  ANSWER="$(curl -sS --max-time 15 -w ' %{http_code}' -H "x-rogue-api-key: $ROGUE_API_KEY" \
    "${BASE%/}/api/v1/hooks/download?version=$VERSION&os=linux&arch=$ARCH" 2>/dev/null)"
  case "${ANSWER##* }" in
    2??) ;;
    404) case "$ANSWER" in
           *"for this organization"*) say "not served to this organization" ;;
           *) say "release $VERSION not found for linux-$ARCH" ;;
         esac; return 1 ;;
    *) say "the download route answered ${ANSWER##* }"; return 1 ;;
  esac
  URL="$(printf '%s' "${ANSWER% *}" | sed -n 's/.*"url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | sed 's/\\u0026/\&/g')"
  [ -n "$URL" ] || { say "no download URL for linux-$ARCH"; return 1; }
  TMP="$HOME/.rogue/bin/.rogue-hook.$$"
  curl -fsS --max-time 60 -o "$TMP" "$URL" 2>/dev/null || { rm -f "$TMP"; say "download failed"; return 1; }
  GOT="$({ sha256sum "$TMP" 2>/dev/null || shasum -a 256 "$TMP" 2>/dev/null; } | cut -d ' ' -f 1)"
  [ "$GOT" = "$WANT" ] || { rm -f "$TMP"; say "sha256 mismatch: got $GOT, pinned $WANT"; return 1; }
  chmod 755 "$TMP"
  # Catches a binary this VM cannot run (noexec mount, wrong arch) before an event goes to it.
  if command -v timeout >/dev/null 2>&1; then REPORTED="$(timeout 10 "$TMP" --version 2>/dev/null)"; else REPORTED="$("$TMP" --version 2>/dev/null)"; fi
  [ "$REPORTED" = "rogue-hook $VERSION" ] || { rm -f "$TMP"; say "downloaded binary does not run here"; return 1; }
  mv -f "$TMP" "$BIN" || { rm -f "$TMP"; return 1; }
  rm -f "$STAMP"
  say "installed (linux-$ARCH, Cursor cloud agent)"
}

if [ ! -x "$BIN" ]; then
  mkdir -p "$HOME/.rogue/bin" 2>/dev/null || pass
  # The events of a turn start together: the binary's own update lock lets one download while the
  # others wait for it. The lock closes before the binary runs, so its self-update can take it.
  if command -v flock >/dev/null 2>&1; then
    ( flock -w 60 9 && install_bridge ) 9>"$HOME/.rogue/.self-update.lock"
  else
    install_bridge
  fi
  [ -x "$BIN" ] || pass
fi

# AIDR attributes each event to a person by email. A cloud VM's login and git identity belong to
# the agent, so the person comes from the payload, else from the agent metadata.
is_email() { case "$1" in *[!A-Za-z0-9._%+@-]*|*@*@*) return 1 ;; ?*@?*) return 0 ;; *) return 1 ;; esac; }
if [ -z "${ROGUE_ACTOR_EMAIL:-}" ]; then
  ROGUE_ACTOR_EMAIL="$(root_string user_email)"
  for KEY_PATH in turn/user-email owner/user-email; do
    is_email "$ROGUE_ACTOR_EMAIL" && break
    ROGUE_ACTOR_EMAIL="$(curl -s --max-time 2 --unix-socket "${CURSOR_AGENT_SOCKET:-/run/cursor/api.sock}" \
      "http://cursor-agent/v1/meta-data/$KEY_PATH" 2>/dev/null | head -n 1)"
  done
  if is_email "$ROGUE_ACTOR_EMAIL"; then
    export ROGUE_ACTOR_EMAIL ROGUE_ACTOR_NAME="${ROGUE_ACTOR_NAME:-${ROGUE_ACTOR_EMAIL%%@*}}"
  else
    unset ROGUE_ACTOR_EMAIL
  fi
fi

command -v timeout >/dev/null 2>&1 || { printf '%s' "$PAYLOAD" | "$BIN" cursor "$EVENT"; exit; }
# The answer is held until the bridge exits, so a stopped bridge's partial answer never reaches Cursor.
ANSWER="$(printf '%s' "$PAYLOAD" | timeout -k 2 "$BRIDGE_TIMEOUT" "$BIN" cursor "$EVENT")"
RC=$?
case "$RC" in 124|137) say "rogue-hook timed out or was killed (exit $RC) on $EVENT"; pass ;; esac
printf '%s' "$ANSWER"
exit "$RC"
