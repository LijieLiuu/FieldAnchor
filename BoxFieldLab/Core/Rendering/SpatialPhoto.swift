import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Spatial HEIC from a reconstructed pose or a decoded movie pair. Neither
/// route writes the take, absolute camera position or source metadata.
/// https://developer.apple.com/documentation/imageio/writing-spatial-photos
enum SpatialPhoto {
    enum Problem: String, LocalizedError {
        case unavailable = "Spatial HEIC export is unavailable on this device."
        case size = "Use a width from 320 through 1920 pixels in steps of 32."
        case pose = "Choose an instant with a visible tracking estimate."
        case tooFaint = "The estimate is too faint for a still. Choose an earlier instant or a tracked pose."
        case encoding = "The spatial photo could not be encoded."
        case profile = "This camera profile cannot be exported as a calibrated spatial photo."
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
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { throw Problem.encoding }
        let focal = Double(camera.projection(in: size).focal)
        let calibration = Calibration(size: size, focal: focal, adjustment: Int(camera.disparityAdjustment))
        return try write(calibration, quality: 0.95) { left in
            guard let context = CGContext(data: nil, width: width, height: Int(size.height),
                                          bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw Problem.encoding
            }
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
            StagePainter(context, size: size, camera: camera, eye: left ? .left : .right, frame: frame,
                         parameters: replay.parameters, options: .init(showReference: false, showRaw: false)).draw()
            guard let image = context.makeImage() else { throw Problem.encoding }
            return image
        }
    }

    /// A movie still takes its pixels from both decoded, tagged views. The
    /// cursor, player, current filter and virtual camera are deliberately absent.
    static func encode(pair: StereoInspection, quality: Double = 0.95) async throws -> Data {
        try Task.checkCancellation()
        guard isSupported else { throw Problem.unavailable }
        guard let calibration = Calibration.moviePair(pair) else { throw Problem.profile }
        return try write(calibration, quality: quality) { $0 ? pair.left : pair.right }
    }

    private static func write(_ calibration: Calibration, quality: Double,
                              image: (Bool) throws -> CGImage) throws -> Data {
        let data = NSMutableData()
        let primary = [kCGImagePropertyPrimaryImage: 0] as CFDictionary
        guard (0...1).contains(quality),
              let destination = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 2, primary)
        else { throw Problem.encoding }
        for left in [true, false] {
            try Task.checkCancellation()
            try autoreleasepool {
                // Never copy a metadata dictionary from a source asset. Only
                // the pixels and the camera model cross the format boundary.
                CGImageDestinationAddImage(destination, try image(left), calibration.properties(left: left, quality: quality))
            }
        }
        try Task.checkCancellation()
        guard CGImageDestinationFinalize(destination) else { throw Problem.encoding }
        try Task.checkCancellation()
        guard let checked = validatedSource(data as Data, allowCalibrated: !calibration.isRenderer),
              checked.calibration.isRenderer == calibration.isRenderer,
              checked.calibration.size == calibration.size,
              checked.calibration.adjustment == calibration.adjustment,
              abs(checked.calibration.baseline - calibration.baseline) < 1e-6,
              abs(checked.calibration.focal - calibration.focal) < 0.001 else { throw Problem.calibration }
        return data as Data
    }

    struct Calibration {
        let size: CGSize
        let focal: Double
        let adjustment: Int
        var baseline = Double(StageCamera.baselineMeters)

        private var hasVirtualOptics: Bool {
            let expected = StageCamera(focus: .zero, distance: StageCamera.minimumDistance)
            return abs(focal - Double(expected.projection(in: size).focal)) < 0.001
                && abs(baseline - Double(StageCamera.baselineMeters)) < 1e-6
        }

        // This describes a compatible camera model. Geometry never authenticates a file.
        var isRenderer: Bool {
            let near = StageCamera(focus: .zero, distance: StageCamera.minimumDistance)
            return hasVirtualOptics && Int(size.width).isMultiple(of: 32) && size.height * 16 == size.width * 9
                && (1...Int(near.disparityAdjustment)).contains(adjustment)
        }

        fileprivate static func fits(_ width: Int, _ height: Int) -> Bool {
            (320...1920).contains(width) && (180...1920).contains(height) && width * height <= 1920 * 1080
        }

        /// Our bounded interchange profile, narrower than Image I/O. Reserve
        /// the renderer's optics so a damaged adjustment cannot relax the checks.
        fileprivate func supported(allowCalibrated: Bool) -> Bool {
            guard Self.fits(Int(size.width), Int(size.height)) else { return false }
            if hasVirtualOptics { return isRenderer }
            return allowCalibrated && (0.001...0.1).contains(baseline) && (-500...500).contains(adjustment)
                && focal >= size.width * 0.5 && focal <= size.width * 3
        }

        static func moviePair(_ pair: StereoInspection) -> Self? {
            let left = pair.left, right = pair.right
            guard left.width == right.width, left.height == right.height,
                  fits(left.width, left.height), (-0.05...0.05).contains(pair.adjustment),
                  left.bitsPerComponent == 8, right.bitsPerComponent == 8,
                  left.colorSpace?.name == CGColorSpace.sRGB, right.colorSpace?.name == CGColorSpace.sRGB
            else { return nil }
            let units = pair.adjustment * 10_000
            guard abs(units.rounded() - units) < 1e-8 else { return nil }
            let result = Self(size: CGSize(width: left.width, height: left.height), focal: pair.focalPixels,
                              adjustment: Int(units.rounded()), baseline: pair.baselineMeters)
            // A foreign movie sharing our exact rig must never silently earn
            // a numerical depth label when the saved photo is opened again.
            guard result.supported(allowCalibrated: pair.isExternal),
                  pair.isExternal != result.isRenderer else { return nil }
            return result
        }

        fileprivate var intrinsics: [Double] {
            [focal, 0, size.width / 2, 0, focal, size.height / 2, 0, 0, 1]
        }
        fileprivate let rotation: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]

        // Image I/O uses meters in the left camera's coordinate system.
        fileprivate func position(left: Bool) -> [Double] {
            [left ? 0 : baseline, 0, 0]
        }

        func properties(left: Bool, quality: Double = 0.95) -> CFDictionary {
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
                    kCGImagePropertyHasAlpha: false, kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        }
    }

    /// Preserve strict verification of rendered photos. Only an explicit
    /// read-only import or movie still can opt into other calibrated pairs.
    static func validatedSource(_ data: Data, allowCalibrated: Bool = false) -> (source: CGImageSource, calibration: Calibration)? {
        typealias Properties = [CFString: Any]
        guard !data.isEmpty, data.count <= maximumFileBytes else { return nil }
        var options: Properties = [kCGImageSourceShouldCache: false]
        #if compiler(>=6.4)
        if #available(macOS 27.0, visionOS 27.0, *) {
            options[kCGImageSourceAllowableTypes] = [UTType.heic.identifier]
        }
        #endif
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary),
              CGImageSourceGetType(source) as String? == UTType.heic.identifier,
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) == 2, CGImageSourceGetPrimaryImageIndex(source) == 0,
              let root = CGImageSourceCopyProperties(source, nil) as? Properties,
              // A gain-mapped HDR photo can look like two ordinary sRGB
              // SDR images to the default decoder. Inspect the directory
              // without decoding any auxiliary surfaces.
              let contents = root[kCGImagePropertyFileContentsDictionary] as? Properties,
              let images = contents[kCGImagePropertyImages] as? [Properties], images.count == 2,
              images.allSatisfy({ item in
                  guard let auxiliary = item[kCGImagePropertyAuxiliaryData] else { return true }
                  return (auxiliary as? [Properties])?.isEmpty == true
              }),
              let groups = root[kCGImagePropertyGroups] as? [Properties], groups.count == 1,
              let group = groups.first,
              group[kCGImagePropertyGroupType] as? String == kCGImagePropertyGroupTypeStereoPair as String,
              group[kCGImagePropertyGroupIndex] as? Int == 0,
              group[kCGImagePropertyGroupImageIndexLeft] as? Int == 0,
              group[kCGImagePropertyGroupImageIndexRight] as? Int == 1,
              let shift = group[kCGImagePropertyGroupImageDisparityAdjustment] as? Int,
              (-500...500).contains(shift) else { return nil }

        func near(_ actual: [Double], _ expected: [Double], _ tolerance: Double) -> Bool {
            actual.count == expected.count && zip(actual, expected).allSatisfy { abs($0 - $1) < tolerance }
        }
        func eye(_ index: Int) -> (size: CGSize, focal: Double, x: Double, coordinateSystem: Int)? {
            guard let item = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? Properties,
                  let width = item[kCGImagePropertyPixelWidth] as? Int,
                  let height = item[kCGImagePropertyPixelHeight] as? Int,
                  Calibration.fits(width, height), item[kCGImagePropertyDepth] as? Int == 8,
                  item[kCGImagePropertyColorModel] as? String == kCGImagePropertyColorModelRGB as String,
                  item[kCGImagePropertyHasAlpha] as? Bool != true,
                  (item[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
                  let heif = item[kCGImagePropertyHEIFDictionary] as? Properties,
                  let model = heif[kIIOMetadata_CameraModelKey] as? Properties,
                  model[kIIOCameraModel_ModelType] as? String == kIIOCameraModelType_SimplifiedPinhole as String,
                  let k = model[kIIOCameraModel_Intrinsics] as? [Double], k.count == 9,
                  let pose = heif[kIIOMetadata_CameraExtrinsicsKey] as? Properties,
                  let rotation = pose[kIIOCameraExtrinsics_Rotation] as? [Double],
                  let translation = pose[kIIOCameraExtrinsics_Position] as? [Double], translation.count == 3
            else { return nil }
            let size = CGSize(width: width, height: height)
            let rig = Calibration(size: size, focal: k[0], adjustment: shift, baseline: translation[0])
            guard near(k, rig.intrinsics, 0.001), near(rotation, rig.rotation, 1e-6),
                  near(translation, rig.position(left: index == 0), 1e-6) else { return nil }
            return (size, k[0], translation[0], pose[kIIOCameraExtrinsics_CoordinateSystemID] as? Int ?? 0)
        }
        guard let l = eye(0), let r = eye(1), l.size == r.size, l.focal == r.focal,
              l.coordinateSystem == r.coordinateSystem else { return nil }
        let rig = Calibration(size: l.size, focal: l.focal, adjustment: shift, baseline: r.x - l.x)
        guard rig.supported(allowCalibrated: allowCalibrated) else { return nil }
        return (source, rig)
    }
}
