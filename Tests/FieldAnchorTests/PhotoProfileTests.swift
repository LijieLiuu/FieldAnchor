import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FieldAnchor

@Suite("FieldAnchor photo import", .serialized, .enabled(if: SpatialPhoto.isSupported, "Requires HEIC encoding"))
struct PhotoProfileTests {
    private static let maximumShift = Int(StageCamera(focus: .zero, distance: StageCamera.minimumDistance).disparityAdjustment)

    // Encode directly with Image I/O so the app's writer cannot silently fix
    // the property under test. Every fixture contains two decodable images.
    struct Profile: Sendable {
        var width = 320
        var height = 180
        var primary = 0
        var paired = true
        var swapped = false
        var shift = 120
        var fov = 54.0
        var centerOffset = 0.0
        var baseline = 0.012
        var verticalOffset = 0.0
        var rotated = false
        var orientation = 1
        var hdr = false
        var gainMap = false
    }

    private func fixture(_ p: Profile) throws -> Data {
        typealias Properties = [CFString: Any]
        let data = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 2, nil))
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: p.width, height: p.height, bitsPerComponent: 8,
                                             bytesPerRow: p.width * 4, space: space,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let f = Double(p.width) / (2 * tan(p.fov * .pi / 360))
        let cx = Double(p.width) / 2 + p.centerOffset, cy = Double(p.height) / 2
        let intrinsics: [Double] = [f, 0, cx, 0, f, cy, 0, 0, 1]
        let camera: Properties = [
            kIIOCameraModel_ModelType: kIIOCameraModelType_SimplifiedPinhole,
            kIIOCameraModel_Intrinsics: intrinsics
        ]
        for index in 0...1 {
            let left = index == 0
            context.setFillColor(gray: left ? 0.25 : 0.75, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: p.width, height: p.height))
            var image = try #require(context.makeImage())
            if p.hdr {
                let hdr = try #require(CGColorSpace(name: CGColorSpace.itur_2100_HLG))
                image = try #require(image.copy(colorSpace: hdr))
            }
            let rotation: [Double] = p.rotated && !left ? [0, -1, 0, 1, 0, 0, 0, 0, 1] : [1, 0, 0, 0, 1, 0, 0, 0, 1]
            let pose = [kIIOCameraExtrinsics_Rotation: rotation,
                        kIIOCameraExtrinsics_Position: left ? [0, 0, 0] : [p.baseline, p.verticalOffset, 0]]
            let metadata: Properties = [kIIOMetadata_CameraModelKey: camera, kIIOMetadata_CameraExtrinsicsKey: pose]
            // Image I/O can ignore a primary index passed as a destination
            // option. Mark the actual image and verify it survived encoding.
            var item: Properties = [kCGImagePropertyHEIFDictionary: metadata,
                                    kCGImagePropertyOrientation: p.orientation,
                                    kCGImagePropertyPrimaryImage: index == p.primary]
            if p.paired {
                let leftTag = left != p.swapped
                let flag = leftTag ? kCGImagePropertyGroupImageIsLeftImage : kCGImagePropertyGroupImageIsRightImage
                let group: Properties = [flag: true, kCGImagePropertyGroupIndex: 0,
                                         kCGImagePropertyGroupType: kCGImagePropertyGroupTypeStereoPair,
                                         kCGImagePropertyGroupImageDisparityAdjustment: p.shift]
                item[kCGImagePropertyGroups] = group
            }
            CGImageDestinationAddImage(writer, image, item as CFDictionary)
            if p.gainMap {
                // Both base images still decode as SDR. The auxiliary
                // image changes presentation on an HDR-capable reader.
                let metadata = CGImageMetadataCreateMutable()
                let prefix = "HDRGainMap" as CFString
                _ = CGImageMetadataRegisterNamespaceForPrefix(metadata,
                        "http://ns.apple.com/HDRGainMap/1.0/" as CFString, prefix, nil)
                _ = CGImageMetadataSetValueWithPath(metadata, nil, "HDRGainMap:HDRGainMapVersion" as CFString,
                                                     "131072" as CFString)
                _ = CGImageMetadataSetValueWithPath(metadata, nil, "HDRGainMap:HDRGainMapHeadroom" as CFString,
                                                     "4.0" as CFString)
                let description: Properties = [kCGImagePropertyWidth: 160, kCGImagePropertyHeight: 90,
                    kCGImagePropertyBytesPerRow: 160, kCGImagePropertyPixelFormat: UInt32(0x4c303038)] // L008
                let auxiliary: Properties = [kCGImageAuxiliaryDataInfoData: Data(repeating: 128, count: 160 * 90),
                    kCGImageAuxiliaryDataInfoDataDescription: description, kCGImageAuxiliaryDataInfoMetadata: metadata]
                CGImageDestinationAddAuxiliaryDataInfo(writer, kCGImageAuxiliaryDataTypeHDRGainMap, auxiliary as CFDictionary)
            }
        }
        try #require(CGImageDestinationFinalize(writer))
        let source = try #require(CGImageSourceCreateWithData(data, nil))
        try #require(CGImageSourceGetCount(source) == 2)
        try #require(CGImageSourceGetPrimaryImageIndex(source) == p.primary)
        for index in 0...1 {
            try #require(CGImageSourceCreateImageAtIndex(source, index, nil) != nil)
            if p.gainMap {
                let gain = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, kCGImageAuxiliaryDataTypeHDRGainMap)
                try #require(gain != nil)
            }
        }
        return data as Data
    }

    @Test func acceptsBothEndsOfTheAuthoredRangeEvenWithoutMatches() async throws {
        for profile in [Profile(shift: 1), Profile(width: 1920, height: 1080, shift: Self.maximumShift)] {
            let pair = try await StereoInspection.analyze(fixture(profile))
            #expect(pair.adjustment == Double(profile.shift) / 10_000)
            #expect(pair.left.width == profile.width && pair.right.width == profile.width)
            #expect(pair.matches.isEmpty)
        }
    }

    @Test(arguments: [
        Profile(width: 288, height: 162), Profile(width: 1952, height: 1098),
        Profile(width: 336, height: 189), Profile(height: 192),
        Profile(primary: 1), Profile(paired: false), Profile(swapped: true),
        Profile(shift: -1), Profile(shift: 0), Profile(shift: maximumShift + 1),
        Profile(fov: 60), Profile(centerOffset: 2), Profile(baseline: 0.024),
        Profile(verticalOffset: 0.002), Profile(rotated: true), Profile(orientation: 6), Profile(hdr: true), Profile(gainMap: true)
    ])
    func rejectsIncompatiblePairs(_ profile: Profile) async throws {
        let data = try fixture(profile)
        await #expect(throws: StereoInspection.Problem.invalid) { try await StereoInspection.analyze(data) }
    }

    @Test(arguments: [-500, -29, 0, 29, 113, 500])
    func calibratedPairsRetainTheSignedAdjustmentButEarnNoDepth(_ units: Int) async throws {
        let p = Profile(height: 320, shift: units, fov: 46.9, baseline: 0.0118)
        let bytes = try fixture(p)
        let pair = try await StereoInspection.analyze(bytes, allowCalibrated: true)
        #expect(pair.isExternal && pair.adjustment == Double(units) / 10_000)
        #expect(abs(pair.baselineMeters - 0.0118) < 1e-6)
        let sample = StereoInspection.Match(leftPoint: CGPoint(x: 132, y: 59), rightPoint: CGPoint(x: 121, y: 59))
        #expect(pair.estimatedDepth(for: sample) == nil)
        #expect(pair.roundingSensitivity(for: sample) == nil)
        let photo = try await SpatialPhoto.encode(pair: pair)
        #expect(SpatialPhoto.validatedSource(photo) == nil)
        let saved = try await StereoInspection.analyze(photo, allowCalibrated: true)
        #expect(saved.isExternal && saved.adjustment == pair.adjustment)
        #expect(abs(saved.focalPixels - pair.focalPixels) < 0.001)
        #expect(abs(saved.baselineMeters - pair.baselineMeters) < 1e-6)
    }

    @Test(arguments: [
        Profile(width: 288, height: 162), Profile(width: 1952, height: 1098), Profile(height: 1921),
        Profile(primary: 1), Profile(paired: false), Profile(swapped: true),
        Profile(shift: 0), Profile(shift: maximumShift + 1), Profile(shift: -501, fov: 60),
        Profile(shift: 501, fov: 60), Profile(fov: 110), Profile(centerOffset: 2),
        Profile(verticalOffset: 0.002), Profile(rotated: true), Profile(orientation: 6),
        Profile(fov: 48, hdr: true), Profile(fov: 48, gainMap: true)
    ])
    func calibratedReaderRetainsSafetyChecks(_ p: Profile) async throws {
        let bytes = try fixture(p)
        await #expect(throws: StereoInspection.Problem.invalid) {
            try await StereoInspection.analyze(bytes, allowCalibrated: true)
        }
    }

    @Test func foreignMovieWithVirtualCameraSignatureCannotAcquireDepthOnReopen() async throws {
        var pair = try await StereoInspection.analyze(fixture(Profile()))
        #expect(SpatialPhoto.Calibration.moviePair(pair) != nil)
        pair.isExternal = true
        #expect(SpatialPhoto.Calibration.moviePair(pair) == nil)
        await #expect(throws: SpatialPhoto.Problem.profile) { try await SpatialPhoto.encode(pair: pair) }
    }
}
