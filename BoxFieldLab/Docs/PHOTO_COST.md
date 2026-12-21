# Cost of reviewing a frozen spatial frame

On the Hidden Stop pair at 1.6 s, the shipped path cut median time for photo analysis and both eye maps by **41.5% at 720p** and **40.7% at 1080p** relative to an independent scalar implementation with ordinary image loading. Analysis through the first completed map took 26.8% and 25.5% less time, respectively. These are elapsed times for a local macOS process. They exclude the user interface and headset display.

## What changed

[Photo analysis](../Core/Rendering/StereoInspection.swift) can retain a bitmap of each decoded eye in its original color space before grayscale matching. Review reuses those pixels for further drawing. Ordinary imports keep the original Image I/O images. [StereoPixelError](../Core/Rendering/StereoStill.swift) compares four pixels per iteration, finds the first maximum in raster order and produces an RGB error map at 16× gain. The peak and root mean square (RMS) use the unamplified differences in 8-bit sRGB code values.

The [independent scalar reference](../../Tools/FrameReviewCost.swift) uses single-channel integer arithmetic, a separate raster loop and a fixed 16× gain. It includes peak coordinates and the same cancellation cadence. This makes the comparison a controlled test of two implementation choices. It does not measure a historical app release.

## Results

[Raw process medians and verification values](Measurements/photo-cost.csv) come from an Apple M2 Pro with 16 GiB of memory running macOS 26.7.3, Xcode 27.3 and Apple Swift 6.4.4. Times are milliseconds. Peak resident set size (RSS) is in MiB. Each cell is the median of four process results.

| Picture | Decoded eyes | Loop | Analyze | Left | Right | Through left | Through both | Peak RSS |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1280 × 720 | Ordinary | Scalar | 28.86 | 13.81 | 13.75 | 42.76 | 56.57 | 74.47 |
| 1280 × 720 | Ordinary | SIMD | 25.50 | 10.39 | 10.05 | 35.46 | 45.44 | 74.60 |
| 1280 × 720 | Resolved | Scalar | 29.95 | 4.54 | 4.47 | 34.42 | 38.77 | 79.00 |
| 1280 × 720 | Resolved | SIMD | 29.67 | 1.62 | 1.67 | **31.28** | **33.10** | 77.28 |
| 1920 × 1080 | Ordinary | Scalar | 42.11 | 23.55 | 23.24 | 65.67 | 88.91 | 120.95 |
| 1920 × 1080 | Ordinary | SIMD | 40.40 | 17.47 | 17.26 | 57.69 | 74.86 | 117.29 |
| 1920 × 1080 | Resolved | Scalar | 46.55 | 9.34 | 9.30 | 56.06 | 65.60 | 112.84 |
| 1920 × 1080 | Resolved | SIMD | 45.47 | 3.51 | 3.38 | **48.92** | **52.70** | 127.07 |

Resolving the eyes accounted for the larger reduction. With the scalar loop retained, total time fell by 31.5% at 720p and 26.2% at 1080p. The SIMD loop saved another 14.6% and 19.7% of the respective resolved totals. The four through-both medians at 1080p ranged from 87.06 to 91.21 ms for ordinary scalar and 48.56 to 57.10 ms for resolved SIMD. Columns use independent medians, so stage values need not add to the totals. Differences in analysis time between loops using the same loading policy illustrate run-to-run variability.

### Memory cost

Each tightly packed RGBX eye occupies 3.52 MiB at 720p or 7.91 MiB at 1080p. The resolved policy retains two such images (7.03 or 15.82 MiB). Either comparison loop uses two more same-sized scratch rasters, reusing one for the map. The previous eye's map stays alive through the switch. These sizes exclude the original movie pictures, grayscale buffers, encoded data, possible copies, framework caches and other allocations.

The median process peak rose by 2.81 MiB at 720p and 6.12 MiB at 1080p from ordinary scalar to resolved SIMD. At 1080p, process peaks ranged from 103.91 to 128.27 MiB and 110.33 to 132.03 MiB, respectively. The ranges overlap. Darwin's `ru_maxrss` includes fixture loading, warm-ups and framework activity. The CSV records this high-water mark before warm-ups and again after measured work, before the final reference check. Subtracting high-water marks cannot isolate a bitmap allocation.

## Measurement and checks

1. Generate the complete eight-second Hidden Stop spatial movie once per width. Freeze frame 48 at 30 fps using the app's standard 0.95 setting. All trials at a given width reuse that movie and HEIC.
2. Launch a fresh process per policy, width and round. Four balanced rounds put each policy in every position once and after every other policy once. Width order alternates. Each process runs three warm-ups and nine measured cycles with a 25 ms pause before each cycle.
3. Start timing after the movie frame and HEIC bytes are in memory. Analyze the HEIC, including calibration checks, decoding and stereo matching. Measure left and right maps sequentially, including their sRGB raster draws. Record cumulative times from the same start. Exclude compilation, movie creation, source decoding, HEIC encoding, pacing and verification.
4. In every process, compare the last two maps byte for byte against freshly analyzed ordinary images and the scalar loop. Check dimensions, bitmap layout, RMS bit patterns, peak values, coordinates, ordered matches and unmatched points. Require stable match counts and numerical results across all iterations and policies. The script emits the CSV only after all 32 processes pass.

The 720p left and right peaks were 22 at (722, 292) and 23 at (644, 230). The 1080p peaks were 25 at (1080, 440) and 23 at (1042, 296). Coordinates start at the upper-left pixel. These comparisons establish agreement on one authored scene at two sizes. They cannot establish perceived fidelity, general content performance or Vision Pro latency.

## Reproduce

Use macOS 26 or later with Xcode and hardware supporting stereo MV-HEVC encoding and decoding plus HEIC encoding. From the repository root, run the [release benchmark](../../Tools/frame-review-cost.sh) while the machine is otherwise idle.

```sh
result=$(mktemp)
bash Tools/frame-review-cost.sh > "$result" && cat "$result"
```

The script uses `-O -whole-module-optimization` and removes its generated media and executable on exit. Timing and encoded pixels can vary with the toolchain, hardware and codec. Compare policies within the same run.
