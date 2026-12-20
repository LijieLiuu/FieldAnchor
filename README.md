# FieldAnchor

FieldAnchor attaches an ideal magnetic field to a tracked object, then lets you replay the motion and see how well the attachment held. The visionOS app uses ARKit and RealityKit. The Mac app uses the same estimator, recordings and media pipeline.

![FieldAnchor showing an 80 ms delivery delay and the error of holding the most recent observation](BoxFieldLab/Docs/Images/Delay.jpg)

In this synthetic slide the object moves at 300 mm/s. A report delivered 80 ms late is already **24 mm behind**. At this frame the Balanced estimate is **5.7 mm behind**. Try the hidden stop next to see why extrapolation can also hurt.

## Run it

Use a Mac with Xcode 26 or newer selected, including Swift 6 and the macOS SDK. The desktop app targets macOS 15. Movie writing and decoded movie-pair inspection use the macOS 26 or visionOS 26 media APIs. Stereo operations depend on device codec support. All examples run locally from source with no external Swift packages.

```sh
swift run -c release FieldAnchor
```

For a double-clickable, locally signed Mac build, run `bash Tools/desktop.sh`. It creates `.local/FieldAnchor.app`, or you can pass a new destination ending in `.app`. The script refuses to overwrite an existing app.

On visionOS, open [BoxFieldLab.xcodeproj](BoxFieldLab.xcodeproj) in Xcode. Choose the **BoxFieldLab** scheme and an Apple Vision Pro simulator or a paired device. Install the visionOS SDK first. The target supports visionOS 2 and later. Select your signing team and a unique bundle identifier for a device build. The simulator supports Replay, Manual and the mixed immersive scene. Only a physical headset with a matching reference object can validate live tracking.

## Five experiments

Open **?** on either platform, or use the Mac **Demo** menu. Each shortcut replaces the current take, filter and pins with a paused example using the Balanced filter. Export any edits you want to keep first.

| Mac | Example | Try this |
|---|---|---|
| ⌘1 | Hidden stop | At 2.50 s, choose **Compare continued motion**. Both histories have identical observations through the gap. Prediction incurs 24 mm error after the stop, then saves 24 mm if motion continues. |
| ⌘2 | Delivery delay | Compare the 40 ms and 80 ms passes. Switch the chart to **Pose age**. |
| ⌘3 | Rejected rotation | Choose **Center error** and enable **Hold**. A false 126° phone rotation moves its center about 81 mm even when translation barely changes. |
| ⌘4 | Equal-radius probes | Compare two points on the same plane. Follow the contours inward as the modeled field doubles at each step. The axial pin reads twice the equatorial value. Expand **Set coordinates** for keyboard placement. |
| ⌘5 | Inspect spatial photo | Step between matching details in the decoded eyes. Check **Coverage** for rejected patches, then inspect calibration under **Left** or **Right**. |

![Equal-radius probes on a plane through a synthetic field, with contours at doubling values](BoxFieldLab/Docs/Images/Probes.jpg)

**Space** toggles playback. **Left** and **Right** step by event in a replay. Select the clock or use **⌘G** to go to a specific time in seconds with up to six decimal places. Drag to orbit, pinch to zoom and reset with the viewfinder. **Evaluate** runs ten synthetic scenarios across three presets. **Shared samples** compares presets at the same visible instants in the same tracking state. A hard interval hidden by one filter can drop out for all three. Check sample counts and lost time alongside RMS.

For a closer look, choose **Close-up** (the magnifying glass in a small window). The replay pauses and the camera frames this instant. Orbit or zoom independently of the overview. Switch filters to compare them with the same framing. Choose **Overview**, play or move the playhead to return. The inspection camera only affects the preview.

Try **⌘3 → Probe → Example pair** at 3.50 s. Holding the false rotation puts pins A and B **168.0 mm** and **210.2 mm** from their references. Their displayed errors are **0.5 mm** and **0.7 mm**. The ideal field strength stays constant at each local point. Recorded takes without a reference show the shift between raw and displayed positions.

## Replay measured camera motion

[Drive a virtual phone with six optical trajectories](BoxFieldLab/Docs/MOTION.md) from the TUM RGB-D benchmark. The example takes use measured poses and simulated delivery. In `plant`, pause at **20.792300** and select **Close-up**. Switch **Follow sustained turns** on and off. Compare angle and center errors at the same instant. The [measurements](BoxFieldLab/Docs/Measurements/mocap.csv) include clean and noisy inputs, a two-sample predictor and cases where a better average hides larger peaks.

## Inspect an original movie

1. Start **Hidden stop** with **⌘1**. Choose **Export** and save a **Spatial** QuickTime movie, or choose **Standard** for annotated H.264.
2. **Open** the exported movie. AVPlayer drives the playhead. Switch between the **Original** and the **Reconstruction**. On Mac the live player shows a 2D preview.
3. Choose the clock (**⌘G**), enter **1.623456** and press **Go**. Frame 49 was authored at 1.600000 s. The model estimates 7.0 mm of movement in the intervening 23.456 ms.
4. On a stereo-capable device, **Inspect stereo frame** decodes both views of the original MV-HEVC sample. The photo inspector renders a new still at the playhead.
5. Use **Go to time → Use frame start → Go** to align the two times. Change the filter, then **Restore original filter**. The encoded images stay the same.

![Both eyes of an original spatial movie at a playhead between video samples](BoxFieldLab/Docs/Images/MovieFrame.jpg)

FieldAnchor also opens its own JSON takes and stereo HEIC exports. Choose **Open** on a saved photo to inspect its original pixels and calibration. Closing the read-only inspector returns you to the existing session. The image contains no replay timeline.

**Movies contain relative motion data.** Review the [formats and privacy notes](BoxFieldLab/Docs/MEDIA.md) before sharing a recording. A clean spatial HEIC omits the pose log. The field is illustrative and has no physical units.

## Verify a checkout

Use [a macOS version that runs your selected Xcode](https://developer.apple.com/support/xcode/). The demo and verification scripts require macOS 26 or later. Keep the full Git history to compare with the archived implementation.

```sh
swift test
bash Tools/verify.sh
bash Tools/verify.sh --stress
bash Tools/verify.sh --turns
```

The verification script runs release tests, renders temporary media, checks color and timing, compares the embedded take with the sidecar and decodes every available eye. Stress mode adds concurrent exports and a 60-second take with 8,192 events. The [fixed-probe demo](BoxFieldLab/Docs/MEDIA.md#what-moves-with-the-object) compares a moving pair with cells anchored to the exported grid. With a standalone Godot 4 executable in `PATH` or `GODOT_BIN` it also checks the macOS volume archive in an isolated project. Without Godot it reports that step as skipped.

To keep the generated files for inspection, run `bash Tools/demo.sh FieldAnchorSample hiddenStop` from the repository root with a new output folder. Other examples include `delayedSlide`, `phoneLift`, `hiddenMotion` and `--stress`. Use `--turns` in place of the scenario for a version 3 phone take with sustained turns enabled.

## Technical notes

- [Architecture and estimator](BoxFieldLab/Docs/README.md) covers timing, recovery, field attachment and the source map.
- [Media and data formats](BoxFieldLab/Docs/MEDIA.md) covers the stereo rig, screen-space checks, file limits and Godot handoff.
- [Experiments and tradeoffs](BoxFieldLab/Docs/BENCHMARKS.md) includes commands, workloads and failure cases.
- [Hardware validation](BoxFieldLab/Docs/HARDWARE_VALIDATION_CHECKLIST.md) separates the simulator and Mac evidence from headset checks.
- [Third-party notices](BoxFieldLab/Docs/THIRD_PARTY_NOTICES.md) covers the upstream box reference license and benchmark credits.
