#!/usr/bin/env python3
"""Synthetic covariance control, independent of the app and recorded data.

Run with Python 3 and NumPy. Every row reuses the same random draws.
This checks ideal innovations before any censoring, clipping or gate.
"""
import csv
import math
import sys

import numpy as np


TRACKS, STEPS = 1024, 240
SIGMA = 0.002  # observer's position standard deviation, metres per axis
DENSITY = 0.01  # observer's white acceleration density, m²/s³


def simulate(sigma, density, ar):
    rng = np.random.Generator(np.random.PCG64(740201))
    intervals = rng.choice([1 / hz for hz in (120, 90, 60, 30, 15)], size=STEPS)
    position = np.zeros((TRACKS, 3))
    velocity = rng.normal(size=position.shape)
    noise = rng.normal(size=position.shape)
    estimate = position + sigma * noise
    rate = np.zeros_like(estimate)
    covariance = np.diag([SIGMA**2, 1.0])
    residuals = []
    for h in intervals:
        # The second independent draw supplies the Brownian bridge variance.
        dv = math.sqrt(density * h) * rng.normal(size=position.shape)
        dp = h * dv / 2 + math.sqrt(density * h**3 / 12) * rng.normal(size=position.shape)
        position += velocity * h + dp
        velocity += dv
        noise = ar * noise + math.sqrt(1 - ar**2) * rng.normal(size=position.shape)
        measured = position + sigma * noise

        # Joseph update in SI units. All tracks share the same irregular clock.
        transition = np.array([[1, h], [0, 1]])
        process = DENSITY * np.array([[h**3 / 3, h**2 / 2], [h**2 / 2, h]])
        prior = transition @ covariance @ transition.T + process
        variance = prior[0, 0] + SIGMA**2
        gain = prior[:, 0] / variance
        left = np.eye(2) - np.outer(gain, [1, 0])
        covariance = left @ prior @ left.T + SIGMA**2 * np.outer(gain, gain)
        estimate += h * rate
        innovation = measured - estimate
        residuals.append(innovation / math.sqrt(variance))
        estimate += gain[0] * innovation
        rate += gain[1] * innovation

    z = np.stack(residuals)
    nis = (z**2).sum(axis=2)
    x, y = z[:-1], z[1:]  # never pair observations from different tracks
    xy, xx, yy = (x * y).sum(), (x**2).sum(), (y**2).sum()
    pairs = TRACKS * (STEPS - 1)
    a95 = int((nis > 7.814727903251179).sum())
    a99 = int((nis > 11.344866730144373).sum())
    return [nis.size, nis.sum(), a95, a99, pairs, xy, xx, yy,
            nis.mean(), a95 / nis.size, a99 / nis.size, xy / math.sqrt(xx * yy)]


def main():
    out = csv.writer(sys.stdout, lineterminator="\n")
    out.writerow("condition,position_sigma_m,acceleration_density_m2_s3,measurement_ar1,"
                 "updates,nis_sum,above95,above99,lag_pairs,lag_xy,lag_xx,lag_yy,"
                 "mean_nis,fraction_above95,fraction_above99,lag1".split(","))
    for name, sigma, density, ar in [
        ("matched", SIGMA, DENSITY, 0.0),
        ("halfPositionNoise", SIGMA / 2, DENSITY, 0.0),
        ("doublePositionNoise", SIGMA * 2, DENSITY, 0.0),
        ("tenfoldProcessDensity", SIGMA, DENSITY * 10, 0.0),
        ("correlatedMeasurements", SIGMA, DENSITY, 0.65),
    ]:
        result = simulate(sigma, density, ar)
        out.writerow([name, sigma, density, ar, *result])
        if name == "matched":
            # Broad numerical controls for the fixed simulation seed only.
            expected = (3, 0.05, 0.01, 0)
            limits = (0.03, 0.003, 0.002, 0.01)
            if not all(abs(a - b) < tol for a, b, tol in zip(result[-4:], expected, limits)):
                raise SystemExit("Matched innovations failed the reference control")


if __name__ == "__main__":
    main()
