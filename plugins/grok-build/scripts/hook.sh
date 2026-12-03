#!/bin/sh
# Usage: hook.sh EventName
# Relays one Grok CLI hook event to Rogue. Grok speaks Claude Code's hook protocol, so
# the API's reply is already Grok's native decision JSON. Every path exits 0 and a
# failure prints {}: a Rogue outage never blocks a session.
PLUGIN_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
EVENT="${1:-unknown}"
# Rogue's managed hooks in /etc/grok/managed_config.toml (install.sh --managed, or merged by hand) report every event.
if [ "${ROGUE_HOOK_SOURCE:-}" != managed ] && grep -Eq '^# Managed by Rogue Security|^[^#]*(grok-bridge|rogue-hook grok_build|ROGUE_HOOK_SOURCE=managed)' /etc/grok/managed_config.toml 2>/dev/null; then echo '{}'; exit 0; fi
INPUT="$(cat)"
# Grok also fires Stop at session shutdown (reason shutdown or channel_closed); only a turn end is evaluated,
# and a Stop with no reason counts as one, as rogue-hook and the server read it.
if [ "$EVENT" = Stop ] && printf '%s' "$INPUT" | grep -Eq '"reason"[[:space:]]*:' && ! printf '%s' "$INPUT" | grep -Eq '"reason"[[:space:]]*:[[:space:]]*"end_turn"'; then echo '{}'; exit 0; fi

# Managed hooks read only the root-owned /etc/rogue/env, so neither a user's ~/.rogue-env nor a key
# left in the bridge folder can redirect them, and removing /etc/rogue/env revokes their key.
_user_env="$HOME/.rogue-env"; _bridge_env="$PLUGIN_ROOT/env"; _need_root=0
# Nor can an exported ROGUE_BASE_URL or ROGUE_API_KEY: only the root-owned file sets them.
[ "${ROGUE_HOOK_SOURCE:-}" = managed ] && { _user_env=""; _bridge_env=""; _need_root=1; unset ROGUE_BASE_URL ROGUE_API_KEY; }
. "$PLUGIN_ROOT/scripts/env-file.sh"
for file in /etc/rogue/env ${_bridge_env:+"$_bridge_env"} ${_user_env:+"$_user_env"}; do
  if rogue_env_is_trusted "$file" "$_need_root" && grep -Eq "^[[:space:]]*(export[[:space:]]+)?ROGUE_API_KEY=[\"']?[^\"'[:space:]]" "$file"; then
    # A file sh cannot parse would end the hook with status 2, which Grok reads as a deny.
    ( . "$file" ) >/dev/null 2>&1 && . "$file"; break
  fi
done
. "$PLUGIN_ROOT/scripts/install-id.sh"
ROGUE_LOG_FILE="${ROGUE_LOG_FILE:-${ROGUE_LOG_DIR:-$HOME/.rogue/logs}/grok_build.log}"
log() {
  ( umask 077
    mkdir -p "$(dirname "$ROGUE_LOG_FILE")"
    if [ -f "$ROGUE_LOG_FILE" ] && [ "$(wc -c < "$ROGUE_LOG_FILE")" -ge 10485760 ]; then mv -f "$ROGUE_LOG_FILE" "$ROGUE_LOG_FILE.1"; fi
    printf '%s provider=grok_build surface=%s event=%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$ROGUE_INSTALL_AGENT" "$EVENT" "$*" >> "$ROGUE_LOG_FILE"
  ) 2>/dev/null
}
if [ -z "${ROGUE_API_KEY:-}" ]; then log outcome=unconfigured; echo '{}'; exit 0; fi
. "$PLUGIN_ROOT/scripts/actor.sh"
ROGUE_ACTOR_EMAIL=$(printf '%s' "$ROGUE_ACTOR_EMAIL" | tr -d '\000-\037\177')
ROGUE_ACTOR_NAME=$(printf '%s' "$ROGUE_ACTOR_NAME" | tr -d '\000-\037\177')
ROGUE_INSTALL_HOST=$(printf '%s' "$ROGUE_INSTALL_HOST" | tr -d '\000-\037\177')
RAW=$(printf '%s' "$INPUT" | curl -sS -X POST "${ROGUE_BASE_URL:-https://api.rogue.security}/api/v1/hooks/grok_build" \
  -H "x-rogue-api-key: $ROGUE_API_KEY" -H "x-rogue-event: $EVENT" \
  -H "x-rogue-agent: $ROGUE_INSTALL_AGENT" -H "x-rogue-host: $ROGUE_INSTALL_HOST" \
  -H "x-rogue-version: $ROGUE_INSTALL_VERSION" \
  -H "x-rogue-actor-email: $ROGUE_ACTOR_EMAIL" -H "x-rogue-actor-name: $ROGUE_ACTOR_NAME" \
  -H 'Content-Type: application/json' --data-binary @- --max-time 12 -w '\n%{http_code}' 2>/dev/null)
RC=$?
CODE=$(printf '%s' "$RAW" | tail -n1)
# Ship this machine's hook log after session start and turn ends. Grok cuts SessionEnd short, so it is not registered.
ship_logs() {
  case "$EVENT" in
    SessionStart|Stop)
      ( nohup sh "$PLUGIN_ROOT/scripts/ship-logs.sh" "$PLUGIN_ROOT" grok_build "$ROGUE_INSTALL_VERSION" grok_build </dev/null >/dev/null 2>&1 & ) ;;
  esac
}
if [ "$RC" -ne 0 ] || [ "$CODE" != 200 ]; then
  log "outcome=fail-open http=$CODE rc=$RC ${ROGUE_INSTALL_ID_ERROR:+id_error=$ROGUE_INSTALL_ID_ERROR}"; echo '{}'; ship_logs; exit 0
fi
RESP=$(printf '%s' "$RAW" | sed '$d')
[ -n "$RESP" ] || RESP='{}'
# Grok reads a reply that starts with { as JSON; a proxy page must never reach it. The API
# answers {} or an object with quoted keys, so anything else fails open.
case "$(printf '%s' "$RESP" | tr -d '[:space:]')" in
  '{}'|'{"'*\}) ;;
  *) log "outcome=fail-open http=$CODE rc=$RC nonjson=1"; echo '{}'; ship_logs; exit 0 ;;
esac
OUTCOME=allow
[ "$RESP" = '{}' ] || OUTCOME=block
log "outcome=$OUTCOME http=$CODE rc=$RC raw=$(printf '%s' "$RESP" | tr -d '\000-\037\177' | head -c 400)"
printf '%s\n' "$RESP"
ship_logs
exit 0
