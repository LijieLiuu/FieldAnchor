import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FieldAnchor

@Suite("Spatial HEIC snapshots", .serialized)
struct SpatialPhotoTests {
    @Test func subpixelFadeTailDoesNotProduceAnEmptyStill() async throws {
        let limit: Float = 0.5 / 255
        #expect(SpatialPhoto.visibilityProblem(opacity: limit.nextDown) == .tooFaint)
        #expect(SpatialPhoto.visibilityProblem(opacity: limit) == nil)
        #expect(SpatialPhoto.visibilityProblem(opacity: 0) == .pose)
        #expect(SpatialPhoto.visibilityProblem(opacity: .nan) == .pose)
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        func problem(at time: Double) -> SpatialPhoto.Problem? {
            let state = replay.sample(at: time).state
            return SpatialPhoto.visibilityProblem(opacity: state.opacity(lossDuration: replay.parameters.temporaryLossDuration))
        }
        #expect(problem(at: 2.5) == nil)
        #expect(problem(at: 4.183333) == nil)
        #expect(problem(at: 4.216667) == .pose)
        await #expect(throws: SpatialPhoto.Problem.tooFaint) {
            try await SpatialPhoto.encode(replay, at: 4.216666)
        }
    }

    @Test func invalidOrLostFramesCannotProduceAStill() async throws {
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        for t in [-1, .nan, .infinity, 4.5, replay.duration + 1] {
            await #expect(throws: SpatialPhoto.Problem.pose) { try await SpatialPhoto.encode(replay, at: t) }
        }
        for width in [0, 641, Int.max] {
            await #expect(throws: SpatialPhoto.Problem.size) {
                try await SpatialPhoto.encode(replay, at: 0, width: width)
            }
        }
    }

    @Test(.enabled(if: SpatialPhoto.isSupported, "Image I/O needs a HEIC encoder"))
    func exactInstantSurvivesMetadataAndPixelRoundTrip() async throws {
        // The second pose is visible for just one microsecond, between movie
        // frames. A frame-rounded export would show a lost object instead.
        let first = SpatialTake.Pose(position: .zero, rotation: [0, 0, 0, 1])
        let second = SpatialTake.Pose(position: [0.2, 0, 0], rotation: first.rotation)
        let frames: [SpatialTake.Frame] = [
            .init(timeUs: 0, event: .pose, observation: first, reference: nil),
            .init(timeUs: 1_000_123, event: .pose, observation: second, reference: nil),
            .init(timeUs: 1_000_124, event: .removed, observation: nil, reference: nil)
        ]
        let take = try SpatialTake(source: .arkit, kind: .box, center: [0, 0.06, 0], extent: [0.18, 0.12, 0.18],
                                   parameters: .defaults, frames: frames)
        let replay = PreparedReplay(take)
        let t = frames[1].seconds
        let data = try await SpatialPhoto.encode(replay, at: t, width: 640)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.heic.identifier)
        #expect(CGImageSourceGetCount(source) == 2)
        #expect(CGImageSourceGetPrimaryImageIndex(source) == 0)

        typealias Properties = [CFString: Any]
        let root = try #require(CGImageSourceCopyProperties(source, nil) as? Properties)
        let groups = try #require(root[kCGImagePropertyGroups] as? [Properties])
        let group = try #require(groups.first)
        #expect(groups.count == 1)
        #expect(group[kCGImagePropertyGroupType] as? String == kCGImagePropertyGroupTypeStereoPair as String)
        #expect(group[kCGImagePropertyGroupImageIndexLeft] as? Int == 0)
        #expect(group[kCGImagePropertyGroupImageIndexRight] as? Int == 1)
        let adjustment = try #require(group[kCGImagePropertyGroupImageDisparityAdjustment] as? Int)
        let rig = StageCamera(movie: replay, including: t)
        #expect(adjustment > 0 && adjustment == Int(rig.disparityAdjustment))

        var centers: [CGPoint] = []
        for index in 0...1 {
            let item = try #require(CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? Properties)
            #expect(item[kCGImagePropertyGPSDictionary] == nil)
            let heif = try #require(item[kCGImagePropertyHEIFDictionary] as? Properties)
            let model = try #require(heif[kIIOMetadata_CameraModelKey] as? Properties)
            #expect(model[kIIOCameraModel_ModelType] as? String == kIIOCameraModelType_SimplifiedPinhole as String)
            let k = try #require(model[kIIOCameraModel_Intrinsics] as? [Double])
            try #require(k.count == 9)
            #expect(abs(k[0] - 320 / tan(27.0 * Double.pi / 180)) < 0.001)
            #expect(k == [k[0], 0, 320, 0, k[0], 180, 0, 0, 1])
            let extrinsics = try #require(heif[kIIOMetadata_CameraExtrinsicsKey] as? Properties)
            let position = try #require(extrinsics[kIIOCameraExtrinsics_Position] as? [Double])
            let rotation = try #require(extrinsics[kIIOCameraExtrinsics_Rotation] as? [Double])
            #expect(rotation == [1, 0, 0, 0, 1, 0, 0, 0, 1])
            try #require(position.count == 3)
            #expect(abs(position[0] - 0.012 * Double(index)) < 1e-6)
            #expect(position[1] == 0 && position[2] == 0)
            let image = try #require(CGImageSourceCreateImageAtIndex(source, index, nil))
            #expect(image.width == 640 && image.height == 360)
            centers.append(try highlightCenter(image))
        }

        // The bright object occupies a range of depths. Its aggregate
        // disparity should still agree closely with that of the center.
        let view = rig.projection(in: CGSize(width: 640, height: 360))
        let depth = view.depth(second.matrix.transformPoint(take.center))
        let expected = CGFloat(view.focal * 0.012 / depth)
        #expect(centers[0].x > centers[1].x && centers[1].x > 320)
        #expect(abs(centers[0].x - centers[1].x - expected) < 1.5)
        #expect(abs(centers[0].y - centers[1].y) < 1)
    }

    @MainActor
    @Test(.enabled(if: SpatialPhoto.isSupported, "Image I/O needs a HEIC encoder"))
    func studioExportsOnlyTheCurrentPhotoAndRecoversAfterCancellation() async throws {
        let files = StudioFiles()
        let replay = PreparedReplay(try TrackingScenario.hiddenStop.makeTake())
        func waitForExport() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while files.activity != nil {
                try #require(ContinuousClock.now < deadline, "Timed out preparing a spatial photo")
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        files.savePhoto(replay, at: 1)
        #expect(files.busy)
        files.cancel()
        #expect(!files.busy && files.document == nil)
        files.savePhoto(replay, at: 4.5)
        try await waitForExport()
        #expect(files.problem == SpatialPhoto.Problem.pose.localizedDescription)
        #expect(!files.busy && files.document == nil && !files.exporting)

        files.problem = nil
        files.savePhoto(replay, at: 1.625)
        files.savePhoto(replay, at: 4.5)
        try await waitForExport()
        #expect(files.exporting && files.problem == nil && files.type == .heic)
        let data = try #require(files.document?.data)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        #expect(CGImageSourceGetCount(source) == 2)
        for eye in 0...1 {
            let image = try #require(CGImageSourceCreateImageAtIndex(source, eye, nil))
            #expect(image.width == 1920 && image.height == 1080)
        }
        files.discardExport()
        #expect(!files.busy && files.document == nil)
    }

    private func highlightCenter(_ image: CGImage) throws -> CGPoint {
        let w = image.width
        let h = image.height
        let gray = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                        bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        gray.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = try #require(gray.data).assumingMemoryBound(to: UInt8.self)
        var x = 0
        var y = 0
        var total = 0
        for i in 0..<(w * h) {
            let weight = max(0, Int(pixels[i]) - 128)
            x += weight * (i % w)
            y += weight * (i / w)
            total += weight
        }
        try #require(total > 0)
        return CGPoint(x: Double(x) / Double(total), y: Double(y) / Double(total))
    }
}
