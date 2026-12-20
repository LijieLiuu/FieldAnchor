import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A still of the estimated field at one exact instant. No source poses,
/// absolute camera positions, probe readings or HUD are embedded in the file.
/// https://developer.apple.com/documentation/imageio/writing-spatial-photos
enum SpatialPhoto {
    enum Problem: String, LocalizedError {
        case unavailable = "Spatial HEIC export is unavailable on this device."
        case size = "Use a width from 320 through 1920 pixels in steps of 32."
        case pose = "Choose an instant with a visible tracking estimate."
        case tooFaint = "The estimate is too faint for a still. Choose an earlier instant or a tracked pose."
        case encoding = "The spatial photo could not be encoded."
        case calibration = "Image I/O did not preserve the stereo camera calibration."
        var errorDescription: String? { rawValue }
    }

    static let isSupported = (CGImageDestinationCopyTypeIdentifiers() as? [String])?
        .contains(UTType.heic.identifier) == true

    /// Keep a still only if a fully covered, full-contrast stroke can
    /// contribute at least half an 8-bit level. Multiple strokes can add up.
    /// This is a presentation policy for single images. Movie fades continue.
    static func visibilityProblem(opacity: Float) -> Problem? {
        guard opacity > 0 else { return .pose }
        return opacity < 0.5 / 255 ? .tooFaint : nil
    }

    static func encode(_ replay: PreparedReplay, at time: Double, width: Int = 1920) async throws -> Data {
        try Task.checkCancellation()
        guard (320...1920).contains(width), width.isMultiple(of: 32) else { throw Problem.size }
        guard (0...replay.duration).contains(time) else { throw Problem.pose }
        let frame = replay.sample(at: time)
        let opacity = frame.state.opacity(lossDuration: replay.parameters.temporaryLossDuration)
        if let problem = visibilityProblem(opacity: opacity) { throw problem }
        guard isSupported else { throw Problem.unavailable }
        let camera = StageCamera(movie: replay, including: time)
        let size = CGSize(width: width, height: width * 9 / 16)
        let data = NSMutableData()
        let primary = [kCGImagePropertyPrimaryImage: 0] as CFDictionary
        guard let destination = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 2, primary),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { throw Problem.encoding }

        let focal = Double(camera.projection(in: size).focal)
        let calibration = Calibration(size: size, focal: focal, adjustment: Int(camera.disparityAdjustment))
        for eye in [StageCamera.Eye.left, .right] {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let context = CGContext(data: nil, width: width, height: Int(size.height),
                                              bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                    throw Problem.encoding
                }
                context.translateBy(x: 0, y: size.height)
                context.scaleBy(x: 1, y: -1)
                StagePainter(context, size: size, camera: camera, eye: eye, frame: frame,
                             parameters: replay.parameters, options: .init(showReference: false, showRaw: false)).draw()
                guard let image = context.makeImage() else { throw Problem.encoding }
                CGImageDestinationAddImage(destination, image, calibration.properties(left: eye == .left))
            }
        }
        try Task.checkCancellation()
        guard CGImageDestinationFinalize(destination) else { throw Problem.encoding }
        try Task.checkCancellation()
        guard calibration.matches(data) else { throw Problem.calibration }
        return data as Data
    }

    private struct Calibration {
        let size: CGSize
        let focal: Double
        let adjustment: Int

        private var intrinsics: [Double] {
            [focal, 0, size.width / 2, 0, focal, size.height / 2, 0, 0, 1]
        }
        private let rotation: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]

        // Image I/O uses meters in the left camera's coordinate system.
        private func position(left: Bool) -> [Double] {
            [left ? 0 : Double(StageCamera.baselineMeters), 0, 0]
        }

        func properties(left: Bool) -> CFDictionary {
            let flag = left ? kCGImagePropertyGroupImageIsLeftImage : kCGImagePropertyGroupImageIsRightImage
            let group: [CFString: Any] = [
                flag: true, kCGImagePropertyGroupIndex: 0,
                kCGImagePropertyGroupType: kCGImagePropertyGroupTypeStereoPair,
                kCGImagePropertyGroupImageDisparityAdjustment: adjustment
            ]
            let model: [CFString: Any] = [
                kIIOCameraModel_ModelType: kIIOCameraModelType_SimplifiedPinhole,
                kIIOCameraModel_Intrinsics: intrinsics
            ]
            let extrinsics = [kIIOCameraExtrinsics_Position: position(left: left), kIIOCameraExtrinsics_Rotation: rotation]
            let heif: [CFString: Any] = [kIIOMetadata_CameraModelKey: model, kIIOMetadata_CameraExtrinsicsKey: extrinsics]
            return [kCGImagePropertyGroups: group, kCGImagePropertyHEIFDictionary: heif,
                    kCGImagePropertyHasAlpha: false, kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary
        }

        // An HEIC writer may succeed even if it drops spatial metadata.
        // Verify its result before exposing a file as a spatial photo.
        func matches(_ data: CFData) -> Bool {
            typealias Properties = [CFString: Any]
            guard let source = CGImageSourceCreateWithData(data, nil),
                  CGImageSourceGetCount(source) == 2, CGImageSourceGetPrimaryImageIndex(source) == 0,
                  let root = CGImageSourceCopyProperties(source, nil) as? Properties,
                  let groups = root[kCGImagePropertyGroups] as? [Properties], groups.count == 1,
                  let group = groups.first,
                  group[kCGImagePropertyGroupType] as? String == kCGImagePropertyGroupTypeStereoPair as String,
                  group[kCGImagePropertyGroupIndex] as? Int == 0,
                  group[kCGImagePropertyGroupImageIndexLeft] as? Int == 0,
                  group[kCGImagePropertyGroupImageIndexRight] as? Int == 1,
                  group[kCGImagePropertyGroupImageDisparityAdjustment] as? Int == adjustment else { return false }

            func near(_ value: Any?, _ expected: [Double], tolerance: Double) -> Bool {
                guard let actual = value as? [Double], actual.count == expected.count else { return false }
                return zip(actual, expected).allSatisfy { abs($0 - $1) < tolerance }
            }

            for index in 0...1 {
                guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? Properties,
                      properties[kCGImagePropertyPixelWidth] as? Int == Int(size.width),
                      properties[kCGImagePropertyPixelHeight] as? Int == Int(size.height),
                      let heif = properties[kCGImagePropertyHEIFDictionary] as? Properties,
                      let model = heif[kIIOMetadata_CameraModelKey] as? Properties,
                      model[kIIOCameraModel_ModelType] as? String == kIIOCameraModelType_SimplifiedPinhole as String,
                      near(model[kIIOCameraModel_Intrinsics], intrinsics, tolerance: 0.001),
                      let external = heif[kIIOMetadata_CameraExtrinsicsKey] as? Properties,
                      near(external[kIIOCameraExtrinsics_Position], position(left: index == 0), tolerance: 1e-6),
                      near(external[kIIOCameraExtrinsics_Rotation], rotation, tolerance: 1e-6) else { return false }
            }
            return true
        }
    }
}
