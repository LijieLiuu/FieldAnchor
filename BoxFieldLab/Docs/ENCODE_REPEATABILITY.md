# Can I reproduce the same picture?

[Frame selection](FRAME_REQUESTS.md) · [Writer experiment](../../Tools/encode-study.py) · [Direct sample check](../../Tools/writer_atoms.py) · [Reordering comparison](../../Tools/reordering-study.py)

**Keep the movie fixed when testing a decoder.** Replaying the same observations, matching every visible pixel at the input to the writer and requesting the same movie settings still produced different decoded pictures. In two new exports we even reproduced a [900 ms difference in thumbnail selection](#the-same-index-moved-again). The timeline itself was unchanged.

## Why we checked

A new set of five synthetic examples and the measured Plant replay matched the saved kit's poses and export tables. All 4,710 decoded stereo views agreed with their counterparts. For H.264, 2,298 of 2,355 pictures agreed. The remaining pictures were at zero-based indices 61–84 of Hidden stop and 54–86 of Phone lift. In both cases the differences ended just before a sync picture. Reopening eight fixed H.264 files in two more processes matched all 3,720 additional pictures. This comparison alone cannot identify the cause of the earlier differences. Those exports had no record of the actual source buffers.

## Observe both sides of the writer

On an M2 Pro running macOS 26.7.3, we used the [app writer](../Core/Rendering/TakeMovie.swift) from [the tested app revision](https://github.com/LijieLiuu/FieldAnchor/tree/eb2a613c2ca423d92c5216eb7dce6fedcff90e2f). The experiment builds a copy with a single observation before submitting a standard picture. All cases use 1280 × 720 BGRA input, a 30 Hz movie, BT.709 tags and the same 6 Mb/s target. The motion input example has 60 reports per second.

1. [Measure the input](../../Tools/WriterInputs.swift) at the last point before the retry loop. Hash all four visible channels row by row, excluding stride padding. Count one picture even if the writer applies backpressure. Reopen the output and compare its embedded take with the source.
2. Read the [compressed samples](https://developer.apple.com/documentation/avfoundation/avassetreadertrackoutput) and separately decode the complete track in presentation order. For each access unit retain its size, full-sync status and SHA-256. For the decoded surface hash active BGRA rows. Check the exact presentation grid of `index × 2,000 / 60,000` s. Repeat in a second process on the same movie. Recheck the file digest around both processes.
3. Independently walk the QuickTime [sample sizes](https://developer.apple.com/documentation/quicktime-file-format/sample_size_atom), chunk offsets, decode clock, [composition offsets](https://developer.apple.com/documentation/quicktime-file-format/composition_offset_atom) and [sync table](https://developer.apple.com/documentation/quicktime-file-format/sync_sample_atom). Resolve the presentation index from storage time plus the signed offset. Check the actual payload bytes against the native reader. Separate the coded picture slices from supplemental enhancement information (SEI). Keep the latter opaque.

**A check that initially failed.** On this Mac a compressed buffer of 20,999 bytes exposed an 81,884-byte region through the generic data interface. Hashing those regions could change the result on another read of the very same file. The [native reader](../../Tools/EncodedSamples.swift) now [copies](https://developer.apple.com/documentation/coremedia/cmblockbufferprotocol/copydatabytes%28to%3A%29) exactly the declared number of bytes. The independent walk then agreed on every saved sample. This observation concerns the study code on this host. The app's ordinary picture reader does not use that measurement path.

## What repeated

Each batch contains all six orders of the three scenarios, in separate processes. Each scenario appears twice in each position. The counts below give distinct **sequences of decoded pictures** in six encodes. The range is the count of unequal pictures over the 15 possible within-batch pairs. Those comparisons reuse the same movies.

| Scenario | Pictures | A sequences | A range | B sequences | B range | C sequences | C range |
|---|---:|---:|---:|---:|---:|---:|---:|
| Hidden stop | 240 | 1 | 0 | 6 | 20–157 | 1 | 0 |
| Phone lift | 225 | 2 | 0–82 | 5 | 0–139 | 1 | 0 |
| Delayed slide at 60 Hz | 180 | 1 | 0 | 6 | 20–119 | 1 | 0 |

- [Batch A files](Measurements/EncodeA/encode-movies.csv) and [per-picture records](Measurements/EncodeA/encode-frames.csv). The first Phone lift differed from each later one in the same 82 places. That is one contrast between two sequences. The last three columns were added by parsing the saved movies after the first run.
- [Batch B files](Measurements/EncodeB/encode-movies.csv) and [per-picture records](Measurements/EncodeB/encode-frames.csv). The parser ran during collection. The machine was also doing builds and Simulator work. Scheduling and thermal conditions were uncontrolled. We cannot assign the difference between batches to load.
- [Batch C files](Measurements/EncodeC/encode-movies.csv) and [per-picture records](Measurements/EncodeC/encode-frames.csv). In the final clean command check every scenario repeated exactly at the pixel level. Each of the 15 subsequent exports differed in its first compressed sample alone, in supplemental information.
- Every input matched at the same scenario and instant across all eighteen encodes of each scene. **11,610/11,610** records agreed across repeated native reads and with the raw payload check. A third native pass with the final `--decode` command reproduced all of the logs. Comparing each export to the first of its scenario and batch, changed coded slices coincided with changed output pixels throughout this sample. A changed SEI could leave a picture identical.
- The storage index differed from the presentation index 2,921 times in A, 2,919 times in B and 2,922 times in C, each out of 3,870 pictures. Matching by ordinal in the compressed stream would have aligned different instants.

A digest can establish a difference of one byte or a whole image. It cannot measure visibility. The comparison includes decoding and color conversion. Hashing at submission may affect writer pacing. Nothing here identifies a deterministic codec setting or establishes how another device will behave.

## The same index moved again

Batch B produced two sync maps for Hidden stop. We ran the [existing request tool](../../Tools/FrameTimingStudy.swift) on the [first](Measurements/EncodeB/requests-1.csv) and [sixth](Measurements/EncodeB/requests-6.csv) movies after seeing the maps. These were selected examples. The tool normalizes and checks the image returned at the reported time, independently of the requested index.

| At index 43, app picture 44 | Round 1 | Round 6 |
|---|---:|---:|
| Neighboring sync indices | 29, 56 | 29, 58 |
| Default request for 43/30 s | 56 | 29 |
| Zero tolerance at 1,433,333 µs | 42 | 42 |
| Zero tolerance at 43/30 s | 43 | 43 |

The two default results are 27 pictures apart. Each file still had **231 default misses**, 80 rounded misses and no rational misses in 240 requests per policy. All 1,440 images agreed with their reported times. The closest full-sync sample, with earlier ties, explained all 480 default choices here. This is an observed behavior on these files. The [app's frame reader](../Core/Rendering/MovieFrame.swift) uses the actual sample clock.

## Should we forbid frame reordering?

A [separate comparison](../../Tools/reordering-study.py) compiled the default writer and a temporary version with [frame reordering](https://developer.apple.com/documentation/videotoolbox/kvtcompressionpropertykey_allowframereordering) disabled for H.264. Each run alternated the order of the two builds across six Phone lift trials per policy. The [quality pass](../../Tools/WriterFidelity.swift) rendered each input again. Both its input and decoded hashes had to match the ones observed in the writer and reader. For one movie it pools squared error over 225 × 1280 × 720 × 3 BGR channels and computes `20 log10(255 / RMS)`. It checks alpha separately. This includes color conversion and uses no perceptual weighting.

| Run and policy | Distinct decoded sequences out of six | Median file bytes | Median PSNR, dB | Worst 8-bit channel error |
|---|---:|---:|---:|---:|
| [First](Measurements/encode-reordering.csv), default | 3 | 3,186,017 | 33.65460 | 142 |
| First, reordering disabled | 1 | 3,306,263 | 33.68236 | 135 |
| [Repeat](Measurements/EncodeB/encode-reordering.csv), default | 1 | 3,184,564 | 33.65428 | 137 |
| Repeat, reordering disabled | 1 | 3,306,263 | 33.68236 | 135 |

Disabling reordering cost **3.77% and 3.82%** in median file size. The median PSNR gain was about 0.028 dB. The default produced 165–168 samples out of presentation order in the first run. With reordering disabled that number fell to zero. The sync stride also changed from 29 to 30, decoder configuration changed and the actual bitrate differed. One default pair had only three changed storage positions and 82 different decoded pictures. Storage order alone cannot explain the changes.

**Decision.** Keep the existing setting. The second run gave a repeatable default result too. In both runs the file bytes still differed even where every decoded picture matched. The paired change in writer process time ranged from −2.399 to +1.663 s in the first run. There is no defensible speed or determinism guarantee here. This experiment is limited to Phone lift, one Mac and standard video.

## Reproduce

From the repository root, the following checks need only Python 3.10+.

```sh
python3 -BO Tools/encode-study.py
python3 -BO Tools/reordering-study.py
```

The first command checks the saved log joins, input agreement, order counts, decoded sequences and the 1,440 request results. The second checks the policy summaries and recomputes size and fidelity comparisons. These commands cannot reconstruct missing pixels. The raw movies are generated locally.

For new exports, use macOS 26 or later, Xcode and an empty working directory. The three study paths are independent of the app build. Keep the whole result folder when comparing machines.

```sh
d=$(mktemp -d)
python3 -BO Tools/encode-study.py --record "$d/repeats"
python3 -BO Tools/encode-study.py --verify "$d/repeats"
python3 -BO Tools/encode-study.py --decode "$d/repeats"
python3 -BO Tools/reordering-study.py --record "$d/order"
for i in 1 6; do
  bash Tools/stereo-scan.sh "$d/repeats/hiddenStop-$i.mov" --frame-requests > "$d/requests-$i.csv"
done
```

- `--record` uses a new directory and checks the observations during export. It can succeed with zero variation between movies.
- `--verify` reads the movie hashes and compressed sample tables, checks the identity edit, clock, dimensions, decoder configuration within each scene, full-sync map and coded data against the logs. Replacing two movies together with their whole-file digests still fails on their first differing sample.
- `--decode` additionally builds the native reader and compares a new decode. Altering a pixel digest and recomputing both log digests survived the compressed check. Only the fresh decode caught it.

The [direct parser](../../Tools/writer_atoms.py) intentionally supports the layout observed in these locally authored movies. It assumes a single AVC video track with one data atom, 32-bit chunk offsets, four-byte NAL lengths and a 60,000-unit time base. It can reject valid files with another layout. It has no role in opening a user's files. Treat the tables as consistency checks within a recorded experiment. They do not authenticate their own origin.
