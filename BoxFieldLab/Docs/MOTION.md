# Following a real turn with delayed observations

[Run FieldAnchor](../../README.md) · [Estimator](README.md) · [Synthetic stress tests](BENCHMARKS.md) · [All 1,920 measurements](Measurements/mocap.csv)

A slowly rotating object can have a small angular speed and still be moving deliberately. Smoothing helps a stationary attachment, but during that slow turn it can leave an off-center field trailing behind. **Follow sustained turns** tests whether the recent rotation corrections point in the same direction. It is optional, works with full 3D orientation, and starts off.

This study drives a virtual phone with optical camera trajectories from the [TUM RGB-D benchmark](https://cvg.cit.tum.de/data/datasets/rgbd-dataset). The camera motion and sample times were measured. The attachment, delay, thinning and added noise are simulated. The experiment measures the response of a pose estimator with a known input. It cannot measure detection performance, ARKit accuracy or total display latency.

## What changes?

[TrackingStabilizer](../Core/Tracking/TrackingStabilizer.swift) already handles quaternion sign, rate limits and orientation outliers. The opt-in path adds one scalar to each checkpoint. On a full-3D correction, let `u` be the axis of the shortest arc from the corrected display orientation to the latest accepted orientation. Let `ω` be the **previous** angular velocity in the same local coordinates, in radians per second.

```text
agreement = dot(ω, u) / max(0.025, length(ω))
weight    = min(0.25, 1 - 0.84^(30 × Δt))
history  += weight × (agreement - history)
response  = max(existing speed response, smoothstep(0.7, 0.9, history))
```

The floor discounts very small rates. The cap limits the effect of one observation after a gap. Comparing directions **before** updating the rate avoids letting a noisy event agree with itself. The response increases both correction gain and prediction authority. The 0.1 rad forecast bound still applies. Reinitialization clears the evidence. Upright objects keep the original symmetry handling. Translation has no new gain, although a marginal future jump could change acceptance because the gate consults orientation.

The [format guide](MEDIA.md#one-take-two-clocks) describes version 3. Switching presets retains the option. Reset clears it. A filter change during live preview clears the current tracking history, probes and diagnostics. Recording locks these controls.

## Try it on a Mac

Run from the repository root with Xcode selected. The shell example downloads six plain-text ground truth files. The Swift runner works offline, checks their sizes and SHA-256 values, then writes to a new output directory. No images or data files need to be added to the checkout.

```sh
data=$(mktemp -d)
base=https://cvg.cit.tum.de/rgbd/dataset/freiburg1
for name in xyz rpy desk desk2 360 plant; do
    curl -fLsS "$base/rgbd_dataset_freiburg1_$name-groundtruth.txt" -o "$data/fr1_$name.txt" || break
done
bash Tools/mocap.sh "$data" "$data/replays" > "$data/results.csv"
printf 'View the six JSON files in %s/replays\n' "$data"
```

Open `TUM-fr1-plant-lag4.json` in FieldAnchor. Pause and use **⌘G** to go to **20.792300**. Select **Angle error** in the plot menu, then **Close-up** in the preview to hold one camera position. With Balanced, switch **Follow sustained turns** on, then off. The instant angle changes from about 2.07° to 0.46° and back. The angle RMS in the inspector goes from 2.42° to 1.56°. The playhead stays fixed. Next try `desk` at 11.659800. At that instant the angle improves but center error grows from 2.41 to 3.78 mm. Rotation and translation can reinforce or cancel one another at a particular point.

The app labels these files **Synthetic** because they contain a reference and a simulated clock. Its angle statistic samples the entire replay at 90 Hz while tracked or temporarily lost, including the warm-up and interpolated references between reports. Across an optical gap, intermediate poses in the chart are illustrative. The experiment below scores only original measured timestamps after the first second. The two statistics answer different questions.

## At a four-sample delay

The six recordings provide 16,902 eligible instants when using every observation. The average delay is 40.301 ms. The table gives pooled RMS. The attached point sits 81 mm along local +Y from the tracking origin.

| Method | As recorded, ° | As recorded, mm | Added noise, ° | Added noise, mm |
|---|---:|---:|---:|---:|
| Hold | 1.999 | 16.079 | 2.048 | 16.456 |
| Two-sample velocity | **0.799** | **1.902** | 2.908 | 22.888 |
| Bounded velocity | 0.800 | 2.293 | 2.859 | 22.397 |
| Balanced without lead | 2.960 | 16.556 | 2.973 | 16.655 |
| Balanced | 2.090 | 4.209 | 2.119 | 5.501 |
| Balanced with turns | 1.483 | 3.901 | 1.715 | 5.331 |
| Smooth | 2.511 | 4.917 | 2.524 | 5.970 |
| Smooth with turns | 1.643 | 4.433 | 1.862 | 5.647 |
| Responsive | 1.683 | 3.795 | 1.723 | 5.236 |
| Responsive with turns | 1.284 | 3.630 | **1.526** | **5.170** |

**The simple baseline wins on clean inputs.** Differencing two high-quality poses extrapolates well. With independent noise, the derivative magnifies short-interval errors. At the same delay, center RMS rises from 1.902 to 22.888 mm. Bounding that velocity alone still gives 22.397 mm. Smoothing, gating and controlling the forecast have different jobs.

**A small number of gaps matters.** In the unperturbed comparison, 24 of the 16,902 deliveries exceeded 80 ms. They account for about 46% of bounded velocity's squared center error. Excluding them would reduce its RMS from 2.293 to 1.692 mm. The table retains them. Across the full grid the longest sensor-to-delivery delay is 400.1 ms and the oldest delivered pose at a query is 420.1 ms.

## How far does this result generalize?

The first design comparisons used `xyz` and `desk`. More aggressive gains followed smooth rotations well but magnified stationary noise. Directional agreement added just one scalar, keeping the existing bounds. We checked `rpy` and `desk2` separately. We then froze the candidate before obtaining `360` and `plant`. In those last two recordings, all 64 conditions improved Balanced angular RMS, angular P95 and attached-point RMS. At full rate and four samples of delay, angle RMS fell from 2.032° to 1.258° as recorded and from 2.064° to 1.598° with noise. The worst center error increased in 31 of the 64 conditions, by up to 1.087 mm.

Across all six recordings, enabling the option improved Balanced angle RMS in **192 of 192** conditions and center RMS in **186 of 192**. Peak angle error increased in 86 and peak center error in 109. For example, `rpy` at eight samples of delay, stride three, phase zero and no extra noise went from 16.85° to 17.54° peak error. The settings share the same trajectories and repeated phases, so these counts describe sensitivity across settings. There are only six independent recordings, all from one dataset.

As a separate regression check, use the [synthetic stress commands](BENCHMARKS.md#reproduce) with `--turns` added to each `motion-stress.sh` call. The last column identifies the opt-in runs. The [angle measurements](Measurements/turns-dense.csv) and [attached-point measurements](Measurements/turns-attachment.csv) retain the 120 full-3D rows each. The remaining 288 dense rows exactly matched their upright baselines. For Balanced across all six seed blocks, the turn case improved from 1.9670° to 1.9322° RMS. Center RMS in the turn case fell from 3.144 to 3.114 mm. A carry with tilt worsened from 3.1528° to 3.1573°, and the noisy stationary case moved from 1.4909° to 1.4910°. Sparse upright trials were unchanged. These tradeoffs are why the option stays off by default.

## Reproduction details

- [TUMTrajectory.swift](../../Tools/TUMTrajectory.swift) parses the original `tx ty tz qx qy qz qw` according to the [file format](https://cvg.cit.tum.de/data/datasets/rgbd-dataset/file_formats). Decimal timestamps become integer microseconds before subtracting the first time. Normalize quaternions. For `C = diag(1, −1, −1)` use `p′ = C R₀ᵀ (p − p₀)` and `R′ = C R₀ᵀ R Cᵀ`. This right-handed change of basis defines up relative to the first camera. It supplies no estimate of gravity.
- [MotionBenchmark.swift](../../Tools/MotionBenchmark.swift) perturbs a copy of the measurements once per sequence, drawing zero-mean Gaussian offsets with σ = 2 mm per position axis and σ = 0.25° per component of a body-local rotation vector. Seeds 271 to 276 correspond to `xyz`, `rpy`, `desk`, `desk2`, `360` and `plant`. The clean series uses the optical poses as both input and truth. Zero delay at full rate gives a Hold identity control.
- Delay `k` is 0, 2, 4 or 8 recorded samples. Deliver sample `j` at the time of `j+k`. Take every observation or every third one with all three phase offsets. The resulting 6 × 2 × 4 × (1 + 3) = 192 conditions reuse the same histories for ten methods. The timestamps stay irregular. Never use an observation before delivery.
- Hold uses the latest delivered pose. Velocity differences the last two observations and extrapolates translation and shortest-arc local rotation. Limited caps time at 80 ms, distance at 45 mm and angle at 0.1 rad. The four base filters use [PreparedReplay](../Core/Tracking/Replay.swift) with zero lead on Balanced or the ordinary three presets. The three remaining filters enable sustained turns on those presets.
- Every method receives all 540,864 eligible queries across the grid. The CSV reports available estimates as `visible` and their intersection as `paired`. Temporary predictions count. All rows have `queries = visible = paired` here. Age measures the latest delivered observation, including reports the filter might reject. Delay and age are query-weighted, so thinning can count a delivery more than once.
- Compute Euclidean position and attached-point distances in mm, plus the shortest 3D angle in degrees. Pool RMS values using `sqrt(sum(paired × rms²) / sum(paired))`. Each P95 is nearest rank within a row. Do not average percentiles. Pooling all rows together gives the sparse condition three times the weight because of its phases.

A separate double-precision reconstruction of the 96 unperturbed Hold conditions in the original world axes agreed within 0.000253 mm and 0.000014° across RMS, P95 and peaks. Recomputing both Balanced orientations independently for all 192 conditions agreed within 0.000003° RMS. These checks cover the bundled numerical results on an M2 Pro Mac. Small floating-point differences are possible across toolchains.

## Data credit

J. Sturm, N. Engelhard, F. Endres, W. Burgard and D. Cremers, *A Benchmark for the Evaluation of RGB-D SLAM Systems*, IROS 2012. [TUM RGB-D data](https://cvg.cit.tum.de/data/datasets/rgbd-dataset), Freiburg 1 trajectories, [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). The generated examples change coordinates, assign a virtual object and add a delivery schedule. Keep the generated `SOURCE.txt` with any shared derivative clips, movies, volumes or takes. The app cannot infer credit from an imported pose file.
