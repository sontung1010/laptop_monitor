#!/usr/bin/env bash
# Kick external monitors on the NVIDIA ports (HDMI on this laptop) when they stay black
# right after hotplug in PRIME on-demand mode.
#
# Why: on hotplug, the first modeset on the NVIDIA output races with an AMD page flip
# ("AMDGPU(0): flip queue failed") and the screen stays black. Changing an output property
# forces the NVIDIA driver to do a second modeset, which brings the picture up.
# (Note: plain `xrandr --output X --mode ...` with the same mode is a no-op, so it doesn't help.)
set -u
outs=$(xrandr --current | awk '/^HDMI-1-[0-9]+ connected/{print $1}')
[[ -z "$outs" ]] && { echo "No external monitor connected on the NVIDIA HDMI port."; exit 1; }
for o in $outs; do
    xrandr --output "$o" --set "PRIME Synchronization" 1 2>/dev/null \
        || xrandr --output "$o" --set "PRIME Synchronization" 0
    echo "Re-initialised $o"
done
