import CryptoKit
import AVFoundation
import Foundation

/// Only the repeat-encode study builds the writer with this observer. The
/// buffer stays with the writer and never survives the call to observe().
@main enum WriterInputs {
    static func observe(_ pixels: CVReadOnlyPixelBuffer, index: Int) throws {
        var hash = SHA256()
        try pixels.accessUnsafeRawPlaneBytes { planes in
            guard pixels.pixelFormatType.rawValue == kCVPixelFormatType_32BGRA,
                  planes.count == 1, let plane = planes.first, plane.properties.size.width == 1280,
                  plane.properties.size.height == 720 else { throw MovieProblem.pixels }
            let stride = plane.properties.bytesPerRow
            guard stride >= 1280 * 4, stride <= plane.bytes.count / 720 else { throw MovieProblem.pixels }
            for y in 0..<720 {
                let start = stride * y
                hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: plane.bytes[start..<(start + 1280 * 4)]))
            }
        }
        print("\(index),\(hash.finalize().map { String(format: "%02x", $0) }.joined())")
    }

    static func main() async {
        do {
            let args = CommandLine.arguments
            guard args.count == 3, let scenario = TrackingScenario(rawValue: args[1]),
                  [.hiddenStop, .phoneLift, .delayedSlide].contains(scenario) else {
                throw MovieProblem.unsupported
            }
            let file = URL(fileURLWithPath: args[2])
            guard file.pathExtension == "mov", !FileManager.default.fileExists(atPath: file.path) else {
                throw CocoaError(.fileWriteFileExists)
            }
            let take = try scenario.makeTake(hz: scenario == .delayedSlide ? 60 : 30)
            print("index,inputSHA256")
            try await TakeMovie(PreparedReplay(take), format: .standard).write(to: file)
            let saved = try await TakeMovie.inspect(file)
            guard saved.take == take, saved.format == .standard else { throw MovieProblem.unsupported }
        } catch {
            FileHandle.standardError.write(Data("Writer probe failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
