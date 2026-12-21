# Rigid reference geometry

A stationary object can have a moving pin if the app rescales the field on each bounds update. A rigid take stores one center and extent. The live field, hit tests and recorder now share the first valid geometry for the active identity. The pose still updates on every accepted observation.

## Results

The [paired sweep](Measurements/reference-drift.csv) holds the transform still and changes only reported geometry. Each policy sees the same events, filtered pose, screen point and decoded take. A movement counts above 1 µm. Distances are Euclidean maxima. The last column measures successful picks in normalized field coordinates. Misses are reported separately.

| Bounds | Placement | Cases | Moved | Missed picks | Live shift (mm) | Live vs replay (mm) | Pick error |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Fixed | Either | 108 each | 0 | 0 | <0.00001 | <0.00001 | <0.000001 |
| Changing | Latest report | 1,296 | 1,296 | 108 | 31.073 | 31.073 | 0.180278 |
| Changing | Acquisition | 1,296 | 0 | 0 | <0.00001 | <0.00001 | <0.000001 |

The simpler regression test uses (0, 1.2, 0). A Y shift of 0.5 or 9 mm changes the old pin position by 1.7 or 30.6 mm. The sweep adds an X offset to exercise the edge of the section.

All 108 misses occurred at −9 mm along Y. The earlier rule maps the original point to (0.3375, 1.4125) in the resized section. Its radius becomes 1.45226, just outside the 1.45 pick limit. The controls keep the original radius of 1.23693. This deliberately sensitive pin illustrates a boundary failure. These counts describe a constructed grid, with no estimate of how often ARKit changes bounds.

## Method

The [Swift probe](../../Tools/ReferenceDrift.swift) starts with center (−3, 81, 1) mm, extent (80, 162, 12) mm and a pin at normalized position `p` = (0.3, 1.2, 0). Each second report shifts the center by `d` along one unit axis `u` and changes height by `2d`. Height remains the longest dimension. For a stationary rigid pose, the earlier rule moves the pin by `|d| ‖u + 2p‖`. Rotation preserves this length. The probe checks that formula and the zero-shift prediction for the acquisition rule to 0.001 mm. A center-only or size-only perturbation would have a different displacement.

- The grid covers X, Y and Z with −9, −0.5, +0.5 and +9 mm changes, plus one unchanged control. Each is crossed with three object kinds and recording armed before acquisition or between reports.
- Each row groups 18 configurations. Rotation is −0.5, 0 or +0.5 radians about normalized (0.4, 1, −0.5). Report intervals are 60, 300 and 1,000 ms. Both orientation settings are exercised. Phones retain tilt under both. All kinds share the same synthetic dimensions. Configurations are correlated.
- The transform's translation is (0.1, 1.2, −1.1) m. Delivery and source time coincide. Both reports use the same identity, including after tracking expiry. Recording ends 100 ms after the second report. The probe reloads the encoded take and samples the corresponding instant. A 640 × 360 camera faces the original pin from 1 m away. The same pixel is back-projected after the update.
- The `reported` control reconstructs the prior placement and picking rule by giving a standalone state only the current bounds. The `acquired` arm uses the real live sample. Both call the production [FieldProbe](../Core/Rendering/FieldGeometry.swift). This isolates the choice of geometry. A separate check compiled the pre-fix sources and reproduced all 78 control rows at the saved precision.

## What remains live

[TrackingStabilizer](../Core/Tracking/TrackingStabilizer.swift) rejects an invalid first reference before claiming the anchor or timestamp. [Acquisition](../Core/Tracking/TrackedObjectModels.swift) and [take validation](../Core/Tracking/SpatialTake.swift) require center length below 2 m, extent length below 3 m and every dimension above 0.1 mm. A 0.05 mm first extent previously prevented recording even after valid reports. Removal, replacement or a reset permits a new reference. Reacquisition of the same identity retains the original one.

The [RealityKit layout](../Core/Rendering/FieldRenderer.swift), [preview](../Core/Rendering/StagePainter.swift), field probes, center correction and jump gate use the acquisition geometry. Raw overlays and the raw trail use the latest accepted bounds. [Reference occlusion](../Core/Rendering/ReferenceOcclusion.swift) still checks the trained mesh against current measurements. Either center or extent distance of **1 mm or more** vetoes the mask. The sweep does not load a mesh. See the [mask experiment](OCCLUSION.md) for those controls.

An admissible but wrong first estimate can still misplace the entire field until a reset or identity change. This policy assumes a rigid object and a stable anchor coordinate system. Deforming objects, genuine scale updates and physical headset alignment remain outside the experiment. Existing take files require no conversion.

## Reproduce

Use macOS 15 or newer with Xcode and Swift 6. The [script](../../Tools/reference-drift.sh) compiles local sources in a temporary directory. The following optional Python 3 summary prints trials, moved pins and misses, then the three peaks in table order.

```sh
out=$(mktemp)
bash Tools/reference-drift.sh > "$out" && python3 - "$out" <<'PY'
import csv, sys
with open(sys.argv[1], newline="") as source:
    rows = list(csv.DictReader(source))
for fixed in (True, False):
    for policy in ("reported", "acquired"):
        group = [r for r in rows if (r["axis"] == "fixed") == fixed and r["policy"] == policy]
        counts = [sum(int(r[k]) for r in group) for k in ("trials", "moved_over_1um", "missed_picks")]
        peaks = [max(float(r[k]) for r in group) for k in ("peak_shift_mm", "peak_replay_mm", "peak_hit_local")]
        print("fixed" if fixed else "changing", policy, counts, peaks)
PY
xcrun swift test -c release --filter ReferenceBoundsTests
```

The saved CSV used arm64 macOS 26.7.3 and Xcode 27.3. Floating-point residuals near zero can differ across toolchains. The [regression tests](../../Tests/FieldAnchorTests/ReferenceBoundsTests.swift) also exercise invalid acquisition, camera fit, preview pixels and, on a Metal-capable Mac, the RealityKit section and raw overlay.

**One-off engineering checks.** The replay checkpoint stride stayed at 656 bytes, or 5.125 MiB for 8,192 entries. A transient sampled frame grew from 320 to 352 bytes. In eight old/new/new/old rounds of 1.2 million Hidden Stop sample-and-pin calls per run, median times were 159.72 and 159.44 ns, with matching position checksums. Treat the difference as noise. Separately, 180 offscreen 320 × 180 previews across ten built-in scenarios, six times and three views matched byte-for-byte. These Mac checks are outside the CSV and do not measure headset latency, memory pressure or optical accuracy.
