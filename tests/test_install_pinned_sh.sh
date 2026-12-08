#!/usr/bin/env bash
# tests/test_install_pinned_sh.sh - install.sh pinned to a release.
#
# The release-signing workflow fills ROGUE_PINNED_RELEASE and ROGUE_PINNED_SHA256 by
# text substitution, so this test pins a copy the same way (sed on the two lines) and
# runs it for real under a temporary HOME: a fake curl records each URL and serves a
# locally built Muse tarball whose installer leaves a marker, a tar wrapper records each
# extraction, and fake claude, codex and copilot CLIs record their arguments.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fails=0

ok()  { echo "  ok: $1"; }
bad() { echo "FAIL [$1]: $2"; fails=$((fails + 1)); }
check() { # <label> <expected> <actual>
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2], got [$3]"; fi
}
sha256() { { sha256sum "$1" 2>/dev/null || shasum -a 256 "$1"; } | cut -d' ' -f1; }

BIN="$WORK/bin"; mkdir -p "$BIN"
cat > "$BIN/curl" <<'STUB'
#!/usr/bin/env bash
out=""; url=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift ;; http*) url="$1" ;; esac
  shift
done
if [ -z "$out" ]; then printf '{}\n200'; exit 0; fi
echo "$url" >> "$HOME/urls"
cp "$TARBALL" "$out"
STUB
cat > "$BIN/fake-plugin-cli" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$HOME/$(basename "$0").log"
STUB
printf '#!/bin/sh\necho "$*" >> "$HOME/tar.log"\nexec %s "$@"\n' "$(command -v tar)" > "$BIN/tar"
printf '#!/bin/sh\n' > "$BIN/muse"
chmod +x "$BIN/curl" "$BIN/fake-plugin-cli" "$BIN/muse" "$BIN/tar"
for cli in claude codex copilot; do ln -s fake-plugin-cli "$BIN/$cli"; done

STAGE="$WORK/stage/rogue-plugin-muse/scripts"; mkdir -p "$STAGE"
printf '#!/bin/sh\ntouch "$HOME/muse-installed"\n' > "$STAGE/install.sh"
TARBALL="$WORK/rogue-plugin-muse.tar.gz"
tar -czf "$TARBALL" -C "$WORK/stage" rogue-plugin-muse
GOOD="$(sha256 "$TARBALL")"
OTHER="$(printf 'x' | { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1)"

pin() { # pin <out> <release> <pairs>: the workflow's substitution
  sed -e "s|^ROGUE_PINNED_RELEASE=\"\"\$|ROGUE_PINNED_RELEASE=\"$2\"|" \
      -e "s|^ROGUE_PINNED_SHA256=\"\"\$|ROGUE_PINNED_SHA256=\"$3\"|" "$REPO/install.sh" > "$1"
}

OUT="$WORK/out"
run() { # run <script> <home> [flag ...]; extra env comes from the caller's prefix
  local script="$1" home="$2"; shift 2
  mkdir -p "$home"
  set +e
  ( cd "$home" && env PATH="${RUN_PATH:-$BIN:$PATH}" HOME="$home" TARBALL="$TARBALL" NO_COLOR=1 \
      ROGUE_NON_INTERACTIVE=1 ROGUE_API_KEY=test-key ROGUE_NO_STATUSLINE=1 \
      ROGUE_PLUGIN_VERSION="${PLUGIN_VERSION:-}" bash "$script" "$@" ) > "$OUT" 2>&1
  LAST_RC=$?
  set -e
}
installed() { [ -f "$1/muse-installed" ] && echo yes || echo no; }
extracted() { [ -s "$1/tar.log" ] && echo yes || echo no; }

# The two lines exist exactly once, in the spelling the workflow substitutes.
check "install.sh has one empty ROGUE_PINNED_RELEASE line" 1 "$(grep -cx 'ROGUE_PINNED_RELEASE=""' "$REPO/install.sh")"
check "install.sh has one empty ROGUE_PINNED_SHA256 line" 1 "$(grep -cx 'ROGUE_PINNED_SHA256=""' "$REPO/install.sh")"

echo "== pinned, hash matches"
pin "$WORK/pinned.sh" r2099.01.01 "rogue-plugin-cortex.tar.gz=$OTHER rogue-plugin-muse.tar.gz=$GOOD"
check "the substitution took" 1 "$(grep -c '^ROGUE_PINNED_RELEASE="r2099.01.01"$' "$WORK/pinned.sh")"
H="$WORK/match"
PLUGIN_VERSION=r1999.01.01 run "$WORK/pinned.sh" "$H" --muse
check "exits 0" 0 "$LAST_RC"
check "downloads from the pinned release, not ROGUE_PLUGIN_VERSION" \
  "https://github.com/rogue-security/rogue-plugins/releases/download/r2099.01.01/rogue-plugin-muse.tar.gz" "$(cat "$H/urls")"
check "installs the archive" yes "$(installed "$H")"

echo "== pinned, hash mismatch"
pin "$WORK/bad.sh" r2099.01.01 "rogue-plugin-muse.tar.gz=$OTHER"
H="$WORK/mismatch"
run "$WORK/bad.sh" "$H" --muse
[ "$LAST_RC" != 0 ] && ok "exits non-zero" || bad "exits non-zero" "exited 0"
check "installs nothing" no "$(installed "$H")"
check "never extracts it" no "$(extracted "$H")"
check "names the mismatch" 1 "$(grep -c 'rogue-plugin-muse.tar.gz does not match the SHA-256 pinned for release r2099.01.01' "$OUT" || :)"

echo "== pinned, no pair for the archive"
pin "$WORK/nopair.sh" r2099.01.01 "rogue-plugin-cortex.tar.gz=$GOOD"
H="$WORK/nopair"
run "$WORK/nopair.sh" "$H" --muse
[ "$LAST_RC" != 0 ] && ok "exits non-zero" || bad "exits non-zero" "exited 0"
check "installs nothing" no "$(installed "$H")"
check "never extracts it" no "$(extracted "$H")"
check "names the refusal" 1 "$(grep -c 'rogue-plugin-muse.tar.gz has no pinned SHA-256 in release r2099.01.01' "$OUT" || :)"
H="$WORK/nopair-cursor"
run "$WORK/nopair.sh" "$H" --cursor
[ "$LAST_RC" != 0 ] && ok "an explicit --cursor exits non-zero" || bad "an explicit --cursor exits non-zero" "exited 0"
check "...never extracts it" no "$(extracted "$H")"
check "...names the refusal" 1 "$(grep -c 'rogue-plugin-cursor.tar.gz has no pinned SHA-256 in release r2099.01.01' "$OUT" || :)"
for a in pi opencode; do
  H="$WORK/nopair-$a"
  # The install folders each agent's detection accepts; no agent CLIs on PATH. The runner may set
  # XDG_CONFIG_HOME, so OpenCode's folder is named outright.
  mkdir -p "$H/.pi/agent" "$H/.config/opencode"
  OPENCODE_CONFIG_DIR="$H/.config/opencode" RUN_PATH="$BIN:/usr/bin:/bin" run "$WORK/nopair.sh" "$H" "--$a"
  [ "$LAST_RC" != 0 ] && ok "an explicit --$a exits non-zero" || bad "an explicit --$a exits non-zero" "exited 0"
  check "...never extracts it" no "$(extracted "$H")"
  check "...names the refusal" 1 "$(grep -c "rogue-plugin-$a.tar.gz has no pinned SHA-256 in release r2099.01.01" "$OUT" || :)"
done
echo "== pinned, no pair, auto-detected"
# The pin names no archive, so an agent the host itself shows (Cortex Code.app) is refused too.
pin "$WORK/nopairs.sh" r2099.01.01 "rogue-plugin-none.tar.gz=$GOOD"
H="$WORK/nopair-auto"
mkdir -p "$H/.cursor"
# No host agent CLIs on PATH: the fakes, Cursor's ~/.cursor and Muse are detected.
RUN_PATH="$BIN:/usr/bin:/bin" run "$WORK/nopairs.sh" "$H"
check "skips them and exits 0" 0 "$LAST_RC"
check "installs and extracts nothing" nono "$(installed "$H")$(extracted "$H")"
for a in cursor muse; do
  check "names the $a refusal" 1 "$(grep -c "rogue-plugin-$a.tar.gz has no pinned SHA-256" "$OUT" || :)"
done

echo "== unpinned (as shipped)"
H="$WORK/latest"
run "$REPO/install.sh" "$H" --muse
check "exits 0" 0 "$LAST_RC"
check "downloads releases/latest" \
  "https://github.com/rogue-security/rogue-plugins/releases/latest/download/rogue-plugin-muse.tar.gz" "$(cat "$H/urls")"
check "installs the archive without a hash" yes "$(installed "$H")"
H="$WORK/version"
PLUGIN_VERSION=r1999.01.01 run "$REPO/install.sh" "$H" --muse
check "ROGUE_PLUGIN_VERSION still picks the release" \
  "https://github.com/rogue-security/rogue-plugins/releases/download/r1999.01.01/rogue-plugin-muse.tar.gz" "$(cat "$H/urls")"

echo "== marketplaces"
H="$WORK/market-pinned"
run "$WORK/pinned.sh" "$H" --claude --codex --copilot
check "exits 0" 0 "$LAST_RC"
check "claude adds the marketplace at the tag" 1 "$(grep -cx 'plugin marketplace add rogue-security/rogue-plugins#r2099.01.01' "$H/claude.log" || :)"
check "copilot adds the marketplace at the tag" 1 "$(grep -cx 'plugin marketplace add rogue-security/rogue-plugins#r2099.01.01' "$H/copilot.log" || :)"
check "codex adds the marketplace with --ref" 1 "$(grep -cx 'plugin marketplace add rogue-security/rogue-plugins --ref r2099.01.01' "$H/codex.log" || :)"
H="$WORK/market-latest"
run "$REPO/install.sh" "$H" --claude --codex --copilot
for cli in claude codex copilot; do
  check "unpinned: $cli adds the bare repo" 1 "$(grep -cx 'plugin marketplace add rogue-security/rogue-plugins' "$H/$cli.log" || :)"
done

echo ""
[ "$fails" -eq 0 ] && echo "install.sh pinned release: all checks passed" || { echo "$fails failure(s)"; exit 1; }
