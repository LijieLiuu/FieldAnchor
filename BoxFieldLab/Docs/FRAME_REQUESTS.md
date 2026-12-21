# Which frame did the API return?

[Try the 24-second challenge](Media/FrameTiming.webm) · [Frame timing in the app](MEDIA.md#two-times-in-one-view) · [Every request](Measurements/frame-requests.csv) · [Reader trials](Measurements/frame-timing.csv)

In a FieldAnchor movie, **use the pose clock to find the index, then use the index to request the exact media time**. A thumbnail request at a rounded pose time can be a whole picture early, even when both tolerances are zero.

## One picture for two requests

Select **Demo → Motion Inputs** (⌘8) in the packaged Mac app on macOS 26+ or **? → Motion inputs** on visionOS 26+, then **Requests**. Opening the movie directly skips this experiment. This example uses the supplied [Slide-60.mov](Media/Slide-60.mov). Switch between **Default** and **Zero tolerance**. Each switch makes a fresh pair of asynchronous calls. Look at the clocks burned into the pictures as well as the returned times. **Back** restores the selected phase, pose cursor and difference view.

| | Cruise | Stop |
|---|---:|---:|
| Requested picture, numbered from 1 | 46 | 64 |
| Requested presentation start | 45/30 s | 63/30 s |
| Later report in the [motion inspector](POSE_TIMING.md) | 1.516667 s | 2.116667 s |
| Default result on the test Mac | 59 | 59 |
| Returned minus requested | +433⅓ ms | −166⅔ ms |
| Zero tolerance on both sides | 46 | 64 |

![Two requests 600 ms apart returned the same thumbnail on the test Mac](Images/DefaultRequest.png)

[Compare the zero-tolerance result](Images/ExactRequest.png). The two default thumbnails both depict the moment 58/30 s into this movie. The offsets above are **signed differences in movie time**. They do not measure decode speed. The requests use picture starts, which are 16.667 ms before the two report arrivals. Both starts happen to have an exact microsecond representation, so this comparison isolates tolerance.

The [live experiment](../Core/Rendering/PictureRequests.swift) holds one reader slot for two consecutive requests, checks file identity before and after, and rejects off-grid replies. It uses the actual timestamps, even if the decoder chooses differently. The [view](../App/PictureRequestsView.swift) discards the previous comparison on a switch and suppresses completions after cancellation. An in-progress system call can keep its slot until it returns. No player seek is involved. Apple describes [the extra decoding that precision can require](https://developer.apple.com/documentation/avfoundation/creating-images-from-a-video-asset). Ordinary playback and the adjacent-picture inspector do not rely on a generator's default selection.

**Try the opposite case.** Choose **One tick**. Both requests now lie inside picture 44. The default pictures here were 30 and 59. With both tolerances zero, both replies showed picture 44. Its presentation start still precedes the requests. See [the time-window experiment](FRAME_WINDOWS.md) and [why a matching image can differ by one RGB level](SLIDE_COLOR.md).

### Verify the returned pixels

This follow-up used one specific encoding on an M2 Pro with macOS 26.7.3. An uninterrupted reader produced [180 distinct frame digests](Measurements/slide-reference.csv). A [separate native probe](../../Tools/SlideProof.swift) requested the two pictures consecutively, before doing any conversion or hashing. For each policy we used a fresh generator per call or one shared within the pair, requested both orders and repeated each combination three times. Each pair used a new asset in one process. System caches may persist between pairs.

| [Adjacent requests](Measurements/slide-adjacent.csv) | Pairs | Intended pictures | Pictures at reported time |
|---|---:|---:|---:|
| Default, rational starts | 12 | 0 / 24 | 24 / 24 |
| Zero tolerance, rounded starts | 12 | 24 / 24 | 24 / 24 |
| Zero tolerance, rational starts | 12 | 24 / 24 | 24 / 24 |

Both calls in every default pair returned 116000/60000 s. We looked up each SHA-256 in the reference set independently of the returned time. The hashes cover 1280 × 720 packed sRGB RGBA8 pixels normalized by Core Image. The two paths share Apple decoding and color frameworks. This establishes agreement in that representation. It cannot establish physical color accuracy or what a viewer saw on a particular display.

In a [separate shuffled pass](Measurements/slide-requests.csv) the two default requests were 42 calls apart. Across the entire movie default selection was early 89 times and late 84 times. All 180 choices matched the nearest [observed full-sync time](Measurements/slide-sync.csv). Zero tolerance with rounded times gave 60 early pictures. Rational starts hit all 180 targets. Every one of the 540 returned images matched the reference at its reported time. This extends the [earlier keyframe study](#why-index-43-can-move-by-900-ms) to the motion example. The framework does not promise to choose the nearest sync picture.

### Recreate this control

From the repository root on macOS 26 or later with Xcode installed, run the following commands. Two runs of the pair probe reproduced `reference.csv`, `requests.csv` and `ticks.csv` byte for byte. The `--compare-slide` option reads all three. Older captures without `ticks.csv` report the skipped comparison. It checks the identities and exact selections while allowing different default choices. The last two scans produce the shuffled run and sync map separately. The optional `cmp` commands check whether those files also reproduce the archived observations. A difference is a reason to inspect the results.

```bash
d=$(mktemp -d)
movie=BoxFieldLab/Docs/Media/Slide-60.mov
xcrun swiftc -swift-version 6 -warnings-as-errors -O -parse-as-library \
  -target "$(uname -m)-apple-macos26.0" -module-cache-path "$d/modules" \
  Tools/SlideProof.swift -o "$d/slide-proof"
"$d/slide-proof" "$movie" "$d/results"
python3 -BO Tools/audit-results.py --compare-slide "$d/results"
bash Tools/stereo-scan.sh "$movie" --frame-sync > "$d/slide-sync.csv"
bash Tools/stereo-scan.sh "$movie" --frame-requests > "$d/slide-requests.csv"
cmp "$d/slide-sync.csv" BoxFieldLab/Docs/Measurements/slide-sync.csv
cmp "$d/slide-requests.csv" BoxFieldLab/Docs/Measurements/slide-requests.csv
```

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

Each row covers all 240 frames of Hidden stop and all 225 of Phone lift in H.264 and MV-HEVC at 1280 × 720. The 95th percentile uses nearest rank over absolute frame errors. The largest miss was a request for index 224 of the H.264 phone movie that returned 203, **700 ms early**. Default tolerances allow flexibility. The exact miss counts depend on this encoding, platform and decoder. [Re-encoding changed 197 answers without changing the total](#why-index-43-can-move-by-900-ms).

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

## Why index 43 can move by 900 ms

Request zero-based index **43** (**picture 44** in the app) at exactly 43/30 s with the default image generator. In two H.264 exports of the same Hidden stop take, one generator returned **56** and the other returned **29**. Their sample starts are **900 ms apart**. Both files still had 231 misses out of 240, so the totals hid the difference.

| H.264 export | Full-sync samples around 43 | Distances from 43 | Default | Zero tolerances, rational |
|---|---|---|---|---|
| Original | 29 and 56 | 14 and 13 frames | 56 | 43 |
| Fresh | 29 and 58 | 14 and 15 frames | 29 | 43 |

An [AVSampleCursor](https://developer.apple.com/documentation/avfoundation/avsamplecursor) reads the sync flags from the sample table without asking the generator for a picture. The right sync sample moved two frames, taking the midpoint from 42.5 to 43.5. Across the 240 requests, 43 results stayed put, 184 moved by two frames and 13 moved by 27. The compressed movie's identity belongs in the experiment.

**Hypothesis.** On these constant-rate exports, the default result will be the nearest full-sync sample to the requested start, preferring the earlier sample at a tie. All 1,860 choices on the four original and four fresh movies fit this explanation. These are the discovery files. We [fixed the rule](https://github.com/LijieLiuu/FieldAnchor/commit/6652539) before looking at a different scene.

A [separate repeat-encode experiment](ENCODE_REPEATABILITY.md#the-same-index-moved-again) captured the visible input to the H.264 writer. With identical inputs it reproduced the two choices at index 43. It also checked each compressed payload against the QuickTime sample tables.

[Download both discovery movies](FRAME_WINDOWS.md#test-plan) or open the [offline viewer](Media/Frame-43.html) locally. The [fractional follow-up](FRAME_WINDOWS.md#what-the-observations-exclude) tests the tie rule and asymmetric windows.

### Try to break the prediction

We took the first 96 pictures of Steady orbit at 1280 × 720 and requested four [maximum keyframe intervals](https://developer.apple.com/documentation/avfoundation/avvideomaxkeyframeintervalkey). We ran the eight settings twice in opposite order. The movie clock stayed at 30 Hz. We collected the sample flags separately from all three generators. The [16 orbit movies and eight controls](Measurements/sync-movies.csv) have different file hashes. Each scene has one decoded take digest.

| Test on Steady orbit | Outcome |
|---|---:|
| Closest actual full-sync sample, earlier if tied | 1,536 of 1,536 choices explained |
| Closest nominal multiple of the requested interval with the same tie rule | 594 of 1,536 choices explained |
| Requests on a full-sync sample | 520 |
| Requests after the final full-sync sample | 74 |
| Midpoint ties | 66, all MV-HEVC, all resolved earlier |
| Wrong default picture | 1,016 of 1,536, including 438 later than requested |
| Wrong rounded or rational picture with zero tolerances | 512 or 0 of 1,536 respectively |

The 384 all-sync requests are easy for either explanation. On the remaining 1,152 requests, the actual sync map still explained every result. Both rounds had identical sample maps within each setting. The 66 ties cover 33 distinct format, interval and index combinations. All 4,608 generator pictures agreed with the pixels at the reported index. The independent timed-reader check compared 6,112 active and successor rasters against sequential reads, with no disagreements.

The rule describes this Mac, these assets and this request order. Apple [allows encoders to insert earlier keyframes](https://developer.apple.com/documentation/videotoolbox/kvtcompressionpropertykey_maxkeyframeinterval). The installed SDK's `AVVideoSettings.h` comments the AVFoundation key as H.264 only. Treat the observed MV-HEVC response as experimental. The default tolerances give the generator latitude. The app makes **no assumption** about which thumbnail it will choose.

### Why keep inter-frame coding?

The following are whole MOV sizes including the take, two per-process medians from random single-view selections, and error versus a separate render after encoding. All times use the same reader and timing boundary as above. The image check for MV-HEVC uses **both tagged eyes**, separately from that timing measurement.

| Format | Max requested | Observed spacing | MiB | Read medians (ms) | RGB PSNR (dB) | Peak channel error / 255 |
|---|---:|---:|---:|---:|---:|---:|
| H.264 | 1 | 1 | 2.332 | 10.950 / 13.138 | 35.46 | 153 |
| H.264 | 6 | 5 | 2.089 | 14.121 / 13.965 | 38.68 | 120 |
| H.264 | 15 | 13 | 1.560 | 14.648 / 15.803 | 38.68 | 123 |
| H.264 | 30 | 29 | 1.422 | 15.705 / 15.609 | 38.71 | 123 |
| MV-HEVC | 1 | 1 | 3.849 | 10.772 / 12.823 | 41.21 | 71 |
| MV-HEVC | 6 | 4 | 2.674 | 13.725 / 14.171 | 42.36 | 64 |
| MV-HEVC | 15 | 12 | 2.389 | 15.463 / 14.552 | 42.34 | 66 |
| MV-HEVC | 30 | 28 | 2.357 | 15.333 / 15.341 | 42.29 | 66 |

With every picture a keyframe, the observed medians were lower. File size rose **64.0% in H.264 and 63.3% in MV-HEVC** versus the existing setting of 30. Both lost fidelity. A requested interval of six was more interesting in MV-HEVC. It added 13.4% in size with similar error and saved about 1–2 ms here. Two timings of one short scene give little basis for changing every export. The app keeps the original setting and selects its pictures explicitly.

**How to read the scores.** The writer targets 6 Mb/s or 10 Mb/s. It does not enforce equal output sizes. Over 3.2 s the **whole-file** rates including metadata were 6.11 versus 3.73 Mb/s for H.264 at 1 versus 30 and 10.09 versus 6.18 Mb/s for MV-HEVC. Within each format the same 96 poses, camera and renderer produced matching reference hashes across settings. The H.264 center view includes captions. MV-HEVC renders two displaced cameras without captions. Compare settings within a format. [Source comparisons](Measurements/sync-fidelity.csv) cover 2,304 decoded views. Pool the squared differences over all visible 8-bit sRGB channels, then compute `10 log10(255² / MSE)`. Both runs gave identical per-picture sums and peaks. Every one of the 1,536 stereo comparisons was worse with the two decoded eyes deliberately swapped. The reference is a rerender, so this measures the whole reconstruction path including conversion. It cannot establish perceptual quality, optical accuracy or comfort.

### Repeat the sync experiment

On macOS 26 or later with Xcode and Python 3, use a new output directory. The [driver](../../Tools/sync-study.py) compiles a temporary copy of the writer with just the keyframe setting parameterized, plus a [fixture](../../Tools/SyncFixture.swift) in the same file to access the private renderer. The reader uses the original sources. A Mac without stereo encoding and decoding runs the H.264 orbit conditions. To include the original and fresh controls, add `--compare path/to/Rehearsal path/to/new/exports`. Each root needs the four MOVs in the layout from the reproduction command above. Their maximum interval is assumed from the writer configuration, which cannot be recovered from the sync flags.

```bash
python3 Tools/sync-study.py "$(mktemp -d)/results"
```

Use `bash Tools/stereo-scan.sh movie.mov --frame-sync` to inspect the sample map of an individual FieldAnchor movie. [Per-index observations](Measurements/sync-samples.csv) include the full-sync bit, actual indices, agreement with the intended picture and agreement with the reported one. The driver retains full request times and native cursor ticks locally. It accepts a counterexample to the hypothesis as a valid observation. It flags a broken rational or reported-pixel control. The [offline audit](../../Tools/audit-results.py) separately tests the saved observations and joins the four original files to the earlier study.

A second end-to-end execution made 16 new Steady orbit exports with different file digests and reused the eight comparison movies. Its full `sync-samples.csv` and `sync-fidelity.csv` were byte-identical to the archived tables. The sizes also matched. Timings varied. The table above retains the first execution.
