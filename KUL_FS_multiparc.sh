#!/bin/bash
# KUL_FS_multiparc.sh
# Ahmed M. Radwan, KU Leuven Translational MRI
#
# FreeSurfer reconstruction + multi-scale parcellation (types 4, 5, 6 in KUL_clinical_fmridti.sh,
# no VBG needed). -E JLF-volume also takes a lesion mask (-M). User guide: docs/KUL_FS_multiparc/KUL_FS_multiparc.md
#
# Reconstruction engine (-E):
#   clinical   recon-all-clinical (FreeSurfer >= 7.4): SynthSeg + SynthSR + SynthSurf.
#              Any contrast or resolution, robust to motion and pathology, ~1 h on CPU.
#              Default.
#   recon-all  classic recon-all -all (~5-6 h)
#   fastsurfer FastSurfer + recon-all -make all (-X is the old spelling of -E fastsurfer)
#   FS-volume  (old name: volume; -V) volume-only, no surfaces, FreeSurfer's deep-learning tools + ANTs. SynthSeg 2 (--parc --robust) for aseg + DK; Lausanne
#              2018 1-5, HCPMMP1, a2009s and lobes made volumetric on fsaverage once, moved to the
#              subject with ANTs SyN and put on the SynthSeg cortex (Lausanne hierarchically within
#              each DK label); wmparc by the --labelwm rule; thalamus/brainstem/hippocampus-amygdala/
#              hypothalamus with the same FreeSurfer tools; GM/WM/CSF maps from the SynthSeg
#              posteriors (-A: Atropos-refined). Same output names in mri/, so KUL_FWT can use it.
#              Done flag scripts/volume_multiparc.done. Validated on one population T1 template
#              against recon-all (share/multiparc_vol/README.txt): good for coarse atlases (DK,
#              Lausanne 1-3, subcortical); the fine ones (Lausanne 5, HCPMMP1) differ from the
#              surface-based placement, so do not mix -E FS-volume and surface-based subjects in one
#              analysis. Meant for templates and for T1s where the surfaces fail.
#   JLF-volume (old name: jlf) multi-atlas joint label fusion, no surfaces and no FreeSurfer reconstruction. HD-BET
#              (deep learning) extracts the brain; ANTs registers the 15 most similar brains of an atlas library (-L or
#              $KUL_JLF_LIBRARY; made by share/multiparc_jlf/KUL_jlf_build_library.sh) and antsJointFusion
#              combines their FreeSurfer labels. About 30 min with 16 threads and a GPU. Same output names.
#              -M: lesion mask, left out of the registration. Done flag scripts/jlf_multiparc.done.
#              See docs/KUL_FS_multiparc/KUL_FS_multiparc.md and share/multiparc_jlf/README.txt.
# Engine names ignore case and accept _ for -: FS_volume, fs-volume and volume are the same.
#
# If a finished reconstruction is already present under <fs_subjects_dir>/<subject_id>
# (scripts/recon-all.done, or scripts/recon-all-clinical.done written by this script)
# the reconstruction is skipped, whatever -E says, and only the parcellations are
# (re-)run. Delete the subject dir to redo it with another engine.
#
# Parcellations added (same set as KUL_VBG_latest/KUL_VBG_multiparc.sh):
#   - Lausanne2018 scales 1-5
#   - Glasser HCP-MMP1
#   - Thalamic nuclei          (segment_subregions thalamus)
#   - Brainstem substructures  (segment_subregions brainstem)
#   - Hippocampus / amygdala   (segment_subregions hippo-amygdala)
#   - Corpus callosum + fornix (mri_cc + mri_sclimbic_seg -> <subject>_Fx_aseg.mgz, read by KUL_FWT)
# These run on the real T1, not on recon-all-clinical's repainted norm.mgz (share/fs_subregions/KUL_fs_realT1.sh).
#
# Usage:
#   KUL_FS_multiparc.sh -s <subject_id> -f <fs_subjects_dir> -i <T1w.nii.gz>
#                       [-n <threads>] [-E clinical|recon-all|fastsurfer|FS-volume|JLF-volume] [-L <library>] [-M <lesion>] [-A] [-v] [-h]
#
# Example:
#   KUL_FS_multiparc.sh -s sub-Patient01 \
#       -f /data/study/BIDS/derivatives/freesurfer \
#       -i /data/study/BIDS/sub-Patient01/anat/sub-Patient01_T1w.nii.gz \
#       -n 16

set -e

version="0.5 — 2026-12-22 (-E JLF-volume; -E volume is now called FS-volume)"

# ── Script location — atlases live in sibling KUL_VBG_latest repo ─────────────
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
atlases_dir="${script_dir}/atlases"
lausanne_dir="${atlases_dir}/lausanne2008"
glasser_dir="${atlases_dir}/glasser"
remap_py="${lausanne_dir}/remap_lausanne_to_msbp.py"

# ── Defaults ──────────────────────────────────────────────────────────────────
ncpu=6
verbose=0
engine="clinical"
use_atropos=0
subj=""
fs_dir=""
t1w_in=""

# ── Usage ─────────────────────────────────────────────────────────────────────
usage() {
    cat <<EOF
KUL_FS_multiparc.sh v${version}

Usage: $(basename "$0") -s <subject_id> -f <fs_subjects_dir> -i <T1w.nii.gz> [options]

Required:
  -s <subject_id>       Subject ID — must match the folder name to be created
                        under <fs_subjects_dir> (e.g. sub-Patient01)
  -f <fs_subjects_dir>  Path to the FreeSurfer subjects directory.
                        If <fs_subjects_dir>/<subject_id>/scripts/ has no
                        recon-all.done or recon-all-clinical.done, the
                        reconstruction is run first (-E).
  -i <T1w.nii.gz>       T1w image used as input for the reconstruction (only
                        needed when it has not yet been run)

Options:
  -n <n>   Number of threads (default: ${ncpu})
  -E <e>   Engine (default clinical). Ignored when the subject already has a
           finished reconstruction or volume parcellation.
             clinical    recon-all-clinical: SynthSeg + SynthSR + SynthSurf,
                         any contrast or resolution, about 1 h on CPU
             recon-all   classic recon-all -all, about 5-6 h
             fastsurfer  FastSurfer + recon-all -make all (fastest with a GPU)
             FS-volume   no surfaces: SynthSeg 2 + atlases moved from fsaverage
                         with ANTs, about 1 h (old name: volume)
             JLF-volume  no surfaces: HD-BET brain extraction, then multi-atlas
                         joint label fusion (ANTs) of an atlas library; about
                         30 min with 16 threads and a GPU; needs -L (old name: jlf)
           Case does not matter and _ works for -: FS_volume = fs-volume.
           The two volume engines write the same files as the others, but their
           fine atlases (Lausanne 4-5, HCPMMP1) are less accurate: do not mix
           them with surface-based subjects in one analysis.
  -L <d>   (JLF-volume) atlas library folder (default: \$KUL_JLF_LIBRARY),
           made with share/multiparc_jlf/KUL_jlf_build_library.sh
  -M <f>   (JLF-volume) lesion mask on the T1's grid: left out of the
           registration and kept inside the brain mask
  -X       Same as -E fastsurfer (kept for older calls)
  -V       Same as -E FS-volume
  -A       (FS-volume only) refine the GM/WM/CSF maps with Atropos
  -v       Verbose output
  -h       Show this help

JLF-volume settings (environment variables, all optional):
  KUL_JLF_LIBRARY  the library (same as -L)
  KUL_JLF_K        number of atlases fused, the most similar ones (default 15)
  KUL_JLF_BET      brain extraction: auto (default: HD-BET when found, else the
                   library), hdbet, library (5 atlas heads) or synthstrip
  KUL_HDBET        the hd-bet command (default: hd-bet on PATH); uses the GPU
                   when nvidia-smi finds one, else the CPU (about 1 min)
  KUL_JLF_SEED     random seed of the registrations (default 1)
  KUL_JLF_KEEP     1 = keep the work folder mri/jlf_work (about 2 GB)

User guide: docs/KUL_FS_multiparc/KUL_FS_multiparc.md

Outputs (written to <fs_subjects_dir>/<subject_id>/mri/):
  aparc+aseg.mgz                        (from the reconstruction)
  lausanne2018.scale1-5+aseg.mgz        Lausanne2018 cortical parcellation
  HCPMMP1+aseg.mgz                      Glasser HCP-MMP1
  aparc.a2009s+aseg.mgz, wmparc.mgz, <subject>_lobes.mgz
  ThalamicNuclei.FSvoxelSpace.mgz       (FS 7.x wrote ThalamicNuclei.v12.T1.FSvoxelSpace.mgz)
  brainstemSsLabels.FSvoxelSpace.mgz
  lh/rh.hippoAmygLabels.FSvoxelSpace.mgz, hypothalamic_subunits_seg.v1.mgz
  <subject>_Fx_aseg.mgz                 aseg with corpus callosum and fornix (KUL_FWT)
  brainmask.mgz, norm.mgz, T1.mgz
  tissue_{gm,wm,csf}.nii.gz             GM/WM/CSF maps (FS-volume and JLF-volume only)
Check a finished subject with KUL_multiparc_check_outputs.sh.

EOF
    exit 0
}

# ── Argument parsing ──────────────────────────────────────────────────────────
[[ $# -eq 0 ]] && usage
while getopts ":s:f:i:n:E:L:M:XVAvh" opt; do
    case $opt in
        s) subj="$OPTARG" ;;
        f) fs_dir="$OPTARG" ;;
        i) t1w_in="$OPTARG" ;;
        n) ncpu="$OPTARG" ;;
        E) engine="$OPTARG" ;;
        L) export KUL_JLF_LIBRARY="$OPTARG" ;;
        M) KUL_JLF_LESION="$OPTARG" ;;
        X) engine="fastsurfer" ;;
        V) engine="volume" ;;
        A) use_atropos=1 ;;
        v) verbose=1 ;;
        h) usage ;;
        :) echo "Option -$OPTARG requires an argument." >&2; exit 1 ;;
       \?) echo "Unknown option: -$OPTARG" >&2; exit 1 ;;
    esac
done

# ── Preflight ─────────────────────────────────────────────────────────────────
[[ -z "$subj" ]]   && { echo "ERROR: -s <subject_id> required"; exit 1; }
[[ -z "$fs_dir" ]] && { echo "ERROR: -f <fs_subjects_dir> required"; exit 1; }
# engine names: any case, _ or -; FS-volume and JLF-volume are called volume and jlf inside (done flags, work folders)
engine_in="$engine"
engine=$(printf '%s' "$engine" | tr 'A-Z_' 'a-z-')
case "$engine" in
    fs-volume) engine=volume ;;
    jlf-volume) engine=jlf ;;
esac
case "$engine" in
    clinical|recon-all|fastsurfer|volume|jlf) ;;
    *) echo "ERROR: -E must be clinical, recon-all, fastsurfer, FS-volume or JLF-volume (got '${engine_in}')"; exit 1 ;;
esac

subj_dir="${fs_dir}/${subj}"
scripts_dir="${subj_dir}/scripts"
mri_dir="${subj_dir}/mri"

recon_done() {
    [[ -f "${scripts_dir}/recon-all.done" || -f "${scripts_dir}/recon-all-clinical.done" ]]
}

# ── Clean up broken stub BEFORE any mkdir (must happen before creating subj_dir,
#    otherwise recon-all refuses -i because it sees an existing subject folder).
#    recon-all can continue a run that got past the import (orig.mgz); a
#    recon-all-clinical run cannot be continued, so an unfinished one starts over. ──
# A volume-only subject (-E volume) is never touched by another engine: it is done
# (volume_multiparc.done) or, with -E volume, resumed step by step.
vol_done() { [[ -f "${scripts_dir}/volume_multiparc.done" || -f "${scripts_dir}/jlf_multiparc.done" ]]; }   # -E volume or -E jlf: no surfaces
if [[ -d "${subj_dir}" ]] && ! recon_done && ! vol_done; then
    if [[ "$engine" == "volume" || "$engine" == "jlf" ]]; then
        if [[ ! -d "${mri_dir}/${engine}_work" ]]; then
            echo "Removing unfinished subject dir (not a -E ${engine} run) and starting fresh..."
            rm -rf "${subj_dir}"
        fi
    elif [[ -d "${mri_dir}/volume_work" || -d "${mri_dir}/jlf_work" ]]; then
        echo "ERROR: ${subj_dir} holds an unfinished -E FS-volume or -E JLF-volume run; finish it with that engine, or delete it to use -E ${engine_in}"
        exit 1
    elif [[ "$engine" == "clinical" ]]; then
        echo "Removing unfinished subject dir (no recon-all(-clinical).done) and starting fresh..."
        rm -rf "${subj_dir}"
    elif [[ ! -f "${mri_dir}/orig.mgz" ]]; then
        echo "Removing incomplete subject dir (no orig.mgz) and starting fresh..."
        rm -rf "${subj_dir}"
    fi
fi

for atlas_file in \
    "${lausanne_dir}/lh.lausanne2018.scale1.annot" \
    "${glasser_dir}/lh.HCPMMP1.annot" \
    "${remap_py}"; do
    [[ ! -f "$atlas_file" ]] && {
        echo "ERROR: atlas file not found: ${atlas_file}"
        echo "       Is KUL_VBG_latest present as a sibling of KUL_NIS_unified?"
        exit 1
    }
done

# Python with the given modules: $KUL_PYTHON, python3 on PATH (whatever conda env is
# active -- KUL_dicom has no nibabel), the conda env ${KUL_PYTHON_ENV:-scilpy}, fspython.
find_py() {
    local c b imp; imp=$(IFS=,; echo "$*")
    for c in "${KUL_PYTHON:-}" "$(command -v python3 2>/dev/null)" \
             $(for b in "$(conda info --base 2>/dev/null)" "${KUL_CONDA_BASE:-}" "$HOME/miniforge3" /opt/kul_software/miniforge3; do
                   [[ -n "$b" ]] && echo "$b/envs/${KUL_PYTHON_ENV:-scilpy}/bin/python"; done) \
             "${FREESURFER_HOME:+${FREESURFER_HOME}/bin/fspython}"; do
        [[ -n "$c" && -x "$c" ]] && "$c" -c "import ${imp}" >/dev/null 2>&1 && { echo "$c"; return 0; }
    done
    return 1
}
_py_mods="nibabel numpy"; [[ "$engine" == "volume" || "$engine" == "jlf" ]] && _py_mods="nibabel numpy scipy"
kul_py=$(find_py $_py_mods) || {
    echo "ERROR: no python with ${_py_mods// /, } found (MSBP remap${engine:+, -E $engine}). Tried \$KUL_PYTHON,"
    echo "       python3 on PATH, the conda env \${KUL_PYTHON_ENV:-scilpy} and fspython. Set KUL_PYTHON=<python>."
    exit 1
}
echo "Using python: ${kul_py}"

# ── FreeSurfer environment ────────────────────────────────────────────────────
[[ -z "$FREESURFER_HOME" ]] && { echo "ERROR: FREESURFER_HOME not set — source FreeSurfer setup first"; exit 1; }
echo "Using FreeSurfer at ${FREESURFER_HOME}"

# Log lives in the parent freesurfer/ dir (not inside the subject dir) so that
# recon-all does not see an existing subject folder on a fresh run.
mkdir -p "${fs_dir}"
log_file="${fs_dir}/KUL_FS_multiparc_${subj}_$(date +%Y%m%d_%H%M%S).log"

log() { echo "$*" | tee -a "${log_file}"; }

# FreeSurfer 8.2.0's mris_register (recon-all, recon-all-clinical and FastSurfer
# all run it) can abort with "buffer overflow detected" when the SUBJECTS_DIR path
# is long (see KUL_VBG.sh, KUL_shorten_SUBJECTS_DIR). The reconstruction therefore
# runs through a short symlink to the real fs_dir; the files stay where they are.
sd_short="/tmp/KUL_FS_mp_$$"
ln -sfn "$(cd "${fs_dir}" && pwd)" "${sd_short}"
trap 'rm -f "${sd_short}"' EXIT
run() {
    log "  CMD: $*"
    local _rc=0      # collected with ||, or 'set -e' would end the script before the message below
    if [[ $verbose -eq 1 ]]; then
        { eval "$*" 2>&1 || echo "$?" > "${sd_short}.rc"; } | tee -a "${log_file}"
        [[ -f "${sd_short}.rc" ]] && { _rc=$(<"${sd_short}.rc"); rm -f "${sd_short}.rc"; }
    else
        eval "$*" >> "${log_file}" 2>&1 || _rc=$?
    fi
    if [[ ${_rc} -ne 0 ]]; then
        log "ERROR: command failed — see log: ${log_file}"
        exit 1
    fi
}

log "========================================================"
log " KUL_FS_multiparc.sh v${version}"
log " Subject:    ${subj}"
log " FS dir:     ${fs_dir}"
log " Threads:    ${ncpu}"
log " Engine:     $(if recon_done; then echo "existing reconstruction (-E ${engine} not used)"; elif vol_done; then echo "existing volume-only parcellation (-E ${engine} not used)"; elif [[ $engine == volume ]]; then echo "FS-volume (SynthSeg + ANTs, no surfaces)"; elif [[ $engine == jlf ]]; then echo "JLF-volume (multi-atlas joint label fusion, no surfaces), library ${KUL_JLF_LIBRARY:-}"; else echo "${engine}"; fi)"
log " Started:    $(date)"
log "========================================================"

export OMP_NUM_THREADS=${ncpu}
export ITK_GLOBAL_DEFAULT_NUMBER_OF_THREADS=${ncpu}

# ── Volume-only (-E volume): its own pipeline makes every output, then exit ────
if vol_done || { [[ "$engine" == "volume" || "$engine" == "jlf" ]] && ! recon_done; }; then
    if [[ -f "${scripts_dir}/jlf_multiparc.done" || ( "$engine" == "jlf" && ! -f "${scripts_dir}/volume_multiparc.done" ) ]]; then
        source "${script_dir}/share/multiparc_jlf/KUL_multiparc_jlf.sh"
        jlf_multiparc
    else
        source "${script_dir}/share/fs_subregions/KUL_fs_realT1.sh"
        source "${script_dir}/share/multiparc_vol/KUL_multiparc_volume.sh"
        volume_multiparc
    fi
    exit 0
fi

# ── STEP 1: reconstruction (skip if already done) ─────────────────────────────
if recon_done; then
    log "$(ls "${scripts_dir}"/recon-all*.done | xargs -n1 basename | tr '\n' ' ')found — skipping reconstruction"
else
    [[ -z "$t1w_in" ]] && { echo "ERROR: -i <T1w.nii.gz> required — no finished reconstruction in ${scripts_dir}"; exit 1; }
    [[ ! -f "$t1w_in" ]] && { echo "ERROR: T1w image not found: ${t1w_in}"; exit 1; }
    t1w_in="$(cd "$(dirname "${t1w_in}")" && pwd)/$(basename "${t1w_in}")"

    if [[ "$engine" == "clinical" ]]; then
        # ── recon-all-clinical path (default) ─────────────────────────────────
        command -v recon-all-clinical.sh >/dev/null 2>&1 || {
            echo "ERROR: recon-all-clinical.sh not found (FreeSurfer >= 7.4 needed); use -E recon-all or -E fastsurfer"; exit 1; }
        log ""
        log "Running recon-all-clinical (SynthSeg + SynthSR + SynthSurf)..."
        run "recon-all-clinical.sh -i ${t1w_in} -subjid ${subj} -sdir ${sd_short} -threads ${ncpu}"
        source "${script_dir}/share/fs_clinical/KUL_recon_all_clinical_finish.sh"
        KUL_recon_all_clinical_finish "${subj_dir}" || {
            log "ERROR: recon-all-clinical did not finish (see ${scripts_dir}/recon-all-clinical.log)"; exit 1; }
        log "recon-all-clinical complete."

    elif [[ "$engine" == "fastsurfer" ]]; then
        # ── FastSurfer path ───────────────────────────────────────────────────
        log ""
        log "Running FastSurfer + recon-all -make-all..."
        fasu_output="${fs_dir}/../FastSurfer"
        mkdir -p "${fasu_output}"
        # FastSurfer's --fsaparc also runs mris_register: a short path, as for recon-all above
        fasu_short="/tmp/KUL_FS_mp_fasu_$$"
        ln -sfn "$(cd "${fasu_output}" && pwd)" "${fasu_short}"
        trap 'rm -f "${sd_short}" "${fasu_short}"' EXIT

        nvram=$(nvidia-smi --query-gpu=memory.free --format=csv,noheader,nounits 2>/dev/null | head -1 || echo "0")
        if [[ ${nvram:-0} -lt 5500 ]]; then
            FaSu_cpu="--no_cuda"
        else
            FaSu_cpu=""
        fi

        run "run_fastsurfer.sh --t1 ${t1w_in} \
            --sid ${subj} --sd ${fasu_short} --fsaparc --parallel --threads ${ncpu} \
            --fs_license ${FS_LICENSE} --py python ${FaSu_cpu} --ignore_fs_version"

        run "rsync -a ${fasu_output}/${subj}/ ${subj_dir}/"

        run "recon-all -s ${subj} -sd ${sd_short} -openmp ${ncpu} -parallel -no-isrunning -make all"

    else
        # ── Plain recon-all (default) ─────────────────────────────────────────
        log ""
        # If orig.mgz exists a prior run got past the import stage — continue
        # without -i so recon-all picks up where it left off.
        # Otherwise the stub was already cleaned at startup; start fresh.
        if [[ -f "${mri_dir}/orig.mgz" ]]; then
            log "Partial recon-all found (orig.mgz present) — continuing..."
            run "recon-all -s ${subj} -sd ${sd_short} \
                -openmp ${ncpu} -parallel -all -no-isrunning"
        else
            log "Running recon-all (FreeSurfer)..."
            run "recon-all -i ${t1w_in} -s ${subj} -sd ${sd_short} \
                -openmp ${ncpu} -parallel -all -no-isrunning"
        fi
    fi
fi

# recon-all-clinical subjects finished before 2026-12-16 still have the cerebrum-only
# brainmask/brain/norm.mgz: complete them (see share/fs_clinical/). This also removes
# brainstem/thalamus subsegmentations made on the clipped norm.mgz.
if [[ -f "${scripts_dir}/recon-all-clinical.done" && ! -f "${mri_dir}/brainmask.cerebrum.mgz" ]]; then
    source "${script_dir}/share/fs_clinical/KUL_recon_all_clinical_finish.sh"
    log "Completing the recon-all-clinical brain mask (cerebrum only) to the whole brain..."
    KUL_recon_all_clinical_fullbrain "${subj_dir}" 2>&1 | tee -a "${log_file}"
    [[ -f "${mri_dir}/brainmask.cerebrum.mgz" ]] || { log "ERROR: could not complete the brain mask"; exit 1; }
fi

# Subregions, corpus callosum and fornix run on the real T1, not on recon-all-clinical's repainted norm.mgz
source "${script_dir}/share/fs_subregions/KUL_fs_realT1.sh"

# ── STEP 2: multi-scale parcellation ─────────────────────────────────────────
if [[ -f "${scripts_dir}/multiscale_parc.done" ]]; then
    # subsegmentations removed since (e.g. by the brain-mask completion above) are remade
    _remade=0
    if ! ls "${mri_dir}"/ThalamicNuclei*FSvoxelSpace.mgz >/dev/null 2>&1; then
        log "Thalamic nuclei missing — remaking..."
        run "KUL_fs_segment_subregions thalamus ${fs_dir} ${subj} ${ncpu}"; _remade=1
    fi
    if ! ls "${mri_dir}"/brainstemSsLabels*FSvoxelSpace.mgz >/dev/null 2>&1; then
        log "Brainstem substructures missing — remaking..."
        run "KUL_fs_segment_subregions brainstem ${fs_dir} ${subj} ${ncpu}"; _remade=1
    fi
    if [[ ! -f "${mri_dir}/${subj}_Fx_aseg.mgz" ]]; then
        log "Corpus callosum + fornix missing — making them..."
        run "KUL_fs_cc_fornix ${fs_dir} ${subj} ${ncpu}"; _remade=1
    fi
    _old=()
    if [[ -f "${scripts_dir}/recon-all-clinical.done" ]]; then
        for _w in thalamus brainstem hippo-amygdala; do [[ -f "${scripts_dir}/subregions_${_w}.input" ]] || _old+=("${_w}"); done
        [[ -f "${scripts_dir}/cc_fornix.done" ]] || _old+=("corpus callosum/fornix")
    fi
    if [[ ${#_old[@]} -gt 0 ]]; then
        log "WARNING: made on recon-all-clinical's repainted norm.mgz (no contrast in the thalamus and ventricles), before"
        log "         this was fixed: ${_old[*]}. Kept as they are, so a running study does not change halfway."
        log "         To remake them on the real T1, delete ${scripts_dir}/multiscale_parc.done"
        log "         and ${mri_dir}/${subj}_Fx_aseg.mgz, run this again, and redo KUL_FWT's VOIs."
    fi
    [[ $_remade -eq 0 ]] && log "multiscale_parc.done exists — parcellation already complete."
    log "Delete ${scripts_dir}/multiscale_parc.done to force a full rerun."
    exit 0
fi

[[ ! -d "${fs_dir}/fsaverage" ]] && \
    ln -sf "${FREESURFER_HOME}/subjects/fsaverage" "${fs_dir}/fsaverage"

# Lausanne2018 scales 1-5
log ""
log "Running Lausanne2018 parcellation (scales 1-5)..."
for scale in 1 2 3 4 5; do
    log "  Scale ${scale}..."
    for hemi in lh rh; do
        run "mri_surf2surf \
            --srcsubject fsaverage \
            --trgsubject ${subj} \
            --hemi ${hemi} \
            --sval-annot ${lausanne_dir}/${hemi}.lausanne2018.scale${scale}.annot \
            --tval ${subj_dir}/label/${hemi}.lausanne2018.scale${scale}.annot \
            --sd ${fs_dir}"
    done

    _raw="${mri_dir}/lausanne2018.scale${scale}+aseg_raw.mgz"
    _out="${mri_dir}/lausanne2018.scale${scale}+aseg.mgz"
    _lut="${lausanne_dir}/label-L2018_desc-scale${scale}_atlas_FreeSurferColorLUT.txt"

    run "mri_aparc2aseg \
        --s ${subj} \
        --sd ${fs_dir} \
        --annot lausanne2018.scale${scale} \
        --o ${_raw}"

    if [[ -f "${_lut}" ]]; then
        run "${kul_py} ${remap_py} \
            --input   ${_raw} \
            --lh_annot ${lausanne_dir}/lh.lausanne2018.scale${scale}.annot \
            --rh_annot ${lausanne_dir}/rh.lausanne2018.scale${scale}.annot \
            --lut     ${_lut} \
            --output  ${_out}"
        rm -f "${_raw}"
    else
        log "  WARNING: no MSBP LUT for scale ${scale} — IDs not remapped"
        mv "${_raw}" "${_out}"
    fi
done

# Glasser HCP-MMP1
log ""
log "Running Glasser HCP-MMP1 parcellation..."
for hemi in lh rh; do
    run "mri_surf2surf \
        --srcsubject fsaverage \
        --trgsubject ${subj} \
        --hemi ${hemi} \
        --sval-annot ${glasser_dir}/${hemi}.HCPMMP1.annot \
        --tval ${subj_dir}/label/${hemi}.HCPMMP1.annot \
        --sd ${fs_dir}"
done
run "mri_aparc2aseg \
    --s ${subj} \
    --sd ${fs_dir} \
    --annot HCPMMP1 \
    --o ${mri_dir}/HCPMMP1+aseg.mgz"

# Thalamic nuclei
log ""
log "Running thalamic nuclei segmentation..."
run "KUL_fs_segment_subregions thalamus ${fs_dir} ${subj} ${ncpu}"

# Brainstem substructures
log ""
log "Running brainstem substructure segmentation..."
run "KUL_fs_segment_subregions brainstem ${fs_dir} ${subj} ${ncpu}"

# Hippocampus / amygdala
log ""
log "Running hippocampus-amygdala segmentation..."
run "KUL_fs_segment_subregions hippo-amygdala ${fs_dir} ${subj} ${ncpu}"

# Hypothalamic subunits
log ""
log "Running hypothalamic subunit segmentation..."
run "mri_segment_hypothalamic_subunits --s ${subj} --sd ${fs_dir} --threads ${ncpu}"

# Corpus callosum + fornix (<subject>_Fx_aseg.mgz, read by KUL_FWT)
log ""
log "Running corpus callosum + fornix segmentation..."
run "KUL_fs_cc_fornix ${fs_dir} ${subj} ${ncpu}"

# ── Done ──────────────────────────────────────────────────────────────────────
touch "${scripts_dir}/multiscale_parc.done"

log ""
log "========================================================"
log " KUL_FS_multiparc.sh complete."
log " Outputs in ${mri_dir}/"
log " Finished: $(date)"
log "========================================================"
