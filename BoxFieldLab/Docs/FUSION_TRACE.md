# Could the predictor have seen a later sensor sample?

**On the microsecond clock, no later sample changed any of the 1,708,214 estimates checked.** The answer needs one qualification. Rounding to that clock admitted one IMU packet early at nine of 44,958 scheduled queries per input. Replaying the original decimal order changed nine fused point errors per input. The largest absolute change was **0.041634 mm**. RMS rounded to three decimals, p95, peak, coverage and fallback counts stayed the same.

[Trace inspector](Media/Trace-Inspector.html) · [Nominal results](FUSION_RESULTS.md) · [Clock and score checks](Measurements/fusion-arrivals.csv) · [All affected query errors](Measurements/fusion-cutoffs.csv) · [Pooled sensitivity](Measurements/fusion-precision.csv)

## Try three queries

Open `Media/Trace-Inspector.html` from disk. The page contains 15 consecutive queries around each selected event, for both clean and noisy optical inputs. The vertical axis shows distance between the estimated and reference location of a point 81 mm along local +Y. Bars are spaced by query order. Time gaps are marked. Use **←** and **→** to move one query, or select a bar. **Focus** returns to the selected event.

1. **Room 4 · Peak error.** At 45.700000 s the latest optical pose is **516.667 ms** old despite a fixed 40 ms delivery delay. The IMU sample is 6.982 ms old. Kalman with specific force has a clean error of **42.971 mm** here, despite a pooled RMS of 0.782 mm. One score accounts for 6.724% of squared error. Step once to the right to see the effect of the next optical correction.
2. **Room 6 · Reacquisition.** A 3.150001 s gap in reference queries leaves the interior unscored. Five subsequent recorded queries have no estimate. At 42.658333 s the reference is available and all filters have a pose again. Both Kalman methods return Adaptive for this one query. They resume on the next query at 42.666667 s. Step back from the fallback to see why an absent score must stay blank.
3. **Room 5 · Clock tie.** Choose **Noisy**. At 132.400000 s the decimal sample time of 132.3950002 s plus 5 ms is 0.2 µs late. The microsecond grid admits packet 26,399. Decimal ordering stops at packet 26,398. IMU age on the integration grid rises from 5.000 to 10.014 ms. The fused error rises from **1.465915 to 1.507549 mm**. Both optical estimates stay fixed. This number measures the change in scalar error. The distance between the two predicted endpoints could differ.

These are deliberately selected diagnostic windows from the TUM VI rig. FieldAnchor's live object provider has no object-mounted IMU. The simulated delays, decimal precision of the input files and agreement with motion capture do not establish a physical latency or accuracy bound.

## What the comparison checks

The [original study](FUSION_RESULTS.md) reserved rooms 4–6 after development on rooms 1–3. This audit reuses those trajectories after the result was known. We recorded the [prefix check](https://github.com/LijieLiuu/FieldAnchor/commit/e2bb23d7cff43247a3b3a10017b32d075750dc34) before rerunning, and the [clock experiment](https://github.com/LijieLiuu/FieldAnchor/commit/3348defa8fa94ed985f68e354d9656dfe244be1b) after discovering the ties but before measuring their effect.

- The [Swift runner](../../Tools/FusionBenchmark.swift) compares its ordinary delivery loop with a second instance given append-only arrays containing just the eligible samples. At each optical correction and query, both instances must agree on the consumed counts and latest source timestamps. Visibility and temporary-loss masks must match even when scoring is impossible.
- At every paired query the runner compares all three position and four quaternion components, fallback and clipping flags **before** evaluating point error against the reference. The two clean/noisy passes have 44,953 paired queries each across 19 methods. All 1,708,214 comparisons matched exactly in process. The four methods in the smaller CSV preserve two optical controls and a matched pair with and without specific force. Both Kalman methods use the gyro.
- [Python](../../Tools/audit-fusion-trace.py) reconstructs each eligible prefix from the supplied timestamps using binary search. With no source directory, it compares the ordered sequences to the archived checksums. These cover timestamps, masks, fallback and four point errors rounded to 0.01 mm for the checksums only. The statistics use the unrounded trace. A swap between temporary and normal rows can preserve RMS, p95 and maximum while changing the loss contribution. One such swap was accepted by an early aggregate-only check. The ordered check rejected it. Smaller changes within one rounding bin can escape that particular check.
- A [second Swift driver](../../Tools/SourceOrder.swift) uses explicit correction and query events from the [clock experiment](../../Tools/imu-order.py). It checks every prefix including warm-up. Replaying the ordinary grid reproduced the nominal trace byte for byte. Moving correction cutoffs alone also reproduced it. Moving both correction and query cutoffs changed only the nine affected queries per input. All runs keep the same microsecond integration, calibration, measurements, gravity convention and simulated delays.
- An independent reconstruction using integer nanoseconds confirmed the affected times, counts and ages. The estimator comparison shares the solver and static calibration. A matched result cannot detect an error shared by both paths. The reference supplies the query schedule, and offline alignment is already present in the source recordings.

### Keep the tail visible

| Input | Method | Point RMS, mm | p95, mm | Peak, mm | Worst 450 share of squared error | Temporary share |
|---|---|---:|---:|---:|---:|---:|
| Clean | Velocity | 3.839 | 5.953 | 124.905 | 44.607% | 8.384% |
| Clean | Kalman with specific force | 0.782 | 1.171 | 42.971 | 47.176% | 15.047% |
| Noisy | Velocity | 27.686 | 44.601 | 261.654 | 5.422% | 0.789% |
| Noisy | Kalman with specific force | 2.424 | 3.848 | 56.326 | 9.503% | 2.766% |

Nearest-rank p95 and the upper 1% rounded up to 450 errors use all 44,953 paired observations. The temporary state covers 25 queries in **nine runs** per input. The adjacent clean estimates at 45.666667 s and 45.700000 s account for **13.064%** of Kalman squared error. Treating every query as independent would mask this concentration. Gaps without references remain outside the score.

### Test the time convention

There were 13 microsecond IMU ties at scored or masked query times and seven at optical deliveries. Decimal ordering excluded nine and six respectively. The excluded measurements were 0.1–0.7 µs beyond a query cutoff and 0.1–0.4 µs beyond a correction cutoff. No optical prefix changed. For each signal the optical-only errors were identical at every query.

| Input | Specific force RMS on grid, mm | Decimal eligibility, mm | Largest absolute error change, mm | Room and relative time |
|---|---:|---:|---:|---|
| Clean | 0.781599862 | 0.781601285 | 0.031554513 | 5 at 57.049999 s |
| Noisy | 2.424487914 | 2.424489204 | 0.041634208 | 5 at 132.400000 s |

The extra digits isolate a numerical sensitivity. They imply no extra sensor resolution. The worst 450 sorted errors were identical in both runs. Their percentage of total squared error moved slightly because the denominator changed. In a real pipeline keep sensor, receipt and presentation times separate, preserve native precision through eligibility, and rescale only where a downstream API requires it.

## Reproduce

Without data, `python3 -BO Tools/imu-order.py` applies the 18 pairs of changed squared errors to the pooled grid RMS and checks the eight summary rows. For each method it computes `sqrt(rms² + Σ(after² − before²) / 44953)`. The archive alone cannot prove the correct delivery schedule or reconstruct percentile ranks. `node Tools/check-trace-view.mjs` tests the 90 viewer states with a mock DOM. Browser rendering needs a separate test.

For a full run, use the [pinned local data and build prerequisites](MOTION.md#rebuild-the-tracking-evidence). No scripts download sensor files. Run from the repository root.

```sh
run=$(mktemp -d)
bash Tools/verify-tracking.sh "$FR1_DIR" "$DATA_DIR" "$run/results" --trace
bash Tools/fusion.sh "$DATA_DIR" --source-order "$run/results/trace.csv" "$run/order"
python3 -BO Tools/trace-view.py --compare "$run/order"
cmp "$run/order/cutoffs.csv" BoxFieldLab/Docs/Measurements/fusion-cutoffs.csv
cmp "$run/order/sensitivity.csv" BoxFieldLab/Docs/Measurements/fusion-precision.csv
python3 -BO Tools/trace-view.py "$run/order" --output "$run/Trace-Inspector.html"
cmp "$run/Trace-Inspector.html" BoxFieldLab/Docs/Media/Trace-Inspector.html
```

For just the trace, `bash Tools/fusion.sh "$DATA_DIR" --trace > "$run/trace.csv"` and `python3 -BO Tools/audit-fusion-trace.py "$run/trace.csv" --source "$DATA_DIR"` avoid rebuilding the other studies. The auditor accepts a gzip-compressed trace with a `.gz` suffix. The order replay requires a plain CSV. `--compare` on the viewer checks both complete summary files in addition to every selected value. Rebuilding the summaries only tests internal consistency. Exact byte comparisons are a regression check on the same build and inputs. Inspect numerical differences across toolchains before drawing conclusions.

The final trace auditor rejected 20 malformed or altered query streams plus the score swap. The schedule reader rejected 12 injected faults. Ten more controls exercised cursor, status, estimate and upper-tail changes in the final comparison. An additional subtle edit at a valid cutoff yielded internally consistent new totals. The comparison to the archived cutoff table rejected it.

## Memory and time for the comparison

The [join](../../Tools/imu-order.py) compares two 89,916-row traces. Keeping pairs of CSV rows retained hundreds of thousands of strings. A second implementation stored compact score tuples and shared identical ones. The current implementation stores four binary64 columns per input plus sparse replacements at the changed queries. It checks every pair for equality outside those queries, including unpaired rows. It sorts each column once for the rank and tail calculations.

These are **offline Python measurements** on an M2 Pro running macOS 26.7.3. Each cell gives medians over 12 fresh processes. Each interpreter ran all six orders of the three implementations, then the same blocks in reverse. Each process wrote both result tables. All [72 measured processes](Measurements/imu-comparison.csv) matched the archive byte for byte.

| Python | [CSV row pairs](https://github.com/LijieLiuu/FieldAnchor/blob/4d4ef109e0a97b1a16e7a45e2cf8b9ee6ceca303/Tools/imu-order.py) | [Shared tuples](https://github.com/LijieLiuu/FieldAnchor/blob/3ceefa5fcf3ba9752b0feba2b70af69312edaf34/Tools/imu-order.py) | [Columns and replacements](https://github.com/LijieLiuu/FieldAnchor/blob/72418ae5d7d81f1958902dcc980494915567008e/Tools/imu-order.py) |
|---|---:|---:|---:|
| 3.9.6 | 1,139 ms · 197.44 MiB | 564 ms · 55.09 MiB | **515 ms · 31.41 MiB** |
| 3.11.9 | 1,014 ms · 195.43 MiB | 415 ms · 56.67 MiB | **380 ms · 31.09 MiB** |

Elapsed time covers the join, summary computation and writes. It excludes process startup, eligibility reconstruction and comparison with the archive. Peak RSS is the process high-water mark through the join. File caches were left warm. One 3.9.6 column run took 773 ms, slower than every tuple run. We retained it. The experiment supports a smaller memory budget and lower median analysis time here. It measures neither Swift filter throughput nor headset frame time.

The [runner](../../Tools/profile-imu.py) uses the nine known event keys only as a timing fixture. The eligibility checks above are separate. To repeat with the same `run` and a full Git checkout, extract the three versions without switching branches.

```sh
mkdir "$run/versions"
git show 4d4ef109e0a97b1a16e7a45e2cf8b9ee6ceca303:Tools/imu-order.py > "$run/versions/baseline.py"
git show 3ceefa5fcf3ba9752b0feba2b70af69312edaf34:Tools/imu-order.py > "$run/versions/compact.py"
git show 72418ae5d7d81f1958902dcc980494915567008e:Tools/imu-order.py > "$run/versions/columns.py"
python3 -EBO Tools/profile-imu.py "$run/order" "$run/join.csv" "$run/versions"
```

A clean archive at [the tested replay revision](https://github.com/LijieLiuu/FieldAnchor/tree/da765216a88f7efbbca9e2f5882d8e704af81a3b) repeated all 15 tracking CSVs and the nominal trace byte for byte. The command with `--trace` took 141.283 s here. The separate `--source-order` command took 11.710 s including its compile and verification. Both summaries and the regenerated HTML matched their published bytes.

Only derived results, selected relative query windows and verification code are included. Keep the original sensor recordings and complete traces local. The room data come from Schubert et al., *The TUM VI Benchmark for Evaluating Visual-Inertial Odometry*, IROS 2018. See [data sources and credit](THIRD_PARTY_NOTICES.md).
