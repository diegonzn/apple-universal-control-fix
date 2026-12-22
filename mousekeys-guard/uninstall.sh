#!/bin/bash
# Stops and removes mousekeys-guard. Logs are kept; delete them by hand if you want.

LABEL=local.mousekeys-guard

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist" "$HOME/.local/bin/mousekeys-guard.sh" "$HOME/.local/bin/mousekeys-guard"
echo "[OK] mousekeys-guard removed. Logs left in ~/Library/Logs/mousekeys-guard.{log,err}"
