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

Every tool also works on its own without `install.sh`: see
[Using one tool on its own](#using-one-tool-on-its-own). All commands below are run from
the repo folder (`cd ~/laptop_monitor`).

## Generic tools (any laptop)

| Tool | What it does |
|---|---|
| `monitor.py` | Runs as the user service `laptop-monitor`. Records CPU/mem/thermals/GPU/battery/network every 5 s and every kernel warning to `logs/*.jsonl` (kept 21 days). Never wakes a sleeping NVIDIA dGPU. |
| `report.py` | Run **after a freeze + forced reboot**: shows the last minutes before the freeze and the previous boot's kernel errors. |
| `fix-wifi.sh` | Run when wifi stops working. Diagnoses (radio, association, router, Internet, DNS), reconnects to the best saved network, logs to `logs/wifi-incidents/`. `--check` = diagnose only. |
| `system-report.sh` | `sudo ./system-report.sh` writes a complete hardware/driver/OS report to `~/system-report-<machine>-<time>.md` (private IDs redacted by default). Useful to hand to Claude on a new machine. |
| `disable-touchpad-middle-click.sh` | Turns off touchpad middle click (X11 / xinput). |
| `tidy-home-dirs.sh` | GNOME: removes Desktop, Documents, Music, Public, Templates from `$HOME` (XDG dirs set to `$HOME`, not recreated at login, hidden in Files). Pictures + Videos become `~/Media`, and screenshots / screen recordings are saved directly in it. Moves existing Pictures/Videos files to `~/Media`, never deletes a folder that has files. `--restore` = Ubuntu defaults. See below. |
| `check-git-monitoring.sh` | Read-only check whether the machine or current network can see what you push to GitHub: monitoring/DLP agents, TLS inspection (live certificate issuer + extra root CAs), SSH host key, proxies, git config hooks/rewrites, auditd, domain join, remote access. Prints OK/WARN per item and a summary. |
| `git-push-history.sh` | Read-only: what you have pushed from this machine, from the same local records a security team uses: audit log (every `git push` with folder and remote URL), each repo's reflog (commits and files of every push), shell history, optionally GitHub's event list. Flags secret-like files and repos with remotes on several hosts. |

Logs: `journalctl --user -u laptop-monitor`, data in `logs/`.
Remove the monitor: `systemctl --user disable --now laptop-monitor`.

## Using one tool on its own

### Freeze monitor (`monitor.py` + `report.py`)

```bash
./install.sh                          # install as user service (auto-start at login); also prints hardware hints
python3 monitor.py                    # or: run in the foreground only, Ctrl+C to stop

journalctl --user -u laptop-monitor   # service log
systemctl --user disable --now laptop-monitor && rm ~/.config/systemd/user/laptop-monitor.service   # remove
```

After a freeze and forced reboot (works best if the monitor was running before):

```bash
./report.py                 # most recent unclean boot: last 10 min of metrics + kernel errors
./report.py --boots         # list boots, marked clean / UNCLEAN
./report.py --boot -3       # a specific boot (index from --boots)
./report.py --minutes 15    # show more time before the freeze
```

### Wifi (`fix-wifi.sh`)

```bash
./fix-wifi.sh               # diagnose + repair (no sudo)
./fix-wifi.sh --check       # diagnose only, change nothing
ls logs/wifi-incidents/     # one log per run
```

### System report (`system-report.sh`)

```bash
sudo ./system-report.sh               # -> ~/system-report-<machine>-<time>.md, serials/MACs/IPs redacted
sudo ./system-report.sh --no-redact   # keep private IDs
./system-report.sh                    # without sudo: less DMI/BIOS/dmesg detail
```

### Touchpad middle click (`disable-touchpad-middle-click.sh`, X11 only)

```bash
./disable-touchpad-middle-click.sh            # disable now (until logout)
./disable-touchpad-middle-click.sh --restore  # enable again
```

Apply it at every login:

```bash
mkdir -p ~/.config/autostart
cat > ~/.config/autostart/disable-touchpad-middle-click.desktop <<EOF
[Desktop Entry]
Type=Application
Name=Disable touchpad middle click
Exec=$PWD/disable-touchpad-middle-click.sh --delay 3
NoDisplay=true
EOF
# undo: rm ~/.config/autostart/disable-touchpad-middle-click.desktop
```

### Home folders (`tidy-home-dirs.sh`, GNOME)

```bash
./tidy-home-dirs.sh             # apply (no sudo, safe to run again), then log out and back in
./tidy-home-dirs.sh --restore   # back to Ubuntu defaults (~/Media is kept)
nautilus -q                     # refresh the Files sidebar right away (close Files windows first)
```

### Git upload monitoring (`check-git-monitoring.sh`, any Linux)

```bash
./check-git-monitoring.sh                    # no sudo needed, changes nothing
sudo ./check-git-monitoring.sh               # also reads auditd rules and eBPF programs
./check-git-monitoring.sh --host gitlab.com  # check another git host
```

Run it on every network you use (home, office): TLS inspection is done by the
network, so the result can differ. On another machine, copying this one file is enough.

### Git push history (`git-push-history.sh`, any Linux)

```bash
sudo ./git-push-history.sh                 # audit log + repos + shell history, last 90 days
sudo ./git-push-history.sh --summary --days 3650 --dir /   # just: folder -> repo, count, first/last push
sudo ./git-push-history.sh --days 30 --files   # every file of every push
sudo ./git-push-history.sh --dir ~/work    # look for repos here (default: your home)
sudo ./git-push-history.sh --github        # also GitHub's own push list (needs gh login)
sudo ./git-push-history.sh | tee ~/push-history.txt
```

Without sudo the audit log part is skipped. CrowdStrike/Qualys telemetry lives in
their cloud and cannot be read on the machine.

### ASUS M6500XV fixes (`machines/asus-m6500xv/`)

```bash
# HDMI monitor / TV stays black after plugging in (try in this order)
machines/asus-m6500xv/fix-external-monitor.sh                      # 1. re-init at the current mode
machines/asus-m6500xv/fix-external-monitor.sh --safe               # 2. still black: switch to 1920x1080 60 Hz
machines/asus-m6500xv/fix-external-monitor.sh --list               # modes the screen offers
machines/asus-m6500xv/fix-external-monitor.sh --mode 3840x2160 --rate 30   # back up once the picture is there

# Cursor lag after unplugging the HDMI monitor during sleep: prevent it (once, sudo)
sudo machines/asus-m6500xv/hdmi-sleep-hook.sh install
machines/asus-m6500xv/hdmi-sleep-hook.sh status
sudo machines/asus-m6500xv/hdmi-sleep-hook.sh uninstall

# MT7902 wifi, kernels < 7.1 (reboot after install)
sudo machines/asus-m6500xv/mt7902/install-mt7902.sh
sudo machines/asus-m6500xv/mt7902/install-mt7902.sh --uninstall

# MT7902 Bluetooth, Ubuntu 6.8 kernels
sudo machines/asus-m6500xv/mt7902/install-mt7902-bt.sh
sudo machines/asus-m6500xv/mt7902/install-mt7902-bt.sh --kernel 6.8.0-150-generic   # one kernel only
sudo machines/asus-m6500xv/mt7902/install-mt7902-bt.sh --uninstall

# Keep wifi/BT working across kernel updates (apt hook + daily check); re-run after moving the repo
sudo machines/asus-m6500xv/mt7902/install-update-check.sh
sudo machines/asus-m6500xv/mt7902/install-update-check.sh --uninstall
mt7902-update-check --all     # after install: print the full status now
```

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
| `fix-external-monitor.sh` | External monitor on HDMI (wired to the NVIDIA GPU) stays black after hotplug in PRIME on-demand mode. No args: forces a second modeset at the current mode. `--safe`: real modeset at 1920x1080 60 Hz (needed for a 4K TV that stayed black at 3840x2160 30 Hz). `--mode WxH [--rate HZ]` / `--list`: pick a mode. See [External monitor black on HDMI](#external-monitor-black-on-hdmi-asus-m6500xv). |
| `hdmi-sleep-hook.sh` | `sudo ... install` - systemd unit that turns the NVIDIA HDMI output off before suspend and restores it after resume (mode, position, plus the re-init against black screen) and moves the windows that were on it back (needs `wmctrl`, installed by `install`). Without it, unplugging the HDMI monitor while the laptop sleeps leaves the NVIDIA driver holding the old mode: the dGPU then wakes every 20-60 s, each wake freezes the cursor ~1-2 s and costs battery. Already stuck: plug the monitor in and unplug it while awake, or log out and in. Log: `journalctl -t hdmi-sleep`. |
| `mt7902/install-mt7902.sh` | `sudo` - internal wifi MT7902 (14c3:7902) on kernels < 7.1. Clones the driver source (pinned commit), applies `mt7902-6.8-fixes.patch`, installs firmware, registers it with DKMS. Reboot instead of unloading the module. `--uninstall` reverts. |
| `mt7902/install-mt7902-bt.sh` | `sudo` - MT7902 Bluetooth (USB 13d3:3579) on Ubuntu 6.8 kernels: builds a btusb.ko with the missing USB IDs (verified byte-identical to Ubuntu's source first) + official firmware. `--uninstall` reverts. |
| `mt7902/install-update-check.sh` | `sudo` - apt hook + daily user timer running `mt7902-update-check`: rebuilds the wifi/BT modules for new kernels, reports upstream driver changes and when a >= 7.1 kernel is available (then the out-of-tree driver should be removed). Re-run after moving the repo. |

## External monitor black on HDMI (ASUS M6500XV)

The HDMI port is wired to the NVIDIA GPU, but in PRIME on-demand mode the AMD GPU draws
the desktop and hands the picture to NVIDIA. That handover is unreliable with the
`amdgpu` X driver, so after plugging in, the screen is often detected (`xrandr` shows
`HDMI-1-0 connected` with a mode) but stays black.

1. Check the TV/monitor is on the right input (HDMI 1/2/...): TVs often do not switch by
   themselves.
2. `machines/asus-m6500xv/fix-external-monitor.sh`, wait ~5 s.
3. Still black: `machines/asus-m6500xv/fix-external-monitor.sh --safe` (1920x1080 60 Hz).
4. Want a higher resolution: `--list`, then e.g. `--mode 2560x1440` or
   `--mode 3840x2160 --rate 30`. If it goes black again, run `--safe` again.
5. Still nothing: unplug, wait 3 s, plug in again, repeat from 2.

Cursor freezes for a second every minute or so after the monitor was unplugged while the
laptop slept: the NVIDIA driver kept the old HDMI mode and keeps waking the dGPU. Plug the
monitor in and unplug it while awake, or log out and in. `hdmi-sleep-hook.sh install`
prevents it.

Ways around it for good:

- A USB-C -> DisplayPort/HDMI cable or adapter: the USB-C ports are on the AMD GPU, so
  NVIDIA is not involved at all.
- Use the `modesetting` X driver for the AMD GPU (a better PRIME source), then log out and in:

  ```bash
  sudo tee /etc/X11/xorg.conf.d/20-amd-modesetting.conf <<'EOF'
  Section "OutputClass"
      Identifier "AMD modesetting"
      MatchDriver "amdgpu"
      Driver "modesetting"
  EndSection
  EOF
  ```

  If the desktop does not come back: Ctrl+Alt+F3, log in, then
  `sudo rm /etc/X11/xorg.conf.d/20-amd-modesetting.conf` and reboot.

## Background

See [docs/history.md](docs/history.md) for the diagnosis history: GPU freezes, audio
stutter, external monitor, wifi and Bluetooth, and what was tried.
