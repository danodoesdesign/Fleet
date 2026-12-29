import BarKitPreviewRender
import DeviceFleetUI
import SwiftUI

if CommandLine.arguments.dropFirst().first == "--record-setup", CommandLine.arguments.count > 2 {
    PreviewRenderer.prepareForCommandLineUse()
    try FlowRecorder.run(
        to: URL(fileURLWithPath: CommandLine.arguments[2]), dark: CommandLine.arguments.contains("--dark"))
    exit(0)
}

let out = CommandLine.arguments.dropFirst().first ?? "build/previews"
PreviewRenderer.prepareForCommandLineUse()
try PreviewRenderer.renderAll(DeviceFleetPreviewState.self, to: out) { state in
    let view = MenuContentView(model: .preview(state), previewState: state)
    if state == .settingsAccessibility {
        return AnyView(view.environment(\.dynamicTypeSize, .accessibility1))
    }
    return AnyView(view)
}
