# SS3T-CSD for KUL_dwiprep (no MRtrix3Tissue install needed)

`KUL_dwiprep.sh -d dhollander` uses this script for **single-shell (+ b=0)** data. Multi-shell data still goes through `dwi2fod msmt_csd`. Both write `response/dhollander_{wmfod,gm,csf}.mif`, so KUL_dwiprep_anat, KUL_FWT and the other tools that read those files work unchanged. SS3T outputs carry `SS3T-CSD_*` header tags (`mrinfo -property SS3T-CSD_niter`). KUL_dwiprep reads these tags to tell an SS3T FOD from an msmt_csd one when it decides whether to skip the step.

## Where it comes from

`ss3t_csd_beta1` is MRtrix3Tissue's `bin/ss3t_csd_beta1` (https://github.com/3Tissue/MRtrix3Tissue, commit f8ba0e3, 2020-11-26). Its copyright is © 2019 Thijs Dhollander and The Florey Institute of Neuroscience and Mental Health, and it is licensed under MPL-2.0 (`LICENCE_MPL-2.0_MRtrix3Tissue.txt`).

It has been ported to the MRtrix3 development branch that KUL_software_setup installs (3.0.8-2102-g1a6a62b5). It does **not** run on the 3.0.x releases (3.0.4 ... 3.0.8): their Python API lacks `app._execute`, `app.Parser.ImageIn` and `app.activate_scratch_dir`, and the script stops with a message saying so. Nothing else from MRtrix3Tissue is used: SS3T is a Python script that calls ordinary MRtrix commands (`dwi2fod msmt_csd`, `mrcalc`, `sh2amp`, `shconv`, …), and the Dhollander response estimation is already in stock MRtrix3.

MPL-2.0 is file-level copyleft. This file stays under MPL-2.0 and keeps its copyright header; changes to it must stay MPL-2.0 too.

## What the port changes

The algorithm is unchanged. Each change is marked `# PORT:` in the script:

1. **Library stub:** a small stub at the end finds the stock `mrtrix3` Python library next to the `mrconvert` on PATH.
2. **Newer Python API:** typed arguments, `app.activate_scratch_dir()` and `check_output()`.
3. **`sh2amp`:** stock `sh2amp` has no `-gradient` flag, so it is dropped. Stock `sh2amp` reads the same `[x y z b]` file as a DW scheme.
4. **`shconv`:** stock `shconv` has no `-mask` option, so it is dropped. `shconv` is voxel-wise, and its results only feed masked `dwi2fod` calls.
5. **Output header:** the SS3T tags are written with `mrconvert -clear_properties | mrconvert -json_import`.

## Validation (20 Nov 2026)

The test case was one single-shell subject: b=1000, 32 directions, 1 b=0, 1.3 mm upsampled, 605,622 brain voxels. The port was compared with genuine MRtrix3Tissue at the same commit, built once in a scratch folder (against Eigen 3.3, as that code needs), using the same input, responses, mask, `-niter 3` and `-bzero_pct 10`.

- **WM FOD l=0, voxels with FA > 0.3 (154,291):** mean relative difference 4e-7, maximum 0.03%.
- **Largest-peak direction, voxels with a positive WM FOD (605,038):** 99.7% agree to within 0.03°, 13 voxels differ by more than 0.1°, and the largest difference is 0.85°. The 527 brain voxels whose peak differs by more than 1° all have a WM FOD of zero or below, so they have no white matter and tracking never enters them.
- **GM and CSF:** maximum absolute differences of 1.5e-4 and 1.4e-5 (maximum values 0.38 and 0.53).

The port is therefore equivalent to MRtrix3Tissue for tractography and for FOD-based measures. The leftover differences are at floating-point level, from the newer MRtrix3, compiler and Eigen. A shell-script transcription of the algorithm on stock MRtrix3 gave bit-identical results to the port.

**Runtime:** about 15 to 30 minutes per subject at 8 threads, depending on machine load (msmt_csd takes a few minutes).

## Note for tractography

An SS3T WM FOD is smaller than a 2-tissue (WM/CSF) msmt_csd FOD of the same data, because part of the signal goes to GM. In the test subject, the mean l=0 in white matter was 0.18 against 0.28. MRtrix's default FOD cutoff (0.1) is an absolute amplitude, so check whether bundles that run through low-anisotropy regions stop early. If they do, consider a lower cutoff (`KUL_FWT_make_TCKs.sh -X`).

In the test subject, lowering the cutoff to 0.07 for the two bundles that fell short (left SLF III and SLF II ventral) was not worth it. It gave more streamlines before filtering, but the bundle-shape filter (RecoBundles) rejected a larger share of them. The final count went up for one bundle (1051 to 1607) and down for the other (1599 to 1218), and tracking took about 2.5 times as long. The default 0.1 was kept.

`KUL_dwiprep.sh -N` (optional) also writes mtnormalise'd copies (`response/dhollander_{wmfod,gm,csf}_norm.mif`), as in the MRtrix3Tissue single-subject pipeline. `KUL_dwiprep_anat.sh -N` and `KUL_FWT_make_{VOIs,TCKs}.sh -N` carry them through to tractography. In the test subject this changed white-matter FOD amplitudes by about 5%.

## Cite

Dhollander T, Connelly A. *A novel iterative approach to reap the benefits of multi-tissue CSD from just single-shell (+b=0) diffusion MRI data.* Proc ISMRM 2016, 3010.
