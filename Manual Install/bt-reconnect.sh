#!/bin/sh
# kobo-bluetooth-reconnect
# https://github.com/xriri/kobo-bluetooth-reconnect
#
# v3.2: finds the remote by what it is (a paired Bluetooth input device)
# instead of by its name, because the Kobo sometimes renames the remote
# in its pairing database (to what looks like a serial number), which
# made older versions believe the remote had been unpaired. Gives up
# after 30 seconds, holds off when another connection request is seen,
# waits for slow connections to finish instead of piling on, and keeps
# brief background wakes out of the log.
# v3.1: keeps all connection attempts inside a short, bounded window
# after each wake and then stands down completely, so the Bluetooth
# service stays free for the Kobo's own Bluetooth screen. Also stops
# the script from mistaking its own D-Bus traffic for the remote
# advertising, and tells "service busy" apart from "adapter off".
# v3: never quits if the remote is missing from the pairing database
# (waits and keeps checking instead), re-reads the pairing database
# after every wake so re-pairing is picked up automatically, and keeps
# a small history file on the visible storage so problems can be
# diagnosed even after a reboot wipes /tmp.
# v2: actively attempts reconnection after every wake instead of
# waiting for the remote to appear in ambient D-Bus traffic. Works
# with or without Wi-Fi / network activity.

VERSION=3.2

LOG="/tmp/bt-reconnect.log"
PIDFILE="/tmp/bt-reconnect.pid"
DBUSLOG="/tmp/bt-dbus.log"
PAUSEFILE="/tmp/bt-reconnect-off"
BT_CONFIG="/data/misc/bluedroid/bt_config.conf"
ONBOARD="/mnt/onboard"
HISTORY="$ONBOARD/.adds/kobo-bluetooth-reconnect/history.txt"

# ---- Settings - adjust these if needed ----------------------------------
WAIT_BEFORE_CONNECT=3    # seconds to wait after seeing remote before attempting connection
WAIT_AFTER_CONNECT=3     # seconds to wait after connection attempt before checking success
RETRY_DELAY=2            # main loop interval while disconnected
IDLE_DELAY=5             # main loop interval while connected
DORMANT_DELAY=10         # main loop interval once the script has stood down

WAKE_GAP=15              # a loop pause longer than this means the Kobo slept
WAKE_BURST_ATTEMPTS=4    # direct connect attempts fired after each wake
WAKE_ACTIVE_SECS=30      # start no new attempts this many seconds after a wake
MAX_ATTEMPTS_PER_WAKE=4  # hard cap on connect attempts per wake
MIN_ATTEMPT_GAP=8        # never fire two attempts closer together than this
KEEPALIVE_INTERVAL=20    # spacing of the slower retries inside the window
ATTEMPT_TIMEOUT_MS=8000  # how long to wait for the Bluetooth service to answer
NOREPLY_GRACE=10         # after an attempt times out, keep checking this many
                         # seconds whether it finished anyway before retrying
HOLD_OFF_SECS=15         # pause this long when another connection request
                         # (e.g. from the Kobo's Bluetooth screen) is seen

PIN_MAC=""               # leave empty to use the most recently paired remote,
                         # or set one remote's address (e.g. A4:3C:D7:6C:0B:36)
                         # to only ever use that one

CONFIG_POLL=10           # how often to re-check the pairing database when
                         # no paired remote can be found (keep below WAKE_GAP)

ENABLE_DISCOVERY=0       # 1 = ask the BT stack to scan after wake, 0 = do not.
                         #     Scanning competes with connecting on the same
                         #     radio, so this is off by default
FORCE_BT_ON=0            # 1 = power the Bluetooth adapter back on if it is
                         #     found off (e.g. airplane mode), 0 = leave it off

LOG_MAX_BYTES=131072     # trim the log when it grows past this
DBUSLOG_MAX_BYTES=262144 # restart dbus-monitor when its capture file grows past this
HISTORY_MAX_BYTES=32768  # trim the history file when it grows past this
# ------------------------------------------------------------------------

# Internal timings, no need to change these
BRIEF_WAKE=15            # a wake shorter than this with nothing to do is not logged
ADAPTER_OFF_GRACE=30     # Bluetooth is legitimately off for a few seconds after
                         # every wake; only report it once it stays off this long

# Only one instance at a time (udev can fire more than once)
if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE" 2>/dev/null)" 2>/dev/null; then
    exit 0
fi
echo $$ > "$PIDFILE"

# Keep running if our launcher's session goes away; clean up on exit
trap '' HUP
trap 'kill "$MONPID" 2>/dev/null; rm -f "$PIDFILE"' EXIT
trap 'exit 0' INT TERM

# ---- Logging -------------------------------------------------------------

# The Kobo can wake itself every minute or two while asleep (it did all
# night in earlier logs). Those wakes last a few seconds and nothing
# happens in them, so a wake is only written to the log once something
# else is logged during it, or once it has lasted BRIEF_WAKE seconds.
# The skipped ones are counted and mentioned with the next logged wake.
flush_wake() {
    [ -n "$PENDING_WAKE" ] || return 0
    if [ "$QUIET_WAKES" -gt 0 ]; then
        echo "$PENDING_TS: ($QUIET_WAKES brief background wakes before this one, nothing to do, not logged)" >> "$LOG"
        QUIET_WAKES=0
    fi
    echo "$PENDING_TS: $PENDING_WAKE" >> "$LOG"
    PENDING_WAKE=""
}

note_wake() {   # $1 = loop gap in seconds
    if [ -n "$PENDING_WAKE" ]; then
        QUIET_WAKES=$((QUIET_WAKES + 1))
    fi
    PENDING_TS=$(date)
    PENDING_WAKE="Wake detected (loop gap ${1}s)"
    WOKE_AT=$(date +%s)
}

log() {
    flush_wake
    echo "$(date): $*" >> "$LOG"
}

# Persistent breadcrumbs on the USB-visible storage, so we still know
# what happened after a reboot has wiped /tmp. Skipped silently whenever
# that storage is unavailable (e.g. during a USB connection).
hist() {
    [ -d "$ONBOARD/.kobo" ] || return 0
    mkdir -p "${HISTORY%/*}" 2>/dev/null || return 0
    echo "$(date): $*" >> "$HISTORY" 2>/dev/null || return 0
    HS=$(wc -c < "$HISTORY" 2>/dev/null)
    if [ -n "$HS" ] && [ "$HS" -gt "$HISTORY_MAX_BYTES" ]; then
        tail -n 150 "$HISTORY" > "$HISTORY.tmp" 2>/dev/null && \
            mv "$HISTORY.tmp" "$HISTORY" 2>/dev/null
    fi
    return 0
}

# Log to both /tmp and the history file - for the events worth keeping
logh() {
    log "$*"
    hist "$*"
}

rotate_log() {
    SIZE=$(wc -c < "$LOG" 2>/dev/null)
    if [ -n "$SIZE" ] && [ "$SIZE" -gt "$LOG_MAX_BYTES" ]; then
        tail -n 400 "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
        log "Log trimmed to last 400 lines"
    fi
}

# ---- Finding the remote in the pairing database --------------------------

# Reads Kobo's pairing database and finds the paired remote. A remote is
# any paired device the Kobo has stored as an input device (it has a
# HidDescriptor entry); headphones and other devices have none. The name
# is deliberately ignored: the Kobo sometimes replaces "Kobo Remote" with
# a string that looks like the remote's serial number, and other remotes
# have other names anyway. If more than one remote is paired, the most
# recently paired one wins, unless PIN_MAC picks a specific one.
# Sets DETECTED_MAC (empty if none), DETECTED_NAME and DETECTED_COUNT.
detect_remote_mac() {
    DETECTED_MAC=""
    DETECTED_NAME=""
    DETECTED_COUNT=0
    BEST_TS=-1
    CUR_MAC=""
    CUR_TS=0
    CUR_NAME=""
    PIN=$(echo "$PIN_MAC" | tr '[:lower:]' '[:upper:]')
    [ -r "$BT_CONFIG" ] || return 0
    while IFS= read -r line; do
        case "$line" in
            \[??:??:??:??:??:??\])
                CUR_MAC=$(echo "$line" | tr -d '[]' | tr '[:lower:]' '[:upper:]')
                CUR_TS=0
                CUR_NAME=""
                ;;
            \[*\])
                CUR_MAC=""        # [Info], [Adapter] and the like
                ;;
            "Timestamp = "*)
                CUR_TS=${line#Timestamp = }
                case "$CUR_TS" in
                    ''|*[!0-9]*) CUR_TS=0 ;;
                esac
                ;;
            "Name = "*)
                CUR_NAME=${line#Name = }
                ;;
            "HidDescriptor"*)
                [ -n "$CUR_MAC" ] || continue
                if [ -n "$PIN" ] && [ "$CUR_MAC" != "$PIN" ]; then
                    CUR_MAC=""
                    continue
                fi
                DETECTED_COUNT=$((DETECTED_COUNT + 1))
                if [ "$CUR_TS" -ge "$BEST_TS" ]; then
                    BEST_TS=$CUR_TS
                    DETECTED_MAC=$CUR_MAC
                    DETECTED_NAME=$CUR_NAME
                fi
                CUR_MAC=""        # count each device once
                ;;
        esac
    done < "$BT_CONFIG"
    return 0
}

# Re-reads the pairing database and updates which remote we target.
# Returns 0 when a remote is known, 1 when none is paired right now.
# Logs only when something changes, so it is safe to call often.
refresh_remote() {
    detect_remote_mac
    if [ -z "$DETECTED_MAC" ]; then
        if [ -n "$REMOTE_MAC" ]; then
            logh "Remote no longer in the pairing database - waiting for it to be re-paired"
            REMOTE_MAC=""
            REMOTE_NAME=""
        elif [ "$WAIT_LOGGED" != "1" ]; then
            if [ -n "$PIN_MAC" ]; then
                logh "Remote $PIN_MAC (set in PIN_MAC) is not paired - checking again every ${CONFIG_POLL}s"
            else
                logh "No paired Bluetooth remote found - checking again every ${CONFIG_POLL}s"
            fi
            WAIT_LOGGED=1
        fi
        return 1
    fi
    WAIT_LOGGED=0
    if [ "$DETECTED_MAC" != "$REMOTE_MAC" ]; then
        if [ -n "$REMOTE_MAC" ]; then
            logh "Remote changed to $DETECTED_MAC, listed as '$DETECTED_NAME' (re-paired?)"
        else
            logh "Found remote $DETECTED_MAC, listed as '$DETECTED_NAME'"
        fi
        REMOTE_MAC=$DETECTED_MAC
        REMOTE_NAME=$DETECTED_NAME
        REMOTE_PATH=$(echo "$REMOTE_MAC" | tr ':' '_')
        REMOTE="/org/bluez/hci0/dev_${REMOTE_PATH}"
        log "Using device path: $REMOTE"
        WAS_CONNECTED=""
        REMOTE_CHANGED=1
    elif [ "$DETECTED_NAME" != "$REMOTE_NAME" ]; then
        # Same remote, new name. Harmless now, but worth recording
        # because it is exactly what used to break older versions.
        logh "Remote $REMOTE_MAC is now listed as '$DETECTED_NAME' (was '$REMOTE_NAME')"
        REMOTE_NAME=$DETECTED_NAME
    fi
    if [ "$DETECTED_COUNT" != "$LAST_COUNT" ]; then
        if [ "$DETECTED_COUNT" -gt 1 ]; then
            logh "Note: $DETECTED_COUNT remotes are paired - using the most recently paired one"
        fi
        LAST_COUNT=$DETECTED_COUNT
    fi
    return 0
}

# ---- D-Bus helpers ------------------------------------------------------

ADAPTER="/org/bluez/hci0"
DEST="com.kobo.mtk.bluedroid"

bt_get() {   # $1 = object path, $2 = interface, $3 = property
    /bin/dbus-send --system --print-reply --dest=$DEST "$1" \
        org.freedesktop.DBus.Properties.Get string:"$2" string:"$3" 2>/dev/null
}

# These return 0 for yes, 1 for no, and 2 for "the Bluetooth service did
# not answer". Treating a missing answer as a no is what made older
# versions report airplane mode while the adapter was plainly working.
is_connected() {
    R=$(bt_get "$REMOTE" "org.bluez.Device1" "Connected")
    case "$R" in
        *"boolean true"*)  return 0 ;;
        *"boolean false"*) return 1 ;;
        *)                 return 2 ;;
    esac
}

adapter_powered() {
    R=$(bt_get "$ADAPTER" "org.bluez.Adapter1" "Powered")
    case "$R" in
        *"boolean true"*)  return 0 ;;
        *"boolean false"*) return 1 ;;
        *)                 return 2 ;;
    esac
}

# The capture is opened in append mode so that emptying it with "> file"
# really empties it. Without append mode, dbus-monitor keeps writing at
# its old position and the file fills up with blank space instead.
start_monitor() {
    kill "$MONPID" 2>/dev/null
    rm -f "$DBUSLOG"
    /bin/dbus-monitor --system >> "$DBUSLOG" 2>&1 &
    MONPID=$!
}

stop_monitor() {
    kill "$MONPID" 2>/dev/null
    MONPID=""
    rm -f "$DBUSLOG"
}

start_discovery() {
    [ "$ENABLE_DISCOVERY" = "1" ] || return 0
    [ "$DISCOVERING" = "1" ] && return 0
    R=$(/bin/dbus-send --system --print-reply --dest=$DEST "$ADAPTER" \
        org.bluez.Adapter1.StartDiscovery 2>&1)
    case "$R" in
        *"method return"*|*InProgress*)
            DISCOVERING=1
            ;;
        *)
            log "StartDiscovery not accepted: $(echo "$R" | head -n 1)"
            if [ "$DISCO_FAIL_LOGGED" != "1" ]; then
                hist "StartDiscovery not accepted: $(echo "$R" | head -n 1)"
                DISCO_FAIL_LOGGED=1
            fi
            ;;
    esac
}

stop_discovery() {
    [ "$DISCOVERING" = "1" ] || return 0
    /bin/dbus-send --system --print-reply --dest=$DEST "$ADAPTER" \
        org.bluez.Adapter1.StopDiscovery > /dev/null 2>&1
    DISCOVERING=0
}

# Stamp the clock BEFORE blocking: sleep() pauses during device suspend,
# so on resume (now - LAST_TICK) includes the time spent asleep. Stamping
# after the sleep would hide the suspend and wake detection would never fire.
tick_sleep() {
    LAST_TICK=$(date +%s)
    sleep "$1"
}

# Spots requests from other programs (normally the Kobo's own Bluetooth
# screen) to connect, pair or forget a device, and holds off for a while
# so we do not send requests into the middle of theirs. Our own requests
# never count: each one goes out through a fresh dbus-send, which always
# numbers its request "serial=2", while a long-running program like the
# Kobo's interface is far past that.
check_foreign() {
    if grep -E '^method call.*member=(Connect|ConnectProfile|Pair|CancelPairing|RemoveDevice)([^A-Za-z]|$)' \
            "$DBUSLOG" 2>/dev/null | grep -vq ' serial=2 '; then
        log "Another connection request seen (Kobo Bluetooth screen?) - holding off ${HOLD_OFF_SECS}s"
        NEXT_ALLOWED=$(( $(date +%s) + HOLD_OFF_SECS ))
        return 0
    fi
    return 1
}

try_connect() {   # $1 = reason, for the log
    LAST_ATTEMPT=$(date +%s)
    ATTEMPTS=$((ATTEMPTS + 1))
    RESULT=$(/bin/dbus-send --system --print-reply --reply-timeout=$ATTEMPT_TIMEOUT_MS \
        --dest=$DEST "$REMOTE" org.bluez.Device1.Connect 2>&1 | head -n 1)
    log "Connect attempt ($1): $RESULT"
    case "$RESULT" in
        *AuthenticationFailed*) AUTH_FAILS=$((AUTH_FAILS + 1)) ;;
    esac
    sleep "$WAIT_AFTER_CONNECT"
    if is_connected; then
        logh "Connected!"
        > "$DBUSLOG"
        return 0
    fi
    case "$RESULT" in
        *NoReply*)
            # The stack is often still working on the request when our
            # timeout runs out, and it regularly finishes a few seconds
            # later. Give it that time instead of sending a second request
            # into the middle of the first one.
            N=0
            while [ "$N" -lt "$NOREPLY_GRACE" ]; do
                sleep 2
                N=$((N + 2))
                if is_connected; then
                    logh "Connected! (the timed-out attempt finished after all)"
                    > "$DBUSLOG"
                    return 0
                fi
            done
            ;;
    esac
    # Look for requests from other programs that arrived while ours was
    # running, then throw away the bus traffic our own request caused, so
    # the remote-sighting check below does not react to our own echo.
    check_foreign
    > "$DBUSLOG"
    return 1
}

# Stand down until the next wake: no more connect commands, no scanning,
# no monitor process. This is deliberate. Hammering the Bluetooth service
# with retries can make it stop answering anyone, including the Kobo's own
# Bluetooth screen, which leaves a reboot as the only way out.
give_up() {   # $1 = short reason, for the log
    [ "$GAVE_UP" = "1" ] && return 0
    GAVE_UP=1
    BURST_LEFT=0
    stop_discovery
    stop_monitor
    if [ "$ATTEMPTS" -gt 0 ]; then
        logh "Gave up after $ATTEMPTS attempts ($1). Standing down until the next wake."
        if [ "$AUTH_FAILS" -ge 3 ]; then
            logh "The pairing was rejected $AUTH_FAILS times. Sleeping the Kobo and waking it again usually clears this. If it keeps happening, forget the remote in Settings and pair it again."
        fi
    fi
}

on_wake() {
    start_monitor                 # fresh capture, drop stale pre-sleep events
    BURST_LEFT=$WAKE_BURST_ATTEMPTS
    ACTIVE_UNTIL=$(( $(date +%s) + WAKE_ACTIVE_SECS ))
    LAST_ATTEMPT=0
    NEXT_ALLOWED=0
    ATTEMPTS=0
    AUTH_FAILS=0
    GAVE_UP=0
    start_discovery
}

# ---- Startup -------------------------------------------------------------

MONPID=""
DISCOVERING=0
DISCO_FAIL_LOGGED=0
WAS_CONNECTED=""
LAST_PWR_LOG=0
LAST_BUSY_LOG=0
LAST_ATTEMPT=0
NEXT_ALLOWED=0
ATTEMPTS=0
AUTH_FAILS=0
GAVE_UP=0
PAUSED=0
REMOTE_MAC=""
REMOTE_NAME=""
REMOTE_CHANGED=0
WAIT_LOGGED=0
LAST_COUNT=0
OFF_SINCE=""
PENDING_WAKE=""
PENDING_TS=""
QUIET_WAKES=0
WOKE_AT=0

logh "bt-reconnect v${VERSION} started"

# Wait for the pairing database to contain a paired remote. This never
# gives up: right after boot the database can be briefly missing or
# incomplete, and the remote may simply not be paired yet. Either way
# we keep checking and start working the moment it appears.
WAITED=0
until refresh_remote; do
    sleep "$CONFIG_POLL"
    WAITED=$((WAITED + CONFIG_POLL))
done
[ "$WAITED" -gt 0 ] && logh "Remote appeared in the pairing database after ${WAITED}s"

# ---- Main loop -----------------------------------------------------------

log "Startup: treating boot as a wake event"
on_wake
LAST_TICK=$(date +%s)

while true; do
    NOW=$(date +%s)
    GAP=$((NOW - LAST_TICK))
    if [ "$GAP" -gt "$WAKE_GAP" ]; then
        note_wake "$GAP"
        OFF_SINCE=""
        sleep 2                   # give the BT stack a moment to finish resuming
        if refresh_remote; then
            on_wake
        fi
        NOW=$(date +%s)
    fi

    # A wake that lasts this long is a real one, so write it down
    if [ -n "$PENDING_WAKE" ] && [ $((NOW - WOKE_AT)) -ge "$BRIEF_WAKE" ]; then
        flush_wake
    fi

    rotate_log

    # Manual override: "touch /tmp/bt-reconnect-off" over SSH makes the
    # script leave Bluetooth entirely alone, which is handy if the Kobo's
    # own Bluetooth screen is being uncooperative. Delete the file to resume.
    if [ -f "$PAUSEFILE" ]; then
        if [ "$PAUSED" != "1" ]; then
            logh "Paused: $PAUSEFILE exists. Delete it to resume."
            PAUSED=1
            stop_discovery
            stop_monitor
        fi
        tick_sleep "$DORMANT_DELAY"
        continue
    elif [ "$PAUSED" = "1" ]; then
        logh "Resumed"
        PAUSED=0
        on_wake
    fi

    # If no remote is paired right now, just watch the pairing database
    # until one comes back. When it does, someone is most likely pairing
    # or connecting it by hand at this very moment, so hold off briefly
    # rather than competing with them.
    if [ -z "$REMOTE_MAC" ]; then
        if refresh_remote; then
            on_wake
            NEXT_ALLOWED=$(( $(date +%s) + HOLD_OFF_SECS ))
        else
            tick_sleep "$CONFIG_POLL"
            continue
        fi
    fi

    # dbus-monitor only runs while we are actively trying to connect
    if [ "$GAVE_UP" != "1" ]; then
        if ! kill -0 "$MONPID" 2>/dev/null; then
            log "dbus-monitor not running, restarting it"
            start_monitor
        fi
        # keep the capture file from growing without bound
        S=$(wc -c < "$DBUSLOG" 2>/dev/null)
        if [ -n "$S" ] && [ "$S" -gt "$DBUSLOG_MAX_BYTES" ]; then
            start_monitor
        fi
    fi

    adapter_powered
    PWR=$?
    if [ "$PWR" = "2" ]; then
        # The service did not answer. It is busy or restarting, and adding
        # more requests on top of that only makes things worse.
        if [ $((NOW - LAST_BUSY_LOG)) -ge 300 ]; then
            log "Bluetooth service not answering, backing off"
            LAST_BUSY_LOG=$NOW
        fi
        tick_sleep "$RETRY_DELAY"
        continue
    fi
    if [ "$PWR" = "1" ]; then
        # Off for a few seconds after every wake and just before every sleep
        # is normal. Only report it when it stays off while the Kobo is awake.
        [ -n "$OFF_SINCE" ] || OFF_SINCE=$NOW
        if [ $((NOW - OFF_SINCE)) -ge "$ADAPTER_OFF_GRACE" ] && \
           [ $((NOW - LAST_PWR_LOG)) -ge 300 ]; then
            logh "Bluetooth adapter is off (airplane mode, or Bluetooth switched off in Settings)"
            LAST_PWR_LOG=$NOW
            if [ "$FORCE_BT_ON" = "1" ]; then
                log "FORCE_BT_ON=1, powering adapter on"
                /bin/dbus-send --system --print-reply --dest=$DEST "$ADAPTER" \
                    org.freedesktop.DBus.Properties.Set \
                    string:"org.bluez.Adapter1" string:"Powered" \
                    variant:boolean:true > /dev/null 2>&1
            fi
        fi
        tick_sleep "$RETRY_DELAY"
        continue
    fi
    OFF_SINCE=""

    is_connected
    CONN=$?
    if [ "$CONN" = "2" ]; then
        if [ $((NOW - LAST_BUSY_LOG)) -ge 300 ]; then
            log "Bluetooth service not answering, backing off"
            LAST_BUSY_LOG=$NOW
        fi
        tick_sleep "$RETRY_DELAY"
        continue
    fi
    if [ "$CONN" = "0" ]; then
        if [ "$WAS_CONNECTED" != "1" ]; then
            logh "Remote is connected"
            WAS_CONNECTED=1
        fi
        stop_discovery
        BURST_LEFT=0
        GAVE_UP=0
        > "$DBUSLOG"
        tick_sleep "$IDLE_DELAY"
        continue
    fi

    if [ "$WAS_CONNECTED" = "1" ]; then
        logh "Remote disconnected"
        WAS_CONNECTED=0
        # A disconnect can mean the remote was just re-paired (possibly
        # under a new address) - re-read the database and, if the target
        # changed, start a fresh round of connection attempts.
        REMOTE_CHANGED=0
        if refresh_remote && [ "$REMOTE_CHANGED" = "1" ]; then
            on_wake
        fi
    fi

    # Already stood down: stay quiet until the next wake.
    if [ "$GAVE_UP" = "1" ]; then
        tick_sleep "$DORMANT_DELAY"
        continue
    fi

    # Two hard limits on how much we are willing to bother the stack.
    if [ "$ATTEMPTS" -ge "$MAX_ATTEMPTS_PER_WAKE" ]; then
        give_up "attempt limit"
        tick_sleep "$DORMANT_DELAY"
        continue
    fi
    if [ "$NOW" -ge "$ACTIVE_UNTIL" ]; then
        give_up "${WAKE_ACTIVE_SECS}s window closed"
        tick_sleep "$DORMANT_DELAY"
        continue
    fi

    # Someone else asked the Bluetooth service to connect, pair or forget a
    # device (normally the Kobo's own Bluetooth screen): step aside.
    if check_foreign; then
        > "$DBUSLOG"
    fi
    if [ "$NOW" -lt "$NEXT_ALLOWED" ] || \
       [ $((NOW - LAST_ATTEMPT)) -lt "$MIN_ATTEMPT_GAP" ]; then
        tick_sleep "$RETRY_DELAY"
        continue
    fi

    # Only genuine signals from the Bluetooth service count as sightings.
    # Without the "signal" test this matches the script's own method calls,
    # which turns the fast path into a loop that retries against itself.
    SEEN=0
    if grep -q "^signal.*$REMOTE_PATH" "$DBUSLOG" 2>/dev/null; then
        SEEN=1
    fi
    > "$DBUSLOG"

    if [ "$SEEN" = "1" ]; then
        log "Remote seen on bus, waiting ${WAIT_BEFORE_CONNECT}s..."
        sleep "$WAIT_BEFORE_CONNECT"
        try_connect "seen" && BURST_LEFT=0
    elif [ "${BURST_LEFT:-0}" -gt 0 ]; then
        BURST_LEFT=$((BURST_LEFT - 1))
        try_connect "wake burst, $BURST_LEFT left" && BURST_LEFT=0
    elif [ $((NOW - LAST_ATTEMPT)) -ge "$KEEPALIVE_INTERVAL" ]; then
        try_connect "keepalive"
    fi

    tick_sleep "$RETRY_DELAY"
done
