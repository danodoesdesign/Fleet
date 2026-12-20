import BarKitPreviewRender
import DeviceFleetUI
import SwiftUI

let out = CommandLine.arguments.dropFirst().first ?? "build/previews"
PreviewRenderer.prepareForCommandLineUse()
try PreviewRenderer.renderAll(DeviceFleetPreviewState.self, to: out) { state in
    let view = MenuContentView(model: .preview(state), previewState: state)
    if state == .settingsAccessibility {
        return AnyView(view.environment(\.dynamicTypeSize, .accessibility1))
    }
    return AnyView(view)
}
