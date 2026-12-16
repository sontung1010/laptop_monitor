#!/usr/bin/env bash
# Install the out-of-tree MT7902 driver (module mt7902e) for the laptop's INTERNAL wifi card.
# Only for kernels < 7.1 (7.1+ supports MT7902 in-tree).
#
#   sudo ./install-mt7902.sh              install + load now
#   sudo ./install-mt7902.sh --uninstall  remove everything it added
#
# Source: github.com/PyBack-end/mt7902-linux-driver, pinned to commit 551f05c (2026-11-20),
# reviewed 2026-12-16: mainline mt76 + MediaTek's MT7902 patches (the same code that went
# into Linux 7.1), built as one self-contained module, no network access.
# If the source is not in ~/src/mt7902/ yet, this script clones it and applies
# mt7902-6.8-fixes.patch (next to this script), which fixes two bugs on kernels < 6.15:
#  - mt76_vif_phy() returned NULL, so every association failed with
#    "failed to insert STA entry for the AP (error -22)"
#  - unloading the module oopsed in free_netdev (init_dummy_netdev on 6.8)
#
# What it does:
#  1. copies the 2 MT7902 firmware files to /lib/firmware/mediatek (never overwrites)
#  2. registers the driver with DKMS, so it is rebuilt automatically on kernel updates
#  3. loads the driver and shows whether the internal card came up
set -eu
[ "$(id -u)" = 0 ] || { echo "Run it with: sudo $0 $*"; exit 1; }

DIR=$(cd "$(dirname "$0")" && pwd)
REAL_USER=${SUDO_USER:-$(logname 2>/dev/null || echo root)}
USER_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)
SRC="$USER_HOME/src/mt7902/PyBack-end_mt7902-linux-driver"
REPO_URL=https://github.com/PyBack-end/mt7902-linux-driver
REPO_COMMIT=551f05c66184d7de9d321e7e33015531e4c5adc3
PATCH="$DIR/mt7902-6.8-fixes.patch"
NAME=mt7902e
VER=20261120
FWDIR=/lib/firmware/mediatek
FWFILES="WIFI_MT7902_patch_mcu_1_1_hdr.bin WIFI_RAM_CODE_MT7902_1.bin"
STATE=/var/lib/mt7902e-laptop-monitor.fw   # firmware files this script added

if [ "${1:-}" = "--uninstall" ]; then
    echo "==> Unloading $NAME"
    modprobe -r "$NAME" 2>/dev/null || true
    echo "==> Removing from DKMS"
    dkms remove "$NAME/$VER" --all 2>/dev/null || true
    rm -rf "/usr/src/$NAME-$VER"
    if [ -f "$STATE" ]; then
        while read -r f; do [ -n "$f" ] && rm -f "$FWDIR/$f" && echo "  removed firmware $f"; done < "$STATE"
        rm -f "$STATE"
    fi
    depmod -a
    echo "MT7902 driver removed (internal wifi will not work on this kernel until reinstalled)."
    exit 0
fi

# ---------------------------------------------------------------- preflight
KVER=$(uname -r)
major=${KVER%%.*}; rest=${KVER#*.}; minor=${rest%%.*}
if [ "$major" -gt 7 ] || { [ "$major" -eq 7 ] && [ "$minor" -ge 1 ]; }; then
    echo "Kernel $KVER already supports MT7902 (in-tree mt7921e). Nothing to do."; exit 1
fi
lspci -n | grep -q '14c3:7902' || { echo "No MT7902 (14c3:7902) PCI device found."; exit 1; }
command -v git >/dev/null || { echo "git is not installed (sudo apt install git)."; exit 1; }
command -v dkms >/dev/null || { echo "dkms is not installed (sudo apt install dkms)."; exit 1; }
[ -d "/lib/modules/$KVER/build" ] || { echo "Kernel headers for $KVER missing (sudo apt install linux-headers-$KVER)."; exit 1; }

echo "==> 0/3 Driver source"
as_user() { sudo -u "$REAL_USER" "$@"; }
if [ ! -d "$SRC/.git" ]; then
    echo "  cloning $REPO_URL into $SRC"
    as_user mkdir -p "$(dirname "$SRC")"
    as_user git clone -q "$REPO_URL" "$SRC"
fi
if [ "$(as_user git -C "$SRC" rev-parse HEAD)" != "$REPO_COMMIT" ]; then
    as_user git -C "$SRC" diff --quiet || { echo "  $SRC has local edits and is not at the pinned commit; fix by hand."; exit 1; }
    as_user git -C "$SRC" fetch -q origin
    as_user git -C "$SRC" checkout -q "$REPO_COMMIT"
fi
if as_user git -C "$SRC" apply --reverse --check "$PATCH" 2>/dev/null; then
    echo "  6.8 fixes already applied"
else
    as_user git -C "$SRC" apply "$PATCH" || { echo "  could not apply $PATCH"; exit 1; }
    echo "  applied $(basename "$PATCH")"
fi
[ -f "$SRC/dkms.conf" ] || { echo "Driver source not found: $SRC"; exit 1; }

echo "==> 1/3 Firmware"
mkdir -p "$FWDIR"
for f in $FWFILES; do
    if ls "$FWDIR/$f"* >/dev/null 2>&1; then
        echo "  $f already present, keeping it"
    else
        install -m 644 "$SRC/firmware/$f" "$FWDIR/$f"
        echo "$f" >> "$STATE"
        echo "  installed $f"
    fi
done

echo "==> 2/3 DKMS (build takes ~30 s)"
dkms remove "$NAME/$VER" --all >/dev/null 2>&1 || true
rm -rf "/usr/src/$NAME-$VER"
mkdir -p "/usr/src/$NAME-$VER"
cp -a "$SRC/Makefile" "$SRC/dkms.conf" "$SRC/src" "$SRC/tools" "/usr/src/$NAME-$VER/"
find "/usr/src/$NAME-$VER" \( -name '*.o' -o -name '*.ko' -o -name '*.mod' -o -name '*.mod.c' \
    -o -name '.*.cmd' -o -name 'modules.order' -o -name 'Module.symvers' \) -delete
sed -i "s/^PACKAGE_VERSION=.*/PACKAGE_VERSION=\"$VER\"/" "/usr/src/$NAME-$VER/dkms.conf"
dkms add "$NAME/$VER"
dkms build "$NAME/$VER" -k "$KVER"
dkms install "$NAME/$VER" -k "$KVER"

echo "==> 3/3 Loading $NAME"
if [ -d "/sys/module/$NAME" ]; then
    # An older build is loaded. Builds before the 2026-12-16 dma.c fix oops on unload,
    # so never unload it here: the new build is loaded automatically at the next boot.
    echo
    echo "An older $NAME is still loaded (state: $(cat /sys/module/$NAME/initstate 2>/dev/null))."
    echo "The new driver is installed. REBOOT now to start using it: sudo reboot"
    exit 0
fi
modprobe "$NAME"
sleep 10
echo
echo "Kernel messages:"
dmesg | grep -iE 'mt7902|mt7921|14c3' | tail -12 | sed 's/^/  /'
echo
IF=""
for n in /sys/class/net/*; do
    [ -d "$n/wireless" ] || continue
    [ "$(readlink -f "$n/device/driver" 2>/dev/null | xargs -r basename)" = "$NAME" ] && IF=$(basename "$n")
done
if [ -n "$IF" ]; then
    echo "SUCCESS: internal wifi card is up as $IF"
    nmcli -f DEVICE,TYPE,STATE,CONNECTION dev | sed 's/^/  /'
    echo
    echo "NetworkManager will now use the internal card. Tell Claude \"check wifi\"."
else
    echo "The driver loaded but no wifi interface appeared yet. Tell Claude \"check wifi\"."
    echo "To undo: sudo $0 --uninstall"
fi
