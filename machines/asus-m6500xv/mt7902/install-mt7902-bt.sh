#!/usr/bin/env bash
# Enable the Bluetooth half of the laptop's MediaTek MT7902 card (USB 13d3:3579).
#
#   sudo ./install-mt7902-bt.sh               install for all installed 6.8 kernels + load now
#   sudo ./install-mt7902-bt.sh --kernel K    (re)install for one kernel only (used by apt hook)
#   sudo ./install-mt7902-bt.sh --uninstall   remove everything it added
#
# Problem found 2026-12-16: "hci0: Opcode 0x0c03 failed: -110", bluetoothctl "No default
# controller". btusb on 6.8 does not list 13d3:3579 as MediaTek -> firmware never loaded.
# Fix: patched btusb.ko (see build-btusb-mt7902.sh) in /lib/modules/K/updates/btusb-mt7902/
# (overrides the in-tree one) + official firmware mediatek/BT_RAM_CODE_MT7902_1_1_hdr.bin
# from linux-firmware.git (sha256 4f53b5e0...dc38).
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Run it with: sudo $0 $*"; exit 1; }

DIR=$(cd "$(dirname "$0")" && pwd)
REAL_USER=${SUDO_USER:-$(logname 2>/dev/null || echo root)}
USER_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)
FW=mediatek/BT_RAM_CODE_MT7902_1_1_hdr.bin
FW_SHA=4f53b5e02fbd933172e18caf952bda410a877eaad00561781528cb4aff58dc38
FW_LOCAL="$USER_HOME/src/btusb-mt7902/fw/BT_RAM_CODE_MT7902_1_1_hdr.bin"
FW_URL="https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/$FW"
STATE=/var/lib/mt7902-bt-laptop-monitor.fw   # exists = firmware was added by this script
SUBDIR=updates/btusb-mt7902

reload_bt() {
    echo "==> Reloading btusb + restarting bluetooth service"
    systemctl stop bluetooth 2>/dev/null || true
    modprobe -r btusb 2>/dev/null || true
    sleep 1
    modprobe btusb
    sleep 3
    systemctl start bluetooth
    sleep 2
}

if [ "${1:-}" = "--uninstall" ]; then
    rm -rf /lib/modules/*/"$SUBDIR" /var/lib/mt7902-bt-skip
    for d in /lib/modules/*/; do depmod "$(basename "$d")" 2>/dev/null || true; done
    if [ -f "$STATE" ]; then rm -f "/lib/firmware/$FW" "$STATE"; echo "  removed firmware $FW"; fi
    reload_bt
    echo "Uninstalled (in-tree btusb is back; Bluetooth will not work again)."
    exit 0
fi

KERNELS=()
if [ "${1:-}" = "--kernel" ]; then
    KERNELS=("${2:?--kernel needs a version}")
else
    for d in /lib/modules/6.8.*/; do
        k=$(basename "$d"); [ -d "$d/build" ] && KERNELS+=("$k")
    done
fi

# ---- firmware -----------------------------------------------------------------
if [ -f "/lib/firmware/$FW" ] || [ -f "/lib/firmware/$FW.zst" ]; then
    echo "==> Firmware $FW already present (left untouched)"
else
    echo "==> Installing firmware $FW"
    tmp=$(mktemp)
    if [ -f "$FW_LOCAL" ]; then cp "$FW_LOCAL" "$tmp"; else curl -sSf --retry 3 -o "$tmp" "$FW_URL"; fi
    echo "$FW_SHA  $tmp" | sha256sum -c --quiet || { rm -f "$tmp"; echo "firmware checksum mismatch, abort"; exit 1; }
    install -D -m 644 "$tmp" "/lib/firmware/$FW"; rm -f "$tmp"
    touch "$STATE"
fi

# ---- module per kernel ------------------------------------------------------------
FAILED=0
SKIPDIR=/var/lib/mt7902-bt-skip          # kernels whose btmtk cannot drive MT7902 at all
mkdir -p "$SKIPDIR"
for k in "${KERNELS[@]}"; do
    echo "==> Building patched btusb for $k"
    rc=0; ko=$(sudo -u "$REAL_USER" "$DIR/build-btusb-mt7902.sh" "$k" | tail -1) || rc=$?
    if [ $rc -eq 0 ] && [ -f "$ko" ]; then
        install -D -m 644 "$ko" "/lib/modules/$k/$SUBDIR/btusb.ko"
        depmod "$k"
        rm -f "$SKIPDIR/$k"
        echo "  installed /lib/modules/$k/$SUBDIR/btusb.ko"
    elif [ $rc -eq 3 ]; then
        touch "$SKIPDIR/$k"
        echo "  skipped: kernel $k is too old for MT7902 Bluetooth (no harm, in-tree btusb stays)"
    else
        echo "  FAILED for $k (in-tree btusb stays; Bluetooth off on that kernel)"
        [ "$k" = "$(uname -r)" ] && FAILED=1
    fi
done

# ---- load now -------------------------------------------------------------------
if [ -f "/lib/modules/$(uname -r)/$SUBDIR/btusb.ko" ] && [ "${1:-}" != "--kernel" -o "${2:-}" = "$(uname -r)" ]; then
    reload_bt
    echo "==> Result"
    echo "  btusb version: $(cat /sys/module/btusb/version 2>/dev/null)"
    journalctl -k --since "-30 sec" --no-pager | grep -iE "hci0|btusb|bluetooth" | tail -8 | sed 's/^/  /' || true
    rfkill unblock bluetooth 2>/dev/null || true
    sleep 1
    timeout 5 bluetoothctl show 2>&1 | grep -E "Controller|Powered|Name:|No default" | sed 's/^/  /' || true
fi
exit $FAILED
