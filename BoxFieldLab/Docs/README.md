# How FieldAnchor works

[Run the app](../../README.md) · [Engineering review](REVIEW.md) · [Files and media](MEDIA.md) · [Experiments](BENCHMARKS.md) · [Device checks](HARDWARE_VALIDATION_CHECKLIST.md)

## Follow one observation

Imagine an object moving to the right. ARKit reports the object's pose, the update arrives 80 ms later, and the app draws the pose on the next display tick. These are three different instants. Updating position with the arrival time would confuse scheduling jitter with acceleration. Advancing the filter on every render would make its answer depend on refresh rate.

```mermaid
flowchart LR
    A[ARKit object updates] --> B[Clock and identity]
    M[Manual motion] --> B
    B --> C[Live filter]
    B --> D[Relative take]
    S[Synthetic motion] --> D
    D --> E[Replay checkpoints]
    C --> F[Sample at display time]
    E --> F
    P[Transport or AVPlayer] --> F
    F --> G[SwiftUI studio]
    F --> H[RealityKit scene]
    E --> I[Movie and HEIC]
    E --> J[Metrics and Godot archive]
```

1. [TrackingCoordinator](../Core/Tracking/TrackingCoordinator.swift) owns a session per presentation and reference selection. It checks the provider, asks for world sensing and keeps authorization and update listeners scoped to that session. A late result from an old provider cannot take ownership. [ReferenceObjectCatalog](../Core/Tracking/ReferenceObjectCatalog.swift) can keep usable references when another fails to load.
2. [LiveTracking](../Core/Tracking/LiveTracking.swift) keeps the provider update time separate from local receipt. It defends against stale events, incompatible epochs, identity switches and late callbacks. An aligned clock preserves relative timing, but its offset includes uncertainty from the first delivery. A discontinuity starts a fresh tracking segment. The [ARKit update timestamp](https://developer.apple.com/documentation/arkit/anchorupdate/timestamp) describes an update. The app has no independent sensor-exposure or display-scanout timestamps.
3. [TrackingStabilizer](../Core/Tracking/TrackingStabilizer.swift) advances only on observations and visibility changes. Its value-type state holds the last accepted pose, timing, velocities, recent innovations and provisional jumps. Sampling the same state twice at a time has no side effects.
4. [AppModel](../App/AppModel.swift) coordinates selection, recording, playback and the immersive scene. A display callback samples the current state. A motion event can wake an idle view. A hidden manual target or silent provider can sleep after loss and the diagnostics history expire. The live preview fits the first usable bounds of each identity. After a full loss it can refit the same identity if the returning center falls outside the shared 16∶9 view and the camera is still automatic. Manual orbit and zoom survive reacquisition. The preview camera never changes the recorded or immersive pose.
5. [FieldRenderer](../Core/Rendering/FieldRenderer.swift) updates a RealityKit hierarchy. [StagePainter](../Core/Rendering/StagePainter.swift) uses the same pose and field model for the flat preview and media, with its own projection and visibility tests. Presentation settings do not change the recorded reports.

### What visionOS can tell us

With Xcode 27 (Swift 6.4) and visionOS 27, **Moving object** requests high-rate tracking for one selected reference. Compare the observed update rate, power and removal behavior on a headset. The inspector also compares ARKit's `.rendered` and `.none` coordinate spaces on the same tracked update. Its P95 summarizes the distance between those two translations. This measures ARKit's visual correction. Both the application filter and the take use `anchor.originFromAnchorTransform`. The second pose never enters the estimator. See [Apple’s discussion of object alignment](https://developer.apple.com/videos/play/wwdc2026/283/).

## Translation, rotation and loss

**Correct at measurement time.** With time step Δt in seconds, predict `p⁻ = p + v Δt`, compute the innovation `r = z − p⁻`, then update `p = p⁻ + α r` and `v = v + β r / Δt`. The implementation floors the time divisor, limits velocity and derives gains from elapsed time, a noise floor, speed and the consistency of recent displacement. It smooths the bandwidth signal separately. A second display stage softens small stationary changes. This is an adaptive alpha-beta estimator. The [One Euro filter paper](https://gery.casiez.net/publications/CHI2012-casiez.pdf) describes the broader speed versus jitter tradeoff. A constant-velocity Kalman model is included as a comparison in [MotionStress](../../Tools/MotionStress.swift).

**Challenge improbable reports.** A 50 mm base gate widens with the velocity projected along the innovation. A fast straight slide earns little extra sideways tolerance at high sample rates. For sparse reports, the gate gradually allows a change in direction. A bounded return along a recent path can survive a pause. The retained direction never provides prediction velocity. A large isolated jump stays provisional. A second compatible measurement can establish a new track. An explicit miss invalidates pending confirmation. Timestamp and transform comparisons allow for known quantization near thresholds. Event order remains exact.

**Treat rotational symmetry explicitly.** The upright prior is useful on a box or keyboard. A brief near-half-turn can be rejected while still accepting a good translation. A consistent turn can be confirmed. Phones always retain tilt. Full orientation uses a normalized quaternion difference and body-local angular rate. A forecast increment multiplies the corrected orientation on the right and is limited to 0.1 rad. Heading is omitted when projecting the forward axis into the horizontal plane is ill-conditioned. The full rotation error still has meaning there.

**Choose a rotation model.** With full 3D orientation, **Standard** is the default. **Sustained** weighs agreement between the current correction axis and the previous body-local rate, so even slow deliberate turns can earn a higher response. **Adaptive** runs quiet and responsive estimates and weighs their recent pre-correction prediction errors. It can reduce lag on a smooth turn and lose at a reversal. All three keep bounded forecasts. See the [motion study](MOTION.md) for paired scores and counterexamples. The [inertial experiment](FUSION_RESULTS.md) needs a sensor on the moving body and runs separately.

A response preset preserves the selected orientation and turn policies. Reset restores the default policies, and the built-in examples and evaluation rows start from their specified configurations. With the upright policy, an accepted box or keyboard pose tilted at least 10° shows a hint in the inspector. That threshold only controls the hint. In a synthetic 30° pitch of a box with its center 163.675 mm above the origin, projecting to upright preserves the origin but moves the center by 84.72 mm. This is a geometric difference from the raw transform. Hardware accuracy needs an independent reference.

**Sample for the requested instant.** Let `a` be the age of the last accepted observation, `H` the prediction horizon and `L = 0.35 H`. The forecast time rises linearly until L, then eases toward H.

```text
lead(a) = a                                             if a ≤ L
lead(a) = L + (H − L) × (1 − exp(−(a − L) / (H − L)))   otherwise
```

The zero-horizon case returns zero. The velocity contribution also depends on motion evidence. Balanced uses H = 80 ms and caps displacement at 45 mm from the last accepted raw translation. At an age of 80 ms the effective lead is about 60.87 ms. With stable 300 mm/s motion this leaves roughly 5.7 mm of error. At 500 ms the same forecast approaches 24 mm. A real stop and uninterrupted motion can produce the same observations during a gap. Both explanations appear in **Hidden stop** and **Hidden motion**.

**Distinguish silence from removal.** The lifecycle has four states. An explicit unavailable report enters temporary loss immediately. Without a loss notification, a cadence-aware silence test uses the last accepted delivery and a separate pose-age ceiling. The silence interval is clamped to 100–250 ms and the age ceiling to 250–350 ms. Balanced expires a pose after 750 ms. Explicit removal discards it immediately. Temporary loss fades according to the square of the remaining fraction of the loss interval.

A long pause can change the provider's time base. A fresh subscription requires evidence that survives a brief queue of old reports. The [clock study](PAUSE_RECOVERY.md) includes false restarts under near-real-time queue drainage. Within a subscription, the estimator fixes the [reference dimensions](REFERENCE_GEOMETRY.md) for each identity and still checks the current bounds before using a trained occlusion mesh.

## Recording and replay

[SpatialTake](../Core/Tracking/SpatialTake.swift) records one object. Record arms for a fresh usable pose and times out after two seconds if none arrives. A recording ends at stop, removal, a source or identity boundary, interruption, or the size/time limit. A terminal event can preserve silence after a final report. World recentering on supported visionOS versions closes the current segment before restarting tracking. Live filter history before Record is deliberately absent, so early reconstructed motion can differ from the view during capture.

The [decision clock](DECISION_TIME.md) uses differences of integer microsecond ticks for cadence, loss and confirmation. The recorder subtracts the rounded first receipt. Rounding an already-subtracted time could move a deadline by one tick. The filter still computes physical motion with the incoming sample precision and keeps strict sample order.

[PreparedReplay](../Core/Tracking/Replay.swift) precomputes a filter checkpoint at every event. Construction and storage are O(n). A random seek uses a binary search by **delivery** time, then samples the last delivered checkpoint. An ordered scan reuses the index for O(n + m) work over n reports and m sample times. A reused cursor also handles backwards seeks. Editing just the prediction horizon or displacement cap reuses the immutable checkpoints. The camera fit and display sample them with the new limits. Other filter edits rebuild the checkpoints because decisions or corrected poses can change. Synthetic truth is interpolated separately for scoring. The estimator never receives it. A fixed camera may use the whole take for composition, which has no effect on the pose estimate.

[ReplayAnalysis](../Core/Tracking/ReplayAnalysis.swift) evaluates on a uniform 90 Hz grid with one endpoint. Charts additionally include every delivery to show short rejections between ticks. A three-millisecond impulse can be visible even when the grid misses it. The extra points never increase a report's weight in RMS scores. Live diagnostics count accepted deliveries once, track recent gaps and publish a bounded rolling summary.

| Quantity | Meaning |
|---|---|
| Position error | Distance from the displayed anchor origin to synthetic truth |
| Center error | Distance after transforming the object's local bounding center by both poses |
| Correction | Difference between an observation and the display, also available on real takes |
| Hold | Most recent raw report, including an outlier, held until a newer report or removal |
| Pose age | Time since the last accepted measurement, floored at zero |
| Update to app | Delivery time minus source timestamp where the two clocks are comparable |
| Pose opacity | Visibility of the drawn estimate as the last accepted pose ages |

When filter edits change the displayed poses, the preview recomputes the camera only if it still owns the automatic fit. This keeps the section and its pins in view while preserving a deliberate manual zoom or orbit.

A point 81 mm from the anchor origin can move about 144 mm under a 126° rotation about a perpendicular axis. In Phone lift the phone is tilted and the injected turn is about world +Y. The center lies 45.36 mm from that axis, predicting a displacement of 2 × 45.36 × sin(1.1) ≈ 80.85 mm. Compare **Position error** and **Center error** at 3.50 seconds to see the lever arm directly.

## Space and rendering

The world is right handed, +Y up. Coordinates are meters. The bounds center moves with the object. Apply the full rigid transform to the local center before measuring registration. The analytic visualization uses the longest side as its length scale. In local coordinates, the moment points along +X and the ideal field outside the excluded core is proportional to `(3 n (n · m) − m) / r³`, with `n` the radial unit vector. Two probes at radius 0.8 return about 3.906 and 1.953 in normalized units. Flow dots illustrate direction. No magnetometer measurement or field simulation is implied.

**Reading the section.** In the local XY plane, let φ be the angle from +X. A contour of magnitude M has radius `r = (sqrt(1 + 3 cos² φ) / M)^(1/3)`. The four curves use M = 1, 2, 4 and 8 from outside in. The translucent disk marks the input area. During inspection, the surrounding 3D lines dim so the curves remain legible. The flat preview and the immersive view share 64 angular samples per contour. One reusable double-sided RealityKit mesh draws the four curves with a dark edge. Only the disk receives input. The [geometry tests](../../Tests/FieldAnchorTests/GeometryTests.swift) compare the vertices and three points per segment against the vector field. The optional [fixed-cell export](MEDIA.md#what-moves-with-the-object) demonstrates how sampling in a stationary grid changes what a point reads.

RealityKit reuses meshes, updates parent transforms, keeps trail history bounded and supports the original USDZ effect with a procedural fallback. Replay can be fitted into the immersive scene. Live poses retain their physical scale. A placement transform is separate from estimation and export. Each display scene has an owner. Stale asset work cannot reattach after teardown, and the compact controls can reopen the studio.

**Measure at the pin.** For a normalized local probe `u`, use `p = center + max(extent) × u`. The displayed and held position errors compare the same point under each transform with the reference, in millimeters. Hold uses the last observation delivered before or at the playhead, including rejected spikes. Without reference data the app reports the distance from raw to displayed position. If tracking expires, the numeric position comparison disappears. Field magnitude can stay constant at a pin even as it moves through the room.

![A rejected phone rotation displaces the held probes by 168.0 and 210.2 mm, while the filtered errors are 0.5 and 0.7 mm.](Images/Registration.jpg)

**Inspect a single pose.** Close-up frames a paused reconstruction around the reference center when present or the displayed center otherwise. It inherits the orbit, fits the reference, raw and displayed bounds with room for probes and keeps the camera fixed across retuning. It has no effect on the immersive placement, estimator, spatial photo or movie cameras. The preview restores the overview on exit, playback or a change in time.

**Depth on a real object.** Turn on **Reference occlusion** in Vision Pro mode to try the [training mesh](https://developer.apple.com/documentation/visionos/using-a-reference-object-with-realitykit) as a depth mask. The option defaults to off. The app loads only the current reference’s embedded USDZ and checks the center and extents against ARKit, each to within 1 mm. A mismatch leaves occlusion off. A new scene, anchor or object invalidates pending work. The mesh keeps its authored local transform and uses a two-sided occlusion material. It has no gesture target.

The mask and field deliberately have different parents. The mask follows the accepted ARKit transform, including tilt, even with the observation overlay hidden. The field follows the filtered display pose. Removing a 30° pitch from the box would move its off-axis center by about 85 mm. The mask turns off at gaps and rejected observations, when the field is hidden and during inspection of a section or visible pins. A loaded mesh waits for the next valid tick before it can draw. The pose can still be stale or noisy and a scan may have holes. Check the [geometry comparison](BENCHMARKS.md#what-should-occlude-the-field) and [device protocol](HARDWARE_VALIDATION_CHECKLIST.md#depth-and-inspection). This option affects only the live immersive scene.

The flat painter clips field segments against the oriented box from each eye. It uses [parametric line clipping](https://www.sciencedirect.com/science/article/pii/0097849378900213) and a per-projection backdrop cache. Concurrent bitmap draws on the test Mac occasionally picked up an incorrect color. Path strokes, fills and particles therefore share a narrow lock. Projection, matching, encoding and image preparation can still overlap. The visual parity tests compare the actual raster bytes.

## Media ownership

An authored movie contains a replay. The player supplies presentation time and the reconstruction uses the latest delivered report at that time. An [external calibrated movie](STEREO_LAB.md) instead opens a separate viewer in the requesting window. It has its own player, actual sample intervals, a base-view fallback and no invented object trajectory. The timeline scanner retains scalar diagnostics and reads the selected pair on demand. [Freeze](STILLS.md) reopens its exact encoded bytes before handing them to Save. A new spatial still rendered by Export uses the reconstructed pose instead.

## Implementation map

| Area | Main source |
|---|---|
| Menus, window state, input and controls | [RootView](../App/RootView.swift), [InspectorView](../App/InspectorView.swift), [TransportView](../App/TransportView.swift) |
| Per-window import, export and save ownership | [StudioFiles](../App/StudioFiles.swift), [StudioSheetView](../App/StudioSheetView.swift) |
| Vision Pro display and tracking | [ImmersiveTrackingView](../App/ImmersiveTrackingView.swift), [TrackingCoordinator](../Core/Tracking/TrackingCoordinator.swift) |
| Physical depth alignment | [ReferenceOcclusion](../Core/Rendering/ReferenceOcclusion.swift), [mesh and lifecycle tests](../../Tests/FieldAnchorTests/ReferenceOcclusionTests.swift) |
| Local probes, camera, clipping | [FieldGeometry](../Core/Rendering/FieldGeometry.swift), [StagePainter](../Core/Rendering/StagePainter.swift) |
| Keeping translucent markers consistent during concurrent drawing | [Probe color study](PROBE_COLOR.md), [StagePainter](../Core/Rendering/StagePainter.swift), [controlled stress test](../../Tools/ProbeContention.swift) |
| Which picture did the system return? | [Live requests](FRAME_REQUESTS.md#one-picture-for-two-requests), [independent native probe](../../Tools/SlideProof.swift) |
| Distinguishing a new encode from a new decode | [Repeated movies](ENCODE_REPEATABILITY.md), [native reader](../../Tools/EncodedSamples.swift), [file comparison](../../Tools/writer_atoms.py) |
| Returning a paused player to a pose | [MoviePlayback](../Core/Rendering/MoviePlayback.swift), [MovieFrameTime](../Core/Rendering/MovieFrameTime.swift), [pause experiment](PAUSE_SELECTION.md) |
| Why the rendered pose changed | [Pose timing and motion experiments](POSE_TIMING.md), [accepted observations](../App/PoseTimeline.swift), [frozen checkpoints](../Core/Tracking/Replay.swift), [picture intervals](../Core/Rendering/AuthoredInterval.swift) |
| Comparing consecutive pictures from an authored movie | [Frame timing](../App/StereoFrameTimingView.swift), [reader checks](../../Tests/FieldAnchorTests/AuthoredPictureTests.swift), [interpretation](MEDIA.md#two-times-in-one-view) |
| Simultaneous movie reads | [Scheduling study](READER_LOAD.md), [admission tests](../../Tests/FieldAnchorTests/MovieReaderPoolTests.swift), [burst tool](../../Tools/reader-burst.sh) |
| Original movie and still inspection | [MovieFrame](../Core/Rendering/MovieFrame.swift), [StereoInspection](../Core/Rendering/StereoInspection.swift), [StereoView](../App/StereoView.swift) |
| External timing, pair review and Freeze | [StereoExternalMovie](../Core/Rendering/StereoExternalMovie.swift), [StereoTimeline](../Core/Rendering/StereoTimeline.swift), [StereoStill](../Core/Rendering/StereoStill.swift) |
| Identifying picture time from pixels | [StereoDialClock](../Core/Rendering/StereoDialClock.swift), [Timing view](../App/StereoTimingView.swift), [calibration limits](PICTURE_TIME.md) |
| Offline motion and IMU experiments | [Tracking runner](../../Tools/verify-tracking.sh), [orientation and axes](IMU_ALIGNMENT.md), [fusion results](FUSION_RESULTS.md) |
| Validation | [Swift tests](../../Tests/FieldAnchorTests), [standalone tools](../../Tools) |
