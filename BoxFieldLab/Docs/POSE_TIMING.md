# What moved between two pictures?

[One-minute walkthrough](Media/MotionInputs.webm) · [Open the app](../../README.md) · [Check a movie timestamp](FRAME_REQUESTS.md) · [Reproduce the motion](MOTION.md)

A movie can keep showing the same picture while the tracking model accepts another observation. Two inspectors let you ask different questions. **Pose timing** compares the estimates immediately before and at a report. **Frame timing → Inputs** compares the current estimate with the prediction the renderer could have made when the picture began. Neither inspector changes a decoded picture.

## Try one correction

Choose **? → Motion inputs** in the visionOS app, or **Demo → Motion Inputs** (⌘8) in the packaged Mac app. This saved example requires version 26 or later of either OS. It uses H.264 and preserves the open replay, pins, playback state and filter. Start at **Cruise**. Switch between **1 µs before** and **At event**. Repeat with **Stop**.

![The same picture stays active as the estimate moves back after a report. The two arrows use the same scale.](Images/MotionInputs.png)

| One-based picture | Report sampled → delivered (s) | Predicted shift | Effect of report | Net shift |
|---|---|---:|---:|---:|
| 46, cruise | 1.476667 → 1.516667 | +3.396 mm | +1.604 mm | +5.000 mm |
| 64, stop | 2.076667 → 2.116667 | +0.985 mm | −1.024 mm | −0.039 mm |

The table uses the **signed X component at delivery**. All motion in this example lies along X. The two arrows share a scale of 1 mm per division. Their endpoint can land behind the origin. The slider changes a local pose query while both pictures remain fixed. **Changes** compares the two actual images, including HUD text and compression differences. Moving one microsecond cannot create a new decoded picture here.

The box decelerates until **2.100000 s**. The report arrives after the stop, but the sample was taken while the box was slowing down. A near-zero net shift does not establish low tracking error. It means the new position estimate is near the estimate at the start of the picture.

The simulation delivers 361 reports on a 60 Hz grid over six seconds, including both endpoints. Sample times vary as delivery delay increases from 40 to 80 ms. Both illustrated reports have a 40 ms delay. The movie has 180 pictures at 30 fps. Each of the first 179 intervals contains exactly one report after its start. The last interval also includes the endpoint at 6 s. Default 30 Hz examples align most arrivals with picture starts. At 100 Hz a single picture can span several reports. The 60 Hz case isolates one correction.

**Without a bundle**, open [Slide-60.mov](Media/Slide-60.mov) as a normal take. This replaces the current replay. Press **⌘G**, enter **2.116667**, then choose **Frame timing → Inputs**. The general tool shows nonnegative 3D distances, so the net reads **0.04 mm**. The signed version is specific to the validated X-only lab. To rebuild the movie, run `bash Tools/demo.sh /tmp/fieldanchor-slide --inputs` with a new destination on macOS 26+. The writer also creates the spatial version where encoding is supported.

**Which pixels came back?** In the bundled Motion inputs example, choose **Requests** to compare the two picture starts, 600 ms apart. On the test Mac default generation returned picture 59 twice. With zero tolerance both times matched. [Verify both requests and the decoded pixels](FRAME_REQUESTS.md#one-picture-for-two-requests). In **One tick**, two requests inside picture 44 returned images 966.667 ms apart with the defaults here. [Repeat this second comparison](FRAME_WINDOWS.md). Back returns to the same cursor and preserves Changes.

## Which observation is the renderer using?

1. Choose **Delivery delay** (⌘2) and go to **4.523456 s**. Open **Pose timing** (⌘I). Report 136 was sampled at 4.420000 and delivered at 4.500000. Pose age is **103.456 ms**, comprising an 80 ms simulated delay and 23.456 ms since arrival. The next report can be selected for comparison without changing the accepted pose.
2. Try **Rejected rotation** (⌘3) at 3.500000 s. The latest report is 106, but the last accepted position is 105. A rejected observation cannot make a stale estimate fresh. A yaw-only rejection can still accept translation.
3. In a take with a gap, try **Longest pose gap → Compare poses**. The left reconstruction is the last representable instant before the selected event. The right reconstruction includes it. **Side view** places the shared camera perpendicular to the estimated center displacement. Both views use the same projection and scale. **Opening time** restores the local cursor.

Age starts at the source timestamp of the last accepted position. Aligned offsets use the recorded clock mapping and can be negative. Update-only recordings cannot identify delivery delay. A source stamp can precede the take's origin. A future stamp is flagged and yields zero prediction age until the query clock catches up. A stop marker ends a take without supplying a new report.

[PoseTimeline](../App/PoseTimeline.swift) builds an immutable index of accepted translations in one bounded pass. Selection uses the same [prepared replay](../Core/Tracking/Replay.swift) as playback. Querying an arbitrary time costs a binary search and one checkpoint sample. The time of the largest gap is chosen using **source times of consecutive accepted positions**. It is possible to have a long source gap and tightly spaced arrivals. Interpolated references inform error scores, the gold overlay and comparison framing. They never feed the estimator or choose the gap.

## A return on recorded motion

[Generate the six replays](MOTION.md#try-it-on-a-mac). Open `TUM-fr1-plant-lag4.json`. Keep Balanced, choose Adaptive under **3D rotation**, then open **Pose timing → Longest pose gap → Compare poses**. The motion is an optical camera trajectory driving a virtual phone. Each pose is delivered four samples late in simulation.

![Plant estimates at 11.462499 s and 11.462500 s share one camera. Source spacing is 200 ms and delivery spacing is 10 ms.](Images/PoseReturn.png)

| Accepted report | Sample time | Delivery time | Age at comparison | Center error | Angular error |
|---|---:|---:|---:|---:|---:|
| 1,127, queried at 11.462499 s | 11.222500 s | 11.452500 s | 239.999 ms | 87.55 mm | 7.89° |
| 1,128, queried at 11.462500 s | 11.422500 s | 11.462500 s | 40.000 ms | 2.35 mm | 1.52° |

The two source times differ by 200 ms. Deliveries are just 10 ms apart. The **estimate** moves 88.56 mm and turns 8.53° across the update. These numbers describe a filter correction. Dividing them by one microsecond would produce a meaningless physical velocity. The first reference is interpolated between measured poses.

Close the sheet and export **Standard** or **Spatial** using those settings. Reopen that MOV, go to **11.462500 s** and select **Frame timing → Inputs**. The button is called **Timing** beside **Inspect stereo frame**. Original pictures use the saved filter. Retuning changes only the reconstructed estimates.

![Plant frame 344 stays active. A prediction of 0.03 mm and the combined effect of three reports leave a center shift of 100.74 mm.](Images/FrameInputs.png)

| Cursor | Later reports in picture 344 | Prediction length | Combined report effect | Net shift |
|---|---:|---:|---:|---:|
| 11.462499 s | 2 | 0.03 mm | 12.72 mm | 12.74 mm |
| 11.462500 s | 3 | 0.03 mm | 100.73 mm | 100.74 mm |

Picture 344 was authored at `343 / 30` seconds and its pose was sampled at 11.433333 s. The next pose sample belongs to picture 345 at 11.466667 s. The **100.74 mm** is measured from the first sample. The **88.56 mm** is measured across the last report alone. Subtracting two lengths discards the angle between them. The HUD's position error uses the anchor origin, whereas these displacements track the attached center.

In the local Mac validation both Plant encodes carried the same 4,120-event take. All 1,245 H.264 pictures and 1,245 tagged stereo pairs decoded at 30 fps. Direct reads of pictures 344 and 345 matched the corresponding continuous decodes. The timing view reads just a single view, whose eye identity cannot be inferred in general. This check cannot establish which image reached a physical display.

## What the calculation does

Let **x** be the world-space attached center at the picture start. Keep an immutable copy of the checkpoint available then. Sample that checkpoint at the cursor to obtain **y**, allowing prediction and expiry but no later reports. At the same cursor, sample the ordinary replay to obtain **z**.

| Quantity | Vector | Interpretation |
|---|---|---|
| Prediction | `y − x` | Continued motion without later input |
| Event effect | `z − y` | Combined influence of all reports since the start, including failure handling |
| Net center shift | `z − x` | Difference of the visible endpoint estimates |

The vectors add. Their lengths generally do not. The split holds model parameters constant. It conditions on the actual starting checkpoint and the chosen time. It does not reconstruct the true motion of the object or assign independent credit to every update.

- The report count includes rejected, unavailable and removal events strictly after the start and through the cursor. A report counted here may have zero effect. The terminal marker is excluded.
- A visible endpoint pair can still have a net displacement when the frozen forecast has expired. Suppress the split if any required point is invisible or the track was explicitly removed in the interval. With no visible endpoint pair, even the net is unknown.
- The comparison uses two binary searches, three state samples and a scan for explicit removals among intervening events. The scan is bounded by the take limit. No per-display-frame work, movie seek or image decode is needed for a slider change.
- The read-only example checks the embedded take against the expected 60 Hz simulation before enabling signed readouts. Each selection owns a decode identity. The usual file stamp checks still apply. Unrelated movies, cancellation, another window opening a take, and stale completion have [regression tests](../../Tests/FieldAnchorTests/FrameInputExampleTests.swift). Frame timing also waits for a pending filter change to finish.

For the timing conventions see [AuthoredInterval](../Core/Rendering/AuthoredInterval.swift), [MovieFrameTime](../Core/Rendering/MovieFrameTime.swift) and [picture ownership](FRAME_REQUESTS.md). Apple's [CMTime](https://developer.apple.com/documentation/coremedia/cmtime) and [AVSampleCursor](https://developer.apple.com/documentation/avfoundation/avsamplecursor) describe rational media times and sample traversal. [Build compelling spatial photo and video experiences](https://developer.apple.com/videos/play/wwdc2024/10166/) covers tagged stereo and spatial metadata.

## Evidence and limits

Run from the repository root with the Xcode toolchain. The last command accepts the directory of unmodified JSON exports from `Tools/mocap.sh`. Omit it for just the 30 synthetic conditions.

```sh
bash Tools/pose-timing-check.sh
bash Tools/stereo-scan.sh BoxFieldLab/Docs/Media/Slide-60.mov --motion-inputs
bash Tools/frame-motion-check.sh /path/to/replays
```

**Pose inspector.** [Five optimized processes](Measurements/pose-timing.csv) agreed on all non-timing fields. Each exercised the same 240 traces, 79,462 events, 344,484 query ticks and 4,080 openings. The [forward replay check](../../Tools/PoseTimingCheck.swift) includes tied sources, timestamps before zero, future-dated reports, losses and all nine decision classes. The benchmark uses a separate 60 s, 8,192-event take, already prepared. Each process discards three warm-up batches and records 31 batches of 16 opens with a first read, plus 16,384 individual queries per batch. The median of process medians on the M2 Pro was 66.14 µs per open and first read and 260 ns per query. These numbers exclude take preparation, decoding, views and display.

**Picture intervals.** The [chronological check](../../Tools/FrameMotionCheck.swift) recomputes picture boundaries with integer arithmetic. It advances a separate instance of the same estimator in delivery order, copying its value before any interior reports. It checks both sides of every interior report, the first and last representable ticks, raw and displayed transforms, visibility and signed vectors. This verifies replay and attribution logic. It does not independently derive the estimator equations. [Tests](../../Tests/FieldAnchorTests/AuthoredIntervalTests.swift) also compare the forecast with an explicitly truncated take under both cached and rebuilt retuning paths.

| [Rows](Measurements/frame-motion.csv) | Picture / model pairs | Checked ticks | Visible splits at last tick | Opposing | Net shorter than both |
|---|---:|---:|---:|---:|---:|
| Ten generated takes, 30 Hz | 2,355 | 4,720 | 2,299 | 0 | 0 |
| Same, 60 Hz | 2,355 | 9,430 | 2,303 | 0 | 0 |
| Same, 100 Hz | 2,355 | 18,850 | 2,303 | 10 | 3 |
| Six Freiburg 1 takes, Standard rotation | 5,282 | 45,222 | 5,282 | 182 | 39 |
| Same takes, Adaptive rotation | 5,282 | 45,222 | 5,282 | 204 | 44 |

All **123,444** sampled ticks matched. Maximum vector closure residual was below **0.000001 mm** against a 0.002 mm limit. Of 17,629 picture and model combinations, 17,469 had a valid split at the final tick. For 2,337 visible intervals with no new reports, the event effect was exactly zero. These are repeated conditions, with the same six recorded sequences evaluated twice.

For the distribution each picture contributes its **last legal tick** once. Percentiles use nearest rank on visible splits. Opposition requires two lengths of at least 1 mm and a negative dot product. The last column also requires a net length smaller than both terms. The Stop example above is at an earlier event within the picture, with a 0.985 mm prediction. It is deliberately outside that statistic. An example within it is Plant, Adaptive, picture 804 at 26.799999 s. Lengths 1.87 mm and 2.88 mm yield a 1.21 mm net shift.

### Opening the motion example

[Seven new optimized processes](Measurements/motion-inputs.csv) each opened the shipped `Slide-60.mov`, decoded Cruise and switched between the two selections eight times. [The driver](../../Tools/FrameTimingStudy.swift) measured from the start of file access to the return of the first two pictures on the main actor. It took **166.427 ms median** (151.479–172.821 ms). Per-switch reads took **35.712 ms median** and **38.609 ms P95** (nearest rank, 56 observations, 46.086 ms maximum). No OS cache flush was requested. All 126 decoded pictures matched their uninterrupted 180-picture reference. Pixel checks follow each measured read. CSV indices count from zero. The UI counts from one.

A separate run with the same selection order produced 179.8 ms median for opening and 32.2 ms median for switches. Differences between runs matter. Neither includes process launch, SwiftUI updates, compositing or physical presentation. The motion inspector retains one selected pair. Its decoded rows occupy 7,372,800 bytes for two images. Caching both phases would retain another 7.03 MiB per open window. No shared cache was added. The separate Requests panel can temporarily hold two more thumbnails while the selected pair and any difference image remain available on Back. These extra images are outside this benchmark. The peak resident size column also includes the process and earlier checks. It cannot isolate image allocation.

[Plant data credit and transformations](MOTION.md#data-credit) · [Hardware validation](HARDWARE_VALIDATION_CHECKLIST.md)
