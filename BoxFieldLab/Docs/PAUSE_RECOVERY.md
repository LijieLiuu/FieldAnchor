# Provider pause and clock recovery

[SensorClock](../Core/Tracking/LiveTracking.swift) compares provider timestamps with host receipt times. A previously shared clock can resume after a long pause with a large offset and no rollback. For example, after a final report at 100 s and a resume at 140 s, a source advancing from 100.01 s at normal speed stays 39.99 s behind. The old check waited for a rollback relative to the last accepted timestamp. These reports instead moved forward and could remain stale indefinitely.

## Policy

- Pause clears pending evidence. On a shared clock, resume requires a timestamp at least as new as the host boundary and strictly newer than the pre-pause sensor maximum. A clock that was already mapped to another epoch still requires a new subscription immediately.
- Until the first accepted report, an absolute source-to-receipt difference over 30 s requires sustained evidence before requesting a fresh stream. The clock rejects every conflicting packet, including the one that confirms the transition. It never stamps these poses with delivery time.
- Epoch changes need at least three increasing, distinct reports spanning 20 ms to 1 s. All transitions count at most one delivery per 5 ms. This groups bursts without destroying evidence from a provider that delivers several anchors together. For a resuming clock, source and delivery spans must agree within 10 ms. Widening that tolerance with elapsed time admits more draining queues.
- The first accepted report clears the pending state and restores normal handling of post-boundary reports. Late reports keep their source timestamps for downstream age checks. Pre-boundary packets stay blocked. A large rollback from before the boundary still needs the stricter confirmation because a queue can drain after a fresh report. Duplicate running events leave the boundary unchanged.

## When the sensor is ahead at resume

The shared-clock policy tolerates a lead of up to 150 ms. In a [regression test](../../Tests/FieldAnchorTests/ProviderPauseTests.swift), the clock accepted object A at sensor time 100.090 s and receipt time 100.000 s. A pause cleared the filter. At resume, 100.040 s, a duplicate of A was **newer than the host boundary**. It acquired the empty filter and kept B from taking over, even when B later reported at 100.200 s.

The new inclusive floor is `max(resumeHost, newestSensor.nextUp)`. Freezing it once keeps a second anchor at the first new tick eligible. Updating the floor on each report would suppress legitimate same-time removal and takeover. Only accepted clock samples advance the sensor maximum. A rejected spike cannot force the clock far into the future.

| Independent alternatives from the same paused state | [Prior clock](https://github.com/LijieLiuu/FieldAnchor/blob/86454d45fbdd9e310930345c403fa026b2114bd5/BoxFieldLab/Core/Tracking/LiveTracking.swift) | Frozen floor |
|---|---:|---:|
| Exact replay of the last timestamp admitted | 1,984 | 0 |
| Previous representable timestamp admitted | 1,860 | 0 |
| New reading timestamped precisely at resume blocked | 0 | 1,984 |
| First timestamp satisfying both requirements blocked | 0 | 0 |
| Second event at that eligible timestamp blocked | 0 | 0 |
| Restart requested | 0 | 0 |

The [probe](../../Tools/ClockRecovery.swift) crosses four host origins with 33 leads (−10 through 150 ms) and 41 gaps (0 through 200 ms), both in 5 ms steps. That makes **5,412 deterministic cases** per alternative. The existing conflict, backlog, jitter and settling counts were unchanged in the comparison with `86454d4`.

**Tradeoff.** When two observations share a timestamp, time alone cannot distinguish a queued duplicate from a new measurement. We prefer waiting for evidence that the source clock advanced. A genuine one-shot event at or behind the former maximum may be lost. The allowed lead bounds the timestamp overlap, with no wall-time guarantee if new reports stop. A timestamp rejected before the pause is outside this guarantee and can become eligible later. Neither the lead distribution nor this failure has been measured on a physical headset.

The [coordinator](../Core/Tracking/TrackingCoordinator.swift) also stops an active session if its [session event stream](https://developer.apple.com/documentation/arkit/arkitsession) ends unexpectedly. Permission and running-state updates would otherwise be unavailable. Session identity and cancellation checks keep an old stream's termination from stopping a replacement.

## Reproduce session replacement without a headset

The [coordinator](../Core/Tracking/TrackingCoordinator.swift) can lose ownership in a synchronous callback as well as across an `await`. When a report realigns the clock the coordinator interrupts its client. The client can immediately stop tracking and start a different session. Looking up the current receiver after that call could give the old report to the new session. The coordinator rechecks the session after the callback. The shipping app clears its live state in that callback. A client that also replaces the session is a deliberate test of the contract.

On macOS with Xcode run the [scripted checks](../../Tools/Coordinator/verify.py) from the checkout root. The first command also works in a source archive. The comparison needs local Git history for both earlier revisions.

```sh
python3 -B Tools/Coordinator/verify.py
python3 -B Tools/Coordinator/verify.py --compare --repeat 25
```

| Scripted event | [Initial](https://github.com/LijieLiuu/FieldAnchor/tree/86454d45fbdd9e310930345c403fa026b2114bd5) | [After resume and stream fixes](https://github.com/LijieLiuu/FieldAnchor/tree/21fb0be16479e70998e0d74b54cc7b689d8cd10d) | [After callback guard](https://github.com/LijieLiuu/FieldAnchor/tree/e42520fba79fb9b898beefaaef0be3d8b44bdca1) |
|---|---|---|---|
| Pre-pause timestamp repeats | Old anchor acquired | Fresh anchor acquired | Fresh anchor acquired |
| Session events finish while recording | Still recording | One interruption, take retained | One interruption, take retained |
| Replace the session inside clock realignment | Old pose reaches new owner | Old pose reaches new owner | Only the new pose arrives |

The [15 scenarios](../../Tools/Coordinator/Scenarios.swift) include a delayed authorization or run completion, two queued updates during replacement, denial, revocation, both sequences finishing and one automatic restart. Each of 25 fresh processes per revision had to meet that revision's expectations and yield the same [trace](Measurements/coordinator.txt). Earlier revisions pass this check **by reproducing the defects**.

The test compiles the tracking, recording and replay code. In a temporary copy of the coordinator it replaces the ARKit and QuartzCore imports with [stand-ins](../../Tools/Coordinator/SimulatedAR.swift) and appends a read-only way to wait for the tasks. A manually controlled single provider supplies fixed geometry and relative times. Sequencing tests cover the chosen actor orderings. Authorization prompts, timestamp behavior, sensor precision and actual stream termination still require device tests.

## Smaller timing failures

The clock rejects a shared timestamp more than 150 ms ahead even when the difference is too small to infer another epoch. An established offset can also make a new source unusable. For example, after mapping 1 s to 501 s, a replacement provider 300 ms ahead of the host fails under both the old offset and the shared clock. Jitter near a 30 s lead can switch the reason for rejection every tick.

The clock tracks a separate run of rejected future reports across these switches. It can only request the coordinator's single automatic restart. It cannot change the offset or admit a pose. A pause, an accepted report or a rejection outside the future window clears the run. Strong evidence for an epoch change can still act independently.

- Require at least three independent increasing reports in a window of at most three seconds. Allow 40 ms disagreement between source and delivery spans, corresponding to ±20 ms arrival jitter. An inconsistent tick within a second of a matching tick contributes no evidence and leaves the run intact. A longer run of mismatches starts a new window.
- For a shared clock, both ends must lead by more than 190 ms to request a restart after half a second. That leaves a full 40 ms of possible jitter above the 150 ms cutoff. Otherwise, including any inferred offset, wait for two seconds of sustained rejection. Persistent trouble on a replacement subscription still needs manual intervention.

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
| Future timestamps requesting restart, six rates and nine skews | 0 / 54 | 54 / 54 |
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

The future-timestamp trials use 5–120 Hz with fixed leads from 151 ms to 29.9 s, including 175, 190 and 191 ms. A healthy report in place of the threshold-crossing packet passed in all 54 controls. The jitter trials run three seconds at five rates with ±4, ±10 or ±20 ms noise. In an exploratory version with only a half-second threshold, 257 of 1,000 trials at 5 Hz, 149 ms lead and ±10 ms noise requested a restart. The longer wait near the cutoff prevents those requests in this sweep. These are development cases, so other timing distributions may behave differently.

### Rejection across epoch boundaries

The intermediate version `dd1280a` already detected persistent future reports on a shared clock. It could stall with an inferred offset, or when the rejection reason alternated. Its fast path used a 20 ms margin.

| Challenge | Original `ff51e51` | Intermediate `dd1280a` | Revised |
| --- | ---: | ---: | ---: |
| No output and no request in 30 s, 120 streams | 48 | 35 | 0 |
| Requested a restart in the same streams | 68 | 82 | 117 |
| Restart before lead settles, 550–900 ms, 12,150 streams | 0 | 103 | 0 |
| Restart before lead settles, 925–1,200 ms, 9,720 streams | 0 | 777 | **133** |

The boundary probe starts with offsets of +500, 0 and −500 s. It tries ten new leads from 151 ms to 31 s, including both sides of 30 s, with alternating delivery offsets of 0, ±1, ±19 and ±21 ms. It sends up to 150 reports at 5 Hz. An output only shows that the stream advanced. A request only shows that the clock asked for recovery. Neither establishes tracking accuracy or a successful restart.

The settling probe starts with a shared clock and decreases the lead linearly from 155–600 ms to 149 ms over a whole number of ticks at nine rates. The larger margin protects short recoveries at the cost of waiting up to two seconds for persistent 171–190 ms leads. Slowly settling clocks can still consume a restart before the next usable timestamp.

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

Run from the repository root on macOS with Xcode. The comparison extracts the standalone clock type from each revision to isolate it from app changes.

```sh
set -eu
scratch=$(mktemp -d "${TMPDIR:-/tmp}/fieldanchor-clock.XXXXXXXX")
sourceFile=BoxFieldLab/Core/Tracking/LiveTracking.swift
git show "ff51e51:$sourceFile" > "$scratch/old.swift"
git show "dd1280a:$sourceFile" > "$scratch/intermediate.swift"
git show "86454d4:$sourceFile" > "$scratch/previous.swift"
sed '/^enum SensorEvent/,$d' "$scratch/old.swift" > "$scratch/before.swift"
sed '/^enum SensorEvent/,$d' "$scratch/intermediate.swift" > "$scratch/middle.swift"
sed '/^enum SensorEvent/,$d' "$scratch/previous.swift" > "$scratch/short.swift"
sed '/^enum SensorEvent/,$d' "$sourceFile" > "$scratch/after.swift"
for version in before middle short after; do
    xcrun swiftc -swift-version 6 -warnings-as-errors -O \
        -module-cache-path "$scratch/modules" "$scratch/$version.swift" \
        Tools/ClockRecovery.swift -o "$scratch/$version"
    echo "$version"
    "$scratch/$version"
done
xcrun swift test --scratch-path "$scratch/tests" --filter 'SensorClockRecoveryTests|ProviderPauseTests'
```
