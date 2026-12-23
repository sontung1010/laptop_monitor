#!/usr/bin/env bash
# Turn the NVIDIA HDMI output off before suspend and restore it after resume.
#
# Problem (PRIME on-demand, HDMI wired to the NVIDIA GPU): if the HDMI monitor is
# unplugged while the laptop sleeps, the NVIDIA X driver re-applies the old HDMI mode on
# resume and never resets it. The dGPU is then woken every 20-60 s; each wake stalls Xorg
# for ~1-2 s, so the cursor freezes and the touchpad loses events (Xorg log: SYN_DROPPED,
# "your system is too slow"), and the dGPU spends about half its time awake (battery).
# Replugging the monitor and unplugging it while awake, or logging out, clears it.
#
# Fix: before sleep, while Xorg is still on its VT (before nvidia-suspend.service
# switches away), turn the HDMI output off so the driver drops the mode. After resume:
# if the monitor is still there, restore its mode/position and force a second modeset
# (the same re-init as fix-external-monitor.sh, against the black-screen race);
# if it is gone, leave the output off so the dGPU can sleep.
# Windows that were on the HDMI monitor (mutter moves them to the laptop panel when the
# output goes off) are moved back with wmctrl, keeping maximized/fullscreen state.
#
# Usage:
#   sudo ./hdmi-sleep-hook.sh install     copy to /usr/local/sbin/hdmi-sleep, enable hdmi-sleep.service
#                                         (also apt-installs wmctrl if missing)
#   sudo ./hdmi-sleep-hook.sh uninstall
#   ./hdmi-sleep-hook.sh status           show the unit, saved state and recent log
# Called by the unit (root): pre | post | resume
# Log: journalctl -t hdmi-sleep
set -u

BIN=/usr/local/sbin/hdmi-sleep
UNIT=/etc/systemd/system/hdmi-sleep.service
STATE=${HDMI_SLEEP_STATE:-/run/hdmi-sleep.state}
WSTATE=${HDMI_SLEEP_WSTATE:-/run/hdmi-sleep.windows}   # windows that were on the HDMI monitor
OUT_RE='^HDMI-1-[0-9]+$'     # NVIDIA outputs in on-demand mode (GPU screen G0)

log() { logger -t hdmi-sleep -- "$*"; echo "$*"; }

# Print "DISPLAY XAUTHORITY" for each X11 GNOME session.
x_sessions() {
    local p env d a
    for p in $(pgrep -x gnome-shell); do
        env=$(tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null) || continue
        grep -qx 'XDG_SESSION_TYPE=x11' <<<"$env" || continue
        d=$(sed -n 's/^DISPLAY=//p' <<<"$env"); a=$(sed -n 's/^XAUTHORITY=//p' <<<"$env")
        [[ -n $d ]] && echo "$d ${a:-none}"
    done | sort -u
}

xr() { DISPLAY=$D XAUTHORITY=$A xrandr "$@"; }

# Windows whose centre is inside rect $1 ("WxH+X+Y"), saved as
# "id x y w h maximized fullscreen" lines to stdout. Needs wmctrl.
save_windows() {
    local W H X Y id dsk x y w h rest props max fs
    [[ $1 =~ ^([0-9]+)x([0-9]+)\+(-?[0-9]+)\+(-?[0-9]+)$ ]] || return 0
    W=${BASH_REMATCH[1]} H=${BASH_REMATCH[2]} X=${BASH_REMATCH[3]} Y=${BASH_REMATCH[4]}
    DISPLAY=$D XAUTHORITY=$A wmctrl -lG 2>/dev/null | while read -r id dsk x y w h rest; do
        (( x + w/2 >= X && x + w/2 < X + W && y + h/2 >= Y && y + h/2 < Y + H )) || continue
        props=$(DISPLAY=$D XAUTHORITY=$A xprop -id "$id" _NET_WM_WINDOW_TYPE _NET_WM_STATE 2>/dev/null)
        grep -qE '_NET_WM_WINDOW_TYPE_(DESKTOP|DOCK)' <<<"$props" && continue
        max=0; grep -q MAXIMIZED_HORZ <<<"$props" && grep -q MAXIMIZED_VERT <<<"$props" && max=1
        fs=0; grep -q _NET_WM_STATE_FULLSCREEN <<<"$props" && fs=1
        echo "$id $((x - X)) $((y - Y)) $w $h $max $fs"
    done
}

# Move saved windows back onto rect $1. Input lines: "id dx dy w h max fs" (offsets in the rect).
restore_windows() {
    local X Y id dx dy w h max fs tx ty gx gy n=0
    [[ $1 =~ ^[0-9]+x[0-9]+\+(-?[0-9]+)\+(-?[0-9]+)$ ]] || return 0
    X=${BASH_REMATCH[1]} Y=${BASH_REMATCH[2]}
    local wm=(env DISPLAY="$D" XAUTHORITY="$A" wmctrl)
    while read -r id dx dy w h max fs; do
        "${wm[@]}" -l 2>/dev/null | grep -q "^$id " || continue   # window was closed
        ((fs)) && "${wm[@]}" -ir "$id" -b remove,fullscreen
        ((max)) && "${wm[@]}" -ir "$id" -b remove,maximized_vert,maximized_horz
        tx=$((X + dx)) ty=$((Y + dy))
        "${wm[@]}" -ir "$id" -e "0,$tx,$ty,$w,$h"
        sleep 0.2
        # mutter reports positions shifted by the frame: measure the shift and correct once.
        read -r gx gy < <("${wm[@]}" -lG | awk -v i="$id" '$1==i{print $3, $4}')
        if [[ -n $gx ]] && (( gx != tx || gy != ty )); then
            "${wm[@]}" -ir "$id" -e "0,$((2*tx - gx)),$((2*ty - gy)),$w,$h"
        fi
        ((max)) && "${wm[@]}" -ir "$id" -b add,maximized_vert,maximized_horz
        ((fs)) && "${wm[@]}" -ir "$id" -b add,fullscreen
        n=$((n + 1))
    done
    echo "$n"
}

# Mode lines of output $1 in xrandr text $2.
modes_of() { awk -v o="$1" '$1==o{f=1;next} /^[^ ]/{f=0} f' <<<"$2"; }

pre() {
    rm -f "$STATE" "$WSTATE"
    local D A cur o hdr mode rate pos rot prim line rect nw
    while read -r D A; do
        cur=$(xr --current 2>/dev/null) || continue
        # Enabled outputs have a geometry: "HDMI-1-0 connected [primary] 2560x1440+1920+0 [rot] (..."
        while read -r o _; do
            [[ $o =~ $OUT_RE ]] || continue
            hdr=$(grep -E "^$o connected" <<<"$cur")
            [[ $hdr =~ \ ([0-9]+x[0-9]+)\+(-?[0-9]+)\+(-?[0-9]+)\ (left|right|inverted)?\ ?\( ]] || continue
            pos="${BASH_REMATCH[2]}x${BASH_REMATCH[3]}"; rot=${BASH_REMATCH[4]:-normal}
            rect="${BASH_REMATCH[1]}+${BASH_REMATCH[2]}+${BASH_REMATCH[3]}"
            prim=0; [[ $hdr == *" connected primary "* ]] && prim=1
            line=$(modes_of "$o" "$cur" | grep -m1 '\*')
            mode=$(awk '{print $1}' <<<"$line")
            rate=$(grep -oE '[0-9.]+\*' <<<"$line" | tr -d '*')
            [[ -n $mode ]] || continue
            echo "$D $A $o $mode ${rate:-0} $pos $rot $prim" >> "$STATE"
            # Remember the windows on this monitor before mutter moves them to the laptop panel.
            nw=0
            if command -v wmctrl >/dev/null; then
                save_windows "$rect" | sed "s|^|$o |" >> "$WSTATE"
                nw=$(grep -c "^$o " "$WSTATE" 2>/dev/null)
            fi
            if xr --output "$o" --off; then
                log "pre: $o off on $D (was $mode @ ${rate:-?} Hz at $pos, $rot, primary=$prim; $nw windows saved)"
            else
                log "pre: xrandr --off failed for $o on $D"
            fi
        done < <(grep -E '^HDMI-1-[0-9]+ connected' <<<"$cur")
    done < <(x_sessions)
    [[ -s $STATE ]] || log "pre: no NVIDIA HDMI output in use, nothing to do"
    return 0
}

post() {
    # Runs as ExecStop of the unit: hand the slow part to a separate transient unit so
    # it is not killed with this unit's cgroup and does not delay the rest of resume.
    [[ -s $STATE ]] || exit 0
    systemd-run --no-block --collect --unit="hdmi-sleep-resume-$(date +%s)" "$BIN" resume >/dev/null 2>&1 \
        || "$BIN" resume
}

x_vt_active() {
    # Xorg's VT (e.g. vt2 -> tty2) must be the active one again (nvidia-resume switches back).
    local vt
    vt=$(pgrep -a Xorg | grep -oE ' vt[0-9]+' | head -1 | grep -oE '[0-9]+')
    [[ -z $vt ]] || [[ $(cat /sys/class/tty/tty0/active 2>/dev/null) == "tty$vt" ]]
}

resume() {
    [[ -s $STATE ]] || exit 0
    local i D A o mode rate pos rot prim full hdr args n
    for i in $(seq 1 60); do x_vt_active && break; sleep 0.5; done
    sleep 3   # let GNOME react to resume first
    while read -r D A o mode rate pos rot prim; do
        # Full probe (wakes the dGPU once): is the monitor still plugged in?
        full=$(xr 2>/dev/null) || { log "resume: xrandr failed on $D, giving up"; continue; }
        hdr=$(grep -E "^$o " <<<"$full")
        if [[ $hdr != "$o connected"* ]]; then
            log "resume: $o monitor gone, leaving it off (dGPU can sleep)"
            continue
        fi
        if [[ $hdr =~ \ [0-9]+x[0-9]+\+ ]]; then
            log "resume: $o already re-enabled (by GNOME)"
        else
            args=(--output "$o" --mode "$mode" --pos "$pos" --rotate "$rot")
            [[ $rate != 0 ]] && args+=(--rate "$rate")
            ((prim)) && args+=(--primary)
            if xr "${args[@]}"; then
                log "resume: $o restored to $mode @ $rate Hz at $pos"
            elif xr --output "$o" --auto --right-of eDP; then
                log "resume: $o restore of $mode failed, enabled with --auto"
            else
                log "resume: could not enable $o"; continue
            fi
        fi
        # Second modeset at the current mode: avoids the black-screen race on the first one.
        sleep 3
        xr --output "$o" --set "PRIME Synchronization" 1 2>/dev/null \
            || xr --output "$o" --set "PRIME Synchronization" 0 2>/dev/null
        log "resume: $o re-initialised (still black? run fix-external-monitor.sh --safe)"
        if [[ -s $WSTATE ]] && command -v wmctrl >/dev/null; then
            sleep 2   # let the second modeset settle before moving windows
            hdr=$(xr --current | grep -E "^$o connected")
            if [[ $hdr =~ \ ([0-9]+x[0-9]+\+-?[0-9]+\+-?[0-9]+)\  ]]; then
                n=$(grep "^$o " "$WSTATE" | cut -d' ' -f2- | restore_windows "${BASH_REMATCH[1]}")
                log "resume: moved ${n:-0} windows back to $o"
            fi
        fi
    done < "$STATE"
    rm -f "$STATE" "$WSTATE"
}

do_install() {
    [[ $EUID -eq 0 ]] || { echo "Run with sudo." >&2; exit 1; }
    command -v xrandr >/dev/null || { echo "xrandr not found." >&2; exit 1; }
    # wmctrl moves the windows back onto the monitor after resume (optional, small package).
    command -v wmctrl >/dev/null || apt-get install -y wmctrl \
        || echo "Could not install wmctrl: windows will not be moved back after resume." >&2
    # Root runs a root-owned copy, never the user-writable repo file.
    command install -o root -g root -m 755 "$(readlink -f "$0")" "$BIN" || exit 1
    cat > "$UNIT" <<EOF
[Unit]
Description=Turn NVIDIA HDMI output off before sleep, restore after resume
# Must run while Xorg still owns its VT: nvidia-suspend.service switches VT away.
Before=sleep.target nvidia-suspend.service nvidia-hibernate.service
StopWhenUnneeded=yes

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$BIN pre
ExecStop=$BIN post
TimeoutSec=20

[Install]
WantedBy=sleep.target
EOF
    systemctl daemon-reload
    systemctl enable hdmi-sleep.service
    echo "Installed $BIN and $UNIT (enabled). Log: journalctl -t hdmi-sleep"
}

do_uninstall() {
    [[ $EUID -eq 0 ]] || { echo "Run with sudo." >&2; exit 1; }
    systemctl disable hdmi-sleep.service 2>/dev/null
    rm -f "$UNIT" "$BIN" "$STATE" "$WSTATE"
    systemctl daemon-reload
    echo "Removed hdmi-sleep.service and $BIN."
}

do_status() {
    echo "unit: $(systemctl is-enabled hdmi-sleep.service 2>/dev/null || echo not installed)"
    [[ -f $BIN ]] && { cmp -s "$BIN" "$(readlink -f "$0")" && echo "binary: up to date" || echo "binary: differs from repo, re-run install"; }
    [[ -s $STATE ]] && { echo "saved state:"; cat "$STATE"; }
    [[ -s $WSTATE ]] && { echo "saved windows:"; cat "$WSTATE"; }
    command -v wmctrl >/dev/null || echo "wmctrl: missing (windows are not moved back; install re-runs apt)"
    echo "recent log:"; journalctl -t hdmi-sleep -n 10 --no-pager 2>/dev/null | sed 's/^/  /'
}

case "${1:-}" in
    pre) pre ;;
    post) post ;;
    resume) resume ;;
    install) do_install ;;
    uninstall|--uninstall) do_uninstall ;;
    status) do_status ;;
    -h|--help|"") awk 'NR>1 && !/^#/{exit} NR>1' "$0" | sed 's/^# \{0,1\}//' ;;
    *) echo "Unknown command: $1" >&2; exit 2 ;;
esac
