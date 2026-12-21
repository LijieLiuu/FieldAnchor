"""Build or verify the offline presentation of the original discovery pair."""

import base64
import hashlib
import json
from pathlib import Path

TEMPLATE = Path(__file__).with_name("viewer.html.in")
SLOT = "__EVIDENCE__"
LENGTH = 240


def require(ok, message):
    if not ok:
        raise ValueError(message)


def render(data):
    template = TEMPLATE.read_text(encoding="utf8")
    evidence = json.dumps(data, ensure_ascii=True, separators=(",", ":"))
    require(template.count(SLOT) == 1 and "<" not in evidence, "Unexpected viewer markup")
    return template.replace(SLOT, evidence).encode("utf8")


def edition(clips, read):
    """Deduplicate by bytes but bind every file and index in the preview record."""
    thumbnails = {}
    page = {}
    rows = ["export,index,jpegSHA256"]
    for name, clip in clips.items():
        ids = []
        for i in range(LENGTH):
            jpeg = read(name, i)
            require(jpeg.startswith(b"\xff\xd8") and jpeg.endswith(b"\xff\xd9"),
                    f"Expected JPEG at {name} {i}")
            ids.append(thumbnails.setdefault(jpeg, len(thumbnails)))
            rows.append(f"{name},{i},{hashlib.sha256(jpeg).hexdigest()}")
        page[name] = dict(clip, images=ids)
    page["frames"] = [base64.b64encode(j).decode("ascii") for j in thumbnails]
    return render(page), ("\n".join(rows) + "\n").encode("ascii")


def build(clips, directories, folder):
    """Draw the recorded decisions even if local thumbnail defaults differ."""
    def picture(name, i):
        return (directories[name] / f"{i}.jpg").read_bytes()

    html, receipt = edition(clips, picture)
    for name, data in (("Frame-43.html", html), ("previews.csv", receipt)):
        with (folder / name).open("xb") as stream:
            stream.write(data)


def verify(clips, viewer, receipt):
    """Do not execute any script. Reconstruct the document using the checked template."""
    html = viewer.read_bytes()
    prefix, suffix = TEMPLATE.read_text(encoding="utf8").split(SLOT)
    require(html.startswith(prefix.encode()) and html.endswith(suffix.encode()), "Viewer template changed")
    data = json.loads(html[len(prefix.encode()):-len(suffix.encode())])
    table = data["frames"]
    require(1 <= len(table) <= 2 * LENGTH, "Unexpected preview count")
    images = [base64.b64decode(s, validate=True) for s in table]

    def picture(name, i):
        slot = data[name]["images"][i]
        require(type(slot) is int and 0 <= slot < len(images), f"Bad preview index at {name} {i}")
        return images[slot]

    expected, records = edition(clips, picture)
    require(records == receipt.read_bytes(), "Preview bytes or ordering changed")
    require(html == expected, "Viewer diverged from archived sample choices or image map")
    print(f"Viewer: {len(images)} distinct JPEGs, 480 indexed pictures, archived choices and template match.")
