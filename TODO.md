# To do

Ideas, unfinished work and tests for KUL_NIS, most important first. Remove an entry
when it is done and describe the change in `CHANGELOG.md`. No participant names, IDs
or local paths here.

## To finish

- **fMRIPrep 25.2.7** (we use 25.1.4). Its release notes say that versions
  25.0.0–25.2.6 did not reproduce MCFLIRT's motion parameters (`rot_*`, `trans_*`)
  faithfully: valid, but a different representation; the fix matters for large motion.
  25.2.7 also fixes BOLD masks. Compare both versions on one dataset, then change
  `fmriprep_version` in the study configs. Do not mix versions within a study.
- **Tissue types inside a binary lesion mask** (`KUL_lesion_compartments.py`, v0.2).
  Works on its own. Still needed: a key in `study_config/` so that
  `KUL_clinical_fmridti.sh` runs it, its labels in the perfusion report
  (`share/dsc/KUL_dsc_report.py` can read them), a documentation page, and tests on
  more cases.
- **`KUL_BIDS_clean.py`** is from 2022 and needs an update for the current pipelines.
- **FreeSurfer 8.2.0 `mri_aparc2aseg`** can stop at random with
  `MatrixMultiply: m1 is null` (threads share a cache without a lock). A rerun helps.
  A tested patch exists: report it to FreeSurfer, and let KUL_software_setup install it.

## Tests to run

- **DICOM pre-flight:** a full rerun on a compressed export, and the rule for warning
  or stopping when one, three or all series fail.
- **Parcellation:** `KUL_multiparc_check_outputs.sh` on one JLF-volume and one
  recon-all-clinical subject.
- **JLF-volume:** other lesion types (mass effect, oedema, resection cavities), older
  adults, tractography with its labels. Check the licence of HD-BET's trained weights.
- **Seam check** (`KUL_dwiprep.sh -z auto_mbn`): validate for multiband factors above 2.

## Ideas

- **Help text:** every script should print its guide without options and with `-h`.
  Without options these do not yet: `KUL_anat_b2subject.sh`, `KUL_bids_summary.sh`,
  `KUL_conn_make_nets.sh`, `KUL_linux_givebackmyfiles.sh`, `KUL_make_fMRI_labels.sh`,
  `KUL_radsyndisco.sh`, `KUL_tracts_ocd.sh`. Many others print it for `-h` only after an
  "illegal option" message.
