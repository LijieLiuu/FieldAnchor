# Which frame did the API return?

[Try the 24-second challenge](Media/FrameTiming.webm) · [Frame timing in the app](MEDIA.md#two-times-in-one-view) · [Every request](Measurements/frame-requests.csv) · [Reader trials](Measurements/frame-timing.csv)

In a FieldAnchor movie, **use the pose clock to find the index, then use the index to request the exact media time**. A thumbnail request at a rounded pose time can be a whole picture early, even when both tolerances are zero.

## Two small counterexamples

**Frame 2.** The writer samples the pose at 33,333 µs. The second image starts at 1/30 s, or 33,333⅓ µs. A request at 33,333 µs is still inside the first media interval. A zero-tolerance generator returned the first picture on each of four test movies. For the same index, `CMTime(value: 1, timescale: 30)` returned the second picture.

**Frame 49.** Open a Hidden stop export and enter 1.623456 s. The pose at frame 49 is 23.456 ms old. Frame 50 starts in about 9.877 ms, so picking the closer time would expose a future frame. The [timing inspector](../App/StereoFrameTimingView.swift) lets the pose estimate move inside this interval while the decoded pictures stay fixed. For the independent [Solar & Lunar](STEREO_LAB.md) clip the intervals vary. Its inspector searches actual sample starts and never uses this 30 Hz conversion.

## Test the simpler alternative

Apple documents [the default generator tolerance and the cost of precision](https://developer.apple.com/documentation/avfoundation/avassetimagegenerator/requestedtimetolerancebefore). [The comparison](../../Tools/FrameTimingStudy.swift) gives each policy a separate AVAssetImageGenerator and each index one request in the same deterministic shuffled order. The target is the exact presentation timestamp (PTS) of zero-based frame i. Either request i/30 s as a rational time or round it to the nearest microsecond first. A successful diagnostic command means the observations are complete. It includes incorrect selections.

| Request policy | Requests | Returned time differs from request | Wrong frame index | Pixel mismatch with intended picture | P95 / worst miss in frames |
|---|---:|---:|---:|---:|---:|
| Default tolerances, rational start | 930 | 895 | 895 | 895 | 14 / 21 |
| Zero tolerances, rounded pose time | 930 | 620 | 310 | 310 | 1 / 1 |
| Zero tolerances, rational start | 930 | 0 | 0 | 0 | 0 / 0 |

Each row covers all 240 frames of Hidden stop and all 225 of Phone lift in H.264 and MV-HEVC at 1280 × 720. The 95th percentile uses nearest rank over absolute frame errors. The largest miss was a request for index 224 of the H.264 phone movie that returned 203, **700 ms early**. Default tolerances allow flexibility. The exact miss counts depend on this encoding, platform and decoder.

Why are 620 returned times different from the rounded request, but only 310 images wrong? One third of these timestamps round down, one third round up and one third are exact. Every index with remainder 1 after division by 3 returned the preceding picture. The upward-rounded times fell inside the intended interval. Comparing the returned time only with the submitted time would flag both groups. Compare it with the intended **frame start**.

All 2,790 returned pictures matched the pixels at their **reported** timestamp. An uninterrupted AVAssetReader pass checked every PTS and completion, then used Core Image to render RGBA8 in sRGB. The generator path normalized its CGImages to the same space. The tool compared SHA-256 digests of the four visible bytes per pixel without row padding. Every picture within each of these files had distinct content. Repeated content can give equal pixels at different times, so keep both checks. The decoders share Apple frameworks. This comparison cannot establish physical color accuracy, actual scanout or stereo eye identity.

**Decision.** A generator with zero tolerances and a checked rational time is credible for an isolated still. The app uses [a bounded reader](../Core/Rendering/MovieFrame.swift) to consume one or two consecutive samples in presentation order, check exact PTS and verify a complete range. The last sample may be only one tick long. It also checks the asset and embedded take. No timing comparison against the generator is implied.

## Cost of inspecting a frame

There were 3,720 timed selections in 16 fresh processes. The first read was the slowest in each process and took **118.6–144.8 ms**. The within-process median ranged from **17.0 to 18.0 ms** and P95 ranged from **18.8 to 20.8 ms**. Peak process RSS ranged from **37.8 to 44.0 MiB**. These numbers support on-demand inspection. A new range reader for every animation frame would spend about a 60 Hz frame budget on decoding and validation alone.

| Movie | First request (ms) | Median (ms) | P95 (ms) | Peak process RSS (MiB) |
|---|---:|---:|---:|---:|
| Hidden stop, H.264 | 132.14 | 17.63 | 19.66 | 38.73 |
| Hidden stop, MV-HEVC | 129.62 | 17.13 | 19.10 | 41.34 |
| Phone lift, H.264 | 125.26 | 17.78 | 20.05 | 38.38 |
| Phone lift, MV-HEVC | 130.00 | 17.28 | 19.57 | 40.85 |

Each cell is the median of four per-process statistics, calculated from the archived values. P95 uses nearest rank inside each process. A lower median for these MV-HEVC base pictures says nothing about decoding two tagged eyes.

The optimized command ran in a fresh process for each movie and trial on an M2 Pro with macOS 26.7.3, Xcode 27.3 and Swift 6.4.4. Each movie occupied each of the four run positions once. The driver on the main actor awaits the reader as the app does. The timed region starts after opening the file, validating the take and constructing a request. It includes the reader’s own file and metadata checks, decode and image conversion. It excludes the SwiftUI sheet, optional RGB changes, display, reference decode and hashing. The first request is included. OS and decoder caches can survive a process exit.

Each measured pass visits every frame at a pose 7,001 µs past its rounded start, except for the final selection at the exact end of the take. After measurement, another reader decodes continuously. Two untimed passes verify the indexed results, in reverse at rounded starts and shuffled at the same interior selections. Per round there are **1,860 active and 1,852 following picture comparisons** and eight terminal requests with no successor. All 14,848 digest comparisons across four rounds passed. The [small regression fixtures](../../Tests/FieldAnchorTests/AuthoredPictureTests.swift) compare bytes directly and include a single-tick tail, file replacement, interruption and cancellation.

Peak RSS comes from `getrusage` for the whole process through the measured pass. It includes preflight, frameworks and caches. An exploratory run outside the published tables found rising RSS in a tight generic executor loop and much steadier samples from a main-actor caller. This is a reason to test with realistic task lifetimes. It does not diagnose the allocation source or establish a memory bound for the app. Profile sustained sessions on the target device.

## Reproduce on macOS 26 or later

Use the two movie folders from the rehearsal kit or make new test files. The [demo script](../../Tools/demo.sh) skips spatial export on systems without a stereo encoder. Use a fresh directory and run the following from the repository root.

```bash
(
    set -eu
    d=$(mktemp -d)
    echo "New measurements in $d"
    for take in hiddenStop phoneLift; do
        bash Tools/demo.sh "$d/$take" "$take" --probes
        for kind in standard spatial; do
            base="$take-$kind"
            movie="$d/$take/FieldAnchor-$base.mov"
            if [ "$kind" = spatial ] && [ ! -f "$movie" ]; then
                echo "Skipped $base because spatial export is unavailable."
                continue
            fi
            test -s "$movie"
            bash Tools/stereo-scan.sh "$movie" --frame-timing > "$d/$base-timing.csv"
            bash Tools/stereo-scan.sh "$movie" --frame-requests > "$d/$base-requests.csv"
        done
    done
    echo "Checking the archived results"
    python3 Tools/audit-results.py
)
```

For the four timing rounds, start with Hidden stop H.264, Phone lift MV-HEVC, Hidden stop MV-HEVC and Phone lift H.264. Move the first file to the end each round. Reuse the same four movies. The archived timing rows add the trial, order, take, format and input file digest. The request rows add the take and format. The Python audit checks the **archived** tables with integer arithmetic. A regenerated movie may have different bytes, sync points and performance.
