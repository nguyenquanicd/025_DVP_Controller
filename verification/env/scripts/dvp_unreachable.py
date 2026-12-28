#!/usr/bin/env python3
"""dvp_unreachable.py - prove every coverage exclusion. Each `proof` expression of env/config/coverage_exclusions.csv is added as an assertion to a temporary
copy of its RTL file; Yosys proves all of them on the flattened IP by temporal induction, with every clock free (clk2fflogic) and the system reset active first.
An exclusion without a proof is refused. A deliberately false assertion is checked first, so a vacuous setup cannot pass.
Usage: python dvp_unreachable.py --out DIR [--config 8,32]   (data width, FIFO depth)
"""
import argparse, collections, csv, os, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import dvp_regress as R


def prove(tmp, rows, width, depth, log, false_check, tag):
    rtl = os.path.join(tmp, tag); shutil.rmtree(rtl, ignore_errors=True); shutil.copytree(R.RTL, rtl)
    by = collections.defaultdict(list)
    for r in rows:
        by[r['file']].append(r['proof'])
    for f, ex in by.items():
        p = os.path.join(rtl, 'csr' if f.startswith('m_vlsit_csr') else '', f); t = open(p, encoding='utf-8').read(); i = t.rindex('endmodule')
        if false_check and f == 'm_vlsit_csr_dvp.sv':
            ex = ["reg_addr[2] == 1'b0"]                                    # one access to address 4 breaks it: this must fail
        elif false_check:
            continue
        t = t[:i] + ''.join("  always_comb assert (%s);\n" % e for e in dict.fromkeys(ex)) + t[i:]; open(p, 'w', encoding='utf-8').write(t)
    root = os.path.dirname(R.IP).replace('\\', '/'); files = []
    for l in open(os.path.join(rtl, 'filelist.f')):
        l = l.strip()
        if l and not l.startswith('#'):
            files.append(root + '/' + l[6:] if l.startswith('../../') else rtl.replace('\\', '/') + '/' + l)
    cells = root + '/000_Common/rtl_cells/'; have = {os.path.basename(f) for f in files}; files += [cells + f for f in sorted(os.listdir(cells)) if f.endswith('.sv') and 'SRAM' not in f and f not in have]
    ys = os.path.join(tmp, tag + '.ys')
    # the memories are removed: their read data become free two-valued inputs, which can only make a proof harder, never easier
    with open(ys, 'w') as f:
        f.write('read_verilog -sv -formal -DVLSIT_SYNTHESIS %s\nchparam -set PARA_FIFO_DEPTH %d -set PARA_DVP_DATA_W %d m_dvp_controller\n' % (' '.join(files), depth, width))
        f.write('prep -flatten -top m_dvp_controller\ndelete -port o:*\ndelete t:$mem*\nsetundef -undriven -expose\nopt -purge\nchformal -lower\nclk2fflogic\nopt -purge\nstat\n')
        f.write('sat -verify -tempinduct -prove-asserts -set-at 1 i_rst_n_sys 0 -maxsteps 24 -seq 1 m_dvp_controller\n')
    env = R.tool_env(); env['PATH'] = os.pathsep.join([R.TOOLS['oss_bin'], R.TOOLS['oss_lib'], os.path.join(env['SystemRoot'], 'System32')])
    with open(log, 'w') as o:
      try:
        subprocess.run([os.path.join(R.TOOLS['oss_bin'], 'yosys.exe'), '-s', ys], cwd=tmp, env=env, stdout=o, stderr=subprocess.STDOUT, timeout=300)
      except subprocess.TimeoutExpired:
        return 'NO VERDICT'
    text = open(log, errors='replace').read()                  # the verdict is the message of the solver, never the exit code
    if 'Induction step proven: SUCCESS!' in text:
        return 'PROVEN'
    return 'REFUTED' if 'SAT temporal induction proof finished - model found for base case: FAIL!' in text else 'NO VERDICT'


def main():
    ap = argparse.ArgumentParser(); ap.add_argument('--out', required=True); ap.add_argument('--config', action='append'); ap.add_argument('--jobs', type=int, default=1); a = ap.parse_args(); R.allowed_jobs(a.jobs); os.makedirs(a.out, exist_ok=True)
    rows = list(csv.DictReader(open(os.path.join(R.ENVD, 'config', 'coverage_exclusions.csv'), encoding='utf-8')))
    bad = [r['file'] + ' ' + r['construct'] for r in rows if not (r['proof'] or '').strip()]
    if bad:
        sys.exit('exclusions without a proof: %s' % bad)
    tmp = tempfile.mkdtemp(prefix='dvp_unr_'); rc = 0
    try:
        for c in a.config or ['8,32']:
            w, d = map(int, c.split(','))
            uniq = {}
            for r in rows:
                uniq.setdefault((r['file'], r['proof']), r)
            jobs = [('false', rows, True)] + [('e%02d' % k, [r], False) for k, r in enumerate(uniq.values())]   # one run per expression: small cones, one verdict each
            one = lambda j: prove(tmp, j[1], w, d, os.path.join(a.out, '%s_%d_%d.log' % (j[0], w, d)), j[2], j[0])
            with ThreadPoolExecutor(a.jobs) as ex:
                for j, v in zip(jobs, ex.map(one, jobs)):
                    good = v == ('REFUTED' if j[2] else 'PROVEN'); rc |= not good
                    print('W%d D%d %-9s %-4s %s' % (w, d, v, 'ok' if good else 'BAD', 'deliberately false assertion' if j[2] else j[1][0]['file'] + ': ' + j[1][0]['proof']), flush=True)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return int(rc)


if __name__ == '__main__':
    sys.exit(main())
