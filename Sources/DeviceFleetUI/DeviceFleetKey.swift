import BarKit
import DeviceFleetCore

/// The `UserDefaults` keys this app stores. The raw values are an installed
/// contract: renaming one loses the setting for everyone who has the app, so
/// they must never change.
public enum DeviceFleetKey: String, DefaultsKey {
    /// Whether the menu bar item hides while nothing is connected.
    case showOnlyWhileConnected
    /// Whether devices use the horizontally scrolling circular presentation.
    case compactDevicePresentation
    /// Opt-in recurring discovery and cached status refresh. Off by default.
    case automaticallyRefreshDevices
    /// The stable identity of the device explicitly chosen as the current target.
    case currentDeviceID
    /// The five most recently submitted canonical device-reachable URLs.
    case urlHistory
    /// Curated SF Symbol overrides keyed by stable device identity.
    case deviceIconOverrides
    /// Stable identities hidden from the main fleet until re-enrolled.
    case removedDeviceIDs
    /// What `removedDeviceIDs` held before hidden devices were brought back.
    /// Its presence also records that this has been done, so it happens once.
    case removedDeviceIDsBeforeReturn
}

extension DeviceSetupType {
    func matches(_ device: FleetDevice) -> Bool {
        switch self {
        case .iPhone: device.platform == .apple && device.formFactor == .phone
        case .iPad: device.platform == .apple && device.formFactor == .tablet
        case .android: device.platform == .android
        }
    }
}

extension FleetDevice {
    var defaultIconSymbol: String {
        switch (platform, formFactor) {
        case (.apple, .tablet): "ipad"
        case (.apple, _): "iphone.gen3"
        case (.android, .tablet): "tablet"
        case (.android, _): "smartphone"
        }
    }
}
