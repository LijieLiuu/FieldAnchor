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

    static let maximumFileBytes = 16 * 1_024 * 1_024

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
        guard let checked = validatedSource(data as Data),
              checked.calibration.size == calibration.size,
              checked.calibration.adjustment == calibration.adjustment else { throw Problem.calibration }
        return data as Data
    }

    struct Calibration {
        let size: CGSize
        let focal: Double
        let adjustment: Int
        var baseline = Double(StageCamera.baselineMeters)

        fileprivate var intrinsics: [Double] {
            [focal, 0, size.width / 2, 0, focal, size.height / 2, 0, 0, 1]
        }
        fileprivate let rotation: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]

        // Image I/O uses meters in the left camera's coordinate system.
        fileprivate func position(left: Bool) -> [Double] {
            [left ? 0 : baseline, 0, 0]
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
    }

    /// Preflight both views before decoding either. This profile lets the
    /// inspector use the same projection assumptions for saved and new stills.
    /// It describes compatible files, not provenance or every valid HEIC.
    static func validatedSource(_ data: Data) -> (source: CGImageSource, calibration: Calibration)? {
        typealias Properties = [CFString: Any]
        guard !data.isEmpty, data.count <= maximumFileBytes else { return nil }
        var options: Properties = [kCGImageSourceShouldCache: false]
        #if compiler(>=6.4)
        if #available(macOS 27.0, visionOS 27.0, *) {
            options[kCGImageSourceAllowableTypes] = [UTType.heic.identifier]
        }
        #endif
        let closest = StageCamera(focus: .zero, distance: StageCamera.minimumDistance)
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary),
              CGImageSourceGetType(source) as String? == UTType.heic.identifier,
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) == 2, CGImageSourceGetPrimaryImageIndex(source) == 0,
              let root = CGImageSourceCopyProperties(source, nil) as? Properties,
              let groups = root[kCGImagePropertyGroups] as? [Properties], groups.count == 1,
              let group = groups.first,
              group[kCGImagePropertyGroupType] as? String == kCGImagePropertyGroupTypeStereoPair as String,
              group[kCGImagePropertyGroupIndex] as? Int == 0,
              group[kCGImagePropertyGroupImageIndexLeft] as? Int == 0,
              group[kCGImagePropertyGroupImageIndexRight] as? Int == 1,
              let shift = group[kCGImagePropertyGroupImageDisparityAdjustment] as? Int,
              (1...Int(closest.disparityAdjustment)).contains(shift) else { return nil }

        func near(_ actual: [Double], _ expected: [Double], _ tolerance: Double) -> Bool {
            actual.count == expected.count && zip(actual, expected).allSatisfy { abs($0 - $1) < tolerance }
        }
        func eye(_ index: Int) -> (size: CGSize, focal: Double, x: Double)? {
            guard let item = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? Properties,
                  let width = item[kCGImagePropertyPixelWidth] as? Int,
                  let height = item[kCGImagePropertyPixelHeight] as? Int,
                  (320...1920).contains(width), width.isMultiple(of: 32), height == width * 9 / 16,
                  (item[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
                  let heif = item[kCGImagePropertyHEIFDictionary] as? Properties,
                  let model = heif[kIIOMetadata_CameraModelKey] as? Properties,
                  model[kIIOCameraModel_ModelType] as? String == kIIOCameraModelType_SimplifiedPinhole as String,
                  let k = model[kIIOCameraModel_Intrinsics] as? [Double],
                  let pose = heif[kIIOMetadata_CameraExtrinsicsKey] as? Properties,
                  let rotation = pose[kIIOCameraExtrinsics_Rotation] as? [Double],
                  let translation = pose[kIIOCameraExtrinsics_Position] as? [Double] else { return nil }
            let size = CGSize(width: width, height: height)
            let rig = Calibration(size: size, focal: Double(closest.projection(in: size).focal), adjustment: shift)
            guard near(k, rig.intrinsics, 0.001), near(rotation, rig.rotation, 1e-6),
                  near(translation, rig.position(left: index == 0), 1e-6) else { return nil }
            return (size, k[0], translation[0])
        }
        guard let l = eye(0), let r = eye(1), l.size == r.size, l.focal == r.focal else { return nil }
        return (source, Calibration(size: l.size, focal: l.focal, adjustment: shift, baseline: r.x - l.x))
    }
}
