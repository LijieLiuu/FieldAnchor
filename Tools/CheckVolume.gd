extends SceneTree

## Independent consumer of a trusted, locally generated FieldAnchor ZIP.
## Decode actual GLBs with Godot and evaluate the scalar field in GDScript.
var poses := 0
var probes := 0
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
    print("Verified %d poses, %d sampled cells, %d empty grids. Max difference %.6f mm, %.6f deg." %
        [poses, probes, missing_frames, max_mm, max_deg])
    quit(0)

func vec(a: Array) -> Vector3:
    return Vector3(a[0], a[1], a[2])

func inspect(archive: ZIPReader) -> String:
    var meta: Dictionary = JSON.parse_string(archive.read_file("meta.json").get_string_from_utf8())
    var timeline: Dictionary = JSON.parse_string(archive.read_file("attachments/Display.json").get_string_from_utf8())
    var source := archive.read_file("attachments/Take.json")
    var take: Dictionary = JSON.parse_string(source.get_string_from_utf8())
    var checksum := HashingContext.new()
    checksum.start(HashingContext.HASH_SHA256)
    checksum.update(source)
    if checksum.finish().hex_encode() != timeline.takeSHA256 or (take.version != 1 and take.version != 2) or timeline.version != 1:
        return "Mismatched take or unsupported version."
    var model: Dictionary = meta.models[0]
    var field: Dictionary = model.fields[0]
    var part: Dictionary = model.parts[0]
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
        if not issue.is_empty():
            return "Step %d. %s" % [i + 1, issue]
    return "" if frames.back().timeUs == end else "Missing final frame."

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
        return "" if data.count(0) == data.size() else "Field extrapolated through tracking loss."
    var origin := vec(field.box.origin)
    var size := vec(field.box.size)
    var center := vec(take.center)
    var extent := vec(take.extent)
    var scale_m: float = extent[extent.max_axis_index()]
    var inverse := display.basis.transposed()
    var offset := grid_offset(origin, display.origin, center, event.display.rotation)
    var quantum: float = (field.range[1] - field.range[0]) / 254.0
    # A prime stride crosses rows and slices. Sample cell centers, x fastest.
    for idx in range(0, data.size(), 127):
        @warning_ignore("integer_division")
        var cell := Vector3(idx % dims.x, (idx / dims.x) % dims.y, idx / (dims.x * dims.y))
        var relative := Vector3(offset[0] + (cell.x + 0.5) * size.x / dims.x,
            offset[1] + (cell.y + 0.5) * size.y / dims.y, offset[2] + (cell.z + 0.5) * size.z / dims.z)
        var local := (inverse * relative) / scale_m
        var r := local.length()
        if absf(r - 0.1) < 0.00001:
            continue
        if (data[idx] == 0) != (r < 0.1):
            return "Incorrect missing-data mask for cell %d." % idx
        if data[idx] != 0:
            var magnitude := sqrt(1.0 + 3.0 * local.x * local.x / (r * r)) / (r * r * r)
            var expected := clampf(magnitude, field.range[0], field.range[1])
            var observed: float = field.range[0] + (data[idx] - 1) * quantum
            if absf(observed - expected) > quantum / 2.0 + 0.0002:
                return "Field value or grid transform diverged at cell %d." % idx
        probes += 1
    return ""
