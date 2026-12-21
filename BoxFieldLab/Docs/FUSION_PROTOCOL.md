# Delayed optical poses and a second rate stream

Protocol recorded before inspecting the TUM VI performance of [the frozen estimator](https://github.com/LijieLiuu/FieldAnchor/tree/14a8b4b). This is an offline, calibrated, body-mounted sensor experiment. A headset gyro cannot supply the angular velocity of an unrelated object. No object IMU is available to the app's ARKit provider.

## Questions and data

1. Does the adaptive rotation model improve on sustained turns outside of the six Freiburg development sequences? Score all six TUM VI room trajectories with the same gains. Do not tune the pose-only implementation on these rooms.
2. What changes if a gyro rigidly mounted on the moving target supplies a recent angular rate? Compare updating the latest delayed orientation directly, smoothing it against a propagated orientation, and adding online bias correction. Separate the cost of bad temporal or spatial calibration from benefit under nominal conditions.

Use the six full room recordings, not a short favorable interval. Keep rooms 1–3 as the development partition for the gyro study and reserve rooms 4–6 for a final run. Files are numerical extractions from the [calibrated TUM VI recordings](https://arxiv.org/abs/1804.06120) via [the public CSV mirror](https://github.com/BahMoh/TUMVI-IMU-only-Dataset-room1-to-room6/tree/f5538aff424124096727abfa8fa9cb9f0ca034cf). See Schubert et al., sections III and IV. Motion capture supplies pose geometry independent of inertial propagation. The supplied hand-eye transform and per-sequence synchronization were estimated offline, including a comparison against gyro rates. Causality is conditional on that calibration. Check rate agreement independently on the development partition.

## Evaluation

- Use the measured body-to-world orientation and body rate without a second mount transform. Translate the origin to the first optical point. Round relative times to microseconds. Attach a virtual phone with the same 81 mm local +Y offset. Apply optional independent Gaussian noise to a copy of the optical poses, 2 mm per position axis and 0.25° per component of the local rotation vector. Fix one seed per room.
- Process reports in order of simulated delivery. Score only at recorded optical times after one second. At 40 ms pose delay and 5 ms rate delay, compare Hold, unbounded and bounded two-observation velocity, Balanced with the three rotation models and the additional rate models. Report paired RMS, nearest-rank P95, peak, coverage and fallback use. A missing or expired estimate is never a zero error. Use a zero-delay clean Hold control.
- Secondary conditions include 20 and 80 ms pose delay, every fourth pose, optical loss windows and intentional gyro timing, mounting, bias and dropout errors. Do not retime observations using future frames. The gyro may correct orientation only. Use the same adaptive translation for the sensor variants.
- Keep a bounded recent gyro history. Integrate right increments from piecewise constant body rates over actual timestamps. Reject missing internal intervals and stale tails. Apply a causal proportional orientation correction and an integral term for gyro bias in the same tangent frame. Use the optical-only adaptive output when the rate interval is unavailable. A separate rate-only forecast from the last delayed optical pose quantifies how much of the gain comes simply from recent measurements.
- Gate implementation on analytical axis, time-order, sign, dropout, reset and constant-bias controls, separate results per room, and an independent numerical check. Treat this as a feasibility study. It cannot establish end-to-end capture latency or hardware tracking quality.

The attitude observer is motivated by [Mahony, Hamel and Pflimlin, 2008](https://doi.org/10.1109/TAC.2008.923738). Its discrete gains, timing and guards are specific to this experiment. The benchmark is neither a visual-inertial odometry solver nor an implementation of Apple's tracking system.
