#!/usr/bin/env python3
"""The overwrite share from ow_share.bt's output (§6.3 tab:overwrite-share, the user's definition of 2026-12-03).

ratio = bytes written to blocks already mapped written when the write began / all bytes written to the tau
files (PostgreSQL relation main forks, MySQL *.ibd, undo, ibdata; on a kernel without tau, every file the
tracer saw). Classes (ow_share.bt): 0 written, 1 new (hole or past EOF), 2 delayed, 3 unwritten; 4 unmapped,
5 nobh, 6 multi cannot be told apart and are reported as odd (none expected).

Usage: ow_report.py <file.ow> [...]                 table per file kind and total, then one OW line per file
       ow_report.py --expect 1|0 <file.ow> [...]   the counter's check: every file must hold writes, no odd
                                                    bytes, and its ratio exactly the expected one (exit 1 if not)
       ow_report.py --json <file.ow>               the totals as JSON
"""
import json
import re
import sys

CLASSES = ['written', 'new', 'delayed', 'unwritten', 'unmapped', 'nobh', 'multi']
ODD = ('unmapped', 'nobh', 'multi')


def kind(name):
    if re.fullmatch(r'\d+(\.\d+)?', name):
        return 'pg_main'
    if re.fullmatch(r'\d+_(fsm|vm|init)(\.\d+)?', name):
        return 'pg_otherfork'
    if name.endswith('.ibd'):
        return 'ibd'
    if re.fullmatch(r'undo_\d+', name) or name.endswith('.ibu'):
        return 'undo'
    if re.fullmatch(r'ibdata\d*', name):
        return 'ibdata'
    return 'other'


def load(path):
    b, n, names = {}, {}, {}
    seen_end = False
    with open(path, errors='replace') as f:
        for line in f:
            m = re.match(r'^@([bn])\[(\d+), (\d+)\]: (\d+)$', line)
            if m:
                (b if m.group(1) == 'b' else n)[(int(m.group(2)), int(m.group(3)))] = int(m.group(4))
                seen_end = True
                continue
            m = re.match(r'^@name\[(\d+)\]: (.*)$', line)
            if m:
                names[int(m.group(1))] = m.group(2).strip()
    return b, n, names, seen_end


def summarize(path):
    b, n, names, _ = load(path)
    per = {}
    for (ino, c), v in b.items():
        k = kind(names.get(ino, '?'))
        d = per.setdefault(k, {cl: [0, 0] for cl in CLASSES})
        d[CLASSES[c]][0] += v
        d[CLASSES[c]][1] += n.get((ino, c), 0)
    tot = {cl: [sum(per[k][cl][0] for k in per), sum(per[k][cl][1] for k in per)] for cl in CLASSES}
    files = len({ino for ino, _ in b})
    return per, tot, files


def ratio(d):
    allb = sum(v[0] for v in d.values())
    return (d['written'][0] / allb if allb else None), allb


def fmt_row(label, d):
    r, allb = ratio(d)
    odd = sum(d[c][0] for c in ODD)
    cells = [label, f"{d['written'][0]:,}", f"{allb:,}", '-' if r is None else f'{r:.4f}',
             f"{d['new'][0]:,}", f"{d['delayed'][0]:,}", f"{d['unwritten'][0]:,}", f'{odd:,}']
    return '| ' + ' | '.join(cells) + ' |'


def main(argv):
    expect = None
    as_json = False
    args = argv[1:]
    if args[:1] == ['--expect']:
        expect = float(args[1])
        args = args[2:]
    elif args[:1] == ['--json']:
        as_json = True
        args = args[1:]
    if not args:
        print(__doc__)
        return 2
    bad = 0
    for path in args:
        try:
            per, tot, files = summarize(path)
        except OSError as e:
            print(f'{path}: {e}')
            bad += 1
            continue
        r, allb = ratio(tot)
        odd = sum(tot[c][0] for c in ODD)
        line = (f'OW {path}: files={files} written_bytes={tot["written"][0]} all_bytes={allb} '
                f'ratio={"-" if r is None else f"{r:.6f}"} new={tot["new"][0]} delayed={tot["delayed"][0]} '
                f'unwritten={tot["unwritten"][0]} odd={odd} calls={sum(v[1] for v in tot.values())}')
        if as_json:
            print(json.dumps({'file': path, 'files': files, 'written_bytes': tot['written'][0], 'all_bytes': allb,
                              'ratio': r, 'by_class': {c: tot[c][0] for c in CLASSES},
                              'by_kind': {k: {c: per[k][c][0] for c in CLASSES} for k in sorted(per)}}))
            continue
        if expect is not None:
            ok = allb > 0 and odd == 0 and r == expect
            print(f'{"PASS" if ok else "FAIL"} expect {expect:g}: {line}')
            bad += not ok
            continue
        print(f'### {path}\n')
        print('| files | written B (numerator) | all B (denominator) | ratio | new B | delayed B | unwritten B | odd B |')
        print('|---|---:|---:|---:|---:|---:|---:|---:|')
        for k in sorted(per):
            print(fmt_row(k, per[k]))
        print(fmt_row('**all**', tot))
        print(f'\n{line}\n')
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
