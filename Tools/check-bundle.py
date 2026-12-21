#!/usr/bin/env python3
"""Check a built FieldAnchor app against this checkout, without launching it."""
import argparse
import filecmp
import os
import plistlib
from pathlib import Path

PROJECT = Path(__file__).resolve().parents[1] / "BoxFieldLab"
MEDIA = PROJECT / "Docs/Media"
PRIVACY = Path("PrivacyInfo.xcprivacy")
MOVIE = Path("Solar-Lunar.mov")
PHOTO = Path("Solar-Lunar-121.heic")
MOTION = Path("Slide-60.mov")


def check(ok, problem):
    if not ok:
        raise ValueError(problem)


def read_plist(path):
    with path.open("rb") as stream:
        return plistlib.load(stream)


def same(source, packaged):
    check(filecmp.cmp(source, packaged, shallow=False), f"Packaged bytes differ from {source.name}")


def verify(app, lab=None):
    check(app.is_dir() and app.suffix == ".app", f"Expected a built .app at {app}")
    mac = (app / "Contents").is_dir()
    root = app / "Contents" if mac else app
    resources = root / "Resources" if mac else root
    info = read_plist(root / "Info.plist")
    check(info["CFBundleDisplayName"] == "FieldAnchor", "Unexpected app")
    binary = (root / "MacOS" if mac else root) / info["CFBundleExecutable"]
    check(binary.is_file() and os.access(binary, os.X_OK), "Missing application executable")

    declared = read_plist(resources / PRIVACY)
    check(declared == read_plist(PROJECT / "Resources" / PRIVACY), "Unexpected privacy manifest")
    reasons = declared["NSPrivacyAccessedAPITypes"]
    check(any(item["NSPrivacyAccessedAPIType"] == "NSPrivacyAccessedAPICategoryFileTimestamp" and
              set(item["NSPrivacyAccessedAPITypeReasons"]) == {"3B52.1", "C617.1"} for item in reasons),
          "Check file timestamp declarations")

    # The motion lab is independent of the optional stereo assets on Mac.
    same(MEDIA / MOTION, resources / MOTION)
    if mac:
        check((resources / "FieldAnchor.icns").stat().st_size > 0, "Empty app icon")
        if lab is not None:
            same(lab, resources / MOVIE)
        elif (resources / MOVIE).exists():
            lab = resources / MOVIE
    else:
        check(lab is None, "The visionOS target uses the published calibration files")
        check(info["DTPlatformName"] in ("xros", "xrsimulator"), "Unexpected target platform")
        check(info["NSWorldSensingUsageDescription"].strip(), "Missing world sensing purpose")
        check(info["UIApplicationSceneManifest"]["UIApplicationSupportsMultipleScenes"] is True,
              "Additional studio windows disabled")
        for rel in ["ReferenceObjects/" + kind + ".referenceObject" for kind in ("Box", "Keyboard", "Phone")] + [
                "EffectAssets/demo_static_trim/ParticleField.usdz"]:
            same(PROJECT / "Resources" / rel, resources / rel)
        lab = MEDIA / MOVIE
        same(lab, resources / MOVIE)

    if lab is not None and filecmp.cmp(lab, MEDIA / MOVIE, shallow=False):
        same(MEDIA / PHOTO, resources / PHOTO)
        mode = "published stereo movie and saved HEIC"
    else:
        check(not (resources / PHOTO).exists(), "Photo cannot be paired with a missing or alternate movie")
        mode = "alternate stereo movie" if lab else "no stereo movie"
    print(f"PASS. {'macOS' if mac else info['DTPlatformName']} resources, metadata, privacy manifest, motion lab, {mode}.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--with-lab", type=Path, help="Also require this exact movie in a Mac demo bundle.")
    args = parser.parse_args()
    try:
        verify(args.app, args.with_lab)
    except (OSError, KeyError, TypeError, ValueError, plistlib.InvalidFileException) as error:
        parser.error(str(error))
