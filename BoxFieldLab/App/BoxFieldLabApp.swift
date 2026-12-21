import SwiftUI

@main
struct BoxFieldLabApp: App {
    @State private var studio = AppModel()

    var body: some Scene {
        #if os(macOS)
        Window("FieldAnchor", id: "studio") {
            RootView(studio: studio)
        }
        .defaultSize(width: 1190, height: 790)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Take, Movie or Photo…") { studio.files.requestOpen() }
                    .keyboardShortcut("o")
                    .disabled(!studio.files.canOpen || studio.live.recordingActive || studio.issue != nil)
            }
            CommandGroup(after: .toolbar) {
                Button("Inspect Pose Timing…") { studio.files.inspectPoseTiming(in: studio) }
                    .keyboardShortcut("i")
                    .disabled(!studio.files.canOpen || !studio.isReplay || studio.retuning || studio.issue != nil)
            }
            CommandMenu("Demo") {
                ForEach(Array(StudioDemo.allCases.enumerated()), id: \.offset) { index, example in
                    Button(example.rawValue) { studio.files.openDemo(example, in: studio) }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.command])
                        .disabled(!studio.files.canOpen || studio.live.recordingActive || studio.issue != nil)
                }
                if studio.files.timingDemoURL != nil || studio.files.photoDemoURL != nil ||
                    studio.files.inputDemoURL != nil { Divider() }
                if studio.files.timingDemoURL != nil {
                    Button("Solar & Lunar Timing") { studio.files.requestLab(.movie, in: studio) }
                        .keyboardShortcut("6")
                        .disabled(!studio.files.canOpen || studio.live.recordingActive || studio.issue != nil)
                }
                if studio.files.photoDemoURL != nil {
                    Button("Pair 121 Photo") { studio.files.requestLab(.photo, in: studio) }
                        .keyboardShortcut("7")
                        .disabled(!studio.files.canOpen || studio.live.recordingActive || studio.issue != nil)
                }
                if studio.files.inputDemoURL != nil {
                    Button("Motion Inputs") { studio.files.requestLab(.inputs, in: studio) }
                        .keyboardShortcut("8")
                        .disabled(!studio.files.canOpen || studio.live.recordingActive || studio.issue != nil)
                }
            }
        }
        #else
        WindowGroup(id: "studio") {
            RootView(studio: studio)
        }
        .windowStyle(.plain)
        .defaultSize(width: 1200, height: 815)
        .defaultWindowPlacement { _, context in
            // Place the comparison window beside the first studio. Keep
            // system placement for the first and any additional windows.
            let studios = context.windows.filter { $0.id == "studio" }
            guard studios.count == 1, let first = studios.first else { return WindowPlacement(nil) }
            return WindowPlacement(.trailing(first), size: CGSize(width: 970, height: 710))
        }
        .windowResizability(.contentMinSize)

        ImmersiveSpace(id: AppModel.immersiveSpaceID) {
            ImmersiveTrackingView(studio: studio)
        }
        .immersionStyle(selection: .constant(.mixed), in: .mixed)
        #endif
    }
}
