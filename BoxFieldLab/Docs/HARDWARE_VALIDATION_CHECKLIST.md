# Apple Vision Pro validation

[Quick start](../../README.md) · [Media guide](MEDIA.md) · [Benchmark evidence](BENCHMARKS.md)

**No physical headset run is claimed here.** This is the protocol for the next device session. Record failures, unsupported capabilities and skipped cases alongside successes.

## Before the session

- [ ] Record the Git revision, Xcode build, SDK, headset model, visionOS version, room lighting, reference ID, object dimensions and operator. Keep recordings local unless the participants have agreed to share them.
- [ ] Use a Release build for timing. Choose the BoxFieldLab scheme and configure signing for your headset. Start with the diagnostic overlays off and the Balanced preset.
- [ ] Choose a trained reference that matches the actual physical object. The inherited catalog contains `Box.referenceObject`, `Keyboard.referenceObject` and `Phone.referenceObject` in [Resources/ReferenceObjects](../Resources/ReferenceObjects). A generic object of the same category may not match. For a new object use [Apple's reference object workflow](https://developer.apple.com/documentation/visionos/exploring_object_tracking_with_arkit). Check provenance and redistribution rights before sharing reference assets.
- [ ] Mark two measured positions on a table and a known orientation for a rigid object. Choose a trusted independent reference if you plan to report absolute registration error. ARKit updates and the view derived from them are correlated.

## Baseline and access

1. In **Replay**, start **Hidden stop** and enter the mixed space. Check depth, scale, orientation, menu readability and reachability. Scrub backwards and forwards. Verify that pose, field and timeline agree at a repeatable time. Toggle the procedural and original asset views.
2. In **Manual**, hide the box, wait for the pose to fade and the diagnostics to settle, then show it again. Ensure playback resumes and stale trails do not jump between sources.
3. Select **Vision Pro**, pick one reference and **Enter space**. Before acquisition, check that both the preview and compact controls name the requested object. With **Any loaded reference**, check that the label changes to the actual target on acquisition. Deny world sensing on the first run. Verify that the app explains the state and that Replay still works. Grant access in Settings and choose **Restart tracking**. Log the actual authorization and provider state. An unsupported provider is different from a denied request.
4. Load several references, then one at a time. In a separate development build with a missing optional asset, check that usable references still work, skipped assets are reported and an explicitly missing selection fails cleanly. Restore the original bundle before measurement.

## Motion and recovery

Use at least five passes per condition. Keep source, target selection and filter fixed within a pass. Record observed rate, update-to-app offset or aligned-clock status, pose age, correction, gap count and whether the anchor ID changed.

| Condition | What to verify |
|---|---|
| Stationary for 10 s | Estimate remains attached with no growing drift. The window fits the first bounds and preserves manual zoom. Measure raw and displayed jitter after acquisition. |
| Slow slide, abrupt stop, reversal | Inspect residual lag, overshoot and reacquisition. Compare hold on a recording only when an independent reference is available for error scoring. |
| Yaw near ±180° and a real 120° turn after occlusion | Check for a one-frame symmetry flip and for a real turn that stays incorrectly suppressed. |
| Raw and display trails | In **Pose & events**, toggle **Show raw observation**. Confirm that raw axes, ghost, trail and bounds become unavailable together. Each visible rejected jump should retain its original update time. Recheck field visibility and the asset label during probe use. |
| Phone lift with pitch and roll | The field rotates about the local object center. Check that the center can move even when the origin is almost fixed. Heading may disappear for a vertical forward axis. |
| Brief cover, extended cover, removal | Watch for prediction, fading and expiry. An explicit removal must hide immediately. Record the actual ARKit events before judging a missing fade. After a full loss, recover the same ID outside the preview. An automatic camera should refit. Repeat after manually zooming and check that the camera stays put. |
| Two matching objects in view | No velocity bridge between identities. Probes and history reset on a new subject. A recording never combines different anchors. |
| Walk around the stationary object | Check alignment from different viewpoints, near-field clipping and text stability. Compare raw versus corrected gizmos. |
| Reference tilted against the upright prior | Compare with full orientation enabled. Document which mode makes physical sense for the target. |

On supported SDK and OS versions, the **Moving object** toggle is available for one selected reference. Compare normal and high-rate modes with the same motion. Record update frequency, anchor removals, thermal state and energy. A higher provider rate can increase power use and change removal behavior. See [Apple's reference tracking configuration](https://developer.apple.com/documentation/visionos/using-a-reference-object-with-arkit-in-visionos).

### Follow sustained turns

- [ ] With a rigid phone or tilted reference and full 3D orientation, capture a slow turn, stop, rest and reversal. Record the same sequence with an independent orientation reference if reporting accuracy. Replay one captured take with the option off and on. Check rest jitter, drift during the turn, overshoot at reversal, worst error and recovery. Real takes without external truth should have no error label.
- [ ] While live, confirm a filter change clears probes and history. Recording must prevent a change. With two control windows, open **Tune** in one and change the filter or take in the other. The old draft should close without overriding the new state.
- [ ] Save a take or movie with the option on. Reopen it, verify the original selection and filter, then turn it off and export a separate file. Check that the original is intact.

## Depth and inspection

- [ ] Start with **Reference occlusion** off and a single trained object. With the analytic field visible, turn it on. Check the reported status and inspect the near and far arcs from the front, side and back. Record loading time, steady frame intervals and memory before and after. Repeat with each available reference and the particle asset. A matching bounding box alone cannot prove an accurate scan.
- [ ] Tilt the box 10° and 30° in a stable fixture. Compare upright and full orientation. The mask should follow the physical tilt in both cases and remain independent of **Show raw observation**. Inspect edge flicker and lag under motion. Cover the object, reacquire it, change reference and close the space while a mesh is loading. Check for stale masks and memory growth.
- [ ] Inspect the four contours and both pins. Confirm the depth mask pauses while inspecting, and resumes after closing the section and clearing visible pins. In particle mode the pins disappear when the section closes. Tap the same contour from straight ahead and at grazing angles, recording deviation in normalized coordinates and magnitude. Validate actual targeting before tuning collision thickness.

## Capture and scene lifecycle

- [ ] Verify recording cannot begin before acquisition. Once tracked, press **Record** and immediately interrupt fresh readings. Expect a clean timeout if no acceptable pose arrives within two seconds and the anchor has not been removed. Try again with the object visible. Hold still for the first second, then move, cover, uncover and stop.
- [ ] Review the last recording. Initial conditions can differ because the take begins with a fresh filter. Export JSON, reopen it and compare event order, loss boundaries, terminal silence and locally relative translation. A real capture must not show synthetic truth scores.
- [ ] Try to change source or filter during recording. Verify that an existing take cannot silently disappear. Interrupt capture by backgrounding the app, changing world-sensing access, removing the object and leaving the space in separate passes. During a system pause, check the order of provider state changes and anchor deliveries. Verify the first fresh report can establish the new track and queued reports never overwrite it.
- [ ] On visionOS 26 or later, recenter with the Digital Crown during a tracking run. [World recenter](https://developer.apple.com/documentation/swiftui/worldrecenterphase) should close the old segment and clear its display before a new acquisition. Check that the coordinate jump is absent from playback.
- [ ] Close and restore the inspector during immersive playback. Close the final control window and verify the recovery affordance. Repeat opening and leaving the space. Verify no duplicate entities, update listeners, playheads or continuing capture in the background.

## Spatial media

1. Export a photo at a tracked instant. Use **Matches**, **Coverage**, both eyes and **Spatial** where supported. Compare accepted and attempted patches at full contrast and during a fade. Verify the attached cross markers in Coverage do not appear in the saved HEIC. Check the reported mode, object orientation, window-edge behavior and viewing comfort. Stop viewing if discomfort occurs. Record actual system adjustments and any mode changes. Open the saved HEIC while another replay is paused. Check the same matches and calibration in **Saved stereo photo**, then dismiss it and verify the previous replay and pins remain. Try an ordinary single-view photo and confirm that you can recover from the unsupported-file message.
2. Export a standard movie and spatial movie from the same recording. Reopen both original files. Compare the image time with the pose time before and after a rapid scrub. Test the last event with looping disabled and then resume playback.
3. In a supported stereo decoder, inspect the original movie's eye pair and compare the selected feature in both crops. An ambiguous match should withhold a numerical depth. Confirm that the spatial movie has no diagnostic graphics. The standard movie should retain them.
4. Open another control window. Verify that one window owns the spatial player surface, the other explains the shared playback, and closing the owner allows a handoff. Retune the reconstruction without changing the original. Cancel an import and an export while confirming the current selection survives.
5. Release a playing scrub at the end, then try releasing just inside it. During another drag, pause from a second window or interrupt the app. A cancelled drag must stay paused, including after a new drag from pause. Verify that a system pause, app interruption or failed file does not strand the controls. Compare with a compatible system player. Record the reported playback mode separately from the presence of stereo tags.

## Performance and accessibility

- [ ] Capture Instruments traces for stationary tracking, movement, recovery, hidden targets, a paused replay, both render styles and export. Warm up once. Repeat equally long intervals. Capture main-thread time, frame-time percentiles, missed frames, memory, CPU and GPU work, power and thermal state. Keep diagnostic overlays constant.
- [ ] Compare frame intervals with the actual refresh rate. Idle windows should not keep redrawing indefinitely. A headless entity update time cannot predict GPU cost or delivered frame rate.
- [ ] Check VoiceOver order, keyboard navigation, eye-and-hand selection, Reduce Motion and Differentiate Without Color. Verify the hatched Lost region, match controls, chart adjustment and compact immersive controls.
- [ ] If measuring motion-to-photon latency, synchronize an external measurement with the physical target and displayed result. If that setup is unavailable, report update timing only.

### Find the work in Instruments

Profile the Release app with [RealityKit Trace](https://developer.apple.com/documentation/visionos/analyzing-the-performance-of-your-visionos-app). Add the **os_signpost** instrument and enable dynamic tracing for the subsystem `io.github.lijieliuu.FieldAnchor` in the recording settings **before** you record. A filter applied after capture cannot recover disabled intervals. The [app intervals](../Core/Utilities/FieldTrace.swift) use dynamic tracing with unique IDs per invocation. Each name is static. No filenames, anchor identifiers, coordinates or measurements are logged.

| Interval | Interpretation |
| --- | --- |
| Receive observation | Consume a delivered live event, update diagnostics and handle any identity change. Provider wait is excluded. |
| Display callback | Window display link work. Forced refreshes and deferred drawing are separate. |
| Draw reconstruction | Paint the SwiftUI canvas, including backdrop reuse. Does not include encoding. |
| Update RealityKit scene | Sample the current pose and update the hierarchy on a scene tick. Compare with RealityKit Frames to identify missed deadlines. |
| Load reference mask | Asynchronous USDZ loading, validation and attachment. This interval may include suspension. |
| Prepare replay / Retune replay | Import and analyze a take, or update the filter and derived analysis for an existing one. |
| Seek movie | One issued AVPlayer seek through its completion. A drag can coalesce multiple targets into one request. |
| Export movie | Render, encode, verify and prepare the document, excluding time in the save panel. |

For the packaged Mac app, run the following from the repository after [building the desktop app](../../README.md). Use a new trace path each time. In the app, open a movie, scrub and change the filter.

```sh
xcrun xctrace record --template 'Time Profiler' --instrument os_signpost \
  --recording-options Tools/FieldAnchor.signposts.json --time-limit 30s \
  --output /private/tmp/FieldAnchor.trace \
  --launch -- "$PWD/.local/FieldAnchor.app/Contents/MacOS/FieldAnchor"
```

Check interval counts and durations during scrubbing and playback. Overlapping intervals can come from different windows or tasks. Do not add them together as frame time. A seek or export can include time suspended. A scene update ends before GPU work and presentation. See [Recording performance data](https://developer.apple.com/documentation/os/recording-performance-data).

## Evidence record

| Build and device | Input and reference | Condition and repetitions | Observed data and file | Outcome and next action |
|---|---|---|---|---|
| | | | | |

Keep a separate record for each mode. Mark a result **unsupported** if the required API or codec is unavailable. Mark an unrun check **pending**. Retain short, consented, reproducible examples of any failures.
