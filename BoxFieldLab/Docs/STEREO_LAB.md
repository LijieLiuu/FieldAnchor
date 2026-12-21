# Which picture belongs at this time?

[Solar & Lunar](Media/Solar-Lunar.mov) has 240 pictures per eye in exactly eight seconds. At 4.500 s, a 30 fps lookup selects a picture that starts **375 ms later**. You can see why, freeze the correct pair and measure what a second encode changes. A [separate test](#find-a-single-bad-pair-in-a-saved-take) breaks stereo alignment for one frame in an otherwise ordinary export.

| Input | Clock | What the app can tell you |
|---|---|---|
| Original FieldAnchor movie | Embedded [take v1–v4](MEDIA.md#one-take-two-clocks) plus a 30 Hz picture grid | Compare original pixels with a reconstruction. For a spatial export, inspect or freeze a pair and scan the timeline. |
| Solar & Lunar or a supported external spatial MOV | Native presentation timestamps (PTS) | Compare sample selection and preview muted playback without replacing the shared take. Stereo decoding enables matching and, for compatible cameras, Freeze. |
| Stereo HEIC | One pair without a movie clock | Inspect matches and calibration. Spatial presentation requires a compatible virtual rig and visionOS 26 or later. |

## Run the timing experiment

The [supplied 14 Mb/s target encode](Media/Solar-Lunar.mov) needs no movie encoder or download. Keep the original filename `Solar-Lunar.mov` for the calibration controls. With a **2D only** decoder, Timing is already on screen. Select **Peak** directly. Use the [app setup](../../README.md) and choose the path for your build.

- **visionOS 26 or later.** The Xcode app bundles the clip. Choose **? → Solar & Lunar**. It opens at the peak timing offset.
- **macOS 26 or later.** With Xcode selected, run `swift run -c release FieldAnchor` from the repository root. Choose **Open** and select `BoxFieldLab/Docs/Media/Solar-Lunar.mov`, then **Timing → Peak**.
- **Optional Mac bundle.** With stereo decoding available, use the commands below. The script verifies the staged movie before signing. For the exact supplied movie it also copies the corresponding separate HEIC, available through **Demo → Pair 121 Photo** (⌘7). Choose **Demo → Solar & Lunar Timing** (⌘6) to open at the peak.

```sh
lab=$(mktemp -d)
bash Tools/desktop.sh --with-lab BoxFieldLab/Docs/Media/Solar-Lunar.mov "$lab/FieldAnchor.app"
open "$lab/FieldAnchor.app"
```

**Timing** compares one camera at two instants. With stereo decoding it shows the left eye. On a device that can decode only the base view, the inspector says **2D only**. You can still compare timestamps, but the base image alone does not establish which eye it represents.

1. Pair **121** begins at **4.500000 s**. Its zero-based index is 120, so a uniform 30 Hz *schedule* places that same pair at 4.000000 s. The chart shows **+500 ms**.
2. A 30 Hz *lookup* at 4.5 s asks for index 135, pair **136**. Its actual start is **4.875000 s**, another **375 ms** beyond the requested instant. These are two flat pictures. The app never presents different times as a stereo pair.
3. Scrub back to the first two seconds, where the pictures agree. Step across the rate change. Choose **Play**, then **Pause and inspect** to return to the indexed picture at the player's time. **Peak** restores the comparison. **Done** returns to the existing studio. A second visionOS window can independently advance the shared replay.

![FieldAnchor Timing comparing the true presentation timestamp with the frame selected at 30 Hz](Images/Timing.png)

### Read one picture without its timestamp

At Peak, choose **Read dials**. The pins in the later picture repeat at **66 and 136**. Select **Use rays** to compare the lunar compass. It favors **136**. Both pictures match their own declared timestamps, even though the nominal-rate lookup selected the wrong picture. [Read the method and its three off-grid errors](PICTURE_TIME.md). This check is specific to the supplied calibration pattern. Its results never drive AVPlayer.

If a read is interrupted, **Retry** repeats the same selection using the original file grant. A changed file needs to be reopened. Closing the inspector or selecting a different pair invalidates outstanding work.

### Freeze and compare pair 121

1. At the peak choose **Matches**. Now you see both eyes at **one** timestamp. Check that the selected pair is 121. **Freeze** requires both tagged views, supported calibration and a HEIC encoder. A single timing image cannot supply the other eye.
2. Choose **Freeze → Difference**. The amber marker and three enlarged patches locate the first maximum channel change in raster order for the selected eye. Compare **Movie** and **HEIC**, switch eyes and toggle **Max detail**. Difference magnifies absolute changes 16×. Peak and RGB PSNR use unamplified 8-bit sRGB values. A score describes the additional HEIC encode of this decoded MOV.
3. **Back** keeps the pair selected. **Save HEIC** saves both views of the reviewed encode. A saved still retains calibration but carries no pose log or movie PTS. On a system without a stereo decoder or HEIC encoder, try opening the supplied [standard](Media/Solar-Lunar-121.heic) and [maximum quality](Media/Solar-Lunar-121-Max.heic) files individually. They need HEIC decoding. Reopening them alone cannot recover the source comparison.

The [conversion guide](STILLS.md) shows the quality and size tradeoff, directional rejection rules and sparse-match warnings. Solar & Lunar uses an external camera profile. The app shows pixel shifts here and reserves numerical depth and spatial photo presentation for the [virtual rig](MEDIA.md#the-virtual-stereo-rig). The [comparison benchmark](PHOTO_COST.md) measures local review work on a separate Hidden stop fixture.

### Verify or regenerate the movie

On macOS 26 or later with Xcode and stereo MV-HEVC decoding, run the first check on the supplied file. The two optional generation commands also require Metal and stereo MV-HEVC encoding. Each command needs a new output folder. The lab records calibration, sampling phase and reverse-read results alongside its summary.

```sh
lab=$(mktemp -d)
bash Tools/stereo-lab.sh --verify BoxFieldLab/Docs/Media/Solar-Lunar.mov "$lab/readback"
bash Tools/stereo-lab.sh "$lab/reference"
bash Tools/stereo-lab.sh --stress "$lab/compressed"
```

### A geometric reference independent of the decoder

[MakeStereoLab.swift](../../Tools/MakeStereoLab.swift) computes two rigid dial poses in meters at every PTS. A Metal compute shader traces parallel camera rays against the geometry into the encoder surfaces via a Core Video texture cache. Each eye finishes before the writer consumes its surface. This offline reference favors simple synchronization and reproducibility. It makes no claim about a real-time camera pipeline.

The encoder writes 1280 × 720 pixels per eye, an 11 mm baseline, 50° horizontal field of view, +1.4% presentation adjustment and SDR BT.709. The virtual camera origins are separated along X. The presentation adjustment stays in metadata. Sixty pairs at each of 30, 24, 40 and 30 Hz use 2,000, 2,500, 1,500 and 2,000 ticks respectively on a 60,000 Hz clock. This preserves exact starts and a final end of 480,000 ticks.

[The measurement tool](../../Tools/StereoLabOracle.swift) reads back the compressed pictures, locates the bright center pins in the decoded bytes, and compares their centroids to the projected 3D centers. The projection uses `f = 640 / tan(25°)`, `u = 640 + f (X − eyeX) / Z` and `v = 360 + f Y / Z`. Expected horizontal disparity is `f × 0.011 / Z`. The uniform-clock control evaluates the same geometry at `index / 30`. The analytical reference and renderer share pose definitions. A common modeling error can survive this check.

| Target bitrate | Pin observations | RMS at authored PTS | RMS at index / 30 | Reverse reads matching uninterrupted decode |
|---|---:|---:|---:|---:|
| [14 Mb/s](Measurements/solar-14-calibration.csv) | 960 | 0.0714 px | 31.1626 px | [240 / 240](Measurements/solar-14-parity.csv) |
| [6 Mb/s](Measurements/solar-6-calibration.csv) | 960 | 0.0772 px | 31.1619 px | [240 / 240](Measurements/solar-6-parity.csv) |

RMS combines squared X and Y error for both pins in both eyes. The two encodes reuse the same motion. At 14 Mb/s the P95 absolute disparity residual was 0.1462 px and the P95 absolute vertical residual was 0.1032 px. These are compressed-image geometry measurements. They do not measure a physical camera, the stability of a headset image or latency to the display.

### A subpixel result that did not transfer

Within the flat dial faces, stay nine pixels inside the projected radius to reduce edge contamination. On the [14 Mb/s run](Measurements/solar-14-phases.csv) the integer search accepted 21,115 of 28,569 candidate locations. Among them, 21,114 were within one pixel on both axes. P95 absolute horizontal error was 0.418 px. Adding a half-pixel sampling phase and combining compatible searches accepted 28,533 locations, all within one pixel, with P95 0.172 px. The [6 Mb/s run](Measurements/solar-6-phases.csv) showed the same direction.

The extra search picks up offsets that lie between integer bins. Two searches can also agree on the same wrong patch. On a recentered photograph both agreed on **+3.75 px** where the reference was **−28.21 px**. The half-pixel path remains a [photographic counterexample study](PHASE_VALIDATION.md). The app retains integer correspondences.

## Import and playback boundaries

- [ExternalStereoMovie](../Core/Rendering/StereoExternalMovie.swift) accepts one self-contained rectilinear MV-HEVC video track in a local MOV, up to 180 MiB, 60 seconds and 3,600 pairs. Both views need correct layer and eye tags, calibration, SDR BT.709, square pixels, identity orientation and an uncropped raster. Each eye must be 320–1920 px wide, 180–1920 px high and at most 2,073,600 pixels. The video starts at zero in the playback timeline. One nonempty, normal-speed edit can trim the original. HDR, arbitrary edits and projected or immersive video profiles are outside this reader. Some playable files remain view-only because [Freeze](STILLS.md#the-conversion-contract) cannot preserve their calibration.
- The first presentation timestamp is zero. The index keeps exact increasing `CMTime` values. For an edit beginning inside a sample, clip its first visible interval and offset later timestamps by the source start. The lookup rule is the last start at or before the cursor, valid until the next start or the track end. The diagnostic computes offsets with integer ticks before conversion. An assumed index beyond the last picture produces an explanation.
- A sync picture in an open group of pictures can be decoded ahead of earlier presentation pictures. The index uses the decode timestamps around each sync picture, including limited lookahead beyond a trim, to identify a read start. It supports at most 16 leading pictures. Read from before this region, discard the pre-roll and verify the target PTS and tags. A missing first picture fails the import. The reader never substitutes a nearby frame.
- FieldAnchor take markers take precedence. A malformed marked take cannot silently reopen as a generic movie. The app also reserves the exact signature of its virtual rig on the fixed grid, including a clipped leading interval. This can exclude an unrelated movie that exactly matches that signature. For authored movies a sample cursor alone misses edits. Both the app and [independent reader](../../Tools/InspectMovie.swift) require continuous identity mappings covering the track. Repeating, swapping or stretching halves failed even with unchanged raw sample timestamps. A contiguous identity split passed. The checks establish temporal structure. They cannot authenticate the content.
- The file scope spans indexing, playback and frame reads. File size, modification date and file number are rechecked. A clip with a broken stereo stream is never retried as a successful 2D read. When a stereo decoder is absent the independent path reads an untagged **base view**. In [607 comparisons](Measurements/base-view.csv) all indexed pictures matched continuous base decode. Five right-first fixture pictures matched the right view. Eye identity cannot be inferred from base-layer access.
- [The browser](../App/StereoNativeTransport.swift) requests a read on release, limits each inspector to one active decode plus a replaceable waiter, and checks both index and required output before publishing. A [separate limit](READER_LOAD.md) admits four reads across windows. A full pair can serve Timing. A single picture cannot serve Matches. A cancellation can leave the framework finishing a read. Memory usage for pixels depends on raster size and framework buffering.
- A disposable muted [AVPlayer](../Core/Rendering/MoviePlayback.swift) previews the clip up to the indexed video end, even when audio continues. **Pause and inspect** resolves the player's rational media time to an interval and reloads a verified picture. The exact requested cue is a lower bound while playback starts. On a [362-seek test](Measurements/native-clock.csv) across 17 related clips the parked clock matched every timestamp. An earlier build stepped back a pair on 17 of 68 plays when a running timebase rounded a fraction of a nanosecond below the cue. With the bound this fell to [0 of 68](Measurements/native-start.csv). These tests sampled AVPlayer on macOS without a display layer. A separate Mac UI run verified a ready layer, playback and return to the selected pair. Neither establishes which frame reached the eye.
- On visionOS a single [portal](../App/MoviePortal.swift) owns a given player. Comfort pause events keep the player paused and show the reason. A reduced-immersion event carries a separate message. A system play notification does not initiate playback. These paths were tested by injecting events. Normal rectilinear stereo content may never trigger the [media-specific system mitigations](https://developer.apple.com/videos/play/wwdc2025/296/) described by Apple.

### External control and performance

The [Apple custom compositor sample](https://developer.apple.com/documentation/avfoundation/processing-spatial-video-with-a-custom-video-compositor) provides an independent MV-HEVC source. Use its original `Media/spatial_lighthouse_flowers_waves_short.mov` locally. The fixture is excluded from this project. The [test runner](../../Tools/CheckExternalMovie.swift) checks its digest before the edit sweep.

| Workload | Direct per-picture read | Indexed read |
|---|---:|---:|
| [Original Apple sample](Measurements/spatial-sample.csv) | 110 / 122 | 122 / 122 |
| [Five trailing cuts](Measurements/spatial-tails.csv) | 127 / 139 | 139 / 139 |
| [135 passthrough edits](Measurements/spatial-edits.csv) | — | 119 accepted, 372 / 372 pictures matched, 16 rejected because the first picture was unavailable |

Each comparison uses a continuous decode as reference, comparing the exact PTS and both sRGB raster digests in reverse order. Both paths use the same color conversion. The original has 124 compressed samples and 122 visible pictures. The edited clips overlap and come from a single source.

On stereo-capable hardware both paths request tagged eye buffers. **Timing** converts only the left image to an sRGB raster and skips matching. **Matches** converts both eyes and finds correspondences. The single base-view fallback is a separate path. In two opposite-order passes the primary left images were equal across all 724 matched trials. The elapsed times below include reading the primary picture from the prebuilt index. They exclude opening, the alternate lookup, SwiftUI layout and display.

| Source | Paired trials | Match both, median / P95 | Timing only, median / P95 | Additional decoded RGBA raster in full path |
|---|---:|---:|---:|---:|
| [Solar & Lunar](Measurements/timing-lab.csv) | 480 | 32.52 / 41.48 ms | 18.22 / 25.50 ms | 3,686,400 bytes |
| [Apple sample](Measurements/timing-sample.csv) | 244 | 38.71 / 50.62 ms | 25.88 / 37.46 ms | 6,553,600 bytes |

Including the second picture lookup in the first workload, P95 decreased from 63.82 to 47.87 ms while the worst trial increased from 174.85 to 208.01 ms. This is offline inspection with variable decoder and scheduling costs. It has no frame-deadline guarantee. A user dragging a ruler sees the requested time first, then the verified picture after release.

```sh
# Set SAMPLE to the extracted Apple file. Use a local path.
bash Tools/check-external-movie.sh "$SAMPLE"
bash Tools/check-external-movie.sh --apple-edits "$SAMPLE"
bash Tools/check-external-movie.sh --base "$SAMPLE"
bash Tools/check-external-movie.sh --timing "$SAMPLE"
bash Tools/check-external-movie.sh --timing BoxFieldLab/Docs/Media/Solar-Lunar.mov
```

## Find a single bad pair in a saved take

Start **Hidden stop**, export a **Spatial** MOV and reopen it. Choose **Inspect stereo frame → Scan movie**, then **Jump** or step with the arrow keys. **Inspect pair** loads the selected pictures. **Freeze** uses this pair, even when it differs from the pose playhead. **Timeline** returns to the completed scan. **Done** closes the inspector. While a scan is running, returning to the pair cancels it. This scan depends on the embedded take and fixed frame grid, so the external Solar & Lunar inspector omits it.

![A flat diagnostic of the injected two-pixel vertical shift, with no depth labels at frame eleven](Images/Timeline.png)

This screenshot uses a deliberately faulty test fixture, shown flat. At frame 11 of 240 the median vertical residual is +2 pixels on 21 mutual matches out of 31 attempts. No patch qualifies for a numerical depth label. **Never present faulty pairs binocularly.** The rehearsal exports contain normal stereo.

[The scanner](../Core/Rendering/MovieFrame.swift) follows the exact authored grid with a single reader. It validates view and layer tags, raster, presentation times, count and termination. Each scan limits outstanding conversions and correspondence jobs to three, or two at 1920 × 1080. A scalar summary per frame persists after completion. The selected pair is decoded on demand. This bounds application-owned in-flight work. The video frameworks can retain additional buffers.

[Review cues](../Core/Rendering/StereoTimeline.swift) apply only to this controlled virtual rig. Fewer than eight mutual matches means insufficient evidence, including an untextured or unmatched picture. Otherwise at least 60% must support a directional finding. Test nonpositive disparity first, then vertical shifts with consistent direction, then disparity beyond the presentation window. The plot includes matches on the floor. Opacity comes from the saved filter. Neither curve identifies a tracked object in the pixels.

| 1280 × 720 per eye, 240 pairs | Median elapsed | Median process peak RSS |
|---|---:|---:|
| Open a reader per picture | 6,337 ms | 88.82 MiB |
| Stream serially | 2,182 ms | 81.00 MiB |
| Stream with up to three workers | 1,019 ms | 97.12 MiB |

[Six rotating-order runs](Measurements/scan.csv) produced identical per-frame rows. The improvement over independent reads was **6.22×**. The extra workers cost memory. On a [60-second export](Measurements/scan-stress.csv), single runs with one, two and three workers took 14.67, 7.81 and 6.00 seconds respectively for 1,800 pairs, 69,203 attempts and 41,342 matches. The 1,800 summaries occupied 244,800 bytes by element stride. The three-worker process reached about 125 MiB. See also [short final intervals across raster sizes](Measurements/scan-tails.csv). These measurements use optimized macOS tools on an M2 Pro. Decoding throughput and real-time presentation are separate workloads.

[Fault injection](Measurements/stereo-challenge.csv) covered 2,580 pictures, of which 604 had a deliberately broken pair. For the 352 tests with an expected directional cue, 318 produced that cue and 34 had insufficient evidence. All 252 tests with a flat, missing or out-of-range view lacked evidence. Of the 1,976 clean cases, 205 lacked evidence and none received a directional cue. Report both counts. An algorithm that always abstains would never raise a false alarm. These scripted shifts are correlated within clips and cannot bound a false-positive rate on camera footage.

```sh
lab=$(mktemp -d)
bash Tools/demo.sh "$lab/hidden" hiddenStop --probes
clip="$lab/hidden/FieldAnchor-hiddenStop-spatial.mov"
bash Tools/stereo-scan.sh "$clip" 6
bash Tools/stereo-scan.sh "$clip" --rows
bash Tools/stereo-challenge.sh --full
bash Tools/demo.sh "$lab/minute" --stress --probes
bash Tools/stereo-scan.sh "$lab/minute/FieldAnchor-stress-spatial.mov" --workers
```

The first comparison uses Git history at `50f5f4e`. Use `--workers`, `--rows` or `--scan-only` in an archive without history. Encoding and elapsed time can vary with OS version, hardware and machine load. For camera and presentation constraints see [Apple's spatial photo and video session](https://developer.apple.com/videos/play/wwdc2024/10166/) and [its media playback session](https://developer.apple.com/videos/play/wwdc2025/296/). Device questions live in the [hardware protocol](HARDWARE_VALIDATION_CHECKLIST.md).
