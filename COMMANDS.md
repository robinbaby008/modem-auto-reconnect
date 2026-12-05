# Wi-Fi Watchdog — Commands

## Will it run if I close the terminal?

| Command | Survives terminal close? |
|---------|-------------------------|
| `./wifi_watchdog.sh` (foreground) | ❌ No |
| `nohup ./wifi_watchdog.sh &` (background) | ✅ Yes |

## Commands

### Kill any existing instance
```bash
pkill -f wifi_watchdog.sh
```


### Run in background (keeps running after terminal closes)
```bash
cd /home/robin/Works/wifi-watchdog
nohup ./wifi_watchdog.sh &
```

### Run in foreground (stops when terminal closes)
```bash
cd /home/robin/Works/wifi-watchdog
./wifi_watchdog.sh
```

### Kill + rerun
```bash
pkill -f wifi_watchdog.sh
sleep 2
cd /home/robin/Works/wifi-watchdog
nohup ./wifi_watchdog.sh &
```

### Verify it is running
```bash
pgrep -f wifi_watchdog.sh
```

### View logs
```bash
tail -f /home/robin/Works/wifi-watchdog/wifi_watchdog.log
```

### Test real Wi-Fi disconnect + reconnect

Actually runs `nmcli down`/`nmcli up` — your Wi-Fi WILL disconnect briefly.

```bash
cd /home/robin/Works/wifi-watchdog
./wifi_test_reconnect.sh
```

View the test result:
```bash
cat /home/robin/Works/wifi-watchdog/wifi_test_reconnect.log
```

## ⚠️ Warning

Every 1 hour your Wi-Fi will briefly disconnect (~15 seconds). Any active Jellyfin playback will interrupt during that window.
