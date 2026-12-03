#!/usr/bin/env python3
"""C1: one finished trial -> the message for the Tau: Paper session (the user 12-03: "하나 끝날때마다 결과를
tau:Paper에게 보내 시계열 데이터로"): the guest kernel and the harness (from the result dir's provenance.txt),
the trial's C1 values (c1_report.py's row), the event times, and the 1 s series t_s,tps,phase from -300 to
+600 s around the kill (0 = the kill) with the row count and the tps sum for checking.
Usage: paper_msg.py <result dir> <out.txt>   (one trial per result dir, as c1.sh makes them)"""
import csv
import re
import subprocess
import sys
import tempfile
from pathlib import Path

D = Path(sys.argv[1])
S = Path(__file__).resolve().parent
times_files = sorted(D.glob("*.times"))
if len(times_files) != 1:
    sys.exit("%s: %d .times files; paper_msg.py takes a result dir with one trial" % (D, len(times_files)))
times = times_files[0].read_text(errors="replace")
first = times.splitlines()[0]
prov = (D / "provenance.txt").read_text(errors="replace") if (D / "provenance.txt").exists() else ""


def line(pat, default="?"):
    m = re.search(pat, prov, re.M)
    return m.group(1).strip() if m else default


g = re.search(r"^guest (\S+) #", times, re.M)  # the kernel the guest booted after the crash
if g and "tjournal" in g.group(1):
    pinned = line(r"^  PINNED: (.*)", "")
    kernel = "τ %s; bzImage md5 %s%s" % (line(r"^guest tau kernel: (.*)"), line(r"bzImage md5 (\w+)"),
                                         (". PINNED: " + pinned) if pinned else "")
else:
    kernel = "base %s" % line(r"^guest base kernel: (.*)")
harness = line(r"^harness: umbrella (.*?);")
pu = re.search(r"post_until_s=(\d+) post_load_s=(\d+)", times)

with tempfile.TemporaryDirectory() as td:
    tmp = Path(td)
    rep = subprocess.run([sys.executable, "-B", str(S / "c1_report.py"), str(tmp), str(D)],
                         capture_output=True, text=True).stdout
    row = next((r for r in rep.splitlines() if r.startswith("| pg") or r.startswith("| mysql")), "")
    series = next((tmp / "series").glob("*.csv"))
    rows, ev = [], []
    for r in csv.reader(open(series)):
        if r[0] == "t_s":
            continue
        if r[0].startswith("# "):
            k, v = r[0][2:].split()
            ev.append("%s %s" % (k, v))
            continue
        if -300 <= float(r[0]) <= 600:
            rows.append(",".join(r[:3]))

c = [x.strip() for x in row.split("|")[1:-1]]
names = ["config", "x", "kill (KST)", "TPS before (last 60 s)", "mount s", "τ replayed GB", "τ revoked GB", "τ files",
         "DB start s", "redo s", "PG replayed GB", "t90 s", "TPS post (last 60 s of the post-restart load)", "raw"]
vals = "\n".join("- %s: %s" % (n, v) for n, v in zip(names, c))
nl = sum(1 for x in rows if x.endswith(",load"))
npo = sum(1 for x in rows if x.endswith(",post"))
s = sum(float(x.split(",")[1]) for x in rows)
fault = sum(1 for ln in (D / "console.log").read_text(errors="replace").splitlines()
            if re.search(r"BUG:|WARNING:|Oops|Call Trace|soft lockup|hung_task|I/O error", ln)) \
    if (D / "console.log").exists() else -1
out = ["C1, %s: one trial (bench/scripts/sysbench/c1). Values only; n=1, no spread." % (c[0] if c else D.name), "",
       "Kernel (the guest after the crash): %s" % kernel,
       "Harness: umbrella %s." % harness,
       "Protocol: image restored, 600 s warm-up, qemu SIGKILL %s s into the load, reboot, mount, DB start, then the "
       "post-restart load until 600 s after the kill (%s). %s. Kernel log fault lines: %s." % (
           c[1] if len(c) > 1 else "?", ("post_load_s %s" % pu.group(2)) if pu else "no post-restart load", first,
           fault if fault >= 0 else "no console.log"),
       "", "Values:", vals, "", "Events (s from the kill): " + ", ".join(ev), "",
       "1 s series, -300 <= t_s <= 600 (0 = the kill): %d data rows (load %d, post %d), tps sum %.2f. No rows between "
       "the kill and the DB ready (guest down, recovering)." % (len(rows), nl, npo, s),
       "t_s,tps,phase"] + rows
Path(sys.argv[2]).write_text("\n".join(out) + "\n")
print("\n".join(out[:14]))
print("... %d series rows" % len(rows))
