#!/usr/bin/env bash
# Grok CLI installer and bridge: per-user hooks file and bridge under GROK_HOME, the
# root-only managed_config.toml path, hook.sh's relay and fail-open, Stop only on a
# real turn end, and the Claude and Cursor bridges standing down inside Grok.
set -u
REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL="$REPO/plugins/grok-build/scripts/install.sh"
fails=0
ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1" >&2; fails=$((fails + 1)); }
check() { if eval "$2"; then ok "$1"; else fail "$1"; fi; }

H="$(mktemp -d "${TMPDIR:-/tmp}/grok-home-' space-XXXX")"
# Paths written unquoted into scripts (the machine env and managed file stand-ins) live on a plain path.
P="$(mktemp -d "${TMPDIR:-/tmp}/grok-sys-XXXX")"
trap 'rm -rf "$H" "$P"; [ -n "${MOCK_PID:-}" ] && kill "$MOCK_PID" 2>/dev/null' EXIT
export HOME="$H"; unset GROK_HOME GROK_HOOK_EVENT CLAUDE_CODE_ENTRYPOINT ROGUE_API_KEY ROGUE_BASE_URL ROGUE_ACTOR_EMAIL ROGUE_ACTOR_NAME
G="$H/.grok"; DEST="$G/rogue-security"; HOOKS="$G/hooks/rogue-security.json"
run() { bash "$INSTALL" "$@" >/dev/null 2>"$H/err"; }
# A developer machine may hold a real /etc/rogue/env, which every bridge reads first; point copies at a missing file.
# Likewise the machine's managed Grok config, which would stand the Claude and Cursor copies down.
isolate() { sed -i.bak -e "s|/etc/rogue/env|$P/no-machine-env|g" -e "s|/etc/grok/managed_config.toml|$P/no-grok-managed|g" "$@"; }

mkdir -p "$G/hooks"; echo '{"hooks":{}}' > "$G/hooks/mine.json"
check "fresh install" 'run && [ -r "$DEST/plugin.json" ] && [ -r "$DEST/scripts/hook.sh" ] && [ -r "$HOOKS" ]'
check "status passes" 'run --status'
python3 - "$HOOKS" "$DEST" <<'PY' && ok "hooks file: eight events, absolute quoted bridge, 15 s, no SessionEnd" || fail "hooks file shape"
import json, sys
hooks = json.load(open(sys.argv[1]))["hooks"]
assert sorted(hooks) == sorted("SessionStart UserPromptSubmit PreToolUse PostToolUse PostToolUseFailure Stop SubagentStart SubagentStop".split()), hooks
for event, groups in hooks.items():
    (handler,) = groups[0]["hooks"]
    assert handler == {"type": "command", "command": f'sh "{sys.argv[2]}/scripts/hook.sh" {event}', "timeout": 15}, handler
PY
printf "ROGUE_API_KEY=x\n" > "$DEST/env"; chmod 600 "$DEST/env"
check "repeat install keeps the bridge env file" 'run && run --status && [ "$(cat "$DEST/env")" = "ROGUE_API_KEY=x" ]'
rm -f "$DEST/env"
check "other hook files untouched, no leftovers" '[ "$(cat "$G/hooks/mine.json")" = "{\"hooks\":{}}" ] && [ -z "$(ls -A "$G" "$G/hooks" | grep "^\.rogue")" ]'
mkdir "$G/.rogue-security.lock"
check "refuses while another install holds the lock" '! run && grep -q "remove .*lock and retry" "$H/err"'
rmdir "$G/.rogue-security.lock"
check "GROK_HOME wins" 'GROK_HOME="$H/gh" run && [ -r "$H/gh/hooks/rogue-security.json" ] && grep -q "$H/gh/rogue-security/scripts/hook.sh" "$H/gh/hooks/rogue-security.json"'
check "relative GROK_HOME refused" '! GROK_HOME=rel run'
check "a path Grok would expand is refused" '! GROK_HOME="$H/a\$b" run && [ ! -e "$H/a\$b/hooks" ]'

# The stored command runs from a path holding a quote and a space.
isolate "$DEST/scripts/hook.sh" "$DEST/scripts/ship-logs.sh"
cmd="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["hooks"]["PreToolUse"][0]["hooks"][0]["command"])' "$HOOKS")"
check "stored hook command runs unconfigured" '[ "$(echo "{}" | sh -c "$cmd")" = "{}" ] && grep -q "provider=grok_build surface=grok_build_cli event=PreToolUse outcome=unconfigured" "$H/.rogue/logs/grok_build.log"'
printf "ROGUE_API_KEY=x\nROGUE_ACTOR_NAME=O'Brien\n" > "$H/.rogue-env"; chmod 600 "$H/.rogue-env"
# dash (Debian's sh) exits on the parse error where bash carries on.
SH=$(command -v dash || echo sh)
check "an env file sh cannot parse fails open with status 0" 'out=$(echo "{}" | "$SH" "$DEST/scripts/hook.sh" PreToolUse); rc=$?; [ "$rc" = 0 ] && [ "$out" = "{}" ]'

PORT=$((RANDOM % 10000 + 30000))
printf "ROGUE_API_KEY='rg_test'\nROGUE_BASE_URL='http://127.0.0.1:%s'\n" "$PORT" > "$H/.rogue-env"; chmod 600 "$H/.rogue-env"
start_mock() {
  [ -n "${MOCK_PID:-}" ] && kill "$MOCK_PID" 2>/dev/null && wait "$MOCK_PID" 2>/dev/null
  MOCK_RESPONSE="$1" MOCK_STATUS="${2:-200}" python3 "$REPO/tests/mock_server.py" "$PORT" "$H/req.json" >/dev/null 2>&1 &
  MOCK_PID=$!
  for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$PORT/" && return; sleep 0.1; done
}
TOOL='{"tool_name":"run_terminal_command","tool_input":{"command":"ls"}}'
STOP_SHUTDOWN='{"hook_event_name":"Stop","reason":"shutdown"}'
STOP_TURN='{"hook_event_name":"Stop", "reason": "end_turn"}'
hook() { rm -f "$H/req.json"; printf '%s' "${2:-$TOOL}" | sh "$DEST/scripts/hook.sh" "$1"; }
req() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$H/req.json" "$1"; }
deny='{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"no"}}'
start_mock "$deny"
check "relays a native deny" '[ "$(hook PreToolUse)" = "$deny" ]'
check "posts to /api/v1/hooks/grok_build with Grok headers" '[ "$(req "d[\"path\"]")" = /api/v1/hooks/grok_build ] && [ "$(req "d[\"headers\"][\"x-rogue-agent\"]")" = grok_build_cli ] && [ "$(req "d[\"headers\"][\"x-rogue-event\"]")" = PreToolUse ] && [ "$(req "d[\"headers\"][\"x-rogue-version\"]")" = "$(jq -r .version "$REPO/plugins/grok-build/plugin.json")" ] && [ "$(req "d[\"headers\"][\"x-rogue-api-key\"]")" = rg_test ]'
check "forwards the payload unchanged" '[ "$(req "d[\"body\"]")" = "$TOOL" ]'
start_mock '{}'
check "a shutdown Stop is answered locally, never posted" '[ "$(hook Stop "$STOP_SHUTDOWN")" = "{}" ] && [ ! -e "$H/req.json" ]'
check "a turn-end Stop is posted" '[ "$(hook Stop "$STOP_TURN")" = "{}" ] && [ "$(req "d[\"headers\"][\"x-rogue-event\"]")" = Stop ]'
check "a Stop with no reason is posted" 'rm -f "$H/req.json"; hook Stop "{\"hook_event_name\":\"Stop\"}" >/dev/null; [ -e "$H/req.json" ]'
start_mock '<html>proxy login</html>'
check "fails open on a non-JSON 200" '[ "$(hook UserPromptSubmit)" = "{}" ] && grep -q "nonjson=1" "$H/.rogue/logs/grok_build.log"'
start_mock "$deny" 500
check "fails open on a server error" '[ "$(hook PreToolUse)" = "{}" ]'

# Grok runs Rogue's Claude and Cursor hooks too: they answer allow and post nothing.
start_mock "$deny"
CLAUDE_ENV="$H/claude-plugin"; cp -R "$REPO/plugins/rogue" "$CLAUDE_ENV"
CURSOR_ENV="$H/cursor-plugin"; cp -R "$REPO/plugins/cursor" "$CURSOR_ENV"
isolate "$CLAUDE_ENV/scripts/hook.sh" "$CLAUDE_ENV/scripts/heartbeat.sh" "$CURSOR_ENV/scripts/hook.sh"
claude_hook() { rm -f "$H/req.json"; echo '{"tool_name":"Bash"}' | env CLAUDE_CODE_ENTRYPOINT=cli CLAUDE_PLUGIN_ROOT="$CLAUDE_ENV" "$@" sh "$CLAUDE_ENV/scripts/hook.sh" PreToolUse; }
cursor_hook() { rm -f "$H/req.json"; echo '{"tool_name":"Shell"}' | env CURSOR_PLUGIN_ROOT="$CURSOR_ENV" "$@" sh "$CURSOR_ENV/scripts/hook.sh" preToolUse; }
check "Claude hook still posts outside Grok" 'claude_hook >/dev/null; [ -e "$H/req.json" ]'
check "Claude hook stands down inside Grok despite an inherited entrypoint" '[ "$(claude_hook GROK_HOOK_EVENT=pre_tool_use)" = "{}" ] && [ ! -e "$H/req.json" ]'
check "Claude heartbeat stands down inside Grok" 'rm -f "$H/req.json"; env CLAUDE_CODE_ENTRYPOINT=cli GROK_HOOK_EVENT=session_start CLAUDE_PLUGIN_ROOT="$CLAUDE_ENV" sh "$CLAUDE_ENV/scripts/heartbeat.sh" SessionStart; sleep 0.3; [ ! -e "$H/req.json" ]'
check "Cursor hook still posts outside Grok" 'cursor_hook >/dev/null; [ -e "$H/req.json" ]'
check "Cursor hook stands down inside Grok" '[ "$(cursor_hook GROK_HOOK_EVENT=pre_tool_use)" = "{}" ] && [ ! -e "$H/req.json" ]'
check "Claude hook still posts under Grok without Rogue's Grok hooks" 'claude_hook GROK_HOOK_EVENT=pre_tool_use GROK_HOME="$P/no-grok" >/dev/null; [ -e "$H/req.json" ]'
check "Cursor hook still posts under Grok without Rogue's Grok hooks" 'cursor_hook GROK_HOOK_EVENT=pre_tool_use GROK_HOME="$P/no-grok" >/dev/null; [ -e "$H/req.json" ]'

kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null; MOCK_PID=""
check "fails open when unreachable" '[ "$(hook PreToolUse)" = "{}" ]'
check "uninstall removes only Rogue's files" 'run --uninstall && [ ! -e "$DEST" ] && [ ! -e "$HOOKS" ] && [ -r "$G/hooks/mine.json" ]'
check "status fails after uninstall" '! run --status'

# --managed, unprivileged: a copy of the bundle with the system paths moved under $H.
M="$P/managed"; SYS="$P/etc-grok"; mkdir -p "$SYS"
cp -R "$REPO/plugins/grok-build" "$M"
sed -i.bak -e "s|/etc/grok/managed_config.toml|$SYS/managed_config.toml|g" -e "s|/Library/Rogue/grok-bridge|$P/bridge|; s|/opt/rogue/grok-bridge|$P/bridge|" \
  -e "s|/etc/rogue/env|$P/no-machine-env|g" -e 's|\[ "$(id -u)" = 0 \]|true|' -e 's|chown -R 0:0|true|' "$M/scripts/install.sh" "$M/scripts/hook.sh" "$M/scripts/ship-logs.sh"
mrun() { bash "$M/scripts/install.sh" --managed "$@" >"$H/out" 2>"$H/err"; }
check "managed install writes a Rogue-owned managed_config.toml" 'mrun && head -n1 "$SYS/managed_config.toml" | grep -q "^# Managed by Rogue Security" && [ -r "$P/bridge/scripts/hook.sh" ]'
python3 - "$SYS/managed_config.toml" "$P/bridge" <<'PY' && ok "managed TOML parses with fixed-PATH managed commands" || fail "managed TOML shape"
import sys, tomllib
hooks = tomllib.load(open(sys.argv[1], "rb"))["hooks"]
assert len(hooks) == 8 and "SessionEnd" not in hooks, hooks
for event, groups in hooks.items():
    (handler,) = groups[0]["hooks"]
    assert handler["command"] == f'/usr/bin/env -u BASH_ENV -u ENV PATH=/usr/bin:/bin:/usr/sbin:/sbin ROGUE_HOOK_SOURCE=managed /bin/sh "{sys.argv[2]}/scripts/hook.sh" {event}', handler
    assert handler["timeout"] == 15
PY
check "managed status passes" 'mrun --status'
check "managed reinstall over its own file" 'mrun && mrun --status'
# Standing down writes no log line, where a relay (even a failed one) logs its outcome.
lines() { wc -l < "$H/.rogue/logs/grok_build.log"; }
check "a per-user bridge stands down while the managed copy reports" 'bash "$M/scripts/install.sh" >/dev/null && n=$(lines) && [ "$(echo "{}" | sh "$H/.grok/rogue-security/scripts/hook.sh" PreToolUse)" = "{}" ] && [ "$(lines)" = "$n" ]'
check "the managed copy itself still relays" 'n=$(lines) && echo "{}" | ROGUE_HOOK_SOURCE=managed sh "$P/bridge/scripts/hook.sh" PreToolUse >/dev/null && [ "$(lines)" -gt "$n" ]'
check "managed uninstall removes its file and bridge" 'mrun --uninstall && [ ! -e "$SYS/managed_config.toml" ] && [ ! -e "$P/bridge" ]'
printf '[hooks]\n# admin owned\n' > "$SYS/managed_config.toml"; cp "$SYS/managed_config.toml" "$P/foreign"
check "a foreign managed_config.toml is left unchanged and the snippet printed" '! mrun && cmp -s "$P/foreign" "$SYS/managed_config.toml" && grep -q "Merge these hooks" "$H/err" && grep -q "\[\[hooks.PreToolUse\]\]" "$H/err" && [ -r "$P/bridge/scripts/hook.sh" ]'
check "managed uninstall keeps a foreign file" 'mrun --uninstall; cmp -s "$P/foreign" "$SYS/managed_config.toml"'
merged='[[hooks.PreToolUse.hooks]]\ncommand = "/usr/bin/env ROGUE_HOOK_SOURCE=managed /bin/sh /x/scripts/hook.sh PreToolUse"\n'
{ echo '# Managed by Rogue Security'; printf "$merged" | sed 's/^/# /'; } >> "$SYS/managed_config.toml"
check "Rogue's marker with only commented-out hooks does not stand the per-user bridge down" 'n=$(lines) && echo "{}" | sh "$H/.grok/rogue-security/scripts/hook.sh" PreToolUse >/dev/null && [ "$(lines)" -gt "$n" ]'
printf "$merged" >> "$SYS/managed_config.toml"
check "hooks merged into a foreign managed file stand the per-user bridge down" 'n=$(lines) && [ "$(echo "{}" | sh "$H/.grok/rogue-security/scripts/hook.sh" PreToolUse)" = "{}" ] && [ "$(lines)" = "$n" ]'
cp "$P/foreign" "$SYS/managed_config.toml"
# As root this would install the real managed bridge, so it runs only for other users.
check "--managed needs root" '[ "$(id -u)" = 0 ] || { ! bash "$INSTALL" --managed >/dev/null 2>"$H/err" && grep -q "must run as root" "$H/err"; }'

# Root install.sh: detection and --managed dispatch, with installers stubbed.
lib() { env -i PATH="$1" HOME="$2" ROGUE_INSTALL_LIB_ONLY=1 NO_COLOR=1 /bin/bash -c '. "$0/install.sh" </dev/null; '"$3" "$REPO"; }
mkdir -p "$P/other/bin" "$P/home" "$P/u/.grok/downloads" "$P/u/.grok/bin" "$P/link"
printf '#!/bin/sh\n' > "$P/other/bin/grok"; chmod +x "$P/other/bin/grok"
printf '#!/bin/sh\n' > "$P/u/.grok/downloads/agent-host-2.0.7-macos-arm64"; chmod +x "$P/u/.grok/downloads/agent-host-2.0.7-macos-arm64"
ln -s ../downloads/agent-host-2.0.7-macos-arm64 "$P/u/.grok/bin/agent-host"; ln -s agent-host "$P/u/.grok/bin/grok"; ln -s "$P/u/.grok/bin/grok" "$P/link/grok"
check "another tool's grok is not the Grok CLI" '! lib "$P/other/bin:/usr/bin:/bin" "$P/home" grok_build_detected'
check "a unified grok linked into .grok is detected" 'lib "$P/link:/usr/bin:/bin" "$P/home" grok_build_detected'
check "~/.grok marks an install" 'lib "/usr/bin:/bin" "$P/u" grok_build_detected'
mkdir -p "$P/d/.grok/build-desktop"
check "a ~/.grok Grok Build desktop left is not the Grok CLI" '! lib "/usr/bin:/bin" "$P/d" grok_build_detected'
stubs='install_grok_build() { echo "grok $*"; }; install_claude_managed() { echo claude; }'
check "--managed --grok-build installs only the Grok managed hooks" '[ "$(lib /usr/bin:/bin "$P/home" "$stubs; main --managed --grok-build")" = "grok --managed" ]'
check "--managed alone still installs only Claude managed hooks" '[ "$(lib /usr/bin:/bin "$P/home" "$stubs; main --managed")" = claude ]'

[ "$fails" = 0 ] && echo "all Grok CLI shell tests passed" || { echo "$fails failed" >&2; exit 1; }
