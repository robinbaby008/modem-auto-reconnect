#!/bin/bash
# =====================================================================
# REAL Wi-Fi Disconnect + Reconnect Test
# Actually runs nmcli down/up - your Wi-Fi WILL disconnect briefly
# =====================================================================

set -uo pipefail

INTERFACE="wlp2s0"
CONNECTION_NAME="Auto KeralaVision"
GATEWAY="192.168.1.1"
LOG_FILE="$HOME/Works/wifi-watchdog/wifi_test_reconnect.log"

mkdir -p "$(dirname "$LOG_FILE")"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

log "============================================================"
log "REAL Wi-Fi disconnect/reconnect test starting..."
log "Interface: $INTERFACE | Connection: $CONNECTION_NAME | Gateway: $GATEWAY"
log "============================================================"

# Show current state before
log "BEFORE disconnect:"
log "  Interface state: $(cat /sys/class/net/$INTERFACE/operstate 2>/dev/null || echo unknown)"
log "  IP address: $(ip -4 addr show "$INTERFACE" 2>/dev/null | grep -oP 'inet \K[\d.]+' | head -1 || echo N/A)"
log "  Wi-Fi power save: $(iw dev "$INTERFACE" get power_save 2>/dev/null | awk '{print $NF}' || echo unknown)"
log ""

# Step 1: Disconnect
log "STEP 1: Disconnecting Wi-Fi..."
log "Running: nmcli connection down '$CONNECTION_NAME'"
nmcli connection down "$CONNECTION_NAME" 2>&1 | tee -a "$LOG_FILE"

if [ $? -ne 0 ]; then
    log "ERROR: Failed to disconnect Wi-Fi"
    exit 1
fi

log "Waiting 5 seconds before reconnect..."
sleep 5

log "AFTER disconnect:"
log "  Interface state: $(cat /sys/class/net/$INTERFACE/operstate 2>/dev/null || echo unknown)"
log "  IP address: $(ip -4 addr show "$INTERFACE" 2>/dev/null | grep -oP 'inet \K[\d.]+' | head -1 || echo N/A)"
log ""

# Step 2: Reconnect
log "STEP 2: Reconnecting Wi-Fi..."
log "Running: nmcli connection up '$CONNECTION_NAME'"
nmcli connection up "$CONNECTION_NAME" 2>&1 | tee -a "$LOG_FILE"

if [ $? -ne 0 ]; then
    log "ERROR: Failed to reconnect Wi-Fi"
    exit 1
fi

log "Waiting 10 seconds for connection to stabilize..."
sleep 10

# Step 3: Verify
log "STEP 3: Verifying connection..."

# Check interface state
IFACE_STATE=$(cat /sys/class/net/$INTERFACE/operstate 2>/dev/null || echo unknown)
log "  Interface state: $IFACE_STATE"

# Check IP address
IP_ADDR=$(ip -4 addr show "$INTERFACE" 2>/dev/null | grep -oP 'inet \K[\d.]+' | head -1 || echo N/A)
log "  IP address: $IP_ADDR"

# Check power save
PS_STATE=$(iw dev "$INTERFACE" get power_save 2>/dev/null | awk '{print $NF}' || echo unknown)
log "  Wi-Fi power save: $PS_STATE"

# Check power save and disable if on
if [ "$PS_STATE" = "on" ]; then
    log "  Power save is ON - disabling it..."
    iw dev "$INTERFACE" set power_save off 2>&1 | tee -a "$LOG_FILE"
    log "  Power save after disable: $(iw dev "$INTERFACE" get power_save 2>/dev/null | awk '{print $NF}' || echo unknown)"
fi

# Ping gateway
log "Pinging gateway $GATEWAY..."
RTT=$(ping -c 1 -W 5 "$GATEWAY" 2>&1 | grep -oP 'time=[0-9.]+ ms' | head -1)
if [ -n "$RTT" ]; then
    log "  Gateway reachable: $RTT"
else
    log "  WARNING: Gateway NOT reachable!"
fi

# Check Jellyfin
log "Checking Jellyfin on 0.0.0.0:8096..."
if command -v ss >/dev/null 2>&1; then
    BIND=$(ss -tln 2>/dev/null | awk '{print $4}' | grep -E "(:|^)8096$" | head -1)
    log "  Jellyfin bind address: $BIND"
    if [ "$BIND" = "0.0.0.0:8096" ]; then
        log "  ✅ Jellyfin listening on all interfaces (clients can connect)"
    elif [ "$BIND" = "127.0.0.1:8096" ]; then
        log "  ⚠️  Jellyfin bound only to localhost (external clients CANNOT connect)"
    else
        log "  Jellyfin port 8096 not found or not listening"
    fi
fi

log ""
log "============================================================"
log "REAL disconnect/reconnect test COMPLETE"
log "============================================================"