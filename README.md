## About

Modern Siemens MRI scanners can embed physiological recordings into DICOM files. Recent versions of dcm2niix (since v1.0.20260603) attempt to convert these to [BIDS TSV format](https://bids-specification.readthedocs.io/en/stable/modality-specific-files/physiological-recordings.html). This validation repository includes sample images from a Siemens 3T Vida running XA60.

## Running

Run `batch.sh`. It converts `In/` → `Out/` and diffs against `Ref/`. Requires dcm2niix v1.0.20260603 or later.

## Notes

This repository includes a Python script (`viewtsv`) to visualize TSV data (requires `numpy` and `matplotlib`):

```bash
python viewtsv ./Ref/func-bold_task-rest_acq-dualecho_run-1_dicom_7_recording-respiratory_physio.tsv.gz
python viewtsv ./Ref/func-bold_task-rest_acq-dualecho_run-1_dicom_7_recording-cardiac_physio.tsv.gz
```

![tsv graph](physio.png)

When you set up sequences, make sure you have selected to log physiological signals and are saving these logs as DICOM files.

![setup physio logging](log.png)
![make sure logs are saved as DICOM](log2dicom.png)

## Trigger-sentinel handling (PULS_TRIGGER / RESP_TRIGGER, VALUE=2048)

Siemens CMRR-format PhysioLog DICOMs (`LogDataType = PULS` / `RESP`, raw payload at private tag `(7FE1,1010)`) encode physiological-event triggers as *sentinel rows* inserted between real ADC samples:

```text
ACQ_TIME_TICS  CHANNEL  VALUE  SIGNAL
     15639646     PULS   2843                ← real sample (even tick)
     15639647     PULS   2048  PULS_TRIGGER  ← sentinel (odd tick, VALUE=2048)
     15639648     PULS   2823                ← real sample
```

Real samples land on even ticks (200 Hz = every 2 MDH ticks of 2.5 ms). Trigger rows use the **off-grid odd tick**, the reserved sentinel value **`VALUE = 2048`**, and an explicit fourth `SIGNAL` token (`PULS_TRIGGER`, `RESP_TRIGGER`, `EXT_TRIGGER`, or `ECG_TRIGGER`). `2048` never appears as a real PULS/RESP reading.

A naive parser that drops the fourth column will push `2048` straight into the waveform — visible as sharp spikes that distort HR estimation and spectral analysis. The two-line comment at [bidsphysio/dcm2bids/dcm2bidsphysio.py:213](https://github.com/cbinyu/bidsphysio/blob/96433fec332f0e3146d2878c18676c0293ce4536/bidsphysio.dcm2bids/bidsphysio/dcm2bids/dcm2bidsphysio.py#L213) is exactly that bug ("*Data lines with trigger have a forth column with 'PULS_TRIGGER', which we can ignore*"). The Siemens reference [physiodcm2tsv.py](https://www.magnetomworld.siemens-healthineers.com/clinical-corner/application-tips/physiologging) handles it correctly by separating sentinel rows on row-width:

```python
if len(parts) > 3:
    trigger_events.append((sample_time, raw_signal_value(parts[3])))  # PULS_TRIGGER → "4", RESP_TRIGGER → "8"
else:
    values[sample_time] = sample_value
```

`dcm2niix` (since the fix referenced by this validation set) follows the Siemens-reference policy: rows with a `*_TRIGGER` SIGNAL token are dropped from the sample stream rather than pushed in as `VALUE=2048`. The result is a clean cardiac/respiratory waveform with no 2048 spikes. This repository's `Ref/*_recording-cardiac_physio.tsv.gz` and `*_recording-respiratory_physio.tsv.gz` are the validated targets — `batch.sh` will diff freshly-converted output against them.

The captured `PULS_TRIGGER` / `RESP_TRIGGER` tics are surfaced in a **dedicated third column**, not merged into the BIDS-canonical `trigger` column. Each PMU TSV now carries:

| Column | Source | Encoding |
|---|---|---|
| 1 | `cardiac` / `respiratory` waveform sample | float (units arbitrary) |
| 2 | `trigger` — scanner volume start (from `ACQUISITION_INFO`) | `0` / `1` |
| 3 | `cardiac_trigger` / `respiratory_trigger` — firmware-detected R-wave / respiratory event (from `PULS_TRIGGER` / `RESP_TRIGGER`) | `0` / `1` |

The JSON sidecar's `Columns` array documents the layout:
```json
"Columns": ["cardiac", "trigger", "cardiac_trigger"]
```

This keeps the spec-implied `trigger` semantics (scanner-only — see the BIDS [Physiological recordings](https://bids-specification.readthedocs.io/en/stable/modality-specific-files/physiological-recordings.html) description: *"continuous measurement of the scanner trigger signal"*) byte-compatible with [`bidsphysio`](https://github.com/cbinyu/bidsphysio) for any consumer that hard-codes column 2. The new third column is additive — readers that look up entries by the JSON `Columns` array (the BIDS-recommended pattern) pick it up automatically; readers that expect `n_columns == 2` keep working since the cardiac waveform and scanner trigger are unchanged.

This is the deliberate divergence from bidsphysio: `bidsphysio` discards `PULS_TRIGGER` / `RESP_TRIGGER` entirely (`# we can ignore` at `dcm2bidsphysio.py:213`); `dcm2niix` preserves them on a dedicated channel so HRV / RETROICOR / cardiac-gated noise modelling consumers can use them without inferring peaks from the raw waveform. The test bundle's `Ref/_7_recording-cardiac_physio.tsv.gz` has 4 column-2 entries (scanner volumes) and 27 column-3 entries (PULS_TRIGGER); `Ref/_7_recording-respiratory_physio.tsv.gz` has 4 column-2 and 9 column-3.

## CMRR measurement UUID (`In/9_cmrr_physio_uuid`)

The [CMRR multiband sequences](https://github.com/CMRR-C2P/MB) write a per-measurement UUID into the Phoenix protocol (`sWipMemBlock.tFree`) of imaging series and into the header of the PhysioLog payload. dcm2niix (development builds after v1.0.20260819, [PR 1036](https://github.com/rordenlab/dcm2niix/pull/1036)) reports this as `CMRRMeasurementUUID` so BOLD and physio sidecars can be paired. It is a persistent source link, so it is emitted only with `-ba n`; the default `-ba y` suppresses it.

`In/9_cmrr_physio_uuid` holds a sanitized fixture: three echoes of one CMRR multi-echo BOLD measurement plus its PhysioLog, with the real UUID replaced consistently by `55b2d40b-78a3-4d32-918b-bfb0891e4f6e` and all identifying metadata replaced with synthetic values (`SHA256SUMS` lists the checksums). `batch.sh` converts it under all three `-ba` modes so every branch of the gate is pinned:

| Pass | Prefix | `CMRRMeasurementUUID` |
|---|---|---|
| default `-ba y` (strip dates + PII) | `cmrr_` | absent |
| `-ba n` (keep both) | `uuid_` | present in all three imaging JSONs and both physio JSONs |
| `-ba o` (strip PII only) | `pii_` | absent |

`batch.sh` asserts presence and absence directly, so a regression fails even if the reference files were regenerated along with it.

For CMRR sequences the same UUID is also the leading token of the Phoenix `sWipMemBlock.tFree`, reported as `WipMemBlock`. Under the default `-ba y` dcm2niix redacts it there too, so no `cmrr_` sidecar contains the UUID string; `-ba o` (`pii_`) and `-ba n` keep `WipMemBlock` verbatim by design. `batch.sh` asserts both the key gate and the `-ba y` value redaction.

## Links

 - [Siemens Physiologging code samples](https://www.magnetomworld.siemens-healthineers.com/clinical-corner/application-tips/physiologging) — this work is inspired by their reference `physiodcm2tsv.py`.
 - [bidsphysio](https://github.com/cbinyu/bidsphysio) — companion Python tool; see `dcm2bids/dcm2bidsphysio.py:213` for the upstream `PULS_TRIGGER` comment that motivated the dcm2niix fix.
