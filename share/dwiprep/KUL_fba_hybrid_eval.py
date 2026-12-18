#!/usr/bin/env python3
"""KUL_fba_hybrid_eval.py -- QC of KUL_dwiprep_group_fba.sh -m hybrid: FOD-only vs hybrid warps, per subject.

Usage: KUL_fba_hybrid_eval.py <fba_dir> <jobs> <threads> "<template IDs>" ID [ID ...]
Writes <fba_dir>/template/hybrid/hybrid_eval.tsv and hybrid_eval_summary.txt.

Each subject's FOD (reoriented), GM map and T1 are put in template space with (a) the FOD warp alone
(subject2template_warp_fodonly.mif) and (b) the hybrid warp (subject2template_warp.mif), and compared with the
template made the same way:
  wm_ang_med  median angle between the subject's and the template's first FOD peak in WM (template l=0 > 0.2 in
              both templates): the fibre orientations must not get worse with the hybrid warp
  wm_lt20     % of those WM voxels within 20 degrees
  gm_r        correlation of the subject's GM map with the GM template inside the template mask (cortex)
  t1_r        correlation of the subject's T1 with the T1 template (FOD-only: median of the FOD-warped T1s;
              hybrid: median of the hybrid-warped T1s) inside the T1 registration mask
Template subjects are in the templates they are compared with, in both columns alike.
"""
import sys, os, subprocess, tempfile, shutil
from multiprocessing import Pool
import numpy as np, nibabel as nib

fba, jobs, thr = sys.argv[1], int(sys.argv[2]), sys.argv[3]
tids = set(sys.argv[4].split()); ids = sys.argv[5:]
T = f'{fba}/template'; H = f'{T}/hybrid'; S = f'{fba}/subjects'
TPL = {'fod': dict(fod=f'{H}/fod_template.mif', gm=f'{H}/gm_template.mif', t1=f'{H}/t1/T1_template_init.nii.gz'),
       'hyb': dict(fod=f'{T}/wmfod_template.mif', gm=f'{H}/gm_template_hybrid.mif', t1=f'{T}/T1_template.nii.gz')}
DEF = {'fod': 'subject2template_warp_fodonly.mif', 'hyb': 'subject2template_warp.mif'}
T1S = {'fod': f'{H}/t1', 'hyb': f'{H}/t1_hybrid'}
tmp = tempfile.mkdtemp(prefix='fba_hybeval_', dir=H)


def mr(*a):
    subprocess.run([str(x) for x in a] + ['-quiet', '-force', '-nthreads', thr], check=True)


def nii(f):   # .mif -> numpy, through a temporary .nii inside tmp
    if f.endswith('.mif'):
        fd, out = tempfile.mkstemp(suffix='.nii', dir=tmp); os.close(fd)
        mr('mrconvert', f, out)
        a = np.asarray(nib.load(out).dataobj, dtype=np.float32); os.remove(out); return a
    return np.asarray(nib.load(f).dataobj, dtype=np.float32)


def corr(x, y):   # Pearson r over the voxels finite in both
    ok = np.isfinite(x) & np.isfinite(y)
    return float(np.corrcoef(x[ok], y[ok])[0, 1])


def unit(p):
    n = np.linalg.norm(p, axis=-1, keepdims=True)
    return np.where(n > 0, p / np.where(n > 0, n, 1), np.nan)


def one(s):
    d = f'{tmp}/{s}'; os.makedirs(d, exist_ok=True); r = {'ID': s, 'template': 'yes' if s in tids else 'no'}
    for k in TPL:
        df = f'{S}/{s}/{DEF[k]}'
        mr('mrtransform', f'{S}/{s}/wmfod_norm.mif', '-warp', df, '-reorient_fod', 'yes', f'{d}/f_{k}.mif')
        mr('sh2peaks', f'{d}/f_{k}.mif', '-num', 1, '-mask', f'{tmp}/wm.mif', f'{d}/pk_{k}.mif')
        os.remove(f'{d}/f_{k}.mif')
        p = unit(nii(f'{d}/pk_{k}.mif'))[WM]; t = TPK[k]
        ok = np.isfinite(p).all(1) & np.isfinite(t).all(1)
        ang = np.degrees(np.arccos(np.clip(np.abs((p[ok] * t[ok]).sum(1)), 0, 1)))
        r[f'wm_ang_med_{k}'] = float(np.median(ang)); r[f'wm_lt20_{k}'] = float(np.mean(ang < 20) * 100)
        mr('mrtransform', f'{S}/{s}/gm_norm.mif', '-warp', df, f'{d}/g_{k}.mif')
        r[f'gm_r_{k}'] = corr(nii(f'{d}/g_{k}.mif').squeeze()[BM], TGM[k])
        r[f't1_r_{k}'] = corr(nii(f'{T1S[k]}/T1w_{s}.nii.gz').squeeze()[T1M], TT1[k])
    shutil.rmtree(d)
    return r


try:
    # WM mask (in both templates) and the templates' peaks
    for k in TPL:
        mr('sh2peaks', TPL[k]['fod'], '-num', 1, f'{tmp}/tpk_{k}.mif')
        subprocess.run(f"mrconvert '{TPL[k]['fod']}' -coord 3 0 -axes 0,1,2 - -quiet | "
                       f"mrthreshold - -abs 0.2 '{tmp}/wm_{k}.mif' -quiet -force", shell=True, check=True)
    mr('mrcalc', f'{tmp}/wm_fod.mif', f'{tmp}/wm_hyb.mif', '-mult', f'{tmp}/wm.mif')
    WM = nii(f'{tmp}/wm.mif').squeeze() > 0
    BM = nii(f'{H}/fod_template_mask.mif').squeeze() > 0
    T1M = nii(f'{H}/t1/T1_template_regmask.nii.gz').squeeze() > 0
    TPK = {k: unit(nii(f'{tmp}/tpk_{k}.mif'))[WM] for k in TPL}
    TGM = {k: nii(TPL[k]['gm']).squeeze()[BM] for k in TPL}
    TT1 = {k: nii(TPL[k]['t1']).squeeze()[T1M] for k in TPL}
    with Pool(jobs) as pool:   # the workers inherit the arrays above (fork)
        rows = pool.map(one, ids)
finally:
    shutil.rmtree(tmp, ignore_errors=True)

metrics = (('wm_ang_med', False, 'median WM peak angle (deg)'), ('wm_lt20', True, '% WM voxels within 20 deg'),
           ('gm_r', True, 'GM map correlation'), ('t1_r', True, 'T1 correlation'))
cols = ['ID', 'template'] + [f'{m}_{k}' for m, _, _ in metrics for k in TPL]
with open(f'{H}/hybrid_eval.tsv', 'w') as fh:
    fh.write('\t'.join(cols) + '\n')
    for r in rows:
        fh.write('\t'.join(r[c] if c in ('ID', 'template') else f'{r[c]:.4f}' for c in cols) + '\n')
out = [f'FOD-only vs hybrid warps, {len(rows)} subjects (medians; "better" = subjects better with hybrid):',
       f'  {"":28s} {"FOD-only":>9s} {"hybrid":>9s}  better']
for m, hi, label in metrics:
    a = np.array([r[f'{m}_fod'] for r in rows]); b = np.array([r[f'{m}_hyb'] for r in rows])
    nb = int(np.sum(b > a) if hi else np.sum(b < a))
    p = ''
    if len(rows) >= 6:
        try:
            from scipy.stats import wilcoxon
            p = f'  Wilcoxon p {wilcoxon(a, b).pvalue:.2g}'
        except Exception:
            pass
    out.append(f'  {label:28s} {np.median(a):9.3f} {np.median(b):9.3f}  {nb}/{len(rows)}{p}')
out.append(f'  per subject: {H}/hybrid_eval.tsv')
open(f'{H}/hybrid_eval_summary.txt', 'w').write('\n'.join(out) + '\n')
print('\n'.join(out))
