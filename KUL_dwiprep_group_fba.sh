#!/bin/bash
# KUL_dwiprep_group_fba.sh -- group fixel-based analysis (FD, FC, FDC) on KUL_dwiprep output
#
# @ Stefan Sunaert - UZ/KUL - stefan.sunaert@uzleuven.be
# @ Ahmed Radwan - KUL - ahmed.radwan@kuleuven.be
#
# v2.0 - 2026-12-16: rewritten to follow the MRtrix3 documentation step by step:
#   "Fibre density and cross-section - Multi-tissue CSD" (mrtrix.readthedocs.io, 3.0.x)
#   and, for single-shell data, the MRtrix3Tissue single-shell 3-tissue CSD FBA guide
#   (3tissue.github.io), whose only change is SS3T-CSD instead of msmt_csd for the FODs.
#   v1.0 (2021) is in git history; it could not run on single-shell data, had no -s,
#   no group statistics, and averaged responses across mixed shell schemes.
# v2.1 - 2026-12-17: -m hybrid (T1-refined FOD template, the new default); -m fod is v2.0.
#
# The steps, with the documentation's commands (paths shortened):
#   0  per subject, from KUL_dwiprep: the preprocessed DWI (denoised, unringed, eddy/topup,
#      bias-corrected: dwi_preproced.mif) and its brain mask (dwi_mask.nii.gz)
#   1  dwi2response dhollander, per subject, on the DWI BEFORE upsampling (dwi/biascorr.mif)
#   2  responsemean -> group average WM/GM/CSF responses
#      (all subjects must share one shell scheme: checked, mixed schemes are refused)
#   3  upsampling to 1.25 mm, unless KUL_dwiprep already upsampled (its default, 1.3 mm)
#   4  FODs with the group responses: dwi2fod msmt_csd (multi-shell) / ss3t_csd_beta1
#      (single-shell + b=0; share/dwiprep/ss3t/)
#   5  mtnormalise (joint bias field correction and global intensity normalisation)
#   6  population_template from the FODs of 30-40 subjects (-t), -voxel_size = DWI voxel
#   7  every subject registered to the template (nonlinear)
#      -m fod (the documentation): population_template on the WM FODs (default "mass"
#         initial alignment), mrregister of every subject to it
#      -m hybrid (default): FOD warps refined with the subject's T1, which aligns the cortex
#         and the deep grey matter better than the FODs alone (in a 44-subject test: every
#         subject better; median WM peak angle 17.8 -> 14.6 deg, GM r 0.71 -> 0.82, T1 r
#         0.80 -> 0.91):
#         6   population_template on WM FOD + GM + CSF (multi-tissue), -initial_alignment
#             robust_mass, -warp_dir; non-template subjects: mrregister (same 3 tissues)
#         7a  every T1 (KUL_dwiprep_anat's, put in DWI space) into FOD-template space
#             (1 mm) with its FOD warp; T1 template = median of the template subjects' T1s
#         7b  T1 template refined by 3 rounds of ANTs SyN (CC) + median, no shape update,
#             so it stays in FOD-template space
#         7c  per subject: ANTs SyN of the FOD-warped T1 to the T1 template (CC, plus the
#             WM-FOD l=0 image against the template's, CC weight 0.5); the ANTs warp, as an
#             MRtrix deformation (warpinit / antsApplyTransforms / warpcorrect), composed
#             with the FOD warp = subject2template_warp.mif
#         7d  the FOD template rebuilt through those warps (mean of the reoriented FODs);
#             T1 template = median of the T1s through them (template/T1_template.nii.gz)
#         7e  QC: FOD-only vs hybrid warps per subject (template/hybrid/hybrid_eval.tsv)
#   8  template mask = intersection (mrmath min) of the warped subject masks
#   9  fixel mask: fod2fixel -fmls_peak_value 0.06 on the template FOD
#  10  per subject: mrtransform -reorient_fod no, fod2fixel -afd, fixelreorient,
#      fixelcorrespondence -> FD
#  11  warp2metric -fc -> FC; log(FC); FDC = FD x FC
#  12  template tractogram: tckgen 20 M (-angle 22.5 -maxlen 250 -minlen 10 -power 1.0
#      -cutoff 0.06), tcksift to 2 M
#  13  fixelconnectivity; fixelfilter smooth of FD, log FC, FDC
#  14  fixelcfestats for FD, log FC and FDC (only with -d/-c)
#
# Every step records its completion in fba/.done/ only after it succeeded, so an interrupted
# run resumes and a half-written output (killed tckgen, ...) is redone, never used. The analysis
# itself (-s space, subject list, -p peak, template subjects, -m) is recorded on the first run; a
# resume with other values stops (use another -g). Changed streamline counts, -d/-c or -x redo
# only the steps that depend on them (earlier statistics are kept, renamed).
# KUL_FBA_TCKGEN / KUL_FBA_SIFT (environment) change the 20 M / 2 M streamline counts;
# meant for quick test runs, keep the documentation's numbers for an analysis.
# Likewise for -m hybrid: KUL_FBA_T1_ROUNDS (3), KUL_FBA_ANTS_ITER (100x70x50x20),
# KUL_FBA_ANTS_SHRINK (6x4x2x1), KUL_FBA_ANTS_SMOOTH (3x2x1x0, voxels); they are part of
# the recorded analysis.

v="v2.1 - 2026-12-17"
kul_main_dir="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
cwd=$(pwd)
ss3t="${kul_main_dir}/share/dwiprep/ss3t/ss3t_csd_beta1"

function Usage {
cat <<USAGE

$(basename $0) ${v}: group fixel-based analysis (FD, log FC, FDC) of KUL_dwiprep output,
following the MRtrix3 multi-tissue FBA documentation (SS3T-CSD for single-shell data).
Run it from the study folder (the one holding dwiprep/).

Usage:

  $(basename $0) -g <group_name> [options]

Examples:

  $(basename $0) -g allsubj -n 16
  $(basename $0) -g pat_vs_con -l subjects.txt -t template_subjects.txt \\
        -d design.txt -c contrast.txt -n 24

Required:

  -g  group name; output goes to dwiprep/<group_name>/fba/

Optional:

  -l  subject list file, one ID per line: sub-P01 (dwiprep/sub-P01/sub-P01/) or
      sub-P01_ses-1 (dwiprep/sub-P01/ses-1/). Its ORDER is the row order of the
      design matrix (-d).
      Default: every subject in dwiprep/ with a dwi_preproced.mif, sorted.
  -t  template subjects: a file (one ID per line) or a quoted list. The MRtrix
      documentation uses 30-40 subjects, balanced across groups.
      Default: all subjects if there are at most 40; with more, -t is required.
  -s  space: native (default, as in the documentation) or reg2T1w (KUL_dwiprep_anat's
      rigid T1-aligned DWI; useful when the template is later aligned to anatomy)
  -d  design matrix (text, one row per subject in -l order) } both needed to run
  -c  contrast matrix                                         } fixelcfestats
  -x  extra fixelcfestats options, quoted (e.g. "-nshuffles 5000")
  -m  template method: hybrid (default) or fod
        hybrid: multi-tissue FOD template refined with each subject's T1 (ANTs), see the
                script header; needs KUL_dwiprep_anat.sh output (T1w/, dwi_reg/) and ANTs
        fod:    the MRtrix documentation's WM-FOD population_template + mrregister
  -p  FOD peak value for the template fixel mask and tckgen -cutoff (default 0.06, the
      documentation's value for multi-tissue/SS3T FODs; check the fixel mask)
  -S  scratch folder for population_template (large; default: MRtrix's own tmp dir)
  -n  number of threads (default 6)
  -v  verbose (show MRtrix output)

USAGE
    exit 1
}

# ---- options -------------------------------------------------------------------------
ncpu=6; silent=1; space=native; peak=0.06; tmethod=hybrid
subj_list=""; templ_arg=""; design=""; contrast=""; cfe_extra=""; scratch=""
group_name=""
[ "$#" -lt 1 ] && Usage
while getopts "g:l:t:s:d:c:x:p:S:n:m:va:" OPT; do
    case $OPT in
        g) group_name="$OPTARG" ;;
        l) subj_list="$OPTARG" ;;
        t) templ_arg="$OPTARG" ;;
        s) space="$OPTARG" ;;
        d) design="$OPTARG" ;;
        c) contrast="$OPTARG" ;;
        x) cfe_extra="$OPTARG" ;;
        p) peak="$OPTARG" ;;
        m) tmethod="$OPTARG" ;;
        S) scratch="$OPTARG" ;;
        n) ncpu="$OPTARG" ;;
        v) silent=0 ;;
        a) echo "ERROR: -a (ssst/ssmt/msmt) was removed in v2.0: the FOD algorithm follows the data" >&2
           echo "       (msmt_csd for multi-shell, SS3T-CSD for single-shell)." >&2; exit 2 ;;
        \?|:) Usage ;;
    esac
done
[ -z "$group_name" ] && { echo "ERROR: -g <group_name> is required" >&2; exit 2; }
case $space in native|reg2T1w) ;; *) echo "ERROR: -s must be native or reg2T1w" >&2; exit 2 ;; esac
case $tmethod in hybrid|fod) ;; *) echo "ERROR: -m must be hybrid or fod" >&2; exit 2 ;; esac
if [ -n "$design$contrast" ] && { [ ! -f "$design" ] || [ ! -f "$contrast" ]; }; then
    echo "ERROR: -d and -c must both be given and exist" >&2; exit 2
fi
[ -n "$design" ] && design=$(readlink -f "$design") && contrast=$(readlink -f "$contrast")
[ -d "$cwd/dwiprep" ] || { echo "ERROR: no dwiprep/ in $cwd; run this from the study folder" >&2; exit 2; }
[ $silent -eq 1 ] && export MRTRIX_QUIET=1
# MRtrix 3.0.x vs the development branch KUL_software_setup installs: tckgen -seed_image
# became -seed_voxels, and fixelcfestats takes the contrast matrix as -ttests instead of
# as a positional argument. Same operations, so detect and use whichever this one has.
tckgen -help 2>&1 | col -b | grep -q -- '^ *-seed_voxels' && seed_opt=-seed_voxels || seed_opt=-seed_image
fixelcfestats -help 2>&1 | col -b | grep -q -- '^ *-ttests' && cfe_contrast=opt || cfe_contrast=pos
export OMP_NUM_THREADS=$ncpu
if [ "$tmethod" = hybrid ]; then
    t1_rounds=${KUL_FBA_T1_ROUNDS:-3}
    ants_iter=${KUL_FBA_ANTS_ITER:-100x70x50x20}
    ants_shrink=${KUL_FBA_ANTS_SHRINK:-6x4x2x1}
    ants_smooth=${KUL_FBA_ANTS_SMOOTH:-3x2x1x0}
    _lv() { echo "$1" | awk -Fx '{print NF}'; }
    if ! [[ "$t1_rounds" =~ ^[0-9]+$ && "$ants_iter" =~ ^[0-9]+(x[0-9]+)*$ && "$ants_shrink" =~ ^[0-9]+(x[0-9]+)*$ \
            && "$ants_smooth" =~ ^[0-9.]+(x[0-9.]+)*$ ]] \
            || [ "$(_lv "$ants_iter")" != "$(_lv "$ants_shrink")" ] || [ "$(_lv "$ants_iter")" != "$(_lv "$ants_smooth")" ]; then
        echo "ERROR: KUL_FBA_T1_ROUNDS ($t1_rounds) must be a whole number, and KUL_FBA_ANTS_ITER ($ants_iter)," >&2
        echo "       _SHRINK ($ants_shrink) and _SMOOTH ($ants_smooth) NxNx.. lists with the same number of levels" >&2
        exit 2
    fi
    for _t in antsRegistration antsApplyTransforms warpinit warpcorrect warpconvert; do
        command -v $_t >/dev/null || { echo "ERROR: -m hybrid needs $_t (not on PATH); or use -m fod" >&2; exit 2; }
    done
    export ITK_GLOBAL_DEFAULT_NUMBER_OF_THREADS   # set to the per-subject thread count below
    # a python with numpy/scipy/nibabel for the QC (7e); without one the QC is skipped, with a warning
    source <(sed -n '/^function KUL_find_python {/,/^}/p' "$kul_main_dir/KUL_main_functions.sh")
fi

fba="$cwd/dwiprep/${group_name}/fba"
S="$fba/subjects"; T="$fba/template"
ngen=${KUL_FBA_TCKGEN:-20000000}; nsift=${KUL_FBA_SIFT:-2000000}
[[ "$ngen" =~ ^[0-9]+$ && "$nsift" =~ ^[0-9]+$ && $nsift -lt $ngen ]] \
    || { echo "ERROR: KUL_FBA_TCKGEN ($ngen) and KUL_FBA_SIFT ($nsift) must be whole numbers, SIFT < TCKGEN" >&2; exit 2; }
# exact counts in the names (2.5 M and 2 M must not share a file)
tck_gen="$T/tracks_${ngen}.tck"; tck_sift="$T/tracks_${ngen}_sift_${nsift}.tck"
mkdir -p "$S" "$T" "$fba/log" "$fba/.done"
set -o pipefail   # run's pipelines (mrgrid | mrthreshold) fail when any stage fails
log="$fba/log/fba_$(date +%Y-%m-%d_%H-%M-%S).txt"
say() { echo "$*" | tee -a "$log"; }
run() {   # run a command (one string: a shell pipeline, eval'd; several words: run as is), log it, stop on failure
    local rc=0
    echo "  $*" >> "$log"
    if [ $# -eq 1 ]; then eval "$1" >> "$log" 2>&1 || rc=$?
    else "$@" >> "$log" 2>&1 || rc=$?; fi
    [ $rc -eq 0 ] || { say "ERROR (exit $rc): $*"; say "see $log"; exit 1; }
}
# completion markers: fba/.done/<step>[_<ID>], holding the key of what the step was made from
isdone() { [ -f "$fba/.done/$1" ] && [ "$(cat "$fba/.done/$1")" = "${2:-ok}" ]; }
mark()   { printf '%s\n' "${2:-ok}" > "$fba/.done/$1"; }
key_of() { printf '%s\n' "$@" | md5sum | cut -c1-16; }
# Steps 1-9 feed everything after them (the template, its masks, the fixel mask and the
# tractogram): when one of them is (re)done, the markers of every later step go, so nothing
# made from the old result is reused. In run order:
stages=("response_*" "responsemean_*" "upsample_*" "fod_*" "mtnormalise_*" "template" "reg_*"
        "t1grid" "t1warp_*" "t1template" "t1refine_*" "hybrid_*" "hybridtemplate" "hybridqc"
        "template_mask" "fixel_mask" "fixels_*" "fd_*" "fc_*" "logfc_*" "fdc_*"
        "tckgen_*" "tcksift_*" "matrix" "smooth_*" "stats_*")
# A subject's own step only touches that subject's later steps (and every group step):
# the other subjects' results do not depend on it.
per_subject=" response_* upsample_* fod_* mtnormalise_* reg_* t1warp_* hybrid_* fixels_* fd_* fc_* logfc_* fdc_* "
redo_after() {  # redo_after <stage pattern from the list> [<ID>, when it is a subject's step]
    local p hit=0
    for p in "${stages[@]}"; do
        if [ $hit -eq 1 ]; then
            if [ -n "${2:-}" ] && [[ "$per_subject" == *" $p "* ]]; then rm -f -- "$fba/.done/${p%\*}$2"
            else rm -f -- "$fba/.done/"$p; fi
        fi
        [ "$p" = "$1" ] && hit=1
    done
    [ $hit -eq 1 ] || { echo "redo_after: unknown stage $1" >&2; exit 1; }
}
# per-subject work in parallel: njobs subjects at once, ncpu/njobs threads each
njobs=$(( ncpu / 4 )); [ $njobs -lt 1 ] && njobs=1; [ $njobs -gt 8 ] && njobs=8
tps=$(( ncpu / njobs )); [ $tps -lt 1 ] && tps=1
ITK_GLOBAL_DEFAULT_NUMBER_OF_THREADS=$tps
each() {  # each <function> [ID ...]: runs function <ID> for every subject (or the IDs given), njobs at a time
    local fn=$1 id rc=0 pids=() list=()
    shift; if [ $# -gt 0 ]; then list=("$@"); else list=("${ids[@]}"); fi
    for id in "${list[@]}"; do
        "$fn" "$id" &
        pids+=($!)
        while [ "$(jobs -rp | wc -l)" -ge "$njobs" ]; do sleep 2; done
    done
    for p in "${pids[@]}"; do wait "$p" || rc=1; done
    [ $rc -eq 0 ] || { say "ERROR: step '$fn' failed for at least one subject; see $log"; exit 1; }
}

say "KUL_dwiprep_group_fba.sh ${v}"
say "  group: ${group_name}   space: ${space}   threads: ${ncpu} (${njobs} subjects x ${tps})"

# ---- 0. subjects and their inputs ----------------------------------------------------
if [ -n "$subj_list" ]; then
    mapfile -t ids < <(grep -v '^\s*#' "$subj_list" | sed 's/\s//g' | grep -v '^$')
else
    # KUL_dwiprep writes dwiprep/sub-X/sub-X/ (no sessions) or dwiprep/sub-X/ses-Y/
    mapfile -t ids < <(find "$cwd"/dwiprep/sub-*/ -mindepth 2 -maxdepth 2 -name dwi_preproced.mif 2>/dev/null \
        | awk -F/ '{leaf=$(NF-1); sj=$(NF-2); print (leaf==sj ? sj : sj "_" leaf)}' | sort -u)
fi
[ ${#ids[@]} -ge 2 ] || { echo "ERROR: found ${#ids[@]} subject(s); need at least 2" >&2; exit 2; }

prepdir() {  # ID sub-X -> dwiprep/sub-X/sub-X ; ID sub-X_ses-Y -> dwiprep/sub-X/ses-Y
    case "$1" in
        *_ses-*) echo "$cwd/dwiprep/${1%%_ses-*}/ses-${1##*_ses-}" ;;
        *)       echo "$cwd/dwiprep/$1/$1" ;;
    esac
}
missing=0
for id in "${ids[@]}"; do
    p=$(prepdir "$id")
    if [ "$space" = native ]; then dwi="$p/dwi_preproced.mif"; mask="$p/dwi_mask.nii.gz"
    else dwi="$p/dwi_preproced_reg2T1w.mif"; mask="$p/dwi_preproced_reg2T1w_mask.nii.gz"; fi
    for f in "$dwi" "$mask"; do [ -f "$f" ] || { say "MISSING: $f"; missing=1; }; done
done
[ $missing -eq 0 ] || { echo "ERROR: inputs missing (run KUL_dwiprep.sh / KUL_dwiprep_anat.sh first)" >&2; exit 2; }
if [ "$tmethod" = hybrid ]; then
    # KUL_dwiprep_anat.sh: the brain-extracted T1, its mask, and (native space) the rigid DWI -> T1 transform
    for id in "${ids[@]}"; do
        p=$(prepdir "$id")
        for f in "$p/T1w/T1w_BrainExtractionBrain.nii.gz" "$p/T1w/T1w_mask.nii.gz"; do
            [ -f "$f" ] || { say "MISSING: $f"; missing=1; }; done
        [ "$space" = native ] && [ ! -f "$p/dwi_reg/rigid_out0GenericAffine_mrtrix.txt" ] && \
            { say "MISSING: $p/dwi_reg/rigid_out0GenericAffine_mrtrix.txt"; missing=1; }
    done
    [ $missing -eq 0 ] || { echo "ERROR: -m hybrid needs every subject's T1 from KUL_dwiprep_anat.sh (missing above): run it, or use -m fod" >&2; exit 2; }
fi
say "  ${#ids[@]} subjects"

# ---- shell scheme: one for everybody (responsemean and the comparison need it) -------
scheme_of() { mrinfo "$1" -shell_bvalues 2>/dev/null | awk '{for(i=1;i<=NF;i++) printf "%d ", int(($i+50)/100)*100}'; }
declare -A sch
for id in "${ids[@]}"; do sch[$id]=$(scheme_of "$(prepdir "$id")/dwi_preproced.mif"); done
ref_scheme=$(printf '%s\n' "${sch[@]}" | sort | uniq -c | sort -rn | head -1 | sed 's/^ *[0-9]* //')
odd=(); for id in "${ids[@]}"; do [ "${sch[$id]}" = "$ref_scheme" ] || odd+=("$id: ${sch[$id]}"); done
if [ ${#odd[@]} -gt 0 ]; then
    say "ERROR: not every subject has the shell scheme of the majority (b = ${ref_scheme}):"
    printf '   %s\n' "${odd[@]}" | tee -a "$log"
    say "  A group-average response and a fixel comparison need one scheme. Leave these"
    say "  subjects out with -l, or analyse each scheme as its own group."
    exit 2
fi
n_shells=$(echo $ref_scheme | wc -w); n_dw=$(( n_shells - 1 ))
if [ $n_dw -ge 2 ]; then fod_algo=msmt_csd
elif [ $n_dw -eq 1 ]; then fod_algo=ss3t
else say "ERROR: no diffusion-weighted shell (b = ${ref_scheme})"; exit 2; fi
say "  shells (b): ${ref_scheme} -> FODs: $([ $fod_algo = ss3t ] && echo 'SS3T-CSD (single-shell)' || echo 'msmt_csd (multi-shell)')"
[ $fod_algo = ss3t ] && [ ! -x "$ss3t" ] && { echo "ERROR: $ss3t not found" >&2; exit 2; }

# template subjects (step 6)
if [ -n "$templ_arg" ]; then
    if [ -f "$templ_arg" ]; then mapfile -t tids < <(grep -v '^\s*#' "$templ_arg" | sed 's/\s//g' | grep -v '^$')
    else read -ra tids <<< "$templ_arg"; fi
elif [ ${#ids[@]} -le 40 ]; then tids=("${ids[@]}")
else echo "ERROR: ${#ids[@]} subjects: choose 30-40 template subjects with -t (MRtrix documentation)" >&2; exit 2; fi
for t in "${tids[@]}"; do printf '%s\n' "${ids[@]}" | grep -qx -- "$t" || { echo "ERROR: template subject $t is not in the subject list" >&2; exit 2; }; done

# ---- what this analysis is: recorded on the first run, a resume must match it ----------
# Everything from the responses to the fixel mask depends on these (responsemean on the
# subject list, the template mask on every subject's mask, the fixel mask on -p).
if [ "$tmethod" = hybrid ]; then
    tline="template: hybrid (T1 rounds ${t1_rounds}; ANTs SyN ${ants_iter}, shrink ${ants_shrink}, smooth ${ants_smooth})"
else tline="template: fod (WM FOD population_template, mrregister)"; fi
core_now=$(printf 'space: %s\npeak: %s\nsubjects: %s\ntemplate subjects: %s\n%s\n' "$space" "$peak" \
    "$(printf '%s ' $(printf '%s\n' "${ids[@]}" | sort))" "$(printf '%s ' $(printf '%s\n' "${tids[@]}" | sort))" "$tline")
if [ -f "$fba/analysis.txt" ]; then
    core_rec=$(cat "$fba/analysis.txt")
    # recorded before -m existed: that template was the WM-FOD one
    grep -q '^template: ' <<< "$core_rec" || core_rec+=$'\n'"template: fod (WM FOD population_template, mrregister)"
    if [ "$core_rec" != "$core_now" ]; then
        say "ERROR: $fba was made for another analysis. Recorded ($fba/analysis.txt) vs now:"
        diff <(echo "$core_rec") <(echo "$core_now") | sed 's/^/   /' | tee -a "$log"
        say "  The responses, FODs, template and masks all depend on these (so does the template"
        say "  method, -m, and its KUL_FBA_* settings). Use another -g for this"
        say "  analysis, or delete $fba to redo it from the start."
        exit 2
    fi
else
    echo "$core_now" > "$fba/analysis.txt"
fi

# ---- 1. responses (before upsampling, as in the documentation) -----------------------
step_response() {
    local id=$1 p o; p=$(prepdir "$id"); o="$S/$id"; mkdir -p "$o"
    isdone response_$id && return 0
    redo_after "response_*" "$id"
    local src="$p/dwi/biascorr.mif"; [ -f "$src" ] || src="$p/dwi_preproced.mif"
    run dwi2response dhollander "$src" "$o/response_wm.txt" "$o/response_gm.txt" "$o/response_csf.txt" -nthreads $tps -force
    mark response_$id
}
say "[1/14] dwi2response dhollander per subject"; each step_response

# ---- 2. group average response --------------------------------------------------------
say "[2/14] responsemean"
for t in wm gm csf; do
    if ! isdone responsemean_$t; then
        redo_after "responsemean_*"
        files=(); for id in "${ids[@]}"; do files+=("$S/$id/response_${t}.txt"); done
        run responsemean "${files[@]}" "$T/group_average_response_${t}.txt" -force
        mark responsemean_$t
    fi
done

# ---- 3. upsampling (only if KUL_dwiprep did not) and mask on the same grid -----------
step_upsample() {
    local id=$1 p o dwi mask vox; p=$(prepdir "$id"); o="$S/$id"
    isdone upsample_$id && return 0
    redo_after "upsample_*" "$id"
    if [ "$space" = native ]; then dwi="$p/dwi_preproced.mif"; mask="$p/dwi_mask.nii.gz"
    else dwi="$p/dwi_preproced_reg2T1w.mif"; mask="$p/dwi_preproced_reg2T1w_mask.nii.gz"; fi
    vox=$(mrinfo "$dwi" -spacing | awk '{m=$1; if ($2>m) m=$2; if ($3>m) m=$3; print m}')
    if awk -v v="$vox" 'BEGIN{exit !(v > 1.5)}'; then
        run mrgrid "$dwi" regrid -voxel 1.25 "$o/dwi.mif" -nthreads $tps -force
        run "mrgrid '$mask' regrid -template '$o/dwi.mif' -interp linear - -force | mrthreshold - -abs 0.5 '$o/mask.mif' -force"
    else
        ln -sfn "$dwi" "$o/dwi.mif"
        run mrconvert "$mask" "$o/mask.mif" -datatype bit -force
    fi
    mark upsample_$id
}
say "[3/14] DWI on an upsampled grid (KUL_dwiprep upsamples to 1.3 mm by default; 1.25 mm otherwise)"
each step_upsample

# ---- 4. FODs with the group responses, 5. mtnormalise -------------------------------
step_fod() {
    local id=$1 o="$S/$1"
    if ! isdone fod_$id; then
        redo_after "fod_*" "$id"
        if [ $fod_algo = msmt_csd ]; then
            run dwi2fod msmt_csd "$o/dwi.mif" "$T/group_average_response_wm.txt" "$o/wmfod.mif" \
                "$T/group_average_response_gm.txt" "$o/gm.mif" "$T/group_average_response_csf.txt" "$o/csf.mif" \
                -mask "$o/mask.mif" -nthreads $tps -force
        else
            run "$ss3t" "$o/dwi.mif" "$T/group_average_response_wm.txt" "$o/wmfod.mif" \
                "$T/group_average_response_gm.txt" "$o/gm.mif" "$T/group_average_response_csf.txt" "$o/csf.mif" \
                -mask "$o/mask.mif" -nthreads $tps -force
        fi
        mark fod_$id
    fi
    if ! isdone mtnormalise_$id; then
        redo_after "mtnormalise_*" "$id"
        run mtnormalise "$o/wmfod.mif" "$o/wmfod_norm.mif" "$o/gm.mif" "$o/gm_norm.mif" \
            "$o/csf.mif" "$o/csf_norm.mif" -mask "$o/mask.mif" -nthreads $tps -force
        mark mtnormalise_$id
    fi
}
say "[4-5/14] FODs ($fod_algo) with the group responses, mtnormalise"; each step_fod

# ---- 6. population template, 7. registration -------------------------------------------
tvox=$(mrinfo "$S/${ids[0]}/wmfod_norm.mif" -spacing | awk '{printf "%.2f", $1}')
H="$T/hybrid"
if [ "$tmethod" = fod ]; then
if ! isdone template; then
    redo_after template
    say "[6/14] population_template from ${#tids[@]} subjects, -voxel_size ${tvox}"
    rm -rf "${T:?}/fod_input" "${T:?}/mask_input"; mkdir -p "$T/fod_input" "$T/mask_input"
    for t in "${tids[@]}"; do
        ln -sfn "$S/$t/wmfod_norm.mif" "$T/fod_input/$t.mif"
        ln -sfn "$S/$t/mask.mif" "$T/mask_input/$t.mif"
    done
    run population_template "$T/fod_input" -mask_dir "$T/mask_input" "$T/wmfod_template.mif" \
        -voxel_size ${tvox} -nthreads $ncpu ${scratch:+-scratch "$scratch"} -force
    mark template
else say "[6/14] population template exists"; fi

step_reg() {
    local id=$1 o="$S/$1"
    if ! isdone reg_$id; then
        redo_after "reg_*" "$id"
        run mrregister "$o/wmfod_norm.mif" -mask1 "$o/mask.mif" "$T/wmfod_template.mif" \
            -nl_warp "$o/subject2template_warp.mif" "$o/template2subject_warp.mif" -nthreads $tps -force
        run mrtransform "$o/mask.mif" -warp "$o/subject2template_warp.mif" \
            -interp nearest -datatype bit "$o/dwi_mask_in_template_space.mif" -force
        mark reg_$id
    fi
}
say "[7/14] mrregister to the template"; each step_reg

else   # ---- -m hybrid ----------------------------------------------------------------------
is_tsubj() { printf '%s\n' "${tids[@]}" | grep -qx -- "$1"; }
# 6: multi-tissue FOD template; its warps (5D, both directions) go to hybrid/warps/
if ! isdone template; then
    redo_after template
    say "[6/14] population_template (WM FOD + GM + CSF) from ${#tids[@]} subjects, robust_mass, -voxel_size ${tvox}"
    rm -rf "${H:?}"; mkdir -p "$H/fod_input" "$H/gm_input" "$H/csf_input" "$H/mask_input"
    for t in "${tids[@]}"; do
        ln -sfn "$S/$t/wmfod_norm.mif" "$H/fod_input/$t.mif"
        ln -sfn "$S/$t/gm_norm.mif" "$H/gm_input/$t.mif"
        ln -sfn "$S/$t/csf_norm.mif" "$H/csf_input/$t.mif"
        ln -sfn "$S/$t/mask.mif" "$H/mask_input/$t.mif"
    done
    run population_template "$H/fod_input" "$H/fod_template.mif" "$H/gm_input" "$H/gm_template.mif" \
        "$H/csf_input" "$H/csf_template.mif" -mask_dir "$H/mask_input" -initial_alignment robust_mass \
        -voxel_size ${tvox} -warp_dir "$H/warps" -template_mask "$H/fod_template_mask.mif" -linear_no_pause \
        -nthreads $ncpu ${scratch:+-scratch "$scratch"} -force
    mark template
else say "[6/14] FOD population template exists"; fi

# 7: the other subjects get their FOD warp from mrregister (the same 3 tissues), in the same 5D format
step_reg() {
    local id=$1 o="$S/$1"
    isdone reg_$id && return 0
    redo_after "reg_*" "$id"
    if ! is_tsubj "$id"; then
        run mrregister "$o/wmfod_norm.mif" "$H/fod_template.mif" "$o/gm_norm.mif" "$H/gm_template.mif" \
            "$o/csf_norm.mif" "$H/csf_template.mif" -mask1 "$o/mask.mif" -mask2 "$H/fod_template_mask.mif" \
            -nl_warp_full "$H/warps/$id.mif" -nthreads $tps -force
    fi
    [ -f "$H/warps/$id.mif" ] || { say "ERROR: no FOD warp for $id ($H/warps/$id.mif)"; exit 1; }
    mark reg_$id
}
say "[7/14] FOD warps (template subjects: population_template's; others: mrregister)"; each step_reg

# grids: the T1 work is done at 1 mm on the template's field of view
if ! isdone t1grid; then
    redo_after t1grid
    run "mrconvert '$H/fod_template.mif' -coord 3 0 -axes 0,1,2 - | mrgrid - regrid -voxel 1.0 '$H/grid_1mm.nii.gz' -force"
    run "mrconvert '$H/fod_template.mif' -coord 3 0 -axes 0,1,2 - | mrgrid - regrid -template '$H/grid_1mm.nii.gz' -interp linear '$H/l0_template_1mm.nii.gz' -force"
    mark t1grid
fi

scale_t1() {  # scale_t1 <in> <mask> <out>: brain median -> 1000, no negatives (cubic overshoot)
    local med; med=$(mrstats "$1" -mask "$2" -output median 2>>"$log") || { say "ERROR: mrstats on $1"; exit 1; }
    run mrcalc "$1" 1000 "$med" -div -mult 0 -max "$3" -force
}
# 7a: every T1 into FOD-template space (1 mm) with its FOD warp
step_t1warp() {
    local id=$1 o="$S/$1" p x; p=$(prepdir "$1"); x="$H/tmp/$1"
    isdone t1warp_$id && return 0
    redo_after "t1warp_*" "$id"
    rm -rf "${x:?}"; mkdir -p "$x" "$H/t1"
    # the T1 in the DWI's space, header only (no regridding): for native DWI the inverse of
    # KUL_dwiprep_anat's rigid DWI -> T1 registration; reg2T1w DWI already is in T1 space
    if [ "$space" = native ]; then
        run mrtransform "$p/T1w/T1w_BrainExtractionBrain.nii.gz" -linear "$p/dwi_reg/rigid_out0GenericAffine_mrtrix.txt" -inverse "$o/T1_in_dwi_space.mif" -force
        run mrtransform "$p/T1w/T1w_mask.nii.gz" -linear "$p/dwi_reg/rigid_out0GenericAffine_mrtrix.txt" -inverse -datatype uint8 "$o/T1_mask_in_dwi_space.mif" -force
    else
        run mrconvert "$p/T1w/T1w_BrainExtractionBrain.nii.gz" "$o/T1_in_dwi_space.mif" -force
        run mrconvert "$p/T1w/T1w_mask.nii.gz" -datatype uint8 "$o/T1_mask_in_dwi_space.mif" -force
    fi
    run warpconvert "$H/warps/$id.mif" warpfull2deformation -template "$H/grid_1mm.nii.gz" -from 1 "$x/def.mif" -force
    run mrtransform "$o/T1_in_dwi_space.mif" -warp "$x/def.mif" -interp cubic "$x/t1.mif" -nthreads $tps -force
    run mrtransform "$o/T1_mask_in_dwi_space.mif" -warp "$x/def.mif" -interp nearest -datatype uint8 "$H/t1/BM_$id.nii.gz" -nthreads $tps -force
    scale_t1 "$x/t1.mif" "$H/t1/BM_$id.nii.gz" "$H/t1/T1w_$id.nii.gz"
    rm -rf "${x:?}"
    mark t1warp_$id
}
say "[7a/14] T1s into FOD-template space (1 mm)"; each step_t1warp

if ! isdone t1template; then
    redo_after t1template
    say "[7a/14] T1 template: median of the ${#tids[@]} template subjects' T1s; registration mask"
    files=(); masks=""
    for t in "${tids[@]}"; do files+=("$H/t1/T1w_$t.nii.gz"); masks+=" '$H/t1/BM_$t.nii.gz'"; done
    run mrmath "${files[@]}" median "$H/t1/T1_template_init.nii.gz" -force
    # registration mask: brain in at least half of them, dilated 3 voxels
    run "mrmath $masks mean - | mrthreshold - -abs 0.5 - | maskfilter - dilate -npass 3 - | mrconvert - -datatype uint8 '$H/t1/T1_template_regmask.nii.gz' -force"
    mark t1template
fi

ants_syn() {  # ants_syn <fixed> <moving> <output prefix> [more --metric ...]: SyN, CC radius 4 (the ANTs template defaults)
    local f=$1 m=$2 out=$3; shift 3
    antsRegistration --dimensionality 3 --float 1 --output "[${out}_,${out}_warped.nii.gz]" \
        --interpolation Linear --use-histogram-matching 0 --winsorize-image-intensities "[0.005,0.995]" \
        --transform "SyN[0.1,3,0]" --metric "CC[$f,$m,1,4]" "$@" \
        --convergence "[${ants_iter},1e-6,10]" --shrink-factors ${ants_shrink} --smoothing-sigmas ${ants_smooth}vox \
        --masks "[$H/t1/T1_template_regmask.nii.gz,NULL]" > "${out}_ants.log" 2>&1 \
        || { echo "antsRegistration failed: see ${out}_ants.log"; return 1; }
}
# 7b: refine the T1 template; every round registers the FOD-warped T1s (never the previous
# round's output) to the current template and takes the median; no shape update, so the
# template stays in FOD-template space
step_t1refine() { run ants_syn "$fixed" "$H/t1/T1w_$1.nii.gz" "$R/$1"; }
fixed="$H/t1/T1_template_init.nii.gz"
for k in $(seq 1 "$t1_rounds"); do
    R="$H/t1/refine/round$k"
    if ! isdone t1refine_$k; then
        redo_after "t1refine_*"
        for j in $(seq $((k + 1)) "$t1_rounds"); do rm -f "$fba/.done/t1refine_$j"; done
        say "[7b/14] T1 template refinement, round $k/$t1_rounds (ANTs SyN, ${#tids[@]} T1s)"
        rm -rf "${R:?}"; mkdir -p "$R"
        each step_t1refine "${tids[@]}"
        files=(); for t in "${tids[@]}"; do files+=("$R/${t}_warped.nii.gz"); done
        run "mrmath $(printf "'%s' " "${files[@]}") median - | mrcalc - 0 -max '$R/template.nii.gz' -force"
        say "  round $k: mean |change| of the template in the mask: $(mrcalc "$R/template.nii.gz" "$fixed" -sub -abs - 2>/dev/null | mrstats - -mask "$H/t1/T1_template_regmask.nii.gz" -output mean 2>/dev/null)"
        find "$R" -maxdepth 1 -name '*Warp.nii.gz' -delete   # only the warped T1s and the template are kept
        mark t1refine_$k
    fi
    fixed="$R/template.nii.gz"
done
cp -f "$fixed" "$H/t1/T1_template.nii.gz"

# 7c: per subject, ANTs SyN of the FOD-warped T1 (+ WM-FOD l=0 at weight 0.5) to the T1 template;
# the ANTs warp as an MRtrix deformation, composed with the FOD warp: D(x) = D_fod(D_ants(x)),
# template grid -> subject, the convention of mrregister's -nl_warp (subject2template_warp.mif)
step_hybrid() {
    local id=$1 o="$S/$1" x="$H/tmp/$1" i
    isdone hybrid_$id && return 0
    redo_after "hybrid_*" "$id"
    rm -rf "${x:?}"; mkdir -p "$x" "$H/reg" "$H/t1_hybrid"
    run warpconvert "$H/warps/$id.mif" warpfull2deformation -template "$H/grid_1mm.nii.gz" -from 1 "$x/dfod1.mif" -force
    run warpconvert "$H/warps/$id.mif" warpfull2deformation -template "$H/fod_template.mif" -from 1 "$o/subject2template_warp_fodonly.mif" -force
    run "mrconvert '$o/wmfod_norm.mif' -coord 3 0 -axes 0,1,2 - | mrtransform - -warp '$x/dfod1.mif' -interp linear '$x/l0.nii.gz' -nthreads $tps -force"
    run ants_syn "$H/t1/T1_template.nii.gz" "$H/t1/T1w_$id.nii.gz" "$x/ants" \
        --metric "CC[$H/l0_template_1mm.nii.gz,$x/l0.nii.gz,0.5,4]"
    cp -f "$x/ants_ants.log" "$H/reg/${id}_ants.log"
    run warpinit "$H/grid_1mm.nii.gz" "$x/id[].nii" -force
    for i in 0 1 2; do
        run antsApplyTransforms -d 3 -e 0 -i "$x/id$i.nii" -o "$x/aw$i.nii" -r "$H/grid_1mm.nii.gz" \
            -t "$x/ants_0Warp.nii.gz" --default-value 2147483647
    done
    run warpcorrect "$x/aw[].nii" "$x/dants1.mif" -marker 2147483647 -nthreads $tps -force
    run mrtransform "$x/dfod1.mif" -warp "$x/dants1.mif" -interp linear "$x/dhyb1.mif" -nthreads $tps -force
    run mrgrid "$x/dants1.mif" regrid -template "$H/fod_template.mif" -interp linear "$x/dants.mif" -nthreads $tps -force
    run mrtransform "$o/subject2template_warp_fodonly.mif" -warp "$x/dants.mif" -interp linear \
        "$o/subject2template_warp.mif" -nthreads $tps -force
    run mrtransform "$o/mask.mif" -warp "$o/subject2template_warp.mif" \
        -interp nearest -datatype bit "$o/dwi_mask_in_template_space.mif" -force
    # the T1 through the composed deformation (one interpolation from the subject's T1)
    run mrtransform "$o/T1_in_dwi_space.mif" -warp "$x/dhyb1.mif" -interp cubic "$x/t1.mif" -nthreads $tps -force
    run mrtransform "$o/T1_mask_in_dwi_space.mif" -warp "$x/dhyb1.mif" -interp nearest -datatype uint8 \
        "$H/t1_hybrid/BM_$id.nii.gz" -nthreads $tps -force
    scale_t1 "$x/t1.mif" "$H/t1_hybrid/BM_$id.nii.gz" "$H/t1_hybrid/T1w_$id.nii.gz"
    rm -rf "${x:?}"
    mark hybrid_$id
}
say "[7c/14] hybrid warps: ANTs SyN (T1 + WM-FOD l=0) composed with the FOD warps"; each step_hybrid

# 7d: the FOD (and GM) template rebuilt through the hybrid warps; T1 template likewise
step_hybfod() {
    local id=$1 o="$S/$1"
    run mrtransform "$o/wmfod_norm.mif" -warp "$o/subject2template_warp.mif" -reorient_fod yes \
        "$H/fod_hybrid/$id.mif" -nthreads $tps -force
    run mrtransform "$o/gm_norm.mif" -warp "$o/subject2template_warp.mif" "$H/gm_hybrid/$id.mif" -nthreads $tps -force
}
if ! isdone hybridtemplate; then
    redo_after hybridtemplate
    say "[7d/14] hybrid FOD template (mean of ${#tids[@]} reoriented FODs), GM and T1 templates"
    rm -rf "${H:?}/fod_hybrid" "${H:?}/gm_hybrid"; mkdir -p "$H/fod_hybrid" "$H/gm_hybrid"
    each step_hybfod "${tids[@]}"
    files=(); gms=(); t1s=()
    for t in "${tids[@]}"; do files+=("$H/fod_hybrid/$t.mif"); gms+=("$H/gm_hybrid/$t.mif"); t1s+=("$H/t1_hybrid/T1w_$t.nii.gz"); done
    run mrmath "${files[@]}" mean "$T/wmfod_template.mif" -force
    run mrmath "${gms[@]}" mean "$H/gm_template_hybrid.mif" -force
    run "mrmath $(printf "'%s' " "${t1s[@]}") median - | mrcalc - 0 -max '$T/T1_template.nii.gz' -force"
    rm -rf "${H:?}/fod_hybrid" "${H:?}/gm_hybrid" "${H:?}/tmp"
    mark hybridtemplate
fi

# 7e: QC, FOD-only vs hybrid warps per subject (a warning when it cannot run; tried again next time)
if ! isdone hybridqc; then
    say "[7e/14] QC: FOD-only vs hybrid warps (WM peak angle, GM and T1 correlation with the templates)"
    if qpy=$(KUL_find_python numpy scipy nibabel); then
        if "$qpy" "$kul_main_dir/share/dwiprep/KUL_fba_hybrid_eval.py" "$fba" "$njobs" "$tps" "${tids[*]}" "${ids[@]}" \
                >> "$log" 2>&1; then
            mark hybridqc
            sed 's/^/  /' "$H/hybrid_eval_summary.txt" | tee -a "$log"
        else say "WARNING: the QC failed (see $log); the analysis goes on"; fi
    else say "WARNING: no python with numpy, scipy and nibabel (set KUL_PYTHON): QC skipped"; fi
else sed 's/^/  /' "$H/hybrid_eval_summary.txt" 2>/dev/null | tee -a "$log"; fi
fi   # -m

# ---- 8. template mask ----------------------------------------------------------------
if ! isdone template_mask; then
    redo_after template_mask
    say "[8/14] template mask (intersection of the warped masks)"
    files=(); for id in "${ids[@]}"; do files+=("$S/$id/dwi_mask_in_template_space.mif"); done
    run mrmath "${files[@]}" min "$T/template_mask.mif" -datatype bit -force
    mark template_mask
fi

# ---- 9. fixel mask ----------------------------------------------------------------------
if ! isdone fixel_mask; then
    redo_after fixel_mask
    # the metric folders share the fixel mask's index: made for an earlier mask, they must go
    rm -rf "${T:?}/fd" "${T:?}/fc" "${T:?}/log_fc" "${T:?}/fdc"
    say "[9/14] template fixel mask (fod2fixel -fmls_peak_value ${peak})"
    rm -rf "$T/fixel_mask"
    run fod2fixel -mask "$T/template_mask.mif" -fmls_peak_value ${peak} "$T/wmfod_template.mif" "$T/fixel_mask" -force
    mark fixel_mask
fi
say "  fixels in the template mask: $(mrinfo -size "$T/fixel_mask/directions.mif" | awk '{print $1}') (the documentation expects a few hundred thousand; check the mask)"

# ---- 10. FD, 11. FC ----------------------------------------------------------------------
mkdir -p "$T/fd" "$T/fc"
step_fixels() {
    local id=$1 o="$S/$1"
    isdone fixels_$id && return 0
    rm -f "$fba/.done/fd_$id" "$fba/.done/fdc_$id" "$fba/.done/smooth_"* "$fba/.done/stats_"*
    run mrtransform "$o/wmfod_norm.mif" \
        -warp "$o/subject2template_warp.mif" -reorient_fod no "$o/fod_in_template_space_NOT_REORIENTED.mif" -nthreads $tps -force
    rm -rf "$o/fixel_in_template_space_NOT_REORIENTED" "$o/fixel_in_template_space"
    run fod2fixel -mask "$T/template_mask.mif" "$o/fod_in_template_space_NOT_REORIENTED.mif" \
        "$o/fixel_in_template_space_NOT_REORIENTED" -afd fd.mif -nthreads $tps -force
    run fixelreorient "$o/fixel_in_template_space_NOT_REORIENTED" "$o/subject2template_warp.mif" \
        "$o/fixel_in_template_space" -nthreads $tps -force
    mark fixels_$id
}
say "[10-11/14] FD (fixelcorrespondence) and FC (warp2metric -fc)"; each step_fixels
# These two write into the shared template/fd and template/fc fixel directories, whose
# index/directions files the first writer creates: run them one subject at a time
# (seconds each), in parallel they race and refuse to write.
for id in "${ids[@]}"; do
    isdone fd_$id || { rm -f "$fba/.done/fdc_$id" "$fba/.done/smooth_"* "$fba/.done/stats_"*; run fixelcorrespondence "$S/$id/fixel_in_template_space/fd.mif" "$T/fixel_mask" "$T/fd" "$id.mif" -force; mark fd_$id; }
    isdone fc_$id || { rm -f "$fba/.done/logfc_$id" "$fba/.done/fdc_$id" "$fba/.done/smooth_"* "$fba/.done/stats_"*; run warp2metric "$S/$id/subject2template_warp.mif" -fc "$T/fixel_mask" "$T/fc" "$id.mif" -force; mark fc_$id; }
done
mkdir -p "$T/log_fc" "$T/fdc"
cp -f "$T/fc/index.mif" "$T/fc/directions.mif" "$T/log_fc/"
cp -f "$T/fc/index.mif" "$T/fc/directions.mif" "$T/fdc/"
for id in "${ids[@]}"; do
    isdone logfc_$id || { rm -f "$fba/.done/smooth_"* "$fba/.done/stats_"*; run mrcalc "$T/fc/$id.mif" -log "$T/log_fc/$id.mif" -force; mark logfc_$id; }
    isdone fdc_$id || { rm -f "$fba/.done/smooth_"* "$fba/.done/stats_"*; run mrcalc "$T/fd/$id.mif" "$T/fc/$id.mif" -mult "$T/fdc/$id.mif" -force; mark fdc_$id; }
done

# ---- 12. template tractogram, 13. connectivity and smoothing ---------------------------
# The tractogram files carry their counts in their names; the steps after them record which
# tractogram (matrix) and which matrix (smoothing) they were made from and are redone when
# KUL_FBA_TCKGEN / KUL_FBA_SIFT change, instead of reusing a test run's matrix.
if ! isdone tckgen_${ngen}; then
    say "[12/14] template tractogram: tckgen ${ngen}"
    run tckgen -angle 22.5 -maxlen 250 -minlen 10 -power 1.0 "$T/wmfod_template.mif" \
        ${seed_opt} "$T/template_mask.mif" -mask "$T/template_mask.mif" -select ${ngen} -cutoff ${peak} \
        "$tck_gen" -nthreads $ncpu -force
    rm -f "$fba/.done/tcksift_${ngen}_"*   # a new tractogram: its SIFT is redone
    mark tckgen_${ngen}
fi
if ! isdone tcksift_${ngen}_${nsift}; then
    say "[12/14] tcksift to ${nsift}"
    run tcksift "$tck_gen" "$T/wmfod_template.mif" "$tck_sift" \
        -term_number ${nsift} -nthreads $ncpu -force
    rm -f "$fba/.done/matrix"
    mark tcksift_${ngen}_${nsift}
fi
if ! isdone matrix "$tck_sift"; then
    [ -f "$fba/.done/matrix" ] && say "[13/14] the connectivity matrix was made from $(cat "$fba/.done/matrix"): redoing it from $tck_sift"
    say "[13/14] fixelconnectivity"
    rm -rf "$T/matrix"
    run fixelconnectivity "$T/fixel_mask" "$tck_sift" "$T/matrix" -nthreads $ncpu -force
    rm -f "$fba/.done/smooth_"* "$fba/.done/stats_"*
    mark matrix "$tck_sift"
fi
smooth_key=$(key_of "$tck_sift" "$(cat "$fba/.done/matrix")" "${ids[@]}")
for m in fd log_fc fdc; do
    if ! isdone smooth_$m "$smooth_key"; then
        say "[13/14] fixelfilter smooth: ${m}"
        rm -rf "$T/${m}_smooth"
        run fixelfilter "$T/$m" smooth "$T/${m}_smooth" -matrix "$T/matrix" -nthreads $ncpu -force
        rm -f "$fba/.done/stats_$m"
        mark smooth_$m "$smooth_key"
    fi
done

# ---- 14. statistics ----------------------------------------------------------------------
printf '%s.mif\n' "${ids[@]}" > "$T/files.txt"
if [ -n "$design" ]; then
    nrow=$(grep -cv '^\s*$' "$design")
    [ "$nrow" -eq ${#ids[@]} ] || { say "ERROR: design has $nrow rows, there are ${#ids[@]} subjects (order: $T/files.txt)"; exit 2; }
    # redone when the design, contrast, -x or the smoothed data change; earlier results are kept
    stats_key=$(key_of "$smooth_key" "$(md5sum < "$design")" "$(md5sum < "$contrast")" "$cfe_extra")
    for m in fd log_fc fdc; do
        if ! isdone stats_$m "$stats_key"; then
            if [ -d "$T/stats_${m}" ]; then
                _old="$T/stats_${m}_$(date -r "$T/stats_${m}" +%Y-%m-%d_%H-%M-%S)"
                mv "$T/stats_${m}" "$_old"
                say "[14/14] $T/stats_${m} was made with another design/contrast/-x or data: kept as $_old"
            fi
            say "[14/14] fixelcfestats: ${m}"
            if [ $cfe_contrast = pos ]; then
                run fixelcfestats "$T/${m}_smooth" "$T/files.txt" "$design" "$contrast" "$T/matrix" "$T/stats_${m}" \
                    ${cfe_extra} -nthreads $ncpu -force
            else
                run fixelcfestats "$T/${m}_smooth" "$T/files.txt" "$design" "$T/matrix" "$T/stats_${m}" \
                    -ttests "$contrast" ${cfe_extra} -nthreads $ncpu -force
            fi
            mark stats_$m "$stats_key"
        fi
    done
else
    say "[14/14] no -d/-c given: statistics not run. Subject order for the design matrix: $T/files.txt"
    say "        then rerun with -d design.txt -c contrast.txt (it resumes; only the statistics are added)"
fi
say "Done. Check (as the documentation asks): $T/template_mask.mif, $T/fixel_mask, and the population template."
[ "$tmethod" = hybrid ] && say "  Hybrid template: $T/wmfod_template.mif with its T1 template $T/T1_template.nii.gz; QC: $H/hybrid_eval.tsv"
