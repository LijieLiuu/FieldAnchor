# Predicting a turn from delayed poses

At a four-sample delay, switching from **Sustained** to **Adaptive** reduced angular RMS by **36.3%** on recorded poses and **38.2%** with added noise. At a point 81 mm from the origin the gains were **7.9%** and **5.1%**. These comparisons use Balanced at full input rate. Two-pose velocity beat every filter on the clean trial.

Six [TUM RGB-D](https://cvg.cit.tum.de/data/datasets/rgbd-dataset) optical camera trajectories drive a virtual phone. The poses and sample times were measured. Delivery, attachment, thinning and extra noise were simulated. Errors measure agreement with the optical reference. [Headset tracking and display latency need separate measurements](HARDWARE_VALIDATION_CHECKLIST.md#compare-the-three-rotation-models).

[What happens after a gap?](ROTATION_RETURNS.md) Two changes to Adaptive reduced mean return error on six more recordings. A reversal with a noisy return ruled out both changes. The native application keeps the existing estimator.

## Try it on a Mac

Run from the repository root with Xcode selected. [TUMTrajectory.swift](../../Tools/TUMTrajectory.swift) verifies byte counts and SHA-256 digests. The runner uses local files and requires a new directory for example takes.

```sh
(
  set -eu
  data=$(mktemp -d)
  base=https://webshare.cvg.cit.tum.de/g/rgbd/dataset/freiburg1
  for name in xyz rpy desk desk2 360 plant
  do
    curl -fLsS "$base/rgbd_dataset_freiburg1_$name-groundtruth.txt" -o "$data/fr1_$name.txt"
  done
  bash Tools/mocap.sh "$data" "$data/replays" --adaptive > "$data/results.csv"
  printf 'Open the JSON takes in %s/replays\n' "$data"
)
```

[Open FieldAnchor](../../README.md) and load `TUM-fr1-plant-lag4.json`. The plot starts on **Position error**. Open its menu, choose **Angle error** and turn off **Hold** to focus on the displayed pose. Keep **Balanced** selected.

1. Under **3D rotation**, choose **Adaptive** and wait for **Angle RMS**. Open the plot menu again and choose **Display** under **Jump to chart peak**. At **11.432499 s**, the visible error is 8.6°. The last delivery was only 9.999 ms ago, yet **Pose age** is 240 ms. A 200 ms gap in the optical log made a four-report delay much longer than usual.
2. Press **⌘G**, enter **11.582600** and choose **Go**, then **Close-up**. Pose age is back near 40 ms. Leave the playhead and camera fixed. Switching from **Adaptive** to **Sustained** reduces **Angle error** from **6.2° to 2.0°** and increases the whole-replay **Angle RMS** from **1.18° to 1.56°**. The first number is the error now. The second summarizes the replay.
3. **Why this time?** We scanned the delivery instants for the largest disadvantage of Adaptive versus Sustained on this example. It is a deliberately selected failure. The earlier chart peak falls between deliveries and uses an interpolated reference. The second comparison is at a recorded instant.

The [film](SHOWCASE.md) now shows the deliberately selected return at **11.582600 s**. To see how an individual observation changes the reconstruction, compare the [estimates at 11.462499 and 11.462500 s](POSE_TIMING.md#a-return-on-recorded-motion). For another control, try the middle event at **20.792300 s**. Both alternative models round to **0.5°** in the side panel there. The table shows the underlying measurements at higher precision. For a second example, open `TUM-fr1-desk-lag4.json` and enter **11.659800**. Choose **Angle error**, then **Center error** from the timeline menu.

| Balanced policy | Plant angle now | Plant angle RMS | Desk angle now | Desk center now |
| --- | ---: | ---: | ---: | ---: |
| Standard | 2.072° | 2.415° | 1.620° | 2.414 mm |
| Sustained | **0.458°** | 1.561° | **0.125°** | 3.777 mm |
| Adaptive | 0.482° | **1.183°** | 0.695° | 4.614 mm |

Sustained wins at this instant in `plant`. Adaptive wins over the replay. In `desk`, Standard has the smallest center error despite the largest angle error. At local offset `c`, position error is the sum of origin error and `(R_estimate − R_reference) c`. The two vectors can cancel.

The app labels these takes **Synthetic**. Its [90 Hz analysis](../Core/Tracking/ReplayAnalysis.swift) includes the first second, coasting estimates and interpolated references between reports. The experiment below scores only recorded instants from one second onward. No interpolated reference can establish what happened inside a gap.

## What changes?

[TrackingStabilizer.swift](../Core/Tracking/TrackingStabilizer.swift) applies these policies to phones and to boxes or keyboards with **Full 3D orientation** enabled. Upright tracking keeps its separate symmetry rule.

- **Standard** is the default. It smooths along the shortest quaternion arc, increasing response with angular speed and large innovations.
- **Sustained** adds evidence of slow, deliberate rotation. It compares the new correction axis with the previous body-local angular velocity, smooths their signed agreement and raises the response as agreement climbs from 0.7 to 0.9.
- **Adaptive** maintains a quiet orientation and a moving orientation with body rate. It scores both predictions **before** correcting them with an accepted pose. A 125 ms exponential average tracks squared angular errors. The moving estimate earns weight when its predictions are more accurate or the quiet estimate misses a large maneuver.

```text
prior     = moving × Exp(rate × Δt)
residual  = Log(inverse(prior) × measured)
advantage = quietError / max(0.00003, movingError)
weight    = max(smoothstep(3, 6, advantage), smoothstep(0.07, 0.15, quietAngle))
display   = slerp(correctedQuiet, correctedMoving, weight)
```

Angles are radians. At Balanced gains, the quiet time constant is 220 ms and the moving correction uses 18 ms. The residual also updates body rate. Adaptive uses the same weight to scale forecast rotation. Rate is bounded at 5 rad/s and forecast rotation at 0.1 rad. A motion reset reseeds both orientations. [Timing gates](DECISION_TIME.md) and the translation filter are shared.

The [take format](MEDIA.md#one-take-two-clocks) stores Standard in v1 or v2, Sustained in v3 and Adaptive in v4. Presets retain the rotation choice. Recording locks the controls. On [mocap.sh](../../Tools/mocap.sh), `--adaptive` must be last. It adds three methods to the CSV. All six replays open in Balanced Standard, v2. To generate a v4 phone example, use `bash Tools/demo.sh FieldAnchorAdaptive --adaptive` with a new destination.

## At a four-sample delay

Each method received **16,902** eligible queries per input condition at full rate. Average delay was 40.301 ms. Columns show pooled RMS of orientation and the point 81 mm along local +Y. Bold marks the lowest error per column. [Original ten methods](Measurements/mocap.csv) · [Three adaptive variants](Measurements/adaptive-mocap.csv)

| Method | Recorded, ° | Recorded, mm | Added noise, ° | Added noise, mm |
| --- | ---: | ---: | ---: | ---: |
| Hold | 1.999 | 16.079 | 2.048 | 16.456 |
| Two-pose velocity | **0.799** | **1.902** | 2.908 | 22.888 |
| Bounded velocity | 0.800 | 2.293 | 2.859 | 22.397 |
| Balanced Standard without lead | 2.960 | 16.556 | 2.973 | 16.655 |
| Balanced Standard | 2.090 | 4.209 | 2.119 | 5.501 |
| Balanced Sustained | 1.483 | 3.901 | 1.715 | 5.331 |
| Balanced Adaptive | 0.945 | 3.594 | **1.060** | 5.059 |
| Smooth Standard | 2.511 | 4.917 | 2.524 | 5.970 |
| Smooth Sustained | 1.643 | 4.433 | 1.862 | 5.647 |
| Smooth Adaptive | 1.048 | 4.106 | 1.115 | 5.327 |
| Responsive Standard | 1.683 | 3.795 | 1.723 | 5.236 |
| Responsive Sustained | 1.284 | 3.630 | 1.526 | 5.170 |
| Responsive Adaptive | 0.873 | 3.389 | 1.078 | **4.986** |

Short-interval differencing amplifies noise. Velocity's point RMS rises from 1.902 to 22.888 mm. Limiting the extrapolation leaves 22.397 mm. Long intervals also matter. Just 24 clean deliveries exceeded 80 ms and accounted for 45.6% of bounded velocity's squared point error. Removing those would lower RMS from 2.293 to 1.692 mm. The table retains them.

## Where it loses

Across all 192 Freiburg conditions, Balanced Adaptive improved angular RMS and angular p95 over Sustained in every condition. Point RMS improved in 184, while peak point error increased in 37. For noisy `xyz`, delay four, stride three and phase zero, the peak rose from 23.911 to 26.645 mm. The 192 settings reuse six trajectories.

The earlier Sustained study started with `xyz` and `desk`, checked `rpy` and `desk2`, then evaluated `360` and `plant` after freezing that candidate. In those last 64 conditions it beat Balanced Standard on angular and point RMS, yet peak point error rose in 31. All six recordings informed Adaptive development.

The [frozen pose model](https://github.com/LijieLiuu/FieldAnchor/commit/14a8b4bd677e44a84851bcb25cf6b34aca19af22) was then tested on six different [TUM VI room trajectories](FUSION_PROTOCOL.md). In the [nominal optical rows](Measurements/fusion.csv), a fixed 40 ms delay gave 91,734 paired queries. Adaptive reduced angular RMS from 1.809° to 1.249° relative to Sustained, but **point RMS increased from 11.451 to 11.670 mm**. The [separate fusion experiment](FUSION_RESULTS.md) evaluates an IMU mounted on the moving object.

## Returning after a gap

```sh
out=$(mktemp -d)
bash Tools/motion-stress.sh --returns > "$out/returns.csv"
bash Tools/motion-stress.sh 274001 --rotation-gaps > "$out/recovery.csv"
bash Tools/motion-stress.sh 71 --adaptive > "$out/dense.csv"
bash Tools/motion-stress.sh 71 --adaptive --attachment > "$out/points.csv"
```

**One false turn or a real pickup?** [MotionStress.swift](../../Tools/MotionStress.swift) runs `--returns` alone with Balanced Standard. After a miss, the first report is identical for a spike and a real turn. During temporary loss after a motion reset, the tracker defers a fast 3D rotation if it also moves the reference center by more than 50 mm. The angular threshold grows with elapsed time.

At 300 ms, 30 Hz and 180°, the [updated gate](Measurements/turn-returns.csv) deferred 244 of 256 rotation axes. Relative to the [earlier gate](Measurements/turn-returns-prior.csv) at `09288549f`, first-report spike RMS fell from 132.273 to 7.535 mm. For real turns, first-report RMS rose from zero to 132.058 mm and returned to zero on the second report. At 400 ms the angular threshold exceeds π and no axis was deferred. [Recovery tests](../../Tests/FieldAnchorTests/RecoveryGateTests.swift) cover both outcomes.

**Longer gaps and sparse motion.** The [rotation gap sweep](Measurements/adaptive-recovery.csv) compares Hold and all three Balanced policies. It runs with and without 400 ms of explicit loss every two seconds. With gaps, 890,065 of 891,000 display queries had all four estimates. On the 5 Hz carry with gaps, Adaptive had 107.665 mm point RMS versus 87.506 mm for Hold.

For the [six synthetic seed blocks](BENCHMARKS.md#reproduce), repeat the last two commands with `--turns` or `--adaptive` and retain the five `tilt*` motions. On `tiltTurn`, pooled angular RMS was 1.967° for Standard, [1.932° for Sustained](Measurements/turns-dense.csv) and [1.891° for Adaptive](Measurements/adaptive-dense.csv). Point RMS was 3.144, [3.114](Measurements/turns-attachment.csv) and [3.064 mm](Measurements/adaptive-attachment.csv). [Rotation tests](../../Tests/FieldAnchorTests/AdaptiveRotationTests.swift) cover quaternion sign changes, coordinate bases, resets and format compatibility.

## Rebuild the tracking evidence

[One script](../../Tools/verify-tracking.sh) reruns all 15 main pose, fusion, tail and outage tables in this checkout. It needs a Mac with Xcode, Python 3.9+ and two local folders. Set `FR1_DIR` to the six `fr1_*.txt` files [above](#try-it-on-a-mac) and `DATA_DIR` to the twelve unmodified [TUM VI CSVs](FUSION_RESULTS.md#reproduce-the-published-revision). Each loader checks the pinned content. The script never downloads data. Give it a **new** output directory.

```sh
run=$(mktemp -d)
bash Tools/verify-tracking.sh "$FR1_DIR" "$DATA_DIR" "$run/results"
# To compare the generated tables again without rerunning the simulations
python3 Tools/audit-results.py --compare-tracking "$run/results"
```

Append `--trace` to the `verify-tracking.sh` command to compare every nominal estimate with a second instance restricted to the samples available at that instant. See [Trace Inspector](FUSION_TRACE.md) for the stricter clock check, exact table comparisons and offline viewer.

On this M2 Pro with Apple Swift 6.4.4 and Python 3.9.6, the end-to-end run took 146.2 seconds. All 15 CSVs also matched the published files byte for byte. The audit compares numerical fields, identifiers and row sets, including failures and sparse cases. It checks **1,794 synthetic** and **9,872 measured-trajectory or inertial** summary rows. Many rows reuse observations and trajectories. They do not provide 11,666 independent trials. A different compiler or math library can change the least significant saved digits. Check the first discrepancy before comparing aggregate scores. The exact-field check covers the stated tables only. Runtime and graphics experiments have separate protocols.

## Reproduction details

- [TUMTrajectory.swift](../../Tools/TUMTrajectory.swift) parses [XYZ and XYZW](https://cvg.cit.tum.de/data/datasets/rgbd-dataset/file_formats) with integer microsecond timestamps. For `C = diag(1, −1, −1)`, use `p′ = C R₀ᵀ (p − p₀)` and `R′ = C R₀ᵀ R Cᵀ`. The first camera defines up independently of gravity.
- [MotionBenchmark.swift](../../Tools/MotionBenchmark.swift) adds independent Gaussian noise of 2 mm per position axis and 0.25° per body-local rotation-vector component. Seeds 271–276 correspond to the six files in download order. All methods reuse the same perturbations. The unperturbed poses supply both input and reference in the clean trial.
- Deliver sample `j` at `j + k` for delays of 0, 2, 4 or 8 recorded samples. Use every sample or every third sample with all three phases. Hold retains the latest delivery. Velocity extrapolates from the last two, with shortest-arc local rotation. Bounded velocity caps lead at 80 ms, distance at 45 mm and rotation at 0.1 rad.
- Six sequences × two inputs × four delays × four sampling choices give 192 conditions. Each of the 13 methods had 540,864 eligible, visible and paired queries. Temporary estimates count. Pool RMS with `sqrt(sum(paired × rms²) / sum(paired))`. Each p95 uses nearest rank within a row. Pooling all phases gives the thinner stream three times the weight.

The original study also checked 96 clean Hold conditions in double precision in the original world axes. RMS, p95 and peak differences stayed below 0.000254 mm and 0.000015°. That check covers the baseline only.

## Data credit

J. Sturm, N. Engelhard, F. Endres, W. Burgard and D. Cremers, *A Benchmark for the Evaluation of RGB-D SLAM Systems*, IROS 2012. [TUM RGB-D](https://cvg.cit.tum.de/data/datasets/rgbd-dataset), Freiburg 1 trajectories, [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). The examples rebase coordinates, assign a virtual phone and simulate delivery. Keep the generated `SOURCE.txt` with shared derivatives.
