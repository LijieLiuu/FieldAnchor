# Provider pause and clock recovery

[SensorClock](../Core/Tracking/LiveTracking.swift) compares provider timestamps with host receipt times. A previously shared clock can resume after a long pause with a large offset and no rollback. For example, after a final report at 100 s and a resume at 140 s, a source advancing from 100.01 s at normal speed stays 39.99 s behind. The old check waited for a rollback relative to the last accepted timestamp. These reports instead moved forward and could remain stale indefinitely.

## Policy

- Pause clears pending evidence. Resume establishes a host-time boundary. A clock that was already mapped to another epoch still requires a new subscription immediately.
- Until the first accepted report, an absolute source-to-receipt difference over 30 s requires sustained evidence before requesting a fresh stream. The clock rejects every conflicting packet, including the one that confirms the transition. It never stamps these poses with delivery time.
- Confirmation needs at least three increasing, distinct reports spanning 20 ms to 1 s. During resume, the clock counts at most one delivery per 5 ms. This groups bursts without destroying evidence from a provider that delivers several anchors together. Source and delivery spans must agree within 10 ms. Widening that tolerance with elapsed time admits more draining queues.
- The first accepted report clears the pending state and restores normal handling of post-boundary reports. Late reports keep their source timestamps for downstream age checks. Pre-boundary packets stay blocked. A large rollback from before the boundary still needs the stricter confirmation because a queue can drain after a fresh report. Duplicate running events leave the boundary unchanged.

## Synthetic results

The [probe](../../Tools/ClockRecovery.swift) measures restart requests by the clock. It cannot establish that a headset actually paused its clock or that ARKit successfully restarted a subscription. Counts are deterministic test cases, with no estimate of real-world frequency.

| Scenario | Before `ff51e51` | Revised |
| --- | ---: | ---: |
| Sustained conflicts requesting restart | 535 / 820 | 820 / 820 |
| Conflict packets admitted | 0 | 0 |
| False requests in original controls | 0 / 1,080 | 0 / 1,080 |
| Pre-resume packets admitted or next healthy report blocked in controls | 0 | 0 |
| Jittered conflicts detected by reports 5, 8 and 20 out of 30,000 | 0, 0, 0 | 28,598, 29,614, 30,000 |

| Batch scenario | Original before fresh anchor | Original after fresh anchor | Revised in each ordering |
| --- | ---: | ---: | ---: |
| Rapid old queues requesting restart | 0 / 348 | 14 / 348 | 0 / 348 |
| Other old queues requesting restart | 0 / 107 | 19 / 107 | **27 / 107** |
| Cadence-matched batched conflicts detected | 0 / 38 | 10 / 38 | 38 / 38 |

The first sweep uses four previous timestamps, nine pause lengths from 10 ms to 120 s, and five source rates from 5 to 120 Hz. It tries six origins and keeps offsets strictly beyond 30 s with a 1 µs numerical margin. Each of eight ticks carries three copies. The six controls cover duplicates, compressed deliveries, two old packets, near-boundary reports, normal traffic and repeated future reports. Every control ends with a healthy timestamp.

The batch challenge repeats each case both before and after a fresh anchor. It drains four groups of 2–8 old ticks at 5–240 Hz with 13 intergroup gaps and three copies per tick. Rapid drains take less than half the source span measured between first copies. Positive cases use eight groups advancing at the source cadence, with three groups fitting in the one-second confirmation window. The jitter challenge uses a fixed seed, 1,000 traces per combination of six rates and five jitter amplitudes from 0 to ±10 ms. Deliveries stay ordered.

**Tradeoff.** Applying the new post-pause check without grouping triggered 14 rapid drains and detected only 10 of 38 genuine batched conflicts. Grouping with the normal proportional tolerance triggered 40 of 107 other old queues and detected 29,251 jittered conflicts within five reports. The fixed 10 ms allowance reduced those false requests to 27 at the cost of slower confirmation under jitter. A queue released near source cadence can still mimic a changed epoch and consume the coordinator's automatic restart. Differences of 30 s or less, sparse updates and larger jitter can delay or prevent detection. Device validation should exercise backgrounding, reconnects, recording boundaries and restart failures.

## Reproduce

Run from the repository root on macOS with Xcode. The comparison extracts the same standalone clock type from each revision to isolate it from app changes. The first file is the version before the fix.

```sh
set -eu
scratch=$(mktemp -d "${TMPDIR:-/tmp}/fieldanchor-clock.XXXXXXXX")
sourceFile=BoxFieldLab/Core/Tracking/LiveTracking.swift
git show "ff51e51:$sourceFile" > "$scratch/old.swift"
sed '/^enum SensorEvent/,$d' "$scratch/old.swift" > "$scratch/before.swift"
sed '/^enum SensorEvent/,$d' "$sourceFile" > "$scratch/after.swift"
for version in before after; do
    xcrun swiftc -swift-version 6 -warnings-as-errors -O \
        -module-cache-path "$scratch/modules" "$scratch/$version.swift" \
        Tools/ClockRecovery.swift -o "$scratch/$version"
    echo "$version"
    "$scratch/$version"
done
xcrun swift test --scratch-path "$scratch/tests" --filter 'SensorClockRecoveryTests|ProviderPauseTests'
```
