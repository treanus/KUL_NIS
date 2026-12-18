#!/usr/bin/env python3
"""KUL_dwi_fwe.py -- free-water eliminated DTI (FWE-DTI) for KUL_dwiprep.

Bi-tensor model (Pasternak et al. 2009, MRM 62:717):
    S_i = S0 [ f exp(-b_i Dw) + (1 - f) exp(-b_i g_i' D g_i) ],   Dw = 3.0e-3 mm2/s (fixed)

Fit, per voxel: a grid search over f (0 .. 0.85, step 0.01). For each f, the tissue tensor
D is the log-linear least-squares fit of the free-water-corrected signal; the f with the
lowest cost wins. S0 is re-estimated in closed form after every pass.

  cost = sum_i (S_i - pred_i)^2 / sigma^2 + n_b0 (mean_b0 - S0)^2 / sigma^2        (data)
       + ((f - fbar) / tau)^2                                     (single-shell only)
       + ((MD_tissue - md0) / md_sd)^2                            (single-shell only)

 * multi-shell (>= 2 shells with b <= --bmax, plus b=0): f is identifiable from the data
   and nothing else is added (Hoy et al. 2014, NeuroImage 103:323). Shells above --bmax
   are left out: the tensor model does not hold there (non-Gaussian diffusion).
 * single-shell: f is not identifiable voxel by voxel, so two priors regularise it.
   A spatial one: fbar is the masked Gaussian-smoothed f of the previous pass, tau = 0.15,
   3 passes, as in Pasternak's spatial regularisation. A tissue one: MD of the tissue
   compartment ~ 0.8 +/- 0.1 e-3 mm2/s. This is the 'md_tau0.15' setting chosen for the
   b = 1000 research dataset it was validated on (2026-11): it was the most stable setting in
   simulation and gave f ~0.15 and WM FWE-FA ~0.55.

sigma (the noise level) comes from dwidenoise (KUL_dwiprep keeps it as dwi/noiselevel.mif);
without it, a constant sigma is estimated from the b=0 volumes in the mask.

Outputs in --out (float32 NIfTI, zero outside the mask):
    fwe_f   free-water fraction
    fwe_FA, fwe_MD, fwe_AD, fwe_RD   tissue-compartment tensor metrics (MD/AD/RD in mm2/s)
    fwe_S0
    fwe_info.json (model, shells used, priors, summary values)
With --template, the maps are fitted on the native grid (native/) and also regridded
(linear) onto the template's grid, e.g. dwi_preproced.mif, so they line up with qa/fa.nii.gz.

usage:
  KUL_dwi_fwe.py --dwi dwi/biascorr.mif --mask dwi/dwi_intermediate_mask.nii.gz \\
      --sigma dwi/noiselevel.mif --out qa/fwe [--template dwi_preproced.mif
      --template_mask dwi_mask.nii.gz] [--bmax 1500] [--nthreads 8]

@ Ahmed Radwan - KUL - ahmed.radwan@kuleuven.be  (v1.0, 2026-12-16)
"""
import argparse, json, os, shutil, subprocess, sys, tempfile
import numpy as np
import nibabel as nib
from scipy.ndimage import gaussian_filter

DW = 3.0e-3                  # free water diffusivity, mm2/s
FGRID = np.arange(0, 0.851, 0.01, dtype=np.float32)
TAU = 0.15                   # spatial prior SD on f (single-shell)
MD_PRIOR = (0.8, 0.1)        # tissue MD prior, 1e-3 mm2/s (single-shell)
SMOOTH_MM = 2.0              # Gaussian SD of the spatial prior's smoothing
NPASS_REG = 3


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--dwi', required=True)
    ap.add_argument('--mask', required=True)
    ap.add_argument('--sigma', default='')
    ap.add_argument('--out', required=True)
    ap.add_argument('--template', default='')
    ap.add_argument('--template_mask', default='')
    ap.add_argument('--bmax', type=float, default=1500.0)
    ap.add_argument('--nthreads', type=int, default=4)
    a = ap.parse_args()

    os.makedirs(a.out, exist_ok=True)
    nat = os.path.join(a.out, 'native') if a.template else a.out
    os.makedirs(nat, exist_ok=True)
    tmp = tempfile.mkdtemp(prefix='kul_fwe_', dir=os.environ.get('MRTRIX_TMPFILE_DIR') or None)
    q = ['-quiet', '-force', '-nthreads', str(a.nthreads)]

    def sh(cmd):
        # shell pipelines with pipefail: a failing first stage must fail the step
        subprocess.run('set -o pipefail; ' + cmd, shell=True, check=True, executable='/bin/bash')

    if a.sigma and not os.path.exists(a.sigma):
        print(f"WARNING: --sigma {a.sigma} not found: using a constant sigma from the b=0 volumes",
              flush=True)
    try:
        subprocess.run(['mrconvert', *q, '-strides', '1,2,3,4', a.dwi, f'{tmp}/dwi.nii',
                        '-export_grad_mrtrix', f'{tmp}/grad.txt'], check=True)
        # mask and sigma on the DWI grid, whatever grid they came on
        sh(f"mrgrid -quiet -force '{a.mask}' regrid -template '{tmp}/dwi.nii' -interp linear - | "
                       f"mrcalc -quiet - 0.5 -gt - | mrconvert -quiet -force - '{tmp}/mask.nii' -datatype uint8 -strides 1,2,3")
        if a.sigma and os.path.exists(a.sigma):
            sh(f"mrgrid -quiet '{a.sigma}' regrid -template '{tmp}/dwi.nii' -interp linear - | "
                           f"mrconvert -quiet -force - '{tmp}/sigma.nii' -strides 1,2,3 -datatype float32")
        res = fit(tmp, nat, bool(a.sigma and os.path.exists(a.sigma)), a.bmax)
        if a.template:
            tm = ['-template', a.template]
            for n in ['fwe_f', 'fwe_FA', 'fwe_MD', 'fwe_AD', 'fwe_RD', 'fwe_S0']:
                src = f'{nat}/{n}.nii.gz'; dst = f'{a.out}/{n}.nii.gz'
                if a.template_mask:
                    sh(f"mrgrid -quiet -force -nthreads {a.nthreads} '{src}' regrid {' '.join(tm)} "
                                   f"-interp linear - | mrcalc -quiet -force - '{a.template_mask}' -mult "
                                   f"'{dst}' -datatype float32")
                else:
                    subprocess.run(['mrgrid', *q, src, 'regrid', *tm, '-interp', 'linear', dst], check=True)
            shutil.copy(f'{nat}/fwe_info.json', f'{a.out}/fwe_info.json')
        print('FWE_RESULT=' + json.dumps(res))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def fit(tmp, out, have_sigma, bmax):
    img = nib.load(f'{tmp}/dwi.nii'); dwi = np.asarray(img.dataobj, dtype=np.float32)
    mask = np.asarray(nib.load(f'{tmp}/mask.nii').dataobj) > 0
    g = np.loadtxt(f'{tmp}/grad.txt', comments='#', ndmin=2); bv = g[:, 3]; gv = g[:, :3]
    if dwi.ndim != 4 or dwi.shape[3] != len(bv):
        sys.exit('ERROR: DWI and gradient table do not match')
    bround = np.round(bv / 100.0) * 100
    is_b0 = bround == 0
    shells = sorted(set(bround[~is_b0]))
    if not is_b0.any():
        sys.exit('ERROR: no b=0 volume: FWE-DTI needs one')
    use_sh = [s for s in shells if s <= bmax]
    if len(use_sh) >= 2:
        mode = 'multi-shell'
    else:
        mode = 'single-shell'
        use_sh = use_sh[:1] if use_sh else shells[:1]
        if shells and shells[0] > bmax:
            print(f'WARNING: no shell at b <= {bmax:.0f}; fitting the lowest one (b = {shells[0]:.0f}); '
                  f'the tensor model is a poor fit at high b', flush=True)
    sel = np.isin(bround, use_sh) & ~is_b0
    G = gv[sel]; G = G / np.maximum(np.linalg.norm(G, axis=1, keepdims=True), 1e-9)
    bs = bv[sel]
    Bm = np.stack([G[:, 0]**2, G[:, 1]**2, G[:, 2]**2, 2*G[:, 0]*G[:, 1], 2*G[:, 0]*G[:, 2], 2*G[:, 1]*G[:, 2]], 1)
    A = -(bs * 1e-3)[:, None] * Bm            # signal model exp(A D), D in 1e-3 mm2/s
    P = np.linalg.pinv(A).astype(np.float32)
    A = A.astype(np.float32)
    w = np.exp(-bs * DW).astype(np.float32)   # free water attenuation per volume
    nb0 = int(is_b0.sum())

    idx = np.where(mask)
    S_dw = dwi[idx][:, sel]
    S_b0 = dwi[idx][:, is_b0].mean(1)
    del dwi
    if have_sigma:
        sig = np.asarray(nib.load(f'{tmp}/sigma.nii').dataobj, dtype=np.float32)[idx]
    else:
        # no dwidenoise noise map: one sigma from the spread of the b=0s (or 2% of b0)
        b0v = np.asarray(img.dataobj, dtype=np.float32)[idx][:, is_b0]
        sig = np.full(len(S_b0), np.median(b0v.std(1, ddof=1)) if nb0 > 2 else 0.02 * np.median(S_b0), np.float32)
    s = np.maximum(np.nan_to_num(sig), 1e-3 * max(float(S_b0.mean()), 1e-6))
    vox = np.array(img.header.get_zooms()[:3], dtype=float)

    def vol(v):
        o = np.zeros(mask.shape, np.float32); o[idx] = v; return o

    def smooth(f):
        sd = SMOOTH_MM / vox
        num = gaussian_filter(vol(f), sd); den = gaussian_filter(mask.astype(np.float32), sd)
        return (num / np.maximum(den, 1e-3))[idx]

    def fit_pass(S0, fbar, tau, mdp, chunk=40000):
        N = len(S0); fo = np.zeros(N, np.float32); Do = np.zeros((N, 6), np.float32)
        for a0 in range(0, N, chunk):
            sl = slice(a0, a0 + chunk); s0 = np.maximum(S0[sl], 1e-6)
            y = S_dw[sl] / s0[:, None]; n = y.shape[0]
            cb = np.full(n, np.inf, np.float32); fb = np.zeros(n, np.float32); Db = np.zeros((n, 6), np.float32)
            base = nb0 * (S_b0[sl] - s0) ** 2 / s[sl] ** 2
            for f in FGRID:
                St = (y - f * w) / (1 - f)
                D = np.log(np.maximum(St, 1e-3)) @ P.T
                pred = f * w + (1 - f) * np.exp(D @ A.T)
                c = (((y - pred) * s0[:, None]) ** 2).sum(1) / s[sl] ** 2 + base
                if tau is not None:
                    c = c + ((f - fbar[sl]) / tau) ** 2
                if mdp is not None:
                    c = c + (((D[:, 0] + D[:, 1] + D[:, 2]) / 3 - mdp[0]) / mdp[1]) ** 2
                m = c < cb; cb[m] = c[m]; fb[m] = f; Db[m] = D[m]
            fo[sl] = fb; Do[sl] = Db
        return fo, Do

    def update_S0(f, D):
        m = f[:, None] * w + (1 - f[:, None]) * np.exp(D @ A.T)
        return ((S_dw * m).sum(1) + nb0 * S_b0) / ((m ** 2).sum(1) + nb0)

    S0 = S_b0.astype(np.float32).copy()
    if mode == 'multi-shell':
        for _ in range(2):
            f, D = fit_pass(S0, None, None, None); S0 = update_S0(f, D).astype(np.float32)
    else:
        f, D = fit_pass(S0, None, None, MD_PRIOR); S0 = update_S0(f, D).astype(np.float32)
        for _ in range(NPASS_REG):
            f, D = fit_pass(S0, smooth(f), TAU, MD_PRIOR); S0 = update_S0(f, D).astype(np.float32)

    T = np.zeros((len(D), 3, 3), np.float32)
    for j, (p_, q_) in enumerate([(0, 0), (1, 1), (2, 2), (0, 1), (0, 2), (1, 2)]):
        T[:, p_, q_] = D[:, j]; T[:, q_, p_] = D[:, j]
    ev = np.clip(np.linalg.eigvalsh(T), 0, None)          # ascending
    md = ev.mean(1)
    fa = np.sqrt(1.5 * ((ev - md[:, None]) ** 2).sum(1) / np.maximum((ev ** 2).sum(1), 1e-12))
    ad = ev[:, 2]; rd = ev[:, :2].mean(1)
    aff = img.affine
    for name, v in [('fwe_f', f), ('fwe_FA', fa), ('fwe_MD', md * 1e-3), ('fwe_AD', ad * 1e-3),
                    ('fwe_RD', rd * 1e-3), ('fwe_S0', S0)]:
        nib.save(nib.Nifti1Image(vol(v.astype(np.float32)), aff), f'{out}/{name}.nii.gz')
    wm = fa > 0.4
    info = {'model': 'bi-tensor FWE-DTI (Pasternak 2009), grid search over f', 'mode': mode,
            'shells_used': [float(x) for x in use_sh], 'shells_present': [float(x) for x in shells],
            'n_b0': nb0, 'n_dw_used': int(sel.sum()), 'Dw_mm2_s': DW, 'bmax': bmax,
            'sigma': 'dwidenoise noise map' if have_sigma else 'constant, from the b=0 volumes',
            'priors': None if mode == 'multi-shell' else
            {'spatial_tau': TAU, 'smooth_mm': SMOOTH_MM, 'passes': NPASS_REG + 1,
             'tissue_MD_prior_1e-3mm2_s': list(MD_PRIOR)},
            'f_mean': round(float(f.mean()), 4),
            'FA_mean_where_FA>0.4': round(float(fa[wm].mean()), 4) if wm.any() else None,
            'voxels': int(len(f))}
    with open(f'{out}/fwe_info.json', 'w') as fh:
        json.dump(info, fh, indent=1)
    return {k: info[k] for k in ('mode', 'shells_used', 'f_mean', 'FA_mean_where_FA>0.4')}


if __name__ == '__main__':
    main()
