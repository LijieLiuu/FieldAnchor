# Third-Party Notices

## Benchmark data

The optical motion results use the [TUM RGB-D benchmark](https://cvg.cit.tum.de/data/datasets/rgbd-dataset) by J. Sturm, N. Engelhard, F. Endres, W. Burgard and D. Cremers, IROS 2012. The data are available under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). The [motion study](MOTION.md) identifies the six Freiburg 1 recordings and explains the coordinate changes, simulated schedule, perturbations and virtual attachment. Generated clips include a separate credit file.

The photographed stereo measurements use [Middlebury 2001](https://vision.middlebury.edu/stereo/data/scenes2001/) Sawtooth and Venus, created by Daniel Scharstein, Padma Ugbabe and Rick Szeliski. See the [study and citation](BENCHMARKS.md#photographed-stereo-scenes). The repository contains numerical results. Original motion and image data are obtained separately.

The [inertial study](FUSION_RESULTS.md) and [outage experiment](FUSION_OUTAGES.md) use room sequences 1–6 from [The TUM VI Benchmark for Evaluating Visual-Inertial Odometry](https://arxiv.org/abs/1804.06120) by David Schubert, Thore Goll, Nikolaus Demmel, Vladyslav Usenko, Jörg Stückler and Daniel Cremers, IROS 2018. The [pinned mirror](https://github.com/BahMoh/TUMVI-IMU-only-Dataset-room1-to-room6/tree/f5538aff424124096727abfa8fa9cb9f0ca034cf) supplied the optical and IMU tables. The repository contains derived measurements and the evaluation code.

The [subpixel](PHASE_VALIDATION.md) and [photometric](PHOTOMETRIC_STUDY.md) studies also use [Middlebury 2003](https://vision.middlebury.edu/stereo/data/scenes2003/) and [Middlebury 2014](https://vision.middlebury.edu/stereo/data/scenes2014/). The studies identify the scenes, authors and resolution changes. No source photographs or disparity maps are bundled.

Apple's [custom spatial video compositor sample](https://developer.apple.com/documentation/avfoundation/processing-spatial-video-with-a-custom-video-compositor) supplied an independent camera movie for timing and image quality checks. Only results are included. The distributed [Solar & Lunar](STEREO_LAB.md) files use original synthetic imagery rendered by [MakeStereoLab](../../Tools/MakeStereoLab.swift).

## Box.referenceObject

This project bundles a box reference object derived from:

- Repository: `robomex/visionOS-2-Object-Tracking-Demo`
- URL: `https://github.com/robomex/visionOS-2-Object-Tracking-Demo`
- License: MIT
- Copyright: Copyright (c) 2024 Tony Morales

MIT License

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
