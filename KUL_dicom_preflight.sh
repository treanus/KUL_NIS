#!/bin/bash
# set -x
#
# KUL_dicom_preflight.sh -- DICOM pre-flight check, decompression and robust
#                           (per-series) dcm2niix conversion
#
# Why: some scanner exports (e.g. Siemens MAGNETOM XA60 enhanced multi-frame
# BOLD / MoCo / stats series, JPEG Lossless 1.2.840.10008.1.2.4.70) cannot be
# decoded by dcm2niix ("Unable to decode JPEG", "Failed to decode frame") and
# can even make it segfault, which aborts the whole run: later series are then
# silently missing. This script finds compressed series, decompresses a COPY
# (the input is never modified), optionally converts each series in its own
# dcm2niix process, and reports every series so nothing goes missing silently.
#
# Requires: python3 with pydicom (env resolved automatically), DCMTK
#           (dcmdjpeg/dcmdjpls/dcmdrle/dcmconv), dcm2niix for -c.
#           JPEG 2000: gdcmconv, or a conda env with python-gdcm (auto-detected).
#
# @ Ahmed Radwan - KUL - ahmed.radwan@kuleuven.be
#
version="v1.0 - dd 22/12/2026"

script=$(basename "$0")
kul_main_dir=$(dirname "$(readlink -f "$0")")

function Usage {

cat <<USAGE

$script ($version) checks the transfer syntax of every DICOM series in a folder,
writes a series-grouped copy in which compressed series are decompressed (input
untouched), and optionally converts every series with its own dcm2niix process.

Usage:

  $script -i dicom_dir -o output_dir <OPT_ARGS>

Examples:

  # pre-flight + decompress only (e.g. to feed dcm2bids / another converter)
  $script -i Studies -o Studies_preflight

  # pre-flight + decompress + per-series dcm2niix, 8 parallel jobs
  $script -i Studies -o Studies_preflight -c -n 8

  # only report what is in the folder (nothing is written but the report)
  $script -i Studies -o preflight_scan -s

Required arguments:

     -i:  input DICOM directory (any nesting; non-DICOM files are ignored)
     -o:  output directory (must differ from the input; if it lies inside the
          input it is excluded from the scan). Created if needed. Contains:
            dicom/<label>/            one folder per series (decompressed or symlinked)
            nifti/<label>/            dcm2niix output per series (with -c)
            logs/                     preflight.log, dcm2niix_<label>.log
            preflight_report.tsv      one row per series (machine readable)
            preflight_summary.txt     human readable summary
            preflight_status.env      sourceable counts (PREFLIGHT_STATUS=OK|FAIL ...)

Optional arguments:

     -c:  convert: run dcm2niix per series (a crash only affects that series;
          a failed series is retried once from a decompressed copy)
     -a:  dcm2niix arguments (default: "-b y -z y -f %s_%d"; -o and the input are added)
     -s:  scan only: report transfer syntax per series, write nothing else
     -l:  lazy: do not decompress up front; link everything and decompress a
          series only if dcm2niix fails on it (needs -c)
     -k:  copy uncompressed files instead of symlinking them
     -n:  number of parallel jobs (default: half the cores, max 12)
     -t:  dcm2niix timeout per series in seconds (default: 3600)
     -v:  verbose

Exit code: 0 = every image series prepared/converted, 2 = at least one series
failed or has an unsupported transfer syntax (see the summary), 1 = usage error.

Environment:
     KUL_PREFLIGHT_PYTHON       python with pydicom to use (default: conda env
                                \$KUL_DICOM_ENV [KUL_dicom], else python3 on PATH)
     KUL_PREFLIGHT_GDCM_PYTHON  python with python-gdcm for JPEG 2000 (default: auto)

USAGE

    exit 1
}

# ---- defaults
input=""
output=""
ncpu=$(nproc 2>/dev/null || echo 2)
jobs=$(( ncpu / 2 )); [ "$jobs" -gt 12 ] && jobs=12; [ "$jobs" -lt 1 ] && jobs=1
convert=0
scan_only=0
lazy=0
copy=0
verbose=0
d2n_args="-b y -z y -f %s_%d"
d2n_timeout=3600

if [ "$#" -lt 1 ]; then
    Usage >&2
fi

while getopts "i:o:n:a:t:csklvh" OPT; do
    case $OPT in
    i) input=$OPTARG ;;
    o) output=$OPTARG ;;
    n) jobs=$OPTARG ;;
    a) d2n_args=$OPTARG ;;
    t) d2n_timeout=$OPTARG ;;
    c) convert=1 ;;
    s) scan_only=1 ;;
    l) lazy=1 ;;
    k) copy=1 ;;
    v) verbose=1 ;;
    h) Usage >&2 ;;
    \?) echo "Invalid option: -$OPTARG" >&2; Usage >&2 ;;
    :)  echo "Option -$OPTARG requires an argument." >&2; Usage >&2 ;;
    esac
done

if [ -z "$input" ] || [ -z "$output" ]; then
    echo "ERROR: -i and -o are required" >&2
    Usage >&2
fi
if [ ! -d "$input" ]; then
    echo "ERROR: input directory $input does not exist" >&2
    exit 1
fi
if ! [[ "$jobs" =~ ^[0-9]+$ ]] || [ "$jobs" -lt 1 ]; then
    echo "ERROR: -n must be a positive integer" >&2
    exit 1
fi
if [ "$jobs" -gt "$ncpu" ]; then
    jobs=$ncpu
fi

# ---- python with pydicom: absolute path to an env's python (no 'conda activate',
#      which would reorder PATH for dcm2niix/DCMTK), same approach as KUL_clinical_fmridti.sh
py_cands=()
[ -n "${KUL_PREFLIGHT_PYTHON:-}" ] && py_cands+=("$KUL_PREFLIGHT_PYTHON")
_env="${KUL_DICOM_ENV:-KUL_dicom}"
if command -v conda >/dev/null 2>&1; then
    _cb=$(conda info --base 2>/dev/null)
    [ -n "$_cb" ] && py_cands+=("$_cb/envs/$_env/bin/python")
fi
for _sw in "${SOFTWARE_ROOT:-}" /opt/kul_software /usr/local/KUL_apps; do
    [ -n "$_sw" ] && py_cands+=("$_sw/miniforge3/envs/$_env/bin/python")
done
py_cands+=("python3")
py=""
for _p in "${py_cands[@]}"; do
    if command -v "$_p" >/dev/null 2>&1 && "$_p" -c "import pydicom" >/dev/null 2>&1; then
        py=$_p
        break
    fi
done
if [ -z "$py" ]; then
    echo "ERROR: no python with pydicom found (tried: ${py_cands[*]})." >&2
    echo "       Create the env: mamba env create -f $kul_main_dir/share/envs/KUL_dicom.yml" >&2
    echo "       or export KUL_PREFLIGHT_PYTHON=/path/to/python" >&2
    exit 1
fi
engine="$kul_main_dir/KUL_dicom_preflight.py"
if [ ! -f "$engine" ]; then
    echo "ERROR: $engine not found" >&2
    exit 1
fi

for _t in dcmdjpeg dcmdjpls dcmdrle dcmconv; do
    command -v $_t >/dev/null 2>&1 || echo "WARNING: $_t (DCMTK) not on PATH; series needing it will be reported as UNSUPPORTED"
done

opts=(-i "$input" -o "$output" -n "$jobs" -a "$d2n_args" -t "$d2n_timeout")
[ $convert -eq 1 ] && opts+=(-c)
[ $scan_only -eq 1 ] && opts+=(-s)
[ $lazy -eq 1 ] && opts+=(-l)
[ $copy -eq 1 ] && opts+=(-k)
[ $verbose -eq 1 ] && opts+=(-v)

if [ $verbose -eq 1 ]; then
    echo "$script $version"
    echo "  python : $py ($("$py" -c 'import pydicom; print("pydicom", pydicom.__version__)'))"
    echo "  dcm2niix: $(command -v dcm2niix) $(dcm2niix -v 2>/dev/null | tail -1)"
    echo "  jobs   : $jobs"
fi

"$py" "$engine" "${opts[@]}"
exit $?
