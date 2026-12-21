# Did the time change, or did the color conversion change?

[One tick in the app](FRAME_WINDOWS.md) · [Native experiment](../../Tools/SlideColor.swift) · [Recalculate the numbers](../../Tools/slide-color.py) · [Raw records](Measurements/SlideColor)

A frame selection test failed even when the requested start, reported start and decoded picture agreed. The peak difference was **one 8-bit level**. Allowing a small error would have hidden the source. We kept the zero-difference test and examined the two conversion paths.

## Isolate one variable

On an M2 Pro with macOS 26.7.3 we decoded all 180 frames of the shipped [motion example](Media/Slide-60.mov) in order. At each exact presentation start we also requested an image with both tolerances zero. Each pair of comparisons below uses **the very same generated image**. At index 0 the generator supplied a Core Media 709 image. The movie reader's output had already been converted to sRGB.

| Path from the generated image | Matches out of 180 | Changed R, G or B values | Peak | RMS in 8-bit levels |
|---|---:|---:|---:|---:|
| A · draw directly into an sRGB RGBX bitmap | 0 | 20,381,376 | 1 | 0.202371 |
| B · first materialize sRGB RGBA8 with Core Image, then draw | 180 | 0 | 0 | 0 |

Each path compares **497,664,000** color values with the sequential decode, excluding the unused fourth byte. We set that byte to 255 in a copy for the [opaque RGBA digest comparison](Measurements/SlideColor/hashes.csv). All reader and B images matched the independent [Slide proof](Measurements/slide-reference.csv). The direction of the difference alone cannot identify which conversion is closer to an ideal colorimetric reference.

**Negative control.** Compare each image after the first with its predecessor. Every comparison differed, with peaks between 225 and 255. The same test on the eight live example requests matched the reported pictures through path B. It still found the intended picture wrong for the four displaced default replies on this machine. A future decoder could choose different pictures.

## Cost of the choice

Three processes each performed 16 excluded warm-up pairs followed by 180 pairs and their immediate repeats. The order alternated by index and reversed on the repeat. The timer covers preparation and an offscreen bitmap draw with a readback. It excludes fetching the image, hash computation, pixel comparison, SwiftUI and presentation.

| Operation, first pair | Median over 540 pairs | Nearest-rank p95 |
|---|---:|---:|
| B conversion alone | 2.039 ms | 2.319 ms |
| A through draw | 2.408 ms | 2.667 ms |
| B through draw | 2.406 ms | 2.687 ms |
| Paired B minus A through draw | +0.007 ms | +0.363 ms |

The median paired difference was **−0.140 ms in AB order** and **+0.198 ms in BA order**. Order also tracks frame parity. On immediate repeats, median times were **0.363 ms for A** and **2.279 ms for B**. The experiment redoes the conversion in B. Input reuse and prior work can influence the draw. A separate three-process check reproduced every pixel and hash row, while the median first-pair difference changed sign. There is no defensible speedup here.

## Engineering decision

[PictureRequests](../Core/Rendering/PictureRequests.swift) now uses the [movie reader's conversion](../Core/Rendering/MovieFrame.swift) once per returned image, off the UI thread. The view reuses the converted image while the panel is open. This keeps the two paths comparable without changing the media, thumbnail selection, or playback. The experiment covers one opaque SDR file. It does not measure HDR behavior, display color accuracy, energy, headset latency or frame rate.

The probe keeps five likely reference images. If the generator chooses a different index, one further sequential pass checks every digest and collects just the missing pictures. A mismatched second pass invalidates the experiment.

## Reproduce

Python 3.8+ can audit the checked-in records without decoding. Each timing file represents one process. The three generated pixel and hash tables were identical, so one copy of each is included.

```sh
python3 -BO Tools/slide-color.py
```

On a Mac with macOS 26+ and Xcode, choose a new directory. The checker reports differences from the archived results separately.

```sh
out=$(mktemp -d)
python3 -BO Tools/slide-color.py --record "$out/three"
python3 -BO Tools/slide-color.py --compare "$out/three"
```
