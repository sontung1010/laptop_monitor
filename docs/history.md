# Diagnosis history

Notes from fixing an ASUS Vivobook Pro 15 M6500XV (Ryzen 9 + Radeon iGPU, RTX 4060,
MediaTek MT7902 wifi/BT) on Ubuntu 22.04, kernel 6.8, X11, December 2026.
Kept here so the lessons survive a laptop change.

## 1. Hard freezes (GPU)

- **Symptom:** whole desktop freezes, only a forced power-off helps.
- **Evidence (3 freezes, identical):** hung task `kworker commit_work ->
  drm_atomic_helper_wait_for_fences`, Xorg in D state; memory, CPU and temperatures normal.
  One freeze started with Chrome `GL_GUILTY_CONTEXT_RESET`.
- **Cause:** `prime-select nvidia` = "reverse PRIME": NVIDIA renders, the AMD iGPU only
  scans out to the internal panel. A display commit waits forever on a GPU fence.
- **Fix:** `sudo prime-select on-demand` + reboot (AMD renders the desktop, NVIDIA only on
  demand). No more freezes of that type after the switch.
- **Tooling:** `monitor.py` + `report.py` were written for this. After a freeze, run
  `report.py` and compare the hang trace with the signature above.

## 2. Audio stutter caused by the monitor itself

- Short audio repeats during video. `monitor.py` called `nvidia-smi` every 15 s, which woke
  the runtime-suspended dGPU (D3cold); each power transition logged
  `pm_runtime_work hogged CPU >10ms` and PulseAudio underran.
- **Rule:** monitoring must never touch a suspended dGPU. `monitor.py` reads
  `/sys/bus/pci/devices/<nvidia>/power/runtime_status` and skips `nvidia-smi` unless `active`.
- Also seen, unresolved: `acpi_os_execute_deferred hogged CPU` (ASUS ACPI).

## 3. External monitor black on HDMI

- On this laptop HDMI is wired to the NVIDIA GPU; USB-C DisplayPort outputs are on AMD.
- In on-demand mode the HDMI monitor often stays black after hotplug (first modeset races
  with an AMD page flip). `machines/asus-m6500xv/fix-external-monitor.sh` toggles
  "PRIME Synchronization", forcing a second modeset: worked for the Samsung Odyssey G5
  (2560x1440) on 2026-12-14 and 2026-12-15.
- 2026-12-18, a 4K TV (3840x2160 30 Hz picked by default): detected, but the re-init did
  not help. A real modeset to 1920x1080 60 Hz brought the picture up -> added `--safe`,
  `--mode WxH [--rate HZ]` and `--list` to the script. Xorg log still shows
  "randr: falling back to unsynchronized pixmap sharing" (the underlying amdgpu DDX issue).
- Alternatives: USB-C -> DP cable (NVIDIA not involved), or the modesetting DDX for AMD.
- 2026-12-18, cursor/touchpad lag after resume: the G5 was on HDMI at suspend and unplugged
  while asleep. On resume the NVIDIA X driver re-applied the old HDMI mode and never logged
  `Setting mode "NULL"` (RandR showed the output off). The dGPU then woke every 20-60 s
  (normally a few times a day); each runtime resume kept the Xorg main thread busy ~1.8 s ->
  touchpad `SYN_DROPPED` and libinput "your system is too slow" (87-940 ms). Touchpad
  reports themselves had no gaps. `xrandr --output HDMI-1-0 --off` is a no-op then, and the
  NVIDIA output refuses `--addmode`, so it cannot be reset without the monitor.
  Replugging the monitor and unplugging it while awake fixed it (driver logged "NULL",
  wakes stopped); logging out also works. Prevention: `hdmi-sleep-hook.sh` turns the HDMI
  output off before sleep (before `nvidia-suspend.service` switches VT) and restores it
  after resume if the monitor is still there, moving its windows back with wmctrl (mutter
  reports window positions shifted by the frame, so the hook measures the shift and corrects).

## 4. Wifi

- Internal card MT7902 (PCIe 14c3:7902) has no driver before Linux 7.1. A Realtek USB
  dongle (RTL8822BU) was used meanwhile: it wedged repeatedly with both rtw88 and the
  vendor 88x2bu driver (stuck scans, auth timeouts, only a physical replug helped).
  The dongle and all its workarounds were dropped once the internal card worked.
- **MT7902 on 6.8:** backport `github.com/PyBack-end/mt7902-linux-driver` (mainline mt76 +
  MediaTek MT7902 patches, one module `mt7902e`). Two bugs on kernels < 6.15, fixed in
  `mt7902-6.8-fixes.patch`:
  1. `mt76_vif_phy()` returned NULL -> every association failed with
     `failed to insert STA entry for the AP (error -22)`.
  2. `modprobe -r mt7902e` oopsed in `free_netdev` (6.8 `init_dummy_netdev` memsets the
     netdev) -> module stuck, reboot needed. Still: prefer reboot over unloading.
- Result: 5 GHz, ~270 Mbit/s link, stable. Fallback kernels without the DKMS module have no
  wifi: `mt7902-update-check` builds it for every installed kernel.
- Phone hotspot drops: phones restart/re-band their hotspot (BSSID/channel change); after a
  disconnect the regulatory domain falls back to WORLD (ch 12/13 passive). Fix on the phone:
  fixed band, hotspot power saving off.
- Home router used WPA1/WPA2 mixed with TKIP: switch to WPA2-AES only.

## 5. Bluetooth (MT7902)

- BT half is USB 13d3:3579. On 6.8, btusb lacks the ID -> bound as generic HCI, firmware
  never loaded -> `hci0: Opcode 0x0c03 failed: -110`, "No default controller".
- Ubuntu 6.8.0-149's btmtk already supports chip 0x7902 (6.8.0-138 does not).
  `install-mt7902-bt.sh` builds a btusb with the IDs added and installs
  `mediatek/BT_RAM_CODE_MT7902_1_1_hdr.bin`. Works: scan finds devices.
  `MSFT -56` / eSCO "advertised but not supported" warnings are harmless.

## 6. When a kernel >= 7.1 is available

MT7902 wifi and BT are supported in-tree. Before switching: check the NVIDIA DKMS driver
builds for it (GPU freeze history), then `install-mt7902.sh --uninstall`,
`install-mt7902-bt.sh --uninstall`, `install-update-check.sh --uninstall`.
