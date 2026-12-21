# Engineering review

[Plan and acceptance criteria](ENGINEERING_PLAN.md) · [Run the demonstration](SHOWCASE.md) · [Architecture](README.md) · [Device protocol](HARDWARE_VALIDATION_CHECKLIST.md)

The most useful test of FieldAnchor is to stop it at one instant. Which observations had arrived, which picture was active on the movie clock, and where did the model place the attachment? Those answers can involve three clocks and two different coordinate systems. The project makes the disagreements visible and keeps them reproducible.

## What changed

The [original project](https://github.com/LijieLiuu/FieldAnchor/tree/b50b556d32c99ab485a282a5cef1a252378887d3) attached a field to a tracked object. The [baseline for this review](https://github.com/LijieLiuu/FieldAnchor/tree/50f5f4ebb67b6eec8640cadd3f9c4121db67f4dd) already had recording, causal replay, synthetic tests, movie export, probes, stereo matching and the volume handoff. It passed 269 tests in 43 suites and a full 60-second export on this Mac. Repeating its six-recording optical benchmark reproduced the 1,920 saved rows. The new work targets failures that passed those checks.

| Priority | What could go wrong | Change and evidence | Remaining cost or risk |
|---|---|---|---|
| P0 | A stale source can stall forever after resume. | [Clock recovery](PAUSE_RECOVERY.md) recognized 820 of 820 sustained synthetic conflicts, up from 535. No conflict packet entered the estimator. | A slowly draining queue can mimic a source clock. A restart spends a limited retry. |
| P0 | The live filter and its saved take can choose different sides of a deadline. | A [shared tick grid](DECISION_TIME.md) eliminated 2,281 disagreements across 20,496 targeted trials. Physical prediction still uses continuous time. | Pre-recording history, same-tick collisions and spatial quantization can still change results. |
| P0 | A fixed pin can move when the reported bounds change. | [Acquisition geometry](REFERENCE_GEOMETRY.md) reduced the worst replay discrepancy from 31.073 mm to below 0.00001 mm across 1,296 synthetic cases. Missed picks fell from 108 to zero. | A bad initial extent persists for the identity. New raw bounds can veto the physical mask. |
| P0 | A frame-rate assumption can select a different image. | [Solar & Lunar](STEREO_LAB.md) compares actual sample times to a 30 fps lookup. At 4.500 s, the wrong image starts 375 ms later. All 240 reverse reads agreed with continuous decoding. | A base view proves timing only. External files must satisfy the supported profile. |
| P0 | Many independent decoders can occupy the worker pool. | [Four reader slots and a separate queue for sample pulls](READER_LOAD.md) completed the 16-job case that twice exceeded a 12-second process deadline. Across the controlled comparison all 8,352 pictures matched. Instruments confirmed a four-reader peak. | At 32 jobs, median peak RSS fell from 192.64 to 120.01 MiB versus allowing 32 active readers. Four long scans can delay a fifth request. |
| P0 | A paused movie and a frame inspection can show adjacent pictures. | [Keeping frame selection stable](PAUSE_SELECTION.md) reduced 396 disagreements to zero across 1,260 targeted Mac pauses per build. The rational time conversion fixed 7,196 early picture selections in 30,583 boundary tests. | Explicit parking adds one seek to an active pause. Median app readiness was 2.405 ms, excluding display. |
| P1 | An apparently exact thumbnail can be a frame early. | The [frame request study](FRAME_REQUESTS.md) found 895 wrong selections in 930 default requests. Zero tolerances gave 310 with rounded times and zero with rational starts. The app supports a [single-view timing comparison](MEDIA.md#two-times-in-one-view) on H.264 and MV-HEVC. | [Re-encoding](FRAME_REQUESTS.md#why-frame-43-can-move-by-900-ms) moved a default choice by 900 ms with the same miss count. All-keyframe movies were larger and lost fidelity in a separate test. One view cannot verify stereo. |
| P1 | The metadata can be valid even when the content is wrong. | [Read one picture](PICTURE_TIME.md) without its time or tag. Pins and compass resolved all 1,440 clean views at three bitrates and flagged 15 of 15 picture or eye substitutions. | Three confident errors between sample times. Only the supplied calibration scene has a known discrete trajectory. |
| P1 | Faster motion can expose lag, yet trusting one report can amplify a false turn. | [Adaptive rotation](MOTION.md) improved pooled angular RMS from 1.483° to 0.945° versus Sustained on six measured tracks with four samples of simulated delay. | Clean two-sample velocity won at 0.799°. A real return after a jump can wait a report. Standard remains the default. |
| P1 | A movie selection can be silently replaced with a newly rendered view. | [Freeze](STILLS.md) encodes exactly the selected tagged pair, reopens the bytes, shows differences and offers those bytes for saving. 842 source pairs × three settings passed the study. | The new HEIC is lossy. Even a better average PSNR can remove a correspondence. |
| P1 | Repeated random reads waste time. Long edits block interaction. | [Streaming scan](STEREO_LAB.md) took 1.019 s versus 6.337 s for 240 isolated reads. [Queued work](BENCHMARKS.md#responsiveness-during-edits) coalesces rapid edits and publishes only a current result. | Three workers used more memory. Moving one edit off the main actor barely changed completion time. |
| P1 | Losing a window, asset or anchor can leave stale controls or visual content. | Separate file ownership per window, generation checks on probe edits, accessible placement actions and a recoverable immersive scene. [Mask reuse](OCCLUSION.md) needed three loads instead of 93 across three meshes. | These are code, Mac and Simulator checks. Physical placement, VoiceOver, power and comfort need a device. |

## Boundaries worth keeping

1. **One estimator, several presentations.** The app corrects a measurement at its source time, records when it arrived and asks for a display pose without mutating the filter. Pose, local attachment and system visual correction have separate meanings. A rejected observation stays visible in diagnostics. An external optical reference never feeds back into a replay estimate.
2. **Two kinds of movie.** A FieldAnchor movie owns a take. Its reconstruction can change while the encoded original stays fixed. An imported calibrated clip has its own timeline and player. It carries no invented object track. The [media contract](MEDIA.md) limits accepted tracks, edit lists, timing, color and metadata. Timing compares one eye at two times. Matches compares two eyes at one time.
3. **Different owners for computation and presentation.** A small number of in-flight jobs produce immutable results. Window and take changes invalidate old owners. The display never waits for a full movie scan. One selected pair, a diagnostic timeline and a fitted preview are much smaller than a movie's worth of decoded frames. [Measured costs](BENCHMARKS.md#responsiveness-during-edits) include cases where an optimization cost memory or lost on short inputs.
4. **Data exchange with Godot.** A standalone reader can check the exported poses, cells and probe readings without loading a separate visualization project. The [fixed-cell comparison](MEDIA.md#what-moves-with-the-object) exposes the difference between a point fixed in space and a pin fixed to the moving object. It makes no claim about how a particular viewer handles the archive. No team code or team data is required.

## Decisions the experiments changed

**Test the return after a gap.** The [rotation study](ROTATION_RETURNS.md) improved mean post-return angular RMS by 18.05% on six new optical recordings. A slower turn exposed a failure of a second, more conservative rule. In 12 synthetic conditions its P95 rose by more than 0.5°. Keep Adaptive v4, including its known Plant error at 11.582600 s.

**Measure the attachment.** At the same replay instant a smaller angular error can put a pin farther from its reference. Errors at opposite ends of a lever arm reveal cancellation between rotation and translation. On delayed [TUM VI](FUSION_RESULTS.md) rooms 4–6, a body gyro improved angular error but worsened the single +Y endpoint. With specific force and a matched position observer, RMS at +81 mm was 0.782 mm against 10.148 mm without acceleration and 3.839 mm for two-sample velocity. The clean trial had 44,953 paired queries out of 44,958. The fused peak was 42.97 mm.

The result depends on calibration, mounting and simulated transport delays of 40 ms for optical and 5 ms for IMU. A 15° mounting error raised RMS to 4.788 mm. [Overlapping outages](FUSION_OUTAGES.md) still gave a 519.73 mm peak in a follow-up. Keep this an offline study. A headset IMU measures another body.

**Withhold uncertain labels.** In the [phase experiment](PHASE_VALIDATION.md), an extra search increased coverage while allowing new errors near depth boundaries. The [photometric check](PHOTOMETRIC_STUDY.md) looked promising on synthetic patterns and discarded too many correct photographic matches. Neither drives the shipping inspector. A rejected or unavailable result is part of the output.

**Report the whole cost.** [Photo review](PHOTO_COST.md) at 1080p went from 88.91 to 52.70 ms through both difference maps, with 6.12 MiB higher median process peak RSS. This excludes initial movie decode, HEIC encode and UI presentation. [Raster measurements](BENCHMARKS.md#responsiveness-during-edits) distinguish offscreen drawing from a complete window render. None of these numbers is motion-to-photon latency.

## Release checks

Use the [checkout instructions](../../README.md#verify-a-checkout) and [full boundary sweep](DECISION_TIME.md#reproduce-on-macos). The Python audit recomputes claims from numerical tables. For independent reproduction, use each study's source assets and scripts. Do not compare wall times from different runs without accounting for build, thermal state and concurrent work.

A clean source archive at [`7e35c2f`](https://github.com/LijieLiuu/FieldAnchor/tree/7e35c2f12a046c07677df8a0ae2a3d62d1931327) passed 446 Swift tests in 65 suites for all four modes on an M2 Pro with macOS 26.7.3, Xcode 27.3 and Swift 6.4.4. Each export passed the following checks. Both movie types had the expected time grid, BT.709 tags and byte-identical embedded and sidecar takes. The independent Godot reader checked all cells, including empty grids.

| Mode | Pose events | H.264 frames | Tagged MV-HEVC pairs | Volume cells including empty | Fixed probes |
|---|---:|---:|---:|---:|---:|
| Delay | 181 | 180 | 180 | 1,998,848 | 122 |
| Sustained | 226 | 225 | 225 | 2,490,368 | 152 |
| Adaptive | 226 | 225 | 225 | 2,490,368 | 152 |
| Stress | 8,192 | 1,800 | 1,800 | 19,693,568 | 1,202 |

The 446-test Debug run and the optimized suite with the extended tick sweep passed with Swift warnings treated as errors. With the [reader limit](READER_LOAD.md) in place, all 30 fresh parallel launches passed, six of them with the expanded sweep. Each launch had a separate 90-second process deadline. Thread Sanitizer covered 145 targeted tests and Address Sanitizer covered 111. No sanitizer diagnostics appeared in those runs. The unsigned visionOS target and Simulator builds compiled. The [package checker](MEDIA.md#local-file-access-and-packaging) verified all three app bundles and rejected 14 staged faults including a missing privacy manifest, damaged media and absent reference assets.

In a separate 20-run Mac check of [window isolation](https://github.com/LijieLiuu/FieldAnchor/commit/90e1f85bd574cd9cbf810fcd5adf5a2ba1981195), a competing replay selection did not cancel inspection or get replaced by the bundled movie. The depth mask tests also recovered on all three meshes after an incorrect initial measurement.

The [compressor](../Core/Rendering/FieldArchive.swift) handles a cancellation arriving between preflight and process launch. A [regression test](../../Tests/FieldAnchorTests/FieldArchiveTests.swift) cancels in that interval and checks the termination signal of a bounded stand-in. Tests also cover a missing executable and a nonzero exit. A child that ignores termination can delay cleanup.

A [clock recovery test](PAUSE_SELECTION.md#when-the-clock-stalls) initially assumed that a player scheduled to start in the future was already stationary. Repeated trials exposed the race. Four regression tests then passed 300 optimized repetitions each, including real playback recovery, invalid ticks, interruptions and loop boundaries. A moving display update uses one player tick for the progress check and sample selection. The [frame reader](FRAME_REQUESTS.md) also passed all 14,848 digest comparisons against uninterrupted decoding.

The [tracking reproduction](MOTION.md#rebuild-the-tracking-evidence) regenerated 15 CSVs containing 11,666 data rows. They matched the checked-in files byte for byte. The [independent script](../../Tools/audit-picture-time.py) recomputed the five optical comparisons including all three off-grid errors. All 2,400 readings matched after adding pin shape and ray support checks. A separate interrupted read recovered after restoring the original local file. A byte-identical copy with a new file identity required reopening.

For the release package, the saved takes and analysis tables for five scenarios matched newly generated files. The verifier reopened both movies and checked the volume archive in each scenario. All 240 direct and indexed calibration pairs matched a continuous decode. The [sample selection](READER_LOAD.md#check-an-ordinary-window) and [single-picture](FRAME_REQUESTS.md) studies separate adjacent movie times from the two eyes within one interval.

The [visionOS Simulator](SHOWCASE.md#rehearse-in-the-visionos-simulator) opened the bundled movie with a 2D-only decoder, displayed two control windows, showed the selected sample interval, inspected saved stereo photos and restored immersive controls. In an automated recovery run the playing take advanced from 1.50 to 2.80 s and remained paused after restoration. Simulator launch options exercise code paths. They cannot establish reliable gaze, hand input, binocular presentation or physical tracking.

## Next decisions

| Order | Effort | Dependency | Go or stop criterion |
|---|---|---|---|
| 1. Registration and recovery | Medium | Vision Pro, matching rigid target, synchronized independent reference | Repeat static, moving, interrupted and two-target passes. Compare P95 and worst pin error, tracking coverage, false handoffs and time to stable reacquisition. Require no stale owner edits or mixing of two objects in one take. |
| 2. Playback, comfort and energy | Medium | Compatible stereo decoder, Instruments and a headset | Verify eye identity and actual sample selection at every marked stop. Measure sustained frame pacing, memory, thermal state, energy and recovery. Stop a discomfort trial immediately. Do not infer an acceptable disparity window from patch scores. |
| 3. Live inertial aid | Large | Synchronized rigid body sensor, mount calibration and new unseen sessions | Compare against optical velocity and matched no-acceleration controls. Require the protocol's improvement on new sessions, report lost-time coverage and abstain when mounting or time alignment is uncertain. |
| 4. Wider photo support | Medium | Independently sourced calibration, color and edit fixtures | Expand profiles one at a time. Require a full metadata and pixel round trip for both eyes, explicit handling of unsupported content and no invented metric depth. |

The [hardware checklist](HARDWARE_VALIDATION_CHECKLIST.md) gives the procedure. Device sign-off remains open.
