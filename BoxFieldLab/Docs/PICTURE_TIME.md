# Can the picture identify its own time?

At **4.500 s**, a fixed-rate lookup chooses a picture that starts **375 ms later**. The file still has the correct time for each picture. Can either picture identify its time independently?

[The movie](Media/Solar-Lunar.mov) · [Read the detector](../Core/Rendering/StereoDialClock.swift) · [Experiment table](Measurements/picture-time.csv) · [Run it again](#reproduce)

1. Open **Solar & Lunar** at [Timing → Peak](STEREO_LAB.md#run-the-timing-experiment). With **2D only**, choose **Peak** directly. **Read dials** measures the two white pins in each visible picture. Pair 121 fits one time. The second picture fits **66 or 136**. Look at the lunar compass before choosing.
2. Select **Use rays**. The direction of the engraving rules out 66. The selected times are **4.500000 s and 4.875000 s**. Both pictures agree with their own timestamps. The 30 fps lookup still chose a later picture.
3. Step back one pair. At 4.458333 s the alternative is 366.667 ms later. **Chart** returns to the pair-number comparison. At pair 121, **+500 ms** measures the offset of that pair from its own nominal slot. It answers a different question.

![The second picture has two possible times using only the pin positions](Images/Pins.png)

![The compass selects pair 136 and the app reports a 375 ms disagreement](Images/Rays.png)

The demo requires the original `Solar-Lunar.mov` filename, camera profile, dimensions and exact schedule. Those checks limit where the controls appear. They cannot certify the file's origin. The reader receives a single unscaled, upright RGB picture. No timing or eye information enters this function. The UI compares results **after** reading and withholds the time difference if either picture is unresolved, disagrees with its expected slot, uses the wrong tagged camera or appears to use a different camera from its partner. A base layer can supply a picture without proving eye order. This optional inspection runs off the main actor only while selected.

## Test plan

[Original plan](https://github.com/LijieLiuu/FieldAnchor/blob/b7d5e67/BoxFieldLab/Docs/PICTURE_TIME.md) · [Frozen reader](https://github.com/LijieLiuu/FieldAnchor/blob/c8394c3/BoxFieldLab/Core/Rendering/StereoDialClock.swift) · [Reproduction before the later safeguards](https://github.com/LijieLiuu/FieldAnchor/commit/97bcf6e)

A sample can have the expected PTS and still contain the wrong picture. In the original [Solar & Lunar](STEREO_LAB.md) experiment, the two pin positions at each known time check projection and scheduling. At pairs 66 and 136 the pin positions repeat to within 0.011 pixel even though the pictures are 2⅔ seconds apart. The 30 Hz counterfactual at 4.500 s lands on one of those pairs. A correct metadata read and a low pin residual could both miss a substitution.

**Priority and cost.** High demonstration value, medium effort. Use the existing Metal scene, decoded sRGB pictures and a known schedule. Read a time from one picture without supplying its sample index, PTS, eye tag, or any neighboring picture. Compare against container metadata only after identification. Keep this an opt-in check of a specific calibration signal, separate from playback, stereo decoding and the pose filter. Mark a weak or contradictory observation as unresolved.

**Development set.** Both 6 and 14 Mb/s target movies and their 240-pair geometry tables were available during design. A forced nearest match of the four centroid coordinates against both projections made two wrong choices in 480 observations at each bitrate. A 0.50 px bound per pin, requiring a unique candidate, removes those errors but leaves four ambiguous views. Checking adjacent pictures would assume a continuity that a single substituted image can violate.

**Locked decision rule for the compression check.** Require the full original 1280 × 720 frame. Measure each white pin independently from pixels brighter than 230 in all three sRGB channels in its half, with 100–750 contributing pixel centers. Ignore any unused byte. Require both measured centers within 0.50 px of the projection for the same candidate. Estimate the lunar compass direction modulo 90° with the fourth circular harmonic in a fixed 72–83 px annulus about its measured center. Weight a pixel by `max(0, min(R,G,B) − 100)`. Require normalized strength ≥ 0.35, at least 100 contributing pixels and an angular difference ≤ 10°. Accept exactly one candidate among all 480 projections. The four rays repeat every quarter turn. A 90° change to the engraving alone should pass this test.

**Validation before publishing results.**

- Keep an unseen 3 Mb/s target encode of the same scene for a compression check. No change to trajectory, camera, visibility or rendering. Report accepted correct, wrong and unresolved separately. Aim for zero wrong and at least 95% accepted at this setting. This is a new compression level on one synthetic scene, not a new distribution of natural videos.
- Render a fault movie at the same valid timestamps. Duplicate and exchange pictures, swap eye contents, alter one eye only, challenge the 66/136 alias and rotate the engraving. Compare a metadata-only check, a pin-only check and a pin-plus-direction check on the same decodes. Require every deliberate frame or eye substitution to be detected or explicitly unresolved. Count false warnings on all unaffected views. Keep faulty pairs out of stereo presentation.
- Include featureless, ambiguous, missing, clipped and weak observations. Confirm cancellation, file selection, readable feedback, and lack of false “verified” labels. A base view can supply one picture's time but does not prove system eye ordering.
- Check median and P95 time on a Mac separately from decoding. Aim for under 5 ms P95 on the demonstration machine, with no per-movie pixel cache. Compare the result to independent observations and preserve the old forward-projection and byte-parity checks.

The main risks are accidental use of the queried timestamp, data-dependent bias in a hand-designed detector and assuming every motion is invertible. Retain negative cases and a manual exit. A successful lookup tests this clock's discrete pose and compass. It cannot guarantee arbitrary image integrity, physical synchrony, stereo comfort or the time a viewer saw a frame.

## How the compass helps

For each pixel in the annulus, let `z = (dx + i dy) / r`. Take the weighted mean of `z⁴`. Four rays a quarter turn apart then point in the same direction. A rotation by θ multiplies the result by `exp(4iθ)`, so a quarter of its argument estimates the direction modulo 90°. The magnitude measures concentration. The reader squares twice using real components and calls `atan2` once per picture. The sign uses image coordinates with y pointing down. See [Worrall et al. on circular harmonics](https://openaccess.thecvf.com/content_cvpr_2017/papers/Worrall_Harmonic_Networks_Deep_CVPR_2017_paper.pdf) for the rotation property. The detector here is analytic and has no training stage.

The model supplies 240 times and two parallel cameras. Among 114,960 unordered pairs of predictions, only two pairs can share both half-pixel neighborhoods, one in each eye. At those poses the modeled ray angles differ by 30° modulo a quarter turn. Even the two 10° acceptance intervals do not overlap. In the 14 Mb/s left views the measured angles are −7.912° and +21.932°. The difference, **29.84°**, is more useful than either angle alone. This is a biased estimate. For example, in the 14 Mb/s trial the mean signed discrepancy was about −3.35°. The asymmetric surrounding artwork also contributes to the moment.

## Results

Each row measures 480 single views. The first three result columns count **correct / wrong / unresolved** against the render log, jointly for time and camera. A metadata-only reader trusts the declared sample and eye. The last column counts **match / conflict / unresolved** between the full optical estimate and that declaration. Pixel measurements are repeated views of one synthetic scene. Target bitrates are encoder settings.

| Fixture | Metadata | Unique pins | Pins and rays | Optical vs declared |
|---|---:|---:|---:|---:|
| 14 Mb/s | 480 / 0 / 0 | 476 / 0 / 4 | 480 / 0 / 0 | 480 / 0 / 0 |
| 6 Mb/s | 480 / 0 / 0 | 476 / 0 / 4 | 480 / 0 / 0 | 480 / 0 / 0 |
| 3 Mb/s, reserved compression setting | 480 / 0 / 0 | 476 / 0 / 4 | 480 / 0 / 0 | 480 / 0 / 0 |
| 14 Mb/s, substitutions and rotations | 465 / 15 / 0 | 474 / 0 / 6 | 478 / 0 / 2 | 463 / 15 / 2 |
| 14 Mb/s, uniform motion samples | 242 / 238 / 0 | 300 / 3 / 177 | 300 / 3 / 177 | 242 / 61 / 177 |

**Compression.** The largest of the two pin residuals reached 0.174, 0.224 and 0.303 px at 14, 6 and 3 Mb/s. Worst absolute compass errors were 4.27°, 4.57° and 4.57°. Forcing the nearest joint four-coordinate match made 2, 2 and 1 wrong choices, respectively. The reserved compression check used the frozen rule. Subsequent changes are regression checks on known inputs.

**Substitutions.** The [writer](../../Tools/StereoClockStudy.swift) changes which camera, time or engraving is rendered while keeping every timestamp and tag valid. The full rule flagged all **15** time or camera substitutions, including two changes between aliased slots. Pins alone flagged 11 and abstained on the other four. All 459 unchanged views matched. Two 30° engraving edits caused abstentions. Both 90° and both 2° edits passed. An engraving edit can leave time and camera unchanged. These are distinct outcomes.

**A counterexample.** The uniform control renders at `i/30` but declares the variable schedule. Of 238 mismatched declarations, the full rule disagreed on 61 and abstained on 177. Of those 61 disagreements, 58 recovered the rendered instant exactly and **three were confident errors**. At zero-based index 172 both eyes picked 169, 8⅓ ms early relative to the actual render. Index 173 right picked 171, 8⅓ ms late. A disagreement with the container does not tell you which clock to trust. Keep the native PTS for playback.

## What can fool it?

A strong fourth moment can come from one bright patch. Two separate highlights can have exactly the expected centroid. After the frozen experiment we added two tests.

- For a foreground mask of area A, compare the mean squared radius around its centroid to `A / (2π)`, the value for a filled disk. Reject spreads above 1.5 times this value.
- Rotate coordinates into the estimated compass frame. Count pixels of minimum RGB channel at least 125 within ±15° of each ray in the same annulus. Require at least 12 per ray. Test the 11/12 count and 124/125 code boundaries separately.

All 2,400 observation rows reproduced byte for byte after these checks, including the failures. The [mask stress test](Measurements/picture-stress.csv) separately synthesizes 14 patterns × 480 views on black. The added gates turned 3,840 accepted partial, dim or malformed patterns into abstentions. All 480 complete patterns still resolved. Four tiny manufactured patches with 26 pixels each also passed all 480 times. With a 30° change at pair 66 the two eyes each select pair 136. This is a deliberately constructed failure. An angle check cannot disambiguate a pattern deliberately changed into another valid pattern.

**Cost.** On an M2 Pro running macOS 26.7.3 with optimized Swift 6.4.4, [the guarded reader](Measurements/picture-time-cost.csv) took 0.722 ms median, 0.881 ms P95 and 1.299 ms maximum over all 2,400 single pictures, first read included. Per-encode P95 ranged from 0.864 to 0.907 ms. The [prior run](https://github.com/LijieLiuu/FieldAnchor/blob/97bcf6e/BoxFieldLab/Docs/Measurements/picture-time-cost.csv) had pooled P95 0.802 ms. These are separate wall-clock runs. Scheduling and thermal variation preclude assigning the difference to the safeguards. They exclude decode, scoring, UI and system presentation. The reader scans the original picture once then two small rings. It stores only a fixed projection table and the current observations.

## Reproduce

From a full checkout, the first command needs only Python 3.9+. The second needs the original Git object and a macOS Swift toolchain. The five-encode study requires macOS 26 or later, Metal and stereo MV-HEVC encode and decode. Use an empty destination name. The altered movies stay in temporary storage. Do not use them for stereo presentation.

```sh
python3 Tools/audit-picture-time.py
run=$(mktemp -d)
bash Tools/dial-stress.sh > "$run/patterns.csv"
diff -u BoxFieldLab/Docs/Measurements/picture-stress.csv "$run/patterns.csv"
bash Tools/stereo-lab.sh --clock "$run/clock"
python3 Tools/audit-picture-time.py "$run/clock"
xcrun swift test -c release --filter StereoDialClockTests
```

The [Python audit](../../Tools/audit-picture-time.py) reconstructs the rendering schedule, optical geometry, candidate sets, controls, angular decisions, timing quantiles and tallies independently from the recorded numbers. The default also checks the archive's exact outcomes and links the earlier 14 and 6 Mb/s pin tables. Passing a directory checks its own consistency. Compare its counts to the release and inspect any loss of coverage. CSV checks cannot remeasure pixels, establish clock accuracy on a physical camera or predict what the user saw.
