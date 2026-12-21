# Apple Vision Pro validation

[Quick start](../../README.md) · [Device setup](#before-the-session) · [Motion](#motion-and-recovery) · [Media](#spatial-media) · [Measurements](#compare-runs) · [Benchmark evidence](BENCHMARKS.md)

**Physical Vision Pro validation is pending.** The Mac measurements cover the recorded workloads. Simulator footage shows the interface and a synthetic RealityKit replay. Neither establishes physical registration, stereo comfort, battery use or motion-to-photon latency. Keep separate records for Mac, Simulator and each headset.

## Rehearse the demo first

Use **?** to open the demo guide. Save any edits before loading a pose example. Those examples replace the take, filter and pins. The video inspector has its own timeline. Stop viewing if you feel discomfort.

1. **Show the timing error.** On visionOS 26 or later, choose **? → Solar & Lunar**. The bundled movie opens at **Peak**. Step away and back. At 4.500 s, pair 121 is current. The 30 fps lookup selects pair 136 at 4.875 s, **375 ms later**. The chart's **+500 ms** compares pair 121 with its own 4.000 s slot. These are two times from one view. A device showing **2D only** can still run this comparison. Select **Read dials**, expect 66 or 136 on the right, then **Use rays** and expect only 136. Check that stepping and returning to Chart keeps the current pair.
2. **Show the same instant in both eyes.** With stereo decoding, choose **Matches**. With HEIC encoding, choose **Freeze → Difference**, switch eyes and toggle **Max detail**. Compare the peak channel change, RGB PSNR and file size. Use **Back** to return to pair 121. Play, pause and inspect the selected interval. **Done** returns to the studio. If the movie is base-view only, choose **? → Pair 121 photo** and inspect both saved HEIC views. Record this as a separate file check. [Save and verify the actual file](#freeze-and-save).
3. **Show the prediction limit.** Choose **? → Hidden stop**. At 2.50 s, select **Compare continued motion**. The observations through that instant are identical. The hidden reference changes while the prediction stays the same. Choose **? → Rejected rotation** and compare **Standard**, **Sustained** and **Adaptive** at 3.50 s under **3D rotation**. Wait for each analysis to finish.
4. **Show the attachment.** Choose **? → Equal-radius probes → Enter space**. Inspect both pins from different viewpoints. The modeled magnitudes are about 3.906 and 1.953 in relative units. Select **Inspector** for the full timeline and controls. Start playback, close the last control window and use **Open controls** in the space. The replay should stay paused until you press Play.
5. **Check a real object separately.** On a physical headset with a matching object, choose **Exit space**, [check access](#baseline-and-access), record a short movement and [reopen it](#capture-and-scene-lifecycle). If the object or provider is unavailable, keep the demonstration in Replay and identify the source.

When movie inspection is unavailable, go straight to step 3. The [calibration movie](Media/Solar-Lunar.mov) can also be copied into Files and selected with **Open → Timing → Peak** on a supported system. With **2D only**, choose **Peak** directly. Record missing controls and codec limitations.

## Before the session

- [ ] Record the Git revision, Xcode build, SDK, headset model, visionOS version, room lighting, reference ID, object dimensions and operator. Keep recordings local unless the participants have agreed to share them.
- [ ] Choose the BoxFieldLab scheme, a unique bundle identifier and your signing team for the headset. Use a Release build for timing. Start with the diagnostic overlays off and the Balanced preset. Record orientation, rotation model, reference selection, and availability of stereo decoding, stereo encoding and HEIC encoding separately.
- [ ] Choose a trained reference that matches the actual physical object. The inherited catalog contains `Box.referenceObject`, `Keyboard.referenceObject` and `Phone.referenceObject` in [Resources/ReferenceObjects](../Resources/ReferenceObjects). A generic object of the same category may not match. For a new object use [Apple's reference object workflow](https://developer.apple.com/documentation/visionos/exploring_object_tracking_with_arkit). Check provenance and redistribution rights before sharing reference assets.
- [ ] Mark two measured positions on a table and a known orientation for a rigid object. Choose a trusted independent reference if you plan to report absolute registration error. ARKit updates and the view derived from them are correlated.

## Baseline and access

1. In **Replay**, start **Hidden stop** and enter the mixed space. Check depth, scale, orientation, menu readability and reachability. Choose **Inspector** in the compact controls. Scrub backwards and forwards. Verify that pose, field and timeline agree at a repeatable time. With **Field** visible and the probe section closed, toggle **Analytic field** and check the asset label.
2. In **Manual**, hide the box, wait for the pose to fade and the diagnostics to settle, then show it again. Ensure playback resumes and stale trails do not jump between sources.
3. Select **Vision Pro**, pick one reference and **Enter space**. Before acquisition, check that both the preview and compact controls name the requested object. With **Any loaded reference**, check that the label changes to the actual target on acquisition. Deny world sensing on the first run. Verify that the app explains the state and that Replay still works. Grant access in Settings and choose **Restart tracking**. Log the actual authorization and provider state. An unsupported provider is different from a denied request.
4. Load **Any loaded reference**, then each reference individually. In a separate development build with a missing optional asset, check that usable references still work, skipped assets are reported and an explicitly missing selection fails cleanly. Restore the original bundle before measurement.
5. On systems supporting multiple windows, use **? → Open another window**. Identify windows A and B. They share the take, transport and immersive scene. Each owns its file dialogs. Opening B must preserve a paused playhead. Use this setup for the ownership checks below. If unavailable, mark those checks unsupported.

## Motion and recovery

Use at least five passes per condition. Fix the source, target and filter within a pass. Alternate the order of compared settings. Record observed rate, update-to-app offset or aligned-clock status, pose age, correction, gap and loss counts and any observed change of identity. Treat the live metrics as an eight-second moving window. Use the exported take for whole-run analysis.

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

With a Swift 6.4+ build and visionOS 27 or later, look for **Moving object** with one selected reference. Compare normal and high-rate modes with the same motion. Record update frequency, anchor removals, thermal state and energy. A higher provider rate can increase power use and change removal behavior. See [Apple's reference tracking configuration](https://developer.apple.com/documentation/visionos/using-a-reference-object-with-arkit-in-visionos).

### Compare the three rotation models

- [ ] Use a rigid phone or enable **Tune → Full 3D orientation for boxes and keyboards**. Capture a slow turn, stop, rest and reversal. Record an independent orientation reference if reporting accuracy. Replay the same take with **Standard**, **Sustained** and **Adaptive** under **3D rotation**. Hold framing and timestamps fixed. Check rest jitter, drift during the turn, overshoot at reversal, worst error and recovery. The rotation model has no effect in upright mode. Real takes without external truth should have no error label.
- [ ] While live, confirm a filter change clears probes and history. Recording must prevent a change. With two control windows, open **Tune** in one and change the filter or take in the other. The old draft should close without overriding the new state.
- [ ] Switch models rapidly during replay. Confirm the final selection, plot and displayed pose agree after recomputation. Switch takes during a pending recomputation and check for stale results. Save and reopen **Sustained** (version 3) and **Adaptive** (version 4) takes or movies. Verify the original selection and filter, then choose **Standard** and export a separate file. Keep the originals intact.

## Depth and inspection

- [ ] Start with **Reference occlusion** off and a single trained object. With the analytic field visible, turn it on. Check the reported status and inspect the near and far arcs from the front, side and back. Record loading time, steady frame intervals and memory before and after. Repeat with each available reference and the particle asset. A matching bounding box alone cannot prove an accurate scan.
- [ ] Tilt the box 10° and 30° in a stable fixture. Compare upright and full orientation. The mask should follow the physical tilt in both cases and remain independent of **Show raw observation**. Inspect edge flicker and lag under motion. Cover the object, reacquire it, change reference and close the space while a mesh is loading. Check for stale masks and memory growth.
- [ ] Inspect the four contours and both pins. Confirm the depth mask pauses while inspecting, and resumes after closing the section and clearing visible pins. In particle mode the pins disappear when the section closes. Tap the same contour from straight ahead and at grazing angles, recording deviation in normalized coordinates and magnitude. Validate actual targeting before tuning collision thickness.
- [ ] With a stationary target, compare a pin near the edge of the plane in live view and replay. The field, tap location and pin should share [one reference geometry](REFERENCE_GEOMETRY.md) for that identity even if the raw bounds move. Start recording after acquisition and repeat. Report how much bounds variation actually occurred.
- [ ] Tap or adjust a pin as the target disappears. Repeat across removal and rapid replacement. A predicted pose can display a prior value but cannot accept a new pin. Old interactions must never add, edit or clear a replacement object's pins. Confirm that a fresh tap works after the new subject is visible. Repeat while a second window edits the probes.

## Capture and scene lifecycle

- [ ] Verify recording cannot begin before acquisition. Once tracked, press **Record** and immediately interrupt fresh readings. A delayed pre-press update must never start the take. Expect a timeout if no acceptable pose arrives within two seconds and the anchor has not been removed. Try again with the object visible. Hold still for the first second, then move, cover, uncover and stop.
- [ ] Review the last recording. Initial conditions can differ because the take begins with a fresh filter. Export JSON, reopen it and compare event order, loss boundaries, terminal silence and locally relative translation. A real capture must not show synthetic truth scores.
- [ ] Try to change source or filter during recording. Verify that an existing take cannot silently disappear. Interrupt capture by backgrounding the app, changing world-sensing access, removing the object and leaving the space in separate passes. During a system pause, check the order of provider state changes and anchor deliveries. Verify the first eligible report can establish the new track. On short pauses, log the last accepted source timestamp before interruption and the host resume time. If the source led the host, verify repeated timestamps cannot acquire the empty filter. Check how long it takes to receive a timestamp beyond the prior maximum and whether any one-shot update is lost.
- [ ] During [pause and recovery](PAUSE_RECOVERY.md), distinguish a burst of delayed reports from a sustained clock change. Log clock alignment, provider restarts, time to a fresh pose, any recording boundary and whether manual restart was needed. If the device never produces a clock discontinuity, keep that case pending. The synthetic clock tests exercise a separate input.
- [ ] On visionOS 26 or later, recenter with the Digital Crown during a tracking run. [World recenter](https://developer.apple.com/documentation/swiftui/worldrecenterphase) should close the old segment and clear its display before a new acquisition. Check that the coordinate jump is absent from playback.
- [ ] Close and restore the inspector during immersive playback. Close one of two windows and check that the other remains usable. Close the final control window, verify the recovery affordance and reopen. Repeat opening and leaving the space. Verify no duplicate entities, update listeners, playheads or continuing capture in the background.

## Spatial media

### Timing and playback

- [ ] In **Solar & Lunar**, scrub backward through the first two seconds, where both lookups agree. Step across the rate changes at 2.0, 4.5 and 6.0 s. Compare each presentation timestamp (PTS) with its interval. The four successive rates are 30, 24, 40 and 30 Hz. Try **Play → Pause and inspect** near a boundary and at the end. The selected interval should contain the player's time, with the final pair retained at the end. Recheck **Peak** after several reverse seeks. [Timing reference](STEREO_LAB.md)
- [ ] In **2D only**, verify the app shows timing without identifying an eye, inferring depth or offering a stereo conversion. On stereo-capable hardware, **Timing** compares one view at two times. **Matches** compares different eyes at one time. Switch rapidly and release a drag during decode. No previous picture should appear under a new PTS.
- [ ] On visionOS 26+ with supported encoders, export Standard and Spatial movies from the same recording. Reopen both. Confirm the H.264 output retains comparison graphics and the spatial movie omits them. Compare image time and pose time before and after a rapid scrub. Test the last event with looping disabled and resume playback.
- [ ] On visionOS 26+, start a replay with a pin. Open **? → Motion inputs**. Alternate **1 µs before** and **At event** on Cruise and Stop. Pictures 46 and 64 should each stay fixed across their own report. At delivery, the signed X results are +5.000 mm and −0.039 mm. Check readable units, focus and VoiceOver with and without color. Close the example and confirm the original replay, pin and filter are intact. On a Mac, repeat with ⌘8. [Reference and timing](POSE_TIMING.md)
- [ ] While **Motion inputs** is on Stop, choose **Requests**. Record the default pair, then compare **Zero tolerance** with the burned-in clocks at 1.500 and 2.100 s. Verify pictures 46 and 64. A different default pair is valid. Press **Back** while loading and again after completion. Check the original report, before/after choice and displayed phase. [Two independent times](FRAME_REQUESTS.md#one-picture-for-two-requests)
- [ ] In **Requests**, select **One tick**. Confirm 87,000 and 87,001 ticks at 60,000 ticks/s. Both times fall within picture 44. Record both default replies, their actual times, the OS and device model. Defaults can vary. With **Zero tolerance**, check for picture 44 both times, with start offsets near −16.667 and −16.683 ms. Verify VoiceOver reads the units and the difference. Toggle the two policies during a load, go **Back** and check focus and the original replay state. [One tick study](FRAME_WINDOWS.md)
- [ ] In **Delivery delay**, check **Pose timing** at 4.523456 s. Report 136 has a 4.420000 s source time, a 4.500000 s delivery and a 103.456 ms pose age. Compare before and after the report. On a recording without a source clock, check that the display explains the missing delay. On a Mac, use ⌘2, ⌘G and ⌘I.
- [ ] On both authored movie types, open Hidden stop at 1.623456 s and choose **Timing** or **Frame timing**. Check frame 49, its successor 50, the 23.456 ms elapsed and the 9.877 ms to the next pose sample. Slide back to the beginning, then reset. Check that toggling **Changes** leaves both the pose and player alone. Try the last interval and a second window. Verify gaze targets and VoiceOver for the time, units and unavailable motion.
- [ ] With an authored movie open, compare **Frame timing → Inputs** before and after a report. Verify that the active picture stays fixed within its interval and that the general tool labels the nonnegative 3D distances. Change the filter during preparation. The pictures and their input comparison must use the saved movie settings. Check the final interval with no successor and dismiss during a load.
- [ ] On the authored Spatial movie, choose **Inspect stereo frame**. Compare the selected feature in both crops. Ambiguous matches should withhold numerical depth. **Scan movie → Inspect pair** should return the selected original. Cancel a scan and retry. Retune the reconstruction and verify that the original encoded frames are unchanged.
- [ ] In A and B, select **Original** for the same authored spatial movie. Verify that one window owns the player surface, the other explains the shared playback, and closing the owner allows handoff. Cancel an import and an export while checking that the current selection survives. Separately open the bundled clip in A and a photo in B. Their independent inspectors must not seek the shared replay.
- [ ] With **Repeat** off, near the last picture, let playback finish and switch Repeat on. A completed movie must stay parked with the final pose until Play. If a loop has already begun, disabling Repeat should allow that pass to finish. Repeat with an external pause and a speed change, and check both the player and the app clock. [Ordering and limits](PAUSE_SELECTION.md#repeat-at-the-last-picture)
- [ ] Release a playing scrub at the end, then just inside it. During another drag, pause from B or interrupt the app. A cancelled drag must stay paused, including after a new drag from pause. A system pause, app interruption or failed file must leave usable controls. Compare with a compatible system player. Record the reported presentation mode separately from the presence of stereo tags. If visionOS reduces immersion or pauses for motion comfort, check the notice and pause state. Never try to induce discomfort.

### Freeze and save

- [ ] At **Solar & Lunar** pair 121, record PTS, eye, quality, size, RGB PSNR, peak and pixel coordinates. Compare **Movie**, **HEIC** and **Difference** in both eyes. The 16× gain applies only to the map. The app's per-eye RGB scores and the [offline pooled luma scores](STILLS.md) measure different quantities. Compare standard and **Max detail** on the same device. A different encoder can produce different pixels and file sizes.
- [ ] Switch quality and eyes repeatedly. Save must wait for the selected encode to reopen. **Back** should restore the same movie pair. Cancel one save. Repeat under a new name and reopen the file. Check the 1280 × 720 dimensions per eye, 11 mm baseline, +1.4% adjustment and left/right order. The saved file carries no pose timeline. These calibrated photos open for flat inspection without metric depth.
- [ ] For a byte-level check in a separate Debug run, break at [savePhotoData](../App/StudioFiles.swift) during **Save HEIC**. Record the byte count and SHA-256 of its `data` argument locally. Resume and transfer the saved file unchanged through Files. On the Mac, compare `wc -c < "$file"` and `shasum -a 256 "$file"` with those values for that quality. A second encode or screenshot cannot verify the handoff. If you cannot capture the reviewed bytes, mark this check pending.
- [ ] With a disposable copy, change the source file after selection but before conversion. Expect a readable failure. Explicit per-lens calibration can leave a movie view-only. Check that timing-only and partly loaded selections cannot be saved. Review flagged vertical or reversed disparities using flat diagnostics only.

### Native photo presentation

- [ ] At a tracked instant, use **Export → Inspect stereo** to render from the replay. Compare **Matches**, **Coverage** and both eyes at full contrast and during a fade. Log accepted and attempted patches. Save a HEIC and verify that Coverage crosses are absent.
- [ ] For this authored camera profile, check **Spatial** on visionOS 26+ where supported. Record the reported mode, object orientation, window-edge behavior, viewing comfort, system adjustments and any mode changes. Reopen the HEIC while another replay is paused. Check the same matches and calibration in **Saved stereo photo**. Dismiss and verify the previous replay and pins remain. Try an ordinary single-view photo and recover from the unsupported-file message.

## Performance and accessibility

- [ ] Capture Instruments traces for stationary tracking, movement, recovery, hidden targets, a paused replay, both render styles and export. Warm up once. Repeat equally long intervals. Capture main-thread time, frame-time percentiles, missed frames, memory, CPU and GPU work, power and thermal state. Keep diagnostic overlays constant.
- [ ] Start an authored stereo scan and inspect Solar & Lunar in a second window. Cancel the scan, then immediately read a different pair. Check which window receives each result. Compare reader wait and hold intervals to late frames and memory. Record how long the new selection takes. A framework read may finish after cancellation.
- [ ] Compare frame intervals with the actual refresh rate. Idle windows should not keep redrawing indefinitely. A headless entity update time cannot predict GPU cost or delivered frame rate.
- [ ] Check VoiceOver order, keyboard navigation, eye-and-hand selection, Reduce Motion and Differentiate Without Color. Verify the hatched Lost region, match controls, chart adjustment and compact immersive controls.
- [ ] Cancel **Enter space**, retry immediately and exit with the system control. Verify the window stays usable and a late failure never dismisses the successful retry. Reopen and check the tracked attachment after returning the controls.
- [ ] With VoiceOver, locate **Dipole field section** and try **Place example probes**. Clear, place A, then use **Place B a quarter turn from A**. Check the ratio, radius, local coordinates and magnitude. Increment and decrement a pin. Confirm that predicted pins lose adjustment and a newly acquired target cannot inherit an old action. Replace the object with the same example pair, try both pins and Clear, and verify the first tap still lands on the correct section. Focus should stay on the same entity during ordinary adjustments.
- [ ] If measuring motion-to-photon latency, synchronize an external measurement with the physical target and displayed result. If that setup is unavailable, report update timing only.

### Compare runs

Choose acceptance limits for the intended use before testing. For every comparison, save per-pass counts, units and conditions. Include failures and the worst pass. Report both settings on the same input wherever replay allows it.

| Question | Measurement |
|---|---|
| Does a stationary pin wander? | Over each 10 s hold, compute RMS distance from the pin's within-pass mean in mm, plus peak excursion and first-to-last displacement. Repeat for raw and displayed poses. This measures stability. Absolute error needs a calibrated, independent reference. |
| Does the filter help during turns? | Synchronize the reference, record clock uncertainty and evaluate identical timestamps. Compare origin and off-axis pin error in mm and shortest rotation error in degrees. Report RMS, P95 and peak, sample counts and lost time separately. Keep gap and tracked samples distinct. |
| How long does recovery take? | Time from independently observed uncovering to the first accepted track. Separately log time to the first visible attachment if measurable. Count failures, identity switches and unwanted restarts. Report the observation window for unrecovered trials. |
| Where is time spent? | For equal 30 s captures, report median and P95 frame intervals, missed frame count and total frames, peak resident memory and retained memory after closing the viewer. Compare cold loading separately. Keep provider delivery, visible pose age, seek completion and display presentation separate. |
| Is the result repeatable? | Compare per-pass differences, median and range. Pool squared errors by sample count for RMS. Compute a pooled P95 only from the underlying samples. If the clocks were aligned at the first report, mark delivery offsets relative to that estimate. |

### Find the work in Instruments

Profile the Release app with [RealityKit Trace](https://developer.apple.com/documentation/visionos/analyzing-the-performance-of-your-visionos-app). Add the **os_signpost** instrument and enable dynamic tracing for the subsystem `io.github.lijieliuu.FieldAnchor` in the recording settings **before** you record. A filter applied after capture cannot recover disabled intervals. The [app intervals](../Core/Utilities/FieldTrace.swift) use dynamic tracing with unique IDs per invocation. Each name is static. No filenames, anchor identifiers, coordinates or measurements are logged.

| Interval | Interpretation |
| --- | --- |
| Receive observation | Consume a delivered live event, update diagnostics and handle any identity change. Provider wait is excluded. |
| Display callback | Window display link work. Forced refreshes and deferred drawing are separate. |
| Draw reconstruction | Paint the SwiftUI canvas, including backdrop reuse. Does not include encoding. |
| Update RealityKit scene | Sample the current pose and update the hierarchy on a scene tick. Compare with RealityKit Frames to identify missed deadlines. |
| Load reference mask | Asynchronous USDZ loading, validation and attachment. This interval may include suspension. |
| Prepare replay / Retune replay | Import and analyze a take, or synchronously recompute an existing replay. |
| Prepare retune / Install retune | Rebuild and analyze the replay on a worker, then publish an accepted result on the main actor. A cancelled request may never install. |
| Seek movie | One issued AVPlayer seek through its completion. A drag can coalesce multiple targets into one request. |
| Wait for movie reader | A full pool suspended the operation. Ends when admitted or cancelled. Operations admitted immediately have no wait interval. |
| Hold movie reader | One occupied reader slot through validation, sample delivery and cleanup. Overlapping intervals count occupied slots, including time suspended. At most four in the app. |
| Read frame timing | Recheck the authored movie and read the active and following pictures in one view after admission. Excludes the optional RGB comparison and display. |
| Scan stereo movie | Read and analyze the authored movie's pairs. Check completion and cancellation separately. |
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

Keep a separate record for each mode. Use **pass** or **fail** only after comparing observations to the expected result. Mark a missing API or codec **unsupported** and an unrun check **pending**. Retain short, consented, reproducible examples of failures.
