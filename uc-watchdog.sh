#!/bin/bash
# uc-watchdog: keeps macOS Universal Control connected.
#
# Follows the UniversalControl and sharingd logs live and acts on five
# problems:
#
# 1. The peer Mac drops and does not come back within UC_GRACE seconds.
#    Fix: restart rapportd and sharingd (the Continuity daemons that do
#    device discovery and BLE scanning), then retry with growing waits
#    (1, 2, 5, 10 min) so it does not hammer the system while the other Mac
#    is asleep. A fix that comes due while UC is already reconnecting waits
#    HOLD seconds, so it never severs a handshake. Between fix #1 and fix #2
#    it restarts sharingd alone every NUDGE seconds: UC only reconnects once
#    sharingd sees the other Mac on Bluetooth again, and a new sharingd
#    usually does within 10 s, while one that missed it can take a minute.
#
# 2. A "link storm": UniversalControl activates dozens to thousands of
#    rapport links per minute. It piles up links with every rapportd
#    restart and activates them all at once about 4 min later; past a few
#    restarts rapportd goes to 80% CPU and the pointer lags or refuses to
#    cross. Fix: every UC_EVERY-th fix also restarts UniversalControl,
#    while the link is down anyway, so the pile never grows. If a storm
#    still shows up, restart UniversalControl and rapportd.
#
# 3. UniversalControl bloated beyond UC_MEM_MAX MB (it leaks link objects
#    during storms and gets slow). Fix: restart UniversalControl.
#
# 4. Universal Clipboard stuck after a sharingd restart. sharingd can come
#    back with a Handoff key counter lower than the one it was already
#    using. The other Mac then keeps asking for the key, sharingd answers
#    "Not wrapping key as wrapping key is unavailable", and copy and paste
#    stays broken until the counter catches up, which can take 15 min or
#    more. Fix: restart sharingd once more; each start moves the counter
#    100 or more ahead. The counter is read from sharingd's adverts, so
#    this normally happens before the first failed key request.
#
# 5. A drop that is on its way. UC drops the peer 45 s after sharingd stops
#    seeing it on Bluetooth, and logs the countdown. Fix: if the other Mac
#    has not shown up again PRE seconds into the countdown, restart
#    sharingd alone, while the link is still up, so a new one gets a
#    chance to see it before the 45 s are over.
#
# 6. The link configuration wiped by a failed push. After the link between
#    the Macs fails (TCP timeout or the other Mac closing it), UC rebuilds
#    it within 2 s and waits for the pointer to be pushed through the edge.
#    Starting that push empties UC's link configuration (the saved
#    "iMac left = MacBook right" link), and only a push the other Mac
#    accepts writes it back. If the push is refused or let go early, the
#    configuration stays empty, and with no configured link UC never
#    reconnects by itself, however often the daemons restart. Fix: keep a
#    copy of the configuration while connected; when it goes empty and the
#    link is still down CFG_WAIT seconds later, put the copy back, restart
#    UniversalControl so it loads it, and restart sharingd so the other
#    Mac is sighted afresh, which is what makes a configured link reconnect.
#    If the other Mac was reachable when the push failed, it took the empty
#    configuration too, and because that one is newer it overwrites the
#    copy restored here as soon as the Macs sync: they end up connected
#    with no link between their screens. With UC_PEER_SSH set, the
#    watchdog also keeps a copy of the other Mac's configuration and puts
#    it back there over SSH in the same step, so both agree on the link.
#
# Runs as a per-user LaunchAgent (see install.sh). Needs no root.
# https://github.com/diegonzn/apple-universal-control-fix

GRACE=${UC_GRACE:-5}
NOTIFY=${UC_NOTIFY:-1}
LOG=${UC_LOG:-"$HOME/Library/Logs/uc-watchdog.log"}
STORM_MAX=${UC_STORM_MAX:-60}   # link activations per minute that count as a storm
MEM_MAX=${UC_MEM_MAX:-200}      # MB of UniversalControl memory that trigger a restart
BACKOFF=(60 120 300 600)        # seconds to wait after fix #1, #2, #3, #4+
HOLD=10                         # seconds a fix waits while UC is mid-handshake
NUDGE=20                        # seconds after a sharingd restart before restarting it again
FLIP_MAX=20                     # input source switches per minute that count as a tug-of-war
PRE=25                          # seconds into UC's 45 s countdown before restarting sharingd
KEY_MAX=3                      # failed Handoff key requests in 2 min that mean a stuck clipboard
UC_EVERY=5                      # every 5th rapportd restart also restarts UniversalControl
UC_JOB="gui/$(id -u)/com.apple.ensemble"   # launchd job that runs UniversalControl
SHARING_JOB="gui/$(id -u)/com.apple.sharingd"
SHARING_WAIT=5                  # seconds to allow sharingd to exit and relaunch
CFG_DOMAIN=com.apple.universalcontrol      # per-host defaults domain that holds the link configuration
CFG_COPY=${UC_CFG_COPY:-"$HOME/.local/share/uc-watchdog/configuration.plist"}
PEER=${UC_PEER_SSH:-}            # optional user@host of the other Mac, reachable with an SSH key
PEER_COPY="${CFG_COPY%.plist}-peer.plist"
PEER_WAIT=10                    # seconds an SSH command on the other Mac gets before it is abandoned
PEER_FREEZE_MAX=30              # seconds the other Mac keeps its UniversalControl frozen if it is never released
CFG_WAIT=8                      # seconds a push gets to finish before the configuration is restored

state=unknown; down_since=0; last_fix=0; last_kick=-9999; tries=0; connecting_at=-9999
acts=0; win_start=$SECONDS; last_uc_restart=-9999; uc_pending=0; rp_restarts=0
key_fails=0; key_first=-9999; key_fix_last=-9999; key_fix_prev=-9999
sd_pid=; ctr_last=-1; ctr_back=-1
expire_at=-1; pre_at=-1; flips=0
cfg_save_at=-1; cfg_empty_at=-1; cfg_restored=0; cfg_is_empty=0; peer_frozen=0
sharing_old_pid=; sharing_verify_at=-1; sharing_escalated=0

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

# Keep the log small: past 1 MB, keep only the last 2000 lines.
if [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt 1048576 ]; then
    tail -n 2000 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
fi

NOTIFIER="$HOME/.local/share/uc-watchdog/UC Watchdog.app/Contents/MacOS/uc-notify"

# Uses the helper built by install.sh (shows the UC Watchdog icon) if present.
notify() {
    [ "$NOTIFY" = 1 ] || return
    if [ -x "$NOTIFIER" ]; then
        "$NOTIFIER" "Universal Control" "$1" >/dev/null 2>&1 && return
    fi
    osascript -e "display notification \"$1\" with title \"Universal Control\"" >/dev/null 2>&1
}

# An exiting sharingd can remain registered with launchd for minutes after
# SIGTERM, even after SIGKILL. pgrep/killall can miss a process in that state.
# Verify the PID launchd owns, then ask launchd to replace it if necessary.
sharing_pid() {
    launchctl print "$SHARING_JOB" 2>/dev/null | awk '$1 == "pid" && $2 == "=" {print $3; exit}'
}

restart_sharingd() {
    # A newly launched process may already need its own clipboard repair.
    # Confirm the replacement before deciding whether another restart is due.
    local pid
    pid=$(sharing_pid)
    if [ $sharing_verify_at -ge 0 ]; then
        [ -n "$pid" ] && [ "$pid" != "$sharing_old_pid" ] || return 1
        log "sharingd restarted (PID ${sharing_old_pid:-none} -> $pid)"
        sharing_verify_at=-1
    fi
    sharing_old_pid=$pid
    killall sharingd 2>/dev/null
    sharing_escalated=0
    sharing_verify_at=$((SECONDS + SHARING_WAIT))
}

verify_sharingd() {
    local pid
    pid=$(sharing_pid)
    if [ -n "$pid" ] && [ "$pid" != "$sharing_old_pid" ]; then
        log "sharingd restarted (PID ${sharing_old_pid:-none} -> $pid)"
        sharing_verify_at=-1
    elif [ $sharing_escalated = 0 ]; then
        log "sharingd restart incomplete (PID ${pid:-none}); requesting launchd replacement"
        if ! launchctl kickstart -k "$SHARING_JOB" 2>/dev/null; then
            # On macOS versions that restrict kickstart, retain a direct
            # signal fallback only for the PID still owned by this job.
            pid=$(sharing_pid)
            if [ -n "$pid" ] && [ "$pid" = "$sharing_old_pid" ]; then
                kill -KILL "$pid" 2>/dev/null
            fi
        fi
        sharing_escalated=1
        sharing_verify_at=$((SECONDS + SHARING_WAIT))
    else
        log "sharingd restart still incomplete (PID ${pid:-none}); next fix will retry"
        sharing_verify_at=-1
    fi
}

# Create the backup directory even when the optional notifier is unavailable.
# Export to a temporary file so a failed export cannot damage the last copy.
save_link_configuration() {
    local tmp
    if ! mkdir -p "$(dirname "$CFG_COPY")" || ! tmp=$(mktemp "${CFG_COPY}.XXXXXX"); then
        log "could not create link configuration backup at $CFG_COPY"
        return 1
    fi
    if defaults -currentHost export "$CFG_DOMAIN" "$tmp" 2>/dev/null && [ -s "$tmp" ] && mv -f "$tmp" "$CFG_COPY"; then
        save_peer_configuration
        return 0
    fi
    rm -f "$tmp"
    log "could not save link configuration to $CFG_COPY"
    return 1
}

# Run a command on the other Mac, with this function's standard input.
# ConnectTimeout only covers getting connected; the deadline also covers
# a Mac that goes to sleep or off the network after that, so a stalled
# SSH can never hold up the loop or the restore on this Mac.
peer_ssh() {
    local pid killer rc
    ssh -o BatchMode=yes -o ConnectTimeout=5 "$PEER" "$@" <&0 &
    pid=$!
    ( sleep "$PEER_WAIT"; kill $pid 2>/dev/null ) < /dev/null > /dev/null 2>&1 3<&- &
    killer=$!
    wait $pid 2>/dev/null; rc=$?
    kill $killer 2>/dev/null; wait $killer 2>/dev/null
    return $rc
}
cfg_id() { plutil -extract ConfigurationID raw -o - "$1" 2>/dev/null; }

# Copy the other Mac's configuration too, in the background so a slow SSH
# does not hold up the loop. Kept only if it is the one just saved here.
save_peer_configuration() {
    [ -n "$PEER" ] || return 0
    (
        tmp=$(mktemp "${PEER_COPY}.XXXXXX") || exit 1
        id=$(cfg_id "$CFG_COPY")
        if peer_ssh "defaults -currentHost export $CFG_DOMAIN -" > "$tmp" 2>/dev/null &&
           [ -n "$id" ] && [ "$(cfg_id "$tmp")" = "$id" ]; then
            mv -f "$tmp" "$PEER_COPY"
        else
            rm -f "$tmp"
            log "could not save the other Mac's link configuration over SSH"
        fi
    ) < /dev/null 3<&- &
}

# Put the other Mac's copy back there. Its UniversalControl is frozen first
# so it cannot sync the empty configuration back in the meantime, and it
# stays frozen until release_peer, which the restore calls once this Mac
# has imported its own copy and started a new UniversalControl. If that
# release never arrives, the other Mac replaces the frozen process by
# itself after PEER_FREEZE_MAX seconds, so it is never left frozen.
restore_peer_configuration() {
    [ -n "$PEER" ] && [ -s "$PEER_COPY" ] || return 1
    [ "$(cfg_id "$PEER_COPY")" = "$(cfg_id "$CFG_COPY")" ] || return 1
    peer_frozen=1
    peer_ssh "p=\$(pgrep -x UniversalControl); kill -STOP \$p
        nohup sh -c \"sleep $PEER_FREEZE_MAX; kill -KILL \$p\" < /dev/null > /dev/null 2>&1 &
        defaults -currentHost import $CFG_DOMAIN -" < "$PEER_COPY" 2>/dev/null
}

# Replace the other Mac's frozen UniversalControl with a new one, which
# loads whatever configuration that Mac now has.
release_peer() {
    [ $peer_frozen = 1 ] || return 0
    peer_frozen=0
    peer_ssh "pkill -KILL -x UniversalControl" < /dev/null 2>/dev/null
}

# Only the first fix of an outage notifies, plus one heads-up when retries
# slow down to every 10 min (the other Mac is probably off or asleep).
#
# UniversalControl piles up rapport links with every rapportd restart, so
# every UC_EVERY-th one restarts it too. The link is down, so nobody notices.
fix() {
    tries=$((tries + 1)); rp_restarts=$((rp_restarts + 1))
    killall rapportd 2>/dev/null
    restart_sharingd; what="rapportd+sharingd"
    if [ $rp_restarts -ge $UC_EVERY ]; then
        launchctl kickstart -k "$UC_JOB" 2>/dev/null
        last_uc_restart=$SECONDS; rp_restarts=0; what="$what+UniversalControl"
    fi
    last_fix=$SECONDS; last_kick=$last_fix
    log "fix #$tries ($what, down for $((last_fix - down_since))s)"
    case $tries in
        1) notify "Connection lost, reconnecting..." ;;
        4) notify "Other Mac not responding (off or asleep?). Retrying quietly every 10 min." ;;
    esac
}

# After a fix the link is back within 2 s, but UC stays disconnected until
# sharingd sees the other Mac's Bluetooth advert again. bluetoothd listens
# only 30 ms of every 300, so that is luck: a new sharingd sees it within
# 10 s about half the time, and after that only one wait in three ends in
# the next 10 s. So restart sharingd alone and take the first 10 s again.
# rapportd stays up: its link is fine, and restarting it grows the link pile.
nudge() {
    restart_sharingd
    last_kick=$SECONDS
    log "nudge (sharingd, down for $((last_kick - down_since))s)"
}

# Restarts UniversalControl (launchd relaunches it) at most once per 10 min.
# $1 goes to the log, $2 to the notification.
restart_uc() {
    [ $((SECONDS - last_uc_restart)) -ge 600 ] || return
    [ "$3" = with_rapportd ] && killall rapportd 2>/dev/null
    launchctl kickstart -k "$UC_JOB" 2>/dev/null
    last_uc_restart=$SECONDS; uc_pending=1
    state=unknown; tries=0; rp_restarts=0; cfg_save_at=-1
    log "restart UniversalControl: $1"
    notify "$2"
}

# Memory of the UniversalControl process in MB (0 if not running).
uc_mem() {
    local pid rss
    pid=$(pgrep -x UniversalControl | head -1)
    [ -n "$pid" ] || { echo 0; return; }
    rss=$(ps -o rss= -p "$pid" 2>/dev/null | tr -d ' ')
    echo $(( ${rss:-0} / 1024 ))
}

# log stream feeds a FIFO so we can read with a timeout and still notice if
# the stream dies (in bash 3.2 'read -t' returns the same on timeout and EOF).
FIFO=$(mktemp -u "${TMPDIR:-/tmp}/uc-watchdog.XXXXXX")
mkfifo "$FIFO"
/usr/bin/log stream --style compact \
    --predicate '(process == "UniversalControl" AND (category == "CONN" OR category == "DISC" OR (category == "EVNT" AND (eventMessage CONTAINS "REJECTED" OR eventMessage BEGINSWITH "Current Source Device")) OR (category == "CLinkClient" AND eventMessage BEGINSWITH "Activated: CLinkClient") OR (category == "SYNC" AND eventMessage BEGINSWITH "Configuration Changed"))) OR (process == "sharingd" AND category == "Handoff" AND (eventMessage BEGINSWITH "Not wrapping key" OR eventMessage BEGINSWITH "Started advertising"))' > "$FIFO" &
STREAM=$!
exec 3< "$FIFO"
rm -f "$FIFO"
trap 'kill $STREAM 2>/dev/null' EXIT

log "start (grace=${GRACE}s, storm>${STORM_MAX}/min, mem>${MEM_MAX}MB, pid $$)"
while :; do
    if IFS= read -r -t 5 line <&3; then
        case "$line" in
            *"update connections:"*"-> []")
                connecting_at=-9999; expire_at=-1; pre_at=-1; cfg_save_at=-1
                if [ "$state" != down ]; then
                    state=down; down_since=$SECONDS; log "down"
                fi ;;
            *"update connections:"*"-> ["*"(connected)]")
                [ "$state" = down ] && log "reconnected after $((SECONDS - down_since))s"
                state=up; tries=0; uc_pending=0; cfg_empty_at=-1; cfg_restored=0
                # Connected means the link configuration is good: copy it
                # once UC has written it out (it does so within 2 s).
                cfg_save_at=$((SECONDS + 3)) ;;
            # UC found the other Mac again and is reconnecting, or the pointer
            # is being pushed through the edge to reconnect by hand (glue).
            # This very line wakes the loop, so without the hold a fix that is
            # already due would kill rapportd in the middle of the handshake.
            *"update connections:"*"-> ["*"(pending)]"|*"update connections:"*"-> ["*"(connecting)]"|*"update connections:"*"-> ["*"(glue receiving)]")
                connecting_at=$SECONDS ;;
            # The other Mac is back after it had expired. UC starts to connect
            # right after this line, but logs "pending" only once the link is
            # ready, which takes a second or more after a rapportd restart.
            *"Device Available"*)
                [ "$state" = down ] && connecting_at=$SECONDS ;;
            # sharingd lost sight of the other Mac on Bluetooth. The link still
            # works, but UC drops it in 45 s unless the Mac shows up again.
            *"Scheduling Device Expiration"*)
                [ "$state" != down ] && expire_at=$SECONDS ;;
            *"Canceled Device Expiration"*)
                [ $pre_at -ge 0 ] && log "other Mac seen again $((SECONDS - pre_at))s after the nudge, drop avoided"
                expire_at=-1; pre_at=-1 ;;
            # The pointer crossed over but the other Mac refused it, so it
            # snapped back to this screen. Not a drop; logged for diagnosis.
            # The link configuration went empty: a push through the edge
            # just started (see problem 6). It comes back with the link
            # when the push succeeds, which also logs "(connected)".
            *"Configuration Changed:"*"-> "*":[]")
                cfg_empty_at=$SECONDS; cfg_save_at=-1; cfg_is_empty=1 ;;
            *"Configuration Changed:"*"-> "*":["*"]")
                cfg_empty_at=-1; cfg_is_empty=0
                [ "$state" = up ] && cfg_save_at=$((SECONDS + 3)) ;;
            *"=== REJECTED ==="*)
                log "bounce: other Mac rejected the pointer, it came back" ;;
            # The keyboard or pointing device in use changed from one Mac to
            # the other. Each time, UC gives the pointer back to that Mac.
            *"Current Source Device:"*)
                flips=$((flips + 1)) ;;
            # One rapport link activation. A few per minute is normal.
            *"Activated: CLinkClient"*)
                acts=$((acts + 1)) ;;
            # sharingd could not give its Handoff key to the other Mac. One
            # now and then is harmless; counted over a 2 min window.
            *"Not wrapping key"*)
                if [ $((SECONDS - key_first)) -gt 120 ]; then
                    key_fails=0; key_first=$SECONDS
                fi
                key_fails=$((key_fails + 1)) ;;
            # Every Handoff advert carries sharingd's key counter (bytes 2-3 of
            # the payload, little endian). The first advert of a new sharingd
            # shows whether it came back below the highest counter the old
            # one had used. A gap of 2000 or more is a new key, not a restart.
            *"Started advertising "*" as <"*)
                pid=${line#*sharingd[}; pid=${pid%%:*}
                hex=${line##* as <}
                case "$hex" in [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*)
                    ctr=$((16#${hex:4:2}${hex:2:2}))
                    if [ "$pid" = "$sd_pid" ]; then
                        [ $ctr -gt $ctr_last ] && ctr_last=$ctr
                    elif [ $ctr -le $ctr_last ] && [ $((ctr_last - ctr)) -lt 2000 ]; then
                        ctr_back=$ctr
                    else
                        ctr_last=$ctr
                    fi
                    sd_pid=$pid ;;
                esac ;;
        esac
    elif ! kill -0 $STREAM 2>/dev/null; then
        log "log stream ended, exiting so launchd restarts us"; exit 1
    fi

    now=$SECONDS

    if [ $sharing_verify_at -ge 0 ] && [ $now -ge $sharing_verify_at ]; then
        verify_sharingd
    fi

    # Universal Clipboard stuck, or about to be because the key counter went
    # back: restart sharingd so the counter jumps ahead of what the other
    # Mac has seen. At most twice per 10 min; the second restart is for a
    # counter that was more than 100 behind.
    if { [ $ctr_back -ge 0 ] || [ $key_fails -ge $KEY_MAX ]; } && [ $((now - key_fix_prev)) -ge 600 ]; then
        if restart_sharingd; then
            key_fix_prev=$key_fix_last; key_fix_last=$now; key_fails=0; last_kick=$now
            if [ $ctr_back -ge 0 ]; then
                log "restart sharingd: Handoff key counter went back from $ctr_last to $ctr_back"
            else
                log "restart sharingd: Universal Clipboard stuck, $KEY_MAX Handoff key requests failed"
                notify "Copy and paste between the Macs was stuck. Restarting sharingd."
            fi
            ctr_back=-1
        fi
    else
        ctr_back=-1
    fi

    # UC's countdown is PRE seconds in and the other Mac is still unseen:
    # restart sharingd alone, once per countdown. More than half of these
    # countdowns end in a drop if left alone, and a new sharingd sees the
    # other Mac within 15 s about two times in three. The link runs through
    # rapportd, so it stays up meanwhile.
    if [ $expire_at -ge 0 ] && [ $((now - expire_at)) -ge $PRE ] && [ $((now - last_kick)) -ge $NUDGE ]; then
        restart_sharingd
        last_kick=$now; pre_at=$now
        log "nudge (sharingd, other Mac unseen on Bluetooth for $((now - expire_at))s, link still up)"
        expire_at=-1
    fi

    # Keep a copy of the link configuration while connected (problem 6).
    # Never copy an empty one: the Macs can be connected with no link
    # between their screens, and that copy would be useless to restore.
    if [ $cfg_save_at -ge 0 ] && [ $now -ge $cfg_save_at ]; then
        cfg_save_at=-1
        if [ "$state" = up ] && [ $cfg_empty_at -lt 0 ] && [ $cfg_is_empty = 0 ]; then
            save_link_configuration
        fi
    fi

    # The configuration has been empty for CFG_WAIT seconds and the link
    # is still down: the push failed. Put the copy back and let a new
    # UniversalControl load it; a sharingd restart then gets the other Mac
    # sighted afresh so the configured link reconnects. Wait for any active
    # connection handshake to finish before restoring. Once per outage.
    if [ "$state" = down ] && [ $cfg_empty_at -ge 0 ] && [ $cfg_restored = 0 ] &&
       [ $((now - cfg_empty_at)) -ge $CFG_WAIT ] && [ $((now - connecting_at)) -ge $HOLD ] &&
       [ -s "$CFG_COPY" ]; then
        cfg_restored=1; cfg_empty_at=-1
        cfg_where="restore link configuration"
        restore_peer_configuration && cfg_where="restore link configuration on both Macs"
        if defaults -currentHost import "$CFG_DOMAIN" "$CFG_COPY" 2>/dev/null; then
            launchctl kickstart -k "$UC_JOB" 2>/dev/null
            release_peer
            restart_sharingd
            last_uc_restart=$SECONDS; last_kick=$SECONDS; rp_restarts=0
            log "$cfg_where (emptied by a failed push) and restart UniversalControl+sharingd, down for $((now - down_since))s"
        else
            release_peer
            log "could not restore link configuration from $CFG_COPY"
        fi
    fi

    # Link storm and memory checks, once a minute.
    if [ $((now - win_start)) -ge 60 ]; then
        # Input on both Macs at once: the pointer keeps jumping back to the
        # Mac whose keyboard or trackpad was touched last. Not a link
        # problem, so it is only logged.
        [ $flips -ge $FLIP_MAX ] && log "tug-of-war: input source switched between the Macs $flips times in 60s"
        flips=0
        if [ $acts -ge $STORM_MAX ]; then
            restart_uc "link storm, $acts link activations in 60s" \
                "Link storm detected ($acts links/min). Restarting Universal Control." with_rapportd
        else
            mem=$(uc_mem)
            if [ "$mem" -gt "$MEM_MAX" ]; then
                restart_uc "memory ${mem} MB (limit ${MEM_MAX} MB)" \
                    "Universal Control was using ${mem} MB. Restarting it."
            fi
        fi
        acts=0; win_start=$now
    fi

    # After we restart UniversalControl it must reconnect within 2 min,
    # otherwise treat it as a drop so the normal fix path takes over.
    if [ $uc_pending = 1 ] && [ $((now - last_uc_restart)) -ge 120 ] && [ "$state" != up ]; then
        uc_pending=0; state=down; down_since=$now; cfg_save_at=-1
        log "down (no reconnect within 120s after restarting UniversalControl)"
    fi

    if [ "$state" = down ] && [ $((now - connecting_at)) -ge $HOLD ]; then
        if [ $tries -eq 0 ]; then
            [ $((now - down_since)) -ge $GRACE ] && fix
        else
            i=$((tries - 1)); [ $i -gt 3 ] && i=3
            if [ $((now - last_fix)) -ge ${BACKOFF[$i]} ]; then
                fix
            # Only after fix #1 (later the other Mac is probably asleep), and
            # not once UC has seen the other Mac and started to reconnect.
            elif [ $tries -eq 1 ] && [ $((now - last_kick)) -ge $NUDGE ] && [ $connecting_at -lt $last_kick ]; then
                nudge
            fi
        fi
    fi
done
