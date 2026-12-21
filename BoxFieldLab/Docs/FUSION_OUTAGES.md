# When optical and inertial updates both disappear

**The fallback itself can create a visible jump.** In an offline replay with 250 ms gaps in optical reports, the frozen fused estimate stepped 219.16 mm between adjacent samples while the reference point moved 10.93 mm. Both endpoints had modeled opacity of at least 0.5. The estimate had switched from inertial propagation to an older optical pose. Continuing briefly from the last supported estimate cut that worst step during the gap to 18.15 mm. The largest offset-point error still reached 519.73 mm.

This is an exploratory follow-up to the [frozen comparison](FUSION_PROTOCOL.md). All six TUM VI rooms had already been examined. The two new policies are offline controls. They do not change the application, estimator, frozen scores or release defaults. No headset, camera-to-display latency or human perception was measured.

## What was measured

The optical reference and IMU describe the **same moving body** in the [TUM VI dataset](https://arxiv.org/abs/1804.06120). Axes and clocks use the dataset's offline calibration, including rate-based synchronization. Optical reports arrive 40 ms late and IMU reports 5 ms late in this simulation. A virtual point sits 81 mm along local +Y. Position at the origin, orientation and motion of the offset point are different quantities.

The table uses rooms 4–6, clean optical reports, the 1.25 s schedule and 250 ms optical gaps. The replay omits the last 100 ms of IMU samples in each source second. All four policies had outputs at all 5,552 scheduled gap queries. The last column measures **estimated point displacement** between adjacent queries when both had modeled opacity of at least 0.5.

| Policy | Point RMS (mm) | Point P95 (mm) | Origin RMS (mm) | Angle RMS (°) | Peak step (mm) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Adaptive optical | 105.22 | 221.63 | 111.93 | 11.44 | 18.15 |
| Frozen Kalman carry | 63.84 | 141.45 | 67.98 | 6.22 | 219.16 |
| Cache | 53.81 | 113.65 | 56.89 | 4.94 | 19.38 |
| Bounded coast | 49.05 | 93.42 | 51.66 | 4.18 | 18.15 |

The optical-only policy can move very little while being far from the target. A smooth trajectory alone gives weak evidence of registration accuracy. With the same optical gaps and uninterrupted IMU, carry gave 2.525 mm point RMS. An isolated +0.06 rad/s gyro X bias raised it to 2.581 mm and an isolated +0.25 m/s² accelerometer X bias raised it to 7.223 mm. All three fused policies agreed on these gap queries.

### Where the improvement comes from

The frozen observer falls back to Adaptive when IMU coverage is insufficient. Cache retains the last successful fused result at an actual IMU arrival for the **same accepted optical timestamp**. Coast takes a finite difference between the last two such arrivals at most 12 ms apart. It extends translation in world axes and a shortest-arc right rotation in body axes. The horizon is 80 ms, with 3 m/s and 5 rad/s rate caps and 45 mm and 0.1 rad displacement caps. After reaching a cap the estimate stays bounded. One valid support point gives a hold. With no matching support, both policies retain the original fallback. A new optical timestamp invalidates support. Neither policy prolongs the 750 ms optical lifetime.

The cache updates only on delivered IMU events. It cannot read the scoring poses, learn the future gap duration or update itself from display samples. The two arrival estimates can include the observer's existing short IMU tail extrapolation. No new evidence is created by substituting a pose.

- **Coverage.** Of 1,229 fallback queries, 719 had matching support and 510 did not. The latter include cases where the IMU failed before the new optical anchor had any support. At 34 transitions into fallback with the same source and high modeled opacity, worst point steps were 219.16 mm for carry, 19.38 mm for cache and 12.13 mm for coast. The maximum over all high-opacity gap pairs for coast was 18.15 mm.
- **Individual losses.** Cache improved point error by more than 1 mm on 460 of the 719 substitutions but worsened it by more than 1 mm on 250. Holding an older supported estimate can move backward relative to a more recent extrapolation. Coast improved all 719 relative to frozen carry, yet worsened five relative to cache by more than 1 mm. The largest excess over cache was 2.40 mm. In the synthetic control a sudden hidden stop costs coast 45 mm against holding still.
- **Return.** In the first 100 ms after each scheduled gap, point RMS was 25.87, 25.65 and 24.93 mm for carry, cache and coast. The peak remained 533.92 mm. Of 185 first observed returns, 184 had adjacent predecessors. Origin velocity error on these transitions fell from 12.95 to 10.05 to 9.21 m/s RMS. Its peak remained 57.78 m/s. These are finite differences of estimated positions relative to reference motion. Abrupt correction can produce a large apparent velocity even during a fade.
- **Whole replay.** Over 134,859 paired queries out of 134,874 scheduled across three runs, point RMS was 13.80, 11.90 and 10.98 mm. Without added optical gaps, the IMU outage alone gave 3.413, 3.404 and 3.377 mm over 44,953 of 44,958 queries. Only seven substitutions were possible in that control.

### Sensitivity and failure limits

| Overlapping outages | Paired gap queries | Carry RMS (mm) | Cache RMS (mm) | Coast RMS (mm) | Coast peak (mm) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Rooms 1–3, 250 ms | 5,771 / 5,771 | 84.46 | 66.02 | 58.99 | 478.75 |
| Rooms 4–6, 250 ms | 5,552 / 5,552 | 63.84 | 53.81 | 49.05 | 519.73 |
| Rooms 4–6, 250 ms, shifted by 450 ms | 5,522 / 5,522 | 62.78 | 50.78 | 46.67 | 325.88 |
| Rooms 4–6, 250 ms, noisy optical | 5,552 / 5,552 | 64.64 | 54.63 | 49.91 | 519.74 |
| Rooms 4–6, 700 ms | 15,489 / 15,499 | 229.88 | 170.20 | 159.96 | 1,245.53 |
| Rooms 4–6, 900 ms | 15,716 / 19,933 | 234.81 | 173.85 | 163.55 | 1,272.33 |

At 700 ms, coast improved 5,578 of 5,654 replacements by more than 1 mm versus carry and worsened 66 by more than 1 mm. The largest excess was 20.19 mm. At 900 ms, 4,217 gap queries had no paired estimate. No first return had an adjacent visible predecessor. An empty relock statistic means **no measurement**. Long gaps expose the limits of both extrapolation and coverage.

Across 40 overlapping-outage configurations, coast improved gap point RMS over carry in all 40. Peak point error stayed unchanged in 16. Peak high-opacity step in the return window stayed unchanged in all 40. The cache-only policy slightly increased return P95 in one case, from 48.25 to 48.31 mm for clean rooms 1–3 with 700 ms gaps on the 1.25 s schedule. These are correlated sensitivity checks over repeated recordings, with shared motion and noise. They supply no independent success probability.

For a real experience, preserve the distinction between a supported pose, a short fallback and an expired track. Validate disappearance and relock on hardware before exposing this policy. [Apple's object tracking discussion](https://developer.apple.com/videos/play/wwdc2026/283/) distinguishes display-aligned and metric poses and describes spatial accessories with rigidly attached IMUs. A headset's own IMU cannot supply the rate of a separately moving object.

## Reproduce and audit

Use all twelve unmodified numeric files from the [pinned mirror](https://github.com/BahMoh/TUMVI-IMU-only-Dataset-room1-to-room6/tree/f5538aff424124096727abfa8fa9cb9f0ca034cf) in a single folder. [The loader](../../Tools/TUMVisualInertial.swift) checks hashes. On macOS from the repository root, set `DATA_DIR` to that folder.

```bash
bash Tools/fusion.sh --check
bash Tools/fusion.sh "$DATA_DIR" --outages > /tmp/fieldanchor-outages.csv
cmp /tmp/fieldanchor-outages.csv BoxFieldLab/Docs/Measurements/fusion-outages.csv
```

[Implementation](../../Tools/FusionOutages.swift) · [992 result rows](Measurements/fusion-outages.csv) · [Frozen baseline](Measurements/fusion.csv) · [Frozen tails](Measurements/fusion-tails.csv)

- **Schedules.** For each base of 1.25 or 1.70 seconds, run the same trajectory three times with start offsets of 0, 2 and 4 seconds. Every 6.1 seconds from each start withhold optical source reports in the half-open gap. This rotates relative phase against the one-second IMU outage. The zero-gap control runs only once. The noisy copy uses the frozen per-room seeds, 2 mm per position axis and 0.25° per component of the local rotation vector. The 250 ms cases include isolated bias and bias-plus-outage conditions. All lengths include nominal and nominal-plus-outage conditions.
- **Windows.** Query at recorded reference timestamps from one second onward. `gap` follows the scheduled optical gap shifted by delivery delay. `return` covers the next 100 ms including waits for an accepted correction. `all` covers every scheduled query, including both windows. Natural reference holes supply no scoring timestamps. Repeated runs are pooled by query count. P95 uses nearest rank.
- **Masks.** `paired` requires all three original optical filters to have a pose and includes fading and fallback estimates. `missing` is the unpaired count. `carry_fallback` and `no_cache` describe the common evidence regardless of output policy. `held` and `secant` count actual substitutions. The better and worse columns count changes in absolute point error exceeding 1 mm on substituted samples only, against carry or cache as named. Peak loss is the largest positive excess in mm, floored at zero. Blank cells have no applicable comparison.
- **Transitions.** `adjacent` requires the preceding paired query within 12 ms, even across a window boundary. `bright` requires modeled opacity ≥0.5 at both ends. `bright_onsets` further restricts these to switches into fallback with the same optical source. `step` uses bright pairs and `onset` uses bright onsets. `truth_at_peak_mm` is reference displacement at the peak bright step. `waiting` counts paired return-window queries still using a pre-gap source. `resumed` counts first observed post-gap sources in that window. `linked` counts resumed queries with an adjacent predecessor. `velocity` uses adjacent pairs and `relock` uses linked returns.
- **Checks.** The optimized CLI checks quaternion signs and order, movement bounds, missing time, source changes, expiration, a hidden stop and exact equality under sparse versus dense queries. It compares the single-carry sampling path to the original multi-method output. The complete baseline and tail CSVs were regenerated byte-for-byte during this study.
