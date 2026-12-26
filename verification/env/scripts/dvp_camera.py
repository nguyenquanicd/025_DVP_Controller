#!/usr/bin/env python3
"""dvp_camera.py - run m_dvp_controller against two public camera models, used unmodified.
The models are third-party files under their own licences (cam_vip.sv: SHL-0.51; simul_sensor12bits.v: GPL-3.0-or-later). They are not stored in this
repository: `fetch` downloads them at a pinned commit and checks every SHA-256; the other commands refuse a file whose hash differs.
Usage: python dvp_camera.py fetch --cam-dir DIR
       python dvp_camera.py run   --cam-dir DIR --out DIR [--only CONFIG ...] [--jobs N] [--rtl DIR --define DV_BASE_RTL]
"""
import argparse, json, os, shutil, sys, tempfile, urllib.request
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import dvp_regress as R

_P = 'https://raw.githubusercontent.com/pulp-platform/pulpissimo/bfc3d9a1ef72443464509a22d948f0a6f5b65b4c/target/sim/vip/camera/'
_E = 'https://raw.githubusercontent.com/Elphel/x393/5cc1817cf4eefaa2cb65a1ea1f4a82223348c758/'
FILES = {   # local path: (url, sha256)
    'pulp/cam_vip.sv': (_P + 'cam_vip.sv', '09b0108a018c6b7783451f9775cacdc0f27ff61b0caf3f0eb920fe9caafdc656'),
    'pulp/rtl/vip/camera/img/frame0.img': (_P + 'img/frame0.img', 'a94ae0f7ff5576b6f50357a2441c469d7054c5b1966d21629a92330d0e9a50d5'),
    'pulp/rtl/vip/camera/img/frame1.img': (_P + 'img/frame1.img', 'abc32449bc097665dffdc580ac6db8438716da9da403415a05bef7d277c77067'),
    'elphel/simul_sensor12bits.v': (_E + 'simulation_modules/simul_sensor12bits.v', 'd42bd1fe37f0858961bb97c91ad18c38ac4723b4fa788dc9fd6674077313420f'),
    'elphel/input_data/img260x260x12b.dat': (_E + 'input_data/img260x260x12b.dat', 'fb8716a8a009e9ce27eb7d02f7385342bab4b358f30349144b64359955982d37'),
}
BFM = [os.path.join(R.ENVD, 'bfm', 'dv_apb_requester.sv'), os.path.join(R.ENVD, 'tb', 'tb_dvp_camera.sv')]
S, V, L = 't_dvp_camera_stream', 't_dvp_camera_overflow', 't_dvp_camera_legacy'
# RATIO100 = APB / PCLK frequency x 100: 1000 is 10 MHz, 417 is 24 MHz, 208 is 48 MHz with a 100 MHz APB
# a case is (test, mode, ratio, memory cycles per word, packing, complete frames, watermark); the FIFO holds 32 pixels = 8 packed words of four
# pixels or 16 packed words of two pixels, so the watermark leaves room for the DMA latency
CONFIGS = {
    'cam_pulp':     (['P_CAM=0', 'P_W=8', 'P_EDGE=1', 'P_VS=1', 'P_HR=1'],
                     [(S, 0, 417, 6, 1, 2, 4), (S, 1, 417, 6, 1, 2, 4), (S, 0, 208, 0, 1, 1, 5), (S, 0, 1000, 4, 0, 1, 16), (V, 0, 417, 4, 1, 1, 4), (V, 1, 417, 4, 1, 1, 4), (L, 0, 833, 6, 0, 1, 8)]),
    'cam_pulp_e0':  (['P_CAM=0', 'P_W=8', 'P_EDGE=0', 'P_VS=0', 'P_HR=0'], [(S, 0, 417, 6, 1, 1, 4), (S, 1, 417, 6, 1, 1, 4)]),
    'cam_elphel12': (['P_CAM=1', 'P_W=12', 'P_EDGE=1', 'P_VS=1', 'P_HR=1'],
                     [(S, 0, 417, 3, 1, 2, 8), (S, 1, 417, 3, 1, 2, 8), (S, 0, 250, 0, 1, 2, 8), (V, 0, 417, 2, 1, 1, 8), (V, 1, 417, 2, 1, 1, 8)]),
    'cam_elphel10': (['P_CAM=1', 'P_W=10', 'P_EDGE=0', 'P_VS=0', 'P_HR=1'], [(S, 0, 417, 3, 1, 1, 8), (S, 1, 417, 3, 1, 1, 8)]),
}


def check(cam):
    bad = [f for f, (_, h) in FILES.items() if not os.path.exists(os.path.join(cam, f)) or R.sha256(os.path.join(cam, f)) != h]
    if bad:
        sys.exit('camera files missing or changed: %s (run: dvp_camera.py fetch)' % ', '.join(bad))


def fetch(cam):
    for f, (url, h) in FILES.items():
        p = os.path.join(cam, f); os.makedirs(os.path.dirname(p), exist_ok=True)
        if not os.path.exists(p):
            with urllib.request.urlopen(url, timeout=100) as r, open(p, 'wb') as o:
                shutil.copyfileobj(r, o)
    os.makedirs(os.path.join(cam, 'pulp', 'run'), exist_ok=True)   # cam_vip opens <VSIM_PATH>/../rtl/vip/camera/img
    check(cam); print('camera files present, every SHA-256 matches')


def build(cfg, cam, mdir, log, rtl=R.RTL, defines=(), extra=()):
    fwd = lambda *p: os.path.join(cam, *p).replace('\\', '/')
    root = mdir + '_root.sv'
    with open(root, 'w') as f:                                     # simul_sensor12bits reads its image below ROOTPATH
        f.write('`define ROOTPATH "%s"\n' % fwd('elphel'))
    argv = R.vl_common('tb_dvp_camera', mdir) + list(extra) + ['+define+' + d for d in defines] + ['-G' + d for d in CONFIGS[cfg][0]]
    argv += [root, fwd('pulp', 'cam_vip.sv'), fwd('elphel', 'simul_sensor12bits.v'), '-f', 'filelist.f'] + BFM
    return R.run(argv, rtl, log, 3600, 'camera build ' + cfg)[0]


def plusargs(cfg, case, cam, dump=''):
    t, mode, ratio, mem, pack, frames, wm = case
    fwd = lambda *p: os.path.join(cam, *p).replace('\\', '/')
    img = [fwd('pulp', 'rtl/vip/camera/img/frame0.img'), fwd('pulp', 'rtl/vip/camera/img/frame1.img')] if 'pulp' in cfg else [fwd('elphel', 'input_data/img260x260x12b.dat'), '']
    a = ['+TEST=' + t, '+MODE=%d' % mode, '+RATIO100=%d' % ratio, '+MEM=%d' % mem, '+PACK=%d' % pack, '+FRAMES=%d' % frames, '+WM=%d' % wm, '+IMG0=' + img[0], '+IMG1=' + img[1],
         '+VSIM_PATH=' + fwd('pulp', 'run'), '+AFIFO_MSYNC_SEED=1', '+AFIFO_MSYNC_EN=1', '+RSTSYNC_MSYNC_SEED=1', '+RSTSYNC_MSYNC_EN=1']
    return a + (['+DUMP=' + dump.replace('\\', '/')] if dump else [])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('cmd', choices=('fetch', 'run')); ap.add_argument('--cam-dir', required=True); ap.add_argument('--out'); ap.add_argument('--only', nargs='*')
    ap.add_argument('--jobs', type=int, default=1); ap.add_argument('--rtl', default=R.RTL); ap.add_argument('--define', action='append', default=[])
    a = ap.parse_args(); R.allowed_jobs(a.jobs); cam = os.path.abspath(a.cam_dir)
    if a.cmd == 'fetch':
        return fetch(cam)
    check(cam); os.makedirs(a.out, exist_ok=True); rows = []
    tmp = tempfile.mkdtemp(prefix='dvp_cam_')
    try:
        for cfg in a.only or CONFIGS:
            m = os.path.join(tmp, cfg)
            if build(cfg, cam, m, os.path.join(a.out, cfg + '_build.log'), a.rtl, a.define) != 0:
                rows.append({'config': cfg, 'result': 'BUILD_FAIL'}); print(cfg, 'BUILD_FAIL', flush=True); continue

            def one(ic, cfg=cfg, m=m):
                i, c = ic; tag = '%s_%d_%s_m%d_r%d' % (cfg, i, c[0], c[1], c[2]); log = os.path.join(a.out, tag + '.log')
                R.run([os.path.join(m, 'Vtb_dvp_camera.exe')] + plusargs(cfg, c, cam, os.path.join(a.out, tag + '.ppm') if i == 0 else ''), a.out, log, 3600, tag)
                p = R.parse_log(log); r = {'config': cfg, 'test': c[0], 'mode': c[1], 'pclk_mhz_at_100_mhz_apb': round(10000.0 / c[2], 1), 'mem_cycles': c[3], 'pack': c[4], 'watermark': c[6], 'checks': p['checks'], 'errors': p['errors'], 'result': p['result']}
                print(tag, r['result'], r['checks'], flush=True); return r
            with ThreadPoolExecutor(a.jobs) as ex:
                rows += list(ex.map(one, enumerate(CONFIGS[cfg][1])))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    json.dump(rows, open(os.path.join(a.out, 'camera_results.json'), 'w'), indent=1)
    n = sum(r['result'] == 'PASS' for r in rows); print('CAMERA %d/%d PASS' % (n, len(rows)))
    return 0 if n == len(rows) else 1


if __name__ == '__main__':
    sys.exit(main())
