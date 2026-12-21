# Which picture did Pause select?

[Media contract](MEDIA.md#a-pause-between-images) · [Raw observations](Measurements/pause.csv) · [Transport tests](../../Tests/FieldAnchorTests/MovieTransportTests.swift)

A FieldAnchor movie has a 30 Hz image sequence, a 60 kHz media timebase and an embedded take with microsecond timing. At 0.099999700 seconds the player is in the third picture. Rounding to the nearest microsecond gives 0.100000 seconds, which selects the fourth. Even a mathematically exact lookup can fail if the player advances between asking for its time and stopping it.

## Two independent failure modes

**Rounding.** [MovieFrameTime](../Core/Rendering/MovieFrameTime.swift) finds the image from the original rational player time. It converts elapsed time to complete microseconds, constrained to the interval of poses authored for that image. The lower limit matters too. The third picture starts at 2/30 seconds, but its pose was sampled at 66,667 µs. The upper limit is exclusive. The final event becomes current at the encoded end, even if the duration rounded downward. An explicit edit preserves its exact event time while the player is parked.

The deterministic test straddles all 1,799 interior boundaries in a one-minute take. It uses 17 offsets per boundary on a 1.5 GHz rational grid, from −1 to +1 µs. Direct nearest-microsecond rounding selected a different picture in 7,196 of 30,583 cases. The bounded conversion had zero disagreements. Separate tests cover elapsed ticks between pictures, the terminal removal, short final intervals, invalid input, and edits during playback.

**The player is still moving.** Apple documents [pause](https://developer.apple.com/documentation/avfoundation/avplayer/pause%28%29) as setting the playback rate to zero. Reading the time immediately after calling it can still differ from a later reading. A pause of an advancing, authored movie now snapshots the desired pose and [requests a zero-tolerance seek](../Core/Rendering/MoviePlayback.swift) on the existing queue. During that short interval the original is masked. The reconstruction and Close-up already know the chosen pose. A later edit supersedes the pending target. If the user presses Play immediately, playback resumes after the latest request finishes.

A repeated pause on a stopped movie issues no new seek. Pending edits, closing the player, end-of-item handling, comfort notifications and system pauses retain their own behavior. An external clip keeps its native timestamps. Pausing that independent preview discards its player and reads the selected picture separately.

## Mac experiment

Each implementation ran three times in rotating order on an M2 Pro, macOS 26.7.3, Xcode 27.3, optimized Swift 6.4.4. Each round used the standard H.264 and spatial MV-HEVC 1280 × 720 Hidden stop exports. No player layer or headset was attached. The experiment used the original files throughout.

| Method | Different picture, H.264 | Different picture, MV-HEVC | Both formats | Median ready | P95 ready |
|---|---:|---:|---:|---:|---:|
| Original, read then pause | 193 / 630 | 203 / 630 | 396 / 1,260 | 0.093 ms | 0.307 ms |
| Pause then read | 126 / 630 | 119 / 630 | 245 / 1,260 | 0.096 ms | 0.483 ms |
| Park at the selected pose | 0 / 630 | 0 / 630 | **0 / 1,260** | 2.405 ms | 3.044 ms |

Readiness is measured from entering pause until the selected image is known and the app has no pending seek, polling at 100 µs intervals during the wait. The first two methods have no corrective seek. Their ready times cover only the synchronous pause and selection work. The last method issues one additional seek per trial. The slowest observed request took 4.073 ms. These elapsed times include scheduling. **None measures when the picture appeared on a display.**

The [runner](../../Tools/PauseStudy.swift) starts the player six milliseconds of nominal wall time before each target. Playback rates are 0.25×, 1× and 4×. The targeted boundaries are zero-based image starts 3–5 and 27–29, covering all three fractional microsecond phases near the beginning and end of the first second. Requested pause lead ranges from 0 to 690 µs in steps of 10 µs. Actual pauses can overshoot. All trials remain in the table. After readiness the runner waits at least 21 ms and samples the player once. It compares that tick's image with the selected pose's image. This narrow challenge cannot estimate the frequency of mismatches in ordinary use. The runs share the same workload but experience different scheduling jitter. An earlier pass recorded 441 and 234 mismatches in the two controls. An intermediate implementation with explicit seeks and a one-sided time clamp recorded zero. The final conversion also checks the start of a frame and elapsed time within it. Every saved player reading occurred before the end of the clip. The tool additionally caps the image index for shorter movies that overshoot to the endpoint.

## When the clock stalls

A clean optimized test caught a race in its own setup. It started playback, scheduled a future anchor and immediately treated two player timestamps as identical. In a separate instrumented run, 7 of 300 immediate trials saw different ticks. In one, the player moved from 6,667 / 60,000 s to 111,137,250 / 1,000,000,000 s. That 20.6 µs change correctly reset the warning timer. Waiting for consecutive stable observations prevented the failure in 300 trials each at the original cue and at zero. The controller should not treat a small positive advance as a stall.

The [regression test](../../Tests/FieldAnchorTests/MovieTransportTests.swift) now supplies the same media tick at 0, 1,499 and 1,500 ms of elapsed display time. It expects a warning only on the last observation. The test waits for more than one millisecond of real AVPlayer progress before polling again. In the app any different valid media tick resets the timer. No extra seek or rate change is needed for recovery. The [system pause test](../../Tests/FieldAnchorTests/MovieTests.swift) still exercises a real interruption.

For a moving display update, the progress check and pose or native picture selection now share one observation. The player’s pause state is read first, so an end reached during the observation can win over an automatic pause and still loop. A pending seek overrides all observations. When a tick is invalid the last usable position is retained until a valid tick or a new seek. The invalid-tick test uses injected observations. We did not observe an invalid timestamp on the local fixtures. Pausing, closing a native preview and individual RealityKit callbacks can sample the player independently.

## When an edit beats the display update

An external pause can reach AVPlayer before FieldAnchor gets its next display callback. At that point AVPlayer has rate zero, while the app still expects movement. Before the fix, choosing a speed immediately resumed AVPlayer. A seek or a completed drag could resume it later, after the seek returned.

The [transport test](../../Tests/FieldAnchorTests/MovieTransportTests.swift) uses a real local H.264 movie, with no display driver attached. It first requires a moving clock, a ready item, a pause from outside the app and a still-active app transport. It performs each edit before the next app update and checks AVPlayer's actual rate independently of the UI. Three Debug processes on [the old player](https://github.com/LijieLiuu/FieldAnchor/tree/e5b0fd45df267e62dbee108e4862384368e858a3) reproduced the following rates every time.

| Action | Old rate after edit | New rate after edit | What survives the pause |
|---|---:|---:|---|
| Choose 0.5× | 0.5× | 0 | Requested rate for the next Play |
| Seek to 0.143457 s | 0.1× | 0 | Exact pose instant, one seek |
| Drag through 0.11 s and release at 0.143457 s | 0.1× | 0 | Last release, one seek |

The fix in [MoviePlayback](../Core/Rendering/MoviePlayback.swift) distinguishes [a paused player](https://developer.apple.com/documentation/avfoundation/avplayer/timecontrolstatus-swift.enum/paused) from one waiting for media. The check uses the same endpoint rule as the display callback. A pending seek owns its temporary pause. For a ready player paused mid-movie, a new speed or position is allowed, but only an explicit Play resumes movement. [AppModel](../App/AppModel.swift) reconciles the movie before a drag copies the resume decision.

**The first fix was incomplete.** Ignoring every endpoint left four failures across six action and Repeat combinations. Changing speed at the end could start the player with either setting. Seeking or dragging could restart it with Repeat off. At the endpoint, only a display update may initiate an automatic loop. A pending user edit supplies its own destination. With Repeat off the transport first parks at the end. With Repeat on it keeps the intent to play. Dropping the restart after a successful seek in a temporary build failed exactly the three Repeat-on cases. The test requires native clock progress as well as the app flag.

**Distinguish a test timeout from a product defect.** A full Thread Sanitizer run hit a one-second assertion in the [separate external pause test](../../Tests/FieldAnchorTests/MovieTests.swift). The assertion ran even when the just-completed update could have stopped playback. The failure log recorded no unintended seek. A focused repeat and three instrumented full runs passed. In one, two update calls were separated by 721 ms. Those trials cannot identify the original cause. The test now checks actual progress, exact seek counts and pause state under one bounded deadline. The interleaved edits above were discovered separately.

These are Mac checks of observable state. They cannot establish when a physical headset sends a comfort notification, or stop a later interruption from racing a command that is already in progress.

```sh
xcrun swift test -c release --filter 'anEditCannotResumeAnExternalPause|anEditAtNaturalEndHonorsLooping|externalPauseStopsTransportWithoutFailingOrLooping|immediateEditReplacesParkingAndResumeWaitsForDecoder'
```

### Repeat at the last picture

A second test varied the order of the **Repeat** button and the display callback at a natural end. In [the earlier implementation](https://github.com/LijieLiuu/FieldAnchor/tree/894e4e0a13a5b1a83d7179055067ea2680f96b4d), enabling Repeat after a 0.466667 s H.264 clip ended could seek to zero and restart at 2×. The test recorded one seek and a moving clock at 0.009337 s. With one display update before the same edit, the clock stayed at 0.466667 s with zero seeks.

The revised transport distinguishes three cases.

- **The movie ended and no loop has started.** Resolve that stop before changing Repeat. Flipping Repeat in either direction, even twice, cannot start an unissued loop. Publish the parked pose immediately. The first revision stopped movement but five cases still exposed a stale pose before the next callback.
- **A loop or user seek is already accepted.** Changing Repeat affects the next cycle. Keep the accepted destination and the last Play or Pause. The loop test injects the end observation and then checks one real seek and the actual AVPlayer clock. The user seek goes to 0.123456 s.
- **A system pause arrives before a display update.** Changing Repeat preserves the pause. The same applies to speed, seek and drag edits. The tests use an external AVPlayer pause on the Mac.

The [movie tests](../../Tests/FieldAnchorTests/MovieTransportTests.swift) cover four interrupted edits, eight combinations at the natural end and four changes during accepted seeks. The [synthetic clock test](../../Tests/FieldAnchorTests/ScrubOwnershipTests.swift) also exercises speed, reposition, drag, Repeat and switching to the paired scenario after the clock ends but before the screen updates.

```sh
xcrun swift test -c release --filter 'anEditCannotResumeAnExternalPause|anEditAtNaturalEndHonorsLooping|repeatDoesNotRewriteAnAcceptedSeek|anEditAfterTheReplayClockStopsCannotResumeIt'
```

## Reproduce

With a full Git checkout and a Mac supporting both encoders, use a fresh temporary directory. The two older methods read the transport and time conversion from [the pinned release](https://github.com/LijieLiuu/FieldAnchor/tree/5bcb66eba8a8fc88f166d6ee35a75948b31f6c21). The second moves only the call to pause before the clock read. Builds use temporary sources and leave the checkout unchanged.

```bash
d=$(mktemp -d)
bash Tools/demo.sh "$d/scene" hiddenStop --probes
standard="$d/scene/FieldAnchor-hiddenStop-standard.mov"
spatial="$d/scene/FieldAnchor-hiddenStop-spatial.mov"
bash Tools/pause-study.sh --baseline "$standard" "$spatial" > "$d/prior.csv"
bash Tools/pause-study.sh --pause-first "$standard" "$spatial" > "$d/reorder.csv"
bash Tools/pause-study.sh "$standard" "$spatial" > "$d/current.csv"
awk -F, 'FNR > 1 { n[FILENAME]++; errors[FILENAME] += ($7 != $10) }
         END { for (f in n) print f, errors[f], n[f] }' "$d"/*.csv
```

For the second round use reorder, current, prior. For the third use current, prior, reorder. Use new output filenames in each round. The archived CSV prepends `trial`, `order` and `method` to the runner's fields. `python3 Tools/audit-results.py` checks those observations using integer arithmetic on the saved pose microseconds and player numerator and denominator. Wall times and exact baseline disagreement counts can change on a rerun.
