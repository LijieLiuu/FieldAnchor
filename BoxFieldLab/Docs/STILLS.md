# Freeze one stereo pair

At 4.500 s in [Solar & Lunar](STEREO_LAB.md), **Matches → Freeze** encodes pair 121. The two views come from the same decoded sample. **Export → Inspect stereo** instead creates a picture from the current virtual camera and reconstruction. A measured movie may have no pose data to reconstruct.

![Original movie, HEIC and 16 times absolute error at the largest channel change](Images/Freeze.png)

The Xcode target and the Mac app built with the published lab movie include **? → Pair 121 photo**. This opens the saved standard HEIC with the usual import validation. It does not replace the active take. The flat inspector can still compare the eyes if the device supports stereo HEIC decoding but only the base layer of the movie. Its camera is external to the FieldAnchor replay, so metric depth and immersive presentation stay unavailable for this file.

## Rehearse in a minute

1. Open [the supplied calibration movie](Media/Solar-Lunar.mov). Choose **Timing → Peak → Matches → Freeze** on a machine with stereo decoding and a HEIC encoder. The frame number is one-based. PTS is the presentation timestamp of that sample.
2. Compare **Movie**, **HEIC** and **Difference**. The amber marker follows the largest single channel change in the chosen eye. The three 32 × 32 patches share the same coordinates and clamp to the raster near an edge. The difference image amplifies absolute changes 16× and clips to 255. The measurements use the unamplified differences. Try both eyes.
3. On the Mac used here, the left eye of this pair had RGB PSNR **41.5 dB** and peak **44/255** at (1054, 472). **Max detail** gave **52.7 dB** and **2/255** at (9, 27). The stereo file grew from 0.43 to 1.01 MiB. [Standard](Media/Solar-Lunar-121.heic) · [Max detail](Media/Solar-Lunar-121-Max.heic).
4. **Back** restores the selected movie pair. **Save HEIC** hands the reviewed bytes to the system file exporter. Reopen a saved file to inspect its calibration and matches. The standalone file contains neither the original PTS nor a reference to the take. The two supplied files are separate examples from this run.

## The conversion contract

- [StereoStill](../Core/Rendering/StereoStill.swift) retains the scoped asset, original file stamp, integer sample index, rational PTS and pair. The decision comes from the tagged decoder. A single base view, a preview layer, a partially loaded pair, a timing-only request and a slider drag cannot create a still. The file number, byte count and modification date are checked around conversion. These detect ordinary replacements and edits. They cannot authenticate a movie.
- The inspector owns its own decode gate. Changing quality or eye invalidates the corresponding comparison. A task checks cancellation and selection before publishing. Only the photo for the selected quality can reach Save. The read-only movie and shared pose session are independent of this export. The [window owner](../App/StudioFiles.swift) arbitrates overlapping document operations.
- [Image I/O](https://developer.apple.com/documentation/imageio/writing-spatial-photos) writes a new stereo group and two camera records. The left camera is primary at the origin. The right camera is translated by the positive baseline along X in meters. For a centered rectilinear projection, `f = width / (2 tan(horizontalFOV / 2))`. The movie declares micrometers and thousandths of a degree. Preserve the signed integer disparity adjustment in ten-thousandths of the width. Do not shift the input pixels.
- [SpatialPhoto](../Core/Rendering/SpatialPhoto.swift) verifies both decoded camera models, dimensions, adjustment and grouping after encoding. The camera tolerance is under 0.001 pixel in focal length and 1 µm in baseline. No source metadata dictionary is forwarded. The tests inspect forbidden metadata including location and timestamps. **The pixels can still identify people, places or screens.**
- Keep the input upright, full aperture, square-pixel SDR and compatible with the [movie reader](STEREO_LAB.md). The captured pair is converted to 8-bit sRGB. Freeze rejects explicit per-lens calibration, HDR and unsupported transfer tags. Ordinary photo imports allow matching 8-bit sRGB or Display P3 eyes, require no alpha or auxiliary images, and bound file size at 16 MiB. A tagged 8-bit PQ or HLG file and a gain-mapped photo are rejected even if the default decoder can produce an SDR image.
- For external photos the supported model is two equal, centered, parallel pinhole cameras, 320–1920 pixels wide, 180–1920 high, ≤2,073,600 pixels per eye. Focal length spans 0.5–3 image widths, baseline 1–100 mm and adjustment ±5%. The virtual renderer's optics are reserved. A coincident camera can be excluded. The inspector withholds metric depth and spatial presentation for external profiles. A compatible virtual profile is a geometry test and makes no authorship guarantee.
- Before and after encoding, eight or more mutual matches with ≥60% showing the same vertical direction by at least two pixels, or ≥60% with horizontal disparity below −1 px, block conversion. These are review heuristics. A real scene can have negative disparity. Fewer than eight matches or under 25% coverage on either pair prompts a warning. Neither passing nor abstaining certifies a comfortable viewing experience. Device checks remain in the [hardware protocol](HARDWARE_VALIDATION_CHECKLIST.md).

## What changes when quality changes?

The offline test used the same M2 Pro running macOS 26.7.3. It covered 842 source pairs in four movies. There are three distinct scenes because both bitrates of Solar & Lunar use the same generated sequence. The [Apple sample](https://developer.apple.com/documentation/avfoundation/processing-spatial-video-with-a-custom-video-compositor) provides a separate 1280 × 1280 camera sequence. Only numerical results from that movie are included.

The app measures one eye's **RGB** PSNR over all three channels. The table measures **luma** formed from 8-bit sRGB values with weights 0.2126, 0.7152 and 0.0722. Pool squared error over both eyes and every pair of one clip, then compute `10 log10(255² / MSE)`. The two scores answer different questions. Neither estimates perception or radiometric accuracy.

| Movie | Pairs | Pooled luma PSNR in dB at 0.8 / 0.95 / 1 | Median stereo bytes at 0.95 → 1 | Identical match coordinates at 0.95 → 1 |
|---|---:|---:|---:|---:|
| [Apple sample](Measurements/still-apple.csv) | 122 | 45.73 / 52.45 / 57.51 | 1,125,077 → 2,663,021 | 4,094 → 4,215 of 4,365 |
| [Hidden stop](Measurements/still-stop.csv) | 240 | 50.79 / 54.34 / 56.21 | 264,365 → 608,111 | 5,122 → 5,476 of 5,603 |
| [Solar & Lunar, 6 Mb/s](Measurements/still-solar-6.csv) | 240 | 47.54 / 52.48 / 57.00 | 440,452 → 1,033,457 | 35,221 → 36,650 of 37,838 |
| [Solar & Lunar, 14 Mb/s](Measurements/still-solar-14.csv) | 240 | 47.44 / 52.38 / 57.05 | 448,696 → 1,052,196 | 36,120 → 37,788 of 38,890 |

Quality 1 beat 0.95 in luma PSNR for all 1,684 corresponding eyes. The number of unchanged matches increased in 703 pairs, tied in 110 and fell in 29. Across the four movies it rose from 80,557 to 84,129 of 86,696 source matches. A match counts only when the left and right pixel coordinates all agree. This tests the stability of the matcher after another lossy encode. It provides no ground truth for those disparities.

Image I/O reported 4:2:0 for both lower settings and 4:4:4 for quality 1 on this configuration. The size increase was over 2×. Keep 0.95 as the default and expose quality 1 as a choice. The encoder may behave differently on other systems. Compatibility with Photos and a physical headset needs testing.

All 2,526 conversions preserved the checked calibration. The maximum intrinsic matrix difference was below 0.00000026 pixel. Each output had lower pooled luma error against the selected pair than against flipped eye order or its immediate predecessor (successor for the first pair). **The smallest neighbor margin was only 0.01452 dB.** Nearly static pictures are poor identifiers. The file, tags and PTS establish identity. Similarity is only a cross-check. None of these conversions triggered the directional review rule. Forty source pairs met the sparse warning rule. The deliberately shifted test in [the stereo lab](STEREO_LAB.md) is separate.

## Reproduce

With Xcode and macOS 26+, use a new output directory. The short form samples up to nine pairs. The full sweep rotates the encoding order at each index and warms up all three settings. Check the command status before consuming any CSV.

```sh
lab=$(mktemp -d)
clip=BoxFieldLab/Docs/Media/Solar-Lunar.mov
bash Tools/frame-photo-benchmark.sh "$clip" > "$lab/sample.csv"
bash Tools/frame-photo-benchmark.sh --all --quality sweep "$clip" > "$lab/solar.csv"
python3 Tools/audit-results.py
```

[FramePhotoBenchmark.swift](../../Tools/FramePhotoBenchmark.swift) compares AVFoundation's camera description to the individual HEIF records independently of the application's parser. It encodes in memory even for diagnostic cases and records the review decision. It times the encode including metadata validation, then ordinary reopen including correspondence. File access, selecting and decoding the original, scoring and display are outside those timers. This is a throughput experiment. The [interactive comparison study](PHOTO_COST.md) measures a separate path. Restore the other inputs using [the lab instructions](STEREO_LAB.md). The standalone audit checks the stored tables without reading any movies.
