#!/usr/bin/env bash
# Install monitor.py as a systemd --user service (no sudo needed).
# Starts automatically on login, restarts if it dies. Safe to run again (e.g. after moving the repo).
# At the end it checks the hardware and prints which machine-specific fixes apply.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
UNIT_DIR="$HOME/.config/systemd/user"
mkdir -p "$UNIT_DIR" "$DIR/logs"
chmod +x "$DIR/monitor.py" "$DIR/report.py"
cat > "$UNIT_DIR/laptop-monitor.service" <<EOF
[Unit]
Description=Laptop freeze black-box monitor
After=default.target

[Service]
ExecStart=/usr/bin/python3 $DIR/monitor.py
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
EOF
systemctl --user daemon-reload
systemctl --user enable --now laptop-monitor.service
systemctl --user --no-pager status laptop-monitor.service | head -8
echo "Logs: $DIR/logs   |   After a freeze+reboot run: $DIR/report.py"

# ---------------------------------------------------------------- hardware hints
echo
echo "Hardware check (machine-specific fixes live in $DIR/machines/):"
HINTS=0
LSPCI=$(lspci -n 2>/dev/null || true); LSUSB=$(lsusb 2>/dev/null || true)
KVER=$(uname -r); KMAJ=${KVER%%.*}; KREST=${KVER#*.}; KMIN=${KREST%%.*}
if grep -q '14c3:7902' <<<"$LSPCI"; then
    if [ "$KMAJ" -lt 7 ] || { [ "$KMAJ" -eq 7 ] && [ "$KMIN" -lt 1 ]; }; then
        if [ -d /sys/module/mt7902e ]; then
            echo "  - MediaTek MT7902 wifi: driver mt7902e already loaded"
        else
            echo "  - MediaTek MT7902 wifi on kernel $KVER (< 7.1): no in-tree driver. Install with:"
            echo "      sudo $DIR/machines/asus-m6500xv/mt7902/install-mt7902.sh"
        fi
        if grep -qiE '13d3:35(79|80|94|96)' <<<"$LSUSB" && [[ "$KVER" == 6.8.* ]] &&
           [[ "$(modinfo -F version btusb 2>/dev/null)" != *mt7902* ]]; then
            echo "  - MT7902 Bluetooth on 6.8: needs the patched btusb:"
            echo "      sudo $DIR/machines/asus-m6500xv/mt7902/install-mt7902-bt.sh"
        fi
        if [ ! -x /usr/local/sbin/mt7902-update-check ]; then
            echo "  - keep MT7902 wifi/Bluetooth working across kernel updates:"
            echo "      sudo $DIR/machines/asus-m6500xv/mt7902/install-update-check.sh"
        elif ! grep -qF "$DIR/machines/asus-m6500xv/mt7902" /usr/local/sbin/mt7902-update-check; then
            echo "  - MT7902 update check points to an old repo path. Refresh it with:"
            echo "      sudo $DIR/machines/asus-m6500xv/mt7902/install-update-check.sh"
        fi
    else
        echo "  - MediaTek MT7902 wifi: kernel $KVER supports it in-tree, nothing to install"
    fi
    HINTS=1
fi
if grep -qE '^[0-9a-f:.]+ 03[0-9a-f]{2}: 10de:' <<<"$LSPCI" &&
   grep -qE '^[0-9a-f:.]+ 03[0-9a-f]{2}: 1002:' <<<"$LSPCI"; then
    echo "  - AMD iGPU + NVIDIA dGPU (hybrid). If the laptop freezes with Xorg stuck in"
    echo "    drm_atomic_helper_wait_for_fences, use 'sudo prime-select on-demand' (see docs/history.md)."
    echo "    External monitor black on an NVIDIA port: $DIR/machines/asus-m6500xv/fix-external-monitor.sh (still black: add --safe)"
    echo "    Cursor lag after unplugging HDMI during sleep: sudo $DIR/machines/asus-m6500xv/hdmi-sleep-hook.sh install"
    HINTS=1
fi
if [ "$HINTS" = 0 ]; then echo "  - nothing known for this hardware"; fi

# ---------------------------------------------------------------- desktop hints
if [ -n "${XDG_CURRENT_DESKTOP:-}" ] && command -v xdg-user-dir >/dev/null &&
   [ "$(xdg-user-dir DOCUMENTS)" != "$HOME" ]; then
    echo
    echo "Optional: remove Desktop/Documents/Music/Public/Templates from \$HOME and save"
    echo "pictures, screenshots and screen recordings to ~/Media:"
    echo "    $DIR/tidy-home-dirs.sh"
fi
