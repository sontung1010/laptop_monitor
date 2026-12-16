#!/usr/bin/env bash
# Disable middle click (button 2) on the TOUCHPAD only — external mice are unaffected.
# Covers both the bottom-middle click area and the 3-finger tap.
#
#   ./disable-touchpad-middle-click.sh            # disable now
#   ./disable-touchpad-middle-click.sh --restore  # turn middle click back on
#   ./disable-touchpad-middle-click.sh --delay 3  # wait 3s first (for autostart)
set -euo pipefail
mode=disable
[[ "${1:-}" == "--restore" ]] && mode=restore
[[ "${1:-}" == "--delay" ]] && sleep "${2:-3}"

ids=$(xinput list | grep -i touchpad | grep -o 'id=[0-9]*' | cut -d= -f2 || true)
[[ -z "$ids" ]] && { echo "No touchpad found"; exit 1; }
for id in $ids; do
    n=$(xinput get-button-map "$id" | wc -w)
    if [[ $mode == restore ]]; then map=$(seq -s' ' 1 "$n"); else
        map="1 0 3"; for ((b=4; b<=n; b++)); do map+=" $b"; done; fi
    xinput set-button-map "$id" $map
    echo "touchpad id=$id -> $map"
done
