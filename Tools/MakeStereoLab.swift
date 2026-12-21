import AVFoundation
import CoreVideo
import Foundation
import Metal
import VideoToolbox
import simd

struct LabError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// A kinetic sculpture, in metres. X points right, Y down and Z into the
/// scene. Both cameras have parallel axes. No convergence offset is baked in.
enum StereoLab {
    static let width = 1280, height = 720
    static let fov = 50_000, baseline = 11_000, adjustment = 140
    static let focal = 0.5 * Double(width) / tan(Double(fov) * .pi / 360_000)
    static let separation = Double(baseline) / 1_000_000
    static let scale: Int32 = 60_000
    static let end = CMTime(value: 8 * Int64(scale), timescale: scale)
    static let times: [CMTime] = {
        // Four 60-picture runs. The mean is exactly 30 Hz, hiding as much
        // as half a second of phase error if a viewer trusts the mean.
        var tick: Int64 = 0
        var times: [CMTime] = []
        for step: Int64 in [2000, 2500, 1500, 2000] {
            for _ in 0..<60 {
                times.append(CMTime(value: tick, timescale: scale))
                tick += step
            }
        }
        precondition(tick == end.value)
        return times
    }()

    struct Dial {
        let pivot: SIMD3<Double>
        let center: SIMD3<Double>
        let radius: Double
        let spin: Double

        init(near: Bool, seconds: Double) {
            let phase = seconds * .pi / 4
            let angle = near ? 0.42 * sin(3 * phase + 0.42) : 0.50 * cos(2 * phase + 0.72)
            let azimuth = near ? 0.91 : -0.88
            let arm = near ? 0.225 : 0.305
            pivot = near ? SIMD3(-0.189, -0.190, 0.984) : SIMD3(0.268, -0.250, 1.400)
            center = pivot + arm * SIMD3(sin(angle) * cos(azimuth), cos(angle), sin(angle) * sin(azimuth))
            radius = near ? 0.127 : 0.153
            spin = angle + (near ? phase : -phase)
        }
    }
}

/// Send one camera and a pair of rigid poses to the same analytic renderer
/// for each eye. Write straight into the writer's IOSurface, with one
/// completed command buffer per eye before handing ownership to AVFoundation.
final class LabRenderer {
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let cache: CVMetalTextureCache

    init() throws {
        var textures: CVMetalTextureCache?
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue(),
              CVMetalTextureCacheCreate(nil, nil, gpu, nil, &textures) == kCVReturnSuccess, let textures else {
            throw LabError("Requires a Metal device supporting IOSurface-backed textures.")
        }
        self.queue = queue
        cache = textures
        let library = try gpu.makeLibrary(source: Self.source, options: nil)
        guard let function = library.makeFunction(name: "sculpture") else { throw LabError("Missing render kernel.") }
        pipeline = try gpu.makeComputePipelineState(function: function)
    }

    func render(at pts: CMTime, right: Bool, pool: CVMutablePixelBuffer.Pool) throws -> CVReadOnlyPixelBuffer {
        let near = StereoLab.Dial(near: true, seconds: pts.seconds)
        let far = StereoLab.Dial(near: false, seconds: pts.seconds)
        let x = Float(StereoLab.separation * (right ? 0.5 : -0.5))
        let parameters: [SIMD4<Float>] = [
            .init(x, Float(StereoLab.focal), Float(StereoLab.width), Float(StereoLab.height)),
            .init(SIMD3<Float>(near.center), Float(near.radius)), .init(SIMD3<Float>(near.pivot), Float(near.spin)),
            .init(SIMD3<Float>(far.center), Float(far.radius)), .init(SIMD3<Float>(far.pivot), Float(far.spin))
        ]
        let buffer = try pool.makeMutablePixelBuffer()
        try buffer.withUnsafeBuffer { raw in
            CVBufferSetAttachment(raw, kCVImageBufferColorPrimariesKey,
                                  kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(raw, kCVImageBufferTransferFunctionKey,
                                  kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
            CVBufferSetAttachment(raw, kCVImageBufferYCbCrMatrixKey,
                                  kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            var target: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, raw, nil, .bgra8Unorm,
                    StereoLab.width, StereoLab.height, 0, &target) == kCVReturnSuccess, let target,
                  let texture = CVMetalTextureGetTexture(target),
                  let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder()
            else { throw LabError("Could not acquire a stereo render target.") }
            encoder.setComputePipelineState(pipeline)
            try parameters.withUnsafeBytes { bytes in
                guard let start = bytes.baseAddress else { throw LabError("Missing camera parameters.") }
                encoder.setBytes(start, length: bytes.count, index: 0)
            }
            encoder.setTexture(texture, index: 0)
            encoder.dispatchThreads(.init(width: StereoLab.width, height: StereoLab.height, depth: 1),
                                    threadsPerThreadgroup: .init(width: 8, height: 8, depth: 1))
            encoder.endEncoding()
            commands.commit()
            withExtendedLifetime(target) { commands.waitUntilCompleted() }
            guard commands.status == .completed else { throw commands.error ?? LabError("Rendering failed.") }
        }
        return CVReadOnlyPixelBuffer(buffer)
    }
}

@main enum MakeStereoLab {
    static func main() async {
        do {
            let args = CommandLine.arguments
            guard args.count >= 3 else { throw LabError("Pass a mode and an output directory.") }
            let folder = URL(filePath: args[2], directoryHint: .isDirectory)
            if args[1] == "measure", args.count == 4 {
                try await StereoLabOracle.measure(URL(filePath: args[3]), folder: folder)
            } else if ["make", "stress"].contains(args[1]), args.count == 3 {
                let url = folder.appendingPathComponent("Solar-Lunar.mov")
                try await write(to: url, megabits: args[1] == "make" ? 14 : 6)
            } else { throw LabError("Expected make, stress or measure with a source MOV.") }
        } catch {
            FileHandle.standardError.write(Data("Stereo lab failed. \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func write(to url: URL, megabits: Int) async throws {
        guard VTIsStereoMVHEVCEncodeSupported(), VTIsStereoMVHEVCDecodeSupported() else {
            throw LabError("Requires stereo MV-HEVC encoding and decoding.")
        }
        let renderer = try LabRenderer()
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.movieTimeScale = StereoLab.scale
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: megabits * 1_000_000,
            AVVideoExpectedSourceFrameRateKey: 30,
            AVVideoMaxKeyFrameIntervalKey: 30,
            kVTCompressionPropertyKey_MVHEVCVideoLayerIDs as String: [0, 1],
            kVTCompressionPropertyKey_MVHEVCViewIDs as String: [0, 1],
            kVTCompressionPropertyKey_MVHEVCLeftAndRightViewIDs as String: [0, 1],
            kVTCompressionPropertyKey_HasLeftStereoEyeView as String: true,
            kVTCompressionPropertyKey_HasRightStereoEyeView as String: true,
            kVTCompressionPropertyKey_StereoCameraBaseline as String: StereoLab.baseline,
            kVTCompressionPropertyKey_HorizontalFieldOfView as String: StereoLab.fov,
            kVTCompressionPropertyKey_HorizontalDisparityAdjustment as String: StereoLab.adjustment
        ]
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: StereoLab.width, AVVideoHeightKey: StereoLab.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: compression
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.mediaTimeScale = StereoLab.scale
        guard writer.canApply(outputSettings: settings, forMediaType: .video), writer.canAdd(input)
        else { throw MovieProblem.writer }
        var attributes = CVPixelBufferCreationAttributes(pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
            size: .init(width: StereoLab.width, height: StereoLab.height), compatibility: .metalTexture)
        attributes.backing = .ioSurface
        let output = writer.inputTaggedPixelBufferGroupReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        guard let pool = output.pixelBufferPool else { throw MovieProblem.pixels }
        for pts in StereoLab.times {
            try Task.checkCancellation()
            let pair = try autoreleasepool {
                let left = try renderer.render(at: pts, right: false, pool: pool)
                let right = try renderer.render(at: pts, right: true, pool: pool)
                return [
                    CMTaggedDynamicBuffer(tags: [.videoLayerID(0), .stereoView(.leftEye)], content: left),
                    CMTaggedDynamicBuffer(tags: [.videoLayerID(1), .stereoView(.rightEye)], content: right)
                ]
            }
            try await TakeMovie.appendWhenReady { try output.appendImmediately(pair, with: pts) }
        }
        writer.endSession(atSourceTime: StereoLab.end)
        output.finish()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? MovieProblem.writer }
    }
}

// Closed-form ray intersections, engraved front planes and approximate
// studio lighting. Only geometry and timing are calibrated. The shader runs
// locally in this standalone generator.
private extension LabRenderer {
    static let source = #"""
    #include <metal_stdlib>
    using namespace metal;

    constant float pi = M_PI_F;
    constant float3 bronze = float3(1.0, .52, .175);
    constant float3 silver = float3(.60, .78, .93);
    constant float3 steel = float3(.14, .20, .26);
    constant float3 moon = float3(.055, .84, .92);
    constant float3 sun = float3(1., .305, .065);
    constant float3 ivory = float3(1., .83, .49);
    struct Hit { float t; float3 color; };

    float bell(float x) { return exp(-x * x); }
    float hash(float2 uv) {
        float3 p = fract(uv.xyx * float3(.1031, .1030, .0973));
        p += dot(p, p.yzx + 33.33);
        return fract((p.x + p.y) * p.z);
    }
    float2 spin(float2 p, float angle) {
        float c = cos(angle), s = sin(angle);
        return float2(c * p.x + s * p.y, c * p.y - s * p.x);
    }
    float band(float x, float halfWidth) { return 1. - smoothstep(halfWidth, halfWidth + .004, abs(x)); }

    // Reflect a cool overhead soft box, warm side strip and a narrow rim strip.
    float3 finish(float3 n, float3 d, float3 metal) {
        float3 r = reflect(normalize(d), n);
        float top = saturate(-n.y * .7 - n.x * .32 - n.z * .4);
        float3 light = .025 + float3(.16,.24,.37) * top + float3(.30,.17,.09) * saturate(r.x);
        light += float3(3.1,3.3,3.6) * bell((r.y + .64) / .21);
        light += float3(4.,3.2,2.) * bell((r.x - .64) / .12);
        light += float3(.4,1.,1.45) * bell((r.x + .8) / .08);
        light += float3(.42,1.25,1.85) * bell((r.y - .64) / .07);
        light += float3(.8,.95,1.2) * bell((r.x + .3) / .045);
        return metal * light;
    }

    void tube(thread Hit &h, float3 o, float3 d, float3 a, float3 b, float radius, float3 metal) {
        float3 axis = normalize(b - a);
        float3 v = d - axis * dot(axis, d);
        float3 q = o - a;
        q -= axis * dot(axis, q);
        float vv = dot(v,v), vq = dot(v,q);
        float det = vq * vq - vv * (dot(q,q) - radius * radius);
        if (det <= 0. || vv < 1e-8) return;
        float t = (-vq - sqrt(det)) / vv;
        float u = dot(o + t * d - a, axis);
        if (t <= 0. || t >= h.t || u < 0. || u > length(b - a)) return;
        h = { t, finish(normalize(q + t * v), d, metal) };
    }

    void sphere(thread Hit &h, float3 o, float3 d, float3 center, float radius, float3 metal) {
        float3 q = o - center;
        float vv = dot(d,d), vq = dot(d,q);
        float det = vq * vq - vv * (dot(q,q) - radius * radius);
        if (det <= 0.) return;
        float t = (-vq - sqrt(det)) / vv;
        if (t > 0. && t < h.t) h = { t, finish(normalize(q + t * d), d, metal) };
    }

    // Engraving lies on a single plane up to r=.84. The star field, enamel
    // facets and chapter ring rotate with the rigid face around its white pin.
    float3 dial(float2 uv, float angle, bool lunar, float3 d) {
        float r = length(uv);
        float3 tint = lunar ? moon : sun;
        float3 rim = lunar ? silver : bronze;
        if (r < .065) return float3(99.);
        if (r > .84) {
            float slope = r < .89 ? (r - .89) * 24. : (r > .95 ? (r - .95) * 26. : .05);
            float3 n = normalize(float3(uv * slope, -1.));
            float3 metal = r < .885 ? tint : rim;
            if (abs(r - .915) < .011 || abs(r - .97) < .006) metal = steel;
            float3 color = finish(n, d, metal);
            if (r > .92 && r < .95) color *= .72 + .22 * cos(atan2(uv.y, uv.x) * 140.);
            return color;
        }
        float2 p = spin(uv,angle);
        float a = atan2(p.y,p.x);
        float3 c = float3(.008,.013,.032) + tint * (.025 + .15 * pow(1. - r, 2.));
        float2 grid = p * 6.5;
        float seed = hash(floor(grid));
        float2 delta = fract(grid) - .3 - .45 * float2(seed, fract(seed * 32.));
        if (seed > .27) c += (.25 + .7 * seed) * ivory * band(length(delta) * .15, .003 + .008 * seed);
        c += tint * .35 * band(r - .615,.002);
        c += tint * .7 * band(r - .802,.004);
        if (r > .635 && r < .789) {
            float sector = a * (60. / (2. * pi));
            float tick = round(sector);
            bool major = fmod(abs(tick),5.) < .1;
            float inner = major ? .653 : .73 + .014 * cos(tick * 5.);
            if (r > inner) c = mix(c, major ? ivory * 1.7 : .72 * tint, band((sector - tick) * .076, major ? .009 : .003));
            if (!major && r < .69 && cos(tick * 2.48) > .5) c += rim * band(length(float2((sector - tick) * .076, r - .665)), .008);
        }
        if (lunar) {
            for (int k=0; k<2; k++) {
                float2 q = abs(spin(p, k * .25 * pi));
                float u = max(q.x,q.y), v = min(q.x,q.y);
                float len = k == 0 ? .57 : .39;
                float line = v - (.155 - u * (.155 / len));
                if (line < 0.) {
                    bool light = (q.y > q.x) != (p.x * p.y < 0.);
                    c = (light ? ivory * 1.6 : tint * .42) * (k == 0 ? 1. : .64);
                    if (line > -.011) c = rim;
                }
            }
            c += .64 * tint * band(r - .31,.002);
        } else {
            float ray = a * (16. / (2. * pi));
            float edge = abs(ray - round(ray));
            float extent = .54 + .034 * cos(round(ray) * pi) - edge * .49;
            if (r < extent && r > .295) c = mix(tint * 1.35, ivory, step(fract(ray),.5)) * (.62 + edge);
            if (r < .265) c = tint * (1.15 - p.x - p.y);
            c += 1.3 * ivory * band(r - .27,.005);
        }
        float2 ellipse = spin(p, .72);
        float orbit = length(ellipse * float2(1.,1.47));
        c = mix(c, rim * 1.5, band(orbit - .55,.003));
        float2 satellite = ellipse - float2(.427,.235);
        if (length(satellite) < .04) c = tint * 1.2;
        c += ivory * band(length(satellite) - .04,.006);
        if (r < .164) c = (r < .105 ? steel * .11 : tint * .27) + ivory * band(r - .134,.008);
        return c * (1. - .42 * uv.y + .1 * uv.x) + tint * .08 * bell((uv.x + uv.y + .62) / .32);
    }

    void mobile(thread Hit &h, float3 o, float3 d, float4 body, float4 joint, bool lunar) {
        // The offset and axle keep the pitched arm behind the entire face.
        float3 mount = joint.xyz + float3(0.,0.,.135);
        float3 stop = body.xyz + float3(0.,0.,.135);
        float3 rim = lunar ? silver : bronze;
        float3 anchor = float3(mount.x, -.33, 1.72);
        tube(h,o,d,anchor,mount,.016,steel);
        sphere(h,o,d,anchor,.031,rim);
        tube(h,o,d,mount,stop,.009,rim);
        tube(h,o,d,body.xyz + float3(0.,0.,.055),stop,.021,steel);
        sphere(h,o,d,stop,.023,rim);
        tube(h,o,d,mix(mount,stop,.19),mix(mount,stop,.29),.014,steel);
        sphere(h,o,d,mount,.032,rim);
        sphere(h,o,d,mount - float3(0.,0.,.027),.016,steel);
        sphere(h,o,d,mount - float3(0.,0.,.038),.008,rim);
        tube(h,o,d,body.xyz,body.xyz + float3(0.,0.,.055),body.w,steel);
        tube(h,o,d,body.xyz + float3(0.,0.,.028),body.xyz + float3(0.,0.,.038),body.w+.001,rim);
        float2 uv = (o.xy + d.xy * body.z - body.xy) / body.w;
        if (body.z < h.t && dot(uv,uv) < 1.) h = {body.z, dial(uv,joint.w,lunar,d)};
    }

    // Fixed world-space stage. Approximate the reflection and soft contact shadow
    // of each moving dial on a brushed tabletop without a second full ray pass.
    float3 room(float3 o, float3 d, constant float4 *s) {
        const float floorY = .231;
        float3 p = o + d * 3.2;
        float3 navy = float3(.004,.009,.024);
        if (p.y <= floorY) {
            float halo = bell((p.x + .4) * .83) * bell((p.y + .29) * 1.8);
            float3 c = navy + float3(.009,.046,.08) * halo;
            c += float3(.095,.029,.008) * bell((p.x - .87) * 1.34) * bell(p.y * 2.1);
            float2 cell = p.xy * 3.7;
            float n = hash(floor(cell));
            float r = length(fract(cell) - float2(.2 + .6*n,.19 + .59*fract(n*10.)));
            if (n > .47) c += (n < .83 ? moon : ivory) * .46 * (bell(r / .027) + .35 * bell(r / .11));
            float arc = length(p.xy - float2(.04,.5));
            c += silver * (.036 * bell((arc - 1.23) / .009) + .017 * bell((arc - 1.18) / .006));
            c += silver * (.015 * bell((arc - 1.265) / .003));
            return c * (.94 - .68 * smoothstep(-.11,floorY,p.y));
        }
        p = o + d * (floorY / d.y);
        float3 c = navy * 1.05 + float3(.018,.024,.034) * bell((p.z - 1.74) / .87);
        c += silver * .021 * bell((p.z - 1.62) / .006);
        for (int i=1; i<=3; i+=2) {
            float4 body = s[i];
            float3 tint = i == 1 ? moon : sun;
            float2 q = p.xz - body.xz;
            float gap = (floorY - body.y - body.w) / body.w;
            c *= 1. - .76 * bell(q.x / (.14 + .06 * gap)) * bell(q.y / (.084 + .08 * gap));
            float2 uv = o.xy + d.xy * body.z - float2(body.x,2.*floorY-body.y);
            float reflection = length(uv / body.w);
            c += tint * (.19 * bell((reflection - .92) / .1) + .047 * bell(reflection / .8));
            c += tint * .091 * bell(q.x / .164) * bell(q.y / .29);
            float2 mark = p.xz - s[i+1].xz;
            float scale = length(mark);
            float tick = atan2(mark.y, mark.x) * 40.;
            c += tint * (.105 * bell((scale - .20) / .003) + .044 * bell((scale - .213) / .002));
            c += ivory * .078 * bell((scale - .183) / .009) * bell(cos(tick) / .19);
        }
        c *= 1. - .84 * bell((abs(p.x) - .69) / .1) * bell((p.z - 1.72) / .12);
        c *= .72 + .28 * smoothstep(.231,.37,d.y * 3.2);
        return c;
    }

    float3 trace(float2 pixel, constant float4 *s) {
        float3 o = float3(s[0].x,0.,0.);
        float3 d = float3((pixel - .5 * s[0].zw) / s[0].y, 1.);
        float floorDistance = .231 / max(d.y,.0001);
        Hit h = {min(3.2, floorDistance), room(o,d,s)};
        tube(h,o,d,float3(-.69,-.33,1.72),float3(.69,-.33,1.72),.018,steel);
        tube(h,o,d,float3(-.69,-.36,1.72),float3(.69,-.36,1.72),.005,bronze);
        for (int side=-1; side<=1; side+=2) {
            float3 foot = float3(.69*side,.231,1.72);
            float3 top = float3(.69*side,-.33,1.72);
            tube(h,o,d,foot,top,.019,steel);
            tube(h,o,d,foot,foot - float3(0.,.048,0.),.044,steel);
            sphere(h,o,d,foot - float3(0.,.046,0.),.044,steel);
            tube(h,o,d,foot - float3(0.,.03,0.),foot - float3(0.,.043,0.),.045,bronze);
            sphere(h,o,d,top,.033,bronze);
        }
        mobile(h,o,d,s[3],s[4],false);
        mobile(h,o,d,s[1],s[2],true);
        // Reserve pure white for one independently measurable pin per dial.
        if (h.color.x > 90.) return float3(.98);
        float3 curve = pow(max(h.color,0.),float3(1.43));
        return .702 * curve / (.51 + curve);
    }

    kernel void sculpture(texture2d<float, access::write> target [[texture(0)]],
                          constant float4 *scene [[buffer(0)]], uint2 pixel [[thread_position_in_grid]]) {
        // Rotated four-sample grid in linear light, then tag the result as sRGB.
        const float2 sample[4] = {{.375,.125},{.875,.375},{.125,.625},{.625,.875}};
        float3 color = 0.;
        for (int i=0; i<4; ++i) color += .25 * trace(float2(pixel) + sample[i], scene);
        color = select(12.92 * color, 1.055 * pow(color, float3(1./2.4)) - .055, color > .0031308);
        target.write(float4(color,1.),pixel);
    }
    """#
}
