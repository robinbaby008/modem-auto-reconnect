#!/bin/bash
# =====================================================================
# Wi-Fi Watchdog Script (v4 - Jellyfin-aware tracing + optional hourly reconnect)
# Monitors Wi-Fi link AND Jellyfin service reachability so you can trace
# why Jellyfin clients can't connect even when the laptop is on.
# Optionally forces a Wi-Fi disconnect + reconnect every hour to clear AP-side
# sticky states that block Jellyfin client connections.
#
# What v3 adds over v2:
#   - Checks the Jellyfin process is running
#   - Checks Jellyfin's port (default 8096) is LISTENING
#   - Local health-check curl to Jellyfin (http://127.0.0.1:8096/Healthz)
#   - Verifies the expected static IP is still assigned to the interface
#   - Logs Wi-Fi power-save state (classic cause of "gateway ping OK but
#     clients can't connect")
#   - Logs ALL of the above every cycle, so you can correlate client
#     failures with exact log lines
#
# Usage:
#   ./wifi_watchdog.sh          # foreground
#   nohup ./wifi_watchdog.sh &  # background
# =====================================================================

set -u

# --- Network / device settings ---------------------------------------
INTERFACE="wlp2s0"
CONNECTION_NAME="Auto KeralaVision"
GATEWAY="192.168.1.1"
EXPECTED_STATIC_IP="192.168.1.23"

# --- Jellyfin settings -----------------------------------------------
JELLYFIN_PORT="8096"
JELLYFIN_SERVICE="jellyfin"
JELLYFIN_HEALTH_URL="http://127.0.0.1:${JELLYFIN_PORT}/Healthz"
# Set to "yes" if you want the script to try restarting Jellyfin when it
# has been down for AUTO_RESTART_AFTER consecutive cycles. Default: off.
AUTO_RESTART_JELLYFIN="no"
AUTO_RESTART_AFTER=3

# --- Timing ----------------------------------------------------------
LOG_FILE="$HOME/Works/wifi-watchdog/wifi_watchdog.log"
CHECK_INTERVAL=60          # seconds between checks (1 minute - faster detection)
RECONNECT_WAIT=10          # seconds to wait after Wi-Fi reconnect attempt
MAX_PING_FAILS=3           # consecutive ping failures before reconnect
CURL_MAX_TIME=5            # seconds to wait for Jellyfin health check
CLIENT_ISOLATION_CHECK="yes"  # log ARP neighbors so you can see if clients are visible

# --- Hourly reconnect settings -----------------------------------------
# Set AUTO_RECONNECT_EVERY_HOUR="yes" to force a Wi-Fi disconnect + reconnect
# every RECONNECT_HOURS hour(s). This can clear AP/router-side states that
# block Jellyfin client connections (e.g. stale association / power-save on AP).
# Default: "no" — only reconnect when the gateway is actually unreachable.
AUTO_RECONNECT_EVERY_HOUR="yes"
RECONNECT_HOURS=1

# --- Log rotation ----------------------------------------------------
MAX_LOG_BYTES=$((5 * 1024 * 1024))  # 5 MB

# Make sure the log directory exists
mkdir -p "$(dirname "$LOG_FILE")"

rotate_log_if_needed() {
    if [ -f "$LOG_FILE" ]; then
        local size
        size=$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)
        if [ "$size" -ge "$MAX_LOG_BYTES" ]; then
            mv -f "$LOG_FILE" "${LOG_FILE}.1"
        fi
    fi
}

log() {
    rotate_log_if_needed
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

get_signal_strength() {
    # Read signal strength from /proc/net/wireless (dBm; closer to 0 = stronger)
    if [ -f /proc/net/wireless ]; then
        local line
        line=$(grep "$INTERFACE" /proc/net/wireless 2>/dev/null)
        if [ -n "$line" ]; then
            echo "$line" | awk '{print $5" dBm"}'
        else
            echo "N/A"
        fi
    else
        echo "N/A"
    fi
}

get_iface_state() {
    cat "/sys/class/net/$INTERFACE/operstate" 2>/dev/null || echo "unknown"
}

get_carrier_state() {
    cat "/sys/class/net/$INTERFACE/carrier" 2>/dev/null || echo "unknown"
}

get_power_save() {
    # Wi-Fi power save. "on" = NIC dozes; incoming client connections may be
    # delayed/dropped by the AP even though outgoing gateway pings still work.
    if ! command -v iw >/dev/null 2>&1; then
        echo "N/A (iw missing)"
        return
    fi
    iw dev "$INTERFACE" get power_save 2>/dev/null | awk '{print $NF}' || echo "unknown"
}

ping_gateway() {
    # Returns RTT in ms on success, empty on failure
    local output
    output=$(ping -c 1 -W 2 "$GATEWAY" 2>&1)
    if echo "$output" | grep -q "time="; then
        echo "$output" | grep -oP 'time=[0-9.]+ ms' | head -1
    else
        echo ""
    fi
}

get_ip_addr() {
    # Primary IPv4 address assigned to the Wi-Fi interface
    ip -4 addr show "$INTERFACE" 2>/dev/null | grep -oP 'inet \K[\d.]+' | head -1 || echo "N/A"
}

is_jellyfin_running() {
    pgrep -x jellyfin >/dev/null 2>&1 && return 0
    systemctl is-active --quiet "$JELLYFIN_SERVICE" 2>/dev/null && return 0
    return 1
}

is_port_listening() {
    if ! command -v ss >/dev/null 2>&1; then
        echo "no-ss"; return 1
    fi
    # Field 4 of 'ss -tln' is the local address:port, e.g. "0.0.0.0:8096"
    ss -tln 2>/dev/null | awk '{print $4}' | grep -qE "(:|^)$JELLYFIN_PORT$"
}

# Returns "0.0.0.0" if Jellyfin listens on all interfaces (clients can connect),
# "127.0.0.1" if only localhost (external clients CANNOT connect), or "no-ss"/"none".
check_jellyfin_bind_address() {
    if ! command -v ss >/dev/null 2>&1; then
        echo "no-ss"; return
    fi
    local bind
    bind=$(ss -tln 2>/dev/null | awk '{print $4}' | grep -E "(:|^)$JELLYFIN_PORT$" | head -1)
    case "$bind" in
        0.0.0.0:"$JELLYFIN_PORT"|*:8096) echo "0.0.0.0" ;;
        127.0.0.1:"$JELLYFIN_PORT"|localhost:"$JELLYFIN_PORT") echo "127.0.0.1" ;;
        *) echo "none" ;;
    esac
}

jellyfin_http_code() {
    if ! command -v curl >/dev/null 2>&1; then
        echo "no-curl"; return
    fi
    curl -s -o /dev/null -w "%{http_code}" --max-time "$CURL_MAX_TIME" \
        "$JELLYFIN_HEALTH_URL" 2>/dev/null || echo "000"
}

# Log ARP neighbor table so you can see whether client devices are visible
# on the same subnet. If your router uses client isolation, ARP entries for
# other devices will be missing (classic cause of "host is down errno 64").
log_arp_neighbors() {
    if [ "$CLIENT_ISOLATION_CHECK" != "yes" ]; then return; fi
    if command -v ip >/dev/null 2>&1; then
        local arp
        arp=$(ip neigh show dev "$INTERFACE" 2>/dev/null | head -10)
        if [ -n "$arp" ]; then
            log "ARP neighbors on $INTERFACE: $(echo "$arp" | tr '\n' ' | ')"
        else
            log "ARP neighbors on $INTERFACE: none visible (possible client isolation / no peers)"
        fi
    fi
}

# Returns a space-separated status string, e.g.:
#   jellyfin_run=yes jellyfin_port=yes jellyfin_http=200 jellyfin_bind=0.0.0.0 jellyfin_reachable=yes ip=192.168.1.23
check_jellyfin() {
    local running port http ip reachable bind_addr
    running="no"
    if is_jellyfin_running; then running="yes"; fi

    port="no"
    if is_port_listening; then port="yes"; fi

    http=$(jellyfin_http_code)
    bind_addr=$(check_jellyfin_bind_address)

    # Reachable if the port is listening AND we got ANY HTTP response
    # (even 404 means the server is up; 000/empty means connection refused).
    reachable="no"
    if [ "$port" = "yes" ] && [ -n "$http" ] && [ "$http" != "000" ]; then
        reachable="yes"
    fi

    ip=$(get_ip_addr)

    echo "jellyfin_run=$running jellyfin_port=$port jellyfin_http=$http jellyfin_bind=$bind_addr jellyfin_reachable=$reachable ip=$ip"
}

attempt_reconnect() {
    local attempt=1
    while [ "$attempt" -le "$MAX_PING_FAILS" ]; do
        log "RECONNECT attempt $attempt/$MAX_PING_FAILS: 'nmcli connection up $CONNECTION_NAME' (signal: $(get_signal_strength))"
        nmcli connection up "$CONNECTION_NAME" 2>&1 | tee -a "$LOG_FILE"

        sleep "$RECONNECT_WAIT"

        local rtt
        rtt=$(ping_gateway)
        if [ -n "$rtt" ]; then
            log "RECONNECT SUCCESS: Gateway $GATEWAY reachable ($rtt). Signal: $(get_signal_strength)"
            return 0
        fi

        log "RECONNECT attempt $attempt/$MAX_PING_FAILS failed. Gateway still unreachable."
        attempt=$((attempt + 1))
    done

    log "RECONNECT FAILED after $MAX_PING_FAILS attempts. Will retry next cycle."
    return 1
}

# Force a full Wi-Fi disconnect + reconnect to clear AP-side sticky state.
# Also checks (and disables) Wi-Fi power save and verifies Jellyfin binds to
# 0.0.0.0:8096 so external clients can actually connect.
force_hourly_reconnect() {
    log "HOURLY RECONNECT: disconnecting Wi-Fi connection '$CONNECTION_NAME'..."
    nmcli connection down "$CONNECTION_NAME" 2>&1 | tee -a "$LOG_FILE"

    sleep 5

    log "HOURLY RECONNECT: reconnecting Wi-Fi connection '$CONNECTION_NAME'..."
    nmcli connection up "$CONNECTION_NAME" 2>&1 | tee -a "$LOG_FILE"

    sleep "$RECONNECT_WAIT"

    local rtt
    rtt=$(ping_gateway)
    if [ -n "$rtt" ]; then
        log "HOURLY RECONNECT SUCCESS: Gateway $GATEWAY reachable ($rtt). Signal: $(get_signal_strength)"
    else
        log "HOURLY RECONNECT: Gateway not yet reachable; watchdog recovery will handle it if needed."
    fi

    # --- Confirm/disable Wi-Fi power save on the laptop NIC ---------------
    local ps
    ps=$(get_power_save)
    log "HOURLY RECONNECT: Wi-Fi power save on $INTERFACE = $ps"
    if [ "$ps" = "on" ]; then
        if [ "$(id -u)" -eq 0 ]; then
            log "HOURLY RECONNECT: Power save is ON — disabling it."
            iw dev "$INTERFACE" set power_save off 2>&1 | tee -a "$LOG_FILE"
            sleep 2
            log "HOURLY RECONNECT: Wi-Fi power save after disable = $(get_power_save)"
        else
            log "HOURLY RECONNECT WARN: Power save is ON, but script is not root — cannot run 'iw set power_save off'."
        fi
    fi

    # --- Confirm Jellyfin binds to 0.0.0.0:8096, not just 127.0.0.1 -------
    local jf_bind_after
    jf_bind_after=$(check_jellyfin_bind_address)
    log "HOURLY RECONNECT: Jellyfin bind address = $jf_bind_after:$JELLYFIN_PORT"
    if [ "$jf_bind_after" = "127.0.0.1" ]; then
        log "HOURLY RECONNECT WARN: Jellyfin is bound ONLY to 127.0.0.1:$JELLYFIN_PORT — external clients CANNOT connect. Reconfigure Jellyfin to listen on 0.0.0.0:$JELLYFIN_PORT."
    elif [ "$jf_bind_after" = "none" ]; then
        log "HOURLY RECONNECT WARN: Jellyfin port $JELLYFIN_PORT is not listening at all."
    fi
}

has_active_jellyfin_clients() {
    if ! command -v ss >/dev/null 2>&1; then
        return 1
    fi
    local count
    count=$(ss -tn state established "( sport = :$JELLYFIN_PORT )" 2>/dev/null | tail -n +2 | wc -l)
    [ "$count" -gt 0 ]
}

log_wifi_diagnostics() {
    if command -v iw >/dev/null 2>&1; then
        local bssid freq bitrate
        bssid=$(iw dev "$INTERFACE" link 2>/dev/null | awk '/Connected to/{print $3}')
        freq=$(iw dev "$INTERFACE" link 2>/dev/null | awk '/freq:/{print $2}')
        bitrate=$(iw dev "$INTERFACE" link 2>/dev/null | awk '/tx bitrate:/{print $3" "$4}')
        log "TRACE WIFI: bssid=${bssid:-none} freq=${freq:-N/A}MHz tx_bitrate=${bitrate:-N/A}"
    fi
}

log_jellyfin_clients() {
    if command -v ss >/dev/null 2>&1; then
        local clients
        clients=$(ss -tn state established "( sport = :$JELLYFIN_PORT )" 2>/dev/null | tail -n +2 | awk '{print $5}' | tr '\n' ' ')
        if [ -n "$clients" ]; then
            log "TRACE CLIENTS: established on :$JELLYFIN_PORT -> $clients"
        else
            log "TRACE CLIENTS: none established on :$JELLYFIN_PORT"
        fi
    fi
}

send_gratuitous_arp() {
    local ip="$1"
    if [ -n "$ip" ] && [ "$ip" != "N/A" ] && command -v arping >/dev/null 2>&1; then
        arping -U -c 1 -w 1 -I "$INTERFACE" "$ip" >/dev/null 2>&1 || true
    fi
}

# ---------------------------------------------------------------------
log "=== Wi-Fi Watchdog v4 (Jellyfin-aware + optional hourly reconnect) started ==="
log "Interface: $INTERFACE | Connection: $CONNECTION_NAME | Gateway: $GATEWAY"
log "Expected static IP: $EXPECTED_STATIC_IP | Jellyfin port: $JELLYFIN_PORT | Service: $JELLYFIN_SERVICE"
log "Check interval: ${CHECK_INTERVAL}s | Reconnect wait: ${RECONNECT_WAIT}s | Max ping fails: $MAX_PING_FAILS"
log "Log file: $LOG_FILE"
log "Clients should connect to: <this-laptop-ip>:$JELLYFIN_PORT  (actual IP logged every cycle below)"
if [ "$AUTO_RECONNECT_EVERY_HOUR" = "yes" ]; then
    log "HOURLY RECONNECT: enabled — will disconnect + reconnect every $RECONNECT_HOURS hour(s)"
    log "HOURLY RECONNECT: first forced reconnect in $RECONNECT_HOURS hour(s) from now"
else
    log "HOURLY RECONNECT: disabled (only reconnects when gateway is unreachable)"
fi
log "---------------------------------------------------------------------"

CYCLE=0
JF_DOWN_COUNT=0
LAST_HOURLY_RECONNECT=$(date +%s)

while true; do
    CYCLE=$((CYCLE + 1))

    iface_state=$(get_iface_state)
    carrier_state=$(get_carrier_state)
    signal=$(get_signal_strength)
    power_save=$(get_power_save)
    ip_addr=$(get_ip_addr)
    rtt=$(ping_gateway)

    # Evaluate Jellyfin state
    jf=$(check_jellyfin)
    jf_run=$(echo "$jf" | awk '{for(i=1;i<=NF;i++) if($i~/^jellyfin_run=/) print $i}' | cut -d= -f2)
    jf_port=$(echo "$jf" | awk '{for(i=1;i<=NF;i++) if($i~/^jellyfin_port=/) print $i}' | cut -d= -f2)
    jf_http=$(echo "$jf" | awk '{for(i=1;i<=NF;i++) if($i~/^jellyfin_http=/) print $i}' | cut -d= -f2)
    jf_bind=$(echo "$jf" | awk '{for(i=1;i<=NF;i++) if($i~/^jellyfin_bind=/) print $i}' | cut -d= -f2)
    jf_reachable=$(echo "$jf" | awk '{for(i=1;i<=NF;i++) if($i~/^jellyfin_reachable=/) print $i}' | cut -d= -f2)
    jf_ip=$(echo "$jf" | awk '{for(i=1;i<=NF;i++) if($i~/^ip=/) print $i}' | cut -d= -f2)

    # Static IP sanity check
    ip_ok="yes"
    if [ "$ip_addr" = "N/A" ] || [ -z "$ip_addr" ]; then
        ip_ok="no"
    elif [ -n "$EXPECTED_STATIC_IP" ] && [ "$ip_addr" != "$EXPECTED_STATIC_IP" ]; then
        ip_ok="changed"
    fi

    if [ -n "$rtt" ]; then
        # ---------------------------------------------------------------
        # Gateway reachable. The Wi-Fi link to the router is UP.
        # Now the real question: can clients actually reach Jellyfin?
        # ---------------------------------------------------------------
        if [ "$jf_reachable" = "yes" ]; then
            JF_DOWN_COUNT=0
            send_gratuitous_arp "$ip_addr"
            log "OK: Gateway $GATEWAY reachable ($rtt) | IP=$ip_addr | static_ip=$ip_ok | iface=$iface_state carrier=$carrier_state signal=$signal powersave=$power_save | JELLYFIN_OK (run=$jf_run port=$jf_port http=$jf_http bind=$jf_bind reachable=$jf_reachable) | route_ok=yes"
            if [ "$jf_bind" = "127.0.0.1" ]; then
                log "WARN: Jellyfin is bound ONLY to 127.0.0.1:$JELLYFIN_PORT — external clients CANNOT connect. It must listen on 0.0.0.0:$JELLYFIN_PORT."
            fi
            log_arp_neighbors
            if [ $((CYCLE % 5)) -eq 1 ]; then
                log_wifi_diagnostics
                log_jellyfin_clients
            fi
        else
            # Gateway is up but Jellyfin is not reachable locally -> clients
            # definitely cannot connect even though Wi-Fi itself is fine.
            JF_DOWN_COUNT=$((JF_DOWN_COUNT + 1))
            log "WARN: Gateway $GATEWAY reachable ($rtt) BUT Jellyfin NOT reachable | IP=$ip_addr | static_ip=$ip_ok | iface=$iface_state carrier=$carrier_state signal=$signal powersave=$power_save | JELLYFIN_DOWN (run=$jf_run port=$jf_port http=$jf_http bind=$jf_bind reachable=$jf_reachable) | Clients on $ip_addr:$JELLYFIN_PORT will fail!"
            if [ "$jf_bind" = "127.0.0.1" ]; then
                log "WARN: Jellyfin is bound ONLY to 127.0.0.1:$JELLYFIN_PORT — external clients CANNOT connect. It must listen on 0.0.0.0:$JELLYFIN_PORT."
            fi
            if [ "$JF_DOWN_COUNT" -ge "$AUTO_RESTART_AFTER" ] && [ "$AUTO_RESTART_JELLYFIN" = "yes" ]; then
                log "AUTO-RESTART: attempting 'systemctl restart $JELLYFIN_SERVICE' after $JF_DOWN_COUNT down cycles"
                systemctl restart "$JELLYFIN_SERVICE" 2>&1 | tee -a "$LOG_FILE"
                JF_DOWN_COUNT=0
            fi
        fi
    else
        # ---------------------------------------------------------------
        # Gateway unreachable -> Wi-Fi link itself is down.
        # ---------------------------------------------------------------
        log "FAIL: Gateway $GATEWAY unreachable | IP=$ip_addr | static_ip=$ip_ok | iface=$iface_state carrier=$carrier_state signal=$signal powersave=$power_save | JELLYFIN_UNKNOWN(network down) | route_ok=no"
        log_arp_neighbors

        if [ "$iface_state" != "up" ]; then
            log "Interface $INTERFACE is not UP. Bringing it up..."
            nmcli device set "$INTERFACE" managed yes 2>&1 | tee -a "$LOG_FILE"
            sleep 5
        fi

        attempt_reconnect
    fi

    # --- Optional forced hourly disconnect + reconnect -----------------
    if [ "$AUTO_RECONNECT_EVERY_HOUR" = "yes" ]; then
        now=$(date +%s)
        if [ $((now - LAST_HOURLY_RECONNECT)) -ge $((RECONNECT_HOURS * 3600)) ]; then
            if has_active_jellyfin_clients; then
                log "HOURLY RECONNECT: deferred — active Jellyfin client(s) connected on port $JELLYFIN_PORT."
                log_jellyfin_clients
            else
                log_wifi_diagnostics
                force_hourly_reconnect
                LAST_HOURLY_RECONNECT=$now
            fi
        fi
    fi

    sleep "$CHECK_INTERVAL"
done
