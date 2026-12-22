#!/usr/bin/env python3
"""
KUL_dicom_preflight.py -- engine behind KUL_dicom_preflight.sh (run that, not this).

DICOM pre-flight + robust conversion:
  1. scan an input folder (any nesting), group files by SeriesInstanceUID and
     read each file's transfer syntax (0002,0010) without loading pixel data;
  2. write a series-grouped copy of the data in which every compressed file is
     decompressed (dcmdjpeg / dcmdjpls / dcmdrle / dcmconv +te / gdcm / pydicom)
     and every uncompressed file is symlinked (or copied) -- the input is never
     modified;
  3. optionally run dcm2niix PER SERIES, so that one crash (e.g. the segfault on
     Siemens XA enhanced multi-frame JPEG Lossless) cannot take the rest down,
     detect failures (exit code / signal / decode errors in the log / no NIfTI)
     and retry each failed series once from a decompressed copy;
  4. write a completeness report (TSV + human-readable summary + sourceable
     status file) and exit non-zero if any image series was not handled.

Exit codes: 0 all image series OK, 2 at least one series failed/unsupported,
            1 usage / environment error.

Only needs pydicom (+ DCMTK on PATH; dcm2niix for -c). JPEG 2000 / HTJ2K need
gdcmconv on PATH or a python with the 'gdcm' module (python-gdcm), searched for
automatically (see find_gdcm_python).
"""

import argparse
import concurrent.futures as cf
import glob
import os
import re
import shutil
import signal
import subprocess
import sys
import time

try:
    import pydicom
    from pydicom.errors import InvalidDicomError
except ImportError:  # pragma: no cover
    sys.stderr.write("ERROR: pydicom is not importable by %s\n" % sys.executable)
    sys.exit(1)

# --------------------------------------------------------------------------
# transfer syntaxes
# --------------------------------------------------------------------------
UNCOMPRESSED = {
    "1.2.840.10008.1.2": "ImplicitVRLittleEndian",
    "1.2.840.10008.1.2.1": "ExplicitVRLittleEndian",
    "1.2.840.10008.1.2.2": "ExplicitVRBigEndian",
}
TS_NAMES = dict(UNCOMPRESSED)
TS_NAMES.update({
    "1.2.840.10008.1.2.1.99": "DeflatedExplicitVRLittleEndian",
    "1.2.840.10008.1.2.4.50": "JPEGBaseline8Bit",
    "1.2.840.10008.1.2.4.51": "JPEGExtended12Bit",
    "1.2.840.10008.1.2.4.57": "JPEGLossless",
    "1.2.840.10008.1.2.4.70": "JPEGLosslessSV1",
    "1.2.840.10008.1.2.4.80": "JPEGLSLossless",
    "1.2.840.10008.1.2.4.81": "JPEGLSNearLossless",
    "1.2.840.10008.1.2.4.90": "JPEG2000Lossless",
    "1.2.840.10008.1.2.4.91": "JPEG2000",
    "1.2.840.10008.1.2.4.92": "JPEG2000MCLossless",
    "1.2.840.10008.1.2.4.93": "JPEG2000MC",
    "1.2.840.10008.1.2.4.201": "HTJ2KLossless",
    "1.2.840.10008.1.2.4.202": "HTJ2KLosslessRPCL",
    "1.2.840.10008.1.2.4.203": "HTJ2K",
    "1.2.840.10008.1.2.5": "RLELossless",
    "1.2.840.10008.1.2.4.100": "MPEG2MPML",
    "1.2.840.10008.1.2.4.101": "MPEG2MPHL",
    "1.2.840.10008.1.2.4.102": "MPEG4HP41",
    "1.2.840.10008.1.2.4.103": "MPEG4HP41BD",
    "1.2.840.10008.1.2.4.104": "MPEG4HP422D",
    "1.2.840.10008.1.2.4.105": "MPEG4HP423D",
    "1.2.840.10008.1.2.4.106": "MPEG4HP42STEREO",
    "1.2.840.10008.1.2.4.107": "HEVCMP51",
    "1.2.840.10008.1.2.4.108": "HEVCM10P51",
    "1.2.840.10008.1.2.4.110": "JPEGXLLossless",
    "1.2.840.10008.1.2.4.111": "JPEGXLJPEGRecompression",
    "1.2.840.10008.1.2.4.112": "JPEGXL",
})
DCMTK_TOOL = {
    "1.2.840.10008.1.2.4.50": "dcmdjpeg",
    "1.2.840.10008.1.2.4.51": "dcmdjpeg",
    "1.2.840.10008.1.2.4.57": "dcmdjpeg",
    "1.2.840.10008.1.2.4.70": "dcmdjpeg",
    "1.2.840.10008.1.2.4.80": "dcmdjpls",
    "1.2.840.10008.1.2.4.81": "dcmdjpls",
    "1.2.840.10008.1.2.5": "dcmdrle",
    "1.2.840.10008.1.2.1.99": "dcmconv",   # dcmconv +te: inflate -> explicit LE
}
# JPEG 2000 family: gdcmconv --raw, else python gdcm, else pydicom
GDCM_TS = {"1.2.840.10008.1.2.4.90", "1.2.840.10008.1.2.4.91",
           "1.2.840.10008.1.2.4.92", "1.2.840.10008.1.2.4.93",
           "1.2.840.10008.1.2.4.201", "1.2.840.10008.1.2.4.202",
           "1.2.840.10008.1.2.4.203"}
# video / anything not listed: never decodable for MR/CT volumes -> unsupported
VIDEO_PREFIXES = ("1.2.840.10008.1.2.4.10", "1.2.840.10008.1.2.4.11")  # MPEG2/4, HEVC, JPEG XL

SKIP_EXT = (".nii", ".nii.gz", ".gz", ".json", ".txt", ".tsv", ".csv", ".png",
            ".jpg", ".jpeg", ".pdf", ".xml", ".zip", ".tar", ".bval", ".bvec",
            ".mif", ".log", ".md", ".html", ".py", ".sh", ".exe", ".ini", ".inf")

DECODE_ERR_RE = re.compile(
    r"Unable to decode|Failed to decode|decode_JPEG|missing JPEG signature|"
    r"Segmentation fault|core dumped|Unsupported transfer syntax|"
    r"Unable to (load|read) image", re.IGNORECASE)

TAGS = ["SeriesInstanceUID", "StudyInstanceUID", "SeriesNumber",
        "SeriesDescription", "ProtocolName", "Modality", "SOPClassUID",
        "NumberOfFrames", "Rows", "StudyDate", "StudyTime"]


def ts_name(uid):
    return TS_NAMES.get(uid, "unknown")


def ts_short(uid):
    return "%s (%s)" % (ts_name(uid), uid)


def log(msg, fh=None, verbose=True):
    line = time.strftime("%H:%M:%S ") + msg
    if verbose:
        print(line, flush=True)
    if fh:
        fh.write(line + "\n")
        fh.flush()


def sanitize(s, maxlen=48):
    s = re.sub(r"[^A-Za-z0-9.+-]+", "_", str(s or "")).strip("_")
    return s[:maxlen] or "noDesc"


# --------------------------------------------------------------------------
# 1. scan
# --------------------------------------------------------------------------
def _stop_after_0028(tag, vr, length):
    # Everything we need lives in groups <= 0x0028. Stopping there skips the
    # (huge) per-frame functional group sequences (5200,xxxx) of enhanced
    # multi-frame files and the pixel data: ~10x faster than stop_before_pixels.
    return tag.group > 0x0028


_TAG_OBJS = [pydicom.tag.Tag(t) for t in TAGS] + [pydicom.tag.Tag(0x0008, 0x0005)]


def _read_partial(path, force):
    from pydicom.filereader import read_partial
    with open(path, "rb") as fp:
        return read_partial(fp, stop_when=_stop_after_0028, force=force, specific_tags=_TAG_OBJS)


def read_header(path):
    """Return a dict of header info, or None if not DICOM."""
    try:
        try:
            ds = _read_partial(path, False)
        except InvalidDicomError:
            # files without the 128-byte preamble + 'DICM'
            ds = _read_partial(path, True)
            if "SeriesInstanceUID" not in ds or "SOPClassUID" not in ds:
                return None
    except Exception:
        return None
    if "SeriesInstanceUID" not in ds:
        return None
    meta = getattr(ds, "file_meta", None)
    ts = str(getattr(meta, "TransferSyntaxUID", "") or "") if meta is not None else ""
    if not ts:
        ts = "1.2.840.10008.1.2"  # no meta header -> implicit VR LE by definition
    try:
        nfr = int(ds.get("NumberOfFrames", 1) or 1)
    except (TypeError, ValueError):
        nfr = 1
    sn = ds.get("SeriesNumber", None)
    return {
        "path": path,
        "series_uid": str(ds.SeriesInstanceUID),
        "study_uid": str(ds.get("StudyInstanceUID", "")),
        "series_number": "" if sn is None or str(sn) == "" else str(sn),
        "desc": str(ds.get("SeriesDescription", "") or ds.get("ProtocolName", "") or ""),
        "modality": str(ds.get("Modality", "") or ""),
        "sop_class": str(ds.get("SOPClassUID", "") or ""),
        "frames": nfr,
        "has_rows": "Rows" in ds,
        "study_dt": str(ds.get("StudyDate", "") or "") + str(ds.get("StudyTime", "") or ""),
        "ts": ts,
    }


def list_candidate_files(indir, exclude_dirs):
    """Return (candidate files, number of files skipped by name/extension)."""
    out = []
    skipped = 0
    excl = [os.path.realpath(d) for d in exclude_dirs if d]
    seen_dirs = set()   # real paths already walked: a symlink loop or two links to
                        # the same folder must not list (and convert) files twice
    for dp, dn, fn in os.walk(indir, followlinks=True):
        rdp = os.path.realpath(dp)
        if rdp in seen_dirs or any(rdp == e or rdp.startswith(e + os.sep) for e in excl):
            dn[:] = []
            continue
        seen_dirs.add(rdp)
        dn.sort()
        for f in sorted(fn):
            if f.upper() == "DICOMDIR" or f.startswith(".") or f.lower().endswith(SKIP_EXT):
                skipped += 1
                continue
            out.append(os.path.join(dp, f))
    return out, skipped


def scan(indir, jobs, exclude_dirs, fh, verbose):
    files, non_dicom = list_candidate_files(indir, exclude_dirs)
    log("scanning %d candidate files in %s (jobs=%d)" % (len(files), indir, jobs), fh, verbose)
    series = {}
    with cf.ThreadPoolExecutor(max_workers=jobs) as ex:
        for h in ex.map(read_header, files, chunksize=32):
            if h is None:
                non_dicom += 1
                continue
            s = series.setdefault(h["series_uid"], {
                "series_uid": h["series_uid"], "study_uid": h["study_uid"],
                "series_number": h["series_number"], "desc": h["desc"],
                "modality": h["modality"], "sop_class": h["sop_class"],
                "study_dt": h["study_dt"], "files": [], "ts_set": set(),
                "max_frames": 1, "has_rows": False})
            s["files"].append((h["path"], h["ts"]))
            if not s["study_dt"]:
                s["study_dt"] = h["study_dt"]
            s["ts_set"].add(h["ts"])
            s["max_frames"] = max(s["max_frames"], h["frames"])
            s["has_rows"] = s["has_rows"] or h["has_rows"]
    log("found %d DICOM series (%d DICOM files), skipped %d non-DICOM files"
        % (len(series), sum(len(s["files"]) for s in series.values()), non_dicom),
        fh, verbose)
    return series, non_dicom


def label_series(series):
    """Give each series a unique, human-readable folder label."""
    first_dt = {}
    for s in series.values():
        dt = s["study_dt"] or "99999999"
        first_dt[s["study_uid"]] = min(first_dt.get(s["study_uid"], dt), dt)
    studies = sorted((dt, uid) for uid, dt in first_dt.items())
    multi = len(studies) > 1
    st_idx = {uid: i + 1 for i, (_, uid) in enumerate(studies)}
    used = set()
    def num(s):
        try:
            return int(s["series_number"])
        except ValueError:
            return 10 ** 9
    for s in sorted(series.values(), key=lambda s: (st_idx[s["study_uid"]], num(s), s["series_uid"])):
        n = s["series_number"]
        nstr = "%04d" % int(n) if n.isdigit() else (sanitize(n, 8) if n else "XXXX")
        lab = "%s_%s" % (nstr, sanitize(s["desc"]))
        if multi:
            lab = "st%d_%s" % (st_idx[s["study_uid"]], lab)
        if lab in used:
            lab = "%s_%s" % (lab, s["series_uid"].replace(".", "")[-8:])
        used.add(lab)
        s["label"] = lab
        s["study_index"] = st_idx[s["study_uid"]]
    return series


# --------------------------------------------------------------------------
# 2. decompress / link
# --------------------------------------------------------------------------
_GDCM_SNIPPET = r"""
import sys, gdcm
bad = 0
for line in sys.stdin:
    src, dst = line.rstrip("\n").split("\t")
    r = gdcm.ImageReader(); r.SetFileName(src)
    if not r.Read():
        print("FAIL read " + src); bad += 1; continue
    c = gdcm.ImageChangeTransferSyntax()
    c.SetTransferSyntax(gdcm.TransferSyntax(gdcm.TransferSyntax.ExplicitVRLittleEndian))
    c.SetInput(r.GetImage())
    if not c.Change():
        print("FAIL change " + src); bad += 1; continue
    w = gdcm.ImageWriter(); w.SetFileName(dst); w.SetFile(r.GetFile()); w.SetImage(c.GetOutput())
    if not w.Write():
        print("FAIL write " + src); bad += 1; continue
sys.exit(1 if bad else 0)
"""

_gdcm_python_cache = []


def find_gdcm_python():
    """A python interpreter that can 'import gdcm' (python-gdcm), or None."""
    if _gdcm_python_cache:
        return _gdcm_python_cache[0]
    if os.environ.get("KUL_PREFLIGHT_GDCM_PYTHON", "") == "none":  # disable (testing)
        _gdcm_python_cache.append(None)
        return None
    cands = [os.environ.get("KUL_PREFLIGHT_GDCM_PYTHON", ""), sys.executable]
    roots = []
    for r in (os.environ.get("CONDA_PREFIX", ""), os.environ.get("SOFTWARE_ROOT", "") + "/miniforge3",
              "/opt/kul_software/miniforge3", "/usr/local/KUL_apps/miniforge3"):
        if r and os.path.isdir(r):
            roots.append(r)
    for r in roots:
        cands += sorted(glob.glob(os.path.join(r, "envs", "*", "bin", "python")))
    res = None
    for c in cands:
        if not c or not os.access(c, os.X_OK):
            continue
        try:
            if subprocess.run([c, "-c", "import gdcm"], capture_output=True, timeout=60).returncode == 0:
                res = c
                break
        except Exception:
            continue
    _gdcm_python_cache.append(res)
    return res


def pydicom_can_decode(ts):
    try:
        from pydicom.uid import UID
        u = UID(ts)
        try:  # pydicom >= 3
            from pydicom.pixels.decoders.base import get_decoder
            return get_decoder(u).is_available
        except ImportError:
            from pydicom.config import pixel_data_handlers
            return any(h.is_available() and h.supports_transfer_syntax(u) for h in pixel_data_handlers)
    except Exception:
        return False


def choose_method(ts):
    """Return (method, note). method in link|dcmtk:<tool>|gdcmconv|gdcmpy|pydicom|unsupported."""
    if ts in UNCOMPRESSED:
        return "link", ""
    if ts in DCMTK_TOOL:
        tool = DCMTK_TOOL[ts]
        if shutil.which(tool):
            return "dcmtk:" + tool, ""
        return "unsupported", "%s not on PATH (install DCMTK)" % tool
    if ts.startswith(VIDEO_PREFIXES):
        return "unsupported", "video/JPEG-XL transfer syntax %s cannot be converted to NIfTI" % ts
    # JPEG 2000 / HTJ2K / unknown
    if shutil.which("gdcmconv"):
        return "gdcmconv", ""
    if find_gdcm_python():
        return "gdcmpy", ""
    if pydicom_can_decode(ts):
        return "pydicom", ""
    return "unsupported", ("no decoder for %s: install gdcm (gdcmconv) or python-gdcm / "
                           "pylibjpeg-openjpeg" % ts_short(ts))


def _run(cmd, timeout=600):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return p.returncode, (p.stdout + p.stderr).strip()
    except subprocess.TimeoutExpired:
        return 124, "timeout"
    except OSError as e:
        return 127, str(e)


def out_is_uncompressed(path):
    try:
        ds = pydicom.dcmread(path, stop_before_pixels=True, specific_tags=["SOPClassUID"])
        return str(ds.file_meta.TransferSyntaxUID) in UNCOMPRESSED
    except Exception:
        return False


def convert_one(task):
    """task = (src, dst, method, copy_mode) -> (ok, msg)."""
    src, dst, method, copy_mode = task
    if os.path.lexists(dst):
        os.remove(dst)
    if method == "link":
        if copy_mode:
            shutil.copy2(src, dst)
        else:
            os.symlink(os.path.realpath(src), dst)
        return True, ""
    if method.startswith("dcmtk:"):
        tool = method.split(":", 1)[1]
        cmd = [tool, "+te", src, dst] if tool == "dcmconv" else [tool, src, dst]
        rc, out = _run(cmd)
    elif method == "gdcmconv":
        rc, out = _run(["gdcmconv", "--raw", src, dst])
    elif method == "pydicom":
        try:
            ds = pydicom.dcmread(src)
            ds.decompress()
            ds.save_as(dst)
            rc, out = 0, ""
        except Exception as e:  # noqa
            rc, out = 1, "pydicom: %s" % e
    else:
        return False, "method %s not usable per-file" % method
    if rc != 0:
        return False, "%s rc=%d %s" % (method, rc, out[-300:])
    if not out_is_uncompressed(dst):
        return False, "%s produced a file that is still compressed/unreadable" % method
    return True, ""


def materialize_series(s, outdir, jobs, copy_mode, force_decompress, fh, verbose):
    """Write the series-grouped (decompressed/linked) copy. Returns (ok, action, note)."""
    sdir = os.path.join(outdir, "dicom", s["label"])
    if os.path.isdir(sdir):
        shutil.rmtree(sdir)
    os.makedirs(sdir)
    tasks, gdcm_tasks, methods, notes = [], [], set(), []
    seen = set()
    for i, (src, ts) in enumerate(s["files"]):
        base = os.path.basename(src)
        if base in seen:
            base = "%05d_%s" % (i, base)
        seen.add(base)
        dst = os.path.join(sdir, base)
        method, note = choose_method(ts)
        if not force_decompress and ts not in UNCOMPRESSED:
            # lazy mode: link compressed files as-is, decompress only on failure
            method, note = "link", ""
        methods.add(method)
        if method == "unsupported":
            notes.append(note)
            continue
        if method == "gdcmpy":
            gdcm_tasks.append((src, dst))
        else:
            tasks.append((src, dst, method, copy_mode))
    if "unsupported" in methods:
        return False, "UNSUPPORTED", "; ".join(sorted(set(notes)))
    fails = []
    with cf.ThreadPoolExecutor(max_workers=jobs) as ex:
        for ok, msg in ex.map(convert_one, tasks):
            if not ok:
                fails.append(msg)
    if gdcm_tasks:
        py = find_gdcm_python()
        try:
            p = subprocess.run([py, "-c", _GDCM_SNIPPET], input="".join("%s\t%s\n" % t for t in gdcm_tasks),
                               capture_output=True, text=True, timeout=3600)
            if p.returncode != 0:
                fails.append("python-gdcm: " + (p.stdout + p.stderr)[-300:])
        except Exception as e:  # noqa
            fails.append("python-gdcm: %s" % e)
        for _, dst in gdcm_tasks:
            if os.path.exists(dst) and not out_is_uncompressed(dst):
                fails.append("python-gdcm output still compressed: %s" % dst)
    action = "+".join(sorted(m.replace("dcmtk:", "").replace("link", "copy" if copy_mode else "link")
                             for m in methods)) or "none"
    n_out = len([f for f in os.listdir(sdir)])
    if fails or n_out != len(s["files"]):
        msg = "%d/%d files failed to decompress: %s" % (len(fails) or len(s["files"]) - n_out,
                                                         len(s["files"]), fails[0] if fails else "missing outputs")
        log("  [%s] DECOMPRESS FAILED: %s" % (s["label"], msg), fh, True)
        return False, action, msg
    return True, action, ""


# --------------------------------------------------------------------------
# 3. per-series dcm2niix
# --------------------------------------------------------------------------
def run_dcm2niix(s, outdir, d2n_args, timeout, attempt):
    sdir = os.path.join(outdir, "dicom", s["label"])
    ndir = os.path.join(outdir, "nifti", s["label"])
    if os.path.isdir(ndir):
        shutil.rmtree(ndir)
    os.makedirs(ndir)
    logf = os.path.join(outdir, "logs", "dcm2niix_%s%s.log" % (s["label"], "_retry" if attempt > 1 else ""))
    cmd = ["dcm2niix"] + d2n_args + ["-o", ndir, sdir]
    t0 = time.time()
    try:
        # own process group so a hung/crashing dcm2niix (and pigz) can be killed cleanly
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                             text=True, errors="replace", start_new_session=True)
        try:
            out, _ = p.communicate(timeout=timeout)
            rc = p.returncode
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL)
            out, _ = p.communicate()
            rc = 124
            out += "\n[preflight] TIMEOUT after %ds\n" % timeout
    except OSError as e:
        rc, out = 127, str(e)
    with open(logf, "w") as f:
        f.write("$ %s\n%s\n[preflight] exit code %s after %.1fs\n" % (" ".join(cmd), out, rc, time.time() - t0))
    niftis = sorted(f for f in os.listdir(ndir) if f.endswith((".nii", ".nii.gz")))
    problems = []
    if rc < 0:
        try:
            problems.append("killed by signal %s" % signal.Signals(-rc).name)
        except ValueError:
            problems.append("killed by signal %d" % -rc)
    elif rc == 124:
        problems.append("timeout")
    elif rc != 0:
        problems.append("exit code %d" % rc)
    m = DECODE_ERR_RE.search(out or "")
    if m:
        problems.append("decode error in log ('%s')" % m.group(0))
    if not niftis:
        problems.append("no NIfTI produced")
    return niftis, problems, logf


# --------------------------------------------------------------------------
# 4. report
# --------------------------------------------------------------------------
COLS = ["study", "series_number", "series_description", "label", "modality", "n_files",
        "transfer_syntax", "multiframe", "action", "n_nifti", "status", "note",
        "series_uid", "dicom_dir", "nifti_dir"]


def write_report(series, outdir, convert, non_dicom, args, t0):
    rows = []
    for s in sorted(series.values(), key=lambda s: s["label"]):
        rows.append({
            "study": "st%d" % s["study_index"],
            "series_number": s["series_number"],
            "series_description": s["desc"],
            "label": s["label"],
            "modality": s["modality"],
            "n_files": len(s["files"]),
            "transfer_syntax": ",".join(ts_short(t) for t in sorted(s["ts_set"])),
            "multiframe": ("yes(%d)" % s["max_frames"]) if s["max_frames"] > 1 else "no",
            "action": s.get("action", ""),
            "n_nifti": s.get("n_nifti", "") if convert else "",
            "status": s.get("status", ""),
            "note": s.get("note", ""),
            "series_uid": s["series_uid"],
            "dicom_dir": os.path.join(outdir, "dicom", s["label"]) if s.get("dicom_ok") else "",
            "nifti_dir": os.path.join(outdir, "nifti", s["label"]) if convert and s.get("n_nifti") else "",
        })
    tsv = os.path.join(outdir, "preflight_report.tsv")
    with open(tsv, "w") as f:
        f.write("\t".join(COLS) + "\n")
        for r in rows:
            f.write("\t".join(str(r[c]).replace("\t", " ") for c in COLS) + "\n")

    n = len(rows)
    n_comp = sum(1 for s in series.values() if any(t not in UNCOMPRESSED for t in s["ts_set"]))
    n_dec = sum(1 for s in series.values() if s.get("decompressed"))
    bad = [r for r in rows if r["status"].startswith(("FAIL", "UNSUPPORTED"))]
    n_ok = sum(1 for r in rows if r["status"].startswith("OK"))
    n_skip = sum(1 for r in rows if r["status"].startswith("SKIPPED"))
    status = "FAIL" if bad else "OK"

    w = {"label": max([5] + [len(r["label"]) for r in rows]) + 1}
    hdr = "%-*s %6s %-24s %-9s %-26s %5s  %s" % (w["label"], "label", "files", "transfer syntax",
                                                  "multifr", "action", "nii", "status")
    lines = [
        "KUL_dicom_preflight summary  (%s)" % time.strftime("%Y-%m-%d %H:%M:%S"),
        "input : %s" % os.path.abspath(args.input),
        "output: %s" % os.path.abspath(outdir),
        "mode  : %s%s" % ("scan only" if args.scan_only else ("decompress" if not args.lazy else "lazy (decompress on failure)"),
                          " + dcm2niix per series (%s)" % " ".join(args.d2n_args) if convert else ""),
        "", hdr, "-" * len(hdr)]
    for r in rows:
        tsn = ",".join(ts_name(t) for t in sorted(series[r["series_uid"]]["ts_set"]))
        lines.append("%-*s %6s %-24s %-9s %-26s %5s  %s%s" % (
            w["label"], r["label"], r["n_files"], tsn[:24], r["multiframe"], r["action"][:26],
            r["n_nifti"], r["status"], ("  -- " + r["note"]) if r["note"] else ""))
    lines += ["",
              "series: %d   compressed: %d   decompressed: %d   OK: %d   skipped (no image): %d   FAILED/UNSUPPORTED: %d"
              % (n, n_comp, n_dec, n_ok, n_skip, len(bad)),
              "non-DICOM files ignored: %d   elapsed: %.0fs" % (non_dicom, time.time() - t0)]
    if bad:
        lines += ["", "!!! %d SERIES WERE NOT %s -- the output is INCOMPLETE:" %
                  (len(bad), "CONVERTED" if convert else "PREPARED")]
        lines += ["!!!   %s : %s %s" % (r["label"], r["status"], r["note"]) for r in bad]
    else:
        lines += ["", "ALL %d image series %s." % (n - n_skip, "converted" if convert else
                                                    ("scanned" if args.scan_only else "prepared (uncompressed)"))]
    lines += ["", "report: %s" % tsv]
    summ = os.path.join(outdir, "preflight_summary.txt")
    with open(summ, "w") as f:
        f.write("\n".join(lines) + "\n")
    with open(os.path.join(outdir, "preflight_status.env"), "w") as f:
        f.write("PREFLIGHT_STATUS=%s\nPREFLIGHT_N_SERIES=%d\nPREFLIGHT_N_COMPRESSED=%d\n"
                "PREFLIGHT_N_DECOMPRESSED=%d\nPREFLIGHT_N_OK=%d\nPREFLIGHT_N_SKIPPED=%d\n"
                "PREFLIGHT_N_FAILED=%d\nPREFLIGHT_DICOM_DIR=%s\nPREFLIGHT_REPORT=%s\n"
                % (status, n, n_comp, n_dec, n_ok, n_skip, len(bad),
                   os.path.join(os.path.abspath(outdir), "dicom"), tsv))
    print("\n".join(lines))
    return 0 if not bad else 2


# --------------------------------------------------------------------------
def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("-i", "--input", required=True)
    ap.add_argument("-o", "--output", required=True)
    ap.add_argument("-n", "--jobs", type=int, default=8)
    ap.add_argument("-c", "--convert", action="store_true", help="run dcm2niix per series")
    ap.add_argument("-s", "--scan-only", action="store_true")
    ap.add_argument("-l", "--lazy", action="store_true",
                    help="do not decompress up front; decompress a series only if dcm2niix fails on it")
    ap.add_argument("-k", "--copy", action="store_true", help="copy uncompressed files instead of symlinking")
    ap.add_argument("-a", "--d2n-args", default="-b y -z y -f %s_%d")
    ap.add_argument("-t", "--timeout", type=int, default=3600, help="dcm2niix timeout per series (s)")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args()
    args.d2n_args = args.d2n_args.split()
    t0 = time.time()

    indir = os.path.abspath(args.input)
    outdir = os.path.abspath(args.output)
    if not os.path.isdir(indir):
        sys.stderr.write("ERROR: input %s is not a directory\n" % indir)
        return 1
    if os.path.realpath(outdir) == os.path.realpath(indir):
        sys.stderr.write("ERROR: output must differ from input (the input is never modified)\n")
        return 1
    if args.lazy and not args.convert:
        sys.stderr.write("ERROR: -l (lazy) only makes sense with -c\n")
        return 1
    if args.convert and not shutil.which("dcm2niix"):
        sys.stderr.write("ERROR: dcm2niix not on PATH\n")
        return 1
    os.makedirs(os.path.join(outdir, "logs"), exist_ok=True)
    fh = open(os.path.join(outdir, "logs", "preflight.log"), "a")
    log("KUL_dicom_preflight: %s" % " ".join(sys.argv[1:]), fh, args.verbose)

    series, non_dicom = scan(indir, args.jobs, [outdir], fh, True)
    if not series:
        log("ERROR: no DICOM files found in %s" % indir, fh, True)
        write_report(series, outdir, False, non_dicom, args, t0)
        return 2
    label_series(series)

    if args.scan_only:
        for s in series.values():
            comp = [t for t in s["ts_set"] if t not in UNCOMPRESSED]
            if comp:
                m, note = choose_method(comp[0])
                s["action"] = "would " + m.replace("dcmtk:", "")
                s["status"] = "UNSUPPORTED" if m == "unsupported" else "COMPRESSED"
                s["note"] = note
            else:
                s["action"], s["status"] = "none", "OK (uncompressed)"
        write_report(series, outdir, False, non_dicom, args, t0)
        return 0 if all(s["status"] != "UNSUPPORTED" for s in series.values()) else 2

    # ---- decompress / link (series in order; files within a series in parallel)
    order = sorted(series.values(), key=lambda s: s["label"])
    for k, s in enumerate(order, 1):
        ok, action, note = materialize_series(s, outdir, args.jobs, args.copy, not args.lazy, fh, args.verbose)
        s["dicom_ok"] = ok
        s["action"] = action if not args.lazy else "link"
        s["decompressed"] = ok and any(t not in UNCOMPRESSED for t in s["ts_set"]) and not args.lazy
        if not ok:
            s["status"], s["note"] = ("UNSUPPORTED" if action == "UNSUPPORTED" else "FAIL (decompress)"), note
        elif not s["has_rows"]:
            s["status"], s["note"] = "SKIPPED (no pixel data)", "non-image object (SOP %s)" % s["sop_class"]
        else:
            s["status"] = "OK (prepared)"
        log("[%d/%d] %s: %d files, %s -> %s %s" % (k, len(order), s["label"], len(s["files"]),
                                                   ",".join(ts_name(t) for t in s["ts_set"]), s["action"],
                                                   s["status"]), fh, args.verbose)

    # ---- per-series dcm2niix
    if args.convert:
        todo = [s for s in order if s["dicom_ok"] and s["has_rows"]]
        log("running dcm2niix per series on %d series (jobs=%d)" % (len(todo), args.jobs), fh, True)

        def work(s):
            niftis, problems, logf = run_dcm2niix(s, outdir, args.d2n_args, args.timeout, 1)
            if problems:
                first = "; ".join(problems)
                log("  [%s] dcm2niix FAILED (%s) -- see %s; retrying once" % (s["label"], first, logf), fh, True)
                retry_note = "1st try: %s" % first
                if any(t not in UNCOMPRESSED for t in s["ts_set"]) and not s.get("decompressed"):
                    ok, action, note = materialize_series(s, outdir, max(1, args.jobs // 2), args.copy, True,
                                                          fh, args.verbose)
                    if not ok:
                        return s, [], ["decompress for retry failed: %s" % note], retry_note
                    s["decompressed"] = True
                    s["action"] = s["action"] + "->retry:" + action
                else:
                    s["action"] = s["action"] + "->retry"
                niftis, problems, logf = run_dcm2niix(s, outdir, args.d2n_args, args.timeout, 2)
                return s, niftis, problems, retry_note
            return s, niftis, problems, ""

        with cf.ThreadPoolExecutor(max_workers=max(1, min(args.jobs, 8))) as ex:
            for s, niftis, problems, retry_note in ex.map(work, todo):
                s["n_nifti"] = len(niftis)
                if problems:
                    s["status"] = "FAIL (dcm2niix)"
                    s["note"] = "; ".join(x for x in [retry_note, "retry: " + "; ".join(problems)] if x)
                else:
                    s["status"] = "OK (retried)" if retry_note else "OK"
                    s["note"] = retry_note
                log("  %s: %d NIfTI, %s" % (s["label"], s["n_nifti"], s["status"]), fh, args.verbose)
        for s in order:
            if "n_nifti" not in s:
                s["n_nifti"] = 0
    rc = write_report(series, outdir, args.convert, non_dicom, args, t0)
    log("done, exit code %d" % rc, fh, False)
    return rc


if __name__ == "__main__":
    sys.exit(main())
