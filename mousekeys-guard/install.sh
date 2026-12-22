#!/bin/bash
# Installs (or reinstalls) mousekeys-guard as a per-user LaunchAgent. No sudo.
# Run this on the Mac whose trackpad must be ignored (the closed MacBook), not on
# the Mac that runs uc-watchdog.
set -e

DIR="$(cd "$(dirname "$0")" && pwd)"
LABEL=local.mousekeys-guard
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

mkdir -p "$HOME/.local/bin" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
install -m 755 "$DIR/mousekeys-guard.sh" "$HOME/.local/bin/mousekeys-guard.sh"
ln -sf "$HOME/.local/bin/mousekeys-guard.sh" "$HOME/.local/bin/mousekeys-guard"
sed -e "s|__HOME__|$HOME|g" -e "s|__LABEL__|$LABEL|g" "$DIR/mousekeys-guard.plist" > "$PLIST"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "[OK] mousekeys-guard installed and running. Log: ~/Library/Logs/mousekeys-guard.log"
echo "     Now switch Mouse Keys on in System Settings. The window closes by itself: that is the guard."
