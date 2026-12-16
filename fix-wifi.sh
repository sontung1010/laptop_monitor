#!/usr/bin/env bash
# fix-wifi.sh - run this when wifi stops working. Diagnoses, tries a safe repair, keeps a log.
# Works with any wifi card managed by NetworkManager; no root needed.
#
#   ./fix-wifi.sh          diagnose + repair
#   ./fix-wifi.sh --check  diagnose only, change nothing
#
# Each run is logged to <this repo>/logs/wifi-incidents/<time>.log
# (open Claude later and say "check wifi" to analyse it).

set -u
CHECK_ONLY=0
[ "${1:-}" = "--check" ] && CHECK_ONLY=1

DIR=$(cd "$(dirname "$0")" && pwd)
LOGDIR="$DIR/logs/wifi-incidents"
mkdir -p "$LOGDIR"
LOG="$LOGDIR/$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

G=$'\e[32m'; R=$'\e[31m'; Y=$'\e[33m'; B=$'\e[1m'; N=$'\e[0m'
say()  { echo "${B}==> $*${N}"; }
ok()   { echo "${G}  OK   $*${N}"; }
bad()  { echo "${R}  FAIL $*${N}"; }
warn() { echo "${Y}  !!   $*${N}"; }

# First wifi interface: prefer one NetworkManager reports as connected
wifi_if() {
    local n best=""
    for n in /sys/class/net/*; do
        [ -d "$n/wireless" ] || continue
        n=$(basename "$n"); [ -z "$best" ] && best=$n
        [ "$(nmcli -g GENERAL.STATE dev show "$n" 2>/dev/null | cut -d' ' -f1)" = 100 ] && { echo "$n"; return; }
    done
    echo "$best"
}
IF=$(wifi_if)
DRV=$([ -n "$IF" ] && basename "$(readlink -f "/sys/class/net/$IF/device/driver" 2>/dev/null)")
SINCE_START=$(date '+%Y-%m-%d %H:%M:%S')

wifi_gw() { [ -n "$IF" ] && nmcli -g IP4.GATEWAY dev show "$IF" 2>/dev/null | head -1; }
ping_ms() {  # ping_ms <host> [iface] -> prints ms, or nothing if no reply
    local extra=(); [ -n "${2:-}" ] && extra=(-I "$2")
    ping -n -c 1 -W 2 "${extra[@]}" "$1" 2>/dev/null | sed -n 's/.*time=\([0-9.]*\).*/\1/p'
}

# ------------------------------------------------------------------ diagnose
diagnose() {
    STATE=""
    say "Checking at $(date '+%H:%M:%S')"
    if [ -z "$IF" ]; then
        bad "No wifi device found (driver not loaded, card disabled in BIOS, or hard-blocked)."
        rfkill list 2>/dev/null | sed 's/^/  /'
        lspci -nnk 2>/dev/null | grep -iA3 'network controller' | sed 's/^/  /'
        STATE=NO_DEVICE; return
    fi
    local dev_state con radio
    dev_state=$(nmcli -g GENERAL.STATE dev show "$IF" 2>/dev/null)
    con=$(nmcli -g GENERAL.CONNECTION dev show "$IF" 2>/dev/null)
    radio=$(nmcli radio wifi)
    echo "  wifi: $IF (driver ${DRV:-?}) | radio=$radio | state=$dev_state | network=${con:--}"
    grep "$IF" /proc/net/wireless | awk '{printf "  link quality=%s  signal=%s\n",$3,$4}'
    echo "  default route: $(ip route show default | head -2 | tr '\n' ' ')"

    local stuck
    stuck=$(journalctl -u wpa_supplicant --since "-2 min" --no-pager 2>/dev/null \
            | grep -cE 'Reject scan trigger|Failed to initiate AP scan')
    [ "$stuck" -gt 0 ] && warn "Wifi scan is stuck: $stuck times in the last 2 min (driver/card fault)"

    if [ "$radio" != "enabled" ]; then bad "Wifi is turned OFF (radio disabled)"; STATE=RADIO_OFF; return; fi
    case "$dev_state" in
        100*) ;;  # connected
        *) bad "Wifi is not connected to any network"; STATE=NOT_CONNECTED; [ "$stuck" -gt 0 ] && STATE=SCAN_STUCK; return ;;
    esac

    local gw gwms inms dns
    gw=$(wifi_gw)
    gwms=$([ -n "$gw" ] && ping_ms "$gw" "$IF")
    inms=$(ping_ms 1.1.1.1 "$IF")
    dns=$(timeout 4 getent hosts google.com >/dev/null 2>&1 && echo yes || echo no)
    [ -n "$gwms" ] && ok "Router $gw replies over wifi: ${gwms} ms" || bad "Router ${gw:-?} does NOT reply over wifi"
    [ -n "$inms" ] && ok "Internet 1.1.1.1 over wifi: ${inms} ms" || bad "Internet 1.1.1.1 does NOT reply over wifi"
    [ "$dns" = yes ] && ok "DNS resolves google.com" || bad "DNS cannot resolve names"

    if   [ -z "$gwms" ] && [ -z "$inms" ]; then STATE=LINK_DEAD
    elif [ -z "$inms" ];                  then STATE=ISP_DOWN
    elif [ "$dns" = no ];                  then STATE=DNS_DOWN
    else STATE=OK; fi
}

# wait up to $1 seconds for wifi to reach the Internet
wait_online() {
    local i gw
    for ((i = 0; i < $1; i += 3)); do
        sleep 3
        gw=$(wifi_gw)
        if [ -n "$gw" ] && [ -n "$(ping_ms "$gw" "$IF")" ] && [ -n "$(ping_ms 1.1.1.1 "$IF")" ]; then
            ok "Wifi is back online after ~$((i + 3))s ($(nmcli -g GENERAL.CONNECTION dev show "$IF"))"
            return 0
        fi
    done
    return 1
}

# Saved wifi connection (autoconnect=yes) that is in range, highest autoconnect-priority first.
best_saved_in_range() {
    local vis name ssid
    vis=$(nmcli -t -f SSID dev wifi list ifname "$IF" --rescan no 2>/dev/null)
    [ -z "$vis" ] && return 1
    while IFS= read -r name; do
        ssid=$(nmcli -g 802-11-wireless.ssid con show "$name" 2>/dev/null)
        [ -n "$ssid" ] && printf '%s\n' "$vis" | grep -Fxq -- "$ssid" && { echo "$name"; return 0; }
    done < <(nmcli -t -f AUTOCONNECT-PRIORITY,NAME,TYPE,AUTOCONNECT con show 2>/dev/null |
             awk -F: '$3=="802-11-wireless" && $4=="yes" {print $1":"$2}' | sort -t: -k1,1nr | cut -d: -f2)
    return 1
}

# "nmcli dev connect" right after a radio toggle fails ("A 'wireless' setting is required if
# no AP path was given") because there are no scan results yet, so wait for a saved network
# to show up, then "con up" it. "con up" also clears NetworkManager's "no-secrets" block.
nm_connect() {
    local name="" i
    for i in 1 2 3 4 5 6 7 8; do
        name=$(best_saved_in_range) && break
        nmcli dev wifi rescan ifname "$IF" >/dev/null 2>&1
        sleep 4
    done
    if [ -n "$name" ]; then
        echo "  connecting to saved network '$name'"
        nmcli -w 45 con up id "$name" ifname "$IF" >/dev/null 2>&1 || warn "could not connect to '$name' yet"
    else
        warn "no saved network visible in the scan after 30s"
        nmcli -w 45 dev connect "$IF" >/dev/null 2>&1
    fi
}

save_evidence() {
    {
        echo; echo "----- evidence: NetworkManager/wpa_supplicant, last 15 min -----"
        journalctl -u NetworkManager -u wpa_supplicant --since "-15 min" --no-pager 2>/dev/null \
            | grep -vE 'dhcp6|DSCP' | tail -80
        echo "----- kernel (wifi), last 15 min -----"
        journalctl -k --since "-15 min" --no-pager 2>/dev/null \
            | grep -iE "${DRV:-wlan}|${IF:-wl}|cfg80211|mac80211|iwlwifi|mt7|ath1|rtw|firmware|error" \
            | grep -v 'Modules linked' | tail -40
        echo "----- nmcli -----"; nmcli -f DEVICE,TYPE,STATE,CONNECTION dev
        nmcli -f IN-USE,SSID,BSSID,CHAN,SIGNAL dev wifi list --rescan no 2>/dev/null | head -12
    } >> "$LOG" 2>&1
}

# ------------------------------------------------------------------ main
echo "${B}### fix-wifi.sh - $(date) ###${N}"
diagnose
save_evidence

if [ "$STATE" = OK ]; then
    echo; ok "${B}Wifi is working normally.${N}"
    echo "  If websites still fail: try another browser / turn off VPN. Log: $LOG"
    exit 0
fi
if [ "$CHECK_ONLY" = 1 ]; then echo; warn "--check mode: nothing changed. State: $STATE. Log: $LOG"; exit 1; fi

case "$STATE" in
    ISP_DOWN)
        echo; warn "${B}The laptop can reach the router, but the router cannot reach the Internet.${N}"
        echo "  -> Router/ISP problem, NOT the laptop. Restart the router (unplug power for 10s)."
        echo "  Check: does your phone on the same wifi have Internet?"
        exit 2 ;;
    DNS_DOWN)
        say "Internet works but DNS is broken -> flushing DNS cache"
        resolvectl flush-caches 2>/dev/null
        sleep 2
        timeout 4 getent hosts google.com >/dev/null && { ok "DNS works again."; exit 0; }
        warn "DNS still failing. Probably the router. Try restarting the router."; exit 2 ;;
    NO_DEVICE)
        echo; warn "${B}No wifi card visible. Check rfkill above (airplane mode / hard block), then reboot.${N}"
        exit 3 ;;
esac

# LINK_DEAD / NOT_CONNECTED / SCAN_STUCK / RADIO_OFF
say "Repair: turn wifi off/on and reconnect"
nmcli radio wifi off; sleep 3; nmcli radio wifi on; sleep 5
nm_connect
journalctl -u NetworkManager --since "-1 min" --no-pager 2>/dev/null | grep -q 'no-secrets' &&
    warn "NetworkManager logged 'no-secrets': usually NOT a wrong password, the card timed out while associating."
REPAIRED=0
wait_online 30 && REPAIRED=1

{
    echo; echo "----- after repair -----"
    journalctl -u NetworkManager -u wpa_supplicant -k --since "$SINCE_START" --no-pager 2>/dev/null \
        | grep -vE 'dhcp6|DSCP|Modules linked' | tail -60
} >> "$LOG" 2>&1

echo
if [ "$REPAIRED" = 0 ]; then
    bad "${B}Could not repair automatically.${N}"
    echo "  1. Reboot. Do not reload the wifi driver by hand (out-of-tree drivers such as"
    echo "     mt7902e can crash the kernel when unloaded)."
    echo "  2. Meanwhile: use ethernet, or connect your phone by USB cable and turn on 'USB tethering'."
    echo "  Log: $LOG"
    exit 4
fi
ok "${B}Repaired.${N} Log: $LOG"
echo "  When convenient, open Claude and say \"check wifi\" to analyse the cause."
