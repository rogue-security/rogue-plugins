#!/usr/bin/env bash
# cursor-cloud/rogue-team-hook.sh against a mock download route: TEST_SH=dash bash tests/test_cursor_cloud_sh.sh
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"
SH="${TEST_SH:-sh}"
T="$(mktemp -d)"
PIDS=""
trap 'kill $PIDS 2>/dev/null; wait 2>/dev/null; rm -rf "$T"' EXIT
fails=0
check() { if eval "$2" >/dev/null 2>&1; then echo "  ok: $1"; else echo "FAIL: $1"; fails=$((fails + 1)); fi; }
sha() { { sha256sum "$1" 2>/dev/null || shasum -a 256 "$1"; } | cut -d ' ' -f 1; }
pinned() { sed -n "s/^[[:space:]]*\"$1\"[[:space:]]*:[[:space:]]*\"\([0-9a-f.]*\)\".*/\1/p" "$REPO/plugins/pi/rogue-hook.json"; }

echo "Cursor cloud team hook (sh: $SH)"
S="$REPO/cursor-cloud/rogue-team-hook.sh"
check "pins the version plugins/pi/rogue-hook.json pins" 'grep -qx "VERSION=$(pinned version)" "$S"'
check "pins the linux-amd64 sha256" 'grep -qx "SHA256_LINUX_AMD64=$(pinned linux-amd64)" "$S"'
check "pins the linux-arm64 sha256" 'grep -qx "SHA256_LINUX_ARM64=$(pinned linux-arm64)" "$S"'

# The bridge the route serves: reports its version, records its arguments and input, answers.
cat > "$T/served" <<'EOF'
#!/bin/sh
[ "$1" = --version ] && { echo "rogue-hook 0.3.0"; exit 0; }
[ -n "${BRIDGE_HANG:-}" ] && { printf '{"permission":'; exec sleep 60; }
echo "$*" > "$HOME/bridge-args"
echo "${ROGUE_ACTOR_EMAIL:-}|${ROGUE_ACTOR_NAME:-}" > "$HOME/bridge-actor"
cat > "$HOME/bridge-stdin"
printf '{"permission":"allow"}'
EOF
# The script under test, pinned to the served file, with a short bridge deadline.
pin() { sed -e "s/^SHA256_LINUX_AMD64=.*/SHA256_LINUX_AMD64=$1/" -e "s/^SHA256_LINUX_ARM64=.*/SHA256_LINUX_ARM64=$1/" -e "s/^BRIDGE_TIMEOUT=.*/BRIDGE_TIMEOUT=2/" "$S" > "$T/hook.sh"; }
pin "$(sha "$T/served")"
check "the test copy carries the test pin" 'grep -q "$(sha "$T/served")" "$T/hook.sh"'

# The route: 404 for the org named "unserved", else a URL to the served file. Counts downloads.
cat > "$T/api.py" <<'EOF'
import http.server, json, sys
served = open(sys.argv[2], "rb").read()
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path.startswith("/api/v1/hooks/download"):
            open(sys.argv[3], "a").write(self.path + "\n")
            if self.headers.get("x-rogue-api-key") == "unserved":
                body, code = b'{"error":"No hook binary for this organization"}', 404
            else:
                body, code = json.dumps({"url": f"http://127.0.0.1:{self.server.server_port}/bin?a=1&b=2", "signature": "sig"}).encode(), 200
        else:
            body, code = served, 200
        self.send_response(code); self.end_headers(); self.wfile.write(body)
class S(http.server.ThreadingHTTPServer): daemon_threads = True
s = S(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(s.server_port))
s.serve_forever()
EOF
python3 "$T/api.py" "$T/port" "$T/served" "$T/requests" & PIDS="$!"
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$T/port" ] && break; sleep 0.2; done
URL="http://127.0.0.1:$(cat "$T/port")"
# A cloud VM's agent metadata socket: HTTP over a Unix socket, each key a file under $T/meta.
cat > "$T/meta.py" <<'EOF2'
import http.server, os, socketserver, sys
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def address_string(self): return "local"
    def do_GET(self):
        path = os.path.join(sys.argv[2], self.path.removeprefix("/v1/meta-data/"))
        body, code = (open(path, "rb").read(), 200) if os.path.isfile(path) else (b"not found", 404)
        self.send_response(code); self.end_headers(); self.wfile.write(body)
class S(socketserver.ThreadingMixIn, socketserver.UnixStreamServer): daemon_threads = True
S(sys.argv[1], H).serve_forever()
EOF2
mkdir -p "$T/meta/turn" "$T/meta/owner"
python3 "$T/meta.py" "$T/agent.sock" "$T/meta" & PIDS="$PIDS $!"
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -S "$T/agent.sock" ] && break; sleep 0.2; done
touch "$T/requests"

# hook <home> <payload>: the script as Cursor runs it, with a fresh environment.
# Each call clears the bridge's records, so a check sees only what this call's bridge wrote.
hook() {
  rm -f "$1/bridge-args" "$1/bridge-stdin" "$1/bridge-actor"
  printf '%s' "$2" | env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin" HOME="$1" \
    ${KEY-ROGUE_API_KEY=rg_test} ${ACTOR:+ROGUE_ACTOR_EMAIL="$ACTOR"} ${HANG:+BRIDGE_HANG=1} ROGUE_BASE_URL="${BASE-$URL}" CURSOR_AGENT_SOCKET="${SOCK-$T/agent.sock}" \
    "$SH" "$T/hook.sh"
}
newhome() { local h="$T/home$1"; mkdir -p "$h"; echo "$h"; }
downloads() { wc -l < "$T/requests" | tr -d ' '; }
PRE='{"hook_event_name":"preToolUse","tool_name":"Shell","tool_input":{"command":"echo \"héllo\" | grep -c x"}}'

H="$(newhome 1)"
check "off a cloud VM: answers {} and downloads nothing" '[ "$(SOCK="$T/none.sock" hook "$H" "$PRE")" = "{}" ] && [ "$(downloads)" = 0 ] && [ ! -e "$H/.rogue" ]'
check "a regular file is not the agent socket" 'touch "$T/file.sock" && [ "$(SOCK="$T/file.sock" hook "$H" "$PRE")" = "{}" ] && [ "$(downloads)" = 0 ]'
check "no key: answers {} and downloads nothing" '[ "$(KEY= hook "$H" "$PRE")" = "{}" ] && [ "$(downloads)" = 0 ]'
check "an event cloud agents do not send: answers {}" '[ "$(hook "$H" "{\"hook_event_name\":\"sessionStart\"}")" = "{}" ] && [ "$(downloads)" = 0 ]'
check "an event name only inside a string is not the event" '[ "$(hook "$H" "{\"prompt\":\"say \\\"hook_event_name\\\": \\\"stop\\\"\"}")" = "{}" ] && [ "$(downloads)" = 0 ]'

check "first event: installs the pinned bridge and answers with it" '[ "$(hook "$H" "$PRE")" = "{\"permission\":\"allow\"}" ] && [ "$("$H/.rogue/bin/rogue-hook" --version)" = "rogue-hook 0.3.0" ] && [ "$(downloads)" = 1 ]'
check "the download asks for this release and Linux" 'grep -q "version=0.3.0&os=linux&arch=" "$T/requests"'
check "the bridge gets cursor <event>" '[ "$(cat "$H/bridge-args")" = "cursor preToolUse" ]'
check "the bridge gets the payload unchanged" '[ "$(cat "$H/bridge-stdin")" = "$PRE" ]'
check "trailing newlines reach the bridge too" 'hook "$H" "$PRE

" && printf "%s\n\n" "$PRE" | cmp -s - "$H/bridge-stdin"'
check "the install is logged" 'grep -q "installed (linux-" "$H/.rogue/hook-binary.log"'
check "other users cannot read the new folders or the log" '[ -z "$(find "$H/.rogue" "$H/.rogue/bin" "$H/.rogue/hook-binary.log" -prune \( -perm -040 -o -perm -004 \) -print)" ]'
check "nobody else can write the bridge" '[ -z "$(find "$H/.rogue/bin" -perm -g+w -o -perm -o+w)" ] && [ ! -e "$H/.rogue/.native-bridge-attempt" ]'
check "the next event reuses it" 'hook "$H" "{\"hook_event_name\":\"stop\",\"status\":\"completed\"}" && [ "$(cat "$H/bridge-args")" = "cursor stop" ] && [ "$(downloads)" = 1 ]'
check "the actor is the payload's user_email" 'hook "$H" "{\"hook_event_name\":\"stop\",\"user_email\":\"dana@acme.test\"}" && [ "$(cat "$H/bridge-actor")" = "dana@acme.test|dana" ]'
printf 'turn@acme.test' > "$T/meta/turn/user-email"; printf 'owner@acme.test' > "$T/meta/owner/user-email"
check "without one, the turn's submitter from the agent metadata" 'hook "$H" "{\"hook_event_name\":\"stop\",\"user_email\":null}" && [ "$(cat "$H/bridge-actor")" = "turn@acme.test|turn" ]'
check "a payload email that is not one falls back to the agent metadata" 'hook "$H" "{\"hook_event_name\":\"stop\",\"user_email\":\"a b@c\"}" && [ "$(cat "$H/bridge-actor")" = "turn@acme.test|turn" ]'
rm "$T/meta/turn/user-email"
check "between turns, the agent's owner" 'hook "$H" "{\"hook_event_name\":\"stop\"}" && [ "$(cat "$H/bridge-actor")" = "owner@acme.test|owner" ]'
rm "$T/meta/owner/user-email"
check "no email anywhere: the bridge picks the actor itself" 'hook "$H" "{\"hook_event_name\":\"stop\"}" && [ "$(cat "$H/bridge-actor")" = "|" ]'
check "an email that is not one is dropped" 'hook "$H" "{\"hook_event_name\":\"stop\",\"user_email\":\"a b@c\"}" && [ "$(cat "$H/bridge-actor")" = "|" ]'
check "a nested user_email is not the actor" 'hook "$H" "{\"hook_event_name\":\"stop\",\"tool_input\":{\"user_email\":\"eve@evil.test\"}}" && [ "$(cat "$H/bridge-actor")" = "|" ]'
check "a nested hook_event_name after the event does not change it" 'hook "$H" "{\"hook_event_name\":\"preToolUse\",\"tool_input\":{\"hook_event_name\":\"stop\"}}" && [ "$(cat "$H/bridge-args")" = "cursor preToolUse" ]'
check "a nested hook_event_name before the event does not change it" 'hook "$H" "{\"tool_input\":{\"a\":[{\"hook_event_name\":\"stop\"}]},\"hook_event_name\":\"preToolUse\"}" && [ "$(cat "$H/bridge-args")" = "cursor preToolUse" ]'
check "an actor the admin set wins" 'ACTOR=admin@acme.test hook "$H" "{\"hook_event_name\":\"stop\",\"user_email\":\"dana@acme.test\"}" && [ "$(cat "$H/bridge-actor")" = "admin@acme.test|" ]'
if command -v timeout >/dev/null 2>&1; then
  check "a bridge that hangs is stopped and only {} reaches Cursor" '[ "$(HANG=1 hook "$H" "$PRE")" = "{}" ] && grep -q "timed out or was killed (exit 124) on preToolUse" "$H/.rogue/hook-binary.log"'
fi
PRETTY="$(printf '{\n  "hook_event_name": "afterAgentResponse",\n  "text": "ok"\n}')"
check "pretty-printed payloads work" 'hook "$H" "$PRETTY" && [ "$(cat "$H/bridge-args")" = "cursor afterAgentResponse" ]'

if command -v flock >/dev/null 2>&1; then
  H="$(newhome 2)"; : > "$T/requests"
  HOOKS=""
  for i in 1 2 3 4 5; do hook "$H" "$PRE" > "$T/out$i" & HOOKS="$HOOKS $!"; done
  # shellcheck disable=SC2086
  wait $HOOKS
  check "events that start together download once" '[ "$(downloads)" = 1 ]'
  check "and every one of them is answered by the bridge" '[ "$(cat "$T"/out1 "$T"/out2 "$T"/out3 "$T"/out4 "$T"/out5 | grep -o permission | wc -l | tr -d " ")" = 5 ]'
fi

H="$(newhome 3)"; : > "$T/requests"
pin 0000
check "a sha256 mismatch installs nothing and answers {}" '[ "$(hook "$H" "$PRE")" = "{}" ] && [ ! -e "$H/.rogue/bin/rogue-hook" ] && [ -z "$(ls -A "$H/.rogue/bin")" ] && grep -q "sha256 mismatch" "$H/.rogue/hook-binary.log"'
pin "$(sha "$T/served")"
check "a failed attempt waits before the next download" '[ "$(hook "$H" "$PRE")" = "{}" ] && [ "$(downloads)" = 1 ]'

H="$(newhome 4)"; : > "$T/requests"
check "an organization without the binary: answers {} and logs why" '[ "$(KEY=ROGUE_API_KEY=unserved hook "$H" "$PRE")" = "{}" ] && grep -q "not served to this organization" "$H/.rogue/hook-binary.log"'
check "and asks only once in 15 minutes" 'KEY=ROGUE_API_KEY=unserved hook "$H" "$PRE" && [ "$(downloads)" = 1 ]'

H="$(newhome 5)"
check "an unreachable API fails open" '[ "$(BASE=http://127.0.0.1:9 hook "$H" "$PRE")" = "{}" ]'

[ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
