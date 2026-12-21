# Experiments and tradeoffs

[Quick start](../../README.md) · [Release comparison](REVIEW.md) · [Estimator](README.md) · [Rotation after gaps](ROTATION_RETURNS.md) · [Media](MEDIA.md) · [Repeat encodes](ENCODE_REPEATABILITY.md) · [Device protocol](HARDWARE_VALIDATION_CHECKLIST.md)

A useful estimator should reduce jitter while preserving registration as reports arrive late. It also needs to fail predictably. On a synthetic moving target, stale input was often the largest source of error. During a long occlusion the biggest uncertainty was whether the target had stopped. Try **⌘2** and **⌘1** to see both cases.

These measurements use an Apple M2 Pro Mac, macOS 26.7.3, Xcode 27.3 and Swift 6.4.4. The tracking stress cases on this page are synthetic. A [separate optical motion study](MOTION.md) uses measured TUM trajectories and simulated delivery. The original [tracking and rendering tables](Measurements) below use `44ef3eb`. The first photo and studio comparisons use `b898d1a`. Labels such as “current” in those historical comparisons refer to the listed revision. The [engineering review](REVIEW.md) links the newer studies. The mesh study uses the shipped reference geometry and the tool at `d1fa164`. The movie and stress checks below also ran at `1e8e198`. Re-run for the exact revision and machine you care about. Physical registration, motion-to-photon latency, frame rate, power and comfort need [separate device measurements](HARDWARE_VALIDATION_CHECKLIST.md).

## Reproduce

For a short check, run `python3 Tools/audit-results.py` and `python3 Tools/audit-picture-time.py`. The [tracking reproduction](MOTION.md#rebuild-the-tracking-evidence) reads 18 pinned files and compares all 15 result tables. The [single-picture study](PICTURE_TIME.md#reproduce) encodes five stereo clips and checks optical decisions against the render log. It includes negative controls and a separate test of 6,720 generated masks. Those pixel and pose studies measure accuracy. The timing scripts below measure host costs.

Run from the repository root with a full Git history. The tracking and renderer comparisons compile the actual sources from `b50b556d32c99ab485a282a5cef1a252378887d3`. The studio comparison starts from `da1d4d5` and the matcher comparison starts from `a960b7f`. The remaining benchmarks work with the sources in this checkout. Use a Mac with Metal, HEIC and multiview video support for the complete suite.

```sh
out=$(mktemp -d)
echo "$out"
bash Tools/benchmark.sh > "$out/base.csv"
bash Tools/benchmark.sh --ablation > "$out/ablation.csv"
for seed in 71 517 9041 20021 34019 74131; do
    bash Tools/motion-stress.sh "$seed" > "$out/dense-$seed.csv"
    bash Tools/motion-stress.sh "$seed" --attachment > "$out/center-$seed.csv"
done
awk 'FNR == 1 && NR > 1 { next } { print }' "$out"/dense-{71,517,9041,20021,34019,74131}.csv > "$out/dense.csv"
awk 'FNR == 1 && NR > 1 { next } { print }' "$out"/center-{71,517,9041,20021,34019,74131}.csv > "$out/attachment-dense.csv"
bash Tools/motion-stress.sh 29 --sparse > "$out/sparse.csv"
bash Tools/motion-stress.sh 29 --sparse --attachment > "$out/attachment-sparse.csv"
bash Tools/renderer-benchmark.sh > "$out/renderer.csv"
xcrun swift -swift-version 6 -O Tools/ReferenceStudy.swift > "$out/reference.csv"
bash Tools/preview-benchmark.sh > "$out/preview-motion.csv"
bash Tools/preview-benchmark.sh --compare > "$out/preview-compare.csv"
bash Tools/retune-benchmark.sh > "$out/retune.csv"
bash Tools/recording-review.sh > "$out/recording-review.csv"
python3 Tools/audit-results.py
bash Tools/studio-benchmark.sh > "$out/studio.csv"
bash Tools/stereo-benchmark.sh > "$out/stereo.csv"
bash Tools/matcher-benchmark.sh > "$out/matcher.csv"
bash Tools/stereo-benchmark.sh --truth > "$out/truth.csv"
bash Tools/demo.sh "$out/demo" hiddenStop
bash Tools/verify.sh --stress
```

The CSVs are linked in the sections below. The demo also produces [Evaluation.csv](Measurements/evaluation.csv). Its ten scenarios × three presets are deterministic regression checks with expected behaviors. All 30 passed. They exercise scenarios the estimator was developed against. Use the larger trials below to test sensitivity. Extra blocks can be generated with `bash Tools/motion-stress.sh 174137` and the same command with `--sparse`.

## Delayed presentation

[TrackingBenchmark](../../Tools/TrackingBenchmark.swift) samples four paths at 30, 60 and 90 Hz. Reports arrive 12–20 ms late. Every nineteenth input is dropped. At a synthetic 90 Hz display clock the archived polling algorithm sees the latest available event, the current algorithm consumes every delivery once and Hold repeats the last report. The archived app itself slept about 33 ms between updates. This experiment fixes the presentation schedule to compare the algorithms. Scoring starts after one second.

**Position RMS in mm at 30 Hz input** · [All rates and P95](Measurements/base.csv)

| Motion | Hold | Archived | Balanced |
|---|---:|---:|---:|
| Stationary | 3.02 | 3.31 | 0.88 |
| Sweep | 8.39 | 4.78 | 4.54 |
| Walking | 15.78 | 9.44 | 5.83 |
| Abrupt reversal | 12.99 | 12.54 | 8.59 |

Balanced had the lowest RMS in all 12 delayed comparisons. In a separate **zero-delay** experiment the raw input won all nine moving comparisons. For example, with a 30 Hz orbit the raw RMS was 4.58 mm, the archived estimate 26.31 mm and Balanced 5.08 mm. At rest, Balanced reduced the same noise to 1.23 mm. A smoother trajectory can cost accuracy when the latest measurement is already fresh.

The base run also replays an unchanged timestamp for two seconds. The archived path treated it as a fresh report. Balanced reports two seconds since last sighting. After a prolonged gap and a real 120° turn the archived terminal heading error was 120° and the new one was 0°. These cases isolate stale-update and reacquisition behavior.

### Why bound the lead?

With a 300 mm/s trajectory and 500 ms without measurements, two possible endings are indistinguishable from observations alone. Absolute position errors in mm at the comparison instant, 30 Hz input, are shown below.

| Hidden action | Hold | Archived | Balanced |
|---|---:|---:|---:|
| Stops at the last observation | 0 | 150.20 | 24.00 |
| Continues for another 150 mm | 150 | 0.20 | 126.00 |

An unbounded forecast wins the second case. The default limits the first failure, fades the estimate and eventually hides it. The cost is visible when motion continues. A constant-speed prediction and a confidence policy are separate decisions.

### Is the gain alone responsible?

[Change only nominal β within each implementation](Measurements/ablation.csv). Units are position RMS in mm at 30 Hz. The adaptive implementation can change its effective bandwidth.

| Motion | Archived β 0.045 | Archived β 0.12 | Current β 0.045 | Current β 0.12 |
|---|---:|---:|---:|---:|
| Still, zero delay | 1.54 | 2.72 | 1.23 | 3.90 |
| Orbit, zero delay | 45.22 | 26.31 | 5.08 | 5.08 |
| Abrupt, delayed | 19.80 | 12.54 | 8.59 | 8.59 |

Lowering β alone made the archived orbit worse. The adaptive motion response preserved the orbit while the smaller nominal gain helped at rest. Independent builds reproduced all 534 non-timing rows from the base and gain sweeps.

## Irregular arrival and corruption

[MotionStress](../../Tools/MotionStress.swift) gives four methods the same arrival-ordered input. Hold uses the latest detected report with a newer observation timestamp. Two constant-velocity Kalman references share a [white acceleration model](https://filterpy.readthedocs.io/en/latest/_modules/filterpy/common/discretization.html), with and without an innovation gate. Both use q = 0.08 m²/s³, per-axis measurement variance (2 mm)², a 250 ms reset and lead caps of 80 ms and 45 mm. Their time and distance caps are hard limits. Balanced eases into its limit and uses motion evidence. The reach cases use a synthetic [minimum-jerk](https://pubmed.ncbi.nlm.nih.gov/4020415/) progression.

- [Dense](Measurements/dense.csv) covers 17 motions × 4 cadences (15, 30, 60, 90 Hz) × 72 seeds. Intervals vary by ±30%. Drop probability is 5%, extra delayed copies 2%, delivery lag 8–38 ms. Some paths have depth-heavy, correlated noise and full 3D rotation.
- [Sparse](Measurements/sparse.csv) uses 11 motions × 3 cadences (5, 8, 15 Hz) × 30 seeds with ±15% jitter, 4% drops, 2 mm X-axis noise and 8–38 ms lag. It stresses real motion beyond the base jump gate, isolated impulses, paired false reports and a 90 mm echo-like offset injected into a fresh observation during a pause.

Score at 90 Hz for 8 or 11 seconds after one second of warm-up. All four share the times at which Balanced has a pose, including temporary loss. This mask can exclude hard intervals. Dense scored 3,525,120 samples, 43,931 temporary, none missing. Sparse scored 980,020 samples, 34,446 temporary and 80 missing. The 299,203 ignored stale or reordered dense packets include warm-up.

**Pooled RMS at the anchor origin in mm**

| Workload | Hold | Gated Kalman | Plain Kalman | Balanced |
|---|---:|---:|---:|---:|
| Dense | 19.732 | 15.599 | 15.276 | 12.944 |
| Dense, no injected spikes | 19.844 | 16.081 | 14.479 | 13.655 |
| Sparse | 41.029 | 51.683 | 36.664 | 34.350 |
| Sparse, no injected corruption | 42.513 | 57.513 | **29.688** | 30.786 |
| New noise, dense starting at 174137 | 19.588 | 15.272 | 15.171 | 12.782 |
| New noise, sparse starting at 174137 | 40.366 | 50.315 | 35.929 | 34.214 |

Pool CSV rows as `sqrt(sum(scored × rms²) / sum(scored))`. Per-row P95 uses nearest rank. Do not average percentiles. The dense exclusion removes `impulses`, `tiltSpike` and `lateralSpike`. Sparse excludes `impulses`, `pairedClutter`, `pairedRamp` and `pauseEcho`. The new blocks change the noise seeds, keeping the same motions. Neighboring frames and motions within seeds are correlated. Counts describe these trials and do not indicate statistical independence.

**Where it loses.** Against Hold, gated and plain Kalman, Balanced won 67, 57 and 56 of 68 dense motion/rate combinations. Sparse wins were 30, 23 and only 15 of 33. At 15 Hz on `fastPickup` Balanced measured 39.19 mm versus 37.59 for Hold. At 5 Hz on `pauseEcho` it measured 79.40 mm versus 58.29 for Hold. A plausible return after a pause and a delayed echo can look identical. The gated Kalman reference can also reject legitimate starts for too long.

**Rotation and attachment.** Dense angular RMS fell from 11.167° held to 2.583° displayed. Two spike cases accounted for 89.84% of held angular squared error. Excluding deliberate spikes gives 3.919° versus 2.842°. Sparse rotation changed from 4.642° to 4.213°, with only two rotating paths. Measuring only the origin can hide a misregistered attachment. Use **⌘3** for the effect on an offset center.

### Where is the field center?

A correct anchor position can still put an overlay in the wrong place. The `--attachment` experiment evaluates `translation + rotation × local center` for each estimator at exactly the same instants. The local center is 60 mm along +Y for the synthetic box and 81 mm along +Y for the synthetic phone. The five dense tilt motions use the phone geometry from `Phone lift`. The other trials use the box. Yaw alone cannot move a point on the +Y axis. Tilt can.

**RMS / maximum center error in mm** · [Dense trials](Measurements/attachment-dense.csv) · [Sparse trials](Measurements/attachment-sparse.csv)

| Samples | Hold | Balanced | Smooth | Responsive |
|---|---:|---:|---:|---:|
| Dense, 3,525,051 | 20.612 / 263.090 | 13.004 / 273.001 | 13.730 / 273.501 | **12.602** / 272.406 |
| Phone subset, 1,036,800 | 14.267 / 174.068 | **5.792** / 242.866 | 5.978 / 243.294 | 5.868 / 239.318 |
| Sparse, 978,254 | 40.529 / 273.014 | 33.892 / 299.224 | 34.797 / 290.451 | **33.447** / 308.087 |

Only shared visible instants count. A preset contributes when tracked or temporarily lost. `union` counts instants visible to at least one preset, `paired` requires all three, and `total` includes periods when all have lost the object. Hold retains the last detected pose and has no say in the mask. Responsive was absent at 69 of the 3,525,120 dense instants and 1,846 of the 980,100 sparse ones. Each excluded instant dropped out for every method. This accounts for the different sample counts from the origin experiment. Pool row RMS with `paired` as weight. Take the maximum of the peak columns. Row P95 values describe their own motion, rate and seed block.

Responsive had the best pooled RMS, but the largest sparse error (308.087 mm on a 5 Hz reversal). All three presets had a larger worst error than Hold in each group. On the phone subset the worst moments occurred during a 15 Hz carry. The independent check transformed each center using the second column of a rotation matrix instead of a quaternion action. It matched all 5,292 rounded metrics across 441 rows. This tests the synthetic attachment calculation. A headset still needs a separate physical reference.

### Exploratory checks during development

These were separate local experiments. They use different paths, scoring points or parameters from the checked-in CSVs.

- Varying Kalman q over 0.008, 0.02, 0.08, 0.32, 0.8 and 3.2 on the extra noise block gave best plain scores of 15.17 and 35.87 mm. With only clean translating motions at q = 0.8, plain Kalman won both groups, 16.29 vs 16.72 and 30.28 vs 32.44 mm. Choosing a different motion distribution changes the decision.
- A separate set of 13,824 jittered 3D phone traces measured **center** registration across 4,658,442 shared instants. Refining sparse reversals and threshold handling (`f3ee1b6` through `7759379`) moved RMS from 37.71 to 37.22 mm versus 38.02 for Hold. On 11,200 more severe traces with 7% drops, up to 98 ms base delay, spikes and ballistic motion, it moved from 60.46 to 59.92 mm. **Hold won at 56.83 mm.** The new direction allowance can mistake a stale report for a return. Widening acquisition further admitted too many spurious starts.
- No model was trained on hardware captures. Device validation should stratify results by actual update cadence, noise, target and action before changing the defaults.

### When to distrust a better average

We tried retaining a second trajectory for one report after a position correction of at least 50 mm. If the next point fell within 50 mm of the old constant-velocity path, the filter could resume that path. Sparse RMS fell from 34.350 to 32.897 mm and from 34.214 to 32.473 mm on a second noise block. All of the improvement came from `pauseEcho`.

Two histories explain the same measurements. Either the object continued and the first report was stale, or it really stopped and the next report falsely extended its old trajectory. We tested both explanations in a separate simulation with 3,200 trials each, random 3D directions, 0.12–1.8 m/s, 4.5–60 Hz with ±22% cadence jitter and 8–45 ms delivery delay. We scored at 90 Hz from the second delivery up to the fourth, capped at 45 samples per trial.

| Translation RMS (mm) | Balanced | Resume old path | With speed and step limits |
| --- | ---: | ---: | ---: |
| Continued motion, stale first report (61,969 samples) | 346.59 | 165.50 | 344.54 |
| Real stop, false second report (62,390 samples) | 48.90 | 335.60 | 58.10 |

The last variant required speed ≤0.55 m/s and a step ≤min(0.20 m, 2.5 m/s × Δt). It still produced a 200 mm excursion after a real stop from 0.45 m/s at 5 Hz. We kept the original rejection rule and added `falseContinuationAfterAStopIsNotEvidenceOfMotion` for three speeds. The remaining cost is slow recovery when the first report really was stale. These deliberately ambiguous trials test a failure mode. Their frequency in real tracking is unknown.

### Slow turns on captured trajectories

[Six camera trajectories](MOTION.md) test the same estimator with measured positions and rotations. For Balanced with every observation delayed four recorded samples, the Sustained turn policy reduced angular RMS from 2.090° to 1.483°. On the same motion, two-sample velocity alone achieved 0.799°. With added noise, those values became 2.119°, 1.715° and 2.908°. The [per-condition CSV](Measurements/mocap.csv) also reports tails, the attached point and coverage.

The newer [Adaptive experiment](MOTION.md) measured **0.945°** and **1.060°** respectively at the same cadence and delay. Use [the recorded conditions](Measurements/adaptive-mocap.csv) to check worst cases, leverage and sparse updates. [Sensor fusion](FUSION_RESULTS.md) uses a different dataset and a body IMU. Comparing RMS directly between those studies would mix a new sensor with a change of reference, motion and delay.

## How much of a shift came from input?

[Pose and frame experiments](POSE_TIMING.md) test the counterfactual directly. What would the same predictor do at the same cursor if no more observations had arrived since frame start? The chronological replay and checkpoint reader matched at 123,444 sampled ticks. On six optical trajectories under Adaptive rotation, 204 of the 4,798 end-of-picture comparisons with both displacements ≥1 mm had a negative dot product. In 44 cases the net shift was shorter than both contributions. [Signed evidence for a single correction](Measurements/motion-inputs.csv) uses separate, controlled synthetic motion. Neither experiment is a registration benchmark against physical ground truth.

## What should occlude the field?

An axis-aligned box in object space is inexpensive but hides pixels outside the actual silhouette. [ReferenceStudy.swift](../../Tools/ReferenceStudy.swift) projects the three shipped meshes and two box sizes into 50 pinhole views per object. Cameras lie on a Fibonacci sphere at three times the longest side, aimed at the bounding center. The rasterizer uses two-sided triangles, inverse depth interpolation, one sample per pixel, 1,024 × 1,024 images and a focal length of 2,252.8 px. The [pooled results](Measurements/reference.csv) count excess as a share of box pixels and misses as a share of mesh pixels. Depth is mean absolute axial error at shared pixels in mm.

| Reference | Triangles | Box excess | Depth | 97% box excess | 97% box missed | 97% depth |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Box | 25,000 | 10.52% | 5.66 | 5.04% | 0.28% | 3.20 |
| Keyboard | 66,965 | 5.79% | 3.13 | 2.56% | 2.77% | 3.02 |
| Phone | 221,236 | 8.83% | 3.15 | 5.12% | 2.19% | 3.26 |

The full boxes missed no mesh pixels here. Shrinking each dimension by 3% reduced overcoverage but introduced holes and slightly worsened phone depth. The live option therefore loads the trained mesh on demand. These comparisons take the supplied geometry as the reference. They do not establish alignment with a real object, power cost or performance on Apple Vision Pro. [Device checks](HARDWARE_VALIDATION_CHECKLIST.md#depth-and-inspection) cover those questions.

## How much work runs on the Mac?

The filter costs more per observation. Median time over twelve batches of 10,000 samples at 60 Hz after warm-up was **227 ns archived vs 430 ns current**. The loop consumes translation and yaw in a checksum and excludes generation. A rerun measured 264 and 519 ns. The relative change is more informative than the last nanosecond.

[RealityKit updates](Measurements/renderer.csv) use the same replay states and particle USDZ in unattached hierarchies. The table reports median elapsed μs per update over seven batches of 14,400. It excludes app rendering, GPU work and filter sampling. The current renderer reuses geometry, throttles trails to 30 Hz and hides stale content sooner. Default visuals differ.

| Workload | Archived | Current |
|---|---:|---:|
| Orbit, matched controls | 4.739 | 0.523 |
| Occlusion | 4.654 | 0.369 |
| With trails | 12.012 | 2.505 |
| Same paused pose | 4.692 | 0.166 |
| Each version's defaults | 4.794 | 0.664 |

[Core Graphics preview](Measurements/preview.csv) alternates direct and cached drawing with a fixed camera. All 480 direct and cached bitmap pairs matched byte for byte. These were 240 Device RGB window pairs and 240 sRGB eye pairs, all with diagnostic overlays. At 1632 × 1032 the median fell from **14.85 to 5.71 ms** and P95 from 15.45 to 6.41 ms. At 1280 × 720 the left and right medians fell from 9.19 and 8.95 to 4.06 and 3.94 ms. Camera changes invalidate the cache. Wall time includes the context flush. A synthetic workload dominated by concurrent ellipse fills exposed color contamination in 399 of 7,800 images. Synchronizing path and particle drawing brought this to zero in the repeated check. In full frames the issue was intermittent (2 of 7,200 pairs across 100 earlier cold launches). The lock only coordinates FieldAnchor draws.

### Does a faded label have the same color under load?

[Probe color under contention](PROBE_COLOR.md) isolates a small change at the edge of a disappearing field. A separate context drawing dots or strokes could change the ink inside a single letter. The study includes a negative control, the added drawing cost, a pixel map and the serial comparison after the fix. A camera sweep alone missed it.

### Responsiveness during edits

The newer experiments measure different costs. Each uses optimized code on the same Mac. A detached task targets a deadline 1 ms after scheduling and returns to the main actor. Reported lateness includes task startup, wake-up scheduling and executor contention. Its minimum is zero. It measures responsiveness under this load. It cannot measure motion-to-photon latency.

| Workload | Original | Revised | Scope |
|---|---:|---:|---|
| One preset change | 7.395 ms | 7.438 ms | Median completion, 8,192 synthetic phone events with truth, automatic framing |
| Same change, deadline probe | 6.402 ms | 1.057 ms | Median lateness |
| 16 edits in one actor turn | 118.156 ms | 7.483 ms | Median through final result, same fixture |
| Review full recording | 6.682 ms | 6.747 ms | P95 through installation, 8,192 events over 60 s |
| Same review, deadline probe | 5.692 ms | 1.061 ms | P95 lateness, idle 1.068 ms |
| Review two events over 34 ms | 15.8 µs | 51.2 µs | Median completion, overhead dominates |

[Retuning](Measurements/retune.csv) compares synchronous and queued paths in the same process over 40 trials per case. The first row's request took a median 1.73 µs. The span between the parameter and pending-state observation callbacks was 4.58 µs. That interval covers publication within the model and excludes the subsequent UI redraw. The first return from a live edit to a hidden, differently tuned file still rebuilds synchronously. The median was 7.344 ms and P95 was 7.414 ms on the same fixture. Preparing that hidden take during live tracking would spend work even when the user never returns. The previous replay remains coherent until its replacement is ready. One pending selection replaces obsolete requests. A new take cancels that work. [Recording review](Measurements/recording-review.csv) uses the same principle to move preparation off the main actor. The [separate historical install study](Measurements/install-compare.csv) compared preparation and installation under different conditions. Its variant labels lack commit IDs. Do not add these medians. Large analysis timelines divide into at most four ordered slices with at least 2,048 ticks per worker before merging.

**Keep the workload fixed.** The review benchmark used to start a synthetic recording at a random fraction of a host microsecond. Merely varying this fraction changed how many event times coincided with the display grid. A 301-event take produced 1,201, 1,221 or 1,301 waveform points in a 120-phase check. The [fixture](../../Tools/RecordingReviewBenchmark.swift) now rounds the start and each elapsed offset before delivery. It independently checks each arrival, the 17 ms simulated lag and the expected 6, 1,201, 5,402 and 21,781 waveform points before measuring. It does not alter the live clock.

**Moving the camera.** A grid bitmap is worth generating only if the projection will be used again. Reuse the static backdrop while the camera changes, then cache the grid after the projection stabilizes. Limit a layer to 16 MiB. The [paired comparison](Measurements/preview-compare.csv) alternated order over 120 frames in each of nine cases. All 1,080 pairs of 32-bit bitmaps agreed byte for byte. The `--compare` mode uses the painter at `8a7893c` and the checkout’s painter in one process with identical frame data. The stored comparison used the revised cache at `dfef23d`. A fresh run measured 15.70 → 7.64 ms for orbit and 5.99 → 6.00 ms for fixed. The figures include a Core Graphics flush. The old path already cached fixed views.

| Camera at 1,632 × 1,032 | Median old → new (ms) | P95 old → new (ms) |
|---|---:|---:|
| Orbit | 15.67 → 7.50 | 17.45 → 8.92 |
| Zoom | 16.39 → 8.47 | 18.73 → 10.75 |
| Move every fourth frame | 7.17 → 7.07 | 16.82 → 7.93 |
| Fixed | 5.98 → 6.01 | 6.75 → 6.66 |

In its default mode the [preview tool](../../Tools/PreviewBenchmark.swift) compares 960 direct and cached bitmap pairs. Its [measurements](Measurements/preview-motion.csv) answer a different question. A separate, one-off [offscreen SwiftUI window check](Measurements/preview-window.csv) enabled or disabled the color-profile-aware backdrop in the same build. Each width used 48 pairs after four warm-ups. At 1,190 × 870 points, seeking, layout and display took 44.02 → 44.49 ms median. Including `NSHostingView.cacheDisplay` gave 122.03 → 113.12 ms. The peak change per bitmap byte was two levels. Treat this as an integration check. It does not establish interactive FPS.

[Mask lifecycle](OCCLUSION.md), [streaming decode](STEREO_LAB.md), [spatial photo review](PHOTO_COST.md) and [reference geometry](REFERENCE_GEOMETRY.md) report workload-specific CPU and memory findings. The [release checks](REVIEW.md#release-checks) exercise the whole export path.

### Filter changes and random access

[StudioBenchmark.swift](../../Tools/StudioBenchmark.swift) compares the paused app model at `da1d4d5` with the revised model. Changing the lead or step cap reuses immutable motion checkpoints. Filter changes now refit an untouched camera while respecting manual zoom. A prepared installation includes framing but excludes decoding and analysis. With the camera on automatic, [the following measurements](Measurements/studio.csv) are in milliseconds, before → after.

| Input | Horizon | Step cap | Full preset | Prepared install |
| --- | ---: | ---: | ---: | ---: |
| Hidden stop from file, 241 events | 0.434 → 0.357 | 0.404 → 0.337 | 0.403 → 0.413 | 0.053 → 0.038 |
| Smooth box | 10.355 → 5.328 | 10.360 → 5.449 | 10.361 → 8.742 | 1.018 → 0.687 |
| Generated phone without reference | 7.575 → 3.586 | 7.647 → 3.679 | 7.644 → 7.124 | 0.948 → 0.712 |
| Synthetic phone with reference | 11.404 → 5.960 | 11.439 → 6.081 | 11.430 → 9.495 | 1.212 → 0.916 |

The last three fixtures contain 8,192 events over 60 s. The first follows the [stress generator](../../Tools/MakeDemo.swift), the second adds a fixed 17 ms delay and the last has delivery jitter and full 3D motion. Two optimized binaries ran in alternating order, original then revised, revised then original. Each cell averages two medians of 31 operations after three warmups, with the simulator closed. All 36 operation and camera combinations matched checksums over four passes. The harness separately checks framing and selected poses. Results exclude SwiftUI drawing, movie decoding, ARKit and display latency.

A first implementation copied and reconfigured every checkpoint, adding about 0.2 ms and 4,980,736 bytes of payload per full array. Sharing the array avoids this cost. In a separate parity check, 117 chained retunes matched reconstruction from scratch at 969,876 sampled states. The revised random seek medians averaged below 0.7 μs per jump in 512-jump batches. A full preset still rebuilds the motion history. With automatic refitting, the two revised synthetic phone runs measured P95 of 9.698 and 9.700 ms. These model timings leave little headroom for drawing in an 11.1 ms interval. The short example's preset edit became slightly slower. [Retune tests](../../Tests/FieldAnchorTests/ReplayTests.swift) cover exact event boundaries, intermediate poses, framing and preservation of the original snapshot.

### Why four groups?

An [intermediate build](https://github.com/LijieLiuu/FieldAnchor/blob/e29fd582184f6391c0277f50fa056978c1f15dc0/BoxFieldLab/Docs/Measurements/studio.csv) sped up display edits, but auto-framing added about 2% to a full synthetic phone preset edit. Profiling identified repeated independent statistics over the same immutable samples. Each statistic sorts values before accumulating. Keeping the existing summation order preserves its floating-point behavior.

In a separate comparison of the same model with sequential, four-group and eleven-way statistics, we ran the three optimized binaries in both orders after warmup. The full synthetic phone edit took 11.866, 9.466 and 9.370 ms respectively. Over the complete benchmark process, user plus system CPU time increased by 2.4% with four groups and 6.7% with eleven. We chose four. Headset power requires separate measurements. Below 2,048 display samples the statistics run inline. A short take with many events can still have enough merged timeline ticks to parallelize sampling. No extra work is scheduled during live tracking.

Across 540 generated reports the four-group variant reproduced all summary, waveform and marker comparisons from the sequential implementation, covering 628,036 grid points and 1,068,368 waveform points. The [cutoff test](../../Tests/FieldAnchorTests/AnalysisConcurrencyTests.swift) independently calculates all 11 distributions for 2,047, 2,048 and 2,049 samples. A separate ThreadSanitizer run of 88 concurrent analyses reported no race in that workload.

### Checking profiler visibility

An optimized offscreen Mac run with synthetic takes and a reopened movie produced no app signposts using the default Time Profiler and os_signpost options. With [dynamic tracing enabled](HARDWARE_VALIDATION_CHECKLIST.md#find-the-work-in-instruments), the same sequence yielded 31 canvas draws, five player seeks and one retune with 37 distinct matching begin/end pairs. This checks instrumentation only. It does not measure physical presentation latency.

## Stereo correspondence

[The matching benchmark](../../Tools/MatcherBenchmark.swift) compiles the scalar implementation from `a960b7f` and the current matcher into one optimized binary. It encodes each synthetic HEIC once, warms both implementations, then runs six ABBA blocks for twelve samples per method. It checks ordered coordinates of both accepted and rejected patches outside the timed region. `matchCoverage` includes conversion to grayscale. `analyze` also checks and decodes the original HEIC. These are elapsed CPU-side measurements on a Mac.

[First optimization at `0584e8f`](Measurements/matcher-simd.csv) · The 11 × 11 patch uses two overlapping eight-byte reads per row and masks the repeated columns. Summing the center rows first can rule out an offset before evaluating all 121 absolute differences. All differences combined fit in 16 bits. Rolling column sums reuse two thirds of each Sobel stencil. A tile is skipped only when its intensity range bounds every possible corner response below the threshold.

| Input | Scalar median, ms | SIMD median, ms |
|---|---:|---:|
| Hidden stop at 1.625 s, matching | 11.38 | 1.44 |
| Same HEIC, complete analysis | 45.44 | 35.51 |
| 1920 × 1080 shifted texture, 1,025 matches | 92.44 | 9.12 |
| 1920 × 1080 exhaustive ties, 1,025 rejections | 179.63 | 15.10 |

The six field scenes produced 95 matches from 171 candidates. Ordered matches and rejections also agreed on 2,000 generated pairs (183,311 candidates). A separate AddressSanitizer comparison covered 435 pairs from 64 × 32 through 1920 × 1080. [Kernel tests](../../Tests/FieldAnchorTests/StereoKernelTests.swift) exercise the strict corner threshold, unaligned reads, odd widths and partial tiles.

### Known correspondences

[The two-plane experiment](../../Tools/StereoTruth.swift) renders two fronto-parallel textured layers at horizontal disparities 3 and 6 px at 320 px wide, scaling by width through 1920. With a 12 mm baseline and 54° horizontal field of view these represent about 1.256 m and 0.628 m. Left pixels are projected into the other eye and checked against the foreground mask. Both wrong matches and missing matches count. A separate calculation checks the numerical depth against the known plane. An occluded point has a known distance in the left eye and no valid right counterpart. See also [Middlebury’s stereo evaluation](https://vision.middlebury.edu/stereo/eval3/) for the distinction between visible and occluded regions.

The [initial run](Measurements/truth-calibration.csv) used three texture seeds at each of four widths. With distinct texture 11,189 of 11,567 candidates matched exactly. With a 13-pixel repetition only two patches matched. Moving the right image up three source pixels preserved all 11,189 matches but disabled depth labels. At four pixels none matched. Within each seed and resolution the distinct, noisy and vertical trials assert identical left-eye candidates.

A deliberate failure case makes the far-plane texture repeat every far-disparity pixels. Each repetition gets four gray levels brighter until the pattern cycles. Adding four levels to the right eye makes the adjacent copy look correct. A far point can acquire exactly the expected near disparity, passing both reciprocal matching and the calibrated depth envelope. Of 7,600 depth labels, 6,310 gave the wrong distance. This is an adversarial input designed to reveal ambiguity, not an estimate of its prevalence.

### When to withhold a depth

A mutual match is evidence about the images. A depth label adds a geometric interpretation. The app now checks for a similar detail in either eye before displaying that interpretation or its rounding range. It preserves both matched coordinates. [Hirschmüller and Scharstein](https://www.cs.middlebury.edu/~schar/papers/evalcosts-pami08.pdf) discuss the sensitivity of matching costs to radiometric changes.

For each direction, fit the source patch as a positive or zero gain times the target plus an offset. Compare the sum of squared errors with other patches in the same image and the opposite image. Use the original horizontal range and all three rows eligible for a depth label. Withhold depth when a rival costs at most two additional squared gray levels per pixel. This is an empirical margin. Even a label that survives the check can be wrong.

[Results on 180 generated pairs](Measurements/truth-depth.csv) compare the old and new label rules on the **same raw matches**. Each row below sums four resolutions. Correct here means that the numerical distance agrees with the known plane to within 1 µm. The CSV separately flags incorrect coordinates and occlusion, since a wrong correspondence can predict the right distance by chance.

| Texture and exposure | Correct before | Correct retained | Wrong before | Wrong retained |
|---|---:|---:|---:|---:|
| Distinct | 11,189 | 11,189 | 0 | 0 |
| Distinct, right noise up to 12 levels | 11,132 | 11,132 | 0 | 0 |
| 13 px repeats | 2 | 2 | 0 | 0 |
| Same-row repeats, brightness offset | 1,290 | 1,290 | 6,310 | 135 |
| Diagonal repeats, brightness offset | 1,299 | 1,299 | 7,273 | 20 |
| Staggered repeats, additive offset | 2,991 | 2,966 | 1,002 | 0 |
| Staggered repeats, contrast change | 1,392 | 1,385 | 5,404 | 0 |
| Same contrast test, both eyes noisy | 1,419 | 1,413 | 5,431 | 0 |
| Nonrepeating, brighter right eye | 11,004 | 11,004 | 0 | 0 |
| Uneven far-plane lighting, mixed exposures | 14,609 | 14,502 | 2,546 | 189 |

The two vertical controls produce no depth labels. The mixed-exposure set uses 12 additional texture seeds per resolution. Each gain (0.91, 0.97, 1.03 or 1.09) and noise limit (1, 3 or 5 levels) combination gets one seed. Texture also changes across those cells. The inputs stress particular failure modes and were used in development. Their frequencies have no population interpretation.

Three exploratory runs informed this choice. Checking only the selected row missed all 7,273 diagonal errors. Allowing a change in brightness alone left most contrast errors intact. With both eyes noisy, increasing the mean squared error margin from 0 to 1 to 2 left 415, 2 and 0 wrong labels. All three retained 1,413 correct labels. The same sweep hid 24, 25 and 25 labels in the [219 decoded HEIC pairs](Measurements/stereo-depth.csv). The 4,071 matches and 1,811 rejections were unchanged. Of 3,975 previously displayed depths, 3,950 remain. No ground truth is assumed for the rendered overlays.

**Cost.** The residual of any partial fit is a lower bound on the full cost. Three points suffice to reject many alternatives before scanning rows. A high and low source value plus a corner reduced the dense texture median from 22.73 to 16.93 ms in a separate 12-trial comparison with a fixed triplet. A four-point fit used more time on dense texture. [Final paired measurements](Measurements/matcher-depth.csv) include the ambiguity checks and use the original scalar method as the baseline. The matcher benchmark verifies ordered coordinates and rejections. The plane benchmark checks the separate depth decisions.

| Input | Scalar median, ms | SIMD plus depth checks, ms |
|---|---:|---:|
| Hidden stop at 1.625 s, matching | 11.35 | 2.66 |
| Same HEIC, complete analysis | 46.11 | 37.61 |
| 1920 × 1080 shifted texture | 96.59 | 16.85 |
| 1920 × 1080 exhaustive ties | 175.70 | 15.01 |

### Photographed stereo scenes

The [Middlebury 2001 stereo data](https://vision.middlebury.edu/stereo/data/scenes2001/) by Daniel Scharstein, Padma Ugbabe and Rick Szeliski provide independent disparity maps. See D. Scharstein and R. Szeliski, [A Taxonomy and Evaluation of Dense Two-Frame Stereo Correspondence Algorithms](https://vision.middlebury.edu/stereo/taxonomy-IJCV.pdf), IJCV 47, 2002. The [local runner](../../Tools/Middlebury.swift) reads two unmodified native-resolution pairs. No dataset files ship with the repository.

```sh
scenes=$(mktemp -d)
base=https://vision.middlebury.edu/stereo/data/scenes2001/data
for scene in sawtooth venus; do
    mkdir "$scenes/$scene"
    for f in im2.ppm im6.ppm disp2.pgm disp6.pgm; do
        curl -fLsS "$base/$scene/$f" -o "$scenes/$scene/$f"
    done
done
bash Tools/middlebury.sh "$scenes"
```

The runner verifies SHA-256 and exact file sizes, uses image 2 as left and 6 as right, and divides disparity bytes by eight. [Measured horizontal shifts](Measurements/middlebury.csv) are in pixels. The app's camera-independent checks retained all accepted pairs. No FieldAnchor calibration or depth conversion is applied.

| Scene | Accepted / tested | Mean absolute error | P95 | Worst | Errors over 1 px |
|---|---:|---:|---:|---:|---:|
| Sawtooth | 82 / 126 | 0.314 | 0.500 | 7.000 | 2 |
| Venus | 94 / 125 | 0.211 | 0.375 | 0.625 | 0 |

The headline includes points beyond the 17 px search range. The CSV separates those first. For the remainder it projects the ground truth into the right map and checks both bracketing samples. Agreement within 1 px suggests visibility. Two samples more than 1 px nearer suggest occlusion. Mixed results remain uncertain. This is a consistency proxy. These sparse results cannot be compared directly with a dense leaderboard.

Both gross errors occurred where a textured foreground crossed an 11 × 11 patch centered on the background. At zero-based (178, 131) the shift was 10 px versus 7.375 px. At (277, 173) it was 11 px versus 4 px. Both had zero vertical shift. A 5 × 5 search recovered the first horizontal shift to within one pixel and still missed the second. The inspector exposes the source crops so the viewer can see such boundaries.

## Decoded media

[Spatial photos](Measurements/stereo.csv) cover the ten takes at fixed instants, cues and fades, at widths 320, 640 and 1920. Of 231 requests, nine had no visible pose and three fell below the still-only opacity threshold. Of 219 encoded pairs, 197 produced matches. The remaining 22 were fading. Twenty-one had no qualifying texture and one had candidates but no accepted match. The [coverage check](MEDIA.md#what-the-orange-rings-measure) kept **4,071 of 5,882 attempted patches**. There were no nonpositive shifts. **3,975 of 4,071 matches** had absolute vertical residual at most one pixel. All 96 larger residuals occurred at 1920 wide, where 1,722 of 1,818 were within one pixel. The ±3 px search band spans different angles at different resolutions. Near the center, its half-width shrinks from 0.55° at 320 px to 0.091° at 1920 px. The one-pixel threshold also gets stricter in angle. The pixel counts alone cannot establish which resolution is better rectified. The maximum analytic center reprojection residual was under 0.000085 px. This checks the virtual camera math. It says nothing about match correctness on repeated lines.

At 1920 × 1080 the 73 encodes averaged 640,944 bytes. Median encoding and inspection times were 86.77 and 48.80 ms. Pool squared error across decoded left and right sRGB luma values before taking the logarithm. PSNR was 53.69 dB overall and 47.83 dB on pixels with source luma ≥ 128. Reporting the bright subset limits the influence of the dark background.

At 4.216666 s in Hidden stop the floating-point estimate still had positive opacity. Both 1920 × 1080 eye buffers were already identical to the empty scene at 4.216667 s. At 4.183333 s a full-strength stroke could still contribute 0.504 of one 8-bit level. Varying opacity showed why counting changed pixels after lossy encoding can mislead. At approximately 1/1,024 opacity, 9,861 left-eye pixels changed before encoding and 98,891 after decoding against the corresponding empty background. The still threshold is a display policy. It cannot guarantee a useful match or that a viewer can see a faint feature.

Several exploratory comparisons informed the defaults. The raw results for these comparisons are outside the published CSV set.

- A 25 × 25 matcher reduced some vertical errors but returned 302 fewer accepted matches and more than doubled the measured matching time (12.2 to 28.3 ms). Keeping 11 × 11 patches plus independent checks preserves detail while withholding implausible depths. On 212,050 raw-render matches, the scene envelope suppressed 17 additional depth labels. A plausible number can still be wrong.
- A 40-shot HEIC quality sweep at 0.90, 0.95, 0.97 and 1.00 averaged about 305, 651, 763 and 1,722 kB with luma PSNR 52.04, 53.57, 54.11 and 56.34 dB. The chosen value is 0.95.
- Labeling the source sRGB and requesting BT.709 reduced mean sampled color difference (ΔE76) from about 3.45 to 1.12 on H.264 and from about 3.45 to 1.05 and 1.06 on left and right MV-HEVC views in a 47-pair study. Color tags are checked separately from decoded pixels.
- A pixel-stamped movie sweep recovered both the intended image number and eye for all 2,050 pairs across four clips. A separate integer oracle covered 305,320 end-time and boundary cases. Reusing a Core Image context reduced the mean of three warm inspection medians from 46.55 to 32.65 ms at 1280 × 720. The app checks both eye tags and authored time for every requested pair.
- Async writer stalls appeared during repeated concurrent encodes. Under an eight-second test deadline, one of five initial four-writer batches finished. The cancellable immediate-append loop finished 20 of 20 batches without dropping a frame. Runs stopped early after repeated stalls in the original path. These counts describe a reproducer. The stopping rule precludes inferring a failure probability.

See the [media implementation guide](MEDIA.md) for the stereo geometry, clock mapping and cancellation limits.

## End-to-end checks

`bash Tools/verify.sh --stress` produced 60 seconds at 1280 × 720, 8,192 pose events, 1,800 decoded standard images and 1,800 decoded stereo pairs. The [independent reader](../../Tools/InspectMovie.swift) checked both presentation grids, BT.709 tags and byte equality of embedded JSON and the sidecar. One run took 6.88 s for H.264 and 15.94 s for MV-HEVC export. The shorter delayed-slide fixture decoded 180 images and 180 pairs. Thirty additional fresh release test launches completed without failures on this Mac at that stage. A later, larger suite exposed [simultaneous sample reads occupying all ten cooperative workers](READER_LOAD.md). The admission and executor experiments there address a different problem from the encoder stall.

At `3222301` the clean release run passed 260 tests in 42 suites. The standalone Godot 4.7 development build (`0a8f8c791`) verified 1,803 transforms, all 19,693,568 cells across 601 grids and 1,202 fixed probe readings. Two cells were within the tolerance at the dipole's core boundary. The six-second delay example checked 183 transforms, 1,998,848 cells and 122 readings. Earlier checks sampled every 127th value, repeatedly examining the same 259 spatial indices. Ten damaged copies of synthetic exports failed as intended. Six changed a byte at an index missed by that stride. The others changed a core value, a missing grid, the dimensions or the range. Across ten valid exports, including variants of the same takes, the full check covered 25,034,752 cells in tracked grids and all 2,490,368 cells in empty grids. Input offsets can dwarf a small tracked object. In a separate 160-grid precision sweep, more than half a quantization step of discrepancy occurred at 16,491 of 5,242,880 cells with the original float transform and zero with double precision. Evaluating magnitude from the rotated dipole direction once per pose reduced the median time for 64 grids from 22.57 to 9.37 ms. This excludes GLB and ZIP assembly.

The Godot check uses [a standalone script](../../Tools/CheckVolume.gd). No team project is required. The headset and the full team viewer still need their own integration runs.
