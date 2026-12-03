#!/usr/bin/env python3
"""C1 report (the user's list, via libra09:root 11-29): system crash, per trial and per configuration.
Values only, no causes. Per trial: TPS before the crash (mean of the 1 s reports in the last 60 s),
the mount after the crash (s), what the τ mount replayed (from the whole mount dmesg: replayed and
revoked blocks x 4 KiB, files), the DB start (s) and its redo (PG: "redo done ... elapsed", replayed
GB; MySQL: "Starting crash recovery" to the last "Apply batch completed"), and, with a post-restart
load, the time from the crash until the first 10 s window of the post-restart load whose mean TPS
is at least 90% of the TPS before the crash (t90; "-" when it never is). Per configuration: n, mean,
min-max, stdev. The 1 s series per trial go to <outdir>/series/<label>.csv (t_s from the crash,
tps, phase load|post) with the host's epochs of the reboot, the mount and the DB start.
Raw files are named host:path; kernel build and commit come from each result dir's provenance.txt.
Usage: c1_report.py <outdir> <result dir>...   (step 11 of c1.sh runs it over a run's out.* dirs)
"""
import csv
import re
import socket
import statistics as st
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))	# bench/scripts/sysbench: recovery_report.py
import recovery_report as rr  # noqa: E402

HOST = socket.gethostname()
REP = re.compile(r"^\[ (\d+)s \].* tps: ([\d.]+)")
REPLAY = re.compile(r"TAU: replay done for ino (\d+), replayed (\d+) blocks, revoked (\d+) blocks, (\d+) home")
NFILES = re.compile(r"TAU: recovery: (\d+) files, (\d+) at a time")
FAULT = re.compile(r"BUG:|WARNING:|Oops|Call Trace|soft lockup|hung_task|blocked for more than|I/O error")


def series(path):
    if not path.exists():
        return []
    return [(int(a), float(b)) for a, b in
            (m.groups() for m in map(REP.match, path.read_text(errors="replace").splitlines()) if m)]


def replay(dmesg):
    if not dmesg.exists():
        return None
    t = dmesg.read_text(errors="replace")
    rows = [tuple(int(x) for x in m.groups()) for m in REPLAY.finditer(t)]
    nf = NFILES.search(t)
    return dict(files=len({r[0] for r in rows}), replayed_gb=sum(r[1] for r in rows) * 4096 / 1e9,
                revoked_gb=sum(r[2] for r in rows) * 4096 / 1e9, home=sum(r[3] for r in rows),
                files_line=int(nf.group(1)) if nf else None)


def git_head(path):
    try:
        r = subprocess.run(["git", "-C", path, "log", "-1", "--format=%h"], capture_output=True, text=True, timeout=20)
        return r.stdout.strip() if r.returncode == 0 else ""
    except (OSError, subprocess.SubprocessError):
        return ""


def kernel_of(d, t):
    """The kernel this trial's guest booted: the .times file's "guest <release> #<n>" line picks the
    provenance's "guest tau kernel" or "guest base kernel" line (the baselines boot the base kernel)."""
    p = d / "provenance.txt"
    g = re.search(r"^guest (\S+) #", t.read_text(errors="replace"), re.M)
    if not p.exists() or not g:
        return "?"
    key = "guest tau kernel" if "tjournal" in g.group(1) else "guest base kernel"
    m = re.search(key + r": (.*)", p.read_text(errors="replace"))
    if not m:
        return g.group(1)
    s = m.group(1).strip()
    if key == "guest base kernel":	# a git tree with the bzImage in it: name its commit
        h = git_head(s.split()[0])
        s = "%s, %s" % (h, s) if h else s
    return s


def trial(t, outdir):
    d, label = t.parent, t.name[:-len(".times")]
    v = rr.times(t)
    db = "postgres" if label.startswith("postgres") else "mysql"
    cfg = re.sub(r"_x\d+.*$", "", label.replace("postgres_recovery_", "pg ").replace("mysql_recovery_", "mysql "))
    if v.get("max_wal_size"):
        cfg += " wal" + v["max_wal_size"]
    pre = series(d / (label + ".sysbench.log"))
    post = series(d / (label + ".postload.log"))
    tps_pre = st.mean([x for s, x in pre if s > pre[-1][0] - 60]) if pre else None
    ep = {k: float(v[k]) for k in v if k.endswith("_epoch") and re.match(r"^[\d.]+$", v[k] or "")}
    crash = ep.get("crash_epoch")
    when = time.strftime("%m-%d %H:%M:%S", time.localtime(crash)) if crash else None
    r = dict(cfg=cfg, x=v.get("crash_after_s"), when=when, label=label, raw="%s:%s" % (HOST, t),
             tps_pre=tps_pre, mount_s=rr.num(v.get("mount_s")), db_start_s=rr.num(v.get("db_start_s")),
             ok="db_start_s" in v, kernel=kernel_of(d, t))
    rp = replay(d / (label + ".mount1.dmesg"))
    if rp and "tau" in label:	# a baseline's mount log has no τ replay: its columns stay "-"
        r.update(rp)
    if db == "postgres":
        rs = rr.pg_restart(d / (label + ".restart.log"))
        r["redo_s"], r["db_replayed_gb"] = rs.get("redo_elapsed"), rs.get("replayed_gb")
    else:
        rs = rr.my_restart(d / (label + ".restart.log"))
        r["redo_s"] = rs.get("apply_s")
    r["t90"] = None
    if crash and post and tps_pre and "postload_start_epoch" in ep:
        off = ep["postload_start_epoch"] - crash
        for i in range(len(post) - 9):
            w = post[i:i + 10]
            if st.mean(x for _, x in w) >= 0.9 * tps_pre:
                r["t90"] = off + w[0][0]
                break
        r["post_last60"] = st.mean([x for s, x in post if s > post[-1][0] - 60])
    if crash:
        sd = outdir / "series"
        sd.mkdir(parents=True, exist_ok=True)
        with open(sd / (label + ".csv"), "w", newline="") as f:
            w = csv.writer(f, lineterminator="\n")
            w.writerow(["t_s", "tps", "phase"])
            if pre and "load_start_epoch" in ep:
                o = ep["load_start_epoch"] - crash
                w.writerows([[round(o + s, 1), x, "load"] for s, x in pre])
            if post and "postload_start_epoch" in ep:
                o = ep["postload_start_epoch"] - crash
                w.writerows([[round(o + s, 1), x, "post"] for s, x in post])
            for k in ("reboot_epoch", "mount_start_epoch", "mount_end_epoch", "db_start_epoch", "db_ready_epoch",
                      "postload_start_epoch"):
                if k in ep:
                    w.writerow(["# %s %.1f" % (k[:-6], ep[k] - crash), "", "event"])
    return r


def fmt(x, n=1):
    return "-" if x is None else ("%.*f" % (n, x) if isinstance(x, float) else str(x))


def agg(xs):
    xs = [x for x in xs if x is not None]
    if not xs:
        return "-"
    s = "%.1f (%.1f-%.1f" % (st.mean(xs), min(xs), max(xs))
    return s + (", sd %.1f)" % st.stdev(xs) if len(xs) > 1 else ")")


def main():
    outdir = Path(sys.argv[1])
    outdir.mkdir(parents=True, exist_ok=True)
    rows, faults = [], []
    for d in map(Path, sys.argv[2:]):
        for t in sorted(d.glob("*.times")):
            rows.append(trial(t, outdir))
        c = d / "console.log"
        if c.exists():
            n = sum(1 for line in c.read_text(errors="replace").splitlines() if FAULT.search(line))
            boots = c.read_text(errors="replace").count("Linux version")
            faults.append((str(d), boots, n))
    cols = [("cfg", "config"), ("x", "x"), ("when", "crash (KST)"), ("tps_pre", "TPS before (last 60 s)"), ("mount_s", "mount s"),
            ("replayed_gb", "τ replayed GB"), ("revoked_gb", "τ revoked GB"), ("files", "τ files"),
            ("db_start_s", "DB start s"), ("redo_s", "redo s"), ("db_replayed_gb", "PG replayed GB"),
            ("t90", "t90 s"), ("post_last60", "TPS post, last 60 s")]
    out = ["# C1 per trial", "", "| " + " | ".join(h for _, h in cols) + " | raw |",
           "|" + "---|" * (len(cols) + 1)]
    for r in rows:
        out.append("| " + " | ".join(fmt(r.get(k), 2 if k.endswith("gb") else 1) for k, _ in cols) + " | " + r["raw"] + " |")
    vcols = cols[3:]	# the values (not config, x, crash time)
    out += ["", "# C1 per configuration (mean (min-max, sd))", "",
            "| config | n | crashes (KST) | " + " | ".join(h for k, h in vcols) + " |", "|---|---|---|" + "---|" * len(vcols)]
    spread = []
    for cfg in dict.fromkeys(r["cfg"] for r in rows):
        rs = [r for r in rows if r["cfg"] == cfg and r["ok"]]
        ws = sorted(r["when"] for r in rs if r.get("when"))
        span = "%s - %s" % (ws[0], ws[-1][6:]) if ws else "-"
        out.append("| %s | %d | %s | " % (cfg, len(rs), span) + " | ".join(agg([r.get(k) for r in rs]) for k, _ in vcols) + " |")
        for k, h in vcols:
            xs = [r.get(k) for r in rs if r.get(k) is not None]
            lim = 0.05 if k.startswith("tps") or k == "post_last60" else 0.10	# TPS: steady-state, tighter
            if len(xs) >= 2 and st.mean(xs) > 0 and (max(xs) - min(xs)) / st.mean(xs) >= lim:
                spread.append("- %s, %s: %s (range %.0f%% of the mean)" % (
                    cfg, h, ", ".join(fmt(x, 2 if k.endswith("gb") else 1) for x in xs),
                    100 * (max(xs) - min(xs)) / st.mean(xs)))
    out += ["", "# Large spreads (max - min at least 10% of the mean; for the two TPS columns at least 5%)", ""]
    out += spread or ["- none"]
    out += ["", "# Kernels", ""] + sorted({"- %s: %s" % (r["cfg"], r["kernel"]) for r in rows})
    out += ["", "# Failed trials (no DB start after the crash)", ""]
    out += ["- " + r["raw"] for r in rows if not r["ok"]] or ["- none"]
    out += ["", "# Kernel log fault lines per result dir (BUG/WARNING/Oops/Call Trace/soft lockup/hung task/I/O error)", ""]
    out += ["- %s:%s/console.log: %d boots, %d lines" % (HOST, d, b, n) for d, b, n in faults]
    out += ["", "# 1 s series", "",
            "- %s:%s/<label>.csv: t_s from the crash, tps, phase (load = the load the crash cut, post = the "
            "post-restart load); '# <event> <t_s>' rows for reboot, mount_start, mount_end, db_start, db_ready, "
            "postload_start" % (HOST, (outdir / "series").resolve())]
    (outdir / "C1-report.md").write_text("\n".join(out) + "\n")
    print("\n".join(out))


if __name__ == "__main__":
    main()
