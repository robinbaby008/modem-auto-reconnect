# Wi-Fi Watchdog — Documentation

Real Wi-Fi disconnect + reconnect watchdog that runs on a schedule, verifies the connection after each reconnect, and logs every step. Useful when clients cannot reach Jellyfin (port 8096) after a Wi-Fi drop.

---

## Repository layout

| File | Purpose |
|------|---------|
| `wifi_watchdog.sh` | Wrapper loop — runs `wifi_test_reconnect.sh` every 60 minutes, logs pass/fail, kills old instances, restores D-Bus session for background `nmcli`. |
| `wifi_test_reconnect.sh` | The real reconnect script — actually runs `nmcli connection down` / `nmcli connection up`, waits, then verifies interface state, IP, gateway ping, and Jellyfin bind. |
| `wifi_watchdog_demo.sh` | Safe demo — simulates the same log output **without** disconnecting Wi-Fi. Good for testing log formatting. |
| `wifi_watchdog.service` | systemd user service unit (optional). |
| `wifi_watchdog.pid` | PID file used to ensure only one watchdog instance runs at a time. |
| `wifi_watchdog.log` | Main watchdog cycle log (start / OK / FAILED / sleeping). |
| `wifi_test_reconnect.log` | Detailed per-cycle log (disconnect / reconnect / verify output). |
| `wifi_watchdog_demo.log` | Demo run log. |
| `nohup.out` | Captured stdout/stderr when started with `nohup`. |
| `COMMANDS.md` | Quick start / restart commands. |

---

## What the watchdog does (high level)

1. **Every 60 minutes** (`INTERVAL=3600` in `wifi_watchdog.sh`), it launches `wifi_test_reconnect.sh`.
2. `wifi_test_reconnect.sh` **really disconnects** the Wi-Fi connection (`nmcli connection down 'Auto KeralaVision'`), waits 5 seconds, then **really reconnects** (`nmcli connection up`), waits 10 seconds to stabilize.
3. After reconnect it **verifies**:
   - Interface operstate is `up`
   - IPv4 address is assigned (expected `192.168.1.23`)
   - Wi-Fi power save is off (disables it if on)
   - Gateway `192.168.1.1` is reachable via `ping -c 1 -W 5`
   - Jellyfin is listening on `0.0.0.0:8096` (checked via `ss -tln`)
4. It logs **every step** with timestamps to `wifi_test_reconnect.log`.
5. The wrapper logs `Reconnect cycle completed OK` or `Reconnect cycle FAILED (exit code N)` to `wifi_watchdog.log`, then sleeps until the next cycle.

---

## Why this exists

The original problem: **clients cannot access Jellyfin** after a Wi-Fi drop/reconnect. The interface may come back up and the gateway may be pingable, but Jellyfin might not be bound to `0.0.0.0:8096` (external clients can't connect), or the connection may not have fully stabilized. This watchdog forces a real disconnect/reconnect cycle on a schedule and verifies Jellyfin is actually reachable on all interfaces afterward.

---

## What happens during a reconnection — step by step

The script `wifi_test_reconnect.sh` runs three steps:

### Step 1 — Show state before disconnect

Logs the current interface state, IP address, and Wi-Fi power save:

```
[2026-12-11 09:40:25] BEFORE disconnect:
[2026-12-11 09:40:25]   Interface state: up
[2026-12-11 09:40:25]   IP address: 192.168.1.23
[2026-12-11 09:40:25]   Wi-Fi power save: off
```

### Step 2 — Disconnect Wi-Fi

Runs `nmcli connection down 'Auto KeralaVision'`. If it fails (e.g. connection not already active), the script logs `ERROR: Failed to disconnect Wi-Fi` and exits with code 1.

```
[2026-12-11 09:40:25] STEP 1: Disconnecting Wi-Fi...
[2026-12-11 09:40:25] Running: nmcli connection down 'Auto KeralaVision'
Connection 'Auto KeralaVision' successfully deactivated (D-Bus active path: /org/freedesktop/NetworkManager/ActiveConnection/53)
[2026-12-11 09:40:25] Waiting 5 seconds before reconnect...
[2026-12-11 09:40:30] AFTER disconnect:
[2026-12-11 09:40:30]   Interface state: dormant
[2026-12-11 09:40:30]   IP address: N/A
```

### Step 3 — Reconnect Wi-Fi

Runs `nmcli connection up 'Auto KeralaVision'`. If it fails, the script logs `ERROR: Failed to reconnect Wi-Fi` and exits with code 1.

```
[2026-12-11 09:40:30] STEP 2: Reconnecting Wi-Fi...
[2026-12-11 09:40:30] Running: nmcli connection up 'Auto KeralaVision'
Connection successfully activated (D-Bus active path: /org/freedesktop/NetworkManager/ActiveConnection/55)
[2026-12-11 09:40:30] Waiting 10 seconds for connection to stabilize...
```

### Step 4 — Verify connection

Waits 10 seconds, then checks:

| Check | Command / source | Success condition |
|-------|-----------------|-------------------|
| Interface state | `cat /sys/class/net/wlp2s0/operstate` | `up` |
| IP address | `ip -4 addr show wlp2s0` | Expected `192.168.1.23` |
| Power save | `iw dev wlp2s0 get power_save` | `off` (auto-disables if `on`) |
| Gateway reachable | `ping -c 1 -W 5 192.168.1.1` | `time=<N> ms` present |
| Jellyfin listening | `ss -tln \| grep 8096` | `0.0.0.0:8096` (external clients can connect) |

Example successful verification output:

```
[2026-12-11 09:40:41] STEP 3: Verifying connection...
[2026-12-11 09:40:41]   Interface state: up
[2026-12-11 09:40:41]   IP address: 192.168.1.23
[2026-12-11 09:40:41]   Wi-Fi power save: off
[2026-12-11 09:40:41] Pinging gateway 192.168.1.1...
[2026-12-11 09:40:41]   Gateway reachable: time=4.84 ms
[2026-12-11 09:40:41] Checking Jellyfin on 0.0.0.0:8096...
[2026-12-11 09:40:41]   Jellyfin bind address: 0.0.0.0:8096
[2026-12-11 09:40:41]   ✅ Jellyfin listening on all interfaces (clients can connect)
[2026-12-11 09:40:41]
[2026-12-11 09:40:41] ============================================================
[2026-12-11 09:40:41] REAL disconnect/reconnect test COMPLETE
[2026-12-11 09:40:41] ============================================================
```

---

## Decoding the key status line

When you see this in the log:

```
Interface: up, IP: 192.168.1.23, Gateway reachable (4.84 ms), Jellyfin: ✅ listening on 0.0.0.0:8096
```

it means:

| Field | Meaning |
|-------|---------|
| `Interface: up` | The Wi-Fi interface (`wlp2s0`) is carrier-up / operational after reconnect. |
| `IP: 192.168.1.23` | The laptop received its expected static IP on the wireless interface. |
| `Gateway reachable (4.84 ms)` | `ping -c 1 -W 5 192.168.1.1` succeeded with a 4.84 ms round trip — the local network / router is reachable. |
| `Jellyfin: ✅ listening on 0.0.0.0:8096` | `ss -tln` shows Jellyfin bound to `0.0.0.0:8096`, meaning **external clients on the LAN can connect**. If it were `127.0.0.1:8096`, only localhost could reach it. |

> **Note:** Even when all four fields look good, if your clients still cannot reach Jellyfin, the issue may be outside this script's scope (e.g., Jellyfin process itself not responding to HTTP, firewall rules, client subnet, or the Jellyfin service being hung despite the port being bound). The script only verifies the port is bound on `0.0.0.0`, not that the Jellyfin application is actually serving requests.

---

## What gets logged where

### `wifi_test_reconnect.log` (detailed, per cycle)

Every reconnection cycle writes a full block like this:

```
[2026-12-11 09:40:25] ============================================================
[2026-12-11 09:40:25] REAL Wi-Fi disconnect/reconnect test starting...
[2026-12-11 09:40:25] Interface: wlp2s0 | Connection: Auto KeralaVision | Gateway: 192.168.1.1
...
[2026-12-11 09:40:41] REAL disconnect/reconnect test COMPLETE
[2026-12-11 09:40:41] ============================================================
```

### `wifi_watchdog.log` (wrapper cycle summary)

One line per hour:

```
[2026-12-11 09:40:25] === Starting reconnect cycle ===
[2026-12-11 09:40:41] === Reconnect cycle completed OK ===
[2026-12-11 09:40:41] Sleeping 3600 seconds before next cycle...
```

If the disconnect or reconnect step fails:

```
[2026-12-11 00:38:50] === Starting reconnect cycle ===
[2026-12-11 00:38:50] === Reconnect cycle FAILED (exit code 1) ===
[2026-12-11 00:38:50] Sleeping 3600 seconds before next cycle...
```

---

## Real example from today (2026-12-11)

The watchdog runs hourly. Here are today's cycles (from `wifi_test_reconnect.log`):

| Cycle started | Disconnect | Reconnect | Verified | Gateway RTT | Jellyfin | Result |
|--------------|-----------|-----------|----------|-------------|----------|--------|
| 00:38:50 | failed (not active) | — | — | — | — | FAILED |
| 01:38:50 | failed (not active) | — | — | — | — | FAILED |
| 02:38:51 | failed (not active) | — | — | — | — | FAILED |
| 03:38:51 | 03:38:51 | 03:38:56 | 03:39:06 | 6.21 ms | ✅ 0.0.0.0:8096 | OK |
| 04:39:06 | 04:39:06 | 04:39:11 | 04:39:22 | 4.69 ms | ✅ 0.0.0.0:8096 | OK |
| 05:39:22 | 05:39:22 | 05:39:27 | 05:39:37 | 4.81 ms | ✅ 0.0.0.0:8096 | OK |
| 06:39:38 | 06:39:38 | 06:39:43 | 06:39:53 | 115 ms | ✅ 0.0.0.0:8096 | OK |
| 07:39:53 | 07:39:54 | 07:39:59 | 07:40:09 | 169 ms | ✅ 0.0.0.0:8096 | OK |
| 08:40:09 | 08:40:09 | 08:40:14 | 08:40:25 | 45.7 ms | ✅ 0.0.0.0:8096 | OK |
| 09:40:25 | 09:40:25 | 09:40:30 | 09:40:41 | 4.84 ms | ✅ 0.0.0.0:8096 | OK |

**Last completed reconnection: 2026-12-11 09:40:41** — Interface up, IP 192.168.1.23, gateway reachable in 4.84 ms, Jellyfin listening on `0.0.0.0:8096`.

---

## How to run / manage

See `COMMANDS.md`:

```bash
# Kill existing instance and fresh start
pkill -f wifi_watchdog.sh
sleep 2
cd /home/robin/Works/wifi-watchdog
nohup ./wifi_watchdog.sh &

# Verify running
pgrep -af wifi_watchdog.sh
```

---

## Important notes

- **Real disconnect:** `wifi_test_reconnect.sh` actually drops your Wi-Fi for ~15 seconds each cycle. Do not run it while depending on an uninterrupted connection.
- **No skip logic:** The watchdog runs the reconnect cycle unconditionally every hour. It does **not** check whether Wi-Fi is already down before attempting. If the connection is not active, `nmcli down` fails and the cycle is aborted (exit code 1) without reconnecting.
- **D-Bus session:** When run under `nohup`/`systemd`, `nmcli` can fail with "Not authorized to control networking". `wifi_watchdog.sh` includes `restore_dbus_session()` to re-attach the user's D-Bus bus address so `nmcli` works from the background.
- **Jellyfin check:** The script verifies the port is bound (`ss -tln`) but does **not** perform an HTTP request to Jellyfin. A bound port does not guarantee the application is serving requests.
