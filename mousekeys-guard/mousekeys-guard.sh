#!/bin/zsh
# mousekeys-guard — runs on the MacBook as a LaunchAgent.
#
# When Mouse Keys is switched on in System Settings, macOS 27 shows a confirmation
# dialog that must be answered with a Mouse Keys click. On this MacBook (lid shut,
# driven only through Universal Control) nobody can give that click, so the dialog
# reverts Mouse Keys to off and the built-in trackpad comes back alive, which starts
# the ghost-touch storms that fight the iMac's pointer. Killing System Settings and
# its Accessibility extension right after the switch flips to on closes the dialog
# before it can revert anything. Proven by hand on 2026-10-06 and 2026-10-07.
#
# It does nothing until the log shows Mouse Keys being switched on from Settings.

LOG=~/Library/Logs/mousekeys-guard.log
log() { print -r -- "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG" }

# Number of HID services still letting the trackpad through. 0 means Mouse Keys is
# really active and the trackpad is ignored everywhere (the Settings switch and the
# mouseDriver preference both lie about this).
leaking() { ioreg -l 2>/dev/null | grep -c '"MouseKeysStopsTrackpad"=0' }

log "start (pid $$), trackpad services still live: $(leaking)"

/usr/bin/log stream --style compact \
  --predicate 'process == "AccessibilitySettingsExtension" AND eventMessage CONTAINS "MouseKeyState::Setting MouseKey state [Settings]: 1"' 2>/dev/null |
while read -r line; do
  # log stream first prints a header that quotes the predicate (and so contains every word
  # we filter on). Real log lines start with a timestamp; act only on those.
  [[ "$line" == 20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]\ * ]] || continue
  # The dialog has reverted the switch as soon as 1.2 s after this line (seen 2026-10-07
  # 11:46), so leave only a short pause for the preference write to land.
  sleep 0.3
  pkill -9 -x "System Settings"
  # Match the extension by its bundle path, not its bare name: the bare name also appears
  # in our own log stream command line and would kill the stream.
  pkill -9 -f 'AccessibilitySettingsExtension\.appex/'

  sleep 2
  n=$(leaking)
  if (( n == 0 )); then
    log "Mouse Keys switched on: dialog closed, trackpad ignored on all devices"
  else
    log "Mouse Keys switched on: dialog closed, but $n services still let the trackpad through. Switch Mouse Keys off and on again."
  fi
done

log "log stream ended, exiting so launchd restarts me"
