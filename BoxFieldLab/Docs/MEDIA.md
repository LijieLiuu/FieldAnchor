# Media and data formats

[Quick start](../../README.md) · [Architecture](README.md) · [Timing lab](STEREO_LAB.md) · [Freeze a pair](STILLS.md) · [Measurements](BENCHMARKS.md)

## Open and save

**Open** checks a local file while the current take remains under your control. A valid JSON take or FieldAnchor movie replaces the shared replay and starts paused. A compatible stereo HEIC or an external spatial MOV opens in a separate inspector in that window. Closing it returns to the existing session. A cancelled or failed open leaves the transport alone. Each window owns its picker through completion, including the interval after the system first hides it.

Try the [supplied Solar & Lunar movie](Media/Solar-Lunar.mov) on macOS 26 or visionOS 26 or later. The visionOS app includes it under **? → Solar & Lunar**. In a plain Swift package build, open the file from the checkout and choose **Timing → Peak**. With **2D only**, choose **Peak** directly. The [timing lab](STEREO_LAB.md) explains the 375 ms difference between the two displayed pictures. With stereo decoding and HEIC encoding available, choose **Matches → Freeze** to review the two original views at a single timestamp.

If the destination refuses a completed export, **Save Again** offers the same bytes and name at a different location. **Discard Export**, cancelling the save panel or closing that window releases the pending file. This recovery is in memory only. It cannot survive an app restart. The [document tests](../../Tests/FieldAnchorTests/StudioFilesTests.swift) cover late picker callbacks, replacement takes and retrying an encoded movie after removal of its temporary file.

## Choose what to share

| Export | What leaves the app | What you can do with it |
|---|---|---|
| JSON take | Relative observations, timing, local bounds, filter and synthetic truth when present | Open it in FieldAnchor and reconstruct it at another time or with a different filter. |
| Event CSV | A table of observations, decisions, corrections, timing and errors where available | Analyze event behavior in a spreadsheet. The display grid used by Evaluate has a different sampling policy. |
| Evaluation CSV | Results for ten generated scenarios and three filters | Compare presets and coverage under known trajectories. |
| Standard MOV | Annotated H.264 view, comparison graphics, embedded JSON take | Review in a conventional player or reopen in FieldAnchor. |
| Spatial MOV | Two clean MV-HEVC views, calibration, embedded JSON take | Play on a supported device. Reopen to retune a reconstruction or inspect an original stereo frame. |
| Spatial HEIC via Export | Two rendered views from the current reconstruction and virtual camera | Inspect the new image at the selected playhead time. |
| Spatial HEIC via Freeze | One decoded movie pair re-encoded with its supported camera calibration | Compare the original and reopened HEIC before saving both eyes. |
| Godot ZIP on macOS | GLBs, volume bricks, take, display timeline and optional fixed probe readings | Inspect the offline scalar field or run the independent Godot check. |

An object-tracking take contains no passthrough video, microphone input, device anchor UUIDs or absolute translation. The first captured position becomes the translation origin. Orientations retain their axes. Motion, timing, dimensions and orientation may still be sensitive. A spatial HEIC omits the take and event log. **A frozen movie pair can still show people, places and private information in the source pixels.** Export does not upload a file, although a selected file provider may sync it. When sharing derivatives of the [optical motion examples](MOTION.md), keep their separate `SOURCE.txt` alongside the export.

### Local file access and packaging

[MovieStamp](../Core/Rendering/MoviePlayback.swift) records size, modification date and a file number when available. Reopening the same selection compares the current stamp to this in-memory copy to catch many changes between indexing and playback or export. A matching stamp cannot prove content equality. FieldAnchor reads user-selected Files URLs during the lifetime of their grant. It also checks the bundled calibration clip. The Mac volume exporter sets a fixed modification date for its staging files. These checks do not send file access metadata to a service.

The [privacy manifest](../Resources/PrivacyInfo.xcprivacy) lists the timestamp reasons for files in the app container (`C617.1`) and files a user explicitly selects (`3B52.1`). See Apple's [required-reason list](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitypereasons) and [packaging instructions](https://developer.apple.com/documentation/bundleresources/adding-a-privacy-manifest-to-your-app-or-third-party-sdk). This project processes its recordings locally. It includes no analytics service or cross-app advertising tracker. The term *tracking* in the pose UI concerns the physical object. World sensing has a separate purpose string and permission flow.

The [bundle checker](../../Tools/check-bundle.py) inspects the app's actual resources, privacy manifest and executable. Both packages must contain the exact [60 Hz motion example](Media/Slide-60.mov), even without the stereo timing lab. For the visionOS target it also checks the reference objects, particle asset, world sensing purpose, multiple-window setting and both calibration files. For a packaged Mac build use `--with-lab` to require a particular movie. With the published movie, both builds must include the exact saved HEIC. A different encode must omit that shortcut. This does not test signing, entitlements, hardware permission dialogs or App Store review.

```sh
# Supply the .app built by the Xcode target
python3 Tools/check-bundle.py "$VISION_APP"

# Supply the .app from the desktop build that included the lab
python3 Tools/check-bundle.py "$MAC_APP" --with-lab BoxFieldLab/Docs/Media/Solar-Lunar.mov
codesign --verify --deep --strict "$MAC_APP"
```

## One take, two clocks

[SpatialTake.swift](../Core/Tracking/SpatialTake.swift) defines and validates the schema. Positions use meters in a right-handed XYZ frame with Y up. Orientations use XYZW quaternions. A take stores [one reference center and extent](REFERENCE_GEOMETRY.md) in object coordinates. A replay places the relative origin at (0, 1.32, −1.2) meters in the studio before optional immersive fitting.

- **v1** uses `timeUs` for both the measurement and its delivery.
- **v2** adds `timing` and a per-report `sensorTimeUs` relative to the first delivery. The sensor timestamp can be negative. The validator accepts offsets from 2 seconds before delivery through 150 ms after delivery. `provider` denotes a compatible clock, `aligned` a mapped epoch and `simulated` a known delay.
- **v3** sets `parameters.turnModel` to `sustained` to follow consistent turns.
- **v4** sets it to `adaptive` to blend a steady estimate with an angular motion forecast. Both v3 and v4 use the v1 clock layout when `timing` is absent and the v2 layout when present. Only full 3D orientation uses these responses. The [rotation tests](../../Tests/FieldAnchorTests/AdaptiveRotationTests.swift) cover upright poses and v4 round trips.
- Delivery times are strictly increasing integers, starting at zero with a pose. Equal source times are allowed for a loss transition. An `end` marker has no measurement. It preserves a silent tail.
- A take has 2–8,192 events, up to 60 seconds and at most 4 MiB. Position length is bounded to 5 m. Invalid poses, incompatible timing modes, unordered reports, mismatched references and unsupported versions are rejected before installation. Real captures have no synthetic truth.

For an older reader, choose **3D rotation → Standard** and export a new take. The app selects v1 or v2 from its timing layout. Retuning changes the reconstruction and keeps the original reports and timing. The validator rejects mismatched versions, models and clock layouts.

The [replay implementation](../Core/Tracking/Replay.swift) uses the most recent checkpoint delivered by the playhead. A sample can have just arrived but already be tens of milliseconds old. Compare **Pose age** to **Update to app** in Delivery delay. The latter measures the interval ending when the update handler ran. [Clock recovery](PAUSE_RECOVERY.md) explains stale delivery and interruptions. Measuring latency through the display would require separate instrumentation.

## QuickTime

[TakeMovie](../Core/Rendering/TakeMovie.swift) writes one video track with a 60,000 Hz timebase. The export controls produce 1280 × 720 at 30 images/s per view, with no audio. A single QuickTime metadata item carries the UTF-8 encoded take. Its key starts with `com.fieldanchor.spatial-take.v` and ends with the matching version number, 1 through 4. For example, an Adaptive movie uses `com.fieldanchor.spatial-take.v4`. The original pictures remain unchanged when the reconstruction is retuned.

The writer tags its sRGB pixel buffers and requests BT.709 primaries, transfer function and matrix in the output. It requests 6 Mb/s H.264 or 10 Mb/s MV-HEVC. These are encoder targets. Scene complexity and hardware affect actual size. The stereo writer pairs layer 0 with the left eye and 1 with the right. See Apple's [multiview sample](https://developer.apple.com/documentation/avfoundation/converting-side-by-side-3d-video-to-multiview-hevc-and-spatial-video) and [color tagging guidance](https://developer.apple.com/documentation/avfoundation/tagging-media-with-video-color-information).

If the [pixel receiver](https://developer.apple.com/documentation/avfoundation/avassetwriterinput/pixelbufferreceiver/appendimmediately%28_%3Awith%3A%29) or [stereo group receiver](https://developer.apple.com/documentation/avfoundation/avassetwriterinput/taggedpixelbuffergroupreceiver) is busy, the writer retries the very same frame with a cancellable sleep that grows from 250 μs to 16 ms. A 15-second limit applies to a continuously unaccepted frame. It does not bound AVFoundation finalization. Failed or cancelled writes discard the temporary file. The writer reopens the result and checks take, format, timing and its selected camera adjustment before handing a document to the save panel.

**Open** accepts local, regular, self-contained FieldAnchor MOV files up to 180 MiB with 0.1–60 seconds of motion. The reader requires exactly one video track and checks codec, raster dimensions, aperture, identity transform, presentation timestamps, duration and spatial metadata. A [sample cursor](https://developer.apple.com/documentation/avfoundation/avassettrack/makesamplecursor%28presentationtimestamp%3A%29) walks the sample table without decoding the whole movie. The track's edit list must also map every interval to itself in order. Repeating or swapping two sections could otherwise leave the sample timestamps intact while AVPlayer shows different pictures. A valid table cannot guarantee undamaged image payloads or authorship.

The app sets AVFoundation’s [reference restrictions](https://developer.apple.com/documentation/avfoundation/avassetreferencerestrictions) to `forbidAll` for validation, playback and frame inspection. File URLs must have an empty authority or `localhost`. On macOS 26 and visionOS 26 or later the reader rejects nonrectilinear projection. A calibrated spatial MOV without take markers can use the [external movie inspector](STEREO_LAB.md#import-and-playback-boundaries), which follows the file's presentation timestamps. A malformed take marker blocks that route. Keep the original file when sharing a reconstruction.

### Verify an Adaptive export

On macOS 26 or later with Xcode selected, run these commands from the repository root. The [independent reader](../../Tools/InspectMovie.swift) checks the v4 key against the model and compares the embedded take byte for byte with the generated JSON. The 7.5-second example has **226 events** and **225 video frames**. The writer skips the spatial movie when the stereo encoder is unavailable. Verifying that movie requires stereo decoding.

```sh
(
    set -eu
    lab=$(mktemp -d)
    bash Tools/demo.sh "$lab/adaptive" --adaptive
    xcrun swiftc -swift-version 6 -O -parse-as-library Tools/InspectMovie.swift -o "$lab/inspect"
    for movie in "$lab"/adaptive/*.mov; do
        "$lab/inspect" "$movie" "$lab/adaptive/FieldAnchor-phoneLift-adaptive.json"
    done
)
```

### A pause between images

[MovieFrameTime](../Core/Rendering/MovieFrameTime.swift) maps the microsecond take to media ticks. Image indices start at zero. The inspector labels image i as frame i + 1. The writer samples its pose at `round(i × 1,000,000 / 30)` μs. Count frames **after** rounding the duration to media ticks. A 100,008 μs clip ends at tick 6,000 with three images. A 100,009 μs clip has one more tick and a fourth image.

Choose the clock or press **⌘G** to enter seconds. The editor accepts a decimal point or comma with up to six fractional digits. **Use frame start** changes the proposed time. **Go** issues a single paused seek. Switching takes in another window invalidates a pending edit.

At a playhead of **1.623456 s**, frame 49 starts at **1.600000 s**. The poses are 23.456 ms apart. This label identifies an authored sample. AVPlayer's actual presentation timing and headset scanout can vary.

**Since frame** compares the two reconstructed bounding centers and the shortest 3D rotation between their orientations. It uses the current filter at both times and leaves the result blank if either pose is unavailable. It describes estimated motion. The movie pixels supply neither pose. With the Hidden stop take, Balanced estimates 7.0 mm of movement. In Delivery delay at 4.523456 s it estimates 2.1 mm, while Smooth estimates 1.2 mm. **Restore original filter** reapplies the settings stored in the movie, including custom parameters, without reloading the asset.

- [MoviePlayback](../Core/Rendering/MoviePlayback.swift) uses AVPlayer as the advancing clock. During a scrub it keeps one seek active and chases the newest target, following Apple's [QA1820](https://developer.apple.com/library/archive/qa/qa1820/_index.html). The original image is masked during pending seeks. Pausing preserves the exact event even if the player is parked on a coarser tick. On a moving authored movie, [the pause request also seeks to the selected pose](PAUSE_SELECTION.md). This keeps the stopped player and a subsequent frame inspection on the same picture.
- After 1.5 seconds without observed progress during playback or a seek, the inspector offers **Continue with poses**. This closes the movie and keeps the reconstruction paused at the requested time. Waiting lets AVPlayer recover. The [transport tests](../../Tests/FieldAnchorTests/MovieTransportTests.swift) cover stalled seeks, recovery and detachment.
- The [timeline](../App/TransportView.swift) uses the release position, which can differ from the last drag update. A drag that started during playback resumes only if it still owns the playhead and ends before the last event. Cancellation, backgrounding, a system pause or a newer transport action in either window revokes that permission. An old release cannot overwrite a newer seek. [Ownership tests](../../Tests/FieldAnchorTests/ScrubOwnershipTests.swift) exercise the shared model. [Movie tests](../../Tests/FieldAnchorTests/MediaIntegrationTests.swift) interrupt an outstanding AVPlayer seek in both formats.
- The last event may be an explicit removal after the final picture. The studio can show a lost pose while the original retains the last encoded image. Resuming at the exact end returns to the start. A pause just before the end resumes forward.
- [StereoMovieFrame](../Core/Rendering/MovieFrame.swift) keeps the imported asset and file grant alive. A separate reader asks for [both video layers](https://developer.apple.com/documentation/videotoolbox/kvtdecompressionpropertykey_requestedmvhevcvideolayerids) in the selected interval. The inspector checks the exact PTS and both tags, then converts the two decoded surfaces to sRGB. It never seeks the player to take a screenshot.
- A visionOS [MoviePortal](../App/MoviePortal.swift) requests stereo spatial playback and displays the system's actual mode. Only one [VideoPlayerComponent](https://developer.apple.com/documentation/realitykit/videoplayercomponent/init%28avplayer%3A%29) owns a player at a time. Other windows can still control playback. See [Apple's media presentation session](https://developer.apple.com/videos/play/wwdc2025/296/).

**Imported stereo preview.** `Pause and inspect` now captures a single rational player timestamp for the selected pair before stopping the clock. A second observation after pausing could be across a presentation boundary or unavailable. The transport preserves the last observed progress when a reading is invalid, gives any pending cue priority, and can resume without going behind the paused position. Closing the preview does not seek. In [the regression test](../../Tests/FieldAnchorTests/StereoNativeTransportTests.swift), 33,366,666 ns is still before 1,001/30,000 s. The previous code failed four pause assertions and two additional resume assertions with controlled observations. The player clock cannot establish when a display presented a picture.

### Two times in one view

Open [Slide-60.mov](Media/Slide-60.mov) at 2.116667 s and choose **Frame timing → Inputs**. The general inspector shows three lengths. The bundled **Motion inputs** example (⌘8 on Mac) uses the same file and shows signed displacements on its single axis. Compare the two positions before and at report delivery. [Interpret the calculation, limits and measurements](POSE_TIMING.md).

On macOS 26 or visionOS 26, choose **Frame timing** for an authored H.264 movie or a spatial movie on a base-view decoder. With full stereo decoding, choose **Timing** beside **Inspect stereo frame**. Both routes compare the active picture with the next one in presentation order. This is one view at two times. Only **Inspect stereo frame** requests the two tagged views at the same time.

![Frame 49 of Hidden stop beside amplified changes to frame 50, with a model estimate of 7.0 mm since frame start](Images/FrameTiming.png)

Open the Hidden stop movie at 1.623456 s. Frame 49 is 23.456 ms old, while frame 50 is only 9.877 ms away on the take clock. Choosing the nearest picture would show the future. **Frame start** sets both estimates to zero when a pose is available. The slider samples the selected filter inside this interval. **Reset** restores the opening selection. These controls never seek or resume the shared player. If a different window changes the take, this sheet keeps its original file and filter.

**Changes** shows the absolute channel differences between the two decoded sRGB pictures, amplified 16 times and clipped for display. **Peak** is the largest difference before amplification, on a 0–255 scale. Compression and the Standard movie’s annotations can contribute. A brighter patch need not mean faster motion. The estimates below come from the reconstructed poses. If either pose is unavailable the sheet shows a dash. The last picture has no successor, even when the take contains a later pose.

The [single-view reader](../Core/Rendering/MovieFrame.swift) validates the original file stamp on both sides of a read. It checks the embedded take and profile, then uses a bounded AVAssetReader range and exact rational presentation timestamps for one or two pictures. An untagged MV-HEVC picture has no verified eye identity. The [timing sheet](../App/StereoFrameTimingView.swift) keeps the pictures fixed and computes a change map only on request. [Small fixtures](../../Tests/FieldAnchorTests/AuthoredPictureTests.swift) compare decoded RGBA bytes to sequential reads through a one-tick tail. [Pose tests](../../Tests/FieldAnchorTests/AuthoredIntervalTests.swift) exercise both sides of each rounded edge, loss, filter labels and window changes.

For a decoder regression, keep the original movie and hash it. [Repeated H.264 exports](ENCODE_REPEATABILITY.md) can change the decoded pixels and sync positions even with identical writer inputs.

The [frame request study](FRAME_REQUESTS.md) compares three generator policies and checks the indexed reader against every image in four movies. Rounding a frame start to the nearest microsecond was enough to select the previous image on 310 of 930 requests.

## The virtual stereo rig

The eyes are rectified and parallel, separated by **12 mm**, with **54°** horizontal field of view, square pixels and centered principal points. Framing is locked over the visible corrected trajectory. A still additionally includes its exact chosen time. Diagnostic overlays can physically conflict with the depth of a foreground surface. The standard movie retains them. The stereo movie and photo omit them.

For an image of width W pixels, focal length `f = W / (2 tan(27°))`. For an ideal correspondence with horizontal shift `d = xL − xR`, render-space depth in meters is `f × 0.012 / d`. This uses the encoded pixels **before** presentation adjustment. The adjustment is stored separately, in ten-thousandths of image width. In the authored rig it places the spatial window just ahead of the nearest intended geometry. For a working distance D, the stored value is `ceil(10,000 f × 0.012 / (0.60 D W))`. The system can adapt presentation for the viewer.

The export sheet freezes the latest elapsed whole microsecond. The selected still and any fixed probes share this timestamp. In **Hidden stop**, a photo at 2.533332 s shows a fading estimate. At 2.533333 s the object has just been reacquired. The sheet and inspector show all six decimal places.

A newly rendered still needs a pose opacity of at least `0.5/255`. At the limit, one full-contrast stroke at full coverage contributes half of an 8-bit level. This policy avoids exporting the almost invisible tail of a fade. Overlapping strokes can add up, and compression can further erase detail. Below 1% the inspector warns about faint content. The 11% estimate in **Hidden stop** at 2.5 s remains exportable even when the matcher cannot find a single feature. Movie fades use the complete trajectory.

For **Export**, [SpatialPhoto](../Core/Rendering/SpatialPhoto.swift) uses Image I/O to write a 1920 × 1080 stereo HEIC. It reads back the left-primary group, per-eye intrinsics, extrinsics and disparity adjustment. The left camera is the origin. The right center is (+0.012, 0, 0) meters with the same orientation. See [Writing spatial photos](https://developer.apple.com/documentation/imageio/writing-spatial-photos) and [spatial metadata](https://developer.apple.com/documentation/imageio/creating-spatial-photos-and-videos-with-spatial-metadata). On visionOS 26 or newer the photo inspector can use [ImagePresentationComponent](https://developer.apple.com/documentation/realitykit/imagepresentationcomponent).

### Freeze a movie pair or render a new still

For a FieldAnchor spatial MOV, pause at **1.623456 s** and choose **Inspect stereo frame → Freeze**. Frame 49 supplies both decoded views at **1.600000 s**. Selecting a different frame in **Scan movie → Inspect pair** changes the pair available to Freeze while the pose cursor stays put. **Export → Inspect stereo** renders a new 1920 × 1080 picture per eye at **1.623456 s** using the current filter. Even with identical settings, that later pose can move the object.

Freeze keeps the source raster size and supported calibration, then re-encodes both decoded views. Select **Movie**, **HEIC** and **Difference** to inspect the selected eye. The difference view multiplies the channel differences by 16 and clips them. The reported RGB peak and PSNR use the unamplified 8-bit sRGB differences. **Max detail** requests quality 1 instead of 0.95. **Save HEIC** writes the reviewed bytes. The [comparison guide](STILLS.md) explains quality, review warnings and why some cameras are view-only. The [review benchmark](PHOTO_COST.md) separates decoding and matching from drawing the two error maps.

### Reopen a saved stereo photo

Choose **Open** and select a compatible stereo HEIC. The read-only inspector takes a snapshot of the file. **Matches** and **Coverage** use those bytes. There is no movie timestamp, pose timeline or export action to recover. For an example, open [pair 121 from Solar & Lunar](Media/Solar-Lunar-121.heic).

[The reader](../Core/Rendering/SpatialPhoto.swift) requires a file of at most 16 MiB, one stereo group at index zero, and two equal-size upright views with the primary left view first. The eyes must use matching 8-bit SDR sRGB or Display P3 color, centered pinhole intrinsics and parallel camera axes. The reader rejects alpha and auxiliary images such as HDR gain maps. The importer distinguishes two profiles.

- **Virtual rig.** Each view is 16∶9 and 320–1920 px wide in multiples of 32. The reader checks the 54° focal length to within 0.001 px, identity rotations to within 0.000001 and a 12 mm baseline to within 1 µm. The adjustment must be 1–229 ten-thousandths. This profile can show estimated scene depth and, on visionOS 26 or later, a spatial still.
- **Other calibrated cameras.** Width must be 320–1920 px, height 180–1920 px and area at most 2,073,600 pixels per eye. Focal length spans 0.5–3 image widths, baseline 1–100 mm and adjustment ±5%. The inspector shows pixel shifts and withholds depth and spatial presentation. A file with the virtual rig's optics must pass that rig's stricter checks.

These limits describe a compatible profile. They cannot establish who created a file. Other camera rigs and eye orders can be valid spatial photos and still fall outside the profile. The [profile tests](../../Tests/FieldAnchorTests/PhotoProfileTests.swift) exercise incompatible files generated using Image I/O.

### What the orange rings measure

[StereoInspection](../Core/Rendering/StereoInspection.swift) searches decoded intensities. It ranks corner-like features from Sobel gradients, compares 11 × 11 patches with a sum of absolute differences, searches both horizontal directions out to 4% of image width and allows ±3 px vertical residual. A high absolute cost or too little separation from the second-best shift rejects the patch. A reverse search must return to the exact source pixel. The camera parameters never drive the match search. The uniqueness and left-right consistency concepts are also used by [OpenCV's stereo matchers](https://docs.opencv.org/4.x/d2/d85/classcv_1_1StereoSGBM.html). This implementation is a sparse Swift diagnostic.

**Coverage** marks each tested left-eye patch. Rings show mutual matches. Crosses show attempts that failed a cost, uniqueness or reverse check. Untextured tiles are never tested. Coverage measures this set of candidates. It cannot tell you how much of the image is in focus or how many matches are physically correct. Median horizontal shift and P95 absolute vertical shift include every accepted pair, even if its depth is withheld. They exclude unmatched patches. A zero vertical P95 can coexist with a large vertical error in the regions that failed to match.

![Stereo inspection with accepted and unsuccessful candidate patches marked in the left image](Images/Coverage.jpg)

The [coverage regression](../../Tests/FieldAnchorTests/StereoCoverageTests.swift) uses a 256 × 128 texture with an 8 px horizontal shift. Moving the lower half vertically by 3 px produced 371 matches from 405 attempts and P95 of 3 px. At 4 px, outside the search band, 198 of the same 405 attempts matched and P95 fell to 0 px. None of the lower-half matches survived. Zero attempts on a flat left eye also differs from zero matches on a textured left eye with an empty right eye.

**Similar details.** Even a mutual match may lock onto a repeated line. A second pass fits brightness and contrast changes across an 11 × 11 patch. A close alternative in either eye leaves the shift visible and hides its depth. In **Coverage**, select **Inspect match** (or **Inspect next**) to visit flagged details. Try Hidden motion at 1.600000 s. One 1920 px export flagged match 22 of 25, with Δx = 20 px and Δy = 1 px. See the [reliability experiment](BENCHMARKS.md#when-to-withhold-a-depth) for both catches and misses.

**Interpreting depth.** A depth label requires a positive shift above one pixel, at most one pixel of vertical residual and a horizontal shift plausible for this scene. The last test uses the known 0.60D–1.82D geometry envelope, one metadata quantization step and one pixel of slack. It is specific to FieldAnchor. Fading and repetitive lines can cause missing or incorrect matches. Even with a correct 24 px match at 1920 px width, varying the disparity by just half a pixel moves the result from about 0.923 to 0.962 m. Select a match, then choose **Left** or **Right** to see that sensitivity for the selected feature. It covers disparity rounding alone. The diagnostic does not estimate real-world depth or certify viewing comfort.

## Godot volume archive

[FieldArchive](../Core/Rendering/FieldArchive.swift) generates data from the same selected replay on macOS. It follows the volume layout used by Wisualizer. There is no dependency on the team application or a live network bridge.

| ZIP entry | Meaning |
|---|---|
| `meta.json`, `notes.txt` | Times, grid bounds, scalar convention and legend |
| `models/pose/NNNN.glb` | Display box, raw and synthetic outlines where available, and extents |
| `fields/dipole/NNNN.bin` | 32³ cell-centered scalar samples in X-fastest order |
| `attachments/Take.json` | The full relative input and filter |
| `attachments/Display.json` | Sampled poses, fade, state and SHA-256 of the exact take bytes |
| `attachments/Probes.csv` | Optional fixed-cell readings, selected positions and cell centers |

The archive samples at 10 Hz and preserves the endpoint. A final time within one part per million of a tick replaces it. Zero bytes mean unavailable. Values 1…255 encode `(byte − 1) × 0.05`, clipped to 12.7. Tracking gaps carry no scalar readings, even when an estimated pose can still be shown. The grid transform uses double precision before evaluating the field locally to preserve small objects at large relative offsets.

### What moves with the object?

Choose **Delivery delay**, pause at 0 s, turn on **Probe** and choose **Example pair**. For numerical entry, expand **Set coordinates**. Place A at (0.8, 0) and B at (0, 0.8) on the local XY plane, then try a negative coordinate. Distances use the longest side of the object. Valid radii are 0.1–1.45. Selecting a pin shows the stored coordinates. Typing previews a measurement. **Set probe A** or **Set probe B** moves that pin and leaves its partner in place. The analytic pins follow the object. They stay at a radius of 0.8 object lengths and read 3.906 and 1.953 in relative units. In **Export**, the usual volume omits the pins. **ZIP with fixed probes** freezes the containing cells at the selected instant. Each label marks a cell center in the replay grid. Those centers stay fixed as the source moves.

| Time | Cell A (14, 15, 16) | Cell B (8, 26, 16) |
| ---: | ---: | ---: |
| 0.0 s | 4.15 | 1.80 |
| 1.5 s | 12.70 | 0.55 |
| 2.5 s | 1.10 | 0.15 |
| 6.0 s | 4.15 | 1.80 |

The reading can differ from a pin even at the starting time. Each brick samples at its cell centers and quantizes to 0.05. The top bin can represent a larger field. The excluded core and missing tracking both leave the CSV magnitude blank. Check the state and byte to distinguish these from a measured grid value of zero.

The sheet freezes the pose at the exact microsecond it shows. Entering that time again reproduces the choice. No rounding to a 10 Hz volume frame occurs. It rotates each center-relative pin offset with the object, then finds the containing cell in the stage-relative box. Use the recorded zero-based indices for lookup. Single-precision conversion near a cell boundary can move the selection into a neighbor. A point on a lower face belongs to the cell. The upper face belongs to the next cell, or lies outside the grid. The exporter rejects out-of-grid selections and requires tracking at selection time. Two pins sharing one cell retain separate rows and one label. The CSV has one row per pin per step, even during loss.

```sh
lab=$(mktemp -d)
bash Tools/demo.sh "$lab/slide" delayedSlide --probes
GODOT_BIN=/path/to/godot bash Tools/check-volume.sh "$lab/slide/FieldAnchor-delayedSlide.zip"
```

To check a volume saved directly from the app, pass its path to the same tool.

```sh
GODOT_BIN=/path/to/godot bash Tools/check-volume.sh /path/to/FieldAnchor-Volume.zip
```

The [isolated check](../../Tools/CheckVolume.gd) loads the archive and [GLB scenes](https://docs.godotengine.org/en/stable/classes/class_gltfdocument.html), checks transforms and visits every scalar cell. It applies the inverse displayed pose to each cell center and compares the analytic result to the decoded byte within half a quantization step plus 0.0002 for rounding. At radii within 0.00001 of the 0.1 core cutoff, it accepts only missing or saturated values and reports the number of such cells. A missing tracking interval must contain only zeros. With fixed probes it also compares every recorded reading against the corresponding byte, verifies the labels and cell coordinates, and checks the object-to-stage transform when the selection coincides with an archived pose. Between ticks only the exported stage point and its cell can be checked without rebuilding the original motion. Passing that check does not establish rendering, interactions or frame rate inside the team viewer.
