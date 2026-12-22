#!/bin/bash
# KUL_multiparc_check_outputs.sh -- does a multiparc subject hold everything the later steps read?
# For every engine (recon-all, clinical, fastsurfer, volume, jlf). Checks the files KUL_FWT, KUL_VBG, KUL_dwiprep_anat and
# the karawun step read, that they share one voxel grid, that the brain mask covers brainstem and cerebellum, and that
# every FreeSurfer / Lausanne label used by the KUL_FWT bundle recipes exists in this subject.
#
# Usage: KUL_multiparc_check_outputs.sh -f <subjects_dir> -s <subject> [-r <KUL_FWT/track_recipes_v2>] [-q]
#   -r  recipe folder (default: the one next to KUL_FWT_make_VOIs.sh on PATH; without one the labels are not checked)
#   -q  print problems only
# Exit 0 = all good, 1 = something missing or wrong, 2 = usage.
fs=""; s=""; r=""; q=0
while getopts ":f:s:r:qh" o; do case $o in f) fs=$OPTARG ;; s) s=$OPTARG ;; r) r=$OPTARG ;; q) q=1 ;; *) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;; esac; done
[[ -n $fs && -n $s ]] || { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
[[ -z $r ]] && { r=$(command -v KUL_FWT_make_VOIs.sh) && r=$(dirname "$r")/track_recipes_v2; }
for py in "${KUL_PYTHON:-}" "$(command -v python3)" "${FREESURFER_HOME:+$FREESURFER_HOME/bin/fspython}"; do
    [[ -n $py && -x $py ]] && "$py" -c "import numpy, nibabel" 2>/dev/null && break; py=""; done
[[ -n $py ]] || { echo "ERROR: no python with numpy and nibabel (\$KUL_PYTHON)" >&2; exit 2; }
"$py" - "$fs/$s/mri" "$s" "${r:-}" "$q" <<'PY'
import sys, os, glob, numpy as np, nibabel as nib
m, s, rec, q = sys.argv[1:]; bad = []; warn = []; say = (lambda *a: None) if q == '1' else print
maps = {f: f + '.mgz' for f in ['aparc+aseg', 'aparc.a2009s+aseg', 'wmparc', 'aseg', 'HCPMMP1+aseg', 'aseg.auto_noCCseg'] + [f'lausanne2018.scale{i}+aseg' for i in range(1, 6)]}
maps.update(fornix=f'{s}_Fx_aseg.mgz', lobes=f'{s}_lobes.mgz', thalamus='ThalamicNuclei.FSvoxelSpace.mgz', brainstem='brainstemSsLabels.mgz',
            hypothalamus='hypothalamic_subunits_seg.v1.mgz', lh_hippo='lh.hippoAmygLabels.FSvoxelSpace.mgz', rh_hippo='rh.hippoAmygLabels.FSvoxelSpace.mgz')
made_by_fwt = ('fornix', 'lobes')        # KUL_FWT_make_VOIs.sh makes these itself from the surfaces when missing
surf = os.path.exists(m + '/../surf/lh.white')
A = {}
for k, f in maps.items():
    p = f'{m}/{f}'
    if not os.path.exists(p): (warn if surf and k in made_by_fwt else bad).append(f'missing file {f}'); continue
    im = nib.load(p); A[k] = (im, np.rint(np.asarray(im.dataobj).squeeze()).astype(int))
img = {}
for f in ('brain.mgz', 'brainmask.mgz', 'norm.mgz', 'nu.mgz'):
    p = f'{m}/{f}'
    if os.path.exists(p): im = nib.load(p); img[f] = (im, np.asarray(im.dataobj).squeeze())
    else: bad.append(f'missing file {f}')
ref = A.get('aparc+aseg')
if ref:
    for k, (im, a) in list(A.items()) + list(img.items()):
        if k in ('brainstem',): continue          # FreeSurfer writes this one on its own 0.5 mm grid
        if a.shape != ref[1].shape or not np.allclose(im.affine, ref[0].affine, atol=1e-2): bad.append(f'{k}: other voxel grid than aparc+aseg')
    ap = ref[1]; dk = [h + i for h in (1000, 2000) for i in range(1, 36) if i != 4]
    miss = [i for i in dk if (ap == i).sum() < 20]
    if miss: bad.append(f'aparc+aseg: DK regions missing or under 20 voxels: {miss}')
    small = [i for i, n in {10: 3000, 49: 3000, 16: 10000, 11: 1000, 50: 1000, 12: 1500, 51: 1500, 17: 1500, 53: 1500}.items() if (ap == i).sum() * np.prod(ref[0].header.get_zooms()[:3]) < n]
    if small: warn.append(f'aparc+aseg: unusually small aseg structures {small}')
    cc = np.isin(ap, range(251, 256)).sum() / 1000
    (say if 1.5 <= cc <= 9 else warn.append)(f'corpus callosum {cc:.2f} cm3')
    if 'brainmask.mgz' in img and img['brainmask.mgz'][1].shape == ap.shape:
        for n, i in (('brainstem', (16,)), ('cerebellum', (7, 8, 46, 47))):
            c = (img['brainmask.mgz'][1][np.isin(ap, i)] > 0).mean(); (say if c >= .99 else bad.append)(f'brain mask covers {c:.1%} of the {n}')
if 'fornix' in A:
    n = (A['fornix'][1] == 250).sum(); (say if 300 <= n <= 2500 else warn.append)(f'fornix {n} voxels')
if 'brainstem' in A:
    x = [i for i in (173, 174, 175) if not (A['brainstem'][1] == i).any()]
    if x: bad.append(f'brainstem: no {x} (midbrain 173, pons 174, medulla 175)')
if 'hypothalamus' in A and not np.isin(A['hypothalamus'][1], range(801, 811)).any(): bad.append('hypothalamus: no labels 801-810')
col = {'FS_aparc': 'aparc+aseg', 'FS_aseg': 'aseg', 'FS_wmparc': 'wmparc', 'FS_lobes': 'lobes', 'FS_2009': 'aparc.a2009s+aseg', 'FS_fornix': 'fornix', 'Lausanne3': 'lausanne2018.scale3+aseg'}
patched = {'Lausanne3': {248, 124, 249, 250, 251}}      # KUL_FWT fills these from the brainstem and hypothalamus maps
if rec and os.path.isdir(rec):
    need = {}
    for f in sorted(glob.glob(rec + '/*.txt')):
        for l in open(f):
            w = l.split()
            if l.startswith('#') or len(w) < 4 or w[3] not in col: continue
            try: i = int(w[2])
            except ValueError: continue
            if i not in patched.get(w[3], ()): need.setdefault((w[3], i), set()).add(os.path.basename(f)[:-4])
    have = {k: set(np.unique(a).tolist()) for k, (_, a) in A.items()}; lost = [(a, i, b) for (a, i), b in sorted(need.items()) if col[a] in have and i not in have[col[a]]]
    say(f'{len(need)} (atlas, label) pairs in the recipes, {len(lost)} not in this subject')
    for a, i, b in lost: warn.append(f'label {i} of {a} absent, used by {len(b)} recipes: {", ".join(sorted(b)[:4])}{" ..." if len(b) > 4 else ""}')
else: say('recipes not found: labels not checked')
for w in warn: print('WARNING:', w)
for b in bad: print('ERROR:', b)
print(f'{s}: ' + ('FAILED' if bad else 'OK') + f' ({len(bad)} errors, {len(warn)} warnings)'); sys.exit(bool(bad))
PY
