#!/bin/sh
# Sourceable. Resolves the values that identify THIS install to the fleet roster
# (sent as x-rogue-host / x-rogue-version / x-rogue-agent). Never fails the hook;
# what could not be resolved is recorded in ROGUE_INSTALL_ID_ERROR.
ROGUE_INSTALL_ID_ERROR=""
ROGUE_INSTALL_HOST="$(hostname 2>/dev/null)"
[ -n "$ROGUE_INSTALL_HOST" ] || { ROGUE_INSTALL_HOST="unknown"; ROGUE_INSTALL_ID_ERROR="host-unresolved"; }
ROGUE_INSTALL_VERSION=$(grep -oE '"version"[[:space:]]*:[[:space:]]*"[0-9]+\.[0-9]+\.[0-9]+' "$PLUGIN_ROOT/plugin.json" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+$')
[ -n "$ROGUE_INSTALL_VERSION" ] || { ROGUE_INSTALL_VERSION="unknown"; ROGUE_INSTALL_ID_ERROR="${ROGUE_INSTALL_ID_ERROR:+$ROGUE_INSTALL_ID_ERROR,}manifest-unreadable"; }
ROGUE_INSTALL_AGENT="grok_build_cli"
export ROGUE_INSTALL_HOST ROGUE_INSTALL_VERSION ROGUE_INSTALL_AGENT ROGUE_INSTALL_ID_ERROR
