import AVFoundation
import CoreGraphics
import Foundation
import simd

/// A picture selection is a value, independent of the playhead and estimator.
/// Only a decoded pair from the current request can create a still.
struct StereoStill: Sendable {
    let pair: StereoInspection
    let index: Int
    let pts: CMTime
    private let file: ScopedFile
    private let stamp: ScopedFile.MovieStamp

    /// No public initializer that might combine one request's pixels with
    /// another request's time. Keep the file grant alive with the pictures.
    @available(macOS 26, visionOS 26, *)
    init(movie: ExternalStereoMovie, index: Int) async throws {
        pair = try await movie.decode(index)
        self.index = index
        pts = movie.timestamps[index]
        file = movie.file
        stamp = movie.stamp
    }

    @available(macOS 26, visionOS 26, *)
    init(frame: StereoMovieFrame) async throws {
        stamp = try await frame.file.originalMovieStamp()
        pair = try await frame.decode()
        index = frame.timing.index
        pts = frame.timing.pts
        file = frame.file
    }

    func belongs(to movie: ExternalStereoMovie, at selection: Int) -> Bool {
        pair.isExternal && movie.stereoEnabled && file === movie.file && stamp == movie.stamp
            && selection == index && movie.timestamps.indices.contains(index) && pts == movie.timestamps[index]
    }

    func belongs(to frame: StereoMovieFrame) -> Bool {
        !pair.isExternal && file === frame.file && index == frame.timing.index && pts == frame.timing.pts
    }

    private func checkFile() throws {
        try Task.checkCancellation()
        guard try ScopedFile.MovieStamp(file.url) == stamp else { throw ExternalStereoMovie.Problem.changed }
    }

    enum Quality: Double, Sendable {
        case standard = 0.95
        case maximum = 1
    }

    struct Photo: Sendable {
        let quality: Quality
        let data: Data
        let decoded: StereoInspection
    }

    enum Problem: String, LocalizedError {
        case color = "Freeze requires a movie with supported SDR color tags."
        case concern = "The views show a consistent vertical shift or negative disparity. Inspect the matches before choosing another pair."
        case mismatch = "The exported photo’s camera profile changed."
        var errorDescription: String? { rawValue }
    }

    /// Review guard only. Agreement from sparse patches cannot certify comfort.
    /// The virtual rig's metric depth limits do not apply to external movies.
    static func needsReview(_ pair: StereoInspection) -> Bool {
        let matches = pair.matches
        guard matches.count >= 8 else { return false }
        let quorum = (3 * matches.count + 4) / 5
        return matches.count { $0.verticalOffset >= 2 } >= quorum
            || matches.count { $0.verticalOffset <= -2 } >= quorum
            || matches.count { $0.disparity < -1 } >= quorum
    }

    @available(macOS 26, visionOS 26, *)
    func prepare(quality: Quality = .standard) async throws -> Photo {
        try checkFile()
        // A pinhole approximation cannot represent explicit per-lens
        // calibration. Keep such assets inspectable without converting them.
        guard let asset = file.movieAsset,
              let track = try await asset.loadTracks(withMediaType: .video).first,
              let format = try await track.load(.formatDescriptions).first,
              let info = CMFormatDescriptionGetExtensions(format) as? [String: Any],
              info[kCMFormatDescriptionExtension_CameraCalibrationDataLensCollection as String] == nil
        else { throw SpatialPhoto.Problem.profile }
        guard try await !track.load(.mediaCharacteristics).contains(.containsHDRVideo),
              TakeMovie.supportsSDR(info, allowLegacySRGB: !pair.isExternal) else { throw Problem.color }
        guard !Self.needsReview(pair) else { throw Problem.concern }
        let data = try await SpatialPhoto.encode(pair: pair, quality: quality.rawValue)
        let decoded = try await StereoInspection.analyze(data, allowCalibrated: pair.isExternal, forComparison: true)
        try Task.checkCancellation()
        guard decoded.isExternal == pair.isExternal else { throw Problem.mismatch }
        guard !Self.needsReview(decoded) else { throw Problem.concern }
        try checkFile()
        return Photo(quality: quality, data: data, decoded: decoded)
    }
}

/// Compare the rendered sRGB code values, not perceived distortion, scene
/// radiance or the pre-compression source. Alpha is not part of the score.
struct StereoPixelError: Sendable {
    let map: CGImage
    let rms: Double
    let peak: Int
    let peakX: Int
    let peakY: Int
    var psnr: Double? { rms > 0 ? 20 * log10(255 / rms) : nil }
    static let gain = 16

    static func measure(_ source: CGImage, _ photo: CGImage) async throws -> Self {
        try Task.checkCancellation()
        let width = source.width, height = source.height
        guard width == photo.width, height == photo.height, width > 0, height > 0,
              width <= 1920, height <= 1920, width * height <= 1920 * 1080,
              let rgb = CGColorSpace(name: CGColorSpace.sRGB) else { throw StereoInspection.Problem.decode }
        func raster(_ image: CGImage) throws -> CGContext {
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: rgb,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw StereoInspection.Problem.decode }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return context
        }
        let a = try raster(source)
        let b = try raster(photo)
        guard let left = a.data?.assumingMemoryBound(to: UInt8.self),
              let right = b.data?.assumingMemoryBound(to: UInt8.self) else { throw StereoInspection.Problem.decode }
        // Reuse one scratch context for the error map. One call owns two
        // bounded rasters. Inputs stay immutable even if a view is dismissed.
        var sum = 0, peak = 0, peakX = 0, peakY = 0
        return try withExtendedLifetime((a, b)) {
            for y in 0..<height {
                if y.isMultiple(of: 32) { try Task.checkCancellation() }
                let start = y * width * 4
                let result = row(left + start, right + start, width, peak)
                sum += result.sum
                if result.peak > peak {
                    peak = result.peak
                    peakX = result.x
                    peakY = y
                }
            }
            guard let map = a.makeImage() else { throw StereoInspection.Problem.decode }
            return Self(map: map, rms: sqrt(Double(sum) / Double(width * height * 3)),
                        peak: peak, peakX: peakX, peakY: peakY)
        }
    }

    /// The same source-pixel rectangle for all three crops, including edges.
    func crop(side: Int) -> CGRect {
        let size = max(1, min(side, map.width, map.height))
        let x = min(max(0, peakX - size / 2), map.width - size)
        let y = min(max(0, peakY - size / 2), map.height - size)
        return CGRect(x: x, y: y, width: size, height: size)
    }

    /// Four RGBX pixels at a time. Peak ties keep the earliest raster pixel.
    /// The caller changes the global peak location only when peak > previousPeak.
    private static func row(_ source: UnsafeMutablePointer<UInt8>, _ photo: UnsafePointer<UInt8>,
                            _ width: Int, _ previousPeak: Int) -> (sum: Int, peak: Int, x: Int) {
        typealias Pixels = SIMD4<UInt32>
        #if _endian(little)
        let (r, g, b, skip): (UInt32, UInt32, UInt32, UInt32) = (0, 8, 16, 24)
        #else
        let (r, g, b, skip): (UInt32, UInt32, UInt32, UInt32) = (24, 16, 8, 0)
        #endif
        let mask = Pixels(repeating: 255)
        let scale = UInt32(gain)
        // At most 1,920 × 3 × 255² per row, safely within UInt32.
        var sum = Pixels.zero
        var peak = previousPeak, first = 0, x = 0
        while x + 4 <= width {
            let left = UnsafeRawPointer(source).loadUnaligned(fromByteOffset: x * 4, as: Pixels.self)
            let right = UnsafeRawPointer(photo).loadUnaligned(fromByteOffset: x * 4, as: Pixels.self)
            func difference(_ shift: UInt32) -> Pixels {
                let a = (left &>> shift) & mask
                let b = (right &>> shift) & mask
                return simd_max(a, b) &- simd_min(a, b)
            }
            let red = difference(r), green = difference(g), blue = difference(b)
            let highest = simd_max(simd_max(red, green), blue)
            let candidate = simd_reduce_max(highest)
            if candidate > peak {
                peak = Int(candidate)
                for lane in 0..<4 where highest[lane] == candidate {
                    first = x + lane
                    break
                }
            }
            sum &+= red &* red
            sum &+= green &* green
            sum &+= blue &* blue
            var result = left & (mask &<< skip)
            result |= simd_min(red &* scale, mask) &<< r
            result |= simd_min(green &* scale, mask) &<< g
            result |= simd_min(blue &* scale, mask) &<< b
            UnsafeMutableRawPointer(source).storeBytes(of: result, toByteOffset: x * 4, as: Pixels.self)
            x += 4
        }
        var total = Int(sum.wrappedSum())
        for pixel in x..<width {
            for channel in 0..<3 {
                let i = 4 * pixel + channel
                let delta = abs(Int(source[i]) - Int(photo[i]))
                total += delta * delta
                if delta > peak { peak = delta; first = pixel }
                source[i] = UInt8(clamping: delta * gain)
            }
        }
        return (total, peak, first)
    }
}
