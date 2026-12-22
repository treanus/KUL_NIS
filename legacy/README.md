# Legacy scripts

Older scripts that no current pipeline calls. They are kept for reference, are not
maintained, and may need changes before they work with the current pipelines. This
folder is not on the `PATH`: call them with their full path.

| Script | What it did | Use now |
|---|---|---|
| `KUL_dcm2bids.py` | DICOM series to NIfTI with mrconvert | `KUL_dcm2bids.sh` |
| `KUL_karawun2brainlab.sh` | older Brainlab export | `KUL_karawun_prepare.sh` |
| `KUL_maskconnectivity` | structural connectivity of a mask (MRtrix3 script by R. Smith) | – |
| `KUL_MRtrix3_connectome.sh` | MRtrix3_connectome in Docker | – |
| `KUL_multisubjects_dcm2bids.sh` | dcm2bids for a table of subjects | a loop, see below |
| `KUL_qsiprep.sh` | QSIPrep in Docker | `KUL_dwiprep.sh` |
| `KUL_VSC_prepare_dwiprep.sh` | dwiprep jobs for the VSC cluster (incomplete) | – |

## Several subjects with KUL_dcm2bids

```bash
for s in P001 P002 P003; do
    KUL_dcm2bids.sh -d DICOM/${s}.zip -p ${s} -c study_config/sequences.txt -o BIDS
done
```

`KUL_multisubjects_dcm2bids.sh` does the same from a table (with a config file and
session per subject), and joins the DICOM information of all subjects in one CSV.
It calls the older `KUL_dcm2bids_new.sh`.
