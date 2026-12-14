#!/bin/bash
# =====================================================================
# Wi-Fi Auto Disconnect/Reconnect + Jellyfin Health Monitor — Every 1 Hour
# Fully fixed: auto-detects connection each cycle, retries reconnect,
# enforces static IP without redundant disconnect/reconnect
# =====================================================================

set -u

# --- Load config file if it exists ---
CONFIG_FILE="${HOME}/.wifi-watchdog.conf"
if [ -f "$CONFIG_FILE" ]; then
    # shellcheck source=/dev/null
    . "$CONFIG_FILE"
fi

# Defaults (overridden by config file)
INTERFACE="${INTERFACE:-wlp2s0}"
CONNECTION_NAME="${CONNECTION_NAME:-}"
GATEWAY="${GATEWAY:-192.168.1.1}"
STATIC_IP="${STATIC_IP:-192.168.1.23}"
STATIC_CIDR="${STATIC_CIDR:-24}"
JELLYFIN_PORT="${JELLYFIN_PORT:-8096}"
JELLYFIN_HEALTH_URL="http://127.0.0.1:${JELLYFIN_PORT}/System/Info/Public"
LOG_FILE="${LOG_FILE:-${HOME}/Works/wifi-watchdog/wifi_watchdog.log}"
LOG_MAX_SIZE_MB="${LOG_MAX_SIZE_MB:-5}"
LOG_MAX_ARCHIVES="${LOG_MAX_ARCHIVES:-3}"
INTERVAL="${INTERVAL:-3600}"  # 1 hour
MAX_JELLYFIN_RESTARTS="${MAX_JELLYFIN_RESTARTS:-3}"
JELLYFIN_RESTART_COUNT=0
JELLYFIN_LAST_RESTART=0
RECONNECT_RETRIES="${RECONNECT_RETRIES:-3}"
RECONNECT_RETRY_WAIT="${RECONNECT_RETRY_WAIT:-5}"

# Derived
LOG_MAX_SIZE_BYTES=$((LOG_MAX_SIZE_MB * 1024 * 1024))

mkdir -p "$(dirname "$LOG_FILE")"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

log_critical() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] *** CRITICAL: $1 ***" | tee -a "$LOG_FILE"
    if command -v notify-send >/dev/null 2>&1; then
        notify-send "Wi-Fi Watchdog" "$1" 2>/dev/null || true
    fi
}

# --- Log rotation by size (max 5MB, keep 3 archives) ---
rotate_log() {
    if [ -f "$LOG_FILE" ]; then
        size=$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)
        if [ "$size" -gt "$LOG_MAX_SIZE_BYTES" ]; then
            local i
            for ((i = LOG_MAX_ARCHIVES; i > 1; i--)); do
                if [ -f "${LOG_FILE}.$((i - 1))" ]; then
                    mv "${LOG_FILE}.$((i - 1))" "${LOG_FILE}.${i}" 2>/dev/null || true
                fi
            done
            if [ -f "$LOG_FILE" ]; then
                mv "$LOG_FILE" "${LOG_FILE}.1" 2>/dev/null || true
            fi
            : > "$LOG_FILE"
            log "LOG ROTATED: archived previous log, trimmed to ${LOG_MAX_SIZE_MB}MB limit"
        fi
    fi
}

# --- Auto-detect active Wi-Fi connection (handles names with spaces) ---
detect_active_wifi() {
    nmcli -t -f NAME,TYPE connection show --active 2>/dev/null \
        | awk -F: '$2=="802-11-wireless" {print $1; exit}' | head -1
}

# --- Activate any saved Wi-Fi connection if none is active ---
ensure_wifi_up() {
    local saved_name
    saved_name=$(nmcli -t -f NAME,TYPE connection show 2>/dev/null \
        | awk -F: '$2=="802-11-wireless" {print $1; exit}' | head -1)
    if [ -n "$saved_name" ]; then
        log "No active Wi-Fi — attempting to bring up: $saved_name"
        nmcli connection up "$saved_name" 2>&1 | tee -a "$LOG_FILE"
        sleep 5
        detect_active_wifi
    fi
}

# --- Enforce static IP after reconnection (no redundant disconnect) ---
enforce_static_ip() {
    local conn_name="$1"
    log "Enforcing static IP ${STATIC_IP}/${STATIC_CIDR} on ${INTERFACE}..."
    nmcli connection modify "$conn_name" \
        ipv4.addresses "${STATIC_IP}/${STATIC_CIDR}" \
        ipv4.gateway "$GATEWAY" \
        ipv4.method manual 2>&1 | tee -a "$LOG_FILE"
    # Reapply settings without full disconnect/reconnect
    nmcli device reapply "$INTERFACE" 2>&1 | tee -a "$LOG_FILE"
    sleep 3
    local current_ip
    current_ip=$(ip -4 addr show "$INTERFACE" 2>/dev/null | grep -oP 'inet \K[\d.]+' | head -1)
    if [ "$current_ip" = "$STATIC_IP" ]; then
        log "Static IP confirmed: ${STATIC_IP}"
        return 0
    else
        log "WARNING: Expected ${STATIC_IP}, got ${current_ip:-none} — will retry next cycle"
        return 1
    fi
}

# --- Ensure Jellyfin is running ---
ensure_jellyfin_running() {
    if pgrep -x jellyfin >/dev/null 2>&1; then
        log "Jellyfin process: already running"
        return 0
    fi

    local now
    now=$(date +%s)
    if [ "$JELLYFIN_RESTART_COUNT" -ge "$MAX_JELLYFIN_RESTARTS" ] && [ $((now - JELLYFIN_LAST_RESTART)) -lt 3600 ]; then
        log_critical "Jellyfin restart cap reached (max $MAX_JELLYFIN_RESTARTS/hour) — skipping restart"
        return 1
    fi

    log "Jellyfin process: NOT running — attempting to start..."
    if systemctl --user start jellyfin 2>/dev/null; then
        log "Jellyfin started via systemctl --user"
        sleep 3
        JELLYFIN_RESTART_COUNT=$((JELLYFIN_RESTART_COUNT + 1))
        JELLYFIN_LAST_RESTART=$now
        return 0
    fi

    nohup jellyfin >/dev/null 2>&1 &
    sleep 5
    if pgrep -x jellyfin >/dev/null 2>&1; then
        log "Jellyfin started via direct launch"
        JELLYFIN_RESTART_COUNT=$((JELLYFIN_RESTART_COUNT + 1))
        JELLYFIN_LAST_RESTART=$now
        return 0
    fi

    log_critical "Could not start Jellyfin"
    return 1
}

# --- Restart Jellyfin if health endpoint fails ---
restart_jellyfin_if_hung() {
    local now
    now=$(date +%s)
    if [ "$JELLYFIN_RESTART_COUNT" -ge "$MAX_JELLYFIN_RESTARTS" ] && [ $((now - JELLYFIN_LAST_RESTART)) -lt 3600 ]; then
        log_critical "Jellyfin restart cap reached (max $MAX_JELLYFIN_RESTARTS/hour) — skipping restart"
        return 1
    fi

    log "Jellyfin health endpoint failed — attempting restart..."
    if systemctl --user restart jellyfin 2>/dev/null; then
        log "Jellyfin restarted via systemctl --user"
        sleep 5
        JELLYFIN_RESTART_COUNT=$((JELLYFIN_RESTART_COUNT + 1))
        JELLYFIN_LAST_RESTART=$now
        return 0
    fi

    pkill -x jellyfin 2>/dev/null || true
    sleep 3
    nohup jellyfin >/dev/null 2>&1 &
    sleep 5
    if pgrep -x jellyfin >/dev/null 2>&1; then
        log "Jellyfin restarted via direct launch"
        JELLYFIN_RESTART_COUNT=$((JELLYFIN_RESTART_COUNT + 1))
        JELLYFIN_LAST_RESTART=$now
        return 0
    fi

    log_critical "Could not restart Jellyfin"
    return 1
}

# --- Diagnostics: trace exact issue ---
run_diagnostics() {
    log "--- DIAGNOSTICS ---"

    # 1. Jellyfin process
    if pgrep -x jellyfin >/dev/null 2>&1; then
        log "Jellyfin process: RUNNING"
    else
        log "Jellyfin process: NOT RUNNING (CRITICAL)"
        ensure_jellyfin_running
    fi

    # 2. Port binding: all interfaces or localhost only?
    if command -v ss >/dev/null 2>&1; then
        local bind_all bind_local
        bind_all=$(ss -tln 2>/dev/null | awk '{print $4}' | grep -E "(:|^)0\.0\.0\.0:${JELLYFIN_PORT}$" | head -1)
        bind_local=$(ss -tln 2>/dev/null | awk '{print $4}' | grep -E "(:|^)127\.0\.0\.1:${JELLYFIN_PORT}$" | head -1)
        if [ -n "$bind_all" ]; then
            log "Port ${JELLYFIN_PORT}: listening on 0.0.0.0 (ALL devices can connect)"
        elif [ -n "$bind_local" ]; then
            log "Port ${JELLYFIN_PORT}: listening on 127.0.0.1 ONLY (external devices CANNOT connect)"
        else
            log "Port ${JELLYFIN_PORT}: NOT LISTENING (CRITICAL)"
        fi
    fi

    # 3. Jellyfin health endpoint (real API check with timeout)
    local health_code
    health_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "$JELLYFIN_HEALTH_URL" 2>&1)
    log "curl $JELLYFIN_HEALTH_URL -> HTTP $health_code"

    # 4. Localhost access
    local localhost_code
    localhost_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "http://127.0.0.1:${JELLYFIN_PORT}/" 2>&1)
    log "curl http://127.0.0.1:${JELLYFIN_PORT}/ -> HTTP $localhost_code"

    # 5. Active IP(s) and access via each
    local active_ips
    active_ips=$(ip -4 addr show 2>/dev/null | grep -oP 'inet \K[\d.]+' | grep -v '^127\.' | tr '\n' ' ' | sed 's/ $//')
    log "Active IP(s): ${active_ips:-none}"

    local primary_ip
    primary_ip=$(ip route get 1.1.1.1 2>/dev/null | awk '/src/ {for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' | head -1)
    log "Primary IP (default route): ${primary_ip:-none}"

    local ip_code
    for ip in $active_ips; do
        ip_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "http://${ip}:${JELLYFIN_PORT}/" 2>&1)
        log "curl http://${ip}:${JELLYFIN_PORT}/ -> HTTP $ip_code"
    done

    # 6. Gateway
    if ping -c 1 -W 2 "$GATEWAY" >/dev/null 2>&1; then
        log "Gateway $GATEWAY: REACHABLE"
    else
        log "Gateway $GATEWAY: UNREACHABLE"
    fi

    # 7. DNS check (internet connectivity)
    if getent hosts google.com >/dev/null 2>&1; then
        log "DNS (google.com): RESOLVED"
    else
        log "DNS (google.com): FAILED (possible internet outage)"
    fi

    # 8. Interface state
    local iface_state
    iface_state=$(cat "/sys/class/net/${INTERFACE}/operstate" 2>/dev/null || echo "unknown")
    log "Interface ${INTERFACE} state: $iface_state"

    # 9. Gateway ARP
    local gw_arp
    gw_arp=$(ip neigh show "$GATEWAY" dev "$INTERFACE" 2>/dev/null || echo "no entry")
    log "Gateway ARP: $gw_arp"

    # 10. Summary diagnosis
    if [ "$localhost_code" = "302" ] || [ "$localhost_code" = "200" ]; then
        if [ -n "$active_ips" ]; then
            local any_ip_ok=0
            for ip in $active_ips; do
                local ic
                ic=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "http://${ip}:${JELLYFIN_PORT}/" 2>&1)
                if [ "$ic" = "302" ] || [ "$ic" = "200" ]; then
                    any_ip_ok=1
                    break
                fi
            done
            if [ "$any_ip_ok" -eq 1 ]; then
                log "DIAGNOSIS: Jellyfin OK on at least one interface — if Wi-Fi devices can't connect, it's ROUTER CLIENT ISOLATION"
            else
                log "DIAGNOSIS: Jellyfin works on localhost but not on any network IP — possible bind address issue or firewall"
            fi
        else
            log "DIAGNOSIS: Jellyfin works locally but no active network IP found"
        fi
    elif [ "$health_code" = "000" ] || [ "$localhost_code" = "000" ] || [[ "$health_code" == 5* ]] || [[ "$localhost_code" == 5* ]]; then
        log "DIAGNOSIS: Jellyfin unhealthy — service/hang issue (attempting restart)"
        restart_jellyfin_if_hung
    else
        log "DIAGNOSIS: Mixed results — check logs above"
    fi

    log "--- END DIAGNOSTICS ---"
}

# --- Main loop ---
log "=============================================================================="
log "Wi-Fi Auto Disconnect/Reconnect + Jellyfin Health Monitor (Every 1 Hour)"
log "Interface: $INTERFACE | Gateway: $GATEWAY | Static IP: $STATIC_IP/$STATIC_CIDR"
log "Config: $CONFIG_FILE"
log "=============================================================================="

while true; do
    rotate_log

    # Auto-detect active Wi-Fi connection every cycle (handles network switches)
    CONNECTION_NAME=$(detect_active_wifi)
    if [ -z "$CONNECTION_NAME" ]; then
        # No active connection — try to activate any saved Wi-Fi connection
        CONNECTION_NAME=$(ensure_wifi_up)
        if [ -z "$CONNECTION_NAME" ]; then
            log "No active Wi-Fi connection found — skipping reconnect this cycle"
            run_diagnostics
            sleep "$INTERVAL"
            continue
        fi
        log "Brought up Wi-Fi connection: $CONNECTION_NAME"
    else
        log "Active connection: $CONNECTION_NAME"
    fi

    # STEP 1: Disconnect Wi-Fi
    log "STEP 1: Disconnecting Wi-Fi -> nmcli connection down '$CONNECTION_NAME'"
    down_out=$(nmcli connection down "$CONNECTION_NAME" 2>&1)
    down_exit=$?
    echo "$down_out" | tee -a "$LOG_FILE"

    if [ "$down_exit" -ne 0 ]; then
        log "ERROR: Failed to disconnect Wi-Fi (exit code $down_exit)"
        run_diagnostics
        sleep "$INTERVAL"
        continue
    fi

    log "Waiting 1 second before reconnect..."
    sleep 1

    # STEP 2: Reconnect Wi-Fi with retries
    reconnect_ok=0
    for ((try=1; try<=RECONNECT_RETRIES; try++)); do
        log "STEP 2: Reconnecting Wi-Fi (attempt $try/$RECONNECT_RETRIES) -> nmcli connection up '$CONNECTION_NAME'"
        up_out=$(nmcli connection up "$CONNECTION_NAME" 2>&1)
        up_exit=$?
        echo "$up_out" | tee -a "$LOG_FILE"

        if [ "$up_exit" -eq 0 ]; then
            reconnect_ok=1
            break
        fi
        log "Reconnect attempt $try failed — waiting ${RECONNECT_RETRY_WAIT}s before retry"
        sleep "$RECONNECT_RETRY_WAIT"
    done

    if [ "$reconnect_ok" -ne 0 ]; then
        log "RECONNECTION SUCCESSFUL at $(date '+%Y-%m-%d %H:%M:%S')"
    else
        log "ERROR: Failed to reconnect Wi-Fi after $RECONNECT_RETRIES attempts"
        run_diagnostics
        sleep "$INTERVAL"
        continue
    fi

    # Static IP already set via NetworkManager profile (configured once).
    # Removed redundant nmcli device reapply here — it caused post-reconnect
    # disruption that broke client device access immediately after success.

    # Run Jellyfin + connectivity diagnostics every cycle
    run_diagnostics

    log "=============================================================================="

    sleep "$INTERVAL"
done
