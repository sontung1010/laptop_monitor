#!/usr/bin/env bash
# Hook mt7902-update-check into apt + a daily desktop check (run once, and again after
# moving this repo):   sudo ./install-update-check.sh
# Remove everything:   sudo ./install-update-check.sh --uninstall
#
#  - "sudo apt update"         -> full check (DKMS health + upstream repos + kernel >= 7.1)
#  - every apt install/upgrade -> DKMS health only; a new kernel without mt7902e/btusb gets it built
#  - user timer, daily         -> full check, desktop notification when something changed
set -eu
[ "$(id -u)" = 0 ] || { echo "Run it with: sudo $0 $*"; exit 1; }
DIR=$(cd "$(dirname "$0")" && pwd)
BIN=/usr/local/sbin/mt7902-update-check
HOOK=/etc/apt/apt.conf.d/99mt7902-update-check
REAL_USER=${SUDO_USER:-}
UNIT_DIR=""
if [ -n "$REAL_USER" ] && [ "$REAL_USER" != root ]; then
    UNIT_DIR="$(getent passwd "$REAL_USER" | cut -d: -f6)/.config/systemd/user"
fi
as_user_systemctl() {  # systemctl --user for the desktop user, from a root shell
    local uid; uid=$(id -u "$REAL_USER")
    sudo -u "$REAL_USER" XDG_RUNTIME_DIR="/run/user/$uid" systemctl --user "$@"
}

if [ "${1:-}" = "--uninstall" ]; then
    rm -f "$BIN" "$HOOK"
    if [ -n "$UNIT_DIR" ]; then
        as_user_systemctl disable --now mt7902-update-check.timer 2>/dev/null || true
        rm -f "$UNIT_DIR/mt7902-update-check.service" "$UNIT_DIR/mt7902-update-check.timer"
        as_user_systemctl daemon-reload 2>/dev/null || true
    fi
    echo "apt hook and daily timer removed."
    exit 0
fi

sed "s#@MT7902_DIR@#$DIR#g" "$DIR/mt7902-update-check" > "$BIN.tmp" && install -m 755 "$BIN.tmp" "$BIN" && rm -f "$BIN.tmp"
cat > "$HOOK" <<'EOF'
// Installed by laptop_monitor machines/asus-m6500xv/mt7902/install-update-check.sh
// Checks the out-of-tree MT7902 wifi driver after "apt update" and after every dpkg run.
APT::Update::Post-Invoke-Success { "if [ -x /usr/local/sbin/mt7902-update-check ]; then /usr/local/sbin/mt7902-update-check || true; fi"; };
DPkg::Post-Invoke { "if [ -x /usr/local/sbin/mt7902-update-check ]; then /usr/local/sbin/mt7902-update-check --dkms-only || true; fi"; };
EOF
apt-config dump >/dev/null || { echo "apt rejected the hook file, removing it"; rm -f "$HOOK"; exit 1; }
echo "Installed $BIN and $HOOK"

if [ -n "$UNIT_DIR" ]; then
    sudo -u "$REAL_USER" mkdir -p "$UNIT_DIR"
    sudo -u "$REAL_USER" tee "$UNIT_DIR/mt7902-update-check.service" >/dev/null <<EOF
[Unit]
Description=Check MT7902 wifi driver (DKMS health, upstream updates, kernel >= 7.1)

[Service]
Type=oneshot
ExecStart=$BIN --notify
EOF
    sudo -u "$REAL_USER" tee "$UNIT_DIR/mt7902-update-check.timer" >/dev/null <<'EOF'
[Unit]
Description=Daily MT7902 wifi driver check

[Timer]
OnBootSec=10min
OnUnitActiveSec=1d
Persistent=true

[Install]
WantedBy=timers.target
EOF
    as_user_systemctl daemon-reload
    as_user_systemctl enable --now mt7902-update-check.timer
    echo "Installed daily user timer for $REAL_USER (systemctl --user list-timers)"
else
    echo "No desktop user (run via sudo from your account) -> daily timer skipped."
fi
echo
echo "Running the full check once now:"
"$BIN" --all
