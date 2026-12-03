#!/usr/bin/env python3
"""PROFILE=wb report (2026-12-03, Figure 11): one measured window's device writes split by kind.

Usage: wb_report.py <out prefix>   (the measurement's label path, e.g. <run dir>/<label>)
Reads <o>.wb (wb_split.bt's maps), <o>.wbinfo, <o>.inodes_begin/_end, <o>.wbtime, the device and DB
counters (<o>.io, with Innodb_* for MySQL; sysbench: <o>.pg_stat_io, <o>.pgstat, <o>.my_status for
what <o>.io lacks; TPC-C: <o>.pg_stat_io from wb_lib.sh), the throughput (sysbench <o>.log and the block's
_warmup.log; TPC-C the BenchBase results and the district snapshots).
Writes the report to stdout and <o>.wb.tsv (one row per item, for the paper side).

Kinds (both file systems): 1 data files written in place, 2 DB log written in place, 3 the journal
(jbd2 journal area / ZIL blocks), 4 file-system metadata outside the journal; files that are
neither data nor log (by profile_io.bt's name rules) are listed apart, as are writes the tracer
could not attribute. File classes by name: log = PG WAL segment (24 characters from "00000001"),
"#ib_redo*"; dwb = "*.dblwr"; data = PG relation file (name starts with 1-9), "*.ibd"; other."""
import csv, glob, os, re, sys

o = sys.argv[1]
base = os.path.basename(o)
rows = []  # (section, item, bytes or value, note)


def put(sec, item, val, note=''):
    rows.append((sec, item, val, note))


def read(p):
    return open(p, errors='replace').read() if os.path.exists(p) else ''


# --- wb_split.bt maps
maps = {}
for line in read(o + '.wb').splitlines():
    m = re.match(r'^@(\w+)(?:\[([^\]]*)\])?:\s+(-?\d+)\s*$', line)
    if m:
        key = tuple(int(x) for x in m.group(2).split(',')) if m.group(2) else ()
        maps.setdefault(m.group(1), {})[key] = int(m.group(3))
info = read(o + '.wbinfo')
fs = re.search(r'fs=(\S+)', info).group(1) if 'fs=' in info else '?'
is_zfs = fs.startswith('zfs')
objsets = {}  # objset id -> dataset
for m in re.finditer(r'^objsetid (\S+)\s+(\d+)$', info, re.M):
    objsets[int(m.group(2))] = m.group(1)


def fclass(path):
    n = os.path.basename(path)
    if n.startswith('#ib_redo') or (len(n) == 24 and n.startswith('00000001')):
        return 'log'
    if n.endswith('.dblwr'):
        return 'dwb'
    if n.endswith('.ibd') or n[:1] in '123456789':
        return 'data'
    return 'other'


# inode (or objset, object) -> class, the end inventory first, then the beginning's
cls = {}
for which in ('_end', '_begin'):
    for line in read(o + '.inodes' + which).splitlines():
        p = line.split(' ', 3)
        if len(p) < 4:
            continue
        key = (p[0], int(p[1]))
        cls.setdefault(key, fclass(p[3]))


def sum_map(name):
    return sum(maps.get(name, {}).values())


kinds = {'data': 0, 'log': 0, 'dwb': 0, 'other': 0, 'unknown': 0}
detail = {}
if not is_zfs:
    for (ino,), b in maps.get('bio_f', {}).items():
        kinds[cls.get(('ext4', ino), 'unknown')] += b
    journal = maps.get('bio_j', {}).get((), 0)
    meta = maps.get('bio_m', {}).get((), 0) + sum(b for (mode,), b in maps.get('bio_x', {}).items() if mode != 0)
    unattributed = maps.get('bio_x', {}).get((0,), 0)
    # inside the journal
    jl = {'data': 0, 'log': 0, 'dwb': 0, 'other': 0, 'unknown': 0}
    for (ino,), b in maps.get('jl_f', {}).items():
        jl[cls.get(('ext4', ino), 'unknown')] += b
    jl_meta = maps.get('jl_m', {}).get((), 0)
    jbs = maps.get('jbs', {}).get((), 4096) or 4096
    desc = maps.get('jd', {}).get((1,), 0) * jbs
    revoke = maps.get('jd', {}).get((5,), 0) * jbs
    commits = maps.get('jc', {}).get((), 0)
    commit_b = commits * jbs
    rest = journal - sum(jl.values()) - jl_meta - desc - revoke - commit_b
    detail['journal'] = [('data pages', jl['data']), ('DB log', jl['log']), ('dwb', jl['dwb']),
                         ('other files', jl['other']), ('files not in the inventory', jl['unknown']),
                         ('metadata blocks', jl_meta), ('descriptor blocks', desc), ('revoke blocks', revoke),
                         (f'commit blocks ({commits} commits)', commit_b),
                         ('journal superblock and the rest (area - the above)', rest)]
else:
    for (os_, ob, c), b in maps.get('zf', {}).items():
        k = cls.get((str(os_), ob), 'unknown')
        kinds[k] += b
        if c != 0:
            detail.setdefault('file block extra copies', 0)
    journal = sum_map('zzil')
    zind = maps.get('zind', {})
    zmeta = maps.get('zmeta', {})
    zlab = maps.get('zlab', {}).get((), 0)
    names = {2: 'object array', 5: 'bpobj', 7: 'space map header', 8: 'space map', 9: 'intent log',
             10: 'dnode', 11: 'objset', 12: 'DSL dir', 16: 'DSL dataset', 19: 'plain file',
             20: 'directory (ZAP)', 21: 'master node (ZAP)', 50: 'deadlist', 51: 'deadlist header',
             0xC3: 'uint64 metadata (new-style)', 0xC4: 'ZAP metadata (new-style)'}

    def tname(t):
        return names.get(t, f'type {t}' + (' (new-style)' if t & 0x80 else ''))
    # the three groups the paper asks for: indirect blocks, allocation (space maps), the rest
    grp = {'indirect blocks (level >= 1)': [0, 0], 'space maps (level 0)': [0, 0], 'other metadata (level 0)': [0, 0]}
    for (t, c), b in zind.items():
        grp['indirect blocks (level >= 1)'][0 if c == 0 else 1] += b
    for (t, c), b in zmeta.items():
        grp['space maps (level 0)' if t in (7, 8) else 'other metadata (level 0)'][0 if c == 0 else 1] += b
    detail['zfs_groups'] = grp
    meta_rows = []
    for title, mp in (('indirect (level >= 1)', zind), ('level 0', zmeta)):
        bytype = {}
        for (t, c), b in mp.items():
            bytype.setdefault(t, [0, 0, 0])
            bytype[t][0 if c == 0 else (1 if c in (1, 2) else 2)] += b
        for t, (b1, bx, bn) in sorted(bytype.items(), key=lambda kv: -sum(kv[1])):
            meta_rows.append((title, tname(t), b1, bx, bn))
    meta = sum(b for _, _, b1, bx, bn in meta_rows for b in (b1, bx, bn)) + zlab
    detail['zfs_meta'] = meta_rows
    detail['zlab'] = zlab
    detail['zil'] = sorted(((objsets.get(os_, str(os_)), c), b) for (os_, c), b in maps.get('zzil', {}).items())
    detail['file_copies'] = sum(b for (os_, ob, c), b in maps.get('zf', {}).items() if c != 0)
    unattributed = 0

bio_all = maps.get('bio_all', {}).get((), 0)

# --- device counter (the hidden multipath node when there is one): over the tracer's window
# (<o>.wbio, the sum check) and over the measurement (<o>.io, the ratio to the DB's data pages, as
# the reference runs)
def devbytes(p):
    dev = {}
    for line in read(p).splitlines():
        f = line.split()
        if len(f) > 10 and f[0] in ('begin', 'end') and re.match(r'nvme\d+c\d+n\d+$|nvme\d+n\d+$', f[3]):
            dev.setdefault(f[3], {})[f[0]] = int(f[10]) * 512
    for name in sorted(dev, key=lambda n: ('c' not in n, n)):
        d = dev[name]
        if 'begin' in d and 'end' in d and d['end'] > d['begin']:
            return d['end'] - d['begin'], name
    return None, None


devw, devname = devbytes(o + '.wbio')
devm, _ = devbytes(o + '.io')
if devw is None:
    devw, devname = devm, devname

# --- DB counters
db = {}
psi = read(o + '.pg_stat_io')
if psi:
    w = {}
    for line in psi.splitlines():
        p = line.strip().split('|')
        if len(p) >= 6 and p[2] == 'relation' and p[4].isdigit():
            w[p[0]] = w.get(p[0], 0) + int(p[4])
    if 'begin' in w and 'end' in w:
        db['data pages (pg_stat_io relation writes x 8 KiB)'] = (w['end'] - w['begin']) * 8192
kv = {}
for src in (read(o + '.io'), read(o + '.pgstat')):
    for line in src.splitlines():
        f = line.split()
        if f and f[0] in ('begin', 'end'):
            for k, v in re.findall(r'(\w+)=(\d+)', line):
                kv.setdefault(k, {})[f[0]] = int(v)
# <o>.my_status only for counters <o>.io lacks: its snapshots are taken before the tracer starts and
# after it stops, and InnoDB flushes while idle in between (12-04: 2.4-2.7 GB of pages before the
# measurement, 0.5-0.7 GB after), so <o>.io's Innodb_* (the device counter's own snapshots) are the
# ones that match the device bytes in the ratio
for line in read(o + '.my_status').splitlines():
    f = line.split()
    if len(f) == 3 and f[0] in ('begin', 'end') and f[2].isdigit():
        kv.setdefault(f[1], {}).setdefault(f[0], int(f[2]))


def delta(k):
    v = kv.get(k, {})
    return v['end'] - v['begin'] if 'begin' in v and 'end' in v else None


if delta('Innodb_pages_written') is not None:
    db['data pages (Innodb_pages_written x 16 KiB)'] = delta('Innodb_pages_written') * 16384
    db['redo written (Innodb_os_log_written)'] = delta('Innodb_os_log_written')
    db['Innodb_data_written'] = delta('Innodb_data_written')
if delta('wal_bytes') is not None:
    db['WAL generated (pg_stat_wal wal_bytes)'] = delta('wal_bytes')
vfs = {0: 'log', 1: 'dwb', 2: 'data', 3: 'other'}
for (t,), b in sorted(maps.get('db', {}).items()):
    db[f'DB writes to {vfs[t]} files (write_iter)'] = b
for (w,), b in sorted(maps.get('dbo', {}).items(), key=lambda kv: -kv[1])[:5]:
    nm = (w & 0xffffffffffffffff).to_bytes(8, 'little').split(b'\0')[0].decode('ascii', 'replace')
    db[f'  of the other files: names starting "{nm}"'] = b

# --- throughput
tput = {}
lg = read(o + '.log')
m = re.search(r'transactions:\s+(\d+)\s+\(([\d.]+) per sec', lg)
block = re.sub(r'_c\d+_r\d+$', '', base)
if m:  # sysbench
    tput['transactions'] = int(m.group(1)); tput['TPS (traced window)'] = float(m.group(2))
    wl = read(os.path.join(os.path.dirname(o), block + '_warmup.log'))
    tps = [float(x) for x in re.findall(r'\stps: ([\d.]+)', wl)]
    if len(tps) >= 30:
        tput['TPS (warm-up, last 300 s, untraced)'] = sum(tps[-30:]) / 30
else:  # TPC-C
    rc = glob.glob(os.path.join(o, '*.results.csv'))
    wc = glob.glob(os.path.join(os.path.dirname(o), block + '_warmup', '*.results.csv'))

    def col(p):
        return [(float(r['Time (seconds)']), float(r['Throughput (requests/second)'])) for r in csv.DictReader(open(p))]
    if rc:
        v = [x for t, x in col(rc[0]) if t < 300]
        tput['transactions'] = round(sum(v)); tput['TPS (traced window)'] = sum(v) / max(1, len(v))
    if wc:
        v = [x for t, x in col(wc[0]) if 300 <= t < 600]
        if v:
            tput['TPS (warm-up, last 300 s, untraced)'] = sum(v) / len(v)
    b, a = read(o + '.district_before'), read(o + '.district_after')
    if b and a:
        nb = {tuple(r.split()[:2]): int(r.split()[2]) for r in b.splitlines() if len(r.split()) >= 3}
        na = {tuple(r.split()[:2]): int(r.split()[2]) for r in a.splitlines() if len(r.split()) >= 3}
        tput['new orders (database)'] = sum(na[k] - nb[k] for k in na if k in nb)

# --- output
GB = 1e9
print(f'# {base}  ({fs}; wb_split.bt over the measured window)')
print()
tot = kinds['data'] + kinds['log'] + kinds['dwb'] + kinds['other'] + kinds['unknown'] + journal + meta + unattributed
trx = tput.get('transactions') or 0
no = tput.get('new orders (database)')
print('| kind | GB | % of device | KB per transaction' + (' | KB per new order' if no else '') + ' |')
print('|---|---:|---:|---:|' + ('---:|' if no else ''))


def line(name, b):
    pct = f'{100 * b / devw:.1f}' if devw else '-'
    kt = f'{b / 1024 / trx:.2f}' if trx else '-'
    kn = f' | {b / 1024 / no:.1f}' if no else ''
    print(f'| {name} | {b / GB:.2f} | {pct} | {kt}{kn} |')
    put('kind', name, b)


line('1 data files, in place', kinds['data'])
line('2 DB log, in place', kinds['log'])
line('3 journal (jbd2 area)' if not is_zfs else '3 journal (ZIL blocks)', journal)
line('4 file-system metadata outside the journal', meta)
line('other DB files, in place', kinds['other'])
line('dwb files, in place', kinds['dwb'])
line('files not in the inventory, in place', kinds['unknown'])
if not is_zfs:
    line('pages without an owner, outside the journal', unattributed)
line('**sum of the kinds**', tot)
print()
if not is_zfs:
    print('jbd2 journal area, split:')
    print()
    print('| inside the journal | GB | % of the area |')
    print('|---|---:|---:|')
    for name, b in detail['journal']:
        print(f'| {name} | {b / GB:.3f} | {100 * b / journal if journal else 0:.1f} |')
        put('journal', name, b)
else:
    print('ZFS metadata (kind 4) in three groups; "extra copies" = the 2nd/3rd DVA of the same block:')
    print()
    print('| group | first copy GB | extra copies GB |')
    print('|---|---:|---:|')
    for g, (b1, bx) in detail['zfs_groups'].items():
        print(f'| {g} | {b1 / GB:.3f} | {bx / GB:.3f} |')
        put('zfs_group', f'{g} / first copy', b1); put('zfs_group', f'{g} / extra copies', bx)
    print(f'| labels, uberblocks (no block pointer) | {detail["zlab"] / GB:.3f} | |')
    print()
    print('By DMU object type:')
    print()
    print('| level | DMU object type | first copy GB | extra copies GB | no DVA matched GB |')
    print('|---|---|---:|---:|---:|')
    for title, t, b1, bx, bn in detail['zfs_meta']:
        print(f'| {title} | {t} | {b1 / GB:.3f} | {bx / GB:.3f} | {bn / GB:.3f} |')
        put('zfs_meta', f'{title} / {t} / first copy', b1); put('zfs_meta', f'{title} / {t} / extra copies', bx)
        if bn:
            put('zfs_meta', f'{title} / {t} / no DVA matched', bn)
    print(f'| (no block pointer) | labels, uberblocks | {detail["zlab"] / GB:.3f} | | |')
    put('zfs_meta', 'labels and uberblocks', detail['zlab'])
    print()
    print('ZIL blocks by dataset: ' + ', '.join(f'{d} copy {c}: {b / GB:.2f} GB' for (d, c), b in detail['zil']))
    print(f'File blocks written as extra copies: {detail["file_copies"] / GB:.3f} GB')
print()
print('Database side (same window):')
print()
for k, v in db.items():
    print(f'- {k}: {v / GB:.2f} GB' + (f' ({v / 1024 / trx:.2f} KB/transaction)' if trx else ''))
    put('db', k, v)
for k, v in tput.items():
    print(f'- {k}: {v:,.1f}' if isinstance(v, float) else f'- {k}: {v:,}')
    put('throughput', k, v)
print()
print('Checks:')
print()
if devw:
    d = 100 * (tot / devw - 1)
    print(f'- sum of the kinds {tot / GB:.2f} GB vs the device counter ({devname}) {devw / GB:.2f} GB: {d:+.2f}% '
          f'({"within" if abs(d) <= 3 else "OUTSIDE"} 3%); all write bios {bio_all / GB:.2f} GB ({100 * (bio_all / devw - 1):+.2f}%)')
    put('check', 'device counter bytes', devw); put('check', 'sum of kinds vs device %', round(d, 2))
    put('check', 'write bios vs device %', round(100 * (bio_all / devw - 1), 2))
    rqw = maps.get('rq_w', {}).get((), 0)
    if rqw:
        print(f'- write requests issued on the device node {rqw / GB:.2f} GB ({100 * (rqw / devw - 1):+.2f}% vs the device counter)')
        put('check', 'write requests vs device %', round(100 * (rqw / devw - 1), 2))
    if is_zfs:
        res = bio_all - tot
        print(f'- ZFS: write bios minus the classified writes (aggregation gaps, writes past the vdev queue): {res / GB:.3f} GB ({100 * res / devw:+.2f}% of the device)')
        put('check', 'zfs bios minus classified writes', res)
        za, zr = maps.get('zagg', {}).get((), 0), maps.get('zreissue', {}).get((), 0)
        print(f'- ZFS queue (not in the kinds): aggregate I/Os {za / GB:.2f} GB, reissued single I/Os {zr / GB:.2f} GB')
        put('check', 'zfs aggregate io bytes', za); put('check', 'zfs reissued io bytes', zr)
    for k, v in db.items():
        if k.startswith('data pages') and devm:
            print(f'- device over the measurement {devm / GB:.2f} GB / {k}: {devm / v:.2f}' if v else f'- {k}: 0')
            put('check', f'device (measurement) / {k}', round(devm / v, 3) if v else None)
t1, t0 = tput.get('TPS (traced window)'), tput.get('TPS (warm-up, last 300 s, untraced)')
if t1 and t0:
    print(f'- TPS traced {t1:,.1f} vs the warm-up\'s last 300 s {t0:,.1f}: {100 * (t1 / t0 - 1):+.1f}%')
    put('check', 'TPS traced vs warm-up last 300 s %', round(100 * (t1 / t0 - 1), 2))
if 'files not in the inventory' in str(rows) and kinds['unknown'] > 0.01 * (devw or 1):
    print(f'- NOTE: {kinds["unknown"] / GB:.2f} GB went to files missing from both inventories')

with open(o + '.wb.tsv', 'w') as f:
    f.write('section\titem\tvalue\tnote\n')
    for r in rows:
        f.write('\t'.join('' if x is None else str(x) for x in r) + '\n')
