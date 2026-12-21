# When an async movie read occupies a worker

[Implementation](../Core/Rendering/MovieFrame.swift) · [Burst driver](../../Tools/ReaderBurst.swift) · [Reproduce](#reproduce-on-macos) · [Regression tests](../../Tests/FieldAnchorTests/MovieReaderPoolTests.swift)

A viewer comparing a stereo pair in one window should be able to inspect another movie in a second window. Each window already limited its own work. A shared resource still failed when independent readers started together.

## The evidence

Two optimized test processes at [fa89e69](https://github.com/LijieLiuu/FieldAnchor/tree/fa89e69d62f8a55f21171b11b2243bbce89ad7d3) stopped making progress. The first used an expanded tracking sweep. The second used the normal suite. A three-second sample of each showed all ten cooperative workers waiting in the following path on an M2 Pro.

```text
AVAssetReaderOutput.Provider.next()
AVAssetReaderTrackOutput.copyNextSampleBuffer
FigSemaphoreWaitRelative
pthread condition wait
```

In the first capture, five workers were opening or inspecting imported movies. Three were in FieldAnchor movie reads and two were in independent test decoders. A Core Media data preparation queue was waiting on a dispatch group. The main actor was idle. The stacks establish that workers were occupied. They do not establish the complete dependency cycle inside the frameworks.

A smaller experiment removed the tracking sweep, UI, writers and test runner. Six bursts of 16 jobs exceeded a **12-second process deadline twice** with the original code. Both one-second follow-up samples showed ten workers in the same read path. Testing that original configuration stopped after the second timeout. These are censored runs. There is no measured completion time or estimate of the frequency in real windows. A deadline on another Swift child task would depend on the workers being tested.

## Two different controls

- The [inspector](../App/StereoNativeTransport.swift) keeps one active decode and replaces obsolete pending selections **within that inspector**. Unrelated windows keep their own requests.
- [MovieReaderPool](../Core/Rendering/MovieFrame.swift) admits four explicit movie read operations per process in queue order. Waiting tasks suspend. Cancelling a waiter removes only its continuation. A slot passes directly to the next waiter, which installs cleanup before checking cancellation. A reader is never released while its decode is still running.
- Each pull uses [Swift task executor preference](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0417-task-executor-preference.md) with a concurrent dispatch queue. This includes pre-roll and the terminal sample check. The task keeps ownership of the non-Sendable reader. Only the pull changes executor, so the [scan](STEREO_LAB.md) can still analyze several pairs in parallel. See Apple's [discussion of forward progress](https://developer.apple.com/videos/play/wwdc2021/10254/).
- A scan holds one slot for its lifetime. Its synchronous progress notification runs on the main actor and cannot directly await a nested reader. No notification is scheduled for a caller that did not request progress. Matching work is bounded separately at three outstanding jobs per scan, or two at 1080p.

This budget covers [authored](../Core/Rendering/MovieFrame.swift) and [imported](../Core/Rendering/StereoExternalMovie.swift) sample readers. It does not limit AVPlayer, framework caches, hardware sessions, file metadata calls or total memory. A fifth operation can wait behind four long scans. Cancellation during a system call is cooperative. After the call returns, the task can stop reading and suppress publication. There is no in-app timeout that can guarantee recovery from a permanently blocked decoder.

## Alternatives

A pilot tried one serial dispatch queue, two or four admission slots alone and combined policies. A single queue made unrelated sample pulls wait for each other. Two slots reduced memory but also underused this Mac in the four-job case. We kept a four-slot candidate, a dispatch-only comparison with room for every job and a four-slot comparison on the default executor. Four is a tested choice for this workload. Repeat on the target device before using it as a device-specific optimum.

The [recorded comparison](Measurements/reader-bursts.csv) at [8053d34](https://github.com/LijieLiuu/FieldAnchor/tree/8053d34) predates the additional signposts. It uses the corrected timer, beginning **before** each task submission. Its four variants are `control` for the original implementation, `slots` for four admissions with direct calls, `queue` for the dispatch executor with a capacity of 32, and `bounded` for the app. All use identical selection, validation and pixel comparisons.

| Jobs submitted together | Implementation | Six bursts (ms) | Request median (ms) | Request P95 (ms) | Peak RSS (MiB) |
|---:|---|---:|---:|---:|---:|
| 4 | Original | 177.08 | 23.77 | 26.51 | 75.49 |
| 4 | Four slots | 181.39 | 24.16 | 26.95 | 77.61 |
| 4 | Queue, up to 32 | 178.88 | 23.95 | 27.02 | 76.83 |
| 4 | **App** | **177.95** | **23.67** | **26.98** | **76.04** |
| 16 | Four slots | 569.74 | 51.62 | 90.34 | 111.14 |
| 16 | Queue, up to 32 | 526.67 | 63.42 | 83.57 | 132.72 |
| 16 | **App** | **574.13** | **53.04** | **91.27** | **111.87** |
| 32 | Four slots | 1,051.73 | 94.99 | 166.94 | 119.54 |
| 32 | Queue, up to 32 | 1,023.79 | 135.17 | 163.07 | 192.64 |
| 32 | **App** | **1,037.53** | **95.36** | **163.39** | **120.01** |

At 32 jobs the app used **38% less median peak RSS** than allowing 32 active readers. At 16 it had a slower P95. The four-slot variants were close. We kept dispatch isolation because limiting admissions alone still leaves the observed waits on cooperative workers. This is a memory and scheduling decision. The measurements do not establish a general throughput advantage.

## What was measured

- These are local 1280 × 720 clips, an M2 Pro with ten logical CPUs, macOS 26.7.3, Xcode 27.3 and Swift 6.4.4. Each job has a separate scoped asset and reuses the same selection in six successive bursts. A quarter read two successive H.264 pictures, a quarter inspect one tagged pair including matching, and half read one untagged base view from Solar & Lunar. The burst models concurrent requests. Real window activity can be much less synchronized.
- Before timing, a serial pass prepares an ordered list of SHA-256 digests of visible sRGB bytes without row padding. Every job verifies its pictures against its own reference. A second digest over the ordered digests agrees across implementations and processes for each width. This checks consistency with serial reads. The independent [continuous decode](FRAME_REQUESTS.md) and [optical check](PICTURE_TIME.md) ask different questions.
- Each cell summarizes fresh processes. The four-job case used four trials, and the other widths used six each. Run order rotated so each variant occupied each position equally often. Across **52 complete processes, 5,568 requests and 8,352 picture comparisons**, every digest matched. The earlier two censored pilot runs are separate from the complete table.
- Each request ends when the pictures are ready, before hashing that result. Other requests can overlap that hashing. Wall time includes verification and barriers between bursts. P95 uses nearest rank within each process. The table gives the median of each process statistic. Process peak RSS includes opening, serial references, Swift, hashing and library caches. It excludes separate services. These are warm, repeated selections. No display layer, physical latency or device energy was measured.

## Check an ordinary window

Twelve [single-reader scans](Measurements/reader-scans.csv) alternated original and current readers on the same 240-pair Hidden stop movie, with up to three analysis workers. All twelve emitted byte-identical row tables. Median elapsed time moved from 972.71 to 979.69 ms. Median process peak RSS moved from 97.77 to 97.05 MiB. This compares the scheduling change. The [earlier comparison](STEREO_LAB.md) measured opening a reader per frame against one streaming reader.

For the [one-view inspector](FRAME_REQUESTS.md), we reran the four original movies in the same rotation. Each clip occupied every position once. The reader versions alternated first position across appearances. All **29,696 comparisons** against the continuous pass agreed. The [32 processes](Measurements/reader-intervals.csv) timed 7,440 selections, each returning the active picture and, when available, its successor.

| Version | Median (ms) | P95 (ms) | First (ms) | Peak RSS (MiB) |
|---|---:|---:|---:|---:|
| Original | 17.45 | 19.43 | 131.41 | 39.34 |
| Four slots and queued pulls | 17.56 | 19.96 | 132.86 | 39.56 |

Each column is a median of 16 per-process statistics. The new scheduling had a small cost here. The first read remains far too expensive to insert directly in a display callback. These comparisons use the same snapshots as the burst measurements, before adding the extra trace intervals.

## Inspect actual overlap

![Instruments intervals across six bursts. The waiting count reaches twelve, while the active count stays at or below four.](Images/ReaderLoad.png)

The [trace table](Measurements/reader-trace.csv) contains only relative start times, durations, operation names and sequence numbers. Each step counts overlapping intervals, including time suspended. The chart starts at the first burst and leaves out the serial preparation. Narrow notches in the lower row include the handoff between readers. Neither row measures the number of running CPU threads.

In a separate Instruments recording, the [trace checker](../../Tools/reader-trace.py) paired **120 holds, 72 waits and 28 frame timing intervals**. The 120 holds cover eight imported-file validations, 16 serial selections and six groups of 16. The 28 timing intervals sit inside the holds for the H.264 selections. The maximum was four held and twelve waiting. The profiled process verified all 144 pictures against the same serial reference as the unprofiled 16-job runs. Other tests ran on this Mac during the trace. Use the recording to check queue behavior, and the separate unprofiled runs to discuss timing.

## Reproduce on macOS

Use macOS 26 or later with a stereo decoder, Xcode, Python 3 and a complete checkout. Set `take` to a directory containing the two Hidden stop movies or generate a new pair. Regenerated encodings can change the digests.

```bash
(
    set -eu
    d=$(mktemp -d)
    take="$d/hiddenStop"
    bash Tools/demo.sh "$take" hiddenStop --probes
    mono="$take/FieldAnchor-hiddenStop-standard.mov"
    stereo="$take/FieldAnchor-hiddenStop-spatial.mov"
    test -s "$mono" && test -s "$stereo" || exit 1
    bash Tools/reader-burst.sh "$mono" "$stereo" 16 6
    bash Tools/reader-burst.sh --slots-only "$mono" "$stereo" 16 6
    bash Tools/reader-burst.sh --allow-32 "$mono" "$stereo" 16 6
    bash Tools/reader-burst.sh --before "$mono" "$stereo" 4 6
    bash Tools/stereo-scan.sh "$stereo" --scan-only 3
    bash Tools/reader-burst.sh --trace "$d/readers.trace" "$mono" "$stereo" > "$d/intervals.csv"
    echo "Profile and relative intervals in $d"
)
```

The [launcher](../../Tools/reader-burst.sh) changes only copies in a temporary build directory. `--before` needs Git history. Its 16-job run can stall. The Python supervisor stops a process after 12 seconds for six bursts, including startup and serial preparation. Compilation is outside that deadline. The separate `--trace` run uses Instruments with a 30-second recording limit and always requests 16 jobs in six bursts. It requires permission to profile the launched process. Keep the raw trace local. The exported table omits thread identities, filenames and backtraces. Use the saved `trial` and `order` columns to repeat the rotations. Keep the movies fixed across processes. [The offline audit](../../Tools/audit-results.py) checks the archived observations independently of any local runs.
