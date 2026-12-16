#!/usr/bin/env python3
"""
laptop_monitor/monitor.py — continuous "black box recorder" for freeze diagnosis.

Every SAMPLE_SEC seconds it appends one JSON line to logs/metrics-YYYY-MM-DD.jsonl:
  load, memory/swap, PSI (pressure stall) for cpu/mem/io, temps + fans, top
  processes by RSS and CPU, NVIDIA GPU state (with a timeout: a hanging
  nvidia-smi is itself a strong signal), and loop-lag (if the sampler wakes up
  much later than scheduled, the whole system was stalled).

In parallel it follows the journal (kernel + warnings) and writes lines matching
known-bad patterns (GPU errors, OOM, hung tasks, rtw88 wifi, USB, NVMe, MCE...)
to logs/events-YYYY-MM-DD.jsonl.

Every write is flushed + fsync'ed so the data survives a forced power-off.
No root needed. Run directly, or install as a systemd --user service (install.sh).
"""
import datetime as dt
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time

BASE = os.path.dirname(os.path.abspath(__file__))
LOG_DIR = os.path.join(BASE, "logs")
SAMPLE_SEC = 5
GPU_EVERY = 3            # query nvidia-smi every N samples (=15s)
TOP_N = 6
RETENTION_DAYS = 21
LAG_WARN_SEC = 3.0
STUCK_SEC = 15           # a task in D state continuously this long => STUCK event       # loop woke up > this many seconds late => stall event
CLK_TCK = os.sysconf("SC_CLK_TCK")
PAGE = os.sysconf("SC_PAGE_SIZE")

EVENT_PATTERNS = re.compile(
    r"(amdgpu.*(error|timeout|timed out|fault|reset|ring)|flip_done|hw_done|"
    r"NVRM|Xid|nvidia-modeset.*ERROR|fallen off the bus|"
    r"out of memory|oom[-_]kill|oom_reaper|systemd-oomd|invoked oom-killer|page allocation failure|"
    r"blocked for more than|hung_task|soft lockup|hard lockup|rcu.*stall|watchdog|"
    r"BUG:|Oops|general protection|NULL pointer|Call Trace|WARNING: CPU|kernel BUG|"
    r"rtw_?88|rtw_8822bu|88x2bu|rtl88x2bu|firmware failed|failed to send h2c|timed out to flush|"
    r"xhci.*(error|not responding|died)|usb \d+-[\d.]+: (reset|disconnect)|"
    r"nvme.*(timeout|reset|error|down)|EXT4-fs error|I/O error|"
    r"mce:|Machine check|Hardware Error|AER|PCIe Bus Error|"
    r"thermal|critical temperature|throttl|"
    r"gnome-shell.*(segfault|crash|core dump|Aborted)|Xorg.*(segfault|crash)|segfault|"
    r"PM: suspend|PM: resume|Freezing of tasks failed|ACPI (Error|BIOS Error))",
    re.IGNORECASE,
)
# gnome-shell/gsd chatter that is noisy but meaningless on its own
EVENT_IGNORE = re.compile(r"(Gjs_ui_windowPreview|already disposed|libinput error: client bug)", re.I)

_lock = threading.Lock()
_files = {}


def _open(kind):
    day = dt.date.today().isoformat()
    key = (kind, day)
    f = _files.get(key)
    if f is None:
        for k in [k for k in _files if k[0] == kind]:
            try:
                _files.pop(k).close()
            except Exception:
                pass
        f = open(os.path.join(LOG_DIR, f"{kind}-{day}.jsonl"), "a", buffering=1)
        _files[key] = f
    return f


def write(kind, obj):
    line = json.dumps(obj, ensure_ascii=False, separators=(",", ":"))
    with _lock:
        f = _open(kind)
        f.write(line + "\n")
        f.flush()
        os.fsync(f.fileno())


def now_iso():
    return dt.datetime.now().astimezone().isoformat(timespec="seconds")


def read(path, default=""):
    try:
        with open(path) as f:
            return f.read()
    except Exception:
        return default


def meminfo():
    m = {}
    for line in read("/proc/meminfo").splitlines():
        k, _, v = line.partition(":")
        m[k] = int(v.split()[0]) // 1024 if v.strip() else 0  # MiB
    return {
        "total": m.get("MemTotal"), "avail": m.get("MemAvailable"),
        "swap_total": m.get("SwapTotal"), "swap_free": m.get("SwapFree"),
        "dirty": m.get("Dirty"), "writeback": m.get("Writeback"),
        "shmem": m.get("Shmem"),
    }


def psi():
    out = {}
    for res in ("cpu", "memory", "io"):
        for line in read(f"/proc/pressure/{res}").splitlines():
            parts = line.split()
            if not parts:
                continue
            kind = parts[0]
            vals = dict(p.split("=") for p in parts[1:])
            out[f"{res[:3]}_{kind}10"] = float(vals.get("avg10", 0))
            out[f"{res[:3]}_{kind}60"] = float(vals.get("avg60", 0))
    return out


def vmstat_counters():
    keep = {"pswpin", "pswpout", "pgmajfault", "oom_kill", "allocstall_normal", "allocstall_movable"}
    out = {}
    for line in read("/proc/vmstat").splitlines():
        k, _, v = line.partition(" ")
        if k in keep:
            out[k] = int(v)
    return out


_prev_cpu = {}
_d_since = {}   # pid -> monotonic time first seen in D state


def processes(dt_sec):
    procs = []
    cur = {}
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        st = read(f"/proc/{pid}/stat")
        if not st:
            continue
        try:
            rpar = st.rindex(")")
            comm = st[st.index("(") + 1:rpar]
            fields = st[rpar + 2:].split()
            state = fields[0]
            ticks = int(fields[11]) + int(fields[12])
            rss_mib = int(fields[21]) * PAGE // (1024 * 1024)
        except Exception:
            continue
        cur[pid] = ticks
        prev = _prev_cpu.get(pid)
        cpu = 0.0
        if prev is not None and dt_sec > 0:
            cpu = round((ticks - prev) / CLK_TCK / dt_sec * 100, 1)
        procs.append((pid, comm, state, rss_mib, cpu))
    _prev_cpu.clear()
    _prev_cpu.update(cur)
    top_rss = sorted(procs, key=lambda p: -p[3])[:TOP_N]
    top_cpu = sorted(procs, key=lambda p: -p[4])[:TOP_N]
    d_state = [p for p in procs if p[2] == "D"]  # uninterruptible sleep — stuck on I/O / driver
    now = time.monotonic()
    seen = {}
    for p in d_state:
        seen[p[0]] = _d_since.get(p[0], now)
    _d_since.clear()
    _d_since.update(seen)
    d_state = [p + (read(f"/proc/{p[0]}/wchan").strip() or "?", round(now - seen[p[0]])) for p in d_state]
    fmt = lambda p: f"{p[1]}[{p[0]}] {p[3]}M {p[4]}%"
    return {
        "n": len(procs),
        "top_rss": [fmt(p) for p in top_rss],
        "top_cpu": [fmt(p) for p in top_cpu if p[4] > 0],
        "d_state": [f"{p[1]}[{p[0]}]@{p[5]} {p[6]}s" for p in d_state][:15],
        "_stuck": [f"{p[1]}[{p[0]}] in {p[5]} for {p[6]}s" for p in d_state if p[6] >= STUCK_SEC],
    }


def sensors():
    try:
        r = subprocess.run(["sensors", "-j"], capture_output=True, text=True, timeout=5)
        data = json.loads(r.stdout or "{}")
    except subprocess.TimeoutExpired:
        return {"error": "sensors timeout"}
    except Exception as e:
        return {"error": str(e)[:80]}
    out = {}
    for chip, feats in data.items():
        if not isinstance(feats, dict):
            continue
        short = chip.split("-")[0]
        for feat, vals in feats.items():
            if not isinstance(vals, dict):
                continue
            for k, v in vals.items():
                if k.endswith("_input") and (k.startswith("temp") or k.startswith("fan")):
                    out[f"{short}.{feat}".replace(" ", "")] = round(v, 1)
                elif k == "power1_average":
                    out[f"{short}.{feat}.W"] = round(v, 1)
    return out


def find_nvidia_pci():
    """PCI dir of the first NVIDIA display controller (vendor 0x10de, class 0x03xxxx), or None."""
    base = "/sys/bus/pci/devices"
    for d in sorted(os.listdir(base)):
        p = os.path.join(base, d)
        if read(f"{p}/vendor").strip() == "0x10de" and read(f"{p}/class").strip().startswith("0x03"):
            return p
    return None


NVIDIA_PCI = find_nvidia_pci()


def gpu():
    # IMPORTANT: never wake a runtime-suspended dGPU. In PRIME on-demand mode the dGPU
    # sleeps in D3cold; calling nvidia-smi powers it up, and each power transition hogs a CPU
    # >10ms (pm_runtime_work) — enough to cause audio underruns (repeating/stuttering sound).
    if NVIDIA_PCI is None:
        return {}
    state = read(f"{NVIDIA_PCI}/power/runtime_status").strip()
    if state and state != "active":
        return {"state": state}
    q = "temperature.gpu,utilization.gpu,memory.used,power.draw,pstate,clocks_throttle_reasons.active"
    t0 = time.monotonic()
    try:
        r = subprocess.run(["nvidia-smi", f"--query-gpu={q}", "--format=csv,noheader,nounits"],
                           capture_output=True, text=True, timeout=8)
        took = round(time.monotonic() - t0, 2)
        if r.returncode != 0:
            return {"error": (r.stderr or r.stdout).strip()[:160], "took": took}
        v = [x.strip() for x in r.stdout.strip().split(",")]
        return {"temp": v[0], "util": v[1], "mem_mib": v[2], "power_w": v[3], "pstate": v[4],
                "throttle": v[5], "took": took}
    except subprocess.TimeoutExpired:
        write("events", {"t": now_iso(), "src": "monitor", "msg": "nvidia-smi TIMEOUT (>8s) — dGPU/driver may be hung"})
        return {"error": "timeout"}
    except FileNotFoundError:
        return {"error": "no nvidia-smi"}


def amdgpu_state():
    out = {}
    for card in os.listdir("/sys/class/drm"):
        if not re.fullmatch(r"card\d+", card):
            continue
        dev = f"/sys/class/drm/{card}/device"
        if read(f"{dev}/vendor").strip() == "0x1002":
            out["busy%"] = read(f"{dev}/gpu_busy_percent").strip()
            vu, vt = read(f"{dev}/mem_info_vram_used").strip(), read(f"{dev}/mem_info_vram_total").strip()
            if vu and vt:
                out["vram_mib"] = f"{int(vu)//2**20}/{int(vt)//2**20}"
            gu = read(f"{dev}/mem_info_gtt_used").strip()
            if gu:
                out["gtt_mib"] = int(gu) // 2**20
    return out


def ac_online():
    base = "/sys/class/power_supply"
    for ps in sorted(os.listdir(base)):
        if read(f"{base}/{ps}/type").strip() == "Mains":
            return read(f"{base}/{ps}/online").strip()
    return ""


def battery():
    base = "/sys/class/power_supply"
    for ps in sorted(os.listdir(base)):
        p = f"{base}/{ps}"
        if read(f"{p}/type").strip() == "Battery" and read(f"{p}/scope").strip() != "Device":
            return {"cap": read(f"{p}/capacity").strip(), "status": read(f"{p}/status").strip(),
                    "ac": ac_online()}
    return {}


def journal_follower(stop):
    """Follow kernel messages + all warnings, record lines matching EVENT_PATTERNS."""
    cmd = ["journalctl", "-f", "-n", "0", "-o", "short-iso", "--no-pager", "-p", "warning"]
    cmd_k = ["journalctl", "-f", "-n", "0", "-o", "short-iso", "--no-pager", "-k"]

    def run(c, tag):
        while not stop.is_set():
            try:
                p = subprocess.Popen(c, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1)
                last = None
                for line in p.stdout:
                    if stop.is_set():
                        break
                    line = line.rstrip()
                    if line == last:
                        continue
                    last = line
                    if EVENT_PATTERNS.search(line) and not EVENT_IGNORE.search(line):
                        write("events", {"t": now_iso(), "src": tag, "msg": line[:600]})
                p.terminate()
            except Exception as e:
                write("events", {"t": now_iso(), "src": "monitor", "msg": f"journal follower {tag} error: {e}"})
            time.sleep(5)

    for c, tag in ((cmd_k, "kernel"), (cmd, "journal")):
        threading.Thread(target=run, args=(c, tag), daemon=True).start()



# ---------------------------------------------------------------- network probe
NET_EVERY = 5   # seconds between probes (own thread, so ping timeouts never delay the sampler)
_net = {}       # latest probe result, copied into each metrics sample


def _default_route():
    for line in read("/proc/net/route").splitlines()[1:]:
        f = line.split()
        if len(f) > 3 and f[1] == "00000000" and int(f[3], 16) & 2:
            gw = bytes.fromhex(f[2])[::-1]
            return f[0], ".".join(str(b) for b in gw)
    return None, None


def _ping(host):
    try:
        r = subprocess.run(["ping", "-n", "-c", "1", "-W", "1", host],
                           capture_output=True, text=True, timeout=3)
        m = re.search(r"time=([\d.]+)", r.stdout)
        return float(m.group(1)) if (r.returncode == 0 and m) else None
    except Exception:
        return None


def _wifi_ifaces():
    return [i for i in os.listdir("/sys/class/net") if os.path.isdir(f"/sys/class/net/{i}/wireless")]


def net_probe(stop):
    prev_state = None
    prev_ctr = {}
    while not stop.is_set():
        dev, gw = _default_route()
        out = {"dev": dev, "gw": gw}
        for w in _wifi_ifaces():
            st = f"/sys/class/net/{w}/statistics"
            ctr = {k: int(read(f"{st}/{k}", "0") or 0) for k in
                   ("rx_bytes", "tx_bytes", "rx_errors", "tx_errors", "tx_dropped", "rx_dropped")}
            d = {k: ctr[k] - prev_ctr.get(w, {}).get(k, ctr[k]) for k in ctr}
            prev_ctr[w] = ctr
            out[w] = {"oper": read(f"/sys/class/net/{w}/operstate").strip(),
                      "rx_kB": d["rx_bytes"] // 1024, "tx_kB": d["tx_bytes"] // 1024,
                      "err": d["rx_errors"] + d["tx_errors"], "drop": d["tx_dropped"] + d["rx_dropped"]}
            for line in read("/proc/net/wireless").splitlines():
                if line.strip().startswith(w + ":"):
                    f = line.split()
                    out[w]["link"] = f[2].rstrip(".")
                    out[w]["level"] = f[3].rstrip(".")
        out["gw_ms"] = _ping(gw) if gw else None
        out["inet_ms"] = _ping("1.1.1.1") if dev else None
        _net.clear()
        _net.update(out)

        if not dev:
            state = "NO ROUTE (not connected)"
        elif out["gw_ms"] is None and out["inet_ms"] is None:
            state = f"GATEWAY+INTERNET UNREACHABLE on {dev} (link up but no traffic: wifi/driver)"
        elif out["inet_ms"] is None:
            state = f"INTERNET UNREACHABLE, gateway OK on {dev} (router/ISP side)"
        else:
            state = "OK"
        if state != prev_state:
            write("events", {"t": now_iso(), "src": "net", "msg": f"NET {state} | {json.dumps(out)}"})
            prev_state = state
        stop.wait(NET_EVERY)


NET_JOURNAL_PATTERNS = re.compile(
    r"(CTRL-EVENT-(DISCONNECTED|BEACON-LOSS|SSID-TEMP-DISABLED|CONNECTED|ASSOC-REJECT|AUTH-REJECT)|"
    r"Reject scan trigger|Association request to the driver failed|authentication timed out|"
    r"rfkill|radio-control|connectivity is now|state change: activated ->|Activation: successful)",
    re.IGNORECASE,
)


def net_journal_follower(stop):
    """NetworkManager/wpa_supplicant log at info level, which the -p warning follower misses."""
    cmd = ["journalctl", "-f", "-n", "0", "-o", "short-iso", "--no-pager",
           "-u", "NetworkManager", "-u", "wpa_supplicant"]

    def run():
        while not stop.is_set():
            try:
                p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1)
                for line in p.stdout:
                    if stop.is_set():
                        break
                    if NET_JOURNAL_PATTERNS.search(line):
                        write("events", {"t": now_iso(), "src": "netlog", "msg": line.rstrip()[:600]})
                p.terminate()
            except Exception as e:
                write("events", {"t": now_iso(), "src": "monitor", "msg": f"net journal follower error: {e}"})
            time.sleep(5)

    threading.Thread(target=run, daemon=True).start()
    threading.Thread(target=net_probe, args=(stop,), daemon=True).start()


def cleanup():
    cutoff = time.time() - RETENTION_DAYS * 86400
    for fn in os.listdir(LOG_DIR):
        p = os.path.join(LOG_DIR, fn)
        try:
            if fn.endswith(".jsonl") and os.path.getmtime(p) < cutoff:
                os.remove(p)
        except Exception:
            pass


def main():
    os.makedirs(LOG_DIR, exist_ok=True)
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *a: (stop.set(), sys.exit(0)))
    boot_id = read("/proc/sys/kernel/random/boot_id").strip()
    write("events", {"t": now_iso(), "src": "monitor", "msg": f"monitor started, boot_id={boot_id}, pid={os.getpid()}"})
    cleanup()
    journal_follower(stop)
    net_journal_follower(stop)

    i = 0
    last_wall = time.monotonic()
    next_tick = last_wall
    prev_vm = vmstat_counters()
    while not stop.is_set():
        now = time.monotonic()
        lag = now - next_tick
        dt_sec = now - last_wall
        last_wall = now
        if i > 0 and lag > LAG_WARN_SEC:
            write("events", {"t": now_iso(), "src": "monitor",
                             "msg": f"SAMPLER STALL: woke {lag:.1f}s late — system was unresponsive"})
        vm = vmstat_counters()
        vm_delta = {k: vm[k] - prev_vm.get(k, 0) for k in vm}
        prev_vm = vm
        sample = {
            "t": now_iso(),
            "boot": boot_id[:8],
            "lag": round(lag, 2),
            "load": read("/proc/loadavg").split()[:3],
            "mem": meminfo(),
            "psi": psi(),
            "vm": vm_delta,
            "proc": processes(dt_sec),
            "temp": sensors(),
            "igpu": amdgpu_state(),
            "bat": battery(),
            "net": dict(_net),
        }
        if i % GPU_EVERY == 0:
            sample["dgpu"] = gpu()
        write("metrics", sample)

        # loud markers for dangerous conditions
        m, p = sample["mem"], sample["psi"]
        if m["avail"] is not None and m["avail"] < 1024:
            write("events", {"t": sample["t"], "src": "monitor", "msg": f"LOW MEMORY: avail={m['avail']}MiB swap_free={m['swap_free']}MiB top={sample['proc']['top_rss'][:3]}"})
        if p.get("mem_full10", 0) > 10:
            write("events", {"t": sample["t"], "src": "monitor", "msg": f"MEMORY PRESSURE full10={p['mem_full10']} (thrashing)"})
        if p.get("io_full10", 0) > 30:
            write("events", {"t": sample["t"], "src": "monitor", "msg": f"IO PRESSURE full10={p['io_full10']}"})
        stuck = sample["proc"].pop("_stuck")
        if stuck:
            write("events", {"t": sample["t"], "src": "monitor", "msg": f"STUCK D-STATE: {stuck}"})
        if len(sample["proc"]["d_state"]) >= 5:
            write("events", {"t": sample["t"], "src": "monitor", "msg": f"MANY D-STATE TASKS: {sample['proc']['d_state']}"})

        i += 1
        if i % 720 == 0:
            cleanup()
        next_tick += SAMPLE_SEC
        if next_tick < time.monotonic():  # we fell behind (stall) — resync
            next_tick = time.monotonic() + SAMPLE_SEC
        stop.wait(max(0, next_tick - time.monotonic()))


if __name__ == "__main__":
    main()
