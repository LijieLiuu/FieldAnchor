# Which picture can the image generator choose?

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
