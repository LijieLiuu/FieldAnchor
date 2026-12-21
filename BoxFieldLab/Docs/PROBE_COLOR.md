# Why did the A change color?

A single failed pixel comparison raised a question about rendering under load. An optimized Mac test of [the earlier painter](https://github.com/LijieLiuu/FieldAnchor/tree/7248ea21090d9469f99c7c9272abfee302b88da7) found different direct and cached images on the first fading frame of Phone lift. The log identified the camera, time and drawing scale. It did **not** record which pixels differed. The tests now report the affected rectangle, the peak position and both colors. We kept the byte-for-byte requirement.

## Find a repeatable failure

At 5.000000 s the simulated tracker loses sight of the object. A previous estimate is still visible. Probe A projects to about (311.45, 281.72) on a flipped, 2×, 640 × 360 Device RGB surface. Its opacity is 0.91308725.

Repeated ordinary camera sweeps stayed clean. For a more targeted test, prime the cache with the left eye and repeat that exact right eye. On a separate bitmap, have a second worker draw either 392 colored dots or 392 strokes per pass. Each worker owns its context. Compare the right eye to the same scene drawn alone. Changing **only** the locking around `CTLineDraw` gave these results on one M2 Pro.

| Neighbor | Different frames before | With text and shapes sharing a lock | Largest channel difference in the first capture |
|---|---:|---:|---:|
| Dots | 2 / 2,600 | 0 / 2,600 | 170 / 255 |
| Strokes | 2 / 2,600 | 0 / 2,600 | 194 / 255 |

![The same 43 pixels of the A change color when the other bitmap draws dots or strokes.](Images/ProbeColors.svg)

The two saved examples have identical reference pixels. Both changes trace the same 43-pixel letter. At (310, 283) the dot case changed BGRA from (50, 39, 35, 255) to (41, 209, 70, 255). The figure plots the [recorded 12 × 12 patches](Measurements/probe-pixels.csv) directly, without interpolation. Device RGB values are a numerical comparison. Their presentation here is illustrative.

This reproduces a specific defect. The original failure had too little information to prove it was the same one. Apple's [Core Text guidance](https://developer.apple.com/documentation/coretext) permits concurrent function calls and advises keeping a layout object within one operation. Each draw here creates and consumes its own line. We observed a cross-context difference and tested how to prevent it. These trials do not identify a framework-internal cause.

## Which calls need protection?

A tempting shortcut is to skip synchronization whenever the font color is opaque. That ignores the surrounding graphics state. In [22 trials per policy](Measurements/probe-context.csv), one worker drew shapes while three drew lettering. We varied global alpha, blend, shadow, clipping, transform and text style. Each trial stopped when the shape worker finished its fixed count. Letter counts therefore differ.

| Bypass rule | Different shape sheets | Different letter sheets |
|---|---:|---:|
| Any opaque foreground | 45 / 12,680 | 249 / 4,984 |
| Opaque captions on an explicitly owned export bitmap only | 0 / 12,680 | 0 / 7,261 |

For example, global alpha 0.6 produced 14 changed shape sheets and 54 changed letter sheets in the first such trial. The [movie writer](../Core/Rendering/TakeMovie.swift) creates a new bitmap with normal blending, unit alpha and no shadow. The narrower exception gave zero differences on 2,950 plain and 600 rendered 1280 × 720 sRGB caption frames. Deliberately violating its precondition by applying alpha 0.6 first produced 2 differences in 550 frames. Locking all the text gave zero in 2,400 under that violation. Keep the default locked for every other caller.

A second control varied the inherited alpha of tiny background tiles. Protecting the vignette's initial rectangle changed the count of affected neighboring shape sheets from 17/580 to 0/580 with that fill alone and 2/580 to 0/580 with the full vignette. Adding an external shadow could affect gradient-only trials too. The [painter](../Core/Rendering/StagePainter.swift) now establishes an opaque stage, normal blend and no shadow inside a saved graphics state. It preserves the caller's geometry and clip. The [direct and cached regression test](../../Tests/FieldAnchorTests/StageDrawingTests.swift) exposed all six combinations of alpha, blend or shadow with the old behavior. It verifies both rendered pixels and state restoration.

## Measure the cost with the shipping painter

The [four-worker driver](../../Tools/ProbeContention.swift) gives each worker a separate, reusable 640 × 360 BGRA bitmap. Before timing, compare serial output across policies. For each workload run six rounds with 200 draws per worker. Alternate which painter goes first. The caption comparison also includes the fully locked version, using all six orders. Wall time includes dispatch, bitmap setup, drawing, flush, byte comparisons and any extra scans for differences. The measured overlap is the intersection of the four worker intervals. It cannot prove simultaneous CPU execution.

- **Pair** uses two probe markers, four camera settings and times from 5.00 to 5.15 s. **Captions** draws complete annotated scenes with no pins.
- **Opaque**, **fading** and **inherited** repeat the marker at its fractional position 392 times on one sheet. The three neighbors draw paths. Inherited uses opaque text with global alpha 0.6. These [stress inputs](../../Tools/ProbeMarks.swift) deliberately bypass the ordinary stage setup. Only 1,200 of the 4,800 draws in each such cell are letter sheets.
- `paths` uses the old painter. `scoped` uses the shipped policy. Each cell below counts differences from the old painter's serial output. The final column is the median of six within-round percentage changes in wall time compared with `paths`.

| Workload | Earlier, [quiet](Measurements/probe-contention.csv) | Earlier, [under load](Measurements/probe-contention-load.csv) | Shipped, both runs | Quiet time change |
|---|---:|---:|---:|---:|
| Pair | 0 / 4,800 | 0 / 4,800 | 0 / 9,600 | +3.17% |
| Captions | 0 / 4,800 | 0 / 4,800 | 0 / 9,600 | +1.69% |
| Opaque | 0 / 4,800 | 0 / 4,800 | 0 / 9,600 | +63.75% |
| Fading | 10 / 4,800 | 75 / 4,800 | 0 / 9,600 | +50.33% |
| Inherited | 5 / 4,800 | 90 / 4,800 | 0 / 9,600 | +49.27% |

The earlier differences were all in the lettering worker. The second run overlapped a separate Thread Sanitizer workload. Treat these counts as schedule-sensitive observations. They do not estimate a viewer's chance of seeing an error.

On the quiet run the median 800-draw pair batches took 1,569.1 ms before and 1,618.7 ms after. Paired changes ranged from +2.05% to +3.58%. Caption batches took 1,739.4 ms before, 1,872.0 ms with all lettering synchronized, and 1,768.5 ms with the scoped exception. The fully locked caption trial cost +7.89% by the paired measure. The large artificial sheet penalty matters if a future scene adds hundreds of labels. Keep layout, projection and image copies outside the critical section. Revisit the drawing strategy before increasing marker density. A FieldAnchor mutex cannot coordinate unrelated calls elsewhere in a process.

## Repeat on macOS

Use a full Git checkout with Xcode and the earlier painter in local history. The tool compiles the two versions into one temporary executable. The sheets and timing driver do not ship in the app.

```bash
bash Tools/preview-benchmark.sh --probes > /tmp/fieldanchor-probes.csv
xcrun swift test --filter StageDrawingTests
python3 -BO Tools/audit-results.py
```

The benchmark exits with 1 on a new mismatch and 2 on a batch with no measurable common interval. Old mismatches can disappear on reruns. The audit checks saved values, orders, overlap and timing arithmetic. The focused diagnostic trials above motivated the reproducible benchmark and used separate test harnesses. No encoder, compositor, headset, display or hardware tracking result follows from these offscreen tests.
