import BarKit
import DeviceFleetUI
import SwiftUI

@main
@MainActor
struct DeviceFleetApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = DeviceFleetModel.shared

    var body: some Scene {
        MenuBarScene(model: model) { MenuContentView(model: model) }
    }
}

/// Starts and stops the shared model with the app; a reopen brings a hidden
/// menu bar item back. Everything else is `MenuBarAppDelegate`.
final class AppDelegate: MenuBarAppDelegate {
    override var model: (any MenuBarAppModel)? { DeviceFleetModel.shared }
}
