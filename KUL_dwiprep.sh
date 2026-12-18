#!/bin/bash
# Bash shell script to process diffusion & structural 3D-T1w MRI data
#
# Requires Mrtrix3, FSL, ants
#
# @ Stefan Sunaert - UZ/KUL - prof.sunaert@gmail.com
# @ Ahmed Radwan - KUL - radwanphd@gmail.com
#
# v0.1 - dd 09/11/2018 - created
version="v1.4 - dd 24/02/2026"

# Multiband factor, used only by shard-recon (-c) for its slice-timing model
# (-mb ${mb} -sorder 1,0). Left unset here on purpose: it is read from the dwi
# BIDS sidecar's MultibandAccelerationFactor at the point of use, and -M
# overrides that.
#
# This used to be hardcoded to 2. A wrong multiband factor does not crash
# dwimotioncorrect -- it silently produces a wrong motion correction, because
# the factor defines which slices were acquired simultaneously. Of the two
# studies to hand, one is MB2 and the other MB3, so the hardcoded value was
# already wrong for half of them with nothing to indicate it.
mb=""

# for some old studies, the header info is not available
# in that case one can set an environment variable
# e.g. export KUL_dwiprep_custom_dwifslpreproc="-rpe_none -pe_dir ap"
# it is entirely up to the user to set the correct parameters

kul_main_dir=$(dirname "$0")
script=$(basename "$0")
source $kul_main_dir/KUL_main_functions.sh
# $cwd, mrtrix3new & $log_dir is made in main_functions


# --------------------------------------------------------------------------------------------------------
# function Usage
function Usage {

cat <<USAGE

`basename $0` performs dMRI preprocessing.

Usage:

  `basename $0` -p participant <OPT_ARGS>

Example:

  `basename $0` -p pat001 -n 6 -d "tax dhollander"

Required arguments:

	 -p:  praticipant (BIDS name of the participant)


Optional arguments:

	 -d:  dwiprep options: can be dhollander, tax, tournier and/or lore_sd (default = dhollander) e.g. "tax dhollander"
	      dhollander: dhollander responses, then 3-tissue FODs with dwi2fod msmt_csd for multi-shell data,
	      or SS3T-CSD for single-shell (+b=0) data (share/dwiprep/ss3t). Both write response/dhollander_wmfod.mif.
	      lore_sd: only LoRE-SD (response/lore_sd/), no dhollander FODs unless dhollander is also given.
	 -N:  also write mtnormalise'd dhollander outputs (3-tissue bias field + global intensity
	      normalisation): response/dhollander_{wmfod,gm,csf}_norm.mif, and the normalisation field
	      as response/dhollander_mtnorm_field.mif. The unnormalised files are kept unchanged.
	      Needs dhollander in -d. Does not apply to lore_sd: its ODF has the same size in every
	      voxel (l=0 fixed), and it has no separate tissue compartments, so there is nothing to
	      normalise. Downstream: KUL_dwiprep_anat.sh -N and KUL_FWT_make_{VOIs,TCKs}.sh -N.
	 -F:  do NOT compute free-water eliminated DTI. By default the bi-tensor FWE-DTI model
	      (Pasternak 2009) is fitted on the native-resolution DWI and written to qa/fwe/
	      (fwe_f, fwe_FA, fwe_MD, fwe_AD, fwe_RD; on the grid of qa/fa.nii.gz, raw fit in
	      qa/fwe/native/). Multi-shell data: shells up to b=1500, no priors (Hoy 2014).
	      Single-shell data: spatial (tau 0.15) and tissue-MD (0.8e-3) priors, the setting
	      validated on b=1000 clinical data. KUL_dwiprep_anat.sh registers the maps to the
	      T1w, and KUL_FWT -Q profiles them. See share/dwiprep/KUL_dwi_fwe.py.
	 -u:  keep the native (acquired) resolution: dwi_preproced.mif is NOT upsampled to
	      1.3 mm, so everything derived from it -- dwi_mask, dwi_preproced_reg2T1w, the
	      tensor and qa/fa_reg2T1w.nii.gz, and hence KUL_FWT's VOI space -- stays at the
	      acquired resolution too. Default is to upsample (the MRtrix FBA recommendation:
	      estimate FODs on upsampled data rather than interpolating them afterwards).
	 -s:  session (BIDS session)
	 -n:  number of cpu for parallelisation (default 6)
	 -b:  use Synb0-DISCO instead of topup (requires docker)
	 -c:  use shard-recon instead of eddy
	      NOTE: shard-recon is incompatible with current MRtrix3 -- see the
	      warning printed when -c is given
	 -M:  multiband factor for shard-recon (default: MultibandAccelerationFactor
	      from the dwi BIDS sidecar). Only used with -c. A wrong value does not
	      fail, it silently produces a wrong motion correction.
	 -e:  options to pass to eddy (default "--slm=linear --repol")
	 -z:  multiband band-seam handling: off | check | auto | auto_mbn (default: off)
	      The dark slice at N/2 (between the two multiband bands) is screened in every phase-encoding group of
	      dwi/degibbs.mif (dip < 0.95 on the mean of all volumes; 0.95-0.98 is flagged; otherwise untouched).
	        check: screen only, write the QC (qa/seam/), never change the data
	        auto : screen and, only where the dip is present, divide out a smooth gain; the uncorrected series
	               is kept as dwi/degibbs_preseam.mif
	        auto_mbn: auto, plus EXPERIMENTAL correction of MB>2 data. An MB=M series has M-1 band
	               interfaces (slices k*N/M); check and auto screen them and report any dip in the QC but
	               never change MB>2 data; only auto_mbn corrects them. MB=2 is the same in auto and auto_mbn.
	      Runs after dwidenoise+mrdegibbs and before dwifslpreproc/shard-recon; only for
	      MultibandAccelerationFactor >= 2 in the dwi sidecar. See share/dwiprep/KUL_dwiprep_seam.py
	 -v:  show output from mrtrix commands (0=silent, 1=normal, 2=verbose; default=1)
	 -r:  use reverse phase data only for topup and not for further processing
	 -m:  specify the dwi2mask method (1=hdbet, 2=b02template-ants, 3=legacy; 4=synthstrip; default = 3)
	 -x:  optional, give full path to custom output directory
	 -f:  compulsory for lore-sd, provide the name for the conda env where lore_sd is installed
	 		The script will quite if user asks for lore-sd but doesn't provide this


Documentation:

	This script preprocesses dMRI data using MRtrix3.
	It uses input data organised in the BIDS format.
	It perfoms the following:
		1/ contactenation of different dMRI datasets accounting for differential intensity scaling using dwicat
		2/ dwidenoise
		3/ mrdegibs
		3b/ (only with -z check|auto|auto_mbn) multiband seam screening and, with auto (MB=2; auto_mbn also MB>2), correction, per phase-encoding group
		4/ dwifslpreproc or shard-recon, either using topup or synb0-disco
		5/ dwibiascorrects
		6/ upsampling to an isotropic resolution of 1.3 mm (skipped with -u, see below)
		7/ creation of dwi_mask
		8/ response estimation and FODs (dhollander: msmt_csd if multi-shell, SS3T-CSD if single-shell)
		8b/ (only with -N) mtnormalise of the dhollander WM/GM/CSF outputs, written alongside them
		9: outputs an ADC, FA en DEC image in the for quality assurance purpose
		   and the free-water eliminated DTI maps in qa/fwe/ (unless -F)


USAGE

	exit 1
}

# CHECK COMMAND LINE OPTIONS -------------
#
# Set defaults
ncpu=6 # default if option -n is not given
verbose_level=1
local_verbose_level=1 # default if option -v is not given
rev_only_topup=0
synb0=0
total_errorcount=0
dwipreproc_options="dhollander"
use_upsampled=1
dwi2mask_method=3
shard=0
seam=off
mtnorm=0
fwe=1

# Specify additional options for FSL eddy
eddy_options="--slm=linear --repol"


# Set required options
p_flag=0
s_flag=0
v_flag=0

if [ "$#" -lt 1 ]; then
	Usage >&2
	exit 1

else

	while getopts "p:s:n:d:e:m:v:x:f:M:z:rbcuNF" OPT; do

		case $OPT in
		p) #participant
			p_flag=1
			participant=$OPTARG
		;;
		s) #session
			s_flag=1
			ses=$OPTARG
		;;
		n) #ncpu
			ncpu=$OPTARG
		;;
		d) #dwipreproc_options
			dwipreproc_options=$OPTARG
		;;
		e) #eddy_options
			eddy_options=$OPTARG
		;;
		m) #dwi2mask options
			dwi2mask_method=$OPTARG
		;;
		v) #verbose
			local_verbose_level=$OPTARG
		;;
		r) #rev_only topup
			rev_only_topup=1
		;;
		b) #use SynB0-DISCO
			synb0=1
		;;
		c) #shard
			shard=1
		;;
		M) #multiband factor (shard-recon only; overrides the BIDS sidecar)
			mb=$OPTARG
		;;
		z) #multiband band-seam screening (check) or screening + correction (auto; auto_mbn also MB>2, experimental) after degibbs
			seam=$OPTARG
			case $seam in off|check|auto|auto_mbn) ;; *) echo "ERROR: -z takes off, check, auto or auto_mbn (got '$seam')" >&2; exit 1;; esac
		;;
		u) #use native (non-upsampled) data
			use_upsampled=0
		;;
		N) #also write mtnormalise'd dhollander outputs (*_norm.mif)
			mtnorm=1
		;;
		F) #skip free-water eliminated DTI
			fwe=0
		;;
		x) #use this directory for preproc and output
			preproc=$OPTARG
		;;
		f) # use the name specified for lore_sd env name 
			loresd_env=$OPTARG
		;;
		\?)
			echo "Invalid option: -$OPTARG" >&2
			echo
			Usage >&2
			exit 1
		;;
		:)
			echo "Option -$OPTARG requires an argument." >&2
			echo
			Usage >&2
			exit 1
		;;
		esac

	done

fi

# check for required options
if [ $p_flag -eq 0 ] ; then
	echo
	echo "Option -p is required: give the BIDS name of the participant." >&2
	echo
	exit 2
fi

# The seam (-z) and free-water (default, -F to skip) steps are python scripts that
# need numpy, scipy and nibabel. Resolve the interpreter now and stop at once if none
# has them: the python3 on PATH is whatever conda env is active (KUL_dicom lacks
# nibabel), and a missing package used to surface hours later as a WARNING only.
kul_py=""
if [ $fwe -eq 1 ] || [ "$seam" != "off" ]; then
	_py_for=""; [ $fwe -eq 1 ] && _py_for="free-water DTI"
	[ "$seam" != "off" ] && _py_for="${_py_for:+${_py_for} and }-z ${seam}"
	if ! kul_py=$(KUL_find_python numpy scipy nibabel); then
		echo "ERROR: no python with numpy, scipy and nibabel found (needed by" >&2
		echo "       ${_py_for}). Tried \$KUL_PYTHON, python3 on PATH," >&2
		echo "       the conda env \${KUL_PYTHON_ENV:-scilpy} and fspython. Set KUL_PYTHON=<python>," >&2
		echo "       or skip free-water DTI with -F." >&2
		exit 1
	fi
fi

# MRTRIX and others verbose or not?
if [ $local_verbose_level -eq 0 ] ; then
	export MRTRIX_QUIET=1
	verbose_level=0
elif [ $local_verbose_level -eq 1 ] ; then
	export MRTRIX_QUIET=1
	verbose_level=1
elif [ $local_verbose_level -eq 2 ] ; then
	export MRTRIX_QUIET=0
	verbose_level=2
fi


if [[ $dwipreproc_options == *"lore_sd"* ]]; then
	# Did user specify conda env name?
	if [[ -z "$loresd_env" ]]; then
		echo "ERROR: lore_sd was requested in the dwipreproc options, but no conda env was given."
		echo "       Supply the conda env that has lore_sd installed with:  -f <conda_env_name>"
		exit 1
	fi
	# optional but recommended: confirm the env actually exists
	if ! conda env list | awk '{print $1}' | grep -qx "$loresd_env"; then
		echo "ERROR: conda env '$loresd_env' was not found (checked 'conda env list')."
		exit 1
	fi

	echo "       conda env provided where lore_sd is installed $loresd_env"

fi

# -N normalises the dhollander 3-tissue outputs. Checked here, before any processing,
# so a config mistake does not surface hours later.
if [ $mtnorm -eq 1 ]; then
	if [[ $dwipreproc_options != *"dhollander"* ]]; then
		echo "ERROR: -N (mtnormalise) needs the dhollander 3-tissue outputs, but -d is '$dwipreproc_options'."
		echo "       mtnormalise does not apply to lore_sd, tax or tournier (no separate WM/GM/CSF compartments;"
		echo "       the LoRE-SD ODF also already has the same size in every voxel). Add dhollander to -d or drop -N."
		exit 1
	fi
	if [[ $dwipreproc_options == *"lore_sd"* ]]; then
		echo "       -N: only the dhollander outputs are normalised; the LoRE-SD ODF is left as it is."
	fi
fi

# REST OF SETTINGS ---

# timestamp
start=$(date +%s)

# Some parallelisation
FSLPARALLEL=$ncpu; export FSLPARALLEL
OMP_NUM_THREADS=$ncpu; export OMP_NUM_THREADS

#d=$(date "+%Y-%m-%d_%H-%M-%S")
#log=log/log_${d}.txt

if [[ $synb0 -eq 1 ]] && [[ $mrtrix3new -lt 2 ]]; then
	kul_echo "Synb0 usage needs a newer version of MRTrix3 than the one you have installed. Please update to 3.0.3-xxx > 100"
	exit 1
fi


### Functions ---------------------------------------
function KUL_dwiprep_convert {
	# test if conversion has been done
	if [ ! -f ${preproc}/dwi_orig.mif ]; then

		kul_echo " Preparing datasets from BIDS directory..."
		#echo "preproc: $preproc"

		if [ $number_of_bids_dwi_found -eq 1 ]; then #FLAG, if comparing dMRI sequences, they should not be catted

			kul_echo "   only 1 dwi dataset, scaling not necessary"
			dwi_base=${bids_dwi_found%%.*}
			mrconvert ${dwi_base}.nii.gz -fslgrad ${dwi_base}.bvec ${dwi_base}.bval \
			-json_import ${dwi_base}.json -strides 1:3 -force \
			-clear_property comments -nthreads $ncpu ${preproc}/dwi_orig.mif
			
		else

			kul_echo "   found $number_of_bids_dwi_found dwi datasets, checking number_of slices (and adjusting), scaling & catting"

			### find number of slices of the multiple datasets and correct if necessary
			dwi_i=1
			for dwi_file in $bids_dwi_found; do
				dwi_base=${dwi_file%%.*}

				# read the number of slices
				ns_dwi[dwi_i]=$(mrinfo ${dwi_base}.nii.gz -size | awk '{print $(NF-1)}')
				kul_echo "   dataset p${dwi_i} has ${ns_dwi[dwi_i]} as number of slices"
				
				((dwi_i++))
			done

			max=10000000
			for i in "${ns_dwi[@]}"
				do
				# Update max if applicable
				if [[ "$i" -lt "$max" ]]; then
					max="$i"
				fi
			done

			# echo "Max is: $max"
			((max--))


			# convert each file and make a mean b0
			dwi_i=1
			for dwi_file in $bids_dwi_found; do
				dwi_base=${dwi_file%%.*}
				#echo "dwi_base: $dwi_base"
				
				kul_echo "   converting ${dwi_base}.nii.gz to mif"
				mrconvert ${dwi_base}.nii.gz -fslgrad ${dwi_base}.bvec ${dwi_base}.bval \
				-json_import ${dwi_base}.json ${raw}/dwi_p${dwi_i}.mif -strides 1:3 -coord 2 0:${max} \
				-force -clear_property comments -nthreads $ncpu

				((dwi_i++))
			done

			# dwicat the files together
			kul_echo "   performing dwicat"
			dwicat ${raw}/dwi_p?.mif ${preproc}/dwi_orig.mif #-nocleanup 

		fi

	else

		kul_echo " Conversion has been done already... skipping to next step"

fi
}

function KUL_dwiprep_seam {
	# screening gate + correction of the multiband dark seam slice(s): MB=2 validated, MB>2 experimental (see share/dwiprep/KUL_dwiprep_seam.py);
	# the uncorrected series is kept as dwi/degibbs_preseam.mif, nothing is deleted
	mkdir -p qa/seam
	local dry_opt=""
	[ "$seam" = "check" ] && dry_opt="--dry"   # check: screen + QC only, nothing is written or replaced
	[ "$seam" = "auto_mbn" ] && dry_opt="--mbn"   # also correct MB>2 band interfaces (experimental)
	# A failure removes dwi/degibbs.mif so that a rerun redoes denoise/degibbs and this step
	# (otherwise the rerun skips part 1 and eddy runs on uncorrected data); the caller stops.
	"${kul_py}" ${kul_main_dir}/share/dwiprep/KUL_dwiprep_seam.py dwi/degibbs.mif dwi/degibbs_seam.mif qa/seam $dry_opt \
		> qa/seam/seam_stdout.txt 2>&1 || { cat qa/seam/seam_stdout.txt; rm -f dwi/degibbs.mif dwi/degibbs_seam.mif; return 1; }
	cat qa/seam/seam_stdout.txt
	if [ "$seam" = "check" ]; then
		kul_echo "seam check mode: data left unchanged (SEAM_RESULT=corrected above means -z auto WOULD correct it)"
	elif grep -q '^SEAM_RESULT=corrected' qa/seam/seam_stdout.txt; then
		mv -f dwi/degibbs.mif dwi/degibbs_preseam.mif && mv -f dwi/degibbs_seam.mif dwi/degibbs.mif
	fi
}

function kul_dwi2mask {

	task_in1="dwiextract ${dwi2mask_image_in} dwi/bzeros.mif -bzero -force \
	&& dwiextract ${dwi2mask_image_in} dwi/nonbzeros.mif -no_bzero -force \
	&& mrcat -force -nthreads ${ncpu} dwi/bzeros.mif dwi/nonbzeros.mif dwi/rearranged_dwis.mif"
	
	if [ $mrtrix3new -eq 2 ]; then
		if [ $dwi2mask_method -eq 1 ];then
			task_in2="dwi2mask hdbet \
				dwi/rearranged_dwis.mif ${dwi2mask_mask_out} -nthreads $ncpu -force"
		elif [ $dwi2mask_method -eq 2 ];then
			task_in2="dwi2mask b02template -software antsfull -template ${kul_main_dir}/atlases/Temp_4_KUL_dwiprep/UKBB_fMRI_mod.nii.gz \
				${kul_main_dir}/atlases/Temp_4_KUL_dwiprep/UKBB_fMRI_mod_brain_mask.nii.gz \
				dwi/rearranged_dwis.mif ${dwi2mask_mask_out} -nthreads $ncpu -force"
		elif [ $dwi2mask_method -eq 3 ];then
			task_in2="dwi2mask legacy \
				dwi/rearranged_dwis.mif ${dwi2mask_mask_out} -nthreads $ncpu -force"
		elif [ $dwi2mask_method -eq 4 ];then
			task_in2="dwi2mask synthstrip \
				dwi/rearranged_dwis.mif ${dwi2mask_mask_out} -nthreads $ncpu -force"
		fi
	else
		task_in2="dwi2mask \
				dwi/rearranged_dwis.mif ${dwi2mask_mask_out} -nthreads $ncpu -force"
	fi
	task_in="$task_in1; $task_in2"
	KUL_task_exec $verbose_level "${dwi2mask_message}" "${dwi2mask_logfile}"
	rm -f dwi/rearranged_dwis.mi
	
}

function kul_mrview_figure {

	capture="-capture.folder $capture_dir -capture.prefix $capture_prefix -noannotations -capture.grab"
	cmd="mrview -load $underlay 
		$mode_plane \
		$overlay \
		$capture \
		-force \
		$mrview_exit"
	echo $cmd
	eval $cmd

}

activate_conda_env () {
    # make 'conda activate' available inside this non-interactive script
    source "$(conda info --base)/etc/profile.d/conda.sh"
    conda activate "$1" || { echo "ERROR: failed to activate conda env '$1'"; exit 1; }
}

deactivate_conda_env () {
    conda deactivate
}

# --- MAIN ----------------
# start
bids_participant=BIDS/sub-${participant}

# Either a session is given on the command line
# If not the session(s) need to be determined.
if [ $s_flag -eq 1 ]; then

	# session is given on the command line
	search_sessions=${cwd}/BIDS/sub-${participant}/ses-${ses}

else

	# search if any sessions exist
	search_sessions=($(find ${cwd}/BIDS/sub-${participant} -type d | grep dwi))

fi

num_sessions=${#search_sessions[@]}
# no dwi folder (wrong -p, BIDS not made yet): stop, instead of a loop over nothing that
# ended in dwiprep_is_done.log
if [ $num_sessions -eq 0 ] || [ ! -d "${search_sessions[0]}" ]; then
	echo "ERROR: no BIDS dwi data for sub-${participant} under ${cwd}/BIDS" >&2
	exit 1
fi

kul_echo "  Number of BIDS sessions: $num_sessions"
kul_echo "    notably: ${search_sessions[@]}"


# ---- BIG LOOP for processing each session
for current_session in `seq 0 $(($num_sessions-1))`; do

	# set up directories
	long_bids_participant=${search_sessions[$current_session]}
	#echo $long_bids_participant
	bids_participant=${long_bids_participant%dwi}

	echo "long_bids_participant: $long_bids_participant"
	echo "bids_participant: $bids_participant"

	# Create the Directory to write preprocessed data in
	if [ ! $preproc ]; then
		preproc=${cwd}/dwiprep/sub-${participant}/$(basename $bids_participant)
	else 
		mkdir -p ${preproc}
	fi
	echo "preproc: $preproc"

	# Directory to put raw mif data in
	raw=${preproc}/raw

	# set up preprocessing & logdirectory
	mkdir -p ${preproc}/raw
	mkdir -p ${preproc}/log

	KUL_LOG_DIR="${preproc}/log"
	mkdir -p $KUL_LOG_DIR
	#echo $KUL_LOG_DIR
	d=$(date "+%Y-%m-%d_%H-%M-%S")
	#log=log/log_${d}.txt
	log=${KUL_LOG_DIR}/${script}_${d}.log

	kul_echo " Start processing $bids_participant"
	cd ${preproc}

	# STEP 1 - CONVERSION of BIDS to MIF ---------------------------------------------
	bids_dwi_search="$bids_participant/dwi/sub-*_dwi.nii.gz"
	bids_dwi_found=$(ls $bids_dwi_search)
	number_of_bids_dwi_found=$(echo $bids_dwi_found | wc -w)
	task_in="KUL_dwiprep_convert"
	KUL_task_exec $verbose_level "kul_dwiprep part 1: convert data to mif" "1_convert_mif"

	echo "number_of_bids_dwi_found: $number_of_bids_dwi_found"

	# Only keep the desired part of the dMRI
	# do this if rev_only_topup -eq 1, but not if there is only 1 dwi file (which means there is no rev phase)
	if [ $rev_only_topup -eq 1 ] && [ $number_of_bids_dwi_found -gt 1 ]; then

		if [ ! -f dwi_orig_norev.mif ]; then

			# Try to detect the phase encoding (pe) direction of the reverse phase images automatically
			# Assumed: this is the pe direction with the least images
			pe_directions_present=($(mrinfo ${preproc}/dwi_orig.mif -petable | sort | uniq -c))
			pe_first_count=${pe_directions_present[0]}
			pe_second_count=${pe_directions_present[5]}
			echo "preproc: $preproc"
			echo "pe_directions_present: ${pe_directions_present[@]}"
			echo "pe_first_count: $pe_first_count"
			echo "pe_second_count: $pe_second_count"
			if [ $pe_first_count -gt $pe_second_count ]; then
				pe_direction_to_keep="${pe_directions_present[1]},${pe_directions_present[2]},${pe_directions_present[3]}"
			else
				pe_direction_to_keep="${pe_directions_present[6]},${pe_directions_present[7]},${pe_directions_present[8]}"
			fi
			kul_echo "keeping $pe_direction_to_keep phase encoding direction"

			dwiextract ${preproc}/dwi_orig.mif -pe ${pe_direction_to_keep} ${preproc}/dwi_orig_norev.mif -force
			dwi_orig=dwi_orig_norev.mif

		fi 

	else

		dwi_orig=dwi_orig.mif

	fi


	# STEP 2 - DWI Preprocessing ---------------------------------------------

	mkdir -p dwi

	# Make a descent initial mask
	if [ ! -f dwi/dwi_orig_mask.nii.gz ]; then
		kul_echo "Making an initial brain mask..."
		dwi2mask_image_in=${dwi_orig}
		dwi2mask_mask_out="dwi/dwi_orig_mask.nii.gz"
		dwi2mask_message="kul_dwiprep part1: make an initial mask"
		dwi2mask_logfile="1_convert_mif"
		kul_dwi2mask
	fi

	# Do some qa: make FA/ADC of unprocessed images
	mkdir -p qa

	if [ ! -f qa/adc_orig.nii.gz ]; then

		kul_echo "Calculating initial FA/ADC/dec..."
		task_in="dwi2tensor $dwi_orig dwi_orig_dt.mif -mask dwi/dwi_orig_mask.nii.gz -force; \
			tensor2metric dwi_orig_dt.mif -fa qa/fa_orig.nii.gz -force; \
			tensor2metric dwi_orig_dt.mif -adc qa/adc_orig.nii.gz -force"
		KUL_task_exec $verbose_level "kul_dwiprep part 1: initial /ADC/DEC" "1_qa"
	fi

	# check if first 2 steps of dwi preprocessing are done
	if [ ! -f dwi/degibbs.mif ] && [ ! -f dwi_preproced.mif ]; then

		kul_echo "Start part 1 of preprocessing: dwidenoise & mrdegibbs"

		# dwidenoise
		kul_echo "dwidenoise..."
		# STEFAN: pretty sure the mask gives a masked topup_in in kul_dwifslpreproc,... \
		#    and this get's converted to b0.nii for synb0. No eyes in there anymore and this makes the fieldmap look really bad
		# dwidenoise $dwi_orig dwi/denoise.mif -noise dwi/noiselevel.mif -mask dwi/dwi_orig_mask.nii.gz -nthreads $ncpu -force
		task_in="dwidenoise $dwi_orig dwi/denoise.mif -noise dwi/noiselevel.mif -nthreads $ncpu -force"
		KUL_task_exec $verbose_level "kul_dwiprep part 2: dwidenoise" "2_dwidenoise"

		# mrdegibbs
		kul_echo "mrdegibbs..."
		task_in="mrdegibbs dwi/denoise.mif dwi/degibbs.mif -nthreads $ncpu -force; \
			rm dwi/denoise.mif"
		KUL_task_exec $verbose_level "kul_dwiprep part 2: mrdegibbs" "2_mrdegibbs"

		# dwigradcheck: scanner/conversion gradient-table conventions (axis order,
		# polarity) vary and silently produce wrong bvecs -- verify/correct here on
		# the denoised+degibbs'd data (cleaner signal for its test-tractography-based
		# coherence check than the raw data, and gradients are untouched by
		# denoise/degibbs so this result is equivalent to checking pre-denoise),
		# before the expensive motion/distortion correction step below gets run on
		# a wrong gradient table.
		kul_echo "dwigradcheck (pre-eddy)..."
		task_in="dwigradcheck dwi/degibbs.mif -mask dwi/dwi_orig_mask.nii.gz \
				-export_grad_mrtrix dwi/degibbs_grad_checked.b -force \
			&& mrconvert dwi/degibbs.mif dwi/degibbs_gradchecked.mif -grad dwi/degibbs_grad_checked.b -nthreads $ncpu -force \
			&& mv -f dwi/degibbs_gradchecked.mif dwi/degibbs.mif"
		KUL_task_exec $verbose_level "kul_dwiprep part 2: dwigradcheck" "2_dwigradcheck"

		# multiband band-seam: after denoise/degibbs (the seam gain does not scale the noise, so rescaling after
		# denoising does not inflate the noise MP-PCA sees) and before topup/eddy resample the data (-z check|auto)
		if [ "$seam" != "off" ]; then
			kul_echo "multiband seam screening/correction (-z ${seam})..."
			task_in="KUL_dwiprep_seam"
			if ! KUL_task_exec $verbose_level "kul_dwiprep part 2: multiband seam screening/correction" "2_seam"; then
				kul_echo "ERROR: multiband seam step (-z ${seam}) failed (see qa/seam/seam_stdout.txt); stopping"
				kul_echo "       before eddy so it does not run on uncorrected data. dwi/degibbs.mif was removed:"
				kul_echo "       a rerun redoes denoise/degibbs and the seam step."
				exit 1
			fi
		fi

	else

		kul_echo "part 1 of preprocessing has been done already... skipping to next step"

	fi


	# check if step 3 of dwi preprocessing is done (dwipreproc, i.e. motion and distortion correction takes very long)
	if [ ! -f dwi/geomcorr.mif ]  && [ ! -f dwi_preproced.mif ]; then

		# motion and distortion correction using rpe_header
		kul_echo "Start part 2 of preprocessing: dwipreproc (this takes time!)..."

		# prepare for Synb0-disco
		if [ $synb0 -eq 1 ]; then
				
			# run KUL_synb0 first and then use the new dwifslpreproc -topupfield option
			cd ${cwd}
			if [ $s_flag -eq 1 ]; then
				synb0_ses="-s $ses"
			else
				synb0_ses=""
			fi
			task_in="KUL_synb0.sh -p $participant $synb0_ses"
			KUL_task_exec $verbose_level "kul_dwiprep part 3: synb0" "3_synb0"
			cd ${preproc}
		fi

		# prepare eddy_options
		#echo "eddy_options: $eddy_options"
		full_eddy_options="--cnr_maps --residuals "${eddy_options}
		# Explicit --nthr for the CPU eddy path: eddy_cpu (FSL >=6.0.6, formerly
		# eddy_openmp) defaults to single-threaded as of FSL 6.0.7.8 and does not
		# honour OMP_NUM_THREADS (confirmed by FSL's own maintainers on Neurostars)
		# -- without this, eddy silently runs on a single core on any machine
		# without a working CUDA eddy_cuda -- and also when eddy_cuda is installed
		# but fails at run time (e.g. out of GPU memory because another process
		# holds it), since dwifslpreproc then falls back to the CPU binary with
		# the very same options. That fallback once ran single-threaded for 25 h.
		#
		# dwifslpreproc applies this one -eddy_options string to whichever binary
		# it ends up running, so add --nthr only if every candidate accepts it:
		# each eddy_cuda* on PATH plus the CPU binary it would fall back to. FSL
		# 6.0.7's eddy_cuda does (it lists --nthr and ignores it on the GPU);
		# older eddy_openmp / eddy_cuda builds may not, and an unknown option
		# makes eddy print its usage and exit. Mirrors the capability probe used
		# for topup below. Skipped if the user already passed --nthr via -e.
		if [[ "$full_eddy_options" != *"--nthr="* ]]; then
			eddy_cpu_bin=""
			compgen -c eddy_cpu >/dev/null 2>&1 && eddy_cpu_bin="eddy_cpu"
			[[ -z "$eddy_cpu_bin" ]] && compgen -c eddy_openmp >/dev/null 2>&1 && eddy_cpu_bin="eddy_openmp"
			eddy_nthr_ok=1
			eddy_nthr_blocker=""
			for eddy_bin in $(compgen -c eddy_cuda 2>/dev/null | sort -u) $eddy_cpu_bin; do
				if ! "$eddy_bin" --help 2>&1 | grep -q -- '--nthr'; then
					eddy_nthr_ok=0
					eddy_nthr_blocker="$eddy_bin"
				fi
			done
			if [[ -n "$eddy_cpu_bin" ]] && [ $eddy_nthr_ok -eq 1 ]; then
				full_eddy_options="$full_eddy_options --nthr=$ncpu"
			else
				kul_echo "eddy binary (${eddy_nthr_blocker:-none found}) on this FSL install does not advertise --nthr support; running without an explicit thread count"
			fi
		fi
		#echo "full_eddy_options: $full_eddy_options"


		# PREPARE FOR TOPUP and EDDY, but allways use rpe_header, since we start from BIDS format

		# read the pe table of the b0s of dwi_orig.mif
		IFS=$'\n'
		pe=($(dwiextract dwi_orig.mif -bzero - | mrinfo -petable -))
		echo "pe: $pe"
		# count how many b0s there are
		n_pe=$(echo ${#pe[@]})
		echo "n_pe: $n_pe"
		

		# in case there is a reverse phase information
		if [ $n_pe -gt 1 ]; then
			kul_echo "Prepare for topup: checking pe_scheme"

			# extract first b0
			dwiextract dwi_orig.mif -bzero - | mrconvert - -coord 3 0 raw/b0s_pe0.mif -force
			# get the pe_scheme of the first b0
			previous_pe=$(echo ${pe[0]})
			
			# read over the following b0s, and only keep 1 with a new b0 scheme

			for i in `seq 1 $(($n_pe-1))`; do

				current_pe=$(echo ${pe[$i]})
				echo "current_pe: $curre"
				if [ $previous_pe = $current_pe ]; then
					kul_echo "previous_pe=$previous_pe, current_pe=$current_pe"
					kul_echo "same pe scheme, skip"
				else
					kul_echo "previous_pe=$previous_pe, current_pe=$current_pe"
					kul_echo "new pe_scheme found, converting"
					dwiextract dwi_orig.mif -bzero - | mrconvert - -coord 3 $i raw/b0s_pe${i}.mif -force
					break 
				fi

				previous_pe=$current_pe

			done

			mrcat raw/b0s_pe*.mif dwi/se_epi_for_topup.mif -force

			# if shard-recon is the motion-correction algo, and there is reverse phase info, run topup first
			if [ $shard -eq 1 ] && [ $synb0 -eq 0 ]; then

				kul_echo "running topup for shard-recon"
				mkdir -p shard
				mrconvert dwi/se_epi_for_topup.mif shard/topup_in.nii -strides -1,+2,+3,+4 -export_pe_table shard/topup_datain.txt -force

				# Check if the input has an uneven number fo slices, than use another topup config.
				# see https://www.jiscmail.ac.uk/cgi-bin/wa-jisc.exe?A2=FSL;899f842a.2008
				topupin_num_slices=$(mrinfo -size shard/topup_in.nii | cut -d' ' -f 3)
				kul_echo "Number of slices in topupin data: $topupin_num_slices"

				if [ $((topupin_num_slices%2)) -eq 1 ]; then
				
					topup_cfg=b02b0_1.cnf

				else

					topup_cfg=b02b0.cnf

				fi

				fsl_topup_nthr_opt=""
				if topup --help 2>&1 | grep -q -- '--nthr'; then
					fsl_topup_nthr_opt=" --nthr=$ncpu"
				else
					kul_echo "topup on this FSL install does not advertise --nthr support; running without an explicit thread count"
				fi

				task_in="topup --imain=shard/topup_in.nii \
					--datain=shard/topup_datain.txt \
					--out=shard/field \
					--fout=shard/fieldmap.nii.gz \
					--config=$topup_cfg${fsl_topup_nthr_opt} --verbose"
				#	--subsamp=1,1,1,1,1,1,1,1,1 \
            	#	--miter=10,10,10,10,10,20,20,30,30 \
            	#	--lambda=0.00033,0.000067,0.0000067,0.000001,0.00000033,0.000000033,0.0000000033,0.000000000033,0.00000000000067"

				KUL_task_exec $verbose_level "kul_dwiprep part 3: topup for shard-recon" "3_topup_shard"


			elif [ $shard -eq 1 ] && [ $synb0 -eq 1 ]; then
				
				#  in case of synb0
				if [ $s_flag -eq 1 ];then
					dwifslprep_ses="ses-${ses}/"
				else
					dwifslprep_ses=""
				fi

				#echo ${cwd}/BIDS/derivatives/KUL_compute/sub-${participant}/${dwifslprep_ses}synb0/topup_fieldmap.nii.gz
				cp ${cwd}/BIDS/derivatives/KUL_compute/sub-${participant}/${dwifslprep_ses}synb0/topup_fieldmap.nii.gz \
					shard/fieldmap.nii.gz

			fi

		fi

		kul_echo "mrtrix3new: $mrtrix3new"
		kul_echo "synb0: $synb0"
		kul_echo "shard: $shard"
		kul_echo "rev_only_topup: $rev_only_topup"
		kul_echo "n_pe: $n_pe"


		# Set the options for dwifslpreproc
		if [ $synb0 -eq 1 ] && [ $shard -eq 0 ]; then

			#  in case of synb0
			if [ $s_flag -eq 1 ];then
				dwifslprep_ses="ses-${ses}/"
			else
				dwifslprep_ses=""
			fi
			dwifslpreproc_option="-topup_files ${cwd}/BIDS/derivatives/KUL_compute/sub-${participant}/${dwifslprep_ses}synb0/topup_ \
				-topup_field ${cwd}/BIDS/derivatives/KUL_compute/sub-${participant}/${dwifslprep_ses}synb0/topup_fieldmap.nii.gz"
		
		elif [ $synb0 -eq 0 ] && [ $shard -eq 0 ] && [ $n_pe -gt 1 ]; then
		
			#  in case a se_epi is given for tupop (a large number of b0)
			dwifslpreproc_option="-se_epi dwi/se_epi_for_topup.mif -align_seepi"
		
		elif [ $shard -eq 1 ] && [ $n_pe -gt 1 ]; then

			shard_fieldmap="-fieldmap shard/fieldmap.nii.gz"

		elif [ $shard -eq 1 ] && [ $n_pe -eq 1 ]; then	

			shard_fieldmap=""

		else

			# otherwise run the standard
			dwifslpreproc_option=""
		
		fi

		# Now run dwifslpreproc of shard-recon
		# note: maybe add -eddy_mask

		if [ $shard -eq 1 ]; then

			# --- shard-recon compatibility --------------------------------
			# shard-recon targets the MRtrix3 3.0.x python API: its scripts end
			# in mrtrix3.execute(). The dev branch moved that entry point into
			# mrtrix3.app._execute(usage, execute), so on a current MRtrix3
			# every shard-recon command dies immediately with
			#   AttributeError: module 'mrtrix3' has no attribute 'execute'
			# Fail here with an explanation rather than after denoise, degibbs
			# and topup have already run.
			if ! dwimotioncorrect --help > /dev/null 2>&1; then
				echo ""
				echo "  ERROR: dwimotioncorrect is not runnable."
				echo ""
				echo "  If it fails with \"module 'mrtrix3' has no attribute 'execute'\","
				echo "  shard-recon is built against an incompatible MRtrix3. It targets"
				echo "  the 3.0.x python API; the dev/CMake branch replaced mrtrix3.execute()"
				echo "  with mrtrix3.app._execute(usage, execute)."
				echo "  Installed MRtrix3: $(mrconvert -version 2>/dev/null | head -1)"
				echo ""
				echo "  Fix: build a classic (non-CMake) MRtrix3 3.0.x and rebuild"
				echo "  shard-recon against it, then put its bin/ first on PATH."
				echo "  shard-recon's own build needs that classic tree anyway -- it has"
				echo "  no CMake equivalent."
				echo ""
				echo "  Or drop -c / set shard_recon: 0 to use eddy instead."
				echo ""
				exit 1
			fi

			# --- multiband factor -----------------------------------------
			# Only shard needs it. Prefer -M, else the dwi BIDS sidecar. Never
			# guess: the factor says which slices were acquired simultaneously,
			# so a wrong one yields a plausible-looking but wrong correction.
			if [ -z "$mb" ]; then
				_dwi_json=$(find ${cwd}/BIDS/sub-${participant} -name "*_dwi.json" -type f 2>/dev/null | sort | head -1)
				if [ -n "$_dwi_json" ]; then
					mb=$(python3 -c "
import json,sys
try: v=json.load(open('$_dwi_json')).get('MultibandAccelerationFactor')
except Exception: sys.exit(0)
if isinstance(v,(int,float)) and v>=1: print(int(v))
" 2>/dev/null)
				fi
			fi
			if [ -z "$mb" ]; then
				echo ""
				echo "  ERROR: could not determine the multiband factor for shard-recon."
				echo "  Looked for MultibandAccelerationFactor in ${_dwi_json:-<no dwi json found>}"
				echo "  Pass it explicitly with -M <factor>."
				echo ""
				echo "  Not defaulting on purpose: a wrong multiband factor does not fail,"
				echo "  it silently produces a wrong motion correction."
				echo ""
				exit 1
			fi
			kul_echo "  shard-recon multiband factor: ${mb}"

			mkdir -p shard

			task_in1="mrinfo dwi/degibbs.mif -export_grad_mrtrix shard/grad.b -force"
			num_shells_tmp=($(mrinfo dwi/degibbs.mif -shell_bvalues))
			num_shells=${#num_shells_tmp[@]}

			if [ $num_shells -eq 2 ]; then
				lmax=""
				rlmax="-rlmax 2,2"
			elif [ $num_shells -eq 3 ]; then
				lmax=""
				rlmax="-rlmax 4,2,0"
			elif [ $num_shells -eq 6 ]; then
				lmax="-lmax 0,4,4,6,8,8"
				rlmax=""
			fi

			task_in2="dwimotioncorrect dwi/degibbs.mif shard/postmc-mssh.mif $shard_fieldmap \
				-mask dwi/dwi_orig_mask.nii.gz \
				$lmax $rlmax -mb ${mb} -sorder 1,0 -export_motion shard/motion.txt -export_weights shard/sliceweights.txt \
				-force -nocleanup -nthreads $ncpu"
			

			task_in3="mssh2amp shard/postmc-mssh.mif shard/grad.b dwi/geomcorr.mif -nonnegative"

			task_in="$task_in1;$task_in2;$task_in3"
			KUL_task_exec $verbose_level "kul_dwiprep part 3: shard-recon" "3_shard-recon"

			#motionstats motion.txt sliceweights.txt -sorder 1,0 -plot
		
		else
			
			# Make the directory for the output of eddy_qc
			mkdir -p eddy_qc/raw
			
			# for some old studies, the header info is not available
			# in that case one can set an environment variable 
			# e.g. export KUL_dwiprep_custom_dwifslpreproc="-rpe_none -pe_dir ap"
			# it is entirely up to the user to set the correct parameters
			if [ -z $KUL_dwiprep_custom_dwifslpreproc ]; then
				default_dwifslpreproc="-rpe_header"
			else
				default_dwifslpreproc=$KUL_dwiprep_custom_dwifslpreproc
				dwifslpreproc_option=""
			fi

			task_in="dwifslpreproc ${dwifslpreproc_option} $default_dwifslpreproc \
					-eddyqc_all eddy_qc/raw -eddy_options \"${full_eddy_options} \" -force -nthreads $ncpu -nocleanup \
					dwi/degibbs.mif dwi/geomcorr.mif"
			KUL_task_exec $verbose_level "kul_dwiprep part 3: motion and distortion correction" "3_dwifslpreproc"
		
		fi

		# create an intermediate mask of the dwi data
		kul_echo "creating intermediate mask of the dwi data..."
		dwi2mask_image_in="dwi/geomcorr.mif"
		dwi2mask_mask_out="dwi/dwi_intermediate_mask.nii.gz"
		dwi2mask_message="kul_dwiprep: make an intermediate mask"
		dwi2mask_logfile="3_mask"
		kul_dwi2mask

		# dwigradcheck again, post-eddy: eddy rotates the per-volume gradient
		# directions to compensate for estimated head motion, so re-verify the
		# table that will actually be used for tensor fitting/tractography from
		# here on, not just the pre-correction one checked in part 2.
		kul_echo "dwigradcheck (post-eddy)..."
		task_in="dwigradcheck dwi/geomcorr.mif -mask dwi/dwi_intermediate_mask.nii.gz \
				-export_grad_mrtrix dwi/geomcorr_grad_checked.b -force \
			&& mrconvert dwi/geomcorr.mif dwi/geomcorr_gradchecked.mif -grad dwi/geomcorr_grad_checked.b -nthreads $ncpu -force \
			&& mv -f dwi/geomcorr_gradchecked.mif dwi/geomcorr.mif"
		KUL_task_exec $verbose_level "kul_dwiprep part 3: dwigradcheck" "3_dwigradcheck"

		temp_dir=$(ls -d *dwifslpreproc*/dwi_post_eddy.nii.gz 2>/dev/null | head -1 | xargs dirname)

		if [ ! command -v eddy_quad &> /dev/null ]; then

			kul_echo "Eddy_quad skipped (which was not found in the path)"

		elif [ $shard -eq 1 ]; then

			kul_echo "shard-recon qa is coming soon"

		else

			# Let's run eddy_quad
			rm -rf eddy_qc/quad

			kul_echo "   running eddy_quad..."
			task_in="eddy_quad $temp_dir/dwi_post_eddy --eddyIdx $temp_dir/eddy_indices.txt \
				--eddyParams $temp_dir/dwi_post_eddy.eddy_parameters --mask $temp_dir/eddy_mask.nii \
				--bvals $temp_dir/bvals --bvecs $temp_dir/bvecs --output-dir eddy_qc/quad" # --verbose
			KUL_task_exec $verbose_level "kul_dwiprep part 3: eddy_quad" "3_eddy_quad"

		fi

		# clean-up the above dwipreproc temporary directory
		# rm -rf $temp_dir

	else

		kul_echo "   part 2 of preprocessing has been done already... skipping to next step"

	fi


	# A dwi_preproced.mif built with and without -u are indistinguishable by name, so a
	# subject processed once, then re-run with the flag flipped, would silently reuse the
	# wrong-resolution volume -- and every grid downstream (dwi_mask, the reg2T1w tensor,
	# qa/fa_reg2T1w.nii.gz, KUL_FWT's whole VOI space) would follow the stale file rather
	# than the requested setting. Check the actual voxel size, not just existence.
	if [ -f dwi_preproced.mif ]; then
		_dwip_vox=$(mrinfo -spacing dwi_preproced.mif 2>/dev/null | awk '{printf "%.2f", $1}')
		if [ $use_upsampled -eq 1 ]; then
			_dwip_want="1.30"
		else
			_dwip_want=$(mrinfo -spacing dwi/biascorr.mif 2>/dev/null | awk '{printf "%.2f", $1}')
		fi
		if [ -n "$_dwip_vox" ] && [ -n "$_dwip_want" ] && [ "$_dwip_vox" != "$_dwip_want" ]; then
			kul_echo "WARNING: existing dwi_preproced.mif is ${_dwip_vox}mm but this run wants ${_dwip_want}mm"
			kul_echo "  (use_native_dwi/-u was changed since it was made); rebuilding it"
			rm -f dwi_preproced.mif dwi_mask.nii.gz
		fi
	fi

	# check if next 4 steps of dwi preprocessing are done
	# (check both outputs: dwi/biascorr.mif -- the input used downstream when
	#  use_upsampled=0 -- is only produced inside this same block, so a leftover/stale
	#  dwi_preproced.mif from an earlier interrupted run must not mask a missing
	#  biascorr.mif)
	if [ ! -f dwi_preproced.mif ] || [ ! -f dwi/biascorr.mif ]; then

		kul_echo "Start part 3 of preprocessing: dwibiascorrect, upsampling & creation of a final dwi_mask"

		# bias field correction
		kul_echo "    dwibiascorrect"
		task_in="dwibiascorrect ants dwi/geomcorr.mif dwi/biascorr.mif \
			-bias dwi/biasfield.mif -nthreads $ncpu -force -mask dwi/dwi_intermediate_mask.nii.gz"
		KUL_task_exec $verbose_level "kul_dwiprep part 4: dwibiascorrect" "4_dwibiascorrect"


		# dwi_preproced.mif is the canonical preprocessed output and always exists.
		# What changes with -u is its RESOLUTION.
		#
		# The upsampling to 1.3mm is the MRtrix fixel-based-analysis recommendation:
		# estimate FODs on upsampled data rather than interpolating them afterwards.
		# It used to run unconditionally, with -u only deciding whether *estimation*
		# read the result -- which meant everything derived from dwi_preproced.mif
		# stayed at 1.3mm no matter what the user asked for: the final dwi_mask, the
		# rigid-registered dwi_preproced_reg2T1w, the tensor built from it, and hence
		# qa/fa_reg2T1w.nii.gz, which is the space KUL_FWT builds every VOI in.
		#
		# That left native-mode runs with FODs at the acquired resolution and an FA at
		# 1.3mm. Nothing complained, because tckgen interpolates its mask and
		# mrtransform -linear (no -template) only rewrites the header -- but
		# voxel2fixel does neither, so KUL_FWT's tractometry died on every bundle with
		# a dimension mismatch, and the LoRE DEC needed a resampled copy of the ODF
		# purely to match a mask that should not have been upsampled in the first place.
		#
		# Honouring -u here makes both modes internally consistent end to end, rather
		# than patching each consumer that trips over the difference.
		if [ $use_upsampled -eq 1 ]; then

			# upsample the images
			kul_echo "    upsampling resolution..."
			task_in="mrgrid -nthreads $ncpu -force -axis 1 5,5 dwi/biascorr.mif crop - | mrgrid -axis 1 5,5 -force - pad - | mrgrid -voxel 1.3 -force - regrid dwi/upsampled.mif"
			KUL_task_exec $verbose_level "kul_dwiprep part 5: upsampling resolution" "5_upsample"

			# copy to main directory for subsequent processing
			kul_echo "    saving..."
			task_in="mrconvert dwi/upsampled.mif dwi_preproced.mif -set_property comments \"Preprocessed dMRI data.\" -nthreads $ncpu -force"
			KUL_task_exec $verbose_level "kul_dwiprep part 5: saving" "5_saving"
			rm dwi/upsampled.mif

		else

			kul_echo "    keeping native resolution (use_native_dwi/-u is set); not upsampling"
			task_in="mrconvert dwi/biascorr.mif dwi_preproced.mif -set_property comments \"Preprocessed dMRI data (native resolution, not upsampled).\" -nthreads $ncpu -force"
			KUL_task_exec $verbose_level "kul_dwiprep part 5: saving (native resolution)" "5_saving"

		fi


		# create a final mask of the dwi data
		kul_echo "    creating mask of the dwi data..."
		dwi2mask_image_in="dwi_preproced.mif"
		dwi2mask_mask_out="dwi_mask.nii.gz"
		dwi2mask_message="kul_dwiprep part 6: make a final mask"
		dwi2mask_logfile="6_mask"
		kul_dwi2mask


		# create mean b0 of the dwi data
		kul_echo "    creating mean b0 of the dwi data ..."
		dwiextract -quiet dwi_preproced.mif -bzero - | mrmath -axis 3 - mean dwi_b0.nii.gz -force

	else

		kul_echo "part 3 of preprocessing has been done already... skipping to next step"

	fi



	# STEP 3 - RESPONSE ---------------------------------------------
	mkdir -p response
	# response function and FOD estimation, for each algorithm given with -d (dhollander, tax, tournier, lore_sd)

	if [ $use_upsampled -eq 1 ]; then
		dwi_input="dwi_preproced.mif"
		dwi_mask_input="dwi_mask.nii.gz"
	else
		dwi_input="dwi/biascorr.mif"
		dwi_mask_input="dwi/dwi_intermediate_mask.nii.gz"
	fi

	kul_echo "Using dwipreproc_options: $dwipreproc_options"

	if [[ $dwipreproc_options == *"dhollander"* ]]; then
		if [ ! -f response/dhollander_wm_response.txt ]; then
			kul_echo "Calculating dhollander dwi2response..."
			task_in="dwi2response dhollander ${dwi_input} response/dhollander_wm_response.txt -mask ${dwi_mask_input} \
			response/dhollander_gm_response.txt response/dhollander_csf_response.txt -nthreads $ncpu -force"
			KUL_task_exec $verbose_level "kul_dwiprep part 6: estimate response dhollander" "6_response_dhollander"
		else
			kul_echo " dwi2response dhollander already done, skipping..."
		fi

		# 3-tissue (WM/GM/CSF) FODs from the dhollander responses. The algorithm follows the data:
		#   2 or more non-zero b-value shells: dwi2fod msmt_csd
		#   1 non-zero shell (+ b=0):          SS3T-CSD (Dhollander & Connelly, ISMRM 2016, p. 3010)
		# With a single shell, msmt_csd has only two b-values to separate three tissues, so its
		# 3-tissue fit comes out practically the same as a 2-tissue (WM/CSF) one. SS3T-CSD is the
		# algorithm made for this case. It is MRtrix3Tissue's ss3t_csd_beta1, ported to the stock
		# MRtrix3 install and shipped in share/dwiprep/ss3t/ (MPL-2.0, see the README there), so
		# MRtrix3Tissue does not need to be installed.
		# Both write response/dhollander_{wmfod,gm,csf}.mif, so KUL_dwiprep_anat, KUL_FWT and the
		# other tools that read them need no change. The SS3T outputs carry SS3T-CSD_* header tags.
		# The 2-tissue (no GM) FOD, dhollander_wmfod_noGM.mif, is no longer made.
		n_dw_shells=$(mrinfo ${dwi_input} -shell_bvalues | awk '{n=0; for (i=1; i<=NF; i++) if ($i > 10) n++; print n}')
		if [[ "$n_dw_shells" -ge 2 ]]; then
			fod_algo="msmt_csd"
		elif [[ "$n_dw_shells" -eq 1 ]]; then
			fod_algo="ss3t"
		else
			echo "ERROR: no diffusion-weighted shell found in ${dwi_input} (mrinfo -shell_bvalues: $(mrinfo ${dwi_input} -shell_bvalues))"
			exit 1
		fi
		kul_echo "dhollander FODs: ${n_dw_shells} non-zero b-value shell(s) ($(mrinfo ${dwi_input} -shell_bvalues); volumes per shell: $(mrinfo ${dwi_input} -shell_sizes)), so ${fod_algo}"

		if [ -f response/dhollander_wmfod.mif ]; then
			if [ -n "$(mrinfo response/dhollander_wmfod.mif -property SS3T-CSD_niter 2>/dev/null)" ]; then
				existing_fod_algo="ss3t"
			else
				existing_fod_algo="msmt_csd"
			fi
			if [[ "$existing_fod_algo" == "$fod_algo" ]]; then
				kul_echo " dwi2fod dhollander (${fod_algo}) already done, skipping..."
			else
				# An older KUL_dwiprep ran msmt_csd on single-shell data too. Keep that output
				# rather than overwrite it, but say so loudly.
				kul_echo "WARNING: response/dhollander_wmfod.mif exists but was made with ${existing_fod_algo}, while this data (${n_dw_shells} shell(s)) now gets ${fod_algo}. It is kept as it is. To redo it with ${fod_algo}, delete response/dhollander_{wmfod,gm,csf}.mif and any *_reg2T1w.mif copies, and rerun KUL_dwiprep.sh and KUL_dwiprep_anat.sh."
			fi
		elif [[ "$fod_algo" == "msmt_csd" ]]; then
			kul_echo "Calculating dhollander FODs with dwi2fod msmt_csd..."
			task_in="dwi2fod msmt_csd ${dwi_input} response/dhollander_wm_response.txt response/dhollander_wmfod.mif \
			response/dhollander_gm_response.txt response/dhollander_gm.mif \
			response/dhollander_csf_response.txt response/dhollander_csf.mif -mask ${dwi_mask_input} -force -nthreads $ncpu"
			KUL_task_exec $verbose_level "kul_dwiprep part 7: dwi2fod msmt_csd dhollander" "6_dwi2fod_dhollander"
		else
			kul_echo "Calculating dhollander FODs with SS3T-CSD..."
			task_in="${kul_main_dir}/share/dwiprep/ss3t/ss3t_csd_beta1 ${dwi_input} response/dhollander_wm_response.txt response/dhollander_wmfod.mif \
			response/dhollander_gm_response.txt response/dhollander_gm.mif \
			response/dhollander_csf_response.txt response/dhollander_csf.mif -mask ${dwi_mask_input} -force -nthreads $ncpu"
			KUL_task_exec $verbose_level "kul_dwiprep part 7: SS3T-CSD dhollander" "6_dwi2fod_dhollander_ss3t"
		fi

		# -N: 3-tissue bias field correction and global intensity normalisation (mtnormalise),
		# as in the MRtrix3Tissue single-subject pipeline. It makes a fixed FOD amplitude
		# cutoff mean the same thing across the brain and across subjects. Written next to the
		# unnormalised files, which stay as they are (the seam QC and anything else that reads
		# them is unaffected). Redone whenever the FOD is newer than its normalised copy.
		if [ $mtnorm -eq 1 ]; then
			if [ ! -f response/dhollander_wmfod_norm.mif ] || [ response/dhollander_wmfod.mif -nt response/dhollander_wmfod_norm.mif ]; then
				kul_echo "Normalising the dhollander WM/GM/CSF outputs with mtnormalise (-N)..."
				task_in="mtnormalise response/dhollander_wmfod.mif response/dhollander_wmfod_norm.mif \
				response/dhollander_gm.mif response/dhollander_gm_norm.mif \
				response/dhollander_csf.mif response/dhollander_csf_norm.mif -mask ${dwi_mask_input} \
				-check_norm response/dhollander_mtnorm_field.mif -force -nthreads $ncpu"
				KUL_task_exec $verbose_level "kul_dwiprep part 7b: mtnormalise dhollander" "6_mtnormalise_dhollander" \
					|| { echo "ERROR: mtnormalise of the dhollander outputs failed (-N)"; exit 1; }
			else
				kul_echo " mtnormalise of the dhollander outputs already done, skipping..."
			fi
		fi
	fi

	if [[ $dwipreproc_options == *"tax"* ]]; then
		if [ ! -f response/tax_response.txt ]; then
			kul_echo "Calculating tax dwi2response..."
			task_in1="dwi2response tax ${dwi_input} response/tax_response.txt -nthreads $ncpu -force"
			KUL_task_exec $verbose_level "kul_dwiprep part 6: estimate response tax" "6_response_tax"
		else
			kul_echo " dwi2response tax already done, skipping..."
		fi

		if [ ! -f response/tax_wmfod.mif ]; then
			kul_echo "Calculating tax dwi2fod..."
			task_in="dwi2fod csd ${dwi_input} response/tax_response.txt response/tax_wmfod.mif  \
			-mask ${dwi_mask_input} -force -nthreads $ncpu"
			KUL_task_exec $verbose_level "kul_dwiprep part 7: dwi2fod tax" "6_dwi2fod_tax"
		else
			kul_echo " dwi2fod tax already done, skipping..."
		fi
	fi

	if [[ $dwipreproc_options == *"tournier"* ]]; then
		if [ ! -f response/tournier_response.txt ]; then
			kul_echo "Calculating tournier dwi2response..."
			task_in="dwi2response tournier ${dwi_input} response/tournier_response.txt -nthreads $ncpu -force"
			KUL_task_exec $verbose_level "kul_dwiprep part 6: estimate response tournier" "6_response_tournier"
		else
			kul_echo " dwi2response already done, skipping..."
		fi

		if [ ! -f response/tournier_wmfod.mif ]; then
			kul_echo "Calculating tournier dwi2fod..."
			task_in="dwi2fod csd ${dwi_input} response/tournier_response.txt response/tournier_wmfod.mif  \
			-mask ${dwi_mask_input} -force -nthreads $ncpu"
			KUL_task_exec $verbose_level "kul_dwiprep part 7: dwi2fod tax" "6_dwi2fod_tournier"
		else
			kul_echo " dwi2fod already done, skipping..."
		fi
	fi

	if [[ $dwipreproc_options == *"lore_sd"* ]]; then

		activate_conda_env "$loresd_env"
		mkdir -p response/lore_sd

		if [ ! -f response/lore_sd/response.mif ]; then
			kul_echo "Calculating lore_sd decomposition (response + ODF)..."
			task_in="lore_dwi2decomposition ${dwi_input} response/lore_sd/ \
			 --cores $ncpu" #--mask ${dwi_mask_input}
			KUL_task_exec $verbose_level "kul_dwiprep part 6-7: lore_sd decomposition" "6_lore_sd_decomposition"
		else
			kul_echo " lore_sd decomposition already done, skipping..."
		fi

		# (The ODF used to be resampled to dwi_preproced.mif's grid here when -u was
		#  set. That only existed because dwi_preproced.mif -- and therefore
		#  dwi_mask.nii.gz -- was upsampled unconditionally, so a native-resolution ODF
		#  could not be masked for the DEC below. dwi_preproced.mif now honours -u, so
		#  odf.mif and the mask always share a grid and the copy is unnecessary.)

		if [ ! -f response/lore_sd_contrasts/rfa.mif ]; then
			kul_echo "Calculating lore_sd contrasts..."
			mkdir -p response/lore_sd_contrasts
			task_in="lore_decomposition2contrast \
			response/lore_sd/gaussian_fractions.mif response/lore_sd_contrasts/"
			KUL_task_exec $verbose_level "kul_dwiprep part 7: lore_sd contrasts" "7_lore_sd_contrasts"
		else
			kul_echo " lore_sd contrasts already done, skipping..."
		fi

		# Experimental: rfa-modulated FOD (odf .* rfa), a first attempt at using the
		# rfa contrast to suppress FOD amplitude in low-rfa (e.g. edematous/infiltrated)
		# tissue, aimed at improving tractography specificity through pathology.
		# Computed unconditionally on the native odf.mif/rfa.mif pair (same grid that
		# KUL_dwiprep_anat.sh registers odf.mif from) so it can be registered to T1w
		# the same way. Not used by anything unless explicitly opted into downstream.
		if [ ! -f response/lore_sd/rfa_modulated_fod.mif ]; then
			kul_echo "Calculating rfa-modulated lore_sd FOD (experimental)..."
			task_in="mrcalc response/lore_sd/odf.mif response/lore_sd_contrasts/rfa.mif -mult \
			response/lore_sd/rfa_modulated_fod.mif -force -nthreads $ncpu"
			KUL_task_exec $verbose_level "kul_dwiprep part 7: lore_sd rfa-modulated FOD" "7_lore_sd_rfa_modulated_fod"
		else
			kul_echo " lore_sd rfa-modulated FOD already done, skipping..."
		fi

		if [ $use_upsampled -eq 0 ]; then
			if [ ! -f response/lore_sd_contrasts/rfa_resampled.mif ]; then
				kul_echo "Resampling lore_sd contrasts to 1.3mm isotropic..."
				task_in="mrgrid response/lore_sd_contrasts/rfa.mif regrid -template dwi_preproced.mif \
					response/lore_sd_contrasts/rfa_resampled.mif -force -nthreads $ncpu; \
				mrgrid response/lore_sd_contrasts/intra_axonal_contrast.mif regrid -template dwi_preproced.mif \
					response/lore_sd_contrasts/intra_axonal_contrast_resampled.mif -force -nthreads $ncpu; \
				mrgrid response/lore_sd_contrasts/extra_axonal_contrast.mif regrid -template dwi_preproced.mif \
					response/lore_sd_contrasts/extra_axonal_contrast_resampled.mif -force -nthreads $ncpu; \
				mrgrid response/lore_sd_contrasts/free_water_contrast.mif regrid -template dwi_preproced.mif \
					response/lore_sd_contrasts/free_water_contrast_resampled.mif -force -nthreads $ncpu"
				KUL_task_exec $verbose_level "kul_dwiprep part 7: lore_sd resample contrasts" "7_lore_sd_resample_contrasts"
			else
				kul_echo " lore_sd contrast resampling already done, skipping..."
			fi
		fi

		deactivate_conda_env

	fi

	# STEP 4 - DO QA ---------------------------------------------
	# Make an FA/dec image

	mkdir -p qa

	if [ ! -f qa/fa.nii.gz ]; then
		kul_echo "Calculating final FA/ADC..."
		task_in="dwi2tensor ${dwi_input} dwi_dt.mif -force -mask ${dwi_mask_input}; \
			tensor2metric dwi_dt.mif -fa qa/fa.nii.gz -mask ${dwi_mask_input} -force; \
			tensor2metric dwi_dt.mif -adc qa/adc.nii.gz -mask ${dwi_mask_input} -force"
		KUL_task_exec $verbose_level "kul_dwiprep part 8: final FA/ADC" "8_qa"

		mrconvert dwi/biasfield.mif qa/biasfield.nii.gz -force
		mrconvert dwi/noiselevel.mif qa/noiselevel.nii.gz -force
	fi

	# Free-water eliminated DTI. Fitted on dwi/biascorr.mif -- the preprocessed DWI at the
	# acquired resolution, before upsampling -- because the noise model needs independent
	# voxels (upsampling correlates the noise) and because the dwidenoise noise map
	# (dwi/noiselevel.mif) is on that grid; the maps are then regridded onto ${dwi_input},
	# the grid of qa/fa.nii.gz. A failure leaves no qa/fwe/fwe_FA.nii.gz behind and counts
	# as an error (dwiprep_is_done_with_errors.log instead of dwiprep_is_done.log), so the
	# session is redone, and this step retried, on the next run.
	if [ $fwe -eq 1 ] && [ ! -f qa/fwe/fwe_FA.nii.gz ]; then
		kul_echo "Fitting free-water eliminated DTI (qa/fwe/)..."
		mkdir -p qa/fwe
		_fwe_mask=dwi/dwi_intermediate_mask.nii.gz
		[ -f "$_fwe_mask" ] || _fwe_mask=${dwi_mask_input}
		if "${kul_py}" ${kul_main_dir}/share/dwiprep/KUL_dwi_fwe.py --dwi dwi/biascorr.mif --mask ${_fwe_mask} \
			--sigma dwi/noiselevel.mif --out qa/fwe --template ${dwi_input} --template_mask ${dwi_mask_input} \
			--nthreads $ncpu > qa/fwe/fwe_stdout.txt 2>&1; then
			grep '^FWE_RESULT=\|^WARNING' qa/fwe/fwe_stdout.txt
		else
			kul_echo "ERROR: FWE-DTI failed (see qa/fwe/fwe_stdout.txt); continuing without it,"
			kul_echo "       this session is marked done_with_errors (skip free-water DTI with -F)"
			cat qa/fwe/fwe_stdout.txt
			rm -f qa/fwe/fwe_*.nii.gz
			total_errorcount=$((total_errorcount + 1))
		fi
	fi

	if [[ $dwipreproc_options == *"tournier"* ]] && [ ! -f qa/tournier_dec.mif ]; then
		task_in="fod2dec response/tournier_wmfod.mif qa/tournier_dec.mif -force -mask ${dwi_mask_input}"
		KUL_task_exec $verbose_level "kul_dwiprep part 8: tournier DEC" "8_qa_tournier_dec"
	fi

	if [[ $dwipreproc_options == *"tax"* ]] && [ ! -f qa/tax_dec.mif ]; then
		task_in="fod2dec response/tax_wmfod.mif qa/tax_dec.mif -force -mask ${dwi_mask_input}"
		KUL_task_exec $verbose_level "kul_dwiprep part 8: tax DEC" "8_qa_tax_dec"
	fi

	if [[ $dwipreproc_options == *"dhollander"* ]] && [ ! -f qa/dhollander_dec.mif ]; then
		task_in="fod2dec response/dhollander_wmfod.mif qa/dhollander_dec.mif -force -mask ${dwi_mask_input}"
		KUL_task_exec $verbose_level "kul_dwiprep part 8: dhollander DEC" "8_qa_dhollander_dec"
	fi

	# Uses odf.mif and ${dwi_mask_input} in both modes, like the dhollander/tax/tournier
	# DECs above. The -u branch here used to read response/lore_sd/odf_resampled.mif
	# against a hardcoded dwi_mask.nii.gz: the mask was 1.3mm even in native mode, so the
	# ODF had to be upsampled to be maskable. Both the ODF and the mask now follow -u, so
	# they always share a grid and odf_resampled.mif is neither produced nor needed.
	if [[ $dwipreproc_options == *"lore_sd"* ]] && [ ! -f qa/lore_sd_dec.mif ]; then
		task_in="fod2dec response/lore_sd/odf.mif qa/lore_sd_dec.mif -force -mask ${dwi_mask_input}"
		KUL_task_exec $verbose_level "kul_dwiprep part 8: lore_sd DEC" "8_qa_lore_sd_dec"
	fi

	# make some QA figures
	if [ ! -f qa/fa.png ]; then
		mode_plane="-mode 2"
		overlay=""
		capture_dir="qa"
		mrview_exit="-exit"
		
		underlays="raw/b0s_pe*.mif"
		for f in $underlays; do
			underlay=$f
			if [ -f $underlay ]; then
				capture_prefix=$(basename -s .mif $f)
				KUL_mrview_figure.sh -p ${participant} -u $underlay -d "$(pwd)/$capture_dir" -f $capture_prefix -t 2 
				#kul_mrview_figure
			fi
		done
		
		underlay="qa/fa_orig.nii.gz"
		capture_prefix="fa_orig_"
		KUL_mrview_figure.sh -p ${participant} -u $underlay -d "$(pwd)/$capture_dir" -f $capture_prefix -t 2
		#kul_mrview_figure

		underlay="qa/fa.nii.gz"
		capture_prefix="fa_"
		KUL_mrview_figure.sh -p ${participant} -u $underlay -d "$(pwd)/$capture_dir" -f $capture_prefix -t 2
		#kul_mrview_figure

	fi

	# We finished processing current session
	# write a "done" log file for this session
	if [ $total_errorcount -eq 0 ]; then
		touch log/${current_session}_done.log
	else
		touch log/${current_session}_done_with_errors.log
	fi

	# STEP 5 - CLEANUP - here we clean up (large) temporary files
	#rm -fr dwi/degibbs.mif
	#rm -rf dwi/geomcorr.mif
	#rm -rf raw
	#rm -rf $temp_dir

	kul_echo "Finished processing session $bids_participant"


	# ---- END of the BIG loop over sessions
done

# write a file to indicate that dwiprep runned succesfully (or not)
if [ $total_errorcount -eq 0 ]; then
	touch ../dwiprep_is_done.log
	echo "Finished"
else
	touch ../dwiprep_is_done_with_errors.log
	echo "Finished with errors. Look at ${log}"
fi
