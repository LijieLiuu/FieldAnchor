# Can a body IMU keep a delayed attachment aligned?

With 40 ms optical delay and 5 ms IMU delay, point RMS in TUM VI rooms 4–6 fell from **3.839 mm** for two-sample velocity to **0.782 mm** for inertial propagation with position correction. With added optical noise the comparison was **27.686 to 2.424 mm**. A 15° mounting error reversed the clean result. The fused method requires an **IMU on the tracked object**. FieldAnchor’s live ARKit path has no such input.

[Protocol](FUSION_PROTOCOL.md) · [Room results](Measurements/fusion.csv) · [Pooled tails](Measurements/fusion-tails.csv) · [Separate outage study](FUSION_OUTAGES.md) · [Sample availability and time resolution](FUSION_TRACE.md)

## What the split establishes

The [TUM VI recordings](https://arxiv.org/pdf/1804.06120) provide 120 Hz OptiTrack poses and 200 Hz IMU measurements of one rigid rig. The [pinned CSV mirror](https://github.com/BahMoh/TUMVI-IMU-only-Dataset-room1-to-room6/tree/f5538aff424124096727abfa8fa9cb9f0ca034cf) supplies the numeric extracts. Schubert et al. describe offline hand-eye calibration and per-sequence gyro clock alignment in sections III–IV.

Scoring starts at one second, at recorded optical times. In the nominal trial the tracker receives earlier samples from the **same optical stream**, either unchanged or with seeded Gaussian noise of 2 mm per position axis and 0.25° per local rotation-vector component. The virtual point sits 81 mm along local +Y. The nominal runner makes delivery decisions on a nearest-microsecond clock. The [restricted replay](FUSION_TRACE.md) reproduced all 19 estimates at each paired query on that clock. Using decimal eligibility excluded one extra IMU reading at nine queries per input. The largest change in fused point error was 0.041634 mm. Natural optical gaps have no interior scores. These errors measure forecast agreement with motion capture. They establish neither absolute physical accuracy nor headset latency.

The [pose-only freeze](https://github.com/LijieLiuu/FieldAnchor/commit/14a8b4bd677e44a84851bcb25cf6b34aca19af22) preceded the [gyro protocol](https://github.com/LijieLiuu/FieldAnchor/commit/8a242cd7204becf0c7becd738dbb42c962f9a5e7). Position estimation was added [after gyro development](https://github.com/LijieLiuu/FieldAnchor/commit/2bae564ae748ed8a6f55979e6fe1f35444777bb2). Rooms 1–3 informed model selection. Rooms 4–6 were reserved for the [frozen fusion comparison](https://github.com/LijieLiuu/FieldAnchor/commit/3bca6cf807822ab1cb9ca93c0cce0035d9ab400d). This is a within-dataset test on three additional trajectories. The [subsequent tail analysis](https://github.com/LijieLiuu/FieldAnchor/commit/8c77b40dd0bc0ba7c700729ffb84a761d3af77fe) and overlapping-outage experiments reuse those recordings.

### Test the mounting and time conventions first

A retrospective [reference-frame check](IMU_ALIGNMENT.md) compares the gyro with finite rotations in rooms 1–3. Reversing the sign, changing axes or shifting by ±10 ms worsened agreement in every development room. The acceleration comparison accounts for the weighting of consecutive optical secant velocities. It checks implementation conventions against already aligned files. The delayed evaluation below remains causal after the supplied alignment.

## What improved

In rooms 4–6, the three optical filters all had a pose at 44,953 of 44,958 queries per input. All methods use this intersection, including 25 temporary-loss queries and any fallbacks. RMS pools squared errors by sample count. P95 uses nearest rank on pooled samples. Point errors are in millimeters.

| Method | Clean RMS | Clean P95 | Clean peak | Noisy RMS | Noisy P95 | Noisy peak |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Two-sample velocity, uncapped | 3.839 | 5.953 | 124.90 | 27.686 | 44.601 | 261.65 |
| Adaptive optical | 8.330 | 15.623 | 202.41 | 9.084 | 16.299 | 199.48 |
| Corrected gyro with adaptive translation | 8.720 | 16.260 | 202.41 | 9.432 | 17.113 | 199.48 |
| Matched Kalman without acceleration | 10.148 | 21.447 | 88.34 | 10.386 | 21.614 | 95.33 |
| Kalman with specific force | **0.782** | **1.171** | **42.97** | **2.424** | **3.848** | **56.33** |

Against the matched zero-acceleration observer and adaptive tracking, RMS fell **92.3% and 90.6%** clean, **76.7% and 73.3%** noisy. Both cleared the predeclared 20% target in each evaluation room. The smallest improvement was 46.1% against adaptive in noisy room 6. The room comparison below uses point RMS in millimeters.

| Room | Split | Paired / queried | Clean velocity | Clean fusion | Noisy velocity | Noisy fusion |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 1 | Development | 16,411 / 16,421 | 5.279 | 1.177 | 28.296 | 2.602 |
| 2 | Development | 15,322 / 15,357 | 6.142 | 3.581 | 28.323 | 4.341 |
| 3 | Development | 15,048 / 15,080 | 6.847 | 1.728 | 28.375 | 3.400 |
| 4 | Evaluation | 12,955 / 12,955 | 4.437 | 0.984 | 27.849 | 2.495 |
| 5 | Evaluation | 16,879 / 16,879 | 3.936 | 0.667 | 27.677 | 2.388 |
| 6 | Evaluation | 15,119 / 15,124 | 3.108 | 0.699 | 27.555 | 2.404 |

## Why the comparison matters

**A better angle can make one attachment worse.** Angular error uses the shortest relative rotation, invariant to quaternion sign. Clean angular RMS fell from 1.835° for sustained turns to 1.206° for adaptive and 0.330° for corrected gyro. Direct gyro integration gave 0.368°. With identical adaptive translation, the corrected gyro worsened +Y error. The ±81 mm endpoints have errors `d + a` and `d − a`, where `d` is origin error and `a` is rotated-arm error. Averaging their squared norms cancels the cross term. On this symmetric metric corrected gyro reduced RMS from 8.902 to 8.785 mm. Full fusion gave 0.905 mm symmetric RMS and 0.831 mm at the origin.

**What acceleration adds.** [Attitude correction](../../Tools/GyroAttitude.swift) right-multiplies integrated body rotations and interpolates toward the optical attitude with a 35 ms time constant. Enabling bias learning slightly worsened nominal clean angular RMS from 0.330° to 0.335°. [Translation](../../Tools/InertialPosition.swift) rotates specific force at each interval midpoint and adds world gravity along −Z. The paired Kalman observers share attitude, coverage, travel limits and [per-axis position and velocity gains](../../Tools/PositionCovariance.swift) computed with a 2 mm measurement standard deviation and white acceleration density of 0.01 m²/s³. `kalman` uses acceleration increments while `kalmanCV` ignores them. The design draws on [Mahony et al.](https://doi.org/10.1109/TAC.2008.923738) and [Forster et al.](https://arxiv.org/abs/1512.02363). It estimates short-horizon motion between externally measured poses.

**What survives a gap.** The fixed-gain `inertialBridge` gave 0.833 mm clean and 2.976 mm noisy. Unsupported forecasts fall back to adaptive. On same-target reacquisition, `kalman` retains position, velocity and covariance across at most 750 ms of complete IMU support. Attitude resets. Compared with `kalmanReset`, this reduced clean nominal RMS from 0.812 to 0.782 mm and fallbacks from 12 to one. It left the 42.97 mm peak unchanged.

## Where it fails

- **Tails.** The largest clean fusion error in rooms 4–6 occurred at 45.700 s in room 4, 516.667 ms after the latest delivered optical source timestamp. Propagation was still active. The worst 1% of queries (450 samples) contributed 47.2% of total squared point error. Noisy peak error at that instant was 56.33 mm. Development room 2 reached 185.30 mm on clean input.
- **Timing and mounting.** Clean RMS at 20, 40 and 80 ms optical delay was 0.639, 0.782 and 1.151 mm. Rotating both sensor vectors 15° about local Z raised the nominal value to 4.788 mm, worse than clean velocity. A 35 ms IMU delay exceeds the 20 ms tail limit. All 44,953 paired queries fell back to adaptive. With zero optical delay, clean Hold is exact by construction.
- **Missing data.** Withholding 200 ms of optical reports every two seconds yielded 0.959 mm clean RMS with the IMU intact. Omitting 100 ms of IMU samples each second alone yielded 3.413 mm and 6,141 fallbacks. [Overlapping losses](FUSION_OUTAGES.md) expose a much larger jump at the switch to stale optical data.

## Checks and evidence limits

A [matched synthetic covariance control](Measurements/fusion-calibration.csv) gave a mean three-axis normalized innovation squared of 2.999 and 4.94% above the nominal 95% threshold. Across 44,954 nominal correction updates in rooms 4–6, the corresponding values were 0.055 and 0.065% clean, 2.840 and 4.18% noisy. A fixed 2 mm measurement model, omitted attitude uncertainty, gating and clipping preclude a calibrated confidence claim. Correction and query counts differ.

A separate offline NumPy audit matched the 288 evaluation-room Kalman rows to published precision, including exact fallback counts. It integrated forward but shared Swift optical decisions, masks and fallback poses. The audit scripts are outside this checkout. The [report generator](../../Tools/fusion-report.py) validates row coverage and tail consistency, then embeds the results in a standalone HTML file.

## Verify the current code

The [combined reproduction command](MOTION.md#rebuild-the-tracking-evidence) runs the current implementation across both datasets, including position, orientation, mounting, tail and outage controls. The frozen study can also be rerun separately.

## Reproduce the published revision

Verified with Xcode 27.3, Python 3.12.16 and NumPy 2.3.5 on Apple silicon. Set `DATA_DIR` to the absolute path of the folder containing all twelve unmodified CSVs from the pinned mirror. The [loader](../../Tools/TUMVisualInertial.swift) verifies each file’s SHA-256. Run from a checkout containing the measurement commit. Byte comparisons are toolchain-sensitive.

```bash
(
  set -euo pipefail
  study=$(mktemp -d)
  git archive 8c77b40dd0bc0ba7c700729ffb84a761d3af77fe \
    Tools BoxFieldLab/Core BoxFieldLab/Docs/Measurements | tar -x -C "$study"
  cd "$study"
  bash Tools/fusion.sh --check
  bash Tools/fusion.sh "$DATA_DIR" > main.csv
  bash Tools/fusion.sh "$DATA_DIR" --tails > tails.csv
  python3 Tools/FusionCalibration.py > calibration.csv
  cmp main.csv BoxFieldLab/Docs/Measurements/fusion.csv
  cmp tails.csv BoxFieldLab/Docs/Measurements/fusion-tails.csv
  cmp calibration.csv BoxFieldLab/Docs/Measurements/fusion-calibration.csv
  python3 Tools/fusion-report.py --input main.csv --tails tails.csv --output study.html
  printf '%s\n' "$study/study.html"
)
```
