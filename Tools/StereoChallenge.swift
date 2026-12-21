import AVFoundation
import CoreGraphics
import Foundation
import VideoToolbox

// This executable alone shadows the painter in the real movie writer. The
// app and other tools never compile this file. Both the format and decoder
// paths are otherwise identical, including the tagged layers and calibration.
extension TakeMovie {
    typealias StagePainter = ChallengePainter
}

enum Defect: String, CaseIterable {
    case clean, swapped, duplicate, verticalUp, verticalDown, outsideSearch, missingRight, flat

    static func at(_ index: Int) -> Self {
        // Isolated samples disjoint from the CLI's every-15th checks.
        switch index % 30 {
        case 2: .swapped
        case 6: .duplicate
        case 10: .verticalUp
        case 14: .verticalDown
        case 19: .outsideSearch
        case 23: .missingRight
        case 27: .flat
        default: .clean
        }
    }
}

struct ChallengePainter {
    typealias Backdrop = StagePainter.Backdrop
    let painter: StagePainter
    let blank: Bool
    let context: CGContext

    init(_ context: CGContext, size: CGSize, camera: StageCamera, eye: StageCamera.Eye,
         frame: ReplayFrame, parameters: StabilizerParameters, options: StageOptions) {
        self.context = context
        let defect = Defect.at(Int((frame.time * Double(MovieFrameTime.fps)).rounded()))
        let source: StageCamera.Eye = switch defect {
        case .swapped: eye == .right ? .left : .right
        case .duplicate: .left
        default: eye
        }
        blank = defect == .flat || (defect == .missingRight && eye == .right)
        if eye == .right {
            let dy: CGFloat = switch defect {
            case .verticalUp: -2
            case .verticalDown: 2
            case .outsideSearch: 5
            default: 0
            }
            if dy != 0 {
                // Initialize the strip revealed at the frame edge.
                context.setFillColor(gray: 0, alpha: 1)
                context.fill(CGRect(origin: .zero, size: size))
                context.translateBy(x: 0, y: dy)
            }
        }
        painter = StagePainter(context, size: size, camera: camera, eye: source,
                               frame: frame, parameters: parameters, options: options)
    }

    func draw(backdrop: Backdrop) {
        if blank {
            context.setFillColor(gray: 0.2, alpha: 1)
            context.fill(CGRect(origin: .zero, size: painter.size))
        } else {
            painter.draw(backdrop: backdrop)
        }
    }
    func drawCaptions(take: SpatialTake, onExportBitmap: Bool = false) { preconditionFailure("Stereo study only") }
}

@main enum StereoChallenge {
    static func main() async throws {
        guard #available(macOS 26, *), VTIsStereoMVHEVCEncodeSupported(), VTIsStereoMVHEVCDecodeSupported()
        else { throw MovieProblem.unavailable }
        let args = CommandLine.arguments
        let widths = args.last == "--full" ? [320, 640, 1280, 1920] : [1280]
        let scenarios: [TrackingScenario] = args.last == "--full" ? [.hiddenStop, .phoneLift, .delayedSlide] : [.hiddenStop]
        let directory = URL(fileURLWithPath: args[1], isDirectory: true)
        print("scenario,width,index,defect,spot_sample,attempts,matched,depth,median_x,median_y,vertical_p95,flag")
        for scenario in scenarios {
            let take = try scenario.makeTake()
            for width in widths {
                let file = directory.appendingPathComponent("TEST-ONLY-\(scenario.rawValue)-\(width).mov")
                try await TakeMovie(PreparedReplay(take), format: .spatial, width: width).write(to: file)
                let selection = StereoMovieFrame(file: ScopedFile(file), take: take, time: 0)
                let timeline = try StereoTimeline(await selection.scan(), count: selection.timing.count)
                func number(_ value: Double?) -> String { value.map { String($0) } ?? "" }
                for row in timeline.rows {
                    let defect = Defect.at(row.index)
                    let sampled = row.index.isMultiple(of: 15)
                    precondition(!sampled || defect == .clean)
                    let flag = row.finding?.rawValue ?? ""
                    print("\(scenario.rawValue),\(width),\(row.index),\(defect.rawValue),\(sampled),"
                        + "\(row.attemptedCount),\(row.matchedCount),\(row.depthCount),"
                        + "\(number(row.medianDisparity)),\(number(row.medianVertical)),\(number(row.verticalP95)),\(flag)")
                }
            }
        }
    }
}
