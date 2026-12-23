#!/usr/bin/env bash
# Bring up an external monitor on the NVIDIA HDMI port when it stays black after
# hotplug in PRIME on-demand mode (AMD renders the desktop, NVIDIA only scans out HDMI).
#
# Why it goes black: xf86-video-amdgpu is a poor PRIME source for an NVIDIA output
# ("randr: falling back to unsynchronized pixmap sharing"); the first modeset on the
# NVIDIA output often races with an AMD page flip and the picture never appears.
#
# Steps, try in order:
#   (no args)        re-init: toggle "PRIME Synchronization", which forces a second
#                    modeset at the current mode. Enough for most monitors.
#   --safe           real modeset at 1920x1080 60 Hz, a mode every screen accepts.
#                    Needed e.g. for a 4K TV that stays black at 3840x2160 30 Hz.
#   --mode WxH [--rate HZ]
#                    real modeset at a mode of your choice (see --list), e.g. go back
#                    up to 2560x1440 or 3840x2160 once the picture is there.
#   --list           show the modes the monitor offers.
#
# Note: `xrandr --mode X` with the mode already in use is a no-op, it does not help.
set -u

usage() { sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; }

action=reinit mode="" rate=""
while (($#)); do
    case "$1" in
        --safe) action=mode mode=1920x1080 rate=60 ;;
        --mode) action=mode mode="${2:-}"; shift ;;
        --rate) rate="${2:-}"; shift ;;
        --list) action=list ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done
[[ $action == mode && ! $mode =~ ^[0-9]+x[0-9]+$ ]] && { echo "--mode needs WxH, e.g. 1920x1080" >&2; exit 2; }
[[ -n $rate && ! $rate =~ ^[0-9]+(\.[0-9]+)?$ ]] && { echo "--rate needs a number, e.g. 60" >&2; exit 2; }

xr=$(xrandr --current) || { echo "xrandr failed (no X11 session?)" >&2; exit 1; }
outs=$(awk '/^HDMI-1-[0-9]+ connected/{print $1}' <<<"$xr")
[[ -z "$outs" ]] && { echo "No external monitor connected on the NVIDIA HDMI port (HDMI-1-x)."; exit 1; }
primary=$(awk '/ connected primary/{print $1; exit}' <<<"$xr")
primary=${primary:-eDP}

for o in $outs; do
    # Mode lines of this output only (indented lines up to the next output header).
    modes=$(awk -v o="$o" '$1==o{f=1;next} /^[^ ]/{f=0} f' <<<"$xr")
    # Output is enabled if its header has a geometry like 1920x1080+1920+0.
    enabled=0; grep -qE "^$o connected( primary)? [0-9]+x[0-9]+\+" <<<"$xr" && enabled=1

    case $action in
    list)
        echo "$o modes (* = current, + = preferred):"
        echo "$modes"
        ;;
    reinit)
        if ((!enabled)); then
            xrandr --output "$o" --auto --right-of "$primary" && echo "Enabled $o (was off)"
            continue
        fi
        xrandr --output "$o" --set "PRIME Synchronization" 1 2>/dev/null \
            || xrandr --output "$o" --set "PRIME Synchronization" 0
        echo "Re-initialised $o at $(grep -oE '^ +[0-9]+x[0-9]+' <<<"$(grep '\*' <<<"$modes")" | tr -d ' ')"
        echo "Still black after ~5 s? Run: $0 --safe"
        ;;
    mode)
        if ! grep -qE "^ +$mode " <<<"$modes"; then
            echo "$o does not offer $mode. Available:"; echo "$modes"; exit 1
        fi
        args=(--output "$o" --mode "$mode")
        [[ -n $rate ]] && args+=(--rate "$rate")
        ((enabled)) || args+=(--right-of "$primary")
        if ! xrandr "${args[@]}"; then
            echo "xrandr refused $mode${rate:+ @ $rate Hz} on $o (rate not offered? see --list)"; exit 1
        fi
        sleep 2
        echo "$o set to $mode${rate:+ @ $rate Hz}"
        echo "Now: $(xrandr --current | grep "^$o ")"
        ;;
    esac
done
