# Does half-pixel stereo transfer to photographs?

**Keep the second search in the offline lab.** It finds more correspondences on eight Middlebury scenes and can return confidently wrong matches near depth changes. Two searches on the same pixels can agree on the same wrong surface. The experiment leaves the app's integer matches, ambiguity markers and depth eligibility unchanged.

## What failed

Each result is **flagged / scored**. Fewer scored points means more abstentions on the same known candidates. Compare the rows for each pair of scenes separately. The shifted trials reuse the same photographs.

| Scenes and right view | Shift right, px | Known / attempted | Integer | Combined | Both grids agree | Worst combined horizontal error, px |
|---|---:|---:|---:|---:|---:|---:|
| Sawtooth, Venus | 0 | 251 / 251 | 2 / 176 | 3 / 226 | 1 / 117 | 7.00 |
| Cones, Teddy | 0 | 197 / 203 | 0 / 6 | 0 / 12 | 0 / 6 | 0.00 |
| Cones, Teddy | 32 | 197 / 203 | 8 / 88 | 10 / 124 | 3 / 51 | 16.75 |
| Adirondack, Motorcycle | 0 | 298 / 324 | 1 / 40 | 3 / 54 | 1 / 24 | 16.77 |
| Adirondack, Motorcycle | 47, 45 | 298 / 324 | 10 / 127 | 14 / 177 | 5 / 74 | 40.20 |
| Same two, exposure changed | 47, 45 | 298 / 324 | 0 / 0 | 0 / 0 | 0 / 0 | — |
| Same two, lighting changed | 47, 45 | 298 / 324 | 1 / 3 | 1 / 5 | 0 / 0 | 16.27 |
| Jadeplant, Piano | 0 | 208 / 229 | 4 / 16 | 5 / 22 | 2 / 11 | 8.76 |
| Jadeplant, Piano | 107, 43 | 208 / 229 | 5 / 47 | 11 / 72 | 2 / 32 | 112.07 |

- At Venus (160, 230), the integer search abstained. The half grid reported 10.5 px against 4 px. On shifted Cones (407, 269) it reported 14.5 px against −2.25 px. Both correct answers were within range.
- At shifted Jadeplant (428, 26), the correct residual was −82.82 px, outside the ±35 px integer search. Both grids agreed on a positive residual, yielding +29.25 px. This is a search-range failure. Even within range, shifted Adirondack (899, 234) produced +3.75 px against −28.21 px.
- All 13 combined flags on Sawtooth, Venus and shifted Cones and Teddy touched a depth change within the 11 × 11 patch. This label uses reference data and is unavailable to the app. Suppressing ambiguous integer matches alone removed none of these integer errors. Requiring agreement discarded many correct matches and still left gross errors.
- Zero scored points under the exposure change means complete abstention. Sparse coverage varies strongly with texture, registration and lighting. These are paired diagnostics on selected scenes. They establish neither stereo-camera accuracy nor Vision Pro performance.

## Method

[Per-scene results](Measurements/phase-challenge.csv) include both grids separately, integer without ambiguous proposals, the combined rule, agreeing proposals only, and proposals unique to the half grid. The same [Swift estimator](../../Tools/StereoPhase.swift) drives the [movie experiment](../../Tools/StereoLabOracle.swift) and [image challenge](../../Tools/PhaseChallenge.swift). It reruns the full integer search on a right raster shifted left by half a pixel. Each RGB byte averages adjacent samples, rounding ties up and repeating the final column. Subtract 0.5 px from this search's disparity. Keep lone results. When both searches succeed, require equal vertical offsets and adjacent horizontal bins, take their mean and abstain on conflicts. The idea of a complementary sampling phase has precedent in [Shimizu and Okutomi](https://doi.org/10.1007/s11263-005-6878-5). This sparse acceptance rule is a separate experiment.

The 2001 and 2003 views use their supplied sampling and disparity units of 1/8 and 1/4 px. The 2014 `perfect` views use nonoverlapping 3 × 3 RGB box averages rounded to the nearest byte. Discard incomplete cells on right and bottom. Sample disparity at the native center of each cell and divide by three. Decode [PFM](https://vision.middlebury.edu/stereo/submit3/upload-format.html) bottom-up, ignoring the scale magnitude. Nonfinite floats and unknown 8-bit samples are unavailable.

- `plain` leaves the two rasters horizontally aligned as supplied. Additional `center` trials shift the right image right with black fill, cropping the far end. The 2003 shift is the rounded midpoint of the encoded range. The 2014 shift is `round(ndisp / 6)` using the scene calibration. Expected disparity is left reference disparity minus this offset. No per-point truth enters the search. `exposure` and `light` repeat the shifted trial with `im1E` and `im1L`.
- `attempted` counts all textured left candidates. `known` requires finite left disparity and an in-bounds projection into the original right raster. `accepted` counts every returned proposal including those lacking truth. `scored` is the intersection of accepted and known. Error summaries use absolute horizontal errors on scored matches, with nearest-rank P95. Empty fields mean no scored matches.
- `flagged` counts a scored match once if horizontal or vertical error exceeds 1 px, or if both reference samples bracketing the true unshifted projection are nearer by more than 1 px. The last condition suggests occlusion. A patch touches an edge when any known left reference sample differs from its center by more than 1 px. `over_integer_range` counts scored matches whose expected residual exceeds the integer radius in magnitude. These difficult cases stay in the totals. Results precede any camera calibration or depth filter.

## Reproduce on a Mac with Xcode

The runner makes no network requests. Fetch the originals in Bash from [Middlebury 2001](https://vision.middlebury.edu/stereo/data/scenes2001/) by Scharstein, Ugbabe and Szeliski, [2003](https://vision.middlebury.edu/stereo/data/scenes2003/) by Scharstein, Vandenberg-Rodes and Szeliski, and [2014](https://vision.middlebury.edu/stereo/data/scenes2014/) by Nesic, Westling, Wang, Kitajima, Krathwohl, Scharstein and Hirschmüller. Source images remain local. The tool checks every file against [SHA-256 hashes](../../Tools/phase-checksums.txt) before decoding.

```bash
set -euo pipefail
data=$(mktemp -d)
base=https://vision.middlebury.edu/stereo/data
for c in sawtooth venus; do
    mkdir "$data/$c"
    for f in im2.ppm im6.ppm disp2.pgm disp6.pgm; do
        curl -fsSL "$base/scenes2001/data/$c/$f" -o "$data/$c/$f"
    done
done
for c in cones teddy; do
    curl -fsSL "$base/scenes2003/newdata/$c/$c-png-2.zip" -o "$data/$c.zip"
    unzip -q "$data/$c.zip" -d "$data"
done
bash Tools/phase-challenge.sh "$data" --quick > "$data/quick.csv"

# Continue for the four larger 2014 scenes, approximately 250 MiB.
for c in Adirondack Motorcycle Jadeplant Piano; do
    mkdir "$data/$c"
    files=(calib.txt im0.png im1.png disp0.pfm disp1.pfm)
    if [[ $c == Adirondack || $c == Motorcycle ]]; then files+=(im1E.png im1L.png); fi
    for f in "${files[@]}"; do
        curl -fsSL "$base/scenes2014/datasets/$c-perfect/$f" -o "$data/$c/$f"
    done
done
bash Tools/phase-challenge.sh "$data" > "$data/full.csv"
diff -u BoxFieldLab/Docs/Measurements/phase-challenge.csv "$data/full.csv"
```

The checked-in CSV was produced on Apple silicon. ImageIO must deliver the expected 8-bit grayscale and RGBX PNG layouts. Different system color conversions can affect corner selection and ties.
