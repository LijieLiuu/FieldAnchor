# Occlusion after anchor replacement

A newly detected object can have a different anchor identifier while using the same trained geometry. Loading that USDZ again delays the depth mask. FieldAnchor now keeps **one disabled mask subject to a fresh bounds check** across anchor changes within the same live provider and presentation. On this Mac, 30 replacements per object went from 30 additional loads to zero. The first load took 151–610 ms across the six original processes and 153–631 ms on the repeat.

## Behavior and lifetime

- [AppModel](../App/AppModel.swift) preserves geometry only when the live identity changes. [FieldRenderer](../Core/Rendering/FieldRenderer.swift) still resets trails, placement state, inspection and visibility. Removing an anchor cancels pending work, disables and detaches the mask, disconnects the pose entity and resets its transform. Repeated ticks without an anchor cannot enable it.
- [ReferenceOcclusion](../Core/Rendering/ReferenceOcclusion.swift) resolves [the optional trained USDZ](https://developer.apple.com/documentation/arkit/referenceobject/usdzfile) on the first eligible tick of each new target. A retained mask must match the presentation owner, object kind and file URL. The source is assumed immutable for one provider session. A changed or unavailable URL invalidates the retained geometry. No cache is shared between providers or stored on disk.
- A structurally usable mesh needs a leaf model, material slots and finite bounds with positive extents. The observed pose determines whether it can enter the scene. On each update the center and extent vectors must each be within 1 mm of their reported counterparts. A returned mask is positioned at the accepted raw transform before reattachment. A predicted transform cannot move it. Rejection, lost tracking, field hiding and incompatible inspection controls suppress it.
- A late load checks cancellation and target identity again after suspension. A newly loaded mask starts disabled until the next eligible scene update. A validated cache hit can reattach on the current eligible tick. Disable, unmount, owner change, interruption, recenter and provider reset release the cache. A long absence during an otherwise active session can keep one detached mesh alive. There is no timer or multi-object pool.

## A wrong first measurement

An error of 2 mm on the first observation left the old loader permanently unavailable for that anchor. A later good observation could revive a previously cached mask, but a cold request dropped its only copy of the geometry. Retrying the disk read on every mismatch would create redundant work without resolving the disagreement.

The loader now records the latest raw center and extents while the USDZ is loading. It keeps a structurally valid candidate **detached** when those values disagree. A later accepted pose with matching bounds can attach the same object in that update. When bounds already match at load completion, the mask still starts disabled. An unavailable file or malformed mesh remains unavailable. A new target or explicit off/on cycle starts a new request.

In the [regression test](../../Tests/FieldAnchorTests/ReferenceOcclusionTests.swift) all three actual meshes failed to recover at `11d9052`. With this change each recovered on the same ID and the same load. The test also sends a correction during loading, reverses those two updates, and attempts recovery while the field is hidden. The asset is real. The observation sequence is synthetic.

A [fresh run after the change](Measurements/occlusion-recovery.csv) retained 93 loads with discard versus 3 with reuse. Median time to ready on replacement was 191.39, 74.76 and 233.87 ms under discard and 2.375, 1.875 and 2.125 µs with reuse for the box, phone and keyboard. Median unchanged-target calls took 417–542 ns across the six processes. These are separate runs and do not isolate the effect of one bounds check.

## Native benchmark

[Numeric results](Measurements/occlusion-relock.csv) from an Apple M2 Pro running macOS 26.7.3 with Xcode 27.3 and an optimized Swift 6 build. Each row compares the same mesh under two reset policies. **Discard** drops the geometry on every identity change. **Reuse** preserves it until the next source and bounds check. Times measure the interval from the update request to observed ready status, excluding the initial load from percentiles.

| Mesh | Discard P50 (ms) | Discard P95 (ms) | Reuse P50 (µs) | Reuse P95 (µs) | Loads including first, discard / reuse |
| --- | ---: | ---: | ---: | ---: | ---: |
| Box | 192.37 | 195.62 | 1.875 | 2.500 | 31 / 1 |
| Phone | 74.40 | 76.31 | 1.834 | 2.042 | 31 / 1 |
| Keyboard | 235.02 | 240.99 | 1.833 | 2.084 | 31 / 1 |

A second run in the same order measured discard medians of 196.46, 74.22 and 237.47 ms and reuse medians of 1.792, 1.833 and 1.792 µs for Box, Phone and Keyboard respectively. The original CSV contains the first run before cold recovery was added.

The initial synchronous call took a median 3.42–3.79 µs for replacement requests under discard. Most elapsed time came after scheduling the asynchronous load. A ready result still needs the scene to render it. Unchanged-target calls had a median 417 ns under both policies in this run. These entity measurements exclude the renderer's other work, real ARKit updates, Metal drawing and display presentation. They cannot establish frame time, optical alignment or Vision Pro latency.

## Memory and validation

The probe verifies that one mask survives a reuse reset with no parent and no enabled depth output, then verifies that its weak reference clears after disable. Device allocation counters rose from the warmed process by 25.91 MiB for Box, 4.86 MiB for Phone and 8.50 MiB for Keyboard in reuse runs. The counters remained elevated after the entity released. The CSV includes physical footprint and Metal allocation snapshots, taken 500 ms after each stage. They include framework initialization, temporary buffers and allocator behavior. They cannot identify memory owned exclusively by the mask and should not be added together.

The [native tests](../../Tests/FieldAnchorTests/ReferenceOcclusionTests.swift) exercise all three packaged assets, repeated loss ticks, changed URLs and owners, changed kinds with identical bounds, mismatched reported bounds followed by valid bounds, rejected updates, canceled tasks and full resets. The Swift sources also passed a type check against XROS 27.3 for the visionOS 2 deployment target. Hardware validation remains necessary. With a trained object, observe the mask at a silhouette edge during removal, replacement, reference switch and recenter. Compare accepted raw placement with the visual overlay, and inspect memory after closing the space.

## Reproduce

Run on a Metal-capable Mac with the selected Xcode. The [script](../../Tools/occlusion-benchmark.sh) extracts only the two required files from each local reference into a temporary directory and cleans up on exit. The [probe](../../Tools/OcclusionBenchmark.swift) runs a fresh process per mesh and policy, warms RealityKit with a generated box, then performs one initial load and 30 replacements. Each replacement has two resets and three intervening nil-anchor ticks. Both policies perform 31 source lookups and 775 timed unchanged updates. The probe polls asynchronous completion using a requested 100 µs sleep, records monotonic nanoseconds and reports nearest-rank percentiles. Scheduling noise and system file caches vary across runs.

```bash
swift test --filter 'ReferenceOcclusionTests|RealityKitTests'
bash Tools/occlusion-benchmark.sh > /tmp/fieldanchor-occlusion.csv
```
