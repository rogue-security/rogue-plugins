#!/usr/bin/env bash
# plugins/pi/scripts/install.sh against a mock download route: bash tests/test_pi_sh.sh
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
PIDS=""
trap 'kill $PIDS 2>/dev/null; wait 2>/dev/null; rm -rf "$T"' EXIT
fails=0
check() { if eval "$2" >/dev/null 2>&1; then echo "  ok: $1"; else echo "FAIL: $1"; fails=$((fails + 1)); fi; }

# A bridge that reports a version: the real one prints "rogue-hook X.Y.Z".
fake_bridge() { printf '#!/bin/sh\n[ "$1" = --version ] && { echo "rogue-hook %s"; exit 0; }\necho "{}"\n' "$1"; }
sha() { { sha256sum "$1" 2>/dev/null || shasum -a 256 "$1"; } | cut -d ' ' -f 1; }

fake_bridge 0.3.0 > "$T/served"
PLUGIN="$T/plugin"
cp -R "$REPO/plugins/pi" "$PLUGIN"
pin() {
  printf '{\n  "version": "0.3.0",\n  "sha256": {\n    "darwin-universal": "%s",\n    "linux-amd64": "%s",\n    "linux-arm64": "%s"\n  }\n}\n' "$1" "$1" "$1" > "$PLUGIN/rogue-hook.json"
}
pin "$(sha "$T/served")"

# The route: 404 for the org named "unserved", else a URL to the served file.
cat > "$T/api.py" <<'EOF'
import http.server, json, sys
served = open(sys.argv[2], "rb").read()
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path.startswith("/api/v1/hooks/download"):
            if self.headers.get("x-rogue-api-key") == "unserved":
                body, code = b'{"error":"No hook binary for this organization"}', 404
            else:
                body, code = json.dumps({"url": f"http://127.0.0.1:{self.server.server_port}/bin", "signature": "sig"}).encode(), 200
        else:
            body, code = served, 200
        self.send_response(code); self.end_headers(); self.wfile.write(body)
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(s.server_port))
s.serve_forever()
EOF
python3 "$T/api.py" "$T/port" "$T/served" & PIDS="$!"
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$T/port" ] && break; sleep 0.2; done
URL="http://127.0.0.1:$(cat "$T/port")"

# install <home> [args...]: the installer with a fresh environment.
install() {
  local h="$1"; shift
  env -i PATH="${XPATH:+$XPATH:}/usr/bin:/bin:/usr/sbin:/sbin" HOME="$h" ROGUE_API_KEY="${KEY-rg_test}" ROGUE_BASE_URL="$URL" \
    ROGUE_TEST_SYSTEM_ENV_FILE="$T/no-system-env" \
    ${PI_DIR:+PI_CODING_AGENT_DIR="$PI_DIR"} bash "$PLUGIN/scripts/install.sh" "$@"
}
newhome() { local h="$T/home$1"; mkdir -p "$h"; chmod 755 "$h"; echo "$h"; }

echo "Pi installer"
H="$(newhome 1)"
check "installs the bridge, then the extension" 'install "$H" && [ "$("$H/.rogue/bin/rogue-hook" --version)" = "rogue-hook 0.3.0" ] && cmp -s "$H/.pi/agent/extensions/rogue-security.js" "$REPO/plugins/pi/rogue-security.js" && [ -f "$H/.rogue/plugins/pi/plugin.json" ]'
check "the bridge is the user's and nobody else can write it" '[ -O "$H/.rogue/bin/rogue-hook" ] && [ -z "$(find "$H/.rogue/bin" -perm -g+w -o -perm -o+w)" ]'
check "--status passes" 'install "$H" --status'
echo "// changed" >> "$H/.pi/agent/extensions/rogue-security.js"
check "--status fails on a modified extension" '! install "$H" --status'
check "--uninstall removes the extension and keeps the shared bridge" 'install "$H" --uninstall && [ ! -e "$H/.pi/agent/extensions/rogue-security.js" ] && [ ! -e "$H/.rogue/plugins/pi" ] && [ -x "$H/.rogue/bin/rogue-hook" ]'

H="$(newhome 2)"
mkdir -p "$H/.rogue/bin"; fake_bridge 0.4.0 > "$H/.rogue/bin/rogue-hook"; chmod 755 "$H/.rogue/bin/rogue-hook"
check "a bridge that knows Pi is kept, with no download" 'URL=http://127.0.0.1:9 install "$H" && [ "$("$H/.rogue/bin/rogue-hook" --version)" = "rogue-hook 0.4.0" ]'

H="$(newhome 3)"
mkdir -p "$H/.rogue/bin"; fake_bridge 0.2.0 > "$H/.rogue/bin/rogue-hook"; chmod 755 "$H/.rogue/bin/rogue-hook"
check "a bridge older than Pi support is replaced" 'install "$H" && [ "$("$H/.rogue/bin/rogue-hook" --version)" = "rogue-hook 0.3.0" ]'

H="$(newhome 4)"
pin 0000
check "a sha256 mismatch installs nothing" '! install "$H" && [ ! -e "$H/.rogue/bin/rogue-hook" ] && [ ! -e "$H/.pi/agent/extensions/rogue-security.js" ]'
pin "$(sha "$T/served")"

H="$(newhome 5)"
check "an organization without the binary is told so" 'KEY=unserved install "$H" 2>&1 | grep -q "does not serve the rogue-hook binary" && [ ! -e "$H/.pi/agent/extensions/rogue-security.js" ]'
check "no key, no install" 'KEY= install "$H" 2>&1 | grep -q "No ROGUE_API_KEY"'
printf 'export ROGUE_API_KEY=rg_file\nexport ROGUE_BASE_URL=%s\n' "$URL" > "$H/.rogue-env"; chmod 600 "$H/.rogue-env"
# The URL comes from the same file, as the bridge reads it; the environment's is ignored.
check "the key and URL come from ~/.rogue-env" 'KEY= URL=http://127.0.0.1:9 install "$H"'

H="$(newhome 6)"
check "PI_CODING_AGENT_DIR with ~ is expanded as Pi does" 'PI_DIR="~/custom" install "$H" && [ -f "$H/custom/extensions/rogue-security.js" ]'
check "a relative PI_CODING_AGENT_DIR is refused" '! PI_DIR="rel/dir" install "$H"'

H="$(newhome 8)"
mkdir -p "$H/.pi/agent/extensions"; : > "$H/.pi/agent/extensions/index.ts"
check "an extensions index.ts that hides Rogue's file installs nothing" 'install "$H" 2>&1 | grep -q "Pi would skip" && [ ! -e "$H/.rogue/bin/rogue-hook" ] && [ ! -e "$H/.pi/agent/extensions/rogue-security.js" ]'
H="$(newhome 10)"
check "an ignore file that leaves Rogue's file out fails --status" 'install "$H" && X="$H/.pi/agent/extensions" && printf "%s\n" "# x" "*.js" > "$X/.gitignore" && ! install "$H" --status && printf "%s\n" "!rogue-security.js" > "$X/.fdignore" && install "$H" --status && printf "%s\n" "other/rogue-security.js" "/rogue-*.js  " > "$X/.fdignore" && ! install "$H" --status'
# The install helper's PATH must not reach node for the no-node case.
if ! env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin" sh -c 'command -v node' >/dev/null 2>&1; then
H="$(newhome 11)"
check "without node, a package.json that may list Pi extensions fails --status" 'install "$H" && X="$H/.pi/agent/extensions" && echo "{\"name\":\"x\"}" > "$X/package.json" && install "$H" --status && echo "{\"pi\":{\"extensions\":[]}}" > "$X/package.json" && ! install "$H" --status'
fi
NODE="$(command -v node)"
if [ -n "$NODE" ]; then
  H="$(newhome 9)"; X="$H/.pi/agent/extensions"
  check "--status fails once a package.json entry point hides the extension" 'install "$H" && : > "$X/other.js" && echo "{\"pi\":{\"extensions\":[\"./missing.js\"]}}" > "$X/package.json" && XPATH="$(dirname "$NODE")" install "$H" --status && echo "{\"pi\":{\"extensions\":[\"other.js\"]}}" > "$X/package.json" && ! XPATH="$(dirname "$NODE")" install "$H" --status && : > "$X/index.ts" && echo "{\"pi\":{\"extensions\":[\"other.js\",\"./rogue-security.js\"]}}" > "$X/package.json" && XPATH="$(dirname "$NODE")" install "$H" --status'
fi

rm -f "$PLUGIN/rogue-hook.json"
H="$(newhome 7)"
check "a build with no pin refuses" '! install "$H" && [ ! -e "$H/.pi/agent/extensions/rogue-security.js" ]'

# Root install.sh: detection and --pi dispatch, with the installers stubbed.
lib() { env -i PATH="$1" HOME="$2" ROGUE_INSTALL_LIB_ONLY=1 NO_COLOR=1 /bin/bash -c '. "$0/install.sh" </dev/null; '"$3" "$REPO"; }
P="$T/root"; mkdir -p "$P/none" "$P/pi/.pi/agent" "$P/bin"
printf '#!/bin/sh\n' > "$P/bin/pi"; chmod +x "$P/bin/pi"
check "no Pi, not detected" '! lib /usr/bin:/bin "$P/none" pi_detected'
check "~/.pi/agent marks an install" 'lib /usr/bin:/bin "$P/pi" pi_detected'
check "pi on PATH marks an install" 'lib "$P/bin:/usr/bin:/bin" "$P/none" pi_detected'
stubs='configure_credentials() { :; }; install_pi() { echo pi; }; install_claude() { echo claude; }'
check "--pi installs only Pi" '[ "$(lib /usr/bin:/bin "$P/pi" "$stubs; main --pi" 2>/dev/null)" = pi ]'
check "--pi without Pi fails" '! lib /usr/bin:/bin "$P/none" "$stubs; main --pi" 2>/dev/null'
check "auto-detect includes Pi" 'lib /usr/bin:/bin "$P/pi" "$stubs; main" 2>/dev/null | grep -qx pi'
check "a failed explicit --pi fails the run" '! lib /usr/bin:/bin "$P/pi" "configure_credentials() { :; }; install_pi() { return 1; }; main --pi" 2>/dev/null'

[ "$fails" = 0 ] && echo "test_pi_sh.sh: all checks passed" || { echo "test_pi_sh.sh: $fails failure(s)"; exit 1; }
