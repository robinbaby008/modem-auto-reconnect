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
