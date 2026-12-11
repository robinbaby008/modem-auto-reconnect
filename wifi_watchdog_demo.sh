#!/bin/bash
# =====================================================================
# Wi-Fi Watchdog DEMO (safe - does NOT disconnect Wi-Fi)
# Shows exactly what the log output will look like during reconnect
# =====================================================================

set -u

INTERFACE="wlp2s0"
CONNECTION_NAME="Auto KeralaVision"
GATEWAY="192.168.1.1"
RECONNECT_WAIT=10
LOG_FILE="$HOME/Works/wifi-watchdog/wifi_watchdog_demo.log"

mkdir -p "$(dirname "$LOG_FILE")"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

get_signal_strength() {
    echo "-45 dBm (demo)"
}

get_power_save() {
    echo "off (demo)"
}

ping_gateway() {
    echo "time=4.12 ms (demo)"
}

# ---------------------------------------------------------------------
log "=== Wi-Fi Watchdog DEMO started ==="
log "Interface: $INTERFACE | Connection: $CONNECTION_NAME | Gateway: $GATEWAY"
log "HOURLY RECONNECT: enabled — will disconnect + reconnect every 2 hour(s)"
log "HOURLY RECONNECT: first forced reconnect in 2 hour(s) from now"
log "---------------------------------------------------------------------"

CYCLE=0
LAST_HOURLY_RECONNECT=$(date +%s)

while true; do
    CYCLE=$((CYCLE + 1))

    now=$(date +%s)

    # --- Simulate normal check cycle ---
    if [ "$CYCLE" -le 2 ]; then
        log "OK: Gateway $GATEWAY reachable (time=4.12 ms) | IP=192.168.1.23 | static_ip=yes | iface=up carrier=1 signal=-45 dBm powersave=off | JELLYFIN_OK (run=yes port=yes http=404 bind=0.0.0.0 reachable=yes) | route_ok=yes"
    fi

    # --- Simulate hourly reconnect every ~10 seconds in demo ---
    if [ $((now - LAST_HOURLY_RECONNECT)) -ge 10 ]; then
        log ""
        log "================================================================"
        log "HOURLY RECONNECT: disconnecting Wi-Fi connection '$CONNECTION_NAME'..."
        log "(demo: nmcli connection down $CONNECTION_NAME)"
        sleep 2

        log "HOURLY RECONNECT: reconnecting Wi-Fi connection '$CONNECTION_NAME'..."
        log "(demo: nmcli connection up $CONNECTION_NAME)"
        sleep 3

        rtt=$(ping_gateway)
        log "HOURLY RECONNECT SUCCESS: Gateway $GATEWAY reachable ($rtt). Signal: $(get_signal_strength)"

        ps=$(get_power_save)
        log "HOURLY RECONNECT: Wi-Fi power save on $INTERFACE = $ps"
        log "HOURLY RECONNECT: Jellyfin bind address = 0.0.0.0:8096"
        log "================================================================"
        log ""

        LAST_HOURLY_RECONNECT=$now
    fi

    sleep 5
done