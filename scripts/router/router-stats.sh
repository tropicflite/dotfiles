#!/bin/sh
# Router stats + health JSON for the server (RT-AX86U Pro, Merlin, busybox ash).
#
# Deployed copy: /jffs/scripts/router-stats.sh on the router — NOT symlinked,
# the router doesn't run dotfiles. Redeploy after editing:
#   scp -P 2222 ~/dotfiles/scripts/router/router-stats.sh admin@192.168.50.1:/jffs/scripts/router-stats.sh
# (or `cat ... | ssh router 'cat > /jffs/scripts/router-stats.sh'`).
# The JSON carries this file's md5 (health.script_md5); router-health-check on
# the server compares it with the repo copy and alerts on drift.
#
# Consumers (server): router-stats-fetch.sh (every 1 min) → ~/router-stats/
# router-stats.json → Homepage widgets (bandwidth/skynet/router objects) and
# router-health-check (health object, every 5 min).
#
# health added 2026-11-29 after Skynet's stats DB sat corrupt for 26 days and
# the Entware USB (journal-less ext4) carried bitmap corruption from the
# 2026-11-03 kernel panic, both unnoticed. ext4 state comes from the
# superblock (tune2fs), not dmesg: Skynet's LOG rules flood the kernel ring
# buffer, so an ext4 message rolls out of dmesg within hours, while the
# superblock error flag persists until e2fsck clears it.

RX=$(vnstat --json 2>/dev/null | jq -r ".interfaces[0].traffic.day[0].rx // 0")
TX=$(vnstat --json 2>/dev/null | jq -r ".interfaces[0].traffic.day[0].tx // 0")
[ -z "$RX" ] && RX=0
[ -z "$TX" ] && TX=0
RX_GB=$(awk "BEGIN {printf \"%.2f\", $RX/1073741824}")
TX_GB=$(awk "BEGIN {printf \"%.2f\", $TX/1073741824}")

# Inbound packets dropped by Skynet since the rule was loaded (raw PREROUTING
# DROP counter). Was `wc -l skynet.log`, a file Skynet never writes (it logs to
# syslog) — so this read 0 from June until 2026-11-29.
SK_DROP_RULE=$(iptables -t raw -S PREROUTING 2>/dev/null | grep -c -- "--match-set Skynet-Master src -j DROP")
BLOCKS=$(iptables -t raw -vnxL PREROUTING 2>/dev/null | awk '/DROP/ && /Skynet-Master src/ {n+=$1} END {print n+0}')
BANNED=$(ipset list Skynet-Blacklist -t 2>/dev/null | awk "/Number of entries/{print \$NF}")
[ -z "$BANNED" ] && BANNED=0
RANGES=$(ipset list Skynet-BlockedRanges -t 2>/dev/null | awk "/Number of entries/{print \$NF}")
[ -z "$RANGES" ] && RANGES=0

SKDIR=/tmp/mnt/entware/skynet
# Epoch of the last successful feed (banmalware) update; 0 if unknown.
SK_FEED_EPOCH=$(awk -F'\t' '$5=="success" && $6=="feeds" {t=$2} END {print t+0}' "$SKDIR/events.log" 2>/dev/null)
[ -z "$SK_FEED_EPOCH" ] && SK_FEED_EPOCH=0
# Most recent Skynet error line still in syslog (~10-20h retention). The
# server alerts when this text changes, so a repeat of the same line is quiet.
SK_LAST_ERR=$(cat /tmp/syslog.log-1 /tmp/syslog.log 2>/dev/null | grep "Skynet: \[✘\]" | tail -1 | tr -d '"\\' | sed 's/[^ -~]//g')
# (busybox tr has no [:print:] class — it treats it as a literal char set)

# Entware USB: mount, rw, ext4 superblock state.
USB_LINE=$(grep " /tmp/mnt/entware " /proc/mounts)
USB_DEV=$(echo "$USB_LINE" | awk '{print $1}')
USB_MOUNTED=0; USB_RW=0
[ -n "$USB_LINE" ] && USB_MOUNTED=1
echo "$USB_LINE" | awk '{print $4}' | grep -q '^rw' && USB_RW=1
FS_STATE="unknown"; FS_ERR_COUNT=0
if [ -n "$USB_DEV" ]; then
  SB=$(tune2fs -l "$USB_DEV" 2>/dev/null)
  FS_STATE=$(echo "$SB" | awk -F': *' '/^Filesystem state:/ {print $2}')
  FS_ERR_COUNT=$(echo "$SB" | awk -F': *' '/^FS Error count:/ {print $2+0}')
  [ -z "$FS_STATE" ] && FS_STATE="unknown"
  [ -z "$FS_ERR_COUNT" ] && FS_ERR_COUNT=0
fi
SWAP_ON=$(grep -c "/tmp/mnt/entware/" /proc/swaps)
UPTIME_S=$(cut -d. -f1 /proc/uptime)
SCRIPT_MD5=$(md5sum "$0" 2>/dev/null | cut -d' ' -f1)

LOAD=$(cut -d" " -f1 /proc/loadavg)
MEM_TOTAL=$(awk "/MemTotal/{print \$2}" /proc/meminfo)
MEM_AVAIL=$(awk "/MemAvailable/{print \$2}" /proc/meminfo)
MEM_USED_MB=$(awk "BEGIN {printf \"%d\", ($MEM_TOTAL - $MEM_AVAIL) / 1024}")
MEM_PCT=$(awk "BEGIN {printf \"%d\", ($MEM_TOTAL - $MEM_AVAIL) * 100 / $MEM_TOTAL}")
TEMP_RAW=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null || echo 0)
TEMP_C=$(awk "BEGIN {printf \"%.1f\", $TEMP_RAW/1000}")
CLIENTS=$(( $(wl -i eth5 assoclist 2>/dev/null | wc -l) + $(wl -i eth6 assoclist 2>/dev/null | wc -l) + $(wl -i eth7 assoclist 2>/dev/null | wc -l) ))

printf '{"updated":"%s","bandwidth":{"today_rx_gb":%s,"today_tx_gb":%s},"skynet":{"block_events":%s,"banned_ips":%s,"banned_ranges":%s},"router":{"cpu_load":%s,"mem_used_mb":%s,"mem_percent":%s,"temp_c":%s,"wifi_clients":%s},"health":{"skynet_drop_rule":%s,"skynet_feed_epoch":%s,"skynet_last_error":"%s","usb_mounted":%s,"usb_rw":%s,"fs_state":"%s","fs_error_count":%s,"swap_on":%s,"uptime_s":%s,"script_md5":"%s"}}\n' \
  "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$RX_GB" "$TX_GB" "$BLOCKS" "$BANNED" "$RANGES" "$LOAD" "$MEM_USED_MB" "$MEM_PCT" "$TEMP_C" "$CLIENTS" \
  "$SK_DROP_RULE" "$SK_FEED_EPOCH" "$SK_LAST_ERR" "$USB_MOUNTED" "$USB_RW" "$FS_STATE" "$FS_ERR_COUNT" "$SWAP_ON" "$UPTIME_S" "$SCRIPT_MD5"
