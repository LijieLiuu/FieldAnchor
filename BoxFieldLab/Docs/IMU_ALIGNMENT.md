# Checking the IMU frame and clock

**Retrospective development check on TUM VI rooms 1–3.** The supplied gyro and specific force agree with optical motion in the expected body frame. The [dataset authors](https://arxiv.org/abs/1804.06120) already estimated the rigid transform and per-sequence time alignment offline, using gyro data in the process. This consistency check cannot independently validate that calibration. It uses future endpoints and supplies no correction to the [frozen comparison](FUSION_RESULTS.md).

## Gyro agreement

Errors are vector RMS in rad/s. All columns in a row share the same overlapping windows. Each control changes one assumption.

| Room | Windows | Supplied | Query 10 ms earlier | Query 10 ms later | Rotate gyro +15° about body Z | Treat body rate as world | Reverse sign |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | 16,389 | 0.104 | 0.122 | 0.124 | 0.250 | 1.123 | 3.070 |
| 2 | 15,244 | 0.163 | 0.175 | 0.175 | 0.254 | 1.097 | 2.340 |
| 3 | 14,826 | 0.160 | 0.175 | 0.174 | 0.268 | 1.117 | 2.481 |

The [original checks](Measurements/vi-axes.csv) compare the shortest optical rotation vector of `q₀⁻¹ ⊗ q₁` divided by elapsed time with the mean piecewise-linear gyro rate. Use six optical intervals spanning 50 ms ±3 µs with at least 20 ms of IMU margin at both ends. A changing axis can make these rates differ even with ideal sensors.

The [added timing and rotation controls](Measurements/vi-gyro-controls.csv) increase error in every room. A separate ±15 ms search in 250 µs steps minimizes RMS after removing each offset’s mean residual. Its minima were −250, 0 and +250 µs. These offsets describe a grid search on correlated samples. They establish neither clock precision nor drift tolerance.

## Specific force and gravity

[Acceleration checks](Measurements/vi-accel.csv) use optical SLERP to rotate body force into the world and add `[0, 0, −9.81]` m/s². Compare two adjacent secant velocities by dividing their difference by the mean secant duration. Applying the same operation to twice-integrated piecewise-linear acceleration matches the optical measurement’s triangular weighting. Require optical steps of 8.25–8.40 ms across each window and one extra interval at each end.

With **100 ms per secant**, 44,910 pooled windows gave 0.146 m/s² RMS and 0.251 m/s² P95. After removing each series’ mean, RMS was 0.141 with the supplied sign and 4.497 with reversed force. The mean optical acceleration minus world specific force was `[−0.013, −0.010, −9.778]` m/s². At 50 ms per secant, uncentered RMS rose to 0.526 m/s². Shorter secants amplify position noise and admit different windows. These residuals cannot isolate IMU noise or predict headset performance.

## Reproduce

Set `DATA_DIR` to the folder containing the six development files from the [pinned mirror](https://github.com/BahMoh/TUMVI-IMU-only-Dataset-room1-to-room6/tree/f5538aff424124096727abfa8fa9cb9f0ca034cf) in the [protocol](FUSION_PROTOCOL.md). From the repository root with Python 3 and NumPy, run

```bash
python3 -B Tools/IMUAlignment.py "$DATA_DIR"
```

The [checker](../../Tools/IMUAlignment.py) reads only the six development CSVs and three result tables. It checks input SHA-256, rounds relative times to microseconds, requires IMU steps of 2–8 ms, and verifies all 22 rows. IDs, counts and integer offsets must match exactly. Other fields allow 10⁻⁷ absolute error. On Python 3.12.16 and NumPy 2.3.5 the largest discrepancy was below 7 × 10⁻⁹. The [synthetic covariance test](../../Tools/FusionCalibration.py) addresses a separate question.
