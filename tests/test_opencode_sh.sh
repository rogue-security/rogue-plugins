#!/usr/bin/env bash
# OpenCode installer: per-user plugin file and bridge, the rogue-hook requirement (installed, updated
# or refused), the managed copy merged into an existing opencode.json(c), and the root install.sh dispatch.
set -u
REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
fails=0
ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1" >&2; fails=$((fails + 1)); }
check() { if eval "$2"; then ok "$1"; else fail "$1"; fi; }

H="$(mktemp -d "${TMPDIR:-/tmp}/opencode-home-' space-XXXX")"
P="$(mktemp -d "${TMPDIR:-/tmp}/opencode-sys-XXXX")"
trap 'rm -rf "$H" "$P"' EXIT
export HOME="$H" OPENCODE_TEST_MANAGED_CONFIG_DIR="$P/managed"
unset OPENCODE_CONFIG_DIR XDG_CONFIG_HOME ROGUE_API_KEY ROGUE_BASE_URL ROGUE_ACTOR_EMAIL ROGUE_ACTOR_NAME ROGUE_PLUGIN_ROOT
# A developer machine may hold a real /etc/rogue/env, which the first rogue-hook download reads; tests use a copy pointed at a missing file.
B="$P/bundle"; cp -R "$REPO/plugins/opencode" "$B"
sed -i.bak "s|/etc/rogue/env|$P/no-machine-env|g" "$B/scripts/"*.sh
INSTALL="$B/scripts/install.sh"
C="$H/.config/opencode"; ROOT="$C/rogue-security"; PLUGIN="$C/plugins/rogue-security.js"; BIN="$H/.rogue/bin/rogue-hook"
PIN="$(sed -n 's/^ *"version": "\([0-9.]*\)".*/\1/p' "$REPO/plugins/opencode/rogue-hook.json" | head -n 1)"
run() { bash "$INSTALL" "$@" >"$H/out" 2>"$H/err"; }

# A stand-in rogue-hook: reports the version in $FAKE_VERSION_FILE and "updates" itself to $FAKE_UPDATE_TO.
export FAKE_VERSION_FILE="$P/version"
fake_bin() {
  mkdir -p "$(dirname "$1")"
  printf '#!/bin/sh\ncase "$1" in\n  --version) cat "$FAKE_VERSION_FILE" ;;\n  self-update) [ -z "${FAKE_UPDATE_TO:-}" ] || echo "rogue-hook $FAKE_UPDATE_TO" > "$FAKE_VERSION_FILE" ;;\nesac\n' > "$1"
  chmod 755 "$1"
}
version() { echo "rogue-hook $1" > "$FAKE_VERSION_FILE"; }
nothing_installed() { [ ! -e "$PLUGIN" ] && [ ! -e "$ROOT" ] && [ -z "$(ls -A "$C" 2>/dev/null | grep -v '^plugins$')" ]; }

check "no rogue-hook and no key: refused, nothing installed" '! run && grep -q "Nothing was installed" "$H/err" && grep -q "no ROGUE_API_KEY" "$H/err" && nothing_installed'
fake_bin "$BIN"; version 0.0.1
check "an older rogue-hook that cannot update: refused" '! run && grep -q "found: 0.0.1" "$H/err" && nothing_installed'
check "an older rogue-hook updates itself, then installs" 'FAKE_UPDATE_TO="$PIN" run && [ "$(cat "$FAKE_VERSION_FILE")" = "rogue-hook $PIN" ]'
check "fresh install: shim and bridge" 'grep -q "^const ID = \"rogue-security\"$" "$PLUGIN" && [ -r "$ROOT/plugin.json" ] && [ -r "$ROOT/rogue-hook.json" ] && [ -r "$ROOT/scripts/env-file.sh" ] && [ ! -e "$ROOT/test" ]'
check "status passes" 'run --status && grep -q "per user, rogue-hook $PIN" "$H/out"'
version 99.0.0
check "a newer rogue-hook is accepted as is" 'run && [ "$(cat "$FAKE_VERSION_FILE")" = "rogue-hook 99.0.0" ]'
printf "ROGUE_API_KEY=x\n" > "$ROOT/env"; chmod 600 "$ROOT/env"
check "reinstall keeps the bridge env file, no leftovers" 'run && [ "$(cat "$ROOT/env")" = "ROGUE_API_KEY=x" ] && [ -z "$(ls -A "$C" | grep "^\.rogue")" ]'
mkdir "$C/.rogue-security.lock"
check "refuses while another install holds the lock" '! run && grep -q "remove .*lock and retry" "$H/err"'
touch -t 200001010000 "$C/.rogue-security.lock"
check "a lock left by a killed run is taken over after 10 minutes" 'run && [ ! -e "$C/.rogue-security.lock" ]'
check "OPENCODE_CONFIG_DIR wins" 'OPENCODE_CONFIG_DIR="$H/oc" run && [ -r "$H/oc/plugins/rogue-security.js" ] && [ -r "$H/oc/rogue-security/plugin.json" ]'
check "XDG_CONFIG_HOME is used" 'XDG_CONFIG_HOME="$H/xdg" run && [ -r "$H/xdg/opencode/plugins/rogue-security.js" ]'
check "a relative config folder is refused" '! OPENCODE_CONFIG_DIR=rel run && [ ! -e rel ]'
echo old > "$ROOT/marker"; chmod 555 "$C/plugins"
check "a failed shim write puts the previous bridge back" '! run && [ -r "$ROOT/marker" ] && [ -z "$(ls -A "$C" | grep "^\.rogue")" ]'
chmod 755 "$C/plugins"; rm -f "$ROOT/marker"
mkdir -p "$C/plugins"; echo "export default {}" > "$C/plugins/mine.js"
check "uninstall removes only Rogue's files" 'run --uninstall && [ ! -e "$PLUGIN" ] && [ ! -e "$ROOT" ] && [ -r "$C/plugins/mine.js" ] && [ -x "$BIN" ]'
check "status fails after uninstall" '! run --status'

# --managed, unprivileged: a copy of the bundle without the root check and chown.
M="$P/managed-bundle"; MD="$OPENCODE_TEST_MANAGED_CONFIG_DIR"; MCONF="$MD/opencode.json"
cp -R "$B" "$M"
sed -i.bak -e 's|\[ "$(id -u)" = 0 \]|true|' -e 's|chown -R 0:0|true|' -e 's|root_owned "$BIN" \&\& ||' -e 's|root_owned "$CONFIG_DIR" \&\& ||' -e 's|! root_owned "$CONFIG"|false|' "$M/scripts/install.sh"
mrun() { bash "$M/scripts/install.sh" --managed "$@" >"$H/out" 2>"$H/err"; }
version "$PIN"
check "managed without a binary of its own: refused, nothing installed" '! mrun && grep -q "Nothing was installed" "$H/err" && [ ! -e "$MD/rogue-security" ] && [ ! -e "$MCONF" ]'
run
fake_bin "$MD/rogue-security/bin/rogue-hook"
check "managed install creates the config and removes the per-user copy" 'mrun && [ "$(tr -d " \n" < "$MCONF")" = "{\"plugin\":[\"./rogue-security/plugin\"]}" ] && [ ! -e "$PLUGIN" ] && [ ! -e "$ROOT" ] && grep -q "Removed the per-user copy" "$H/out"'
check "managed copy: rogue.managed id, own binary, bridge" 'grep -q "^const ID = \"rogue.managed\"$" "$MD/rogue-security/plugin/index.js" && [ -x "$MD/rogue-security/bin/rogue-hook" ] && [ -r "$MD/rogue-security/scripts/native-bridge.sh" ]'
check "managed status passes" 'mrun --status'
chmod g+w "$MD/rogue-security/bin"
check "managed status refuses a binary other users can replace" '! mrun --status && grep -q "users other than root" "$H/err"'
chmod g-w "$MD/rogue-security/bin"
chmod g+w "$MD"
check "managed install refuses a config folder other users can change" '! mrun && grep -q "users other than root" "$H/err"'
chmod g-w "$MD"
check "per-user install stands down while the managed copy is installed" 'run && grep -q "no per-user copy is installed" "$H/out" && [ ! -e "$PLUGIN" ] && run --status && grep -q "managed OpenCode copy" "$H/out"'
check "managed uninstall removes the config it created" 'mrun --uninstall && [ ! -e "$MCONF" ] && [ ! -e "$MD/rogue-security" ]'

# Merged into an admin's JSONC, keeping comments and other plugins; idempotent; uninstall restores it.
cat > "$MD/opencode.jsonc" <<'EOF'
{
  // admin owned, "plugin": [] in a comment
  "$schema": "https://opencode.ai/config.json",
  "share": "disabled", /* keep */
  "plugin": ["corp-plugin@1.0.0"],
  "mcp": { "plugin": { "type": "local", "command": ["x"] } }
}
EOF
cp "$MD/opencode.jsonc" "$P/original.jsonc"
fake_bin "$MD/rogue-security/bin/rogue-hook"
check "managed install merges into an existing opencode.jsonc" 'mrun && mrun && [ ! -e "$MCONF" ] && [ "$(grep -o "./rogue-security/plugin" "$MD/opencode.jsonc" | wc -l | tr -d " ")" = 1 ] && grep -q "\"plugin\": \[\"./rogue-security/plugin\", \"corp-plugin@1.0.0\"\]" "$MD/opencode.jsonc" && grep -q "admin owned" "$MD/opencode.jsonc"'
cat > "$P/jsonc.mjs" <<'JS'
import { readFileSync } from "node:fs"
const text = readFileSync(process.argv[2], "utf8").replace(/("(?:\\.|[^"\\])*")|\/\/.*|\/\*[^]*?\*\//g, (m, str) => str ?? "")
const c = JSON.parse(text)
if (c.mcp.plugin.type !== "local" || c.plugin.join() !== "./rogue-security/plugin,corp-plugin@1.0.0") process.exit(1)
JS
check "the merged JSONC still parses" 'node "$P/jsonc.mjs" "$MD/opencode.jsonc"'
check "managed uninstall restores the admin file" 'mrun --uninstall && cmp -s "$P/original.jsonc" "$MD/opencode.jsonc"'
printf '{\n  "share": "disabled"\n}\n' > "$MD/opencode.jsonc"
fake_bin "$MD/rogue-security/bin/rogue-hook"
check "managed install adds a plugin list to a config without one" 'mrun && node -e "const c=JSON.parse(require(\"fs\").readFileSync(process.argv[1],\"utf8\")); if (c.share !== \"disabled\" || c.plugin[0] !== \"./rogue-security/plugin\") process.exit(1)" "$MD/opencode.jsonc"'
check "and uninstall leaves the admin's settings" 'mrun --uninstall && node -e "const c=JSON.parse(require(\"fs\").readFileSync(process.argv[1],\"utf8\")); if (c.share !== \"disabled\" || \"plugin\" in c) process.exit(1)" "$MD/opencode.jsonc"'
printf '{\n  "share": "disabled",\n  "plugin": []\n}\n' > "$MD/opencode.jsonc"
cp "$MD/opencode.jsonc" "$P/original.jsonc"
fake_bin "$MD/rogue-security/bin/rogue-hook"
check "an existing last \"plugin\": [] survives install and uninstall as valid JSON" 'mrun && mrun --uninstall && cmp -s "$P/original.jsonc" "$MD/opencode.jsonc"'
printf '{\n  "plugin": ["corp"] /* "./rogue-security/plugin" */\n}\n' > "$MD/opencode.jsonc"
fake_bin "$MD/rogue-security/bin/rogue-hook"
check "an entry inside a comment is not a registration" 'mrun && grep -q "\"plugin\": \[\"./rogue-security/plugin\", \"corp\"\]" "$MD/opencode.jsonc" && mrun --uninstall'
printf '{\n  "plugin": [\n    "a" // "./rogue-security/plugin"\n    , "b"\n  ]\n}\n' > "$MD/opencode.jsonc"
cp "$MD/opencode.jsonc" "$P/original.jsonc"
check "uninstall leaves a config whose only entry is in a comment untouched" 'mrun --uninstall && cmp -s "$P/original.jsonc" "$MD/opencode.jsonc"'
# As root this would install the real managed copy, so it runs only for other users.
check "--managed needs root" '[ "$(id -u)" = 0 ] || { ! bash "$INSTALL" --managed >/dev/null 2>"$H/err" && grep -q "must run as root" "$H/err"; }'

# Root install.sh: detection and --managed dispatch, with installers stubbed.
lib() { env -i PATH="$1" HOME="$2" ROGUE_INSTALL_LIB_ONLY=1 NO_COLOR=1 /bin/bash -c '. "$0/install.sh" </dev/null; '"$3" "$REPO"; }
mkdir -p "$P/v2/bin" "$P/home" "$P/u/.opencode/bin" "$P/cfg/.config/opencode"
printf '#!/bin/sh\n' > "$P/v2/bin/opencode2"; chmod +x "$P/v2/bin/opencode2"
printf '#!/bin/sh\n' > "$P/u/.opencode/bin/opencode"; chmod +x "$P/u/.opencode/bin/opencode"
check "nothing marks no OpenCode" '! lib /usr/bin:/bin "$P/home" opencode_detected'
check "opencode2 on PATH is detected" 'lib "$P/v2/bin:/usr/bin:/bin" "$P/home" opencode_detected'
check "~/.opencode/bin is detected" 'lib /usr/bin:/bin "$P/u" opencode_detected'
check "the config folder is detected" 'lib /usr/bin:/bin "$P/cfg" opencode_detected'
stubs='install_opencode() { echo "opencode $*"; }; install_claude_managed() { echo claude; }'
check "--managed --opencode installs only the OpenCode managed copy" '[ "$(lib /usr/bin:/bin "$P/home" "$stubs; main --managed --opencode")" = "opencode --managed" ]'
check "--opencode --status goes to the OpenCode installer" '[ "$(lib /usr/bin:/bin "$P/home" "$stubs; main --opencode --status")" = "opencode --status" ]'
check "--managed --opencode --uninstall removes the managed copy" '[ "$(lib /usr/bin:/bin "$P/home" "$stubs; main --managed --opencode --uninstall")" = "opencode --managed --uninstall" ]'
check "--status without --opencode is refused" '! lib /usr/bin:/bin "$P/home" "$stubs; main --claude --status" >/dev/null 2>&1'

[ "$fails" = 0 ] && echo "all OpenCode shell tests passed" || { echo "$fails failed" >&2; exit 1; }
