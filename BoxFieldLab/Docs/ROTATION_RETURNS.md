# When a delayed rotation comes back

[Engineering review](REVIEW.md) · [Try the Plant recording](MOTION.md#try-it-on-a-mac) · [Evaluation plan](ENGINEERING_PLAN.md#frozen-candidate-and-evaluation-split) · [Study code](../../Tools/RotationReturn.swift)

**Decision · Keep Adaptive v4.** A change to how long the filter remembers a bad prediction cut mean angular RMS by 18.05% on six additional optical recordings. It also nearly doubled the 95th-percentile error in a controlled reversal. A more selective version improved the mean by 6.79% and passed the first stress suite. Slower reversals exposed the same failure. Neither candidate ships.

## Start with one observable error

A four-sample delay on Freiburg 1 Plant is usually about 40 ms. Around a gap in the source, the four samples span much more time. Run the [interactive replay](MOTION.md#try-it-on-a-mac) with Balanced and Adaptive. Times below are relative to the first delivery.

| Cursor (s) | Latest source (s) | Delivered (s) | Pose age (ms) | Error (°) | Attachment (mm) |
|---:|---:|---:|---:|---:|---:|
| 11.432499 | 11.192500 | 11.422500 | 239.999 | 8.60 | 90.10 |
| 11.432500 | 11.202600 | 11.432500 | 229.900 | 8.27 | 84.18 |
| 11.462499 | 11.222500 | 11.452500 | 239.999 | 7.89 | 87.55 |
| 11.462500 | 11.422500 | 11.462500 | 40.000 | 1.52 | 2.35 |
| 11.582600 | 11.542500 | 11.582600 | 40.100 | 6.20 | 9.55 |

At 11.462500 s a report advances the source by **200 ms** while advancing delivery by **10 ms**. Age drops sharply, but angular error grows again. At 11.582600 s Sustained has 2.00° of error. Over the whole replay Adaptive wins, 1.18° RMS versus 1.56°. We selected this instant for Adaptive’s largest disadvantage at a delivery. Reference poses at the two one-microsecond offsets are interpolated as in the app. [Five instants, six policies](Measurements/returns/plant.csv).

## What changed in the experiment

Adaptive compares a quiet and a moving quaternion model. It updates two averages of squared **pre-correction** angular residuals. Normally one sample gets weight `1 − exp(−dt / 0.125)`, with `dt` in seconds. At a 10 ms cadence this is 7.69%. The first report after a 200 ms interval receives 79.81%. One residual can dominate the next several decisions.

We tested a policy only on accepted phone corrections that survived the existing reset, outlier and loss gates. With positive pre-update cadence `c`, a source interval must exceed `max(100 ms, 2.5 × c) + 3.5 µs`. A stall confined to delivery does not trigger the change. We use `h = min(dt, max(1/30 s, c))` for the reduced duration.

| Policy in the tables | Change on this correction | Initial P95 violations | Additional P95 violations |
|---|---|---:|---:|
| `original` | Adaptive v4 | — | — |
| `reset` | Restart orientation at the report with zero body rate | 379 | 619 |
| `skipped` | Preserve both residual averages | 72 | 198 |
| `capped` | Use `h` for both the current mixture and the stored averages | 9 | 51 |
| `memory` | Keep the current mixture. Recompute only the stored averages with `h` | 5 | 17 |
| `supported` | Apply `memory` only when propagation beat holding the pre-gap moving orientation | 0 | 12 |

For the last two policies the instantaneous correction, real integration interval, rate update and first displayed pose stay unchanged. The Swift runner compares the first display transform and tracking state **at delivery**. In 131 of the 606 gap schedules the first eligible optical query already includes another packet. Checking only the next query would miss those first corrections. The extra check contributes no score.

The original six Freiburg 1 trajectories informed the design. Across their 192 Balanced conditions, pooled angular RMS was 1.340789° for Adaptive, 1.333121° for `memory` and 1.337379° for `supported`. Only Plant and XYZ changed. At 11.582600 s `memory` cuts the error to 1.43° and `supported` leaves it at 6.20°. We froze the [gates](https://github.com/LijieLiuu/FieldAnchor/commit/eb9652b), [primary policy](https://github.com/LijieLiuu/FieldAnchor/commit/6230adc) and [secondary comparison](https://github.com/LijieLiuu/FieldAnchor/commit/72910c6) before obtaining the six additional files.

## Six additional optical trajectories

Use 202 disjoint trials across six other TUM RGB-D recordings. Each starts with at least one second of history. Split the three natural intervals over 50 ms. On the same trial, withhold intermediate reports until the first measured source at least 120, 180 or 230 ms later. Require all three returns to be within 250 ms and retain a full 750 ms following the delayed return. Repeat every schedule without withholding as a control.

- Deliver at source + 40 ms. Compare the recorded trajectory with a second run adding independent Gaussian perturbations of 2 mm per position component and 0.25° per local rotation-vector component. Keep the draws fixed across policies, controls and gap lengths. The perturbation seeds start at 64091 in [stream order](../../Tools/RotationReturn.swift).
- Query only at actual reference instants. Ingest only packets delivered by the query. Score the time from the last pre-gap delivery up to the return, the first 250 ms beginning at the return, then the following 500 ms. Respect the same half-open intervals for the controls. A silent window here means no **new** deliveries following the pre-gap packet.
- Compute angular RMS per recording × perturbation × gap length. Average all 36 cells equally to avoid overweighting faster recordings. Pool squared Euclidean errors of the +Y 81 mm attachment across visible queries. The two metrics deliberately have different weighting. For P95 and P99 use nearest rank.
- Require at least 5% improvement in the angular mean, no worsening in pooled attachment RMS, full paired coverage and no increase over 0.5° in P95 or 2° in peak angle within a condition. Apply the tail veto to the synthetic cases too.

### First 250 ms from delivery

| Model | Mean cell angular RMS (°) | Pooled angular RMS (°) | Pooled point RMS (mm) | Changed samples vs Adaptive |
|---|---:|---:|---:|---:|
| Standard | 1.653598 | 1.837908 | 3.681194 | 70,176 |
| Sustained | 0.879465 | 0.879692 | 3.220153 | 70,176 |
| Adaptive | 0.818683 | 0.749294 | 3.164479 | 0 |
| `memory` | 0.670891 | 0.610658 | 3.124677 | 11,618 |
| `supported` | 0.763078 | 0.709950 | 3.156658 | 4,658 |

All 70,176 return queries were visible per method. Before the return there were 49,974 queries, including 21,342 temporarily lost. Both challengers matched Adaptive throughout that interval and on the uninterrupted controls. In the following 500 ms, mean angular RMS on 140,426 queries was 0.647779° for Adaptive and 0.647379° for `supported`. There is little sustained advantage.

| Source | Trials | Adaptive (°) | Memory (°) | Supported (°) |
|---|---:|---:|---:|---:|
| Freiburg 2 RPY | 54 | 0.551 | 0.471 | 0.543 |
| Freiburg 2 360 hemisphere | 44 | 0.720 | 0.547 | 0.688 |
| Freiburg 2 Pioneer 360 | 35 | 0.713 | 0.648 | 0.670 |
| Freiburg 3 long office household | 42 | 0.989 | 0.773 | 0.962 |
| Freiburg 3 walking static | 12 | 0.465 | 0.469 | 0.469 |
| Freiburg 3 walking RPY | 15 | 1.475 | 1.118 | 1.247 |

**Sensitivity.** Excluding walking RPY reduces the `supported` improvement to 3.07%. Using only perturbed observations gives 4.74%. Its point RMS improves in 17 cells, worsens in 16 and ties in three. Both candidates slightly worsen the static trial. These queries share motion and simulated errors. Treat six trajectories as six related recordings from the same benchmark. Sample counts do not establish independent replication.

The six files contain 96,255 pose rows, including 17 duplicate timestamps. Some tied poses differ. The [primary table](Measurements/returns/first.csv) keeps the first at each timestamp. [Keeping the last](Measurements/returns/last.csv) instead gives angular gains of 18.0525% and 6.7919%, versus 18.0523% and 6.7919% with the first. Input verification and the bounded Freiburg 1 exporter remain strict.

## A slower turn falsifies the guard

The [initial 1,080 scenarios](Measurements/returns/turns.csv) vary speed, stop, reversal, delay, cadence and direction changes. They cover 30 and 100 Hz, 0/40/80 ms delays, 120/200/240 ms source intervals and an optional single orthogonal 0.04 rad error on the returning report. A 1 rad/s motion that stops in a gap then reverses (`restartBack`, 100 Hz, 120 ms, 80 ms delay, impulse present) raises P95 from 2.632° to 4.573° with `memory`.

An independent challenge added [1,728 cases](Measurements/returns/challenge.csv), including a slower 0.2 rad/s rotation and a second axis. The clearest failure continues through a 120 ms gap and reverses at the return (`turnBack`, 100 Hz, 80 ms delay, same impulse). The old direction predicts the first noisy report better than holding still. That fact says little about the next direction.

| Y-axis case | Adaptive | Supported |
|---|---:|---:|
| Angular RMS | 0.796° | 1.030° |
| Angular P95 | 0.968° | 1.978° |
| Peak angle | 2.237° | 2.237° |
| Point P95 | 1.260 mm | 2.529 mm |

A peak-only check would pass. A pure Y turn also leaves this Y-axis attachment fixed absent cross-axis error. Repeating around X raises point P95 from 1.274 to 1.647 mm even though point RMS falls from 0.830 to 0.742 mm. Each 100 Hz scenario contains only 25 return queries. These small, controlled cases are regression tests, not a prevalence estimate.

## Reproduce

The [independent audit](../../Tools/audit-returns.py) uses only Python 3.9+ and the archived summaries. It checks case identities, coverage, order-statistic bounds, counterexamples and the release decision. The native build additionally verifies per-receipt equality, estimator decisions, translation and original tables.

```sh
python3 -BO Tools/audit-returns.py
```

For a fresh run, obtain the 12 ground truth text files on a Mac with Xcode. Run from the repository root. The script itself is offline. It checks byte counts and SHA-256 before parsing. It applies the [experimental patch](../../Tools/rotation-return.patch) to a temporary copy of the pinned production file and verifies the result before compiling. No movie, RGB or depth files are needed.

```sh
(
  set -eu
  dir=$(mktemp -d)
  host=https://webshare.cvg.cit.tum.de/g/rgbd/dataset
  for key in 1_xyz 1_rpy 1_desk 1_desk2 1_360 1_plant 2_rpy 2_360_hemisphere \
    2_pioneer_360 3_long_office_household 3_walking_static 3_walking_rpy
  do
    url="$host/freiburg${key%%_*}/rgbd_dataset_freiburg${key}-groundtruth.txt"
    curl -fsSL "$url" -o "$dir/fr$key.txt"
  done
  bash Tools/rotation-return.sh "$dir" "$dir" "$dir/results"
  python3 -BO Tools/audit-returns.py "$dir/results"
  for name in first last turns challenge plant
  do
    cmp "$dir/results/$name.csv" "BoxFieldLab/Docs/Measurements/returns/$name.csv"
  done
  printf 'Study and development controls in %s/results\n' "$dir"
)
```

The two input paths can be separate directories. The output must be new. Development controls have filenames `mocap-<policy>.csv` and `stress-<policy>.csv`. The release comparison used an Apple M2 Pro, Swift 6.4.4 and optimized whole-module builds. The runner checks exact outputs, including six-decimal values in the optical study. Different math libraries or compilers may require examination of small numerical differences.

**Scope and credit.** The [TUM RGB-D benchmark](https://cvg.cit.tum.de/data/datasets/rgbd-dataset) supplies optical camera poses in its [ground truth format](https://cvg.cit.tum.de/data/datasets/rgbd-dataset/file_formats). See [Sturm et al., IROS 2012, section IV.C](https://www.cvg.cit.tum.de/_media/spezial/bib/sturm12iros.pdf#page=5) on the motion capture reference. Data licensed [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). We rebase coordinates, attach a virtual phone and simulate delay, missing reports and perturbations. The reference is also the basis of the input. No physical sensor accuracy, ARKit performance or display latency follows from these comparisons.
