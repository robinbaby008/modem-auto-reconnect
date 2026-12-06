# Wi-Fi Watchdog — Commands

### Kill existing instance and fresh start
```bash
pkill -f wifi_watchdog.sh
sleep 2
cd /home/robin/Works/wifi-watchdog
nohup ./wifi_watchdog.sh &
```

### Verify running
```bash
pgrep -af wifi_watchdog.sh
```
