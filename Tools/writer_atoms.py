"""Independent sample check for the specific MOV layout in the H.264 study.

This handles a single local avc1 track, 32-bit chunk offsets, signed QuickTime
composition offsets, one contiguous data atom and length-prefixed slices.
It is deliberately separate from the app and the AVFoundation reader.
"""
import hashlib
import struct


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def box(data, tag, *, optional=False):
    """Find a unique child and return its contents and byte offset."""
    match = None
    offset = 0
    while offset < len(data):
        size, kind = struct.unpack_from(">I4s", data, offset)
        head = 8
        if size == 1:
            size, = struct.unpack_from(">Q", data, offset + 8)
            head = 16
        require(head <= size <= len(data) - offset, "Invalid atom length")
        if kind == tag:
            require(match is None, f"Repeated {tag!r}")
            match = data[offset + head:offset + size], offset + head
        offset += size
    require(match is not None or optional, f"Missing {tag!r}")
    return match


def units(packet):
    # Keep the length fields in the digest. No interpretation of SEI contents.
    slices, supplemental = hashlib.sha256(), hashlib.sha256()
    n = 0
    while packet:
        size, = struct.unpack_from(">I", packet)
        require(0 < size <= len(packet) - 4, "Bad NAL length")
        tag = packet[4] & 31
        require(packet[4] < 128 and tag in (1, 5, 6), "Unexpected NAL type")
        if tag == 6:
            require(n == 0, "Unexpected SEI after a slice")
            supplemental.update(packet[:size + 4])
        else:
            n += 1
            slices.update(packet[:size + 4])
        packet = packet[size + 4:]
    require(n > 0, "Missing H.264 slices")
    return slices.digest(), supplemental.digest()


def samples(movie, n, expected_hash, *, allow_no_ctts=False):
    """Return compressed samples by presentation index, retaining storage order."""
    require(n in (180, 225, 240), "Unsupported count")
    with movie.open("rb") as stream:
        data = memoryview(stream.read(180 * 1024**2 + 1))
    require(len(data) <= 180 * 1024**2 and hashlib.sha256(data).hexdigest() == expected_hash,
            "Unexpected file in sample table check")
    root = box(data, b"moov")[0]
    track = box(root, b"trak")[0]
    media = box(track, b"mdia")[0]
    for header in (box(root, b"mvhd")[0], box(media, b"mdhd")[0]):
        require(len(header) >= 20 and header[0] == 0 and struct.unpack_from(">II", header, 12) == (60_000, 2000 * n),
                "Unsupported clock")
    edit = box(box(track, b"edts")[0], b"elst")[0]
    require(struct.unpack(">IIIII", edit) == (0, 1, 2000 * n, 0, 1 << 16), "Expected a single identity edit")
    table = box(box(media, b"minf")[0], b"stbl")[0]
    descriptions = box(table, b"stsd")[0]
    require(struct.unpack_from(">II", descriptions) == (0, 1), "Expected one sample description")
    entry = box(descriptions[8:], b"avc1")[0]
    require(struct.unpack_from(">HH", entry, 24) == (1280, 720), "Unexpected AVC dimensions")
    # A QuickTime image description can end its extension list with a zero word.
    extensions = entry[78:]
    if extensions[-4:] == bytes(4):
        extensions = extensions[:-4]
    config = box(extensions, b"avcC")[0]
    require(len(config) >= 5 and config[4] & 3 == 3, "Expected 4-byte NAL lengths")

    def entries(tag, layout):
        body = box(table, tag)[0]
        length, = struct.unpack_from(">I", body, 4)
        require(0 < length <= n and len(body) == 8 + length * struct.calcsize(">" + layout), f"Bad {tag!r}")
        return list(struct.iter_unpack(">" + layout, body[8:]))

    def times(tag):
        pairs = entries(tag, "Ii")
        require(sum(k for k, _ in pairs) == n and all(k for k, _ in pairs), f"Bad timing count in {tag!r}")
        return [t for k, t in pairs for _ in range(k)]

    require(times(b"stts") == [2000] * n, "Bad durations")
    omit = allow_no_ctts and box(table, b"ctts", optional=True) is None
    offsets = [0] * n if omit else times(b"ctts")
    sync = [k - 1 for k, in entries(b"stss", "I")]
    require(sync == sorted(set(sync)) and sync[0] == 0 and sync[-1] < n, "Bad sync table")
    chunks = entries(b"stsc", "III")
    positions = entries(b"stco", "I")
    starts = [row[0] for row in chunks]
    require(starts == sorted(set(starts)) and starts[0] == 1 and starts[-1] <= len(positions), "Bad chunks")
    size_table = box(table, b"stsz")[0]
    require(struct.unpack_from(">III", size_table) == (0, 0, n), "Expected per-sample sizes")
    sizes = struct.unpack(f">{n}I", size_table[12:])
    payload, cursor = box(data, b"mdat")
    require(sum(sizes) == len(payload), "Unexpected mdat size")
    k, result = 0, {}
    for number, (offset,) in enumerate(positions, 1):
        _, count, description = max(row for row in chunks if row[0] <= number)
        require(0 < count <= n - k and description == 1 and cursor == offset, f"Bad chunk {number}")
        for _ in range(count):
            index, remainder = divmod(k * 2000 + offsets[k], 2000)
            require(remainder == 0 and 0 <= index < n and index not in result, f"Bad PTS at sample {k}")
            packet = data[cursor:cursor + sizes[k]]
            check = (str(int(k in sync)), str(sizes[k]), hashlib.sha256(packet).hexdigest())
            result[index] = (k, check, units(packet))
            cursor += sizes[k]
            k += 1
    require(k == n, "Missing samples")
    return bytes(config), result
