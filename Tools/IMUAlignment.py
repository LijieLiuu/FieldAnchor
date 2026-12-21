#!/usr/bin/env python3
"""Recompute the TUM VI development alignment checks. See IMU_ALIGNMENT.md."""
import argparse
import csv
import hashlib
import io
from pathlib import Path

import numpy as np

GRAVITY = np.array([0., 0., -9.81])
TABLES = Path(__file__).resolve().parents[1] / "BoxFieldLab/Docs/Measurements"
# Exact numeric extracts from the first three rooms only, IMU then mocap.
PINS = [
    ("6a5b3f5e526677a419d5f9d066c7f52ec1edd6efab0d69631e532bcb0b829f88",
     "959bd51462d7f3ef6b1bac712ece7e6d6ab46f73679b22d8801aa38e1ed51a36"),
    ("b56ed08007e58f39b2cf6b4338f7986841e57bf0310b5b37a67df6ad3cdcb074",
     "3d643bdb76a6cab7f9f7d948423f46f932e980b82f6479dc4a478a9bec7c5915"),
    ("638df54d69deccfdbe6e1b616976a1d73c9ebf39047f647f32f3a11d85d36293",
     "6a130c96939edb052c9f33245681dd9cdef8f9020fe028f22837f196728fd08d"),
]


def read(path, digest):
    if not path.is_file():
        raise ValueError(f"Missing file {path}")
    with path.open("rb") as f:
        data = f.read(4_000_001)
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f"Expected unmodified extract {path}")
    return np.loadtxt(io.BytesIO(data), delimiter=",", skiprows=1)


def ticks(seconds):
    return (np.sign(seconds) * np.floor(np.abs(seconds) * 1e6 + .5)).astype(np.int64)


def rms(v):
    return np.sqrt(np.mean(np.sum(v * v, axis=1)))


def corr(a, b):
    return np.diag(np.corrcoef(a.T, b.T)[:3, 3:])


def rotate(q, v):
    axis = q[:, :3]
    return v + 2 * np.cross(axis, np.cross(axis, v) + q[:, 3:] * v)


def integral(stamp, sample, twice=False):
    """Exact first or second primitive of the linear spline at arbitrary times."""
    times = stamp[:, None] * 1e-6
    h = np.diff(times, axis=0)
    slope = np.diff(sample, axis=0) / h

    def cumulative(x):
        return np.vstack([np.zeros(3), np.cumsum(x, axis=0)])

    first = cumulative(h * (sample[:-1] + h * slope / 2))
    if twice:
        second = cumulative(h * (first[:-1] + h * (sample[:-1] / 2 + h * slope / 6)))

    def evaluate(t):
        k = np.searchsorted(stamp, t, side="right") - 1
        if k.min() < 0 or k.max() >= len(h):
            raise ValueError("Missing IMU bracket")
        u = t[:, None] * 1e-6 - times[k]
        if twice:
            return second[k] + u * (first[k] + u * (sample[k] / 2 + u * slope[k] / 6))
        return first[k] + u * (sample[k] + u * slope[k] / 2)
    return evaluate


def rates(room, t, q, g, gyro):
    dt = t[6:] - t[:-6]
    keep = (abs(dt - 50_000) <= 3) & (t[:-6] >= g[0] + 20_000) & (t[6:] <= g[-1] - 20_000)
    i = np.flatnonzero(keep)
    a, b, width = q[i], q[i + 6], dt[i, None] * 1e-6
    # Shortest log of inverse(a) * b in the initial body frame. XYZW.
    v = a[:, 3:] * b[:, :3] - b[:, 3:] * a[:, :3] - np.cross(a[:, :3], b[:, :3])
    w = np.sum(a * b, axis=1, keepdims=True)
    n = np.linalg.norm(v, axis=1, keepdims=True)
    body = v * np.copysign(2 * np.arctan2(n, abs(w)), w) / np.maximum(n, 1e-16) / width
    area = integral(g, gyro)

    def mean_rate(lag):
        return (area(t[i + 6] + lag) - area(t[i] + lag)) / width

    def centered(lag):
        d = mean_rate(lag) - body
        return rms(d - d.mean(axis=0))

    # Report an offline best lag. All other fields use the supplied timing.
    best = min(range(-15_000, 15_001, 250), key=centered)
    raw = mean_rate(0)
    error = raw - body
    row = [room, len(i), best, *corr(body, raw), rms(body), rms(error), centered(0),
           rms(raw + body), rms(raw - rotate(a, body)), *error.mean(axis=0), *error.std(axis=0)]
    # Stress each assumption separately. Rotate row vectors +15° about local Z.
    turn = np.pi / 12
    c, s = np.cos(turn), np.sin(turn)
    rotated = raw @ [[c, s, 0], [-s, c, 0], [0, 0, 1]]
    return row, [rms(mean_rate(-10_000) - body), rms(mean_rate(10_000) - body), rms(rotated - body)]


def acceleration(t, p, q, g, force):
    # Shortest SLERP at each IMU sample. NumPy sinc uses angles in units of pi.
    i = np.clip(np.searchsorted(t, g, side="right") - 1, 0, len(t) - 2)
    u = np.clip((g - t[i]) / (t[i + 1] - t[i]), 0, 1)[:, None]
    a, b = q[i], q[i + 1]
    dot = np.sum(a * b, axis=1, keepdims=True)
    angle = np.arccos(np.minimum(1., abs(dot))) / np.pi
    interpolated = ((1 - u) * np.sinc((1 - u) * angle) * a
                    + u * np.sinc(u * angle) * np.where(dot < 0, -b, b)) / np.sinc(angle)
    dt = np.diff(t)
    missing = (dt < 8_250) | (dt > 8_400)
    gaps = np.r_[0, np.cumsum(missing)]
    # Apply gravity before integrating twice to keep positions small. Earlier
    # motion contributes only an affine term which cancels in the secant difference.
    world = rotate(interpolated, force) + GRAVITY
    world[missing[i] | (g < t[0]) | (g > t[-1])] = 0
    position = integral(g, world, twice=True)
    for n in (6, 12, 30, 60):
        j = np.arange(n + 1, len(t) - n - 1)
        j = j[(gaps[j + n + 1] == gaps[j - n - 1]) & (t[j - n] > g[0]) & (t[j + n] < g[-1])]
        left = (t[j] - t[j - n])[:, None] * 1e-6
        right = (t[j + n] - t[j])[:, None] * 1e-6

        def change(x, y, z):
            return 2 * ((z - y) / right - (y - x) / left) / (left + right)

        measured = change(position(t[j - n]), position(t[j]), position(t[j + n]))
        yield n, change(p[j - n], p[j], p[j + n]), measured - GRAVITY


def stats(label, optical, force):
    gravity = optical - force
    residual = gravity - GRAVITY
    mag = np.sort(np.linalg.norm(residual, axis=1))
    a, f = optical - optical.mean(axis=0), force - force.mean(axis=0)
    slopes = (a * f).sum(axis=0) / (f * f).sum(axis=0)
    return [label, len(a), *gravity.mean(axis=0), *slopes, (a * f).sum() / (f * f).sum(),
            *corr(a, f), rms(optical), rms(residual), mag[int(np.ceil(.95 * len(a))) - 1], mag[-1],
            rms(a - f), rms(a + f)]


def verify(name, header, rows):
    with (TABLES / name).open(newline="") as f:
        expected = list(csv.reader(f, strict=True))
    if len(expected) != len(rows) + 1 or expected[0] != header.split():
        raise ValueError(f"{name} unexpected header or row count")
    keys = 3 if name == "vi-axes.csv" else 2  # Require exact counts and integer offsets.
    for actual, saved in zip(rows, expected[1:]):
        if len(saved) != len(actual) or saved[:keys] != list(map(str, actual[:keys])):
            raise ValueError(f"{name} unexpected identifier, count, offset or width at {actual[0]}")
        for key, a, b in zip(expected[0][keys:], actual[keys:], saved[keys:]):
            if not np.isclose(a, float(b), atol=1e-7, rtol=0):
                raise ValueError(f"{name} row {actual[0]} {key} expected {b}, got {a}")


def run(directory):
    axes, accel, pooled, controls = [], [], {}, []
    for room, (imu_hash, pose_hash) in enumerate(PINS, start=1):
        base = f"dataset-room{room}_512_16"
        imu = read(directory / (base + ".csv"), imu_hash)
        pose = read(directory / (base + "_gt.csv"), pose_hash)
        t, g = ticks(pose[:, 0] - pose[0, 0]), ticks(imu[:, 0] - pose[0, 0])
        if np.min(np.diff(t)) <= 0 or np.min(np.diff(g)) < 2000 or np.max(np.diff(g)) > 8000:
            raise ValueError("Unexpected timestamps or IMU gap")
        q = pose[:, 4:] / np.linalg.norm(pose[:, 4:], axis=1, keepdims=True)
        row, stress = rates(room, t, q, g, imu[:, 1:4])
        axes.append(row)
        controls.append([room, row[1], *stress])
        p = pose[:, 1:4] - pose[0, 1:4]
        for n, a, f in acceleration(t, p, q, g, imu[:, 4:]):
            accel.append(stats(f"room{room}_{n/120:.2f}", a, f))
            pooled.setdefault(n, []).append((a, f))
    for n, parts in pooled.items():
        accel.append(stats(f"pool_{n/120:.2f}", *(np.vstack(x) for x in zip(*parts))))
    verify("vi-axes.csv", "room windows offset_us corr_x corr_y corr_z rms_body rms_error rms_centered "
           "rms_negative rms_world mean_x mean_y mean_z std_x std_y std_z", axes)
    verify("vi-accel.csv", "case N gx gy gz ax ay az scale rx ry rz change_rms residual_rms "
           "residual_p95 residual_max corrected_rms wrong_sign", accel)
    verify("vi-gyro-controls.csv", "room windows gyro_minus10ms_rad_s gyro_plus10ms_rad_s "
           "gyro_plus15deg_z_rad_s", controls)
    print(f"Verified {len(axes)} gyro, {len(accel)} acceleration and {len(controls)} perturbation rows.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tum_vi_dir", type=Path)
    try:
        run(parser.parse_args().tum_vi_dir)
    except (OSError, ValueError, csv.Error) as error:
        parser.error(str(error))
