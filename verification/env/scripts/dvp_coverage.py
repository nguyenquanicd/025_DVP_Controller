#!/usr/bin/env python3
"""dvp_coverage.py - code coverage (Verilator line, branch and toggle points) of the DVP RTL, merged over the regression configurations and the camera models.
Each configuration is built with --coverage and run; the points are merged by file, line, construct and instance, whatever the top testbench is.
Results: coverage_summary.json / .txt (raw numbers, and numbers after the reviewed exclusions) and coverage_uncovered.txt (every open point).
Exclusions: env/config/coverage_exclusions.csv, one reason per rule; an excluded point that was hit is reported as an error (the reason would be wrong).
Usage: python dvp_coverage.py --out DIR [--cam-dir DIR] [--jobs N] [--only cfg,cfg] [--reuse]   (--reuse: merge the point files already in DIR/points)
"""
import argparse, csv, json, os, re, shutil, sys, tempfile
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import dvp_regress as R
import dvp_camera as CAM

BRANCH_KINDS = {'if', 'else', 'elsif', 'case', 'cond', 'branch'}
CONFIGS = ['base', 'w10e1v0', 'f_d8', 'f_d32', 'f_d64', 'f_w10', 'f_w12', 'scan', 'cam_pulp', 'cam_elphel12']
EXCL = os.path.join(R.ENVD, 'config', 'coverage_exclusions.csv')


def parse_dat(path, pts):
    for line in open(path, encoding='utf-8', errors='replace'):
        if not line.startswith('C '):
            continue
        body, _, count = line[3:].rpartition("' ")
        kv = dict(i.split('\x02', 1) for i in body.split('\x01') if '\x02' in i)
        inst = re.sub(r'^(TOP\.)?tb_dvp_(controller|frame|camera|scan)', 'tb', kv.get('h', ''))
        page = kv.get('page', '').split('/')[0]
        key = (os.path.basename(kv.get('f', '?').replace('\\', '/')), int(kv.get('l', '0') or 0), int(kv.get('n', '0') or 0), page, kv.get('o', ''), inst, kv.get('S', ''))
        pts[key] = pts.get(key, 0) + int(count)


def metric_of(page, o):
    if page.startswith('v_toggle'):
        return 'toggle'
    if o in BRANCH_KINDS or page.startswith('v_branch'):
        return 'branch'
    return 'line' if page.startswith('v_line') else None


def one_config(cfg, a, tmp):
    mdir = os.path.join(tmp, cfg); log = os.path.join(a.out, 'build_%s.log' % cfg)
    if cfg.startswith('cam_'):
        rc = CAM.build(cfg, a.cam_dir, mdir, log, extra=['--coverage']); top = 'tb_dvp_camera'
        cases = [(c[0], 1, CAM.plusargs(cfg, c, a.cam_dir)) for c in CAM.CONFIGS[cfg][1]]
    else:
        top, src, d, cc = R.build_plan(cfg)
        rc, _ = R.run(R.vl_common(top, mdir) + ['--coverage'] + ['-G' + x for x in d] + ['-f', 'filelist.f'] + src, R.RTL, log, 3600, 'coverage build ' + cfg)
        cases = [(t, s, ['+TEST=' + t, '+SEED=%d' % s, '+TIMEOUT_NS=2000000', '+AFIFO_MSYNC_SEED=%d' % s, '+AFIFO_MSYNC_EN=1', '+RSTSYNC_MSYNC_SEED=%d' % s, '+RSTSYNC_MSYNC_EN=1'] + x) for t, s, x in cc]
    if rc != 0:
        print(cfg, 'BUILD_FAIL', flush=True); return cfg, len(cases), 0
    pts, good = {}, 0
    for i, (t, s, args) in enumerate(cases):
        cwd = os.path.join(tmp, '%s_c%d' % (cfg, i)); os.makedirs(cwd); dat = os.path.join(cwd, 'cov.dat'); lp = os.path.join(cwd, 'sim.log')
        R.run([os.path.join(mdir, 'V%s.exe' % top), '+verilator+coverage+file+' + dat.replace('\\', '/')] + args, cwd, lp, 3600, 'coverage case %s %s s%d' % (cfg, t, s))
        res = R.parse_log(lp)['result']; good += res == 'PASS'
        if res != 'PASS':
            print('  %s %s s%d %s' % (cfg, t, s, res), flush=True)
        if os.path.exists(dat):
            parse_dat(dat, pts)
        shutil.rmtree(cwd, ignore_errors=True)
    os.makedirs(os.path.join(a.out, 'points'), exist_ok=True)
    json.dump({'cases': len(cases), 'pass': good, 'points': [list(k) + [v] for k, v in pts.items()]}, open(os.path.join(a.out, 'points', cfg + '.json'), 'w'))
    print('%s %d/%d PASS' % (cfg, good, len(cases)), flush=True)
    return cfg, len(cases), good


def main():
    ap = argparse.ArgumentParser(); ap.add_argument('--out', required=True); ap.add_argument('--cam-dir'); ap.add_argument('--jobs', type=int, default=1)
    ap.add_argument('--only'); ap.add_argument('--reuse', action='store_true'); a = ap.parse_args(); R.allowed_jobs(a.jobs)
    a.out = os.path.abspath(a.out); os.makedirs(a.out, exist_ok=True)
    cfgs = a.only.split(',') if a.only else [c for c in CONFIGS if a.cam_dir or not c.startswith('cam_')]
    if a.cam_dir:
        a.cam_dir = os.path.abspath(a.cam_dir); CAM.check(a.cam_dir)
    if not a.reuse:
        tmp = tempfile.mkdtemp(prefix='dvp_cov_')
        try:
            with ThreadPoolExecutor(a.jobs) as ex:
                list(ex.map(lambda c: one_config(c, a, tmp), cfgs))
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
    pts, runs = {}, {}
    for f in sorted(os.listdir(os.path.join(a.out, 'points'))):
        j = json.load(open(os.path.join(a.out, 'points', f))); runs[f[:-5]] = '%d/%d' % (j['pass'], j['cases'])
        for p in j['points']:
            pts[tuple(p[:-1])] = pts.get(tuple(p[:-1]), 0) + p[-1]
    rules = list(csv.DictReader(open(EXCL, encoding='utf-8'))) if os.path.exists(EXCL) else []
    for r in rules:
        r['used'] = 0; r['hit'] = 0
    owned = lambda b: b.startswith('m_dvp_') or b == 'm_vlsit_csr_dvp.sv'          # RTL of this IP; the FIFO, synchronizer and cell libraries have their own projects
    raw, adj = defaultdict(lambda: [0, 0]), defaultdict(lambda: [0, 0]); files = defaultdict(lambda: defaultdict(lambda: [0, 0, 0])); opened = []
    for (base, l, n, page, o, inst, s), c in pts.items():
        m = metric_of(page, o)
        if m is None or not owned(base):
            continue
        raw[m][0] += c > 0; raw[m][1] += 1; fm = files[base][m]
        ex = next((r for r in rules if r['file'] == base and r['metric'] == m and (re.fullmatch(r['construct'], o) or re.fullmatch(r['construct'], '%s@%d' % (o, l)))), None)
        if ex is not None:
            ex['used'] += 1; ex['hit'] += c > 0
        if ex is not None and c == 0:
            fm[2] += 1; continue
        adj[m][0] += c > 0; adj[m][1] += 1; fm[0] += c > 0; fm[1] += 1
        if c == 0:
            opened.append((base, l, m, o, inst))
    pct = lambda v: round(100.0 * v[0] / v[1], 2) if v[1] else None
    for t in (raw, adj):
        t['all'] = [sum(t[m][i] for m in ('line', 'branch', 'toggle')) for i in (0, 1)]
    out = {'configurations': runs, 'raw': {m: {'covered': v[0], 'total': v[1], 'percent': pct(v)} for m, v in raw.items()},
           'after_exclusions': {m: {'covered': v[0], 'total': v[1], 'percent': pct(v)} for m, v in adj.items()},
           'exclusion_rules': [{k: r[k] for k in ('file', 'metric', 'construct', 'reason', 'used')} for r in rules]}
    json.dump(out, open(os.path.join(a.out, 'coverage_summary.json'), 'w', encoding='utf-8'), indent=1)
    with open(os.path.join(a.out, 'coverage_summary.txt'), 'w', encoding='utf-8') as f:
        f.write('DVP-owned RTL, Verilator coverage; passing cases per configuration: %s\n' % ', '.join('%s %s' % x for x in runs.items()))
        for name, t in (('raw', raw), ('after exclusions', adj)):
            for m in ('line', 'branch', 'toggle', 'all'):
                f.write('%-17s %-7s %5d / %-5d %6.2f %%\n' % (name, m, t[m][0], t[m][1], pct(t[m]) or 0))
        for b, ms in sorted(files.items()):
            f.write('%-28s %s\n' % (b, '  '.join('%s %d/%d (excluded %d)' % (m, v[0], v[1], v[2]) for m, v in sorted(ms.items()))))
    with open(os.path.join(a.out, 'coverage_uncovered.txt'), 'w', encoding='utf-8') as f:
        for x in sorted(set(opened)):
            f.write('%-28s %5d %-7s %-40s %s\n' % x)
    print(open(os.path.join(a.out, 'coverage_summary.txt'), encoding='utf-8').read())
    wrong = [r for r in rules if r['used'] == 0 or r['hit'] > 0]
    for r in wrong:
        print('EXCLUSION RULE matches no point, or a point that was hit:', r['file'], r['construct'], 'hit', r['hit'])
    return 1 if wrong else 0


if __name__ == '__main__':
    sys.exit(main())
