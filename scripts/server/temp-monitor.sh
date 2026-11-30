#!/bin/bash
# Temperature monitoring script
# Installed to: /usr/local/bin/temp-monitor.sh
# Source: ~/dotfiles/scripts/server/temp-monitor.sh
# Install: sudo cp ~/dotfiles/scripts/server/temp-monitor.sh /usr/local/bin/temp-monitor.sh && sudo chmod +x /usr/local/bin/temp-monitor.sh
# Cron: */5 * * * * /usr/local/bin/temp-monitor.sh

THRESHOLD_CPU=75
THRESHOLD_NVME=70
THRESHOLD_HDD=55
# /tmp, not /run/user/$(id -u) — see vpn-diskcheck.sh for why (session-scoped,
# gets wiped on SSH logout, defeats the cooldown)
COOLDOWN_FILE="/tmp/temp-monitor-cooldown"
COOLDOWN_MINUTES=30
TO="alerts@wayoffcourse.ca"
HOSTNAME=$(hostname)

# Check cooldown
if [ -f "$COOLDOWN_FILE" ]; then
    last=$(cat "$COOLDOWN_FILE")
    now=$(date +%s)
    elapsed=$(( (now - last) / 60 ))
    if [ "$elapsed" -lt "$COOLDOWN_MINUTES" ]; then
        exit 0
    fi
fi

ALERTS=""
UNREADABLE=""

# CPU temp
CPU_TEMP=$(sensors | awk '/Package id 0/ {gsub(/[^0-9.]/,"",$4); print int($4)}')
if [ -z "$CPU_TEMP" ]; then
    UNREADABLE="${UNREADABLE}WARNING: CPU temp sensor unreadable\n"
elif [ "$CPU_TEMP" -gt "$THRESHOLD_CPU" ]; then
    ALERTS="${ALERTS}CPU Package: ${CPU_TEMP}°C (threshold: ${THRESHOLD_CPU}°C)\n"
fi

# NVMe temp
NVME_TEMP=$(sensors | awk '/^Composite/ {gsub(/[^0-9.]/,"",$2); print int($2)}')
if [ -z "$NVME_TEMP" ]; then
    UNREADABLE="${UNREADABLE}WARNING: NVMe temp sensor unreadable\n"
elif [ "$NVME_TEMP" -gt "$THRESHOLD_NVME" ]; then
    ALERTS="${ALERTS}NVMe: ${NVME_TEMP}°C (threshold: ${THRESHOLD_NVME}°C)\n"
fi

# HDD temps. By-id, not /dev/sdX: the USB data drive re-enumerated sdb -> sdc
# on 2026-11-30 after a USB bus dropout and a hardcoded /dev/sdb alerted
# "unreadable" every 35 min. (The internal SATA disk is the backup drive.)
SATA_BACKUP=/dev/disk/by-id/ata-WDC_WD3200LPVX-08V0TT5_WD-WX11AA4LA5XU
USB_DATA=/dev/disk/by-id/ata-WDC_WD20JDRW-11C7VS0_WD-WX52A16EFV1C
check_hdd() {  # $1=device $2=label
    local t
    t=$(sudo /usr/sbin/smartctl -A "$(readlink -f "$1")" 2>/dev/null | awk '/Temperature_Celsius/ {print int($10)}')
    if [ -z "$t" ]; then
        UNREADABLE="${UNREADABLE}WARNING: $2 temp sensor unreadable (disk missing from the bus?)\n"
    elif [ "$t" -gt "$THRESHOLD_HDD" ]; then
        ALERTS="${ALERTS}HDD ($2): ${t}°C (threshold: ${THRESHOLD_HDD}°C)\n"
    fi
}
check_hdd "$SATA_BACKUP" "internal SATA - /mnt/immich-backup"
check_hdd "$USB_DATA"    "USB - /mnt/data"

# Send alert. Subject says which kind, so a dead sensor doesn't read as heat.
if [ -n "$ALERTS" ]; then
    SUBJ="Temperature Alert"; INTRO="Temperature thresholds exceeded"
elif [ -n "$UNREADABLE" ]; then
    SUBJ="Temperature sensor unreadable"; INTRO="Temperatures OK where readable, but a sensor could not be read"
fi
if [ -n "$ALERTS$UNREADABLE" ]; then
    BODY="${ALERTS}${UNREADABLE}"
    echo -e "Subject: [${HOSTNAME}] ${SUBJ}\n\n${INTRO}:\n\n${BODY}" | \
        NTFY_PRIORITY=high NTFY_TAGS=thermometer NTFY_BODY="${INTRO} on ${HOSTNAME}:\n\n${BODY}" \
        /usr/local/bin/send-mail
    date +%s > "$COOLDOWN_FILE"
fi
