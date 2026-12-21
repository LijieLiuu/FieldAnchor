# Can the other matches expose a wrong depth?

**Keep this check in the lab.** A patch in a repeating pattern can accidentally cancel a brightness change between eyes. A pair-wide exposure estimate catches many of these deliberately planted failures. On twelve photographed scenes, it caught only one flagged correspondence while withholding thirteen unflagged ones. The app's rendered views use the same exposure. These results leave its integer correspondences, numerical depth labels and scan summaries unchanged.

## The experiment

The [offline estimator](../../Tools/StereoPhotometric.swift) operates on the current eligible integer matches. For synthetic planes and FieldAnchor spatial photos, it starts with the app's full depth eligibility rule. For Middlebury photographs it uses only horizontal disparity above one pixel, vertical magnitude at most one pixel and no ambiguity flag. There is no FieldAnchor camera model for these photographs.

1. Skip the check if fewer than ten eligible matches remain. On each 11 × 11 patch, regress right gray on left gray with an intercept. Retain slopes in [0.5, 2] from left patches whose intensity standard deviation is at least eight levels. Use their median as the pair gain, or unity if fewer than ten slopes qualify.
2. For each match, compute the nine signed differences `right − gain × left` around the center. Call their median the local offset. Estimate the common offset as the median of these local offsets.
3. Set a tolerance equal to the larger of two gray levels and three times the [scaled median absolute deviation](https://www.itl.nist.gov/div898/software/dataplot/refman2/auxillar/mad.htm) of the local offsets. Withhold a label only when its offset differs from the common offset by more than the tolerance and the nine local differences have an unscaled median absolute deviation within the tolerance.

The thresholds are empirical. The check assumes enough matches support a common exposure model. Local lighting, compression, motion across depth boundaries or a dominant set of false matches can break that assumption. An unflagged match has no implied probability of correctness.

## Controlled results

The [450 generated pairs](Measurements/photometric-truth.csv) reuse the [two-plane generator](../../Tools/StereoTruth.swift). A wrong numerical label differs from the known plane distance by more than 1 µm. A label is either kept or withheld. Neither shift nor distance is refined. The transfer runs use fresh seeds and add 960 and 1600 px widths to 320, 640, 1280 and 1920 px. They test the same scene generator.

| Texture | Original 180, wrong before → after | Original correct lost | Transfer 270, wrong before → after | Transfer correct lost |
|---|---:|---:|---:|---:|
| Repeats with a brightness offset | 135 → 0 | 0 | 171 → 0 | 1 |
| Diagonal repeats | 20 → 0 | 0 | 16 → 0 | 0 |
| Mixed exposures and uneven lighting | 189 → 93 | 1 | 164 → 91 | 1 |
| Staggered repeats with sensor noise | 0 → 0 | 4 | 0 → 0 | 13 |
| Distinct texture with noise | 0 → 0 | 0 | 0 → 0 | 2 |
| Woven repeats | 0 → 0 | 0 | 0 → 0 | 1 |
| Other patterns and vertical controls | 0 → 0 | 0 | 0 → 0 | 0 |
| **Total** | **344 → 93** | **5 of 56,182** | **351 → 91** | **18 of 84,773** |

Every remaining wrong label here occurred at 320 px under mixed exposures. The two vertical controls had no eligible labels. Multiple matches within each image share a scene, exposure and texture. These totals describe the selected inputs.

## Transfer to photographs

The [photographic results](Measurements/photometric-scenes.csv) follow the [phase challenge's reference projection and error rules](PHASE_VALIDATION.md). Each entry below reports **flagged / scored**. A flag means absolute error above one pixel on either axis or two nearer right reference samples. Unknown points are excluded from scoring, with counts preserved separately. Recentered trials reuse the original photographs.

| Inputs | Original | After check |
|---|---:|---:|
| Original eight scenes, no translation | 5 / 233 | 5 / 228 |
| Six of those scenes, right view recentered | 12 / 114 | 12 / 113 |
| Adirondack and Motorcycle, recentered and exposure changed | 0 / 0 | 0 / 0 |
| Same two, recentered and lighting changed | 0 / 1 | 0 / 1 |
| Playroom, Pipes, Recycle and Shelves, no translation | 1 / 67 | 1 / 65 |
| Same four, right view recentered | 12 / 94 | 11 / 88 |

The recentered Pipes case still has a 63.70 px horizontal error. The zero-coverage exposure row means the matcher abstained. These sparse samples provide no evidence of a general cure for occlusion or wrong surfaces.

For [219 locally encoded and decoded FieldAnchor HEIC pairs](Measurements/photometric-heic.csv), the check retained 3,860 of 3,950 labels. It removed one to three labels in 60 pairs. None lost every label. The renders have no independent per-pixel reference in this experiment, so their error columns are blank. This measures coverage on macOS. It does not establish camera or headset accuracy.

## Reproduce

Run from the repository root on a Mac with Xcode. The second command also needs the native HEIC encoder.

```bash
results=$(mktemp -d)
bash Tools/stereo-benchmark.sh --photometric > "$results/photometric-truth.csv"
bash Tools/stereo-benchmark.sh --photometric-heic > "$results/photometric-heic.csv"
```

For the photographs, start with the full local data folder from [the phase challenge](PHASE_VALIDATION.md). In Bash, keep its `data` variable and add four more [Middlebury 2014](https://vision.middlebury.edu/stereo/data/scenes2014/) perfect-calibration scenes. The tool validates the original files against [SHA-256 hashes](../../Tools/phase-checksums.txt).

```bash
set -euo pipefail
base=https://vision.middlebury.edu/stereo/data/scenes2014/datasets
for c in Playroom Pipes Recycle Shelves; do
    mkdir "$data/$c"
    for f in calib.txt im0.png im1.png disp0.pfm disp1.pfm; do
        curl -fsSL "$base/$c-perfect/$f" -o "$data/$c/$f"
    done
done
bash Tools/phase-challenge.sh "$data" --photometric > "$results/photometric-scenes.csv"
for f in "$results"/photometric-*.csv; do
    diff -u "BoxFieldLab/Docs/Measurements/$(basename "$f")" "$f"
done
```

System codec and color conversion changes can affect results. Keep native HEIC counts separate from reference-labeled tests.
