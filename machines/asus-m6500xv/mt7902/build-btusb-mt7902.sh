#!/usr/bin/env bash
# build-btusb-mt7902.sh - build a btusb.ko that knows the MT7902 Bluetooth half (USB 13d3:3579).
#
#   ./build-btusb-mt7902.sh [KERNEL]        default KERNEL = running kernel; no root needed
#
# Why: on Ubuntu 6.8 kernels btmtk already supports chip 0x7902, but btusb's quirks table
# lacks the USB ID, so the chip is driven as a generic HCI device, its firmware is never
# loaded and init dies with "hci0: Opcode 0x0c03 failed: -110". Upstream fixed this in ~7.1.
#
# How (safe by construction):
#  1. fetch vanilla v6.8 drivers/bluetooth files (kernel.org) + the Ubuntu source diff of
#     exactly that kernel's package version (Launchpad), apply the diff
#  2. build it UNMODIFIED and require srcversion == the installed in-tree btusb/btmtk
#     (proves the source is byte-identical to what Ubuntu shipped) - abort otherwise
#  3. require btmtk.c to contain "case 0x7902" (firmware loader support) - abort otherwise
#  4. add the MT7902 USB IDs to quirks_table, build again
# Result: $OUT/<kernel>/patched/btusb.ko (path printed on the last line)
# Exit codes: 0 ok, 1 error, 3 kernel lacks MT7902 support in btmtk (skip it)
set -euo pipefail
export LC_ALL=C

K="${1:-$(uname -r)}"
BASE="$(cd "$(dirname "$0")/../../.." && pwd)/build/btusb-mt7902"   # <repo>/build, git-ignored
CACHE="$BASE/cache"
OUT="$BASE/out"
FILES="btusb.c btmtk.c btmtk.h btintel.h btbcm.h btrtl.h"
KORG='https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/plain/drivers/bluetooth'
LP='https://launchpad.net/ubuntu/+archive/primary/+sourcefiles'

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo ">> $*" >&2; }

[[ "$K" == 6.8.* ]] || die "only for Ubuntu 6.8 kernels (got $K)"
[ -d "/lib/modules/$K/build" ] || die "no headers for $K (install linux-headers-$K)"
INTREE="/lib/modules/$K/kernel/drivers/bluetooth"
[ -e "$INTREE/btusb.ko" ] || [ -e "$INTREE/btusb.ko.zst" ] || die "no in-tree btusb for $K"

# Ubuntu source package + version of this kernel, e.g. linux-hwe-6.8 6.8.0-149.149~22.04.1
SRCF=$(dpkg-query -W -f='${source:Package} ${source:Version}' "linux-modules-$K" 2>/dev/null) \
    || die "package linux-modules-$K not installed"
SRCPKG=${SRCF% *}; SRCVER=${SRCF#* }
SRCPKG=${SRCPKG/linux-signed-/linux-}
UPVER=${SRCVER%%-*}                       # 6.8.0
TAG="v${UPVER%.0}"                        # v6.8
log "kernel $K -> source $SRCPKG $SRCVER (upstream $TAG)"

# ---- 1. sources -------------------------------------------------------------
mkdir -p "$CACHE/$TAG" "$CACHE/diffs"
for f in $FILES; do
    [ -s "$CACHE/$TAG/$f" ] || curl -sSf --retry 3 -o "$CACHE/$TAG/$f" "$KORG/$f?h=$TAG" \
        || die "download $f ($TAG) failed"
done
DIFF="$CACHE/diffs/${SRCPKG}_${SRCVER}.diff.gz"
if ! gzip -t "$DIFF" 2>/dev/null; then
    log "downloading Ubuntu diff ${SRCPKG}_${SRCVER}.diff.gz"
    curl -sSfL --retry 5 -o "$DIFF.tmp" "$LP/$SRCPKG/$SRCVER/${SRCPKG}_${SRCVER}.diff.gz" \
        && gzip -t "$DIFF.tmp" && mv "$DIFF.tmp" "$DIFF" || die "download of Ubuntu diff failed"
fi

W="$OUT/$K"; rm -rf "$W"; mkdir -p "$W/orig" "$W/patched"
cp "$CACHE/$TAG/"* "$W/orig/"
python3 -I - "$DIFF" "$W/orig" $FILES <<'EOF'
import gzip, re, sys, os
src, out, want = sys.argv[1], sys.argv[2], set(sys.argv[3:])
cur, buf = None, {}
for line in gzip.open(src, 'rt', errors='replace'):
    if line.startswith('diff '):
        cur = None; continue
    if line.startswith('--- '):
        m = re.match(r'--- \S+/drivers/bluetooth/(\S+)', line)
        cur = m.group(1) if m and m.group(1) in want else None
    if cur:
        buf.setdefault(cur, []).append(line)
for f, l in buf.items():
    open(os.path.join(out, f + '.ubuntu.patch'), 'w').writelines(l)
EOF
( cd "$W/orig" && for p in *.ubuntu.patch; do [ -e "$p" ] || continue
      patch -s "${p%.ubuntu.patch}" < "$p" || die "Ubuntu diff did not apply to ${p%.ubuntu.patch}"
      rm -f "$p"; done )

build() {  # dir modules...
    local d=$1; shift
    printf 'obj-m += %s\n' "${@/%/.o}" > "$d/Makefile"
    make -s -C "/lib/modules/$K/build" M="$d" modules >"$d/build.log" 2>&1 \
        || { tail -20 "$d/build.log" >&2; die "build failed in $d"; }
}

# ---- 2. prove the source is identical to the shipped modules ------------------
log "verifying source against installed modules"
build "$W/orig" btusb btmtk
for m in btusb btmtk; do
    a=$(modinfo -F srcversion "$W/orig/$m.ko")
    # compare with the in-tree file, not "modinfo $m" (that may resolve to our patched updates/ copy)
    f="$INTREE/$m.ko"; [ -e "$f" ] || f="$f.zst"
    b=$(modinfo -F srcversion "$f")
    [ "$a" = "$b" ] || die "$m srcversion mismatch ($a vs installed $b) - source is not what Ubuntu shipped"
done
log "srcversion matches (btusb + btmtk)"

# ---- 3. chip support present in btmtk? ---------------------------------------
grep -q 'case 0x7902:' "$W/orig/btmtk.c" || { echo "SKIP: btmtk in $K has no MT7902 (0x7902) support - patch not enough" >&2; exit 3; }

# ---- 4. patch + build --------------------------------------------------------
cp "$W/orig/"*.c "$W/orig/"*.h "$W/patched/"
python3 -I - "$W/patched/btusb.c" <<'EOF'
import re, sys
p = sys.argv[1]; s = open(p).read()
if '0x13d3, 0x3579' in s:
    sys.exit("btusb.c already contains 13d3:3579 - in-tree support present, nothing to do")
m = re.search(r'static const struct usb_device_id quirks_table\[\] = \{\n', s)
if not m:
    sys.exit("quirks_table not found")
ent = "".join(
    "\t{ USB_DEVICE(0x13d3, 0x%s), .driver_info = BTUSB_MEDIATEK |\n"
    "\t\t\t\t\t\t     BTUSB_WIDEBAND_SPEECH |\n"
    "\t\t\t\t\t\t     BTUSB_VALID_LE_STATES },\n" % pid
    for pid in ("3579", "3580", "3594", "3596"))
s = s[:m.end()] + "\t/* MediaTek MT7902 Bluetooth devices (local backport) */\n" + ent + "\n" + s[m.end():]
s = s.replace('#define VERSION "0.8"', '#define VERSION "0.8-mt7902"', 1)
open(p, 'w').write(s)
EOF
build "$W/patched" btusb
diff -u --label a/drivers/bluetooth/btusb.c --label b/drivers/bluetooth/btusb.c "$W/orig/btusb.c" "$W/patched/btusb.c" > "$W/btusb-mt7902.patch" || true
modinfo -F version "$W/patched/btusb.ko" | grep -q mt7902 || die "patched module looks wrong"
log "built OK"
echo "$W/patched/btusb.ko"
