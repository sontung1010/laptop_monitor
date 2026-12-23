#!/usr/bin/env bash
# system-report.sh - collect a full hardware/firmware/driver/OS report into one text file.
#
# Usage:
#   sudo ./system-report.sh               # full report, private IDs redacted (recommended)
#   sudo ./system-report.sh --no-redact   # keep serials / MACs / UUIDs / IPs / hostname
#   ./system-report.sh                    # without sudo: works, but DMI/BIOS/dmesg/lshw parts are thinner
#
# Output: ~/system-report-<machine>-<timestamp>.md  (path printed at the end)
#         <machine> is vendor-model from DMI, e.g. asus-m6500xv (same style as machines/)

set -u
export LC_ALL=C

REDACT=1
[[ "${1:-}" == "--no-redact" ]] && REDACT=0

# Real user's home even under sudo
REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME="$(getent passwd "$REAL_USER" | cut -d: -f6)"
TS="$(date +%Y%m%d-%H%M%S)"

# Print a DMI field, or nothing if it is missing or a vendor placeholder
dmi() {
    local v
    v="$(cat "/sys/class/dmi/id/$1" 2>/dev/null)"
    shopt -s nocasematch
    [[ "$v" =~ (o\.e\.m|^system\ |^default\ string|not\ (specified|applicable|available)|^(none|invalid|unknown|n/a)) ]] && v=""
    shopt -u nocasematch
    printf '%s' "$v"
}

slug() { tr '[:upper:]' '[:lower:]' <<<"$1" | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//'; }

# Vendor-model slug for the file name. Uses the model, not the hostname, because
# the hostname is private and gets redacted from the report.
machine_name() {
    local vendor model=""
    vendor="$(slug "$(dmi sys_vendor)")"
    [[ -z "$vendor" ]] && vendor="$(slug "$(dmi board_vendor)")"
    case "$vendor" in
        asus*)              vendor=asus;   model="$(dmi board_name)" ;;       # product_name repeats the model
        lenovo*)            vendor=lenovo; model="$(dmi product_version)" ;;  # product_name is a code like 21CB...
        hp|hp-*|hewlett-*)  vendor=hp ;;
        micro-star*)        vendor=msi ;;
        *)                  vendor="${vendor%%-*}" ;;
    esac
    model="$(slug "${model:-$(dmi product_name)}")"
    [[ -z "$model" ]] && model="$(slug "$(dmi board_name)")"
    model="${model#"$vendor"-}"
    local name="${vendor}-${model}"
    name="${name#-}"; name="${name%-}"
    name="${name:0:60}"
    printf '%s' "${name:-unknown-machine}"
}

OUT="${REAL_HOME}/system-report-$(machine_name)-${TS}.md"
RAW="$(mktemp)"

IS_ROOT=0; [[ $EUID -eq 0 ]] && IS_ROOT=1

# Prefix to run a command as the desktop user (for X/Wayland/PulseAudio things) when we are root
AS_USER=()
if [[ $IS_ROOT -eq 1 && -n "${SUDO_USER:-}" ]]; then
    _uid="$(id -u "$SUDO_USER")"
    AS_USER=(sudo -u "$SUDO_USER" env DISPLAY="${DISPLAY:-:0}"
        XDG_RUNTIME_DIR="/run/user/$_uid"
        XAUTHORITY="${XAUTHORITY:-$REAL_HOME/.Xauthority}"
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$_uid/bus")
fi

section() { printf '\n\n# %s\n' "$1" >>"$RAW"; }

# run "<title>" <command...>  -- runs with timeout, captures stdout+stderr
run() {
    local title="$1"; shift
    local bin="$1"
    if [[ "$1" == "as_user" ]]; then
        shift; bin="$1"
        set -- "${AS_USER[@]}" "$@"
    fi
    if [[ "$bin" != "bash" ]] && ! command -v "$bin" >/dev/null 2>&1; then
        printf '\n## %s\n_(skipped: %s not installed)_\n' "$title" "$bin" >>"$RAW"
        return
    fi
    printf '\n## %s\n```\n$ %s\n' "$title" "$*" >>"$RAW"
    timeout 60 "$@" >>"$RAW" 2>&1
    local rc=$?
    [[ $rc -ne 0 ]] && printf '[exit code %d]\n' "$rc" >>"$RAW"
    printf '```\n' >>"$RAW"
}

# sh "<title>" "<shell snippet>"
sh() { run "$1" bash -c "$2"; }

echo ">> Collecting system report (root=$IS_ROOT, redact=$REDACT) ..."

{
    echo "# System report"
    echo
    echo "- Generated: $(date -Is)"
    echo "- Run as root: $([[ $IS_ROOT -eq 1 ]] && echo yes || echo 'no (some sections limited)')"
    echo "- Redacted: $([[ $REDACT -eq 1 ]] && echo 'yes (serials, MACs, UUIDs, IPs, hostname, username replaced)' || echo no)"
} >"$RAW"

# ---------------------------------------------------------------- summary
section "1. Quick summary"
sh "Machine" 'for f in sys_vendor product_name product_version product_family board_vendor board_name bios_vendor bios_version bios_date chassis_type; do printf "%-16s %s\n" "$f" "$(cat /sys/class/dmi/id/$f 2>/dev/null)"; done'
sh "OS / kernel" 'grep -E "^(PRETTY_NAME|VERSION_ID|VERSION_CODENAME)=" /etc/os-release; uname -srvmo; echo "uptime: $(uptime -p)"'
sh "CPU / RAM / GPU" 'lscpu | grep -E "^(Model name|CPU\(s\)|Thread|Core|Socket)"; free -h | head -2; lspci -nn | grep -Ei "vga|3d|display"'
sh "Session" 'echo "XDG_SESSION_TYPE=${XDG_SESSION_TYPE:-?} XDG_CURRENT_DESKTOP=${XDG_CURRENT_DESKTOP:-?} DESKTOP_SESSION=${DESKTOP_SESSION:-?}"; loginctl list-sessions --no-legend 2>/dev/null | while read -r s _; do loginctl show-session "$s" -p Type -p Desktop -p Remote 2>/dev/null | tr "\n" " "; echo; done'

# ---------------------------------------------------------------- OS
section "2. Operating system"
run "os-release" cat /etc/os-release
run "lsb_release" lsb_release -a
run "uname" uname -a
run "Kernel command line" cat /proc/cmdline
sh "Installed kernels" 'ls -1 /boot | grep -E "^vmlinuz" ; dpkg -l "linux-image-*" "linux-modules-*" "linux-headers-*" 2>/dev/null | awk "/^ii/{print \$2, \$3}"'
run "hostnamectl" hostnamectl
run "timedatectl" timedatectl
run "Locale" locale
run "systemd version" systemctl --version
run "Boot time" systemd-analyze
sh "Failed units" 'systemctl --failed --no-pager; systemctl --user --failed --no-pager 2>/dev/null || true'
run "Default target" systemctl get-default

# ---------------------------------------------------------------- firmware / BIOS
section "3. BIOS / UEFI / firmware"
sh "Boot mode" '[ -d /sys/firmware/efi ] && echo "UEFI (fw platform size: $(cat /sys/firmware/efi/fw_platform_size 2>/dev/null)-bit)" || echo "Legacy BIOS"'
run "Secure Boot" mokutil --sb-state
run "EFI boot entries" efibootmgr -v
sh "DMI (sysfs, no root needed)" 'cd /sys/class/dmi/id && for f in *; do [ -f "$f" ] && [ -r "$f" ] && printf "%-20s %s\n" "$f" "$(cat "$f" 2>/dev/null)"; done'
if [[ $IS_ROOT -eq 1 ]]; then
    run "dmidecode: bios" dmidecode -t bios
    run "dmidecode: system" dmidecode -t system
    run "dmidecode: baseboard" dmidecode -t baseboard
    run "dmidecode: chassis" dmidecode -t chassis
    run "dmidecode: processor" dmidecode -t processor
    run "dmidecode: memory" dmidecode -t memory
    run "dmidecode: cache/slots/ports" dmidecode -t cache -t slot -t connector
else
    printf '\n_(dmidecode skipped: needs sudo)_\n' >>"$RAW"
fi
run "fwupd devices" fwupdmgr get-devices --no-unreported-check
run "fwupd security (HSI)" fwupdmgr security --force
sh "CPU microcode" 'grep -m1 microcode /proc/cpuinfo; journalctl -k -b --no-pager 2>/dev/null | grep -i microcode | head -5'
sh "ACPI tables present" 'ls /sys/firmware/acpi/tables/ 2>/dev/null | tr "\n" " "; echo'
sh "ACPI errors this boot" 'journalctl -k -b --no-pager 2>/dev/null | grep -iE "acpi.*(error|warn|bug)" | head -40'
sh "Sleep modes" 'echo "mem_sleep: $(cat /sys/power/mem_sleep)"; echo "state: $(cat /sys/power/state)"; echo "disk: $(cat /sys/power/disk 2>/dev/null)"'

# ---------------------------------------------------------------- CPU / memory
section "4. CPU"
run "lscpu" lscpu
sh "cpuinfo (first core)" 'awk "/^$/{exit} {print}" /proc/cpuinfo'
sh "Frequency scaling" 'd=/sys/devices/system/cpu/cpu0/cpufreq; for f in scaling_driver scaling_governor energy_performance_preference scaling_min_freq scaling_max_freq cpuinfo_max_freq; do printf "%-32s %s\n" $f "$(cat $d/$f 2>/dev/null)"; done; cat /sys/devices/system/cpu/amd_pstate/status 2>/dev/null; cat /sys/devices/system/cpu/intel_pstate/status 2>/dev/null'
sh "CPU vulnerabilities" 'grep -r . /sys/devices/system/cpu/vulnerabilities/ | sed "s|.*/||"'

section "5. Memory"
run "free" free -h
run "meminfo" cat /proc/meminfo
run "swap" swapon --show
sh "zram / zswap" 'zramctl 2>/dev/null; echo "zswap enabled: $(cat /sys/module/zswap/parameters/enabled 2>/dev/null)"'
sh "VM tunables" 'sysctl vm.swappiness vm.dirty_ratio vm.dirty_background_ratio vm.overcommit_memory 2>/dev/null'

# ---------------------------------------------------------------- GPU / display
section "6. GPU / graphics / display"
run "GPU PCI devices (with driver)" bash -c 'lspci -nnk | grep -EiA4 "vga|3d|display"'
sh "DRM cards" 'for c in /sys/class/drm/card[0-9]; do echo "$c -> driver=$(basename "$(readlink -f $c/device/driver)") boot_vga=$(cat $c/device/boot_vga 2>/dev/null) pci=$(basename "$(readlink -f $c/device)")"; done'
sh "DRM connectors" 'for c in /sys/class/drm/card*-*; do printf "%-28s status=%-12s enabled=%s modes=%s\n" "$(basename $c)" "$(cat $c/status 2>/dev/null)" "$(cat $c/enabled 2>/dev/null)" "$(head -1 $c/modes 2>/dev/null)"; done'
sh "GPU runtime PM" 'for d in $(lspci -D | grep -Ei "vga|3d|display" | cut -d" " -f1); do echo "$d: control=$(cat /sys/bus/pci/devices/$d/power/control) status=$(cat /sys/bus/pci/devices/$d/power/runtime_status 2>/dev/null)"; done'
run "nvidia-smi" nvidia-smi
run "nvidia-smi -q" nvidia-smi -q
sh "NVIDIA driver/module params" 'cat /proc/driver/nvidia/version 2>/dev/null; echo; echo "modeset=$(cat /sys/module/nvidia_drm/parameters/modeset 2>/dev/null) fbdev=$(cat /sys/module/nvidia_drm/parameters/fbdev 2>/dev/null)"; cat /proc/driver/nvidia/params 2>/dev/null'
run "prime-select" prime-select query
run "glxinfo -B" as_user glxinfo -B
run "vulkaninfo --summary" as_user vulkaninfo --summary
run "xrandr --verbose (outputs)" as_user bash -c 'xrandr --verbose | grep -vE "^\s+[0-9a-f]{32}$" | grep -vE "^\s+EDID:"'
run "xrandr providers" as_user xrandr --listproviders
sh "Xorg config" 'ls -la /etc/X11/xorg.conf /etc/X11/xorg.conf.d/ /usr/share/X11/xorg.conf.d/ 2>&1; for f in /etc/X11/xorg.conf /etc/X11/xorg.conf.d/*; do [ -f "$f" ] && { echo "--- $f"; cat "$f"; }; done'
sh "Xorg log (errors/warnings)" 'f=$(ls -t $HOME/.local/share/xorg/Xorg.*.log /home/*/.local/share/xorg/Xorg.*.log /var/log/Xorg.0.log 2>/dev/null | head -1); echo "log: $f"; [ -n "$f" ] && grep -E "\((EE|WW)\)" "$f" | head -60'
sh "GDM config" 'grep -vE "^\s*(#|$)" /etc/gdm3/custom.conf 2>/dev/null'

# ---------------------------------------------------------------- buses
section "7. PCI / USB / buses"
run "lspci -nnk (all devices + drivers)" lspci -nnk
run "PCI tree" lspci -tv
if [[ $IS_ROOT -eq 1 ]]; then
    run "lspci -vv (GPU + network, link state/ASPM)" bash -c 'for d in $(lspci | grep -Ei "vga|3d|display|network|ethernet|nvme|non-volatile" | cut -d" " -f1); do lspci -vv -s $d; done'
fi
run "lsusb" lsusb
run "USB tree" lsusb -t
sh "Thunderbolt / USB4" 'boltctl list 2>/dev/null || ls /sys/bus/thunderbolt/devices 2>/dev/null || echo none'
if [[ $IS_ROOT -eq 1 ]]; then
    run "lshw (short)" lshw -short
    run "lshw (full)" lshw -sanitize
fi

# ---------------------------------------------------------------- storage
section "8. Storage"
run "lsblk" lsblk -o NAME,MAJ:MIN,SIZE,TYPE,FSTYPE,FSVER,MOUNTPOINTS,MODEL,ROTA,TRAN,SCHED,DISC-GRAN
run "df" df -hT -x tmpfs -x devtmpfs -x squashfs -x overlay
run "fstab" cat /etc/fstab
run "findmnt (real filesystems)" findmnt -t ext4,btrfs,xfs,vfat,ntfs,ntfs3,exfat,f2fs
sh "NVMe info (sysfs)" 'for n in /sys/class/nvme/nvme*; do echo "$(basename $n): model=$(cat $n/model) fw=$(cat $n/firmware_rev) state=$(cat $n/state)"; done 2>/dev/null; ls /sys/class/nvme/*/hwmon* -d 2>/dev/null'
run "nvme smart-log" nvme smart-log /dev/nvme0
run "smartctl" smartctl -a /dev/nvme0
sh "Disk I/O schedulers" 'for q in /sys/block/*/queue/scheduler; do echo "$q: $(cat $q)"; done'
sh "TRIM timer" 'systemctl status fstrim.timer --no-pager 2>&1 | head -5'

# ---------------------------------------------------------------- network
section "9. Network"
run "Network PCI/USB devices" bash -c 'lspci -nnk | grep -EiA4 "network|ethernet|wireless"; lsusb | grep -Ei "wireless|wlan|bluetooth|802.11|realtek|mediatek|intel"'
run "ip link" ip -br link
run "ip addr" ip -br addr
run "ip route" ip route
run "rfkill" rfkill list
run "nmcli general" nmcli general
run "nmcli devices" nmcli -f GENERAL.DEVICE,GENERAL.TYPE,GENERAL.DRIVER,GENERAL.DRIVER-VERSION,GENERAL.FIRMWARE-VERSION,GENERAL.STATE device show
run "iw dev" iw dev
sh "Wireless driver/firmware" 'for i in /sys/class/net/*; do n=$(basename $i); [ -e $i/device/driver ] && echo "$n: driver=$(basename "$(readlink -f $i/device/driver)") module=$(basename "$(readlink -f $i/device/driver/module 2>/dev/null)" 2>/dev/null)"; done'
sh "Bluetooth" 'bluetoothctl show 2>/dev/null | head -15; hciconfig -a 2>/dev/null | head -20'
run "DNS" resolvectl status

# ---------------------------------------------------------------- audio / input / camera
section "10. Audio / input / camera"
run "ALSA playback" aplay -l
run "ALSA capture" arecord -l
run "Sound server" as_user pactl info
sh "ALSA cards" 'cat /proc/asound/cards'
sh "Input devices" 'grep -E "^(N|H):" /proc/bus/input/devices | paste - -'
run "xinput" as_user xinput list
sh "Video devices" 'for v in /sys/class/video4linux/*; do echo "$(basename $v): $(cat $v/name)"; done 2>/dev/null || echo none'

# ---------------------------------------------------------------- power / thermal
section "11. Power / battery / thermal"
run "upower" upower -d
sh "Battery (sysfs)" 'for b in /sys/class/power_supply/*; do echo "--- $(basename $b)"; grep -vE "SERIAL" $b/uevent 2>/dev/null; done'
run "Power profile" powerprofilesctl get
sh "TLP / auto-cpufreq / thermald" 'for s in tlp auto-cpufreq thermald power-profiles-daemon tuned laptop-mode; do printf "%-22s %s\n" $s "$(systemctl is-active $s 2>/dev/null)"; done'
run "sensors" sensors
sh "Thermal zones" 'for z in /sys/class/thermal/thermal_zone*; do echo "$(basename $z) $(cat $z/type) $(( $(cat $z/temp) / 1000 ))C"; done'
sh "Platform profile / vendor ACPI" 'cat /sys/firmware/acpi/platform_profile 2>/dev/null; cat /sys/firmware/acpi/platform_profile_choices 2>/dev/null; ls /sys/devices/platform/ | grep -iE "asus|lenovo|thinkpad|dell|hp|msi|acer|ideapad|legion|wmi" '

# ---------------------------------------------------------------- drivers / modules / packages
section "12. Drivers / kernel modules / packages"
run "Loaded modules" lsmod
run "DKMS" dkms status
run "ubuntu-drivers" ubuntu-drivers devices
sh "modprobe.d config" 'for f in /etc/modprobe.d/*.conf; do echo "--- $f"; grep -vE "^\s*(#|$)" "$f"; done'
sh "modules-load.d" 'cat /etc/modules 2>/dev/null | grep -vE "^\s*(#|$)"; cat /etc/modules-load.d/*.conf 2>/dev/null | grep -vE "^\s*(#|$)"'
sh "Kernel taint" 'echo "tainted=$(cat /proc/sys/kernel/tainted)"'
sh "Key packages" 'dpkg -l 2>/dev/null | awk "/^ii/ && \$2 ~ /(nvidia|mesa|libdrm|xserver-xorg-core|xserver-xorg-video|linux-firmware|firmware|intel-microcode|amd64-microcode|libnvidia|vulkan|wayland|gnome-shell|mutter|pipewire|pulseaudio|wireplumber|network-manager|bluez|fwupd|systemd |grub|shim|tlp|thermald|power-profiles)/ {printf \"%-45s %s\n\", \$2, \$3}"'
sh "APT sources" 'grep -rhvE "^\s*(#|$)" /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null'
sh "Held packages" 'apt-mark showhold'
run "Snaps" snap list
run "Flatpaks" flatpak list
sh "GRUB defaults" 'grep -vE "^\s*(#|$)" /etc/default/grub; ls /etc/default/grub.d/ 2>/dev/null'
sh "initramfs config" 'grep -vE "^\s*(#|$)" /etc/initramfs-tools/modules 2>/dev/null'

# ---------------------------------------------------------------- logs
section "13. Logs (errors only)"
if [[ $IS_ROOT -eq 1 ]]; then
    run "dmesg (warn+ this boot)" bash -c 'dmesg -T --level=emerg,alert,crit,err,warn | tail -200'
    run "Firmware load messages" bash -c 'dmesg -T | grep -iE "firmware|fw " | tail -60'
fi
run "journal errors this boot" bash -c 'journalctl -b -p err --no-pager | tail -150'
run "journal errors previous boot" bash -c 'journalctl -b -1 -p err --no-pager | tail -100'
run "Last 10 boots" journalctl --list-boots --no-pager -n 10
sh "Previous boot ending (crash/freeze hint)" 'journalctl -b -1 --no-pager -n 40 2>/dev/null'
sh "Crash dumps" 'ls -la /var/crash/ 2>/dev/null; ls /var/lib/systemd/pstore/ 2>/dev/null'

# ---------------------------------------------------------------- redaction
if [[ $REDACT -eq 1 ]]; then
    HOST="$(hostname)"
    sed -E \
        -e 's/([Ss]erial( Number)?|SerialNumber|product_serial|board_serial|chassis_serial|ID_SERIAL[A-Z_]*|serial)([ :=]+).*/\1\3[REDACTED]/' \
        -e 's/(UUID|uuid|PARTUUID|product_uuid|Asset Tag|chassis_asset_tag|board_asset_tag)([ :=]+).*/\1\2[REDACTED]/' \
        -e 's/\b([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}\b/XX:XX:XX:XX:XX:XX/g' \
        -e 's/\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b/<uuid>/g' \
        -e 's/\b((25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])\b/<ip>/g' \
        -e 's/\b([0-9a-fA-F]{1,4}:){3,7}[0-9a-fA-F]{1,4}(\/[0-9]+)?\b/<ipv6>/g' \
        -e "s/\\b${HOST}\\b/<hostname>/g" \
        -e "s#/home/${REAL_USER}\\b#/home/<user>#g" \
        -e "s/\\b${REAL_USER}\\b/<user>/g" \
        -e 's/(SSID|ssid|Connection|connection)([ :=]+)[^ ].*/\1\2[REDACTED]/' \
        "$RAW" >"$OUT"
else
    cp "$RAW" "$OUT"
fi
rm -f "$RAW"
chown "$REAL_USER": "$OUT" 2>/dev/null

echo ">> Done: $OUT ($(wc -l <"$OUT") lines, $(du -h "$OUT" | cut -f1))"
[[ $REDACT -eq 1 ]] && echo ">> Redaction is best-effort: skim the file before sharing."
