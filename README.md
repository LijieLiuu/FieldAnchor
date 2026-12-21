# FieldAnchor

FieldAnchor attaches an ideal dipole field to a tracked object. Use the same motion on Mac and visionOS to ask two questions. **Where should the attachment be now? Which stereo picture actually belongs there?** The app pairs an ARKit and RealityKit tracking scene with a SwiftUI replay editor, an AVFoundation media pipeline and a stereo inspector.

[Watch the two-minute showcase](BoxFieldLab/Docs/Media/FieldAnchor-Studio.webm) · [Frame 49 or 50? (24 s)](BoxFieldLab/Docs/Media/FrameTiming.webm) · [One report changes the prediction (60 s)](BoxFieldLab/Docs/Media/MotionInputs.webm) · [Scene guide and live demo](BoxFieldLab/Docs/SHOWCASE.md) · [Engineering review](BoxFieldLab/Docs/REVIEW.md)

![Two decoded pictures and their times in the FieldAnchor inspector](BoxFieldLab/Docs/Images/Timing.png)

**Solar & Lunar** is an original eight-second calibration movie. There are 240 pairs. At 4.500 s, pair 121 is current. Assuming 30 fps selects pair 136, which starts **375 ms later**. The chart shows a different number, the **500 ms** offset between pair 121 and its own slot on a uniform grid. [Check the timing and the decoded pixels](BoxFieldLab/Docs/STEREO_LAB.md).

### Start with the timing demo

For the offline film, open [Watch.html](BoxFieldLab/Docs/Media/Watch.html) from a local checkout. Choose any of 20 scenes, use **Hold final frame** to read a result, or try either short question before watching its answer. GitHub displays the source of the HTML page.

- **Mac, macOS 26+.** From the repository root run `swift run -c release FieldAnchor`, then **Open** [Solar-Lunar.mov](BoxFieldLab/Docs/Media/Solar-Lunar.mov) from `BoxFieldLab/Docs/Media`. Choose **Timing → Peak**. When the inspector says **2D only**, choose **Peak** directly. No encoder or sample download is needed.
- **visionOS 26+.** Run the Xcode target. To see playback alongside the inspector, choose **? → Open another window** first, where available. Then choose **? → Solar & Lunar** in one window. The built-in movie opens at its peak offset.

1. Step a pair with **Shift + Right Arrow**, then choose **Peak**. Both pictures show one camera at different times. A base-view decoder still supports this comparison. It cannot establish eye identity.
2. Select **Read dials**. Keep the original filename `Solar-Lunar.mov` so the calibration controls are available. The pins in the second picture fit two different times. Choose **Use rays**. The compass selects **pair 136** without giving the reader a timestamp. [What fooled the check](BoxFieldLab/Docs/PICTURE_TIME.md).
3. With stereo decoding, choose **Matches** to see two eyes at one time. With HEIC encoding available, choose **Freeze** to review a spatial photo of that pair. Switch between **Movie**, **HEIC** and **Difference**, then compare **Max detail**. **Save HEIC** uses the bytes you reviewed. [See how conversion is measured](BoxFieldLab/Docs/STILLS.md).
4. Choose **Back** to return to the movie without saving. If you used **Save HEIC**, reopen the movie after the save dialog. Play, pause and check the exact interval. The movie has its own preview player and leaves the replay controls independent.

**2D only?** Close the movie and choose **? → Pair 121 photo** in the visionOS app. This loads a separate [saved HEIC](BoxFieldLab/Docs/Media/Solar-Lunar-121.heic) showing both views from the original movie. It has no timeline. With a source checkout, use **Open** on the same file.

To give the Mac app **Demo → Solar & Lunar Timing** (⌘6) and **Pair 121 Photo** (⌘7), build a local bundle with the supplied movie on a Mac with stereo decoding. To regenerate the movie from its Metal scene, use [the lab instructions](BoxFieldLab/Docs/STEREO_LAB.md) with both stereo encode and decode available.

```sh
lab=$(mktemp -d)
bash Tools/desktop.sh --with-lab BoxFieldLab/Docs/Media/Solar-Lunar.mov "$lab/FieldAnchor.app"
open "$lab/FieldAnchor.app"
```

### Can a single report undo a forecast?

Choose **Demo → Motion Inputs** (⌘8) in a Mac bundle from `Tools/desktop.sh` or **? → Motion inputs** on visionOS. The example needs macOS 26 or visionOS 26 and works with a 2D decoder. Try **Stop → 1 µs before → At event**. Picture 64 stays fixed. One simulated report turns a **+0.985 mm** prediction into a **−0.039 mm** net shift along X. Compare that with **Cruise**, where the report adds to the prediction. [Reproduce the experiment or inspect the original MOV](BoxFieldLab/Docs/POSE_TIMING.md).

![A 60 Hz report arriving after the end of a slide almost cancels predicted motion inside picture 64](BoxFieldLab/Docs/Images/MotionInputs.png)

Choose **Requests**. The starts of Cruise and Stop are **600 ms apart**. On the test Mac, default thumbnail generation returned picture **59** twice. Select **Zero tolerance** to ask for both starts precisely. The panel measures the actual replies on your system. [See the two pictures and check their pixels](BoxFieldLab/Docs/FRAME_REQUESTS.md#one-picture-for-two-requests).

**Now try the reverse.** Select **Default → One tick**. Two requests only **16.7 µs** apart fall inside picture 44. On this Mac the thumbnails came back **966.667 ms** apart. **Zero tolerance** selected picture 44 twice, with timestamps earlier than both requests. [Inspect the evidence](BoxFieldLab/Docs/FRAME_WINDOWS.md) or download [Frame-43.html](BoxFieldLab/Docs/Media/Frame-43.html) and open it locally to explore two recorded examples without Xcode.

### Then break the prediction

![FieldAnchor showing an 80 ms delivery delay and the error of holding the most recent observation](BoxFieldLab/Docs/Images/Delay.jpg)

In this synthetic slide the object moves at 300 mm/s. A report delivered 80 ms late is already **24 mm behind**. At this frame the Balanced estimate is **5.7 mm behind**. Choose **⌘1 → Compare continued motion** to see why extrapolation can also hurt. Use the built-in example for this comparison. An exported take has no link to the other ending.

## Run it

Use a Mac with Xcode 26 or newer selected, including Swift 6 and the macOS SDK. The desktop app targets macOS 15. Movie writing and decoded movie-pair inspection use the macOS 26 or visionOS 26 media APIs. Stereo operations depend on device codec support. All examples run locally from source with no external Swift packages.

```sh
swift run -c release FieldAnchor
```

For a double-clickable, locally signed Mac build, run `bash Tools/desktop.sh`. It creates `.local/FieldAnchor.app`, or you can pass a new destination ending in `.app`. The script refuses to overwrite an existing app. Use [the bundle check](BoxFieldLab/Docs/MEDIA.md#local-file-access-and-packaging) to verify the shipped media, platform resources and privacy manifest.

On visionOS, open [BoxFieldLab.xcodeproj](BoxFieldLab.xcodeproj) in Xcode. Choose the **BoxFieldLab** scheme and an Apple Vision Pro simulator or a paired device. Install the visionOS SDK first. The target supports visionOS 2 and later. Select your signing team and a unique bundle identifier for a device build. The simulator supports Replay, Manual and the mixed immersive scene. Only a physical headset with a matching reference object can validate live tracking.

## Five built-in examples

Open **?** on either platform, or use the Mac **Demo** menu. Shortcuts **⌘1–5** replace the current take, filter and pins with a paused example using the Balanced filter. Export any edits you want to keep first. The saved inspectors **⌘6–8** preserve the take when included in the app bundle.

| Mac | Example | Try this |
|---|---|---|
| ⌘1 | Hidden stop | At 2.50 s, choose **Compare continued motion**. Both histories have identical observations through the gap. Prediction incurs 24 mm error after the stop, then saves 24 mm if motion continues. |
| ⌘2 | Delivery delay | Compare the 40 ms and 80 ms passes. Switch the chart to **Pose age**. |
| ⌘3 | Rejected rotation | Choose **Center error** and enable **Hold**. A false 126° phone rotation moves its center about 81 mm even when translation barely changes. |
| ⌘4 | Equal-radius probes | Compare two points on the same plane. Follow the contours inward as the modeled field doubles at each step. The axial pin reads twice the equatorial value. Expand **Set coordinates** for keyboard placement. |
| ⌘5 | Inspect spatial photo | Step between matching details in the decoded eyes. Check **Coverage** for rejected patches, then inspect calibration under **Left** or **Right**. |

![Equal-radius probes on a plane through a synthetic field, with contours at doubling values](BoxFieldLab/Docs/Images/Probes.jpg)

**Space** toggles playback. **Left** and **Right** step by event in a replay. Select the clock or use **⌘G** to go to a specific time in seconds with up to six decimal places. Drag to orbit, pinch to zoom and reset with the viewfinder. **Evaluate** runs ten synthetic scenarios across three presets. **Shared samples** compares presets at the same visible instants in the same tracking state. A hard interval hidden by one filter can drop out for all three. Check sample counts and lost time alongside RMS.

**Why is this pose 103.456 ms old?** In **Delivery delay** (⌘2), go to **4.523456** with **⌘G** and choose [**Pose timing**](BoxFieldLab/Docs/POSE_TIMING.md#which-observation-is-the-renderer-using) (⌘I). The accepted position was sampled at 4.420000 s and arrived at 4.500000 s. Choose **Compare poses** to step across the next event using one camera. Closing the sheet preserves your original time.

For a closer look, choose **Close-up** (the magnifying glass in a small window). The replay pauses and the camera frames this instant. Orbit or zoom independently of the overview. Switch filters to compare them with the same framing. Choose **Overview**, play or move the playhead to return. The inspection camera only affects the preview.

Try **⌘3 → Probe → Example pair** at 3.50 s. Holding the false rotation puts pins A and B **168.0 mm** and **210.2 mm** from their references. Their displayed errors are **0.5 mm** and **0.7 mm**. The ideal field strength stays constant at each local point. Recorded takes without a reference show the shift between raw and displayed positions.

## Replay measured camera motion

[Drive a virtual phone with six optical trajectories](BoxFieldLab/Docs/MOTION.md) from the TUM RGB-D benchmark. The example takes use measured poses and simulated delivery. In `plant`, choose **Angle error** in the timeline menu. Press **⌘G**, enter **11.582600** and select **Close-up**. Under **3D rotation**, switch from **Sustained** to **Adaptive**. Angle error rises from **2.0° to 6.2°** while whole-replay angular RMS falls from **1.56° to 1.18°**. The larger local error follows a gap in the observations.

The [offline inertial study](BoxFieldLab/Docs/FUSION_RESULTS.md) adds a second measured sensor on the moving body. Compare it with optical velocity, change the simulated delay or mounting alignment, and inspect the failure cases. Create an interactive report locally with `python3 Tools/fusion-report.py --output /tmp/fieldanchor-study.html`. Pick an unused output filename on repeat runs. No headset IMU substitutes for an independently moving object.

Open [Trace Inspector](BoxFieldLab/Docs/Media/Trace-Inspector.html) locally to step through three moments. In **Room 6**, step back from reacquisition to see the missing score. In **Room 5**, select **Noisy** to see how a 0.2 µs cutoff difference changes which IMU sample the predictor can use. The [delivery audit](BoxFieldLab/Docs/FUSION_TRACE.md) compares all 19 methods with a replay restricted to the observations available at each query.

## Inspect an original movie

1. Start **Hidden stop** with **⌘1**. Choose **Export** and save a **Spatial** QuickTime movie, or choose **Standard** for annotated H.264.
2. **Open** the exported movie. AVPlayer drives the playhead. Switch between the **Original** and the **Reconstruction**. On Mac the live player shows a 2D preview.
3. Choose the clock (**⌘G**), enter **1.623456** and press **Go**. Frame 49 was authored at 1.600000 s. The model estimates 7.0 mm of movement in the intervening 23.456 ms.
4. Choose **Frame timing** (or **Timing** beside **Inspect stereo frame**). Frame 50 starts in **9.877 ms**. It’s closer, but frame 49 is still active. Move the slider and watch the estimates change while the images stay fixed. **Reset** returns to the paused pose. **Inputs** attributes the whole 7.04 mm to continued prediction. [**Changes** reveals small pixel differences](BoxFieldLab/Docs/MEDIA.md#two-times-in-one-view).
5. For the spatial export on a stereo-capable device, **Inspect stereo frame** decodes both views of the original MV-HEVC sample. **Scan movie** checks the entire timeline. **Inspect pair** returns to the selected original. **Freeze** makes a still from the selected pair. The Export panel independently renders a new still at the playhead.
6. Use **Go to time → Use frame start → Go** to align the two times. Change the filter, then **Restore original filter**. The encoded images stay the same.

![Both eyes of an original spatial movie at a playhead between video samples](BoxFieldLab/Docs/Images/MovieFrame.jpg)

FieldAnchor also opens its own JSON takes and [supported calibrated stereo HEIC files](BoxFieldLab/Docs/STILLS.md). Choose **Open** on a saved photo to inspect its original pixels and calibration. Closing the read-only inspector returns you to the existing session. The image contains no replay timeline.

**Movies contain relative motion data.** Review the [formats and privacy notes](BoxFieldLab/Docs/MEDIA.md) before sharing a recording. A spatial HEIC omits the pose log. An imported movie’s pixels can still include personal information. The field is illustrative and has no physical units.

## Verify a checkout

Use [a macOS version that runs your selected Xcode](https://developer.apple.com/support/xcode/). The demo and verification scripts require macOS 26 or later. Keep the full Git history to compare with the archived implementation.

```sh
swift test
bash Tools/verify.sh
bash Tools/verify.sh --stress
bash Tools/verify.sh --turns
bash Tools/verify.sh --adaptive
bash Tools/verify.sh --inputs
python3 -BO Tools/audit.py
```

The [offline audit](Tools/audit.py) uses Python 3.9 or later with no additional packages. It checks eight studies, the process records and reported measurements without a codec or headset. Use `-v` to view the calculations. It also runs independently of Xcode on the stored files. The [rotation study](BoxFieldLab/Docs/ROTATION_RETURNS.md) explains why a change that reduced mean angular RMS by 18.05% after a gap failed the release criteria. With the 18 original local data files, [rebuild all 15 tracking tables](BoxFieldLab/Docs/MOTION.md#rebuild-the-tracking-evidence). The [picture-time study](BoxFieldLab/Docs/PICTURE_TIME.md#reproduce) also has an independent run from generated pixels. The verification script runs release tests, renders temporary media, checks color and timing, compares the embedded take with the sidecar and decodes every available eye. Stress mode adds concurrent exports and a 60-second take with 8,192 events. The [fixed-probe demo](BoxFieldLab/Docs/MEDIA.md#what-moves-with-the-object) compares a moving pair with cells anchored to the exported grid. With a standalone Godot 4 executable in `PATH` or `GODOT_BIN` it also checks the macOS volume archive in an isolated project. Without Godot it reports that step as skipped.

To keep the generated files for inspection, run `bash Tools/demo.sh FieldAnchorSample hiddenStop` from the repository root with a new output folder. Other examples include `delayedSlide`, `phoneLift`, `hiddenMotion` and `--stress`. Use `--turns` in place of the scenario for a version 3 phone take with sustained turns enabled, or `--adaptive` for the version 4 comparison.

## Technical notes

- [Engineering review](BoxFieldLab/Docs/REVIEW.md) traces the decisions, rejected alternatives and validation gaps back to the [plan](BoxFieldLab/Docs/ENGINEERING_PLAN.md).
- [Architecture and estimator](BoxFieldLab/Docs/README.md) covers timing, recovery, field attachment and the source map.
- [Media and data formats](BoxFieldLab/Docs/MEDIA.md) covers the stereo rig, screen-space checks, file limits and Godot handoff.
- [Which picture came back?](BoxFieldLab/Docs/FRAME_REQUESTS.md#one-picture-for-two-requests) compares the live result to independent decoded pixels.
- [One tick](BoxFieldLab/Docs/FRAME_WINDOWS.md) changes the request time inside a picture. [Conversion path](BoxFieldLab/Docs/SLIDE_COLOR.md) changes how two images of the same instant compare.
- [Can I reproduce the same picture?](BoxFieldLab/Docs/ENCODE_REPEATABILITY.md) separates drawing, encoding, sample order and pixel identity.
- [Why did the A change color?](BoxFieldLab/Docs/PROBE_COLOR.md) follows one intermittent rendering failure to a controlled test.
- [Experiments and tradeoffs](BoxFieldLab/Docs/BENCHMARKS.md) includes commands, workloads and failure cases.
- [Hardware validation](BoxFieldLab/Docs/HARDWARE_VALIDATION_CHECKLIST.md) separates the simulator and Mac evidence from headset checks.
- [Third-party notices](BoxFieldLab/Docs/THIRD_PARTY_NOTICES.md) covers the upstream box reference license and benchmark credits.
