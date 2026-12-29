#!/usr/bin/env bash
# tests/test_native_bridge_sh.sh — the hand-off seam: native-bridge-install.sh downloads the
# native bridge for the first time through a mock /api/v1/hooks/download, verifies it against the
# pin and installs it at ~/.rogue/bin/rogue-hook; hook.sh then hands every event to it. A stub
# script stands in for the binary so this needs no Rust build.
#
# Override with TEST_SH=dash to catch bashisms (hooks.json runs every script via `sh`).
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
SH="${TEST_SH:-sh}"
WORK="$(mktemp -d)"
PLUGIN="$WORK/plugin"
SRV="$WORK/srv"
export HOME="$WORK/home"
BIN_DIR="$HOME/.rogue/bin"
BIN="$BIN_DIR/rogue-hook"
mkdir -p "$HOME" "$SRV"
cp -R "$REPO/plugins/rogue" "$PLUGIN"
rm -f "$PLUGIN/rogue-hook.json"
unset ROGUE_NATIVE_BRIDGE_DIR ROGUE_NATIVE_BRIDGE ROGUE_NATIVE_BRIDGE_CLAUDE CLAUDE_CODE_REMOTE

cleanup() {
  [ -n "${MOCK_PID:-}" ] && { kill "$MOCK_PID"; wait "$MOCK_PID"; } 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

# The mock picks a free port and reports it once listening.
python3 "$REPO/tests/native_bridge_server.py" 0 "$SRV" &
MOCK_PID=$!
for _ in $(seq 1 100); do
  [ -s "$SRV/port" ] && break
  kill -0 "$MOCK_PID" 2>/dev/null || break
  sleep 0.1
done
if [ ! -s "$SRV/port" ]; then
  if kill -0 "$MOCK_PID" 2>/dev/null; then echo "FAIL: mock server did not report its port within 10s"
  else echo "FAIL: mock server exited before reporting its port"; fi
  exit 1
fi
PORT="$(cat "$SRV/port")"

cat > "$HOME/.rogue-env" <<EOF2
export ROGUE_API_KEY=test-key
export ROGUE_BASE_URL=http://127.0.0.1:${PORT}
EOF2
chmod 600 "$HOME/.rogue-env"

# Stub binary: answers --version (or never does, with STUB_HANG) and echoes its arguments and stdin
# as the hook answer.
stub() { # <version>
  printf '#!/bin/sh\n[ "$1" = --version ] && [ -n "$STUB_HANG" ] && exec sleep 30\n[ "$1" = --version ] && { echo "rogue-hook %s"; exit 0; }\nprintf "{\\"native\\":\\"%%s %%s root=%%s\\",\\"stdin\\":%%s}" "$1" "$2" "$ROGUE_PLUGIN_ROOT" "$(cat)"\n' "$1" > "$SRV/blob"
}
sha() { { sha256sum "$1" 2>/dev/null || shasum -a 256 "$1"; } | cut -d ' ' -f 1; }
pin() { # <version> <sha256 for this platform>
  local platform
  case "$(uname -s)-$(uname -m)" in
    Darwin-*) platform=darwin-universal ;;
    Linux-x86_64) platform=linux-amd64 ;;
    *) platform=linux-arm64 ;;
  esac
  printf '{\n  "version": "%s",\n  "sha256": {\n    "%s": "%s"\n  }\n}\n' "$1" "$platform" "$2" > "$PLUGIN/rogue-hook.json"
}
install() { # [extra env...]
  : > "$SRV/requests"
  env ROGUE_API_KEY='' ROGUE_BASE_URL='' ROGUE_NATIVE_BRIDGE_RETRY=0 "$@" \
    "$SH" "$PLUGIN/scripts/native-bridge-install.sh" "$PLUGIN"
}
hook() { # <event> <payload> [extra env...]
  local event="$1" payload="$2"; shift 2
  printf '%s' "$payload" | env CLAUDE_CODE_ENTRYPOINT=cli CLAUDE_PLUGIN_ROOT="$PLUGIN" \
    ROGUE_BASE_URL=http://127.0.0.1:9 "$@" "$SH" "$PLUGIN/scripts/hook.sh" "$event"
}
log() { cat "$HOME/.rogue/hook-binary.log" 2>/dev/null; }
installed() { [ -x "$BIN" ] && echo present || echo absent; }
reported() { "$BIN" --version 2>/dev/null; }
staged() { ls -A "$HOME/.rogue/updates" 2>/dev/null; }

fails=0
check() { # <label> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "  ok: $1"; else echo "FAIL: $1 (expected [$2], got [$3])"; fails=$((fails + 1)); fi
}
contains() { # <label> <needle> <haystack>
  case "$3" in *"$2"*) echo "  ok: $1" ;; *) echo "FAIL: $1 ([$2] not in [$3])"; fails=$((fails + 1)) ;; esac
}

echo "no pin: nothing installed, no download, the script keeps the event"
stub 0.1.0
install
check "no request" "" "$(cat "$SRV/requests")"
check "hook.sh answers itself" "{}" "$(hook PreToolUse '{}' ROGUE_API_KEY='')"

echo "pin, binary missing: hook.sh still answers itself and starts the download"
pin 0.1.0 "$(sha "$SRV/blob")"
# Under a group-writable umask too: the install must still be one the hand-off accepts.
check "script answer" "{}" "$(umask 002; hook PreToolUse '{}' ROGUE_API_KEY='' ROGUE_NATIVE_BRIDGE_RETRY=0)"
# The log line follows the rename, so wait for both.
for _ in $(seq 1 100); do [ "$(installed)" = present ] && case "$(log)" in *installed*) break ;; esac; sleep 0.1; done
check "the detached download installed it" "present" "$(installed)"
check "at the fixed path" "rogue-hook 0.1.0" "$(reported)"
contains "log reports install" "rogue-hook 0.1.0: installed" "$(log)"
contains "lookup carries version and platform" "/api/v1/hooks/download?version=0.1.0&os=" "$(head -n 1 "$SRV/requests")"
contains "lookup carries the API key" "key=test-key" "$(head -n 1 "$SRV/requests")"
contains "presigned URL is fetched intact" "/blob?X-Amz-Signature=abc&X-Amz-Expires=300" "$(sed -n 2p "$SRV/requests")"

echo "binary present: hook.sh hands the event, its payload and the plugin root to it"
check "native answer relayed" "{\"native\":\"claude PreToolUse root=$PLUGIN\",\"stdin\":{\"tool_name\":\"Bash\"}}" "$(hook PreToolUse '{"tool_name":"Bash"}')"
check "managed hooks outside the endpoint's bridge never hand off" '{}' "$(hook PreToolUse '{}' ROGUE_HOOK_SOURCE=managed ROGUE_API_KEY='')"
# The endpoint's bridge sits in its app bundle. Its managed hooks take the binary from the account's
# home only; `id` names an account that does not exist, so no real home's binary runs here.
ENDPOINT_BRIDGE="$WORK/Rogue Security.app/Contents/Resources/claude-bridge"
mkdir -p "${ENDPOINT_BRIDGE%/*}" "$WORK/no-account"
cp -R "$PLUGIN" "$ENDPOINT_BRIDGE"
printf '#!/bin/sh\necho rogue-no-such-account\n' > "$WORK/no-account/id"
chmod 755 "$WORK/no-account/id"
check "endpoint managed hooks ignore \$HOME and ROGUE_NATIVE_BRIDGE_DIR" '{}' \
  "$(hook PreToolUse '{}' CLAUDE_PLUGIN_ROOT="$ENDPOINT_BRIDGE" ROGUE_HOOK_SOURCE=managed ROGUE_API_KEY='' \
     ROGUE_NATIVE_BRIDGE_DIR="$BIN_DIR" PATH="$WORK/no-account:$PATH")"
check "ROGUE_NATIVE_BRIDGE=0 keeps the script" '{}' "$(hook PreToolUse '{}' ROGUE_NATIVE_BRIDGE=0 ROGUE_API_KEY='' HOME="$WORK/empty")"
check "ROGUE_NATIVE_BRIDGE_CLAUDE=0 keeps the script" '{}' "$(hook PreToolUse '{}' ROGUE_NATIVE_BRIDGE_CLAUDE=0 ROGUE_API_KEY='' HOME="$WORK/empty")"
check "a relative plugin root never hands off" '{}' "$(cd "$WORK" && printf '{}' | env CLAUDE_CODE_ENTRYPOINT=cli CLAUDE_PLUGIN_ROOT=plugin ROGUE_API_KEY='' HOME="$WORK/empty" "$SH" plugin/scripts/hook.sh PreToolUse)"
printf 'export ROGUE_NATIVE_BRIDGE=0\nexport ROGUE_API_KEY=test-key\nexport ROGUE_BASE_URL=http://127.0.0.1:9\n' > "$WORK/kill-env"
mkdir -p "$WORK/kill-home"; cp "$WORK/kill-env" "$WORK/kill-home/.rogue-env"; chmod 600 "$WORK/kill-home/.rogue-env"
mkdir -p "$WORK/kill-home/.rogue/bin"; cp "$BIN" "$WORK/kill-home/.rogue/bin/"
check "the kill switch works from the env file" '{}' "$(hook PreToolUse '{}' HOME="$WORK/kill-home")"
rm -f "$PLUGIN/rogue-hook.json"
check "an installed binary gets the event with no pin" "{\"native\":\"claude PreToolUse root=$PLUGIN\",\"stdin\":{}}" "$(hook PreToolUse '{}')"
pin 0.1.0 "$(sha "$SRV/blob")"
check "heartbeat hands off" "{\"native\":\"heartbeat claude root=$PLUGIN\",\"stdin\":}" \
  "$(env CLAUDE_CODE_ENTRYPOINT=cli CLAUDE_PLUGIN_ROOT="$PLUGIN" "$SH" "$PLUGIN/scripts/heartbeat.sh" SessionStart </dev/null)"

echo "a binary another user could replace never runs"
chmod o+w "$BIN"
check "other-writable binary keeps the script" '{}' "$(hook PreToolUse '{}' ROGUE_API_KEY='' ROGUE_NATIVE_BRIDGE_RETRY=0)"
chmod 755 "$BIN"
chmod g+w "$BIN_DIR"
check "group-writable directory keeps the script" '{}' "$(hook PreToolUse '{}' ROGUE_API_KEY='' ROGUE_NATIVE_BRIDGE_RETRY=0)"
chmod 755 "$BIN_DIR"
check "a protected binary runs again" "{\"native\":\"claude PreToolUse root=$PLUGIN\",\"stdin\":{}}" "$(hook PreToolUse '{}')"

echo "a symlinked binary keeps the script, even when its target is protected"
mkdir -p "$WORK/elsewhere"; cp "$BIN" "$WORK/elsewhere/rogue-hook"
mv "$BIN" "$WORK/saved-bin"; ln -s "$WORK/elsewhere/rogue-hook" "$BIN"
check "a symlinked binary keeps the script" '{}' "$(hook PreToolUse '{}' ROGUE_API_KEY='' ROGUE_NATIVE_BRIDGE_RETRY=0)"
rm "$BIN"; mv "$WORK/saved-bin" "$BIN"

echo "a binary the system refuses to start: the script sends the event itself"
cp "$BIN" "$WORK/good-bin"
# The launch fails before the binary reads anything, as when anti-tamper denies an unsigned one.
printf '#!/nonexistent/interpreter\n' > "$BIN"
: > "$SRV/posts"
check "the script answers" '{}' \
  "$(hook PreToolUse '{"tool_name":"Bash"}' ROGUE_BASE_URL="http://127.0.0.1:$PORT" ROGUE_NATIVE_BRIDGE_RETRY=0 2>/dev/null)"
contains "with the payload the binary never read" '"tool_name":"Bash"' "$(cat "$SRV/posts")"
# The macOS endpoint's anti-tamper refuses it by killing it before it runs.
printf '#!/bin/sh\nkill -9 $$\n' > "$BIN"
: > "$SRV/posts"
check "a binary killed at launch: the script answers" '{}' \
  "$(hook PreToolUse '{"tool_name":"Bash"}' ROGUE_BASE_URL="http://127.0.0.1:$PORT" ROGUE_NATIVE_BRIDGE_RETRY=0 2>/dev/null)"
contains "and sends the payload" '"tool_name":"Bash"' "$(cat "$SRV/posts")"

echo "a binary that crashes: the agent never sees its status, the script does the job"
printf '#!/bin/sh\nkill -SEGV $$\n' > "$BIN"
: > "$SRV/posts"
check "a crash at launch: the script answers, status 0" '{} rc=0' \
  "$(hook PreToolUse '{"tool_name":"Bash"}' ROGUE_BASE_URL="http://127.0.0.1:$PORT" ROGUE_NATIVE_BRIDGE_RETRY=0 2>/dev/null; echo " rc=$?")"
contains "and sends the payload" '"tool_name":"Bash"' "$(cat "$SRV/posts")"
# After it read the input: nothing it wrote reaches the agent, and the script has no payload left.
printf '#!/bin/sh\ncat >/dev/null\nprintf "{\\"partial\\""\nkill -SEGV $$\n' > "$BIN"
check "a crash after reading: the script answers, status 0" '{} rc=0' \
  "$(hook PreToolUse '{"tool_name":"Bash"}' ROGUE_BASE_URL="http://127.0.0.1:$PORT" ROGUE_NATIVE_BRIDGE_RETRY=0 2>/dev/null; echo " rc=$?")"
printf '#!/bin/sh\ncat >/dev/null\nexit 2\n' > "$BIN"
check "status 2 outside Kiro is a crash too" '{} rc=0' \
  "$(hook PreToolUse '{}' ROGUE_BASE_URL="http://127.0.0.1:$PORT" ROGUE_NATIVE_BRIDGE_RETRY=0 2>/dev/null; echo " rc=$?")"
# A Kiro deny is status 2 on purpose: it reaches the agent, and the script does not run.
handoff() { # <family> - the hand-off alone; prints "script" when it returns
  printf '{}' | "$SH" -c '. "$1/scripts/native-bridge.sh"; rogue_native_handoff "$1" "$2" "$2" preToolUse; echo script' \
    sh "$PLUGIN" "$1" 2>/dev/null
  echo "rc=$?"
}
check "a Kiro deny keeps status 2" 'rc=2' "$(handoff kiro)"
printf '#!/bin/sh\ncat >/dev/null\nexit 0\n' > "$BIN"
check "status 0 is the binary's answer" 'rc=0' "$(handoff kiro)"
cat "$WORK/good-bin" > "$BIN"
check "the binary runs again" "{\"native\":\"claude PreToolUse root=$PLUGIN\",\"stdin\":{}}" "$(hook PreToolUse '{}')"

echo "an install root with a directory above it another user could replace: no exec, no installer"
chmod g+w "$HOME/.rogue"
check "group-writable ancestor keeps the script" '{}' "$(hook PreToolUse '{}' ROGUE_API_KEY='' ROGUE_NATIVE_BRIDGE_RETRY=0)"
mv "$BIN" "$WORK/saved-bin"
: > "$SRV/requests"
check "a missing binary there keeps the script" '{}' "$(hook PreToolUse '{}' ROGUE_API_KEY='' ROGUE_NATIVE_BRIDGE_RETRY=0)"
sleep 2
check "no installer was started" "" "$(cat "$SRV/requests")"
install
check "the installer refuses it too" "" "$(cat "$SRV/requests")"
contains "and logs why" "rogue-hook 0.1.0: $BIN_DIR is not protected from other users" "$(log)"
check "nothing written for it" "absent" "$(installed)"
chmod g-w "$HOME/.rogue"
mv "$WORK/saved-bin" "$BIN"

echo "an install root reached through a symlink: only root's own link is followed"
ln -s "$BIN_DIR" "$WORK/link"
check "our own symlink keeps the script" '{}' \
  "$(hook PreToolUse '{}' ROGUE_NATIVE_BRIDGE_DIR="$WORK/link" ROGUE_API_KEY='' ROGUE_NATIVE_BRIDGE_RETRY=0)"
mkdir -p "$WORK/empty-bin"; ln -s "$WORK/empty-bin" "$WORK/empty-link"
: > "$SRV/requests"
check "a missing binary under it keeps the script" '{}' \
  "$(hook PreToolUse '{}' ROGUE_NATIVE_BRIDGE_DIR="$WORK/empty-link" ROGUE_API_KEY='' ROGUE_NATIVE_BRIDGE_RETRY=0)"
sleep 2
check "and starts no installer" "" "$(cat "$SRV/requests")"
check "nothing written under it" "" "$(ls -A "$WORK/empty-bin")"
# Only root can chown a link, so a stat wrapper reports root as its owner when asked without -L.
# (On macOS every case here also runs through /var, a link root owns.)
mkdir -p "$WORK/root-stat"
cat > "$WORK/root-stat/stat" <<EOF
#!/bin/sh
real=\$(PATH=/usr/bin:/bin command -v stat)
case "\$1:\$2" in -c:%u|-f:%u) ;; *) exec "\$real" "\$@" ;; esac
flag=\$1; shift 2
for p; do
  if [ "\$p" = "$WORK/link" ]; then echo 0; else "\$real" "\$flag" '%u' "\$p" || exit 1; fi
done
EOF
chmod 755 "$WORK/root-stat/stat"
check "a root-owned symlink is followed" "{\"native\":\"claude PreToolUse root=$PLUGIN\",\"stdin\":{}}" \
  "$(hook PreToolUse '{}' ROGUE_NATIVE_BRIDGE_DIR="$WORK/link" PATH="$WORK/root-stat:$PATH")"
rm "$WORK/link"

echo "already installed: no download, and a binary that updated itself is never replaced"
printf '#!/bin/sh\necho "rogue-hook 9.9.9"\n' > "$BIN"
install
check "no request" "" "$(cat "$SRV/requests")"
check "the newer binary stays" "rogue-hook 9.9.9" "$(reported)"
rm -f "$BIN"

echo "an update lock held by the binary: the installer leaves the work to it"
LOCKFILE="$HOME/.rogue/.self-update.lock"
# The holder reports once it has the lock and keeps it until told to let go (30s at most). Released,
# not killed: flock(1) hands the lock to its command, which would outlive it.
READY="$WORK/lock-ready"; RELEASE="$WORK/lock-release"; rm -f "$READY" "$RELEASE"
if command -v flock >/dev/null 2>&1; then
  flock "$LOCKFILE" sh -c ': > "$1"; i=0; while [ ! -e "$2" ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i+1)); done' \
    sh "$READY" "$RELEASE" & HOLDER=$!
else
  perl -MFcntl=:flock -e 'my ($f, $r, $q) = @ARGV; open(my $l, ">>", $f) or die; flock($l, LOCK_EX) or die;
    open(my $s, ">", $r) or die; close $s; for (1..300) { last if -e $q; select(undef, undef, undef, 0.1) }' \
    "$LOCKFILE" "$READY" "$RELEASE" & HOLDER=$!
fi
for _ in $(seq 1 100); do [ -e "$READY" ] && break; sleep 0.1; done
check "the holder took the lock" "yes" "$([ -e "$READY" ] && echo yes || echo no)"
install
check "no request while it is held" "" "$(cat "$SRV/requests")"
check "nothing installed" "absent" "$(installed)"
: > "$RELEASE"
wait "$HOLDER" 2>/dev/null || true
install
check "installed once it is free" "rogue-hook 0.1.0" "$(reported)"
rm -f "$BIN"

echo "a download that does not match the pin is never installed"
stub 0.2.0
pin 0.2.0 "0000000000000000000000000000000000000000000000000000000000000000"
install
check "no binary" "absent" "$(installed)"
contains "log reports mismatch" "sha256 mismatch" "$(log)"
check "no temp file left" "" "$(staged)"
check "the event stays on the script" "{}" "$(hook PreToolUse '{}' ROGUE_API_KEY='' ROGUE_NATIVE_BRIDGE_RETRY=999999 ROGUE_NATIVE_BRIDGE_DIR="$BIN_DIR" HOME="$WORK/empty")"

echo "a binary that reports another version is not installed"
pin 0.3.0 "$(sha "$SRV/blob")"
install
check "no binary" "absent" "$(installed)"
contains "log reports it" "does not run here" "$(log)"

echo "a staging directory other users can write: nothing is downloaded or run"
stub 0.1.0
pin 0.1.0 "$(sha "$SRV/blob")"
mkdir -p "$HOME/.rogue/updates"; chmod 775 "$HOME/.rogue/updates"
install
check "no binary" "absent" "$(installed)"
check "no download" "" "$(grep '^/blob' "$SRV/requests")"
contains "log reports it" "updates is not protected from other users" "$(log)"
chmod 755 "$HOME/.rogue/updates"

echo "a failed attempt is not retried inside the retry interval"
install ROGUE_NATIVE_BRIDGE_RETRY=900
check "no request" "" "$(cat "$SRV/requests")"

echo "the hand-off starts no installer inside the retry interval"
cp "$PLUGIN/scripts/native-bridge-install.sh" "$WORK/installer.orig"
printf '#!/bin/sh\n: > "%s"\n' "$WORK/installer-started" > "$PLUGIN/scripts/native-bridge-install.sh"
started() { [ -e "$WORK/installer-started" ] && echo yes || echo no; }
check "the script answers" "{}" "$(hook PreToolUse '{}' ROGUE_API_KEY='' ROGUE_NATIVE_BRIDGE_RETRY=900)"
sleep 0.5
check "no installer inside the interval" "no" "$(started)"
hook PreToolUse '{}' ROGUE_API_KEY='' ROGUE_NATIVE_BRIDGE_RETRY=0 >/dev/null
for _ in $(seq 1 50); do [ "$(started)" = yes ] && break; sleep 0.1; done
check "an installer outside it" "yes" "$(started)"
cp "$WORK/installer.orig" "$PLUGIN/scripts/native-bridge-install.sh"

echo "a binary that never answers --version is killed and not installed"
stub 0.5.0
pin 0.5.0 "$(sha "$SRV/blob")"
install STUB_HANG=1
check "no binary" "absent" "$(installed)"
contains "log reports it" "0.5.0: downloaded binary does not run here" "$(log)"
check "no temp file left" "" "$(staged)"

echo "a missing route answer installs nothing"
stub 0.4.0
pin 0.4.0 "$(sha "$SRV/blob")"
env ROGUE_API_KEY='' ROGUE_NATIVE_BRIDGE_RETRY=0 ROGUE_BASE_URL='' HOME="$WORK/nokey" \
  "$SH" "$PLUGIN/scripts/native-bridge-install.sh" "$PLUGIN"
check "no binary without an API key" "absent" "$(installed)"

echo "a protected Mac: the extension denies the rename and installs the binary from its .sig"
# Stands in for the macOS endpoint's extension: every rename onto the hook fails with EPERM, and
# the extension writes the source itself only when <source>.sig holds the release's signature.
SIGNATURE='dW50cnVzdGVk+IGNvbW1lbnQ6/c2lnbmF0dXJl='
mkdir -p "$WORK/sysext"
cat > "$WORK/sysext/mv" <<SHIM
#!/bin/sh
for dest; do :; done
src=""; for a; do case "\$a" in -*) ;; *) [ -n "\$src" ] || src=\$a ;; esac; done
[ "\$dest" = "$BIN" ] || exec /bin/mv "\$@"
[ "\$(cat "\$src.sig" 2>/dev/null)" = "$SIGNATURE" ] && cp "\$src" "\$dest"
echo "mv: rename \$src to \$dest: Operation not permitted" >&2
exit 1
SHIM
chmod 755 "$WORK/sysext/mv"
stub 0.1.0
pin 0.1.0 "$(sha "$SRV/blob")"
rm -f "$BIN"
printf '%s' "$SIGNATURE" > "$SRV/signature"
install PATH="$WORK/sysext:$PATH"
check "the extension installed it" "rogue-hook 0.1.0" "$(reported)"
contains "log reports install" "rogue-hook 0.1.0: installed" "$(tail -n 1 "$HOME/.rogue/hook-binary.log")"
check "no temp file or signature left" "" "$(staged)"
rm -f "$BIN" "$SRV/signature"
install PATH="$WORK/sysext:$PATH"
check "no signature from the route: nothing installed" "absent" "$(installed)"
contains "log reports it" "cannot install $BIN" "$(tail -n 1 "$HOME/.rogue/hook-binary.log")"
check "no temp file left" "" "$(staged)"

new_container() {
  rm -rf "$HOME/.rogue"
  rm -f "$SRV/delay" "$SRV/not-served"
  : > "$SRV/requests"; : > "$SRV/posts"
  stub 0.1.0
  pin 0.1.0 "$(sha "$SRV/blob")"
}
cloud_hook() { hook "$1" "$2" CLAUDE_CODE_REMOTE=true; }
timed() { # <command...> - sets ANSWER and TOOK (whole seconds)
  local started; started="$(date +%s)"
  ANSWER="$("$@")"
  TOOK=$(($(date +%s) - started))
}
at_most() { # <label> <seconds>
  check "$1 (at most $2s)" yes "$([ "$TOOK" -le "$2" ] && echo yes || echo "${TOOK}s")"
}
lookups() { grep -c '^/api/v1/hooks/download' "$SRV/requests" || true; }
posts() { grep -c "$1" "$SRV/posts" || true; }
wait_until_installed() {
  for _ in $(seq 1 150); do [ "$(installed)" = present ] && return 0; sleep 0.1; done
}
native_prompt() { printf '{"native":"claude UserPromptSubmit root=%s","stdin":{"prompt":"%s"}}' "$PLUGIN" "$1"; }

echo "a new Claude cloud container: the first message waits for the binary, which gets it"
new_container
timed cloud_hook UserPromptSubmit '{"prompt":"first"}'
check "the binary answers the first message" "$(native_prompt first)" "$ANSWER"
at_most "within the wait" 5
check "the script sent nothing" "0" "$(posts first)"

echo "a new cloud container, two hooks at once: the second waits for the first one's download"
new_container
echo 1.5 > "$SRV/delay"
cloud_hook UserPromptSubmit '{"prompt":"one"}' > "$WORK/one" & ONE=$!
for _ in $(seq 1 50); do grep -q '^/blob' "$SRV/requests" && break; sleep 0.1; done
cloud_hook UserPromptSubmit '{"prompt":"two"}' > "$WORK/two"
wait "$ONE"
check "the binary answers the first" "$(native_prompt one)" "$(cat "$WORK/one")"
check "and the second" "$(native_prompt two)" "$(cat "$WORK/two")"
check "one download" "1" "$(lookups)"
check "the script sent nothing" "" "$(cat "$SRV/posts")"

echo "a new cloud container, two hooks in the same instant"
new_container
cloud_hook UserPromptSubmit '{"prompt":"one"}' > "$WORK/one" & ONE=$!
cloud_hook UserPromptSubmit '{"prompt":"two"}' > "$WORK/two" & TWO=$!
wait "$ONE" "$TWO"
check "the binary answers the first" "$(native_prompt one)" "$(cat "$WORK/one")"
check "and the second" "$(native_prompt two)" "$(cat "$WORK/two")"
check "one download" "1" "$(lookups)"

echo "a download of 6 seconds in a cloud container: the first message still waits for the binary"
new_container
echo 6 > "$SRV/delay"
timed cloud_hook UserPromptSubmit '{"prompt":"first"}'
check "the binary answers the first message" "$(native_prompt first)" "$ANSWER"
check "the script sent nothing" "0" "$(posts first)"

echo "a slow download in a cloud container: one bounded wait, then the script does the job"
new_container
echo 14 > "$SRV/delay"
timed cloud_hook UserPromptSubmit '{"prompt":"slow"}'
check "the script answers" "{}" "$ANSWER"
at_most "after the wait" 11
check "the event is sent once" "1" "$(posts slow)"
timed cloud_hook PreToolUse '{"tool":"next"}'
check "the script answers the next event" "{}" "$ANSWER"
at_most "with no new wait" 2
check "sent once" "1" "$(posts next)"
check "one download" "1" "$(lookups)"
wait_until_installed
check "the binary takes over when it arrives" "$(native_prompt later)" "$(cloud_hook UserPromptSubmit '{"prompt":"later"}')"

echo "a refused or failed download in a cloud container ends the wait at once"
for failure in refused mismatch; do
  new_container
  case "$failure" in
    refused) touch "$SRV/not-served" ;;
    mismatch) pin 0.1.0 "$(printf '%064d' 0)" ;;
  esac
  timed cloud_hook UserPromptSubmit '{"prompt":"first"}'
  check "$failure: the script answers" "{}" "$ANSWER"
  at_most "$failure: before the wait ends" 2
  check "$failure: the event is sent once" "1" "$(posts first)"
  timed cloud_hook PreToolUse '{"tool":"next"}'
  at_most "$failure: the next event does not wait" 1
  check "$failure: it is sent once" "1" "$(posts next)"
  check "$failure: one download attempt" "1" "$(lookups)"
done
rm -f "$SRV/not-served"

echo "an installer that dies without a word costs a cloud container one wait, not one per event"
new_container
cp "$PLUGIN/scripts/native-bridge-install.sh" "$WORK/installer.orig"
echo 'exit 0' > "$PLUGIN/scripts/native-bridge-install.sh"
timed cloud_hook UserPromptSubmit '{"prompt":"first"}'
at_most "the first event" 11
timed cloud_hook PreToolUse '{"tool":"next"}'
at_most "the next event does not wait" 1
check "both are sent once" "2" "$(posts .)"
cp "$WORK/installer.orig" "$PLUGIN/scripts/native-bridge-install.sh"

echo "outside a cloud container no event waits"
new_container
echo 3 > "$SRV/delay"
timed hook UserPromptSubmit '{"prompt":"device"}'
check "the script answers" "{}" "$ANSWER"
at_most "at once" 1
check "the event is sent once" "1" "$(posts device)"
wait_until_installed
check "the binary takes over when it arrives" "$(native_prompt later)" "$(hook UserPromptSubmit '{"prompt":"later"}')"
rm -f "$BIN" "$SRV/delay"

echo "every plugin pins one rogue-hook, and one that sends Claude's Remote Control header"
PINNED="$(sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' "$REPO"/plugins/*/rogue-hook.json | sort -u)"
check "one version across plugins" "1" "$(printf '%s\n' "$PINNED" | wc -l | tr -d ' ')"
# 0.2.0 is the first release that sends x-rogue-remote-control (FIRE-3496).
check "0.2.0 or later" "0.2.0" "$(printf '0.2.0\n%s\n' "$PINNED" | sort -V | head -n 1)"

# Sources install.sh, runs the snippet (it names the plugin roots this run installed), then the
# bootstrap. Prints what install.sh printed.
bootstrap() { # <snippet>
  rm -f "$BIN" "$HOME/.rogue/.native-bridge-attempt"
  : > "$SRV/requests"
  env ROGUE_API_KEY='' ROGUE_BASE_URL='' ROGUE_INSTALL_LIB_ONLY=1 REPO="$REPO" PLUGIN="$PLUGIN" WORK="$WORK" \
    bash -c '. "$REPO/install.sh"; '"$1"'; install_native_bridge' 2>&1
}

echo "install.sh installs the binary from the pin of a plugin it installed"
stub 0.1.0
pin 0.1.0 "$(sha "$SRV/blob")"
OUT="$(bootstrap 'native_root "$PLUGIN"')"
check "installed at the fixed path" "rogue-hook 0.1.0" "$(reported)"
contains "and says so" "Native bridge" "$OUT"

echo "an organization the API does not serve: nothing installed, and install.sh does not warn"
touch "$SRV/not-served"
OUT="$(bootstrap 'native_root "$PLUGIN"')"
check "no binary" "absent" "$(installed)"
contains "log reports it" "0.1.0: not served to this organization" "$(tail -n 1 "$HOME/.rogue/hook-binary.log")"
check "install.sh prints nothing" "" "$OUT"
rm -f "$SRV/not-served"

echo "a release the API does not have: nothing installed, and install.sh warns"
touch "$SRV/missing"
OUT="$(bootstrap 'native_root "$PLUGIN"')"
check "no binary" "absent" "$(installed)"
contains "log names the release" "0.1.0: release 0.1.0 not found for" "$(tail -n 1 "$HOME/.rogue/hook-binary.log")"
contains "install.sh warns with this attempt's outcome" "not installed (release 0.1.0 not found for" "$OUT"
rm -f "$SRV/missing"

echo "only plugins this run installed count, and one whose installer makes no attempt is passed over"
# A stale Cursor copy from an earlier install, with a pin no download matches.
STALE="$WORK/stale-cursor"
cp -R "$PLUGIN" "$STALE"
sed "s/$(sha "$SRV/blob")/$(printf '%064d' 0)/" "$PLUGIN/rogue-hook.json" > "$STALE/rogue-hook.json"
# A plugin whose pin names no version: its installer stops before any attempt.
NOVERSION="$WORK/no-version"
cp -R "$PLUGIN" "$NOVERSION"
grep -v '"version"' "$PLUGIN/rogue-hook.json" > "$NOVERSION/rogue-hook.json"
OUT="$(bootstrap 'CURSOR_INSTALL_DIR="$WORK/stale-cursor"; native_root "$WORK/no-version"; native_root "$PLUGIN"')"
check "installed from the plugin this run installed" "rogue-hook 0.1.0" "$(reported)"
check "one download" "1" "$(grep -c '^/api/v1/hooks/download' "$SRV/requests")"
contains "and says so" "Native bridge" "$OUT"

echo "single-agent installs bootstrap from their own plugin"
OUT="$(bootstrap 'copilot_install_plugin() { mkdir -p "$HOME/.copilot/installed-plugins/rogue-copilot" && cp -R "$PLUGIN" "$HOME/.copilot/installed-plugins/rogue-copilot/rogue"; }; install_copilot')"
check "Copilot only" "rogue-hook 0.1.0" "$(reported)"
OUT="$(bootstrap 'CURSOR_INSTALL_DIR="$WORK/stale-cursor"; codex_install_plugin() { mkdir -p "$HOME/.codex/plugins/cache/rogue-marketplace/rogue" && cp -R "$PLUGIN" "$HOME/.codex/plugins/cache/rogue-marketplace/rogue/9.9.9"; }; install_codex')"
check "Codex only, beside a stale Cursor copy" "rogue-hook 0.1.0" "$(reported)"
if command -v node >/dev/null 2>&1; then
  GEMINI="$WORK/gemini"
  cp -R "$REPO/plugins/gemini" "$GEMINI"
  cp "$PLUGIN/rogue-hook.json" "$GEMINI/rogue-hook.json"
  OUT="$(bootstrap 'gemini_install_extension() { mkdir -p "$HOME/.gemini/extensions" && cp -R "$WORK/gemini" "$HOME/.gemini/extensions/rogue"; }; install_gemini')"
  check "Gemini only, through its Node installer" "rogue-hook 0.1.0" "$(reported)"
else
  echo "  SKIPPED: Gemini only (no node)"
fi

[ "$fails" -eq 0 ] || { echo "FAIL: $fails check(s)"; exit 1; }
echo "OK: native bridge hand-off and install"
