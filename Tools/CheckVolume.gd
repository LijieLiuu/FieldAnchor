extends SceneTree

## Independent consumer of a trusted, locally generated FieldAnchor ZIP.
## Decode actual GLBs with Godot and evaluate the scalar field in GDScript.
const PROBE_PATH := "attachments/Probes.csv"
const PROBE_HEADER := "step,time_us,state,probe,selected_time_s,local_x,local_y,local_z," + \
    "selected_x_m,selected_y_m,selected_z_m,cell_x,cell_y,cell_z," + \
    "cell_center_x_m,cell_center_y_m,cell_center_z_m,same_cell,byte,magnitude_relative"

var probe_rows: Array[PackedStringArray] = []
var probe_offsets: Array[int] = []
var poses := 0
var checked_cells := 0
var boundary_cells := 0
var empty_cells := 0
var missing_frames := 0
var max_mm := 0.0
var max_deg := 0.0

func _initialize() -> void:
    # A script error should not leave a headless process running indefinitely.
    quit(1)
    var args := OS.get_cmdline_user_args()
    if args.size() != 1:
        push_error("Expected the path to a FieldAnchor ZIP.")
        return
    var archive := ZIPReader.new()
    if archive.open(args[0]) != OK:
        push_error("Cannot read archive.")
        return
    var problem := inspect(archive)
    archive.close()
    if not problem.is_empty():
        push_error(problem)
        return
    print("Verified %d poses, %d scalar cells and %d empty cells in %d empty grids. Max difference %.6f mm, %.6f deg." %
        [poses, checked_cells, empty_cells, missing_frames, max_mm, max_deg])
    if boundary_cells > 0:
        print("Checked %d cells as missing or saturated within the core boundary tolerance." % boundary_cells)
    if not probe_rows.is_empty():
        print("Verified %d fixed probe readings against the volume and its labels." % probe_rows.size())
    quit(0)

func vec(a: Array) -> Vector3:
    return Vector3(a[0], a[1], a[2])

func valid_take_format(take: Dictionary) -> bool:
    if not take.get("parameters") is Dictionary or take.get("source") not in ["synthetic", "arkit"]:
        return false
    var turn: Variant = take.parameters.get("turnModel")
    var timing: Variant = take.get("timing")
    if turn not in [null, "sustained", "adaptive"]:
        return false
    var expected := 1 if timing == null else 2
    if turn != null:
        expected = 4 if turn == "adaptive" else 3
    if take.get("version") != expected:
        return false
    var clocks := ["simulated"] if take.source == "synthetic" else ["provider", "aligned"]
    if timing != null and timing not in clocks:
        return false
    for frame in take.frames:
        if (frame.get("sensorTimeUs") != null) != (timing != null and frame.event != "end"):
            return false
    return true

func inspect(archive: ZIPReader) -> String:
    var meta: Dictionary = JSON.parse_string(archive.read_file("meta.json").get_string_from_utf8())
    var timeline: Dictionary = JSON.parse_string(archive.read_file("attachments/Display.json").get_string_from_utf8())
    var source := archive.read_file("attachments/Take.json")
    var take: Dictionary = JSON.parse_string(source.get_string_from_utf8())
    var checksum := HashingContext.new()
    checksum.start(HashingContext.HASH_SHA256)
    checksum.update(source)
    if checksum.finish().hex_encode() != timeline.takeSHA256 or not valid_take_format(take) or timeline.version != 1:
        return "Mismatched take or unsupported version."
    var model: Dictionary = meta.models[0]
    var field: Dictionary = model.fields[0]
    var part: Dictionary = model.parts[0]
    if field.cells != [32.0, 32.0, 32.0] or field.range != [0.0, 12.7]:
        return "Expected the 32³ FieldAnchor grid with scalar range 0 to 12.7."
    var frames: Array = timeline.frames
    if frames.is_empty() or frames.size() != part.times.size() or part.times != field.times:
        return "Solver times do not agree."
    var end := int(take.frames.back().timeUs)
    # Views can coalesce timestamps within one part per million. A final
    # regular tick in that interval is replaced by the exact endpoint.
    var expected := range(0, end, 100000)
    if not expected.is_empty() and (end - expected.back()) * 1000000 <= end:
        expected.pop_back()
    expected.append(end)
    if expected.size() != frames.size():
        return "Unexpected solver step count."
    var problem := read_probes(archive, meta, frames, take)
    if not problem.is_empty():
        return problem
    for i in frames.size():
        var event: Dictionary = frames[i]
        if event.timeUs != expected[i] or event.timeUs != roundi(part.times[i] * 1e6):
            return "Unexpected presentation time at step %d." % (i + 1)
        var mesh_bytes := archive.read_file("%s/%04d.glb" % [part.path, i + 1])
        var doc := GLTFDocument.new()
        var state := GLTFState.new()
        if doc.append_from_buffer(mesh_bytes, "", state) != OK:
            return "Unable to decode GLB %d." % (i + 1)
        var scene := doc.generate_scene(state)
        if scene == null:
            return "Empty GLB %d." % (i + 1)
        var brick := archive.read_file("%s/%04d.bin" % [field.path, i + 1])
        var issue := verify_frame(event, scene, field, brick, take)
        scene.free()
        if issue.is_empty():
            issue = verify_probes(i, brick)
        if not issue.is_empty():
            return "Step %d. %s" % [i + 1, issue]
    return "" if frames.back().timeUs == end else "Missing final frame."

# Only the field bytes vary with time. Each probe selects one half-open
# cell at the exact pose time, which can lie between displayed ZIP steps.
func read_probes(archive: ZIPReader, meta: Dictionary, frames: Array, take: Dictionary) -> String:
    var model: Dictionary = meta.models[0]
    var present := archive.file_exists(PROBE_PATH)
    if (not meta.get("attachments") is Array or meta.attachments.count(PROBE_PATH) != int(present)
            or present != model.has("labels")):
        return "Probe attachment and fixed labels must occur together."
    if not present:
        return ""
    var csv := archive.read_file(PROBE_PATH).get_string_from_utf8()
    var lines := csv.trim_suffix("\n").split("\n")
    var count := 2 if lines.size() == 1 + 2 * frames.size() else 1
    if lines.size() != 1 + count * frames.size() or lines[0] != PROBE_HEADER:
        return "Invalid probe CSV header or row count."
    for i in frames.size():
        var event: Dictionary = frames[i]
        for j in count:
            # The exporter writes only numbers and fixed identifiers, without quoting.
            var row := lines[1 + count * i + j].split(",")
            if row.size() != 20 or row[0] != str(i + 1) or row[1] != str(int(event.timeUs)) or row[2] != event.state:
                return "Probe timing or state differs at step %d." % (i + 1)
            if i > 0 and row.slice(3, 18) != probe_rows[j].slice(3, 18):
                return "Fixed probe changed at step %d." % (i + 1)
            probe_rows.append(row)
    return check_probe_cells(model, frames, take, count)

func check_probe_cells(model: Dictionary, frames: Array, take: Dictionary, count: int) -> String:
    var field: Dictionary = model.fields[0]
    var dims := Vector3i(vec(field.cells))
    var origin := vec(field.box.origin)
    var size := vec(field.box.size)
    for j in count:
        var row := probe_rows[j]
        if row[3] not in ["A", "B"] or (count == 2 and row[3] != ["A", "B"][j]):
            return "Unexpected probe identifier."
        for column in range(4, 17):
            if not row[column].is_valid_float() or not is_finite(row[column].to_float()):
                return "Invalid probe coordinate or time."
        var time := row[4].to_float()
        if row[4] != probe_rows[0][4] or time < 0 or time > frames.back().timeUs / 1e6:
            return "Invalid probe selection time."
        var local := Vector3(row[5].to_float(), row[6].to_float(), row[7].to_float())
        if local.length() < 0.099999 or local.length() > 1.450001:
            return "Probe lies outside the modeled section."
        # Compare only exact ticks. Rounding an earlier selection up to
        # a removal would incorrectly reject the last tracked position.
        var instant: int = field.times.find(time)
        if instant >= 0:
            var event: Dictionary = frames[instant]
            if event.state != "tracked" or not event.has("display"):
                return "Probe selection requires a tracked pose."
            var q: Array = event.display.rotation
            var extent := vec(take.extent)
            var offset := vec(take.center) + local * extent[extent.max_axis_index()]
            var point := vec(event.display.position) + Quaternion(q[0], q[1], q[2], q[3]).normalized() * offset
            if point.distance_to(Vector3(row[8].to_float(), row[9].to_float(), row[10].to_float())) > 0.000005:
                return "Probe selection disagrees with the displayed pose."
        var cell := Vector3i()
        for axis in 3:
            # Keep the subtraction in double precision. A selected coordinate
            # can sit just below a cell boundary even on a horizontal slide.
            var pitch := size[axis] / dims[axis]
            var u := (row[8 + axis].to_float() - origin[axis]) / pitch
            if u < 0 or u >= dims[axis] or row[11 + axis] != str(floori(u)):
                return "Probe cell does not contain the selected point."
            cell[axis] = floori(u)
            var center := origin[axis] + (cell[axis] + 0.5) * pitch
            if absf(row[14 + axis].to_float() - center) > 1e-10:
                return "Incorrect probe center."
        probe_offsets.append(cell.x + dims.x * (cell.y + dims.y * cell.z))

    var shared := count == 2 and probe_offsets[0] == probe_offsets[1]
    if not model.labels is Array or model.labels.size() != (1 if shared else count):
        return "Expected one label per distinct cell."
    for j in count:
        var row := probe_rows[j]
        var label = model.labels[0 if shared else j]
        if not label is Dictionary or not label.get("position") is Array or label.position.size() != 3:
            return "Invalid fixed probe label."
        var name := "A + B" if shared else row[3]
        if row[17] != str(int(shared)) or label.get("text") != name + " · fixed grid cell" or label.has("frames"):
            return "Invalid fixed probe label or shared-cell flag."
        for axis in 3:
            if not label.position[axis] is float or absf(label.position[axis] - row[14 + axis].to_float()) > 1e-10:
                return "Probe label is displaced from its cell."
    return ""

func verify_probes(i: int, brick: PackedByteArray) -> String:
    for j in probe_offsets.size():
        var row := probe_rows[i * probe_offsets.size() + j]
        var byte := brick[probe_offsets[j]]
        if row[18] != str(byte):
            return "Probe %s disagrees with the field byte." % row[3]
        if byte == 0:
            if not row[19].is_empty():
                return "Missing probe %s must have an empty reading." % row[3]
        elif not row[19].is_valid_float() or absf(row[19].to_float() - (byte - 1) / 20.0) > 1e-10:
            return "Incorrect probe %s magnitude." % row[3]
    return ""

# Vector3 stores single precision in standard builds. Subtract meter-scale
# offsets in 64-bit scalars before casting millimeter-scale cell differences.
func grid_offset(origin: Vector3, anchor: Vector3, center: Vector3, r: Array) -> PackedFloat64Array:
    var q := Quaternion(r[0], r[1], r[2], r[3])
    var length2 := q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w
    var tx := 2.0 * (q.y * center.z - q.z * center.y)
    var ty := 2.0 * (q.z * center.x - q.x * center.z)
    var tz := 2.0 * (q.x * center.y - q.y * center.x)
    return PackedFloat64Array([
        origin.x - anchor.x - center.x - (q.w * tx + q.y * tz - q.z * ty) / length2,
        origin.y - anchor.y - center.y - (q.w * ty + q.z * tx - q.x * tz) / length2,
        origin.z - anchor.z - center.z - (q.w * tz + q.x * ty - q.y * tx) / length2
    ])

func verify_frame(event: Dictionary, scene: Node, field: Dictionary, data: PackedByteArray, take: Dictionary) -> String:
    var display := Transform3D.IDENTITY
    var tracked: bool = event.state == "tracked"
    if event.state not in ["tracked", "temporarilyLost", "lost", "notSeen"] or event.has("reference") != (take.source == "synthetic"):
        return "Unexpected tracking state or reference."
    var bounds := scene.find_child("Bounds", true, false) as MeshInstance3D
    if bounds == null or bounds.mesh == null or not bounds.transform.is_equal_approx(Transform3D.IDENTITY):
        return "Missing or displaced grid markers."
    var box := bounds.get_aabb()
    if box.position.distance_to(vec(field.box.origin)) > 0.000005 or box.size.distance_to(vec(field.box.size)) > 0.000005:
        return "Grid markers disagree with the scalar box."
    if event.has("display") != (tracked or event.state == "temporarilyLost") or event.has("raw") != tracked:
        return "Pose availability disagrees with the tracking state."
    for key in ["display", "raw", "reference"]:
        var node := scene.find_child(key.capitalize(), true, false) as MeshInstance3D
        if event.has(key) != (node != null):
            return "Geometry does not match %s availability." % key
        if node == null:
            continue
        var q: Array = event[key].rotation
        var expected := Quaternion(q[0], q[1], q[2], q[3]).normalized()
        var delta := expected.inverse() * node.basis.get_rotation_quaternion()
        max_mm = maxf(max_mm, node.position.distance_to(vec(event[key].position)) * 1000.0)
        max_deg = maxf(max_deg, rad_to_deg(2 * atan2(Vector3(delta.x, delta.y, delta.z).length(), absf(delta.w))))
        if max_mm > 1.0 or max_deg > 0.1 or node.mesh == null or node.mesh.get_surface_count() != 1:
            return "Unexpected mesh or transform for %s." % key
        if not node.scale.is_equal_approx(Vector3.ONE) or node.get_aabb().get_center().distance_to(vec(take.center)) > 0.000005:
            return "Scaled or misplaced outline for %s." % key
        var material := node.mesh.surface_get_material(0) as BaseMaterial3D
        var opacity: float = event.opacity if key == "display" else 1.0
        if material == null or absf(material.albedo_color.a - opacity) > 0.00001:
            return "Unexpected opacity for %s." % key
        if opacity < 1 and material.transparency == BaseMaterial3D.TRANSPARENCY_DISABLED:
            return "Missing transparency on %s." % key
        if key == "display":
            display = node.transform
        poses += 1

    var dims := Vector3i(vec(field.cells))
    if data.size() != dims.x * dims.y * dims.z:
        return "Invalid grid length."
    if not tracked:
        missing_frames += 1
        if data.count(0) != data.size():
            return "Field extrapolated through tracking loss."
        empty_cells += data.size()
        return ""
    var origin := vec(field.box.origin)
    var size := vec(field.box.size)
    var center := vec(take.center)
    var extent := vec(take.extent)
    var scale_m: float = extent[extent.max_axis_index()]
    var inverse := display.basis.transposed()
    var offset := grid_offset(origin, display.origin, center, event.display.rotation)
    # Form the relative distances before converting them to single precision.
    # Each of the 32 coordinates on an axis is reused 1024 times.
    var offsets: Array[PackedFloat32Array] = []
    for axis in 3:
        var distances := PackedFloat32Array()
        var pitch := size[axis] / dims[axis]
        for i in dims[axis]:
            distances.append(offset[axis] + (i + 0.5) * pitch)
        offsets.append(distances)

    # Check every cell. A fixed stride can silently miss the same damaged
    # byte in every frame. The independent formula uses the inverse pose.
    var idx := 0
    var relative := Vector3.ZERO
    for z in offsets[2]:
        relative.z = z
        for y in offsets[1]:
            relative.y = y
            for x in offsets[0]:
                relative.x = x
                var local := (inverse * relative) / scale_m
                var r := local.length()
                var byte := data[idx]
                if absf(r - 0.1) < 0.00001:
                    # The two floating-point transforms can disagree at the
                    # cutoff. Here a non-missing magnitude must be saturated.
                    if byte != 0 and byte != 255:
                        return "Incorrect core boundary value at cell %d." % idx
                    boundary_cells += 1
                elif r < 0.1:
                    if byte != 0:
                        return "Expected a missing core value at cell %d." % idx
                elif byte == 0:
                    return "Missing field at cell %d." % idx
                else:
                    var magnitude := sqrt(1.0 + 3.0 * local.x * local.x / (r * r)) / (r * r * r)
                    var expected := minf(magnitude, 12.7)
                    var observed := (byte - 1) * 0.05
                    if absf(observed - expected) > 0.025 + 0.0002:
                        return "Field value or grid transform diverged at cell %d." % idx
                idx += 1
    checked_cells += idx
    return ""
