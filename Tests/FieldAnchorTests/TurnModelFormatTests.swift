import AVFoundation
import Foundation
import Testing
import VideoToolbox
@testable import FieldAnchor

@Suite("Turn model interchange", .serialized)
struct TurnModelFormatTests {
    /// Canonical pre-v3 JSON, independent of the current encoder and filter defaults.
    private func legacyJSON(dual: Bool) -> Data {
        let sensor = dual ? #""sensorTimeUs":-10000,"# : ""
        let timing = dual ? #""timing":"provider","# : ""
        let json = #"""
        {"center":[0,0.06,0],"extent":[0.18,0.12,0.18],"frames":[
        {"event":"pose","observation":{"position":[0,0,0],"rotation":[0,0,0,1]},\#(sensor)"timeUs":0},
        {"event":"end","timeUs":100000}],"kind":"phone","parameters":{
        "fullOrientation":false,"maxPredictionStepMeters":0.04,"positionDeadbandMeters":0.003,
        "positionLerpFactor":0.18,"predictionAlpha":0.36,"predictionBeta":0.045,"predictionLeadTime":0.08,
        "temporaryLossDuration":0.75,"yawFlipThresholdRadians":1.7,"yawLerpFactor":0.16},
        "source":"arkit",\#(timing)"version":\#(dual ? 2 : 1)}
        """#
        return Data(json.filter { !$0.isWhitespace }.utf8)
    }

    private func version(for model: TurnModel) -> Int {
        switch model {
        case .sustained: 3
        case .adaptive: 4
        }
    }

    @Test(arguments: [false, true], [TurnModel.sustained, .adaptive])
    func optInAndBackPreservesLegacyBytes(dual: Bool, model: TurnModel) throws {
        let bytes = legacyJSON(dual: dual)
        let original = try SpatialTake.decode(bytes)
        #expect(try original.encode() == bytes)
        var settings = original.parameters
        settings.turnModel = model
        let updated = try original.withParameters(settings)
        #expect(updated.version == version(for: model))
        #expect(updated.timing == original.timing && updated.frames == original.frames)
        let reopened = try SpatialTake.decode(updated.encode())
        #expect(reopened == updated)
        #expect(try reopened.withParameters(original.parameters).encode() == bytes)
    }

    @Test(arguments: [false, true], [TurnModel.sustained, .adaptive])
    func inconsistentVersionModelAndClocksAreRejected(dual: Bool, model: TurnModel) throws {
        let bytes = legacyJSON(dual: dual)
        let original = try SpatialTake.decode(bytes)
        var settings = original.parameters
        settings.turnModel = model
        let text = String(decoding: try original.withParameters(settings).encode(), as: UTF8.self)
        let expected = version(for: model)
        for version in 1...4 where version != expected {
            let wrong = text.replacingOccurrences(of: #""version":\#(expected)"#, with: #""version":\#(version)"#)
            #expect(throws: SpatialTake.Problem.version) { try SpatialTake.decode(Data(wrong.utf8)) }
        }
        let absent = text.replacingOccurrences(of: #""turnModel":"\#(model.rawValue)","#, with: "")
        #expect(throws: SpatialTake.Problem.version) { try SpatialTake.decode(Data(absent.utf8)) }
        let unknown = text.replacingOccurrences(of: model.rawValue, with: "unknown")
        #expect(throws: DecodingError.self) { try SpatialTake.decode(Data(unknown.utf8)) }
        let clock = #""timing":"provider","#
        let inconsistent = dual ? text.replacingOccurrences(of: clock, with: "") :
            text.replacingOccurrences(of: #""version""#, with: clock + #""version""#)
        #expect(throws: SpatialTake.Problem.timing) { try SpatialTake.decode(Data(inconsistent.utf8)) }
    }

    @available(macOS 26, *)
    @Test(arguments: [TurnModel.sustained, .adaptive])
    func standardMovie(model: TurnModel) async throws {
        try await roundTrip(.standard, dual: false, model: model)
    }

    @available(macOS 26, *)
    @Test(.enabled(if: VTIsStereoMVHEVCEncodeSupported() && VTIsStereoMVHEVCDecodeSupported(),
                   "Requires a stereo MV-HEVC encoder and decoder"), arguments: [TurnModel.sustained, .adaptive])
    func spatialMovie(model: TurnModel) async throws {
        try await roundTrip(.spatial, dual: true, model: model)
    }

    @available(macOS 26, *)
    private func roundTrip(_ format: TakeMovie.Format, dual: Bool, model: TurnModel) async throws {
        let original = try SpatialTake.decode(legacyJSON(dual: dual))
        var settings = original.parameters
        settings.turnModel = model
        let tuned = PreparedReplay(retuning: PreparedReplay(original), parameters: settings)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        let other = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: other)
        }
        try await TakeMovie(tuned, format: format, width: 640).write(to: url)
        let imported = try await TakeMovie.inspect(url)
        #expect(imported.format == format)
        #expect(imported.take == (try original.withParameters(settings)))

        // Replace just the QuickTime key with a same-length legacy key.
        var bytes = try Data(contentsOf: url)
        let span = try #require(bytes.range(of: Data("com.fieldanchor.spatial-take.v\(version(for: model))".utf8)))
        let legacyKey = Data("com.fieldanchor.spatial-take.v\(original.version)".utf8)
        bytes.replaceSubrange(span, with: legacyKey)
        try bytes.write(to: other)
        await #expect(throws: MovieProblem.unsupported) { try await TakeMovie.inspect(other) }
        try FileManager.default.removeItem(at: other)

        let reset = PreparedReplay(retuning: PreparedReplay(imported.take), parameters: original.parameters)
        try await TakeMovie(reset, format: format, width: 640).write(to: other)
        #expect(try await TakeMovie.read(other) == original)
        #expect(try Data(contentsOf: other).range(of: legacyKey) != nil)
    }
}
