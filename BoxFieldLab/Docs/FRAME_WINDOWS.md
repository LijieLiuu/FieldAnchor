# What changes in one media tick?

[Open the offline comparison after downloading it](Media/Frame-43.html) · [Watch the live test at 0:32](Media/MotionInputs.webm) · [Study records](Measurements/Frame43) · [Original plan](https://github.com/LijieLiuu/FieldAnchor/blob/7c9e793d2d32051ddcad3a339e8e2d57f77c2842/BoxFieldLab/Docs/FRAME_WINDOWS.md)

**Two requests landed inside picture 44. Moving the request by 16.7 µs changed the returned thumbnail by 966.667 ms.** Both requests selected picture 44 when we set both tolerances to zero. Even then, neither returned timestamp equaled the requested time.

That distinction matters when aligning a pose to a movie. Use the media's presentation intervals to identify the picture, preserve the exact presentation start, then evaluate the pose at the chosen instant. A default thumbnail can illustrate a search result. Using its requested timestamp as evidence of the picture's identity can put the overlay on the wrong moment.

## Try it on the bundled slide

Open **Demo → Motion Inputs** (⌘8) in the packaged Mac app or **? → Motion inputs** on visionOS 26+. Choose **Requests → One tick**, then **Zero tolerance**. Leave the movie paused. The two calls share one generator and occupy one reader slot. Switching the policy makes a fresh pair of calls. **Back** restores the pose cursor.

| Default on the review Mac | Both tolerances zero |
|---|---|
| ![Tick 87000 returned picture 30 and tick 87001 returned picture 59](Images/TickRequest.png) | ![Both returned picture 44, with offsets near minus 16.7 ms](Images/TickExact.png) |

The buttons change the request policy. They leave the clock scale fixed for this pair. The app displays **one-based picture numbers**. The tables, offline viewer and calculations below use **zero-based indices**. Each image here lasts 2,000 ticks of a 60,000 Hz clock. Image 43 covers **[86,000, 88,000)**. Its start precedes our two requests by 1,000 and 1,001 ticks.

We [specified this transfer](https://github.com/LijieLiuu/FieldAnchor/blob/e17a08c9572a722a00b9ce2c20bc75c46ceb65b9/BoxFieldLab/Docs/FRAME_WINDOWS.md#transfer-to-the-bundled-example) after studying two Hidden stop encodes. The new scene's sync map was known. The two fractional responses were still unmeasured. On [Slide-60.mov](Media/Slide-60.mov), all 12 default pairs selected indices 29 and 58 in time order. All 12 zero-tolerance pairs selected index 43 twice. Every image matched the continuous decode at the **reported** start. A second run reproduced all [48 rows](Measurements/slide-ticks.csv). [Repeat these calls](FRAME_REQUESTS.md#recreate-this-control) or [check color conversion separately](SLIDE_COLOR.md).

## Three questions with different controls

The [viewer](Media/Frame-43.html) shows recorded choices and reduced JPEGs from two H.264 files. It runs offline. Choose **One tick**, change the export, then change the tolerance. The live Mac and visionOS controls use the slide above. The two studies use different movies.

| What changes? | Hold fixed | Default or stated tolerance | Zero tolerance |
|---|---|---|---|
| Export, at exactly 43/30 s | Request at tick 86,000 | Original 56, Fresh 29 | 43 in both |
| Time, inside Original | 85,000 → 85,001 | 29 → 56, a 900 ms gap | 42 → 42 |
| Time, inside Fresh | 87,000 → 87,001 | 29 → 58, a 966.667 ms gap | 43 → 43 |
| Earlier tolerance, Original | Tick 86,000, later tolerance zero | With 27,999 → 28,000 ticks allowed before, selection changes 43 → 29 | 43 |
| Later tolerance, Fresh | Tick 86,000, earlier tolerance zero | With 29,999 → 30,000 ticks allowed after, selection changes 43 → 58 | 43 |

The last two rows use **custom**, one-sided limits. In Original, the closest sync picture is **56**. The permitted earlier picture **29** is farther away. The generator still used 29 as soon as its start entered the interval. This separates two implementations that agree for unlimited tolerance.

The files contain the same 41,078 bytes of take JSON. The audit hashes the actual metadata item and compares it to the discovery record. Its 241 events include both endpoints. 190 report a pose and 51 are unavailable. The movie contains 240 images.

On the full grid the two encodes differed at **197 of 240** request times. The [later writer experiment](ENCODE_REPEATABILITY.md#the-same-index-moved-again) used another pair, with **58 of 240** differences. Both pairs show the 900 ms difference at index 43. An unchanged take does not uniquely specify the encoded file.

## What the observations exclude

All **2,916** responses were identifiable. Each image digest selected a unique full-resolution picture in its own decode. The reported time agreed with that picture's start every time. The order was Original, Fresh, Fresh, Original, each in a separate native process on the same M2 Pro running macOS 26.7.3.

| Experiment | Responses | Observed outcome |
|---|---:|---|
| Shuffled starts | 1,920 | All selections matched discovery. Default missed 924 of 960 requested indices. Zero tolerance matched 960 of 960. |
| One tick before, at and after a midpoint | 288 default | At all 16 file-specific boundaries, the choices were earlier, earlier, later. Choosing later on a tie misses 96 responses. Rounding down to a picture before comparing sync times also misses 96. |
| Same fractional times | 288 with zero tolerances | All selected the containing picture. **Zero** exactly matched the requested timestamp. |
| Fifteen windows over three starts | 420 | Filtering sync starts by the allowed interval first fit all 420. Picking the global nearest first misses 36 responses across seven cases. Testing overlap with the sync picture's duration misses 32 across six cases. |

A case is a file, request family, policy and time. **1,146 cases** reduce to **1,134 settings** after merging the grid with duplicate unbounded and zero-width windows. No repeated setting changed its choice. The window count includes 28 unbounded controls, 28 zero-width controls and 364 custom replies. There were 15 distinct midpoint times across the two files. A fresh generator still used an asset that had been sequentially decoded. These are correlated observations.

**Scope.** Apple's [documentation on time precision](https://developer.apple.com/documentation/avfoundation/creating-images-from-a-video-asset) defines the tolerance controls. The decision rule below describes our fixed files. Other assets, edit lists, codecs, caches and systems can differ. The production inspector checks the sample's actual time. Its selection path never predicts what a thumbnail generator will do. The isolated [live experiment](../Core/Rendering/PictureRequests.swift) rejects unexpected off-grid replies instead of rounding them into a match. The independent study can record an in-interval reply and reports that discrepancy.

## Reproduce the comparison

From the repository root, Python 3.8+ checks the archived choices, the two movie files, their sample maps, and the correspondence between the viewer and its inputs. The optional Node check exercises the viewer's controls and image indices.

```sh
python3 -BO Tools/window-study.py
node Tools/Frame43/check.mjs BoxFieldLab/Docs/Media/Frame-43.html
```

With macOS 26+ and Xcode installed, use a new directory. Keep the generated CSVs if choices differ.

```sh
out=$(mktemp -d)
python3 -BO Tools/window-study.py --record "$out/new"
python3 -BO Tools/window-study.py --compare "$out/new"
```

The [Swift probe](../../Tools/Frame43/Probe.swift) checks movie identity, reads the full-sync flags, decodes in order and then issues the queries. The [Python analysis](../../Tools/window-study.py) also reads the QuickTime sample tables independently. It looks up each reply by packed sRGB RGBA8 hash **before** comparing times as fractions. The two decode paths share Apple frameworks. JPEGs serve only as visual aids.

A separate four-process rerun reproduced all selections and all four reference tables here. The rebuilt page matched byte for byte. The page always illustrates the archived decisions, even if a new run differs. Read the comparison output for differences.

## Test plan

[Previous observation](FRAME_REQUESTS.md#why-index-43-can-move-by-900-ms) · [Original MOV](Media/Frame43/Original.mov) · [Fresh MOV](Media/Frame43/Fresh.mov)

The question is why two requests at **43/30 s** could produce pictures 900 ms apart. The discovery study compared every **whole-frame start**. Neither of these H.264 files has two adjacent full-sync pictures with an integer midpoint. That leaves two gaps in the evidence. Does the decision change inside a picture? What happens if we allow the generator to look in just one direction?

This protocol precedes the first midpoint and tolerance-window run. It is a follow-up on two deliberately chosen examples from one machine. Both files contain the same synthetic Hidden stop take. Their respective digests are in [the two `hiddenStop-standard` control rows](Measurements/sync-movies.csv). Freeze these exact files. A new render or remux can change the question. Neither file is an app resource.

### Priority and decision rule

1. **Validate identity.** Check both file digests. Recover presentation times and sync flags from compressed sample tables and independently with AVSampleCursor. Hash a complete sequential decode of each file. Reproduce the 240 grid requests with each of the default and zero-tolerance settings before interpreting any change. Report differing default results as observations.
2. **Try to break the nearest-time explanation.** A tick is 1/60,000 s and an image lasts 2,000 ticks. In both movies ask one tick before, at and one tick after **every** midpoint between adjacent sync starts. A nearest-time rule with earlier ties predicts earlier, earlier, later. First rounding down to the current picture predicts earlier at all three requests because each midpoint lies halfway through a picture. Nearest with later ties predicts earlier, later, later. Use zero tolerances as a control and check the containing picture separately from the reported time.
3. **Test eligibility.** On whole-frame starts, first filter the sync starts to the closed interval permitted by the two tolerances. Predict the nearest eligible sync start with earlier ties, or the requested start if there is none. Compare this to choosing the globally nearest sync picture first and falling back to the request if it is out of bounds. A single conflicting selection defeats a universal rule for these trials.
4. **Check history.** Change request order and reuse. Keep each generator’s policy fixed. Repeat the process for each file in the opposite file order. A difference is a finding. Retain both passes. Separate an incorrect hypothesis, disagreement with the reported time, a missing reply and an unidentifiable image.

Use [Apple’s before](https://developer.apple.com/documentation/avfoundation/avassetimagegenerator/requestedtimetolerancebefore) and [after](https://developer.apple.com/documentation/avfoundation/avassetimagegenerator/requestedtimetoleranceafter) definitions. The nearest-sync and tie rules are predictions. Production reads continue to use the sample timeline and checked decoding. This study cannot establish display latency or behavior on other media or OS releases.

### Locked inputs

For each file run the following requests at full resolution. Retain the rational response time and the SHA-256 of visible pixels converted to packed sRGB RGBA8. Identify each answer by its digest in that file’s 240 distinct reference pictures, independently of the returned time. AVAssetReader and AVAssetImageGenerator share system codecs. Agreement measures identity in this representation.

| Family | Request times in ticks | Generator lifetime | Responses per file and pass |
|---|---|---|---:|
| Grid | All 240 starts in the [earlier fixed permutation](../../Tools/FrameTimingStudy.swift) | One per policy, default and zero | 480 |
| Window | Starts of indices 42, 43 and 44 | Per setting, one forward, one reverse and one fresh at 43 only | 105 |
| Midpoint | 8 midpoints × 3 offsets | For default and zero, one ascending, one descending and one fresh per query | 144 |

At index 43 the request is at tick **86,000**. The preceding sync start is 28,000 ticks away in both files. The following one is 26,000 ticks away in Original and 30,000 in Fresh. The other sync starts are outside every finite window here. The columns below are the predicted **zero-based indices** with eligibility checked first.

| Policy | Before (ticks) | After (ticks) | Original | Fresh |
|---|---:|---:|---:|---:|
| w00 | default | default | 56 | 29 |
| w01 | 0 | 0 | 43 | 43 |
| w02 | 26,000 | 0 | 43 | 43 |
| w03 | 26,001 | 0 | 43 | 43 |
| w04 | 27,999 | 0 | 43 | 43 |
| w05 | 28,000 | 0 | 29 | 29 |
| w06 | 28,001 | 0 | 29 | 29 |
| w07 | 0 | 25,999 | 43 | 43 |
| w08 | 0 | 26,000 | 56 | 43 |
| w09 | 0 | 26,001 | 56 | 43 |
| w10 | 0 | 29,999 | 56 | 43 |
| w11 | 0 | 30,000 | 56 | 58 |
| w12 | 0 | 30,001 | 56 | 58 |
| w13 | 28,000 | 26,000 | 56 | 29 |
| w14 | 28,000 | 30,000 | 56 | 29 |

For w05 the alternative rule predicts 43 in Original. For w11 it predicts 43 in Fresh. The w02 and w03 pair probes whether overlapping the **duration** of the previous sync picture can be enough even when its start is excluded. At the critical fractional midpoint, the original file uses tick 85,000 and the fresh one uses 87,000. The target sample interval does not change over the three neighboring requests.

The 2,916 planned responses include repeated, correlated queries on two short movies. Count unique conditions and repetitions separately. Do not treat each request as an independent statistical trial.

## Transfer to the bundled example

**Follow-up plan.** After seeing the first two files, test the same rule on [Slide-60.mov](Media/Slide-60.mov) in the native motion inspector. Whole-frame results on this different scene were already known. The fractional test is new. Before running it, use only the [observed sync map](Measurements/slide-sync.csv) to choose the second boundary. Sync pictures 30 and 59 (indices 29 and 58) have their midpoint at tick 87,000. Both it and 87,001 fall inside picture 44.

- With defaults, predict picture 30 then picture 59. Their starts differ by 29/30 s. With both tolerances zero, predict picture 44 twice. Its start is 86,000 ticks. This is a test of the returned picture and the actual time, including for requests between sample starts.
- Issue 24 **pairs**. For each policy, run three trials with shared and separate generators in forward and reverse order. Compare all 48 full-resolution images with the 180-picture sequential reference. Retain different responses if observed.
- Only add the control to the bundled example. Preserve existing requests, avoid new bundled media and limit the experiment to two reads under one pool slot. Display the observed replies and distinguish the image containing the request from its timestamp. Keep a 2D path and validate failure recovery, cancellation, rapid changes and reopening. Require a clean test pass, both visionOS builds and a fresh visual review.

This extension cannot change the original two-file experiment. Its results are separate. A different default choice is possible even when the same experiment runs on the same movie.
