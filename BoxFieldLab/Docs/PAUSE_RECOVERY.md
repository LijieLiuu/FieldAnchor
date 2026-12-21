# Provider pause and clock recovery

[SensorClock](../Core/Tracking/LiveTracking.swift) compares provider timestamps with host receipt times. A previously shared clock can resume after a long pause with a large offset and no rollback. For example, after a final report at 100 s and a resume at 140 s, a source advancing from 100.01 s at normal speed stays 39.99 s behind. The old check waited for a rollback relative to the last accepted timestamp. These reports instead moved forward and could remain stale indefinitely.

## Policy

- Pause clears pending evidence. Resume establishes a host-time boundary. A clock that was already mapped to another epoch still requires a new subscription immediately.
- Until the first accepted report, an absolute source-to-receipt difference over 30 s requires sustained evidence before requesting a fresh stream. The clock rejects every conflicting packet, including the one that confirms the transition. It never stamps these poses with delivery time.
- Epoch changes need at least three increasing, distinct reports spanning 20 ms to 1 s. All transitions count at most one delivery per 5 ms. This groups bursts without destroying evidence from a provider that delivers several anchors together. For a resuming clock, source and delivery spans must agree within 10 ms. Widening that tolerance with elapsed time admits more draining queues.
- The first accepted report clears the pending state and restores normal handling of post-boundary reports. Late reports keep their source timestamps for downstream age checks. Pre-boundary packets stay blocked. A large rollback from before the boundary still needs the stricter confirmation because a queue can drain after a fresh report. Duplicate running events leave the boundary unchanged.

## Smaller timing failures

The clock rejects a shared timestamp more than 150 ms ahead even when the difference is too small to infer another epoch. If such reports keep advancing, the coordinator can use its existing single automatic restart. The clock requires at least three independent reports. Both ends of the run must exceed the cutoff by more than 20 ms to qualify after half a second. Otherwise it waits for two seconds of uninterrupted rejection. This separate check allows at most three seconds of evidence and 40 ms of span disagreement, corresponding to ±20 ms arrival jitter. Any valid report clears the run. Persistent trouble on a replacement subscription still needs manual intervention.

Slow delivery alone does not justify a clock reset. A continuously detected object arriving past its configured loss duration for at least half a second shows a dismissible warning. Fresh updates and explicit loss clear that warning. The first pose of a recording must still be tracked on delivery, matching the Record button's check. A late pose leaves the request armed until its original two-second deadline. After capture starts, delayed reports within the take format's limits retain their original timestamps, including intervals when the pose has already expired.

## Synthetic results

The [probe](../../Tools/ClockRecovery.swift) measures restart requests by the clock. It cannot establish that a headset actually paused its clock or that ARKit successfully restarted a subscription. Counts are deterministic test cases, with no estimate of real-world frequency.

| Scenario | Before `ff51e51` | Revised |
| --- | ---: | ---: |
| Sustained conflicts requesting restart | 535 / 820 | 820 / 820 |
| Conflict packets admitted | 0 | 0 |
| False requests in original controls | 0 / 1,080 | 0 / 1,080 |
| Pre-resume packets admitted or next healthy report blocked in controls | 0 | 0 |
| Jittered conflicts detected by reports 5, 8 and 20 out of 30,000 | 0, 0, 0 | 28,598, 29,614, 30,000 |
| Future timestamps requesting restart, six rates and six skews | 0 / 36 | 36 / 36 |
| Requests with nominal leads through 150 ms and jitter | 0 / 75,000 | 0 / 75,000 |
| Requests within one second at a 500 ms lead and jitter | 0 / 15,000 | 15,000 / 15,000 |

| Batch scenario | Original before fresh anchor | Original after fresh anchor | Revised in each ordering |
| --- | ---: | ---: | ---: |
| Rapid old queues requesting restart | 0 / 348 | 14 / 348 | 0 / 348 |
| Other old queues requesting restart | 0 / 107 | 19 / 107 | **27 / 107** |
| Cadence-matched batched conflicts detected | 0 / 38 | 10 / 38 | 38 / 38 |

The first sweep uses four previous timestamps, nine pause lengths from 10 ms to 120 s, and five source rates from 5 to 120 Hz. It tries six origins and keeps offsets strictly beyond 30 s with a 1 µs numerical margin. Each of eight ticks carries three copies. The six controls cover duplicates, compressed deliveries, two old packets, near-boundary reports, normal traffic and repeated future reports. Every control ends with a healthy timestamp.

The batch challenge repeats each case both before and after a fresh anchor. It drains four groups of 2–8 old ticks at 5–240 Hz with 13 intergroup gaps and three copies per tick. Rapid drains take less than half the source span measured between first copies. Positive cases use eight groups advancing at the source cadence, with three groups fitting in the one-second confirmation window. The jitter challenge uses a fixed seed, 1,000 traces per combination of six rates and five jitter amplitudes from 0 to ±10 ms. Deliveries stay ordered.

**Tradeoff.** Applying the new post-pause check without grouping triggered 14 rapid drains and detected only 10 of 38 genuine batched conflicts. Grouping with the normal proportional tolerance triggered 40 of 107 other old queues and detected 29,251 jittered conflicts within five reports. The fixed 10 ms allowance reduced those false requests to 27 at the cost of slower confirmation under jitter. A queue released near source cadence can still mimic a changed epoch and consume the coordinator's automatic restart. Sparse updates, intermittent valid timestamps and larger jitter can delay or prevent detection. Device validation should exercise backgrounding, reconnects, recording boundaries and restart failures.

The future-timestamp trials use 5–120 Hz with fixed leads from 151 ms to 29.9 s. A healthy report immediately before the confirmation threshold passed in all 36 controls. The jitter trials run three seconds at five rates with ±4, ±10 or ±20 ms noise. In an exploratory version with only a half-second threshold, 257 of 1,000 trials at 5 Hz, 149 ms lead and ±10 ms noise requested a restart. The longer wait near the cutoff prevents those requests in this sweep. These are development cases, so other timing distributions may behave differently.

### Inferred offsets

Two bursts previously changed an inferred offset when three 120 Hz reports arrived at 0, 0.1 and 20 ms. Counting independent delivery intervals blocks this transition until further evidence arrives. Separate trials start with a biased initial offset and measure how often a genuine correction still completes. Each row contains 150,000 streams across five rates, both signs of inferred offset and a return to a shared clock.

| Arrival jitter | Original misses by report 12 | Revised misses by report 12 |
| --- | ---: | ---: |
| ±2 ms | 0 | 0 |
| ±4 ms | 0 | 0 |
| ±8 ms | 582 | 317 |
| ±12 ms | 3,258 | 2,376 |

At ±4 ms, all streams recovered by report five. Higher jitter can still delay recovery. The live tests also cover successful late recovery within the recording deadline, notice dismissal, explicit loss and replay of a sustained 800 ms delivery delay.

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
