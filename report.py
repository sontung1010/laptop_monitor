#!/usr/bin/env python3
"""
laptop_monitor/report.py — run AFTER a forced reboot to see what happened.

  ./report.py                 # analyse the most recent unclean boot (default)
  ./report.py --boots         # list all boots, mark clean / UNCLEAN endings
  ./report.py --boot -3       # analyse a specific boot
  ./report.py --minutes 15    # how far back before the end to show (default 10)

It combines: (1) the systemd journal of that boot, (2) the monitor's
metrics/events logs (logs/*.jsonl) for the last minutes before the hang.
"""
import argparse
import datetime as dt
import glob
import json
import os
import re
import subprocess

BASE = os.path.dirname(os.path.abspath(__file__))
LOG_DIR = os.path.join(BASE, "logs")
CLEAN_RE = re.compile(r"systemd-shutdown\[1\]|Journal stopped|Reached target .*(Power-Off|Reboot|Shutdown)")
BAD_RE = re.compile(
    r"(amdgpu.*(error|timeout|timed out|fault|reset)|flip_done|NVRM|Xid|fallen off|oom|Out of memory|"
    r"blocked for more than|soft lockup|hard LOCKUP|rcu.*stall|BUG:|Oops|Call Trace|WARNING: CPU|"
    r"rtw_?88|rtw_8822bu|xhci|nvme.*(timeout|reset)|EXT4-fs error|segfault|core dump|"
    r"PM: suspend|PM: resume|Power key|Lid|mce:|Hardware Error)", re.I)


def sh(cmd):
    return subprocess.run(cmd, capture_output=True, text=True).stdout


def list_boots():
    boots = []
    for line in sh(["journalctl", "--list-boots", "--no-pager"]).splitlines():
        parts = line.split()
        if len(parts) < 3 or not parts[0].lstrip("-").isdigit():
            continue
        idx = int(parts[0])
        tail = sh(["journalctl", "-b", str(idx), "-n", "40", "--no-pager", "-o", "short-iso"])
        clean = bool(CLEAN_RE.search(tail))
        boots.append({"idx": idx, "id": parts[1], "range": " ".join(parts[2:]), "clean": clean})
    return boots


def boot_end(idx):
    out = sh(["journalctl", "-b", str(idx), "-n", "1", "--no-pager", "-o", "short-iso"]).strip()
    m = re.match(r"(\S+)", out)
    return dt.datetime.fromisoformat(re.sub(r"([+-]\d\d)(\d\d)$", r"\1:\2", m.group(1))) if m else None


def parse_t(s):
    return dt.datetime.fromisoformat(s)


def load_jsonl(kind, start, end, boot=None):
    rows = []
    for path in sorted(glob.glob(os.path.join(LOG_DIR, f"{kind}-*.jsonl"))):
        with open(path, errors="replace") as f:
            for line in f:
                try:
                    r = json.loads(line)
                    t = parse_t(r["t"])
                except Exception:
                    continue
                if boot and r.get("boot") and r["boot"] != boot:
                    continue  # sample from another boot
                if boot and not r.get("boot") and t > end - dt.timedelta(minutes=2) + dt.timedelta(seconds=15):
                    continue  # legacy sample without boot id: don't spill into the next boot
                if start <= t <= end:
                    rows.append(r)
    return rows


def fmt_metric(r):
    m, p = r.get("mem", {}), r.get("psi", {})
    temp = r.get("temp", {})
    cpu_t = temp.get("k10temp.Tctl", "?")
    igpu_t = temp.get("amdgpu.edge", "?")
    dg = r.get("dgpu", {})
    dgs = f" dGPU {dg.get('temp','?')}C {dg.get('util','?')}% {dg.get('pstate','')}" if dg and "error" not in dg else (f" dGPU ERR:{dg.get('error')}" if dg else "")
    top = (r.get("proc", {}).get("top_cpu") or ["-"])[0]
    return (f"{r['t'][11:19]} lag={r.get('lag',0):>4} load={'/'.join(r.get('load', []))} "
            f"avail={m.get('avail')}M swapfree={m.get('swap_free')}M "
            f"PSI mem={p.get('mem_full10',0)} io={p.get('io_full10',0)} cpu={p.get('cpu_some10',0)} "
            f"CPU {cpu_t}C iGPU {igpu_t}C{dgs} | topCPU {top}"
            + (f" | D:{r['proc']['d_state']}" if r.get("proc", {}).get("d_state") else ""))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--boots", action="store_true")
    ap.add_argument("--boot", type=int)
    ap.add_argument("--minutes", type=int, default=10)
    a = ap.parse_args()

    boots = list_boots()
    if a.boots:
        for b in boots:
            state = "running" if b["idx"] == 0 else ("clean  " if b["clean"] else "UNCLEAN")
            print(f"{b['idx']:>4}  {state}  {b['range']}")
        return

    idx = a.boot
    if idx is None:
        unclean = [b for b in boots if not b["clean"] and b["idx"] < 0]
        if not unclean:
            print("No unclean boot found.")
            return
        idx = unclean[-1]["idx"]
    end = boot_end(idx)
    boot8 = next((b["id"][:8] for b in boots if b["idx"] == idx), None)
    start = end - dt.timedelta(minutes=a.minutes)
    print(f"=== Boot {idx}: ended {end}  (showing last {a.minutes} min) ===\n")

    print("--- Suspicious journal lines in that window ---")
    j = sh(["journalctl", "-b", str(idx), "--since", start.strftime("%Y-%m-%d %H:%M:%S"),
            "--no-pager", "-o", "short-iso"])
    hits = [l for l in j.splitlines() if BAD_RE.search(l)]
    for l in hits[-60:]:
        print("  " + l[:250])
    if not hits:
        print("  (none)")
    print("\n--- Last 15 journal lines ---")
    for l in j.splitlines()[-15:]:
        print("  " + l[:250])

    print("\n--- Monitor events ---")
    ev = load_jsonl("events", start, end + dt.timedelta(minutes=2))
    for e in ev[-60:]:
        print(f"  {e['t'][11:19]} [{e['src']}] {e['msg'][:230]}")
    if not ev:
        print("  (no monitor events — was monitor running?)")

    print("\n--- Monitor metrics (every ~30s, last 2 min every sample) ---")
    ms = load_jsonl("metrics", start, end + dt.timedelta(minutes=2), boot8)
    if not ms:
        print("  (no metrics in window)")
    else:
        last_t = parse_t(ms[-1]["t"])
        for r in ms:
            t = parse_t(r["t"])
            if (last_t - t).total_seconds() <= 120 or t.second < 5 or 30 <= t.second < 35:
                print("  " + fmt_metric(r))
        print(f"\n  Last sample at {ms[-1]['t']}; journal ended {end}.")
        print(f"  Top RSS at last sample: {ms[-1]['proc']['top_rss']}")
        gap = (end - last_t).total_seconds()
        if gap > 30:
            print(f"  !! Monitor stopped {gap:.0f}s before journal end → user-space froze first.")


if __name__ == "__main__":
    main()
