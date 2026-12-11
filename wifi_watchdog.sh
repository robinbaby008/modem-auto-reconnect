#!/bin/bash
# =====================================================================
# Wi-Fi Watchdog — runs wifi_test_reconnect.sh every 60 seconds
# Kills old instances on startup so only one runs at a time.
# =====================================================================

set -u

WORK_DIR="/home/robin/Works/wifi-watchdog"
SCRIPT="$WORK_DIR/wifi_test_reconnect.sh"
PID_FILE="$WORK_DIR/wifi_watchdog.pid"
LOG_FILE="$WORK_DIR/wifi_watchdog.log"
INTERVAL=3600

mkdir -p "$WORK_DIR"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

# --- Restore D-Bus session for nmcli/polkit authorization (background runs) ---
# nohup/setsid detach from the user logind session, so nmcli gets
# "Not authorized to control networking". Re-attach the session bus env.
restore_dbus_session() {
    if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
        # Try to discover the bus address from an existing user session process
        for _pid in $(pgrep -u "$(id -u)" -f "dbus-daemon --session" 2>/dev/null | head -5); do
            _addr=$(tr '\0' '\n' < "/proc/$_pid/environ" 2>/dev/null | grep '^DBUS_SESSION_BUS_ADDRESS=' | cut -d= -f2-)
            if [ -n "$_addr" ]; then
                export DBUS_SESSION_BUS_ADDRESS="$_addr"
                break
            fi
        done
    fi
    # Fallback: systemd user bus socket
    if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -S "/run/user/$(id -u)/bus" ]; then
        export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus"
    fi
    if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "/run/user/$(id -u)" ]; then
        export XDG_RUNTIME_DIR="/run/user/$(id -u)"
    fi
}

# --- Kill any old instances of this wrapper so only one runs at a time ---
SELF_NAME="$(basename "$0")"
SELF_PID=$$

if [ -f "$PID_FILE" ]; then
    old_pid=$(cat "$PID_FILE" 2>/dev/null || true)
    if [ -n "$old_pid" ] && [ "$old_pid" != "$SELF_PID" ] && kill -0 "$old_pid" 2>/dev/null; then
        log "Killing old instance (PID $old_pid) of $SELF_NAME"
        kill "$old_pid" 2>/dev/null || true
        sleep 1
        if kill -0 "$old_pid" 2>/dev/null; then
            log "Force killing old instance (PID $old_pid) of $SELF_NAME"
            kill -9 "$old_pid" 2>/dev/null || true
            sleep 1
        fi
    fi
fi

echo "$SELF_PID" > "$PID_FILE"

log "============================================================"
log "Wi-Fi Watchdog wrapper started (PID $SELF_PID)"
log "Running: $SCRIPT every $INTERVAL seconds"
log "============================================================"

while true; do
    restore_dbus_session
    log "=== Starting reconnect cycle ==="
    cd "$WORK_DIR" && ./wifi_test_reconnect.sh
    exit_code=$?
    if [ $exit_code -eq 0 ]; then
        log "=== Reconnect cycle completed OK ==="
    else
        log "=== Reconnect cycle FAILED (exit code $exit_code) ==="
    fi
    log "Sleeping $INTERVAL seconds before next cycle..."
    sleep "$INTERVAL"
done
