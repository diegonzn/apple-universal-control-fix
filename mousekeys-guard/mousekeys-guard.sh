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

# Checks if the MacBook is operating in desk clamshell mode.
# When working standalone (laptop open, no external monitor, or on battery), the built-in
# trackpad is used legitimately by the user and ghost-touch warnings must be suppressed.
is_clamshell_desk() {
  # 1. User manual override
  [[ -f ~/.config/mousekeys-guard/disabled ]] && return 1

  # 2. Clamshell mode requires AC power. On battery it is never in clamshell desk mode.
  pmset -g batt 2>/dev/null | grep -q "AC Power" || return 1

  # 3. Require a closed lid, unless the user has explicitly confirmed a
  # closed lid on a Mac whose lid sensor reports it open (see README).
  if [[ ! -f ~/.config/mousekeys-guard/assume-closed ]]; then
    ioreg -r -k AppleClamshellState -d 4 2>/dev/null | grep -q '"AppleClamshellState" = Yes' || return 1
  fi

  # 4. Check for external monitor:
  # Fast check (18ms): HDMI connection active (Samsung S22F350 on desk)
  if ioreg -l -r -c AppleHDMIPortController 2>/dev/null | grep -q '"ConnectionActive" = Yes'; then
    return 0
  fi

  # Fallback: check if more than 1 display exists via system_profiler
  local display_count=$(system_profiler SPDisplaysDataType 2>/dev/null | grep -c "Resolution:")
  (( display_count > 1 )) && return 0

  return 1
}

# CLI command handling for user control
case "$1" in
  pause)
    mkdir -p ~/.config/mousekeys-guard
    touch ~/.config/mousekeys-guard/disabled
    log "guard paused by user"
    echo "[OK] mousekeys-guard pausado (alertas de trackpad desactivadas)."
    exit 0
    ;;
  resume)
    rm -f ~/.config/mousekeys-guard/disabled
    log "guard resumed by user"
    echo "[OK] mousekeys-guard reanudado (alertas activas en modo escritorio)."
    exit 0
    ;;
  assume-closed)
    mkdir -p ~/.config/mousekeys-guard
    touch ~/.config/mousekeys-guard/assume-closed
    log "guard lid override enabled by user"
    echo "[OK] Tapa cerrada asumida. Ejecuta mousekeys-guard detect-lid al volver a abrirla."
    exit 0
    ;;
  detect-lid)
    rm -f ~/.config/mousekeys-guard/assume-closed
    log "guard resumed automatic lid detection"
    echo "[OK] Detección automática de la tapa activada."
    exit 0
    ;;
  status)
    echo "=== mousekeys-guard status ==="
    if [[ -f ~/.config/mousekeys-guard/disabled ]]; then
      echo "Estado: PAUSADO manualmente (~/.config/mousekeys-guard/disabled presente)"
    else
      echo "Estado: ACTIVO"
    fi
    if [[ -f ~/.config/mousekeys-guard/assume-closed ]]; then
      echo "Tapa: CERRADA ASUMIDA (usa detect-lid al abrirla)"
    else
      echo "Tapa: detección automática"
    fi
    if is_clamshell_desk; then
      echo "Modo escritorio: SÍ (monitor externo y corriente detectados)"
    else
      echo "Modo escritorio: NO (modo laptop independiente / pantalla interna sola)"
    fi
    echo "Servicios HID filtrando trackpad (leaking): $(leaking)"
    daemon_pid=$(pgrep -f 'mousekeys-guard\.sh' | head -1)
    echo "Daemon PID: ${daemon_pid:-no corriendo}"
    exit 0
    ;;
esac

# Force-quits System Settings and the extension, which closes the dialog, then logs
# whether the trackpad is ignored everywhere. $1 says what triggered it.
close_dialog() {
  pkill -9 -x "System Settings"
  # Match the extension by its bundle path, not its bare name: the bare name also appears
  # in our own log stream command line and would kill the stream.
  pkill -9 -f 'AccessibilitySettingsExtension\.appex/'

  sleep 2
  local n=$(leaking)
  if (( n == 0 )); then
    log "Mouse Keys switched on$1: dialog closed, trackpad ignored on all devices"
  else
    log "Mouse Keys switched on$1: dialog closed, but $n services still let the trackpad through. Switch Mouse Keys off and on again."
  fi
}

# Right after a boot the Mac is so loaded that launchd starts us late: on 2026-10-20 the
# switch was flipped at 12:12:18 and we started at 12:12:24, so log stream never saw it
# and the dialog stayed up. Catch up on a switch-on made before we were listening: if the
# last Mouse Keys change in the past 10 min is that switch-on and the extension is still
# running, its dialog is still open. Only those two processes: our own `log show` logs
# its predicate and would always be the last match. Run a moment after log stream is up,
# so nothing falls in the gap between the two.
catch_up() {
  sleep 2
  local last=$(/usr/bin/log show --last 10m --style compact \
    --predicate '(process == "AccessibilitySettingsExtension" OR process == "universalaccessd") AND eventMessage CONTAINS "MouseKeyState::Setting"' 2>/dev/null |
    grep -E '^20[0-9]{2}-[0-9]{2}-[0-9]{2} ' | tail -1)
  [[ "$last" == *AccessibilitySettingsExtension* && "$last" == *"[Settings]: 1"* ]] || return
  pgrep -f 'AccessibilitySettingsExtension\.appex/' >/dev/null || return
  close_dialog " before the guard started"
}

# On 2026-10-30 the Mac was so loaded after the boot that we saw the switch-on 6 s late,
# the dialog had already reverted it, and leaking() still said 0: nothing told Diego that
# Mouse Keys was off until the storm started. The touches themselves are the one sure sign.
# With Mouse Keys really on the trackpad logs none at all, and the lid is shut so nobody
# touches it; a storm logs thousands a minute. So count them and, past 100 in a minute,
# post a notification asking for Mouse Keys to be switched on again, at most once every
# 10 min. These lines are at the default level, so log stream sees them without --level.
watch_touches() {
  zmodload zsh/datetime
  local start=0 count=0 last_alert=0
  while true; do
    /usr/bin/log stream --style compact \
      --predicate 'process == "WindowServer" AND subsystem == "com.apple.Multitouch" AND eventMessage CONTAINS "Dispatching digitizer event"' 2>/dev/null |
    while read -r line; do
      [[ "$line" == 20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]\ * ]] || continue
      (( EPOCHSECONDS - start < 60 )) || { start=$EPOCHSECONDS; count=0 }
      (( ++count == 100 && EPOCHSECONDS - last_alert >= 600 )) || continue

      # Only notify if we are operating in desk clamshell mode.
      # If the laptop is standalone (lid open, no external monitor, or on battery),
      # touches are normal user activity on the trackpad.
      if is_clamshell_desk; then
        last_alert=$EPOCHSECONDS
        log "trackpad live in clamshell mode: 100 touches in under a minute, Mouse Keys is off. Notified."
        osascript -e 'display notification "El trackpad volvió a mandar toques: Mouse Keys está apagado. Apágalo y préndelo otra vez en Ajustes." with title "Mouse Keys apagado" sound name "Basso"'
      fi
    done
    sleep 5
  done
}

log "start (pid $$), trackpad services still live: $(leaking)"

catch_up &
watch_touches &

/usr/bin/log stream --style compact \
  --predicate 'process == "AccessibilitySettingsExtension" AND eventMessage CONTAINS "MouseKeyState::Setting MouseKey state [Settings]: 1"' 2>/dev/null |
while read -r line; do
  # log stream first prints a header that quotes the predicate (and so contains every word
  # we filter on). Real log lines start with a timestamp; act only on those.
  [[ "$line" == 20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]\ * ]] || continue
  # The dialog has reverted the switch as soon as 1.2 s after this line (seen 2026-10-07
  # 11:46), so leave only a short pause for the preference write to land.
  sleep 0.3
  close_dialog
done

log "log stream ended, exiting so launchd restarts me"
