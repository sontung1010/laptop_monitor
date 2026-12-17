# laptop_monitor

Personal toolkit for Linux laptops (Ubuntu, NetworkManager, systemd): a black-box
recorder for freezes, a wifi fixer, a full system report, plus fixes for specific machines.

## New laptop

```bash
git clone git@github.com:<you>/laptop_monitor.git ~/laptop_monitor
cd ~/laptop_monitor
./install.sh          # no sudo; installs the monitor service, then lists fixes that apply to this hardware
```

`install.sh` is safe to run again, e.g. after moving the repo. Run any `sudo ...` command
it prints for machine-specific fixes.

## Generic tools (any laptop)

| Tool | What it does |
|---|---|
| `monitor.py` | Runs as the user service `laptop-monitor`. Records CPU/mem/thermals/GPU/battery/network every 5 s and every kernel warning to `logs/*.jsonl` (kept 21 days). Never wakes a sleeping NVIDIA dGPU. |
| `report.py` | Run **after a freeze + forced reboot**: shows the last minutes before the freeze and the previous boot's kernel errors. |
| `fix-wifi.sh` | Run when wifi stops working. Diagnoses (radio, association, router, Internet, DNS), reconnects to the best saved network, logs to `logs/wifi-incidents/`. `--check` = diagnose only. |
| `system-report.sh` | `sudo ./system-report.sh` writes a complete hardware/driver/OS report to `~/system-report-<time>.md` (private IDs redacted by default). Useful to hand to Claude on a new machine. |
| `disable-touchpad-middle-click.sh` | Turns off touchpad middle click (X11 / xinput). |
| `tidy-home-dirs.sh` | GNOME: removes Desktop, Documents, Music, Public, Templates from `$HOME` (XDG dirs set to `$HOME`, not recreated at login, hidden in Files). Pictures + Videos become `~/Media`, and screenshots / screen recordings are saved directly in it. Moves existing Pictures/Videos files to `~/Media`, never deletes a folder that has files. `--restore` = Ubuntu defaults. See below. |

Logs: `journalctl --user -u laptop-monitor`, data in `logs/`.
Remove the monitor: `systemctl --user disable --now laptop-monitor`.

## Home folder layout (`tidy-home-dirs.sh`)

After running it and logging out/in, `$HOME` keeps only `Downloads` and `Media` among the
default folders, and the Files sidebar shows just those two.

| XDG dir | Value | Effect |
|---|---|---|
| Desktop, Documents, Music, Public, Templates | `$HOME` | "disabled": apps asking for them get `$HOME` |
| Pictures, Videos | `$HOME/Media` | screenshots, screen recordings, app defaults |
| Downloads | unchanged | |

What it changes: `~/.config/user-dirs.dirs` (backup `.bak`), `~/.config/user-dirs.conf`
(`enabled=False`, so `xdg-user-dirs-update` does not recreate folders at login),
Files bookmarks in `~/.config/gtk-3.0/bookmarks` (backup `.bak`), `~/.hidden`, and it
disables the Desktop Icons extension (`ding`), which would otherwise put all of `$HOME`
on the desktop.

Why `~/Media` contains `Screenshots -> .` and `Screencasts -> .`: GNOME Shell always
saves screenshots to `<Pictures>/Screenshots` and screen recordings to
`<Videos>/Screencasts` (names translated to the session language).
Those links point to `~/Media` itself, so files land directly in `~/Media`. They are
hidden in Files via `~/Media/.hidden`. Do not delete them: GNOME would create real
sub-folders again (running the script again recreates them). Tools that follow symlinks
recursively (`find -L`, `cp -rL`, `rsync -L`) will see a loop.

## Machine-specific fixes

`machines/<model>/` holds fixes that only make sense on that hardware.
`install.sh` detects the devices and points to them.
Driver sources and build caches they download go to `build/` (git-ignored, safe to delete:
the scripts fetch everything again when needed).

### `machines/asus-m6500xv/` (ASUS Vivobook Pro 15 M6500XV: Ryzen + RTX 4060, MediaTek MT7902)

| File | Use |
|---|---|
| `fix-external-monitor.sh` | External monitor on HDMI (wired to the NVIDIA GPU) stays black after hotplug in PRIME on-demand mode: run it to force a second modeset. |
| `mt7902/install-mt7902.sh` | `sudo` - internal wifi MT7902 (14c3:7902) on kernels < 7.1. Clones the driver source (pinned commit), applies `mt7902-6.8-fixes.patch`, installs firmware, registers it with DKMS. Reboot instead of unloading the module. `--uninstall` reverts. |
| `mt7902/install-mt7902-bt.sh` | `sudo` - MT7902 Bluetooth (USB 13d3:3579) on Ubuntu 6.8 kernels: builds a btusb.ko with the missing USB IDs (verified byte-identical to Ubuntu's source first) + official firmware. `--uninstall` reverts. |
| `mt7902/install-update-check.sh` | `sudo` - apt hook + daily user timer running `mt7902-update-check`: rebuilds the wifi/BT modules for new kernels, reports upstream driver changes and when a >= 7.1 kernel is available (then the out-of-tree driver should be removed). Re-run after moving the repo. |

## Background

See [docs/history.md](docs/history.md) for the diagnosis history: GPU freezes, audio
stutter, external monitor, wifi and Bluetooth, and what was tried.
