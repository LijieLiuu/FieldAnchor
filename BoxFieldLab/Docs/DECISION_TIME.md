# When a microsecond changes the tracking decision

A stationary phone sends two poses, a miss and a 100 mm step. Take the first delivery as time zero. The second pose arrives at 100,000.05 µs, the miss at 120,000 µs and the step at 350,000.50 µs. Assume no delivery lag. The gap between detected poses is 250,000.45 µs. The original live tracker kept its motion estimate and rejected the step. Rounding the two timestamps for replay made the gap 250,001 µs. Replay reset motion and accepted the step.

That rounding difference moves an attached field by **100 mm**. The revised tracker accepts the step both live and in replay. Which pose was physically correct would require an independent measurement.

## Which clock owns each decision?

[TrackingTimeGrid](../Core/Tracking/TrackedObjectModels.swift) assigns a tick to a host timestamp in seconds with `Q(t) = round(t × 1,000,000)`. [Capture](../Core/Tracking/SpatialTake.swift) stores `Q(event) − Q(first delivery)` for each clock. The common origin cancels when [replay](../Core/Tracking/Replay.swift) subtracts two stored ticks. Live tracking uses `Q(later) − Q(earlier)` for the same comparison. Rounding an elapsed interval directly can give a different integer. A larger tolerance alone moves the ambiguity to another threshold.

- [TrackingStabilizer](../Core/Tracking/TrackingStabilizer.swift) uses the grid for cadence, silence, age, motion reset, the deadline for initializing velocity after a jump and the 480 ms heading confirmation. Display and observation processing use the same lifecycle rule.
- Ordering, duplicate detection, recording start and stop cutoffs, and source offset limits use the original timestamps. Motion correction, speed, travel and turn bounds, and prediction retain unrounded intervals where available. A file supplies microsecond timestamps.
- The first delivery remains zero. An early delivery cannot consume the 60 s endpoint through rounding alone. The recorder advances tied arrivals in order and adjusts the other timestamp only as necessary to satisfy the allowed offset range. The file schema is unchanged.

## Paired replay test

[CaptureGridTests](../../Tests/FieldAnchorTests/CaptureGridTests.swift) starts with an empty tracker, arms before the first pose and retains each receipt time. It encodes and decodes every take, checks that all reports and a stop survive, then compares the last actual delivery. A trial fails on a different decision or lifecycle, a translation difference over 0.01 mm or a rotation difference over 0.002 rad. Each sweep must exercise both possible outcomes.

| Boundary under test | Trials | Disagreements in `80a483b` | Disagreements in `bba8e64` |
| --- | ---: | ---: | ---: |
| 250 ms motion reset and 750 ms loss after a miss | 10,248 | 875 | 0 |
| 480 ms sustained upright half-turn | 5,124 | 414 | 0 |
| Learned motion reset after two intervals near 120 ms | 5,124 | 992 | 0 |
| **Total** | **20,496** | **2,281** | **0** |

Each boundary combines two host origins, two delivery lags, 21 timestamp phases and 61 gap offsets in 50 ns increments. The first row uses origins of 0 and 70,000 s and lags of 0 and 40 ms. The 250 ms case uses a 100 mm step. The 750 ms case injects 2.6 m to exceed the temporary loss travel bound. The other rows shift the origins by 420 and 310 ns and the lags by 230 and 510 ns. The heading trial supplies 13 consistent half-turn reports. The learned deadline is 2.5 times cadence with a 3.5 µs allowance in this range. The final gap sweeps 300.003 ms ± 1.5 µs. These synthetic cases concentrate on thresholds. They do not estimate how frequently a headset encounters them.

## Why keep motion on its original clock?

Two isolated changes tested the tradeoff on macOS.

- Restoring the earlier continuous lifecycle check only for display left 111 lifecycle disagreements in the first 10,248 trials. Ingest decisions alone would have missed them.
- Using the rounded gap for physical jump checks changed the 15 Hz `lateralSpike` display RMS from 29.276 to 29.565 mm and p95 from 54.054 to 54.684 mm. This control uses `bash Tools/motion-stress.sh 1 --adaptive`. In a scratch copy of `bba8e64`, use `gap` in place of `dt` for the jump checks while retaining `time - priorTime` for continuous correction. A single case shows why changing a physical threshold needs separate evaluation.

The selected policy reproduced 1,794 rows in the [synthetic motion tables](BENCHMARKS.md) and 9,872 rows across the [optical](MOTION.md), [fusion and tail](FUSION_RESULTS.md) and [outage](FUSION_OUTAGES.md) studies at the saved precision. In the extra seed block starting at 1, the 15 Hz `impulses` and `lateralSpike` cases each counted one fewer temporarily lost sample with unchanged reported errors.

[Rebuild the tracking evidence](MOTION.md#rebuild-the-tracking-evidence) for an exact comparison of 15 regression tables against the frozen workload. The targeted boundary trials below test cases much closer to a rounding transition than these corpora.

## Reproduce on macOS

From the checkout root, run the full sweep against the current sources. Omitting the environment variable runs 448 targeted cases. Four additional tests cover offset limits, deadlines, ties, extreme finite timestamps and strict source ordering.

```sh
scratch=$(mktemp -d)
FIELDANCHOR_SWEEP_TICKS=1 xcrun swift test -c release \
  --scratch-path "$scratch/current" --filter CaptureGridTests
```

For a paired comparison, use the current test file in both source snapshots. The second run intentionally fails the three equality checks. Read the reported `mismatches` values. SwiftPM may warn about excluded assets omitted from the source-only snapshots.

```sh
scratch=$(mktemp -d)
for rev in bba8e64 80a483b
do
  tree="$scratch/$rev"
  mkdir -p "$tree"
  git archive "$rev" Package.swift BoxFieldLab/App BoxFieldLab/Core \
    Tests/FieldAnchorTests/StabilizerTests.swift | tar -x -C "$tree"
  cp Tests/FieldAnchorTests/CaptureGridTests.swift "$tree/Tests/FieldAnchorTests/"
  FIELDANCHOR_SWEEP_TICKS=1 xcrun swift test --package-path "$tree" -c release \
    --filter 'CaptureGridTests/(twoRoundedEndpointsCannotChangeTheReturnGate|uprightTurnDwellSurvivesCapture|learnedCadenceSurvivesCapture)'
done
```

## Limits

A take omits pre-recording filter history. Submicrosecond collisions may require advancing a tick, so the common-origin argument no longer guarantees an identical interval. Rebased single-precision transforms can straddle a spatial threshold. An arbitrary display query can also fall between deliveries. The tests establish agreement on the stated inputs, without measuring sensor accuracy, display latency or on-device reliability. [Provider clock recovery](PAUSE_RECOVERY.md) handles a separate problem when timestamp epochs change.
