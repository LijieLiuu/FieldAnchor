# A moment in two eyes

[Download the two-minute film](Media/FieldAnchor-Studio.webm) · [Open the guide from a local checkout](Media/Watch.html) · [Run FieldAnchor](../../README.md)

The silent film is flat video with on-screen explanations. It combines decoded calibration images, Mac studio views, plots, scenes drawn from the replay implementation and footage from the visionOS Simulator. Some views are held to read the numbers. The frame rate of this edit tells you nothing about display latency. Open the local guide in a browser with VP9/WebM support. Choose a scene and select **Hold final frame** for the final reading. **Previous**, **Next** and **Replay scene** start at the beginning of the selected scene. A text version follows.

## A three-minute live demonstration

**First minute · Compare two clocks.** Open [Solar-Lunar.mov](Media/Solar-Lunar.mov) in the app. Keep this filename to enable **Read dials**. Select **Timing → Peak**, or just **Peak** when the header says **2D only**. Explain why 240 pairs over eight seconds cannot identify the pair at 4.500 s. Select **Read dials → Use rays**. The pins alone fit pairs 66 and 136. The compass separates them. Step forward once with **Shift + Right Arrow**, then go back with **Shift + Left Arrow**. Try **Matches → Freeze → Difference → Max detail** if stereo decoding and HEIC encoding are available. Choose **Back** to keep inspecting the movie. **Save HEIC** leaves the inspector. If only the base view is available, demonstrate the timestamp lookup, then choose **Done** and **? → Pair 121 photo** or open [the saved HEIC](Media/Solar-Lunar-121.heic) to inspect both saved eyes. On visionOS 26 or later, use the app’s **? → Solar & Lunar** shortcut. The flat photo comparison deliberately avoids assigning a metric depth to an external camera.

**Second minute · Make prediction fail.** Close the viewer and use **? → Hidden stop**. The comparison needs the built-in scenario. Opening an exported take only loads its own ending. At 2.50 s describe the last observation, then choose **Compare continued motion** at the same time. Point out how a single prediction can help or hurt. Use **Rejected rotation** and **Probe → Example pair** to move the error measurement off the anchor origin. In the immersive view choose **Inspector** to get back to the full panel.

**Third minute · Defend a design choice.** With the [measured trajectories](MOTION.md), open `TUM-fr1-plant-lag4.json` and choose **Angle error** in the timeline menu. With Balanced and Adaptive selected, open the menu again and jump to **Display**. By the chart peak, the latest measurement is 240 ms old. Go to **11.582600 s** and compare Sustained (2.0°) with Adaptive (6.2°). Adaptive still wins on whole-replay angular RMS. State the cost of the clean two-pose baseline under noise. Open the [offline fusion experiment](FUSION_RESULTS.md). Rotate the assumed mounting frame and ask when a simpler baseline wins. Without the traces, use **Equal-radius probes** and explain why the attachment and mask use different transforms. On visionOS, try **? → Open another window** before opening the calibration clip. The two control windows share one replay. Each can have its own read-only media inspector.

## Frame 49 or 50?

Open [Watch.html](Media/Watch.html) locally and choose **Frame 49 or 50?** under the main film. You can answer first, then play the [24-second close-up](Media/FrameTiming.webm). Close it to return to the same paused chapter. If the browser cannot play the video, the question and transcript remain available.

| Start | What to notice |
|---|---|
| 0:00 | Two original pictures from one decoded MV-HEVC base view of Hidden stop. Which one is active at 1.623456 s? |
| 0:04 | Frame 49 has started. Frame 50 is nearer, but it is 9.877 ms in the future on the take clock. |
| 0:08 | The Mac slider samples the Balanced reconstruction across 23.456 ms of motion. At the pause the estimated center has moved 7.0 mm. The two pictures remain fixed. |
| 0:14 | The RGB difference map amplifies pixel changes 16 times. The peak is 187 out of 255 before amplification on this encode. Compression can contribute. |
| 0:19 | The visionOS Simulator can show a time comparison with a single decoded view. Eye alignment requires a separate check with both tagged views. |

The close-up combines decoded frames, titles, a diagram, a scripted sequence of native Mac slider values and a Simulator view. The slider movement is slowed for inspection. The film does not measure playback latency. [Read the frame request study](FRAME_REQUESTS.md) for the effect of a one-third microsecond timing error.

## Scene guide

| Start | Scene | What to look for |
|---|---|---|
| 0:00 | Which picture belongs here? | One eye of Solar & Lunar shows two bright pins in motion. The calibration movie was created in Metal and encoded as stereo MV-HEVC. |
| 0:05 | One playhead, two pictures | Eight seconds and 240 pairs average to 30 fps. The actual cadence runs at 30, 24, 40 and 30 Hz. At 4.500 s the correct pair is 121. A fixed-rate lookup selects 136, 375 ms later. |
| 0:12 | Two offsets | The chart measures a different offset. Pair 121 starts 500 ms after its own slot on a uniform 30 Hz grid. The timing view compares the same eye at two different times. |
| 0:18 | Read the time from the pixels | The Mac inspector reads the two bright pin positions without receiving a timestamp, index or eye tag. Pair 121 is unique. In the other picture, the pins fit both pair 66 and pair 136. |
| 0:23 | A second clue | The left-eye crops are 2⅔ seconds apart. The four compass rays repeat every 90°. Near the lunar pin the direction estimate shifts by 29.84°, enough to separate the two candidates. |
| 0:30 | Put the time to the test | The rays select 136. Each picture fits its own file timestamp. The fixed-rate lookup still selects a picture 375 ms late. All 15 deliberate picture or eye substitutions were flagged, but three pictures between expected times produced wrong identifications. |
| 0:36 | Two eyes, one time | The Matches view reads the left and right tags of one sample. The selected patch shifts 11 pixels horizontally and zero vertically. All 240 reverse reads of this clip matched continuous decoding. |
| 0:41 | Freeze pair 121 | Freeze uses the original two decoded pictures. Reopening the HEIC reveals a peak channel difference of 44 out of 255 in the left eye. The visible error map amplifies differences 16 times. |
| 0:46 | The price of detail | Max detail reduces that peak to 2. Left-eye RGB PSNR rises from 41.5 to 52.7 dB. The stereo photo grows from 0.43 to 1.01 MiB. Save uses the bytes reopened for review. |
| 0:52 | Find an injected fault | A test movie has a vertical shift on frame 11. Other flags still need inspection. On an M2 Pro, reusing one reader and three workers reduced median scan time for 240 pairs from 6.34 to 1.02 seconds. |
| 0:58 | When to withhold depth | The selected pair has 21 matches and a median vertical offset of two pixels. The inspector withholds depth labels. This deliberately faulty movie is shown only as a flat diagnostic. |
| 1:03 | Two endings to an occlusion | Both simulated boxes share the same observations. At 2.50 seconds the stopped box has 0 mm hold error and 24 mm prediction error. If it keeps moving, the errors are 150 mm and 126 mm. Gold is the hidden reference. |
| 1:10 | A false turn | A 126° rotation outlier moves a phone’s center about 81 mm while its origin barely moves. Balanced rejects the jump. Center error falls to about 0.5 mm on this example. |
| 1:15 | Measure at the attachment | The same error grows with distance from the pivot. Pin A is 168 mm off under Hold and about 0.5 mm off under Balanced. The pins and modeled values stay in object coordinates. |
| 1:20 | Delayed measured motion | With four samples of simulated delay on the TUM RGB-D Freiburg 1 plant trajectory, whole-replay angular RMS drops from 1.56° under Sustained to 1.18° under Adaptive. |
| 1:27 | A second measured sensor | In the offline TUM VI experiment, 44,953 paired queries use 40 ms optical and 5 ms IMU delivery delays. RMS at an 81 mm attachment is 8.330 mm for Adaptive, 3.839 mm for optical velocity and 0.782 mm with fusion. The fused peak is still 42.97 mm. |
| 1:35 | Break the calibration | Rotating the assumed sensor mount by 15° increases the fused RMS to 4.788 mm, worse than optical velocity. The IMU was attached to the moving body. Headset motion cannot stand in for an independent prop. |
| 1:41 | Two probes in RealityKit | In the visionOS Simulator, two synthetic probes at equal radius measure 3.906 and 1.953 in normalized units. The ideal axial magnitude is twice the equatorial magnitude. |
| 1:48 | Recover the controls | In another Simulator replay, closing the studio pauses playback. A control in the immersive space restores the window. Playback waits for an explicit resume. |
| 1:54 | What remains unmeasured | Physical Vision Pro verification is open. Check registration against an external reference, motion-to-photon latency, recovery and stereo comfort over a sustained session. |

## Reproduce the evidence

- [Timing and scan](STEREO_LAB.md) describes the synthetic movie, continuous and reverse reads, timing offsets, injected fault and scanner benchmark. The faulty asset is excluded from the sample media.
- [Reading the dials](PICTURE_TIME.md) explains how one picture can identify two possible times and why the compass can still give a wrong answer.
- [Freeze](STILLS.md) gives the [0.95](Media/Solar-Lunar-121.heic) and [maximum](Media/Solar-Lunar-121-Max.heic) comparison photos and the original camera assumptions.
- [Optical motion](MOTION.md) and [optical plus inertial](FUSION_RESULTS.md) distinguish the two datasets, query clocks, errors and recoveries.
- [Physical device protocol](HARDWARE_VALIDATION_CHECKLIST.md) lists the measurements still required. A Simulator recording cannot establish binocular presentation, room alignment, comfort, accessibility on hardware or power consumption.

## Rehearse in the visionOS Simulator

Use an isolated Simulator with a test installation. In Xcode, edit the **Run** action of a local scheme, add one of these launch arguments and start a fresh process. Remove the arguments when done. These shortcuts are compiled for the Simulator only. They may replace an unsaved replay and can open or close the app's windows. None starts a hardware provider.

| Argument | What opens |
|---|---|
| `--demo-guide` | The paused studio and help sheet. Choose **Open another window** before opening a media sheet. |
| `--demo-lab` | The bundled movie and its peak timing deviation, over the rotation example. Requires visionOS 26 or later. |
| `--demo-lab --read-pins` | Pair 121 and the ambiguity in the other picture. Substitute `--read-rays` to show the compass check. |
| `--demo-lab-photo` | The separate saved HEIC of pair 121, without opening the video. |
| `--demo-windows` | The same inspector beside the shared probe replay when multiple windows are available. |
| `--demo-adaptive` | Rotation close-up with two pins, hold comparison and center error. |
| `--demo-probes` | The synthetic equal-radius pair in mixed immersion. |
| `--demo-recovery --play-replay --restore-controls` | Start at 1.50 s, request playback, enter the immersive space, dismiss the studio windows and request controls again after two seconds. Playback should remain paused. Reduce Motion suppresses the play request. Omit `--restore-controls` to try **Open controls** yourself. |

A second control window should never apply these launch presets again. Keep the Simulator visible while observing transitions. With base-view decoding only, the timing demo remains available. Use **Open** on a saved spatial photo for a separate check of the two HEIC views.

Additional file import checks use the app container's **Documents** folder. On a disposable installation, use Xcode's container tools or `xcrun simctl get_app_container` with the installed application identifier to locate its data. Stage copies only. `--demo-native` reads `Solar-Lunar.mov`. `--demo-timing` reads the same copy at its timing peak, falling back to the bundled clip when the copy is missing. `--demo-open-photo` reads `FieldAnchorDemo.heic`. `--demo-movie` expects a FieldAnchor-authored `FieldAnchorDemo.mov` with an embedded take. `--demo-frame` accepts either the Standard or Spatial version and selects 1.623456 s or the end of a shorter take. On visionOS 26 or later it opens the stereo inspector when the file and decoder support it and [**Frame timing**](MEDIA.md#two-times-in-one-view) when only a single view is available. Use `--demo-frame --timing-only` on 26 or later to request the single-view comparison even with stereo support. Earlier systems pause and display a version requirement.

For a short follow-up to the film, use the exported **Hidden stop** take. At this pause, invite the viewer to pick frame 49 or 50. Frame 50 is nearer, but starts 9.877 ms in the future. Toggle **Changes** to see how little separates the pictures. Slide back to **Frame start**, then **Reset**. Balanced estimates a 7.0 mm center shift. Those numbers come from the embedded motion, while the change map uses the two decoded pictures.
