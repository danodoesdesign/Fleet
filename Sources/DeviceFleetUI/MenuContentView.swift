import AppKit
import BarKit
import DeviceFleetCore
import SwiftUI

extension MenuTheme.Metrics {
    static let fleetDeviceIconWidth: CGFloat = 18
    static let fleetFieldSpacing: CGFloat = 7
    static let fleetActionSpacing: CGFloat = 6
    static let fleetStatusDotSize: CGFloat = 7
    static let fleetStatusOutlineWidth: CGFloat = 1.75
    static let fleetUseOutlineWidth: CGFloat = 2
    static let fleetCompactDeviceWidth: CGFloat = 82
    static let fleetURLSubmitSize: CGFloat = 26
    static let fleetLevelStep: Double = 10
    static let fleetLevelMidpoint: Double = 50
    static let fleetSettingsMaximumHeight: CGFloat = 360
}

private extension MenuTheme.Palette {
    static let fleetInUseFill = AnyShapeStyle(Color(nsColor: .systemPurple).opacity(0.22))
}

/// The complete Fleet menu: inventory, target selection, coordinated
/// actions, per-device evidence, and the shared BarKit settings and footer.
public struct MenuContentView: View {
    @Bindable private var model: DeviceFleetModel
    private let previewState: DeviceFleetPreviewState?
    @State private var expandedSetupDeviceID: DeviceID?
    @ScaledMetric(relativeTo: .body) private var compactStripHeight: CGFloat = 88

    public init(model: DeviceFleetModel, previewState: DeviceFleetPreviewState? = nil) {
        self.model = model
        self.previewState = previewState
        _expandedSetupDeviceID = State(
            initialValue: previewState?.setupExpanded == true ? model.focusedDeviceID : nil
        )
    }

    public var body: some View {
        MenuPanel {
            header
        } hero: {
            fleetHero
        } sections: {
            primaryActions
            settings
        } footer: {
            MenuFooterView(
                appName: model.identity.name,
                onRefresh: { model.refresh() },
                onQuit: { model.quit() }
            )
        } takeover: {
            flowTakeover
        }
    }

    private var header: some View {
        MenuHeaderView(
            title: model.identity.name,
            status: model.statusText,
            isError: false,
            isBusy: model.isRefreshing || model.isWorking,
            busyText: model.currentActivity ?? (model.isRefreshing ? "Refreshing" : nil),
            busyAccessibilityLabel: model.currentActivity ?? "Refreshing Fleet"
        )
    }

    private var fleetHero: some View {
        VStack(alignment: .leading, spacing: MenuTheme.Metrics.sectionSpacing) {
            if model.activeFlow == nil, let errorMessage = model.errorMessage {
                MenuNote(errorMessage, style: .error)
                    .padding(.horizontal, MenuTheme.Metrics.rowHorizontalPadding)
            }

            if model.isLoading {
                HStack(spacing: MenuTheme.Metrics.sectionSpacing) {
                    ProgressView()
                        .controlSize(.small)
                    Text(verbatim: "Discovering Apple and Android devices…")
                        .font(MenuTheme.Typography.status)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, MenuTheme.Metrics.rowHorizontalPadding)
                .padding(.vertical, MenuTheme.Metrics.rowVerticalPadding)
                .accessibilityElement(children: .combine)
            } else if model.presentationOrderedDevices.isEmpty {
                VStack(alignment: .leading, spacing: MenuTheme.Metrics.labelSpacing) {
                    Label("No devices in fleet", systemImage: "iphone.slash")
                        .font(MenuTheme.Typography.title)
                    Text(verbatim: "Add a discovered device, or connect one and follow its platform setup steps.")
                        .font(MenuTheme.Typography.description)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    AddFleetDeviceRow(action: model.beginAddDeviceFlow)
                }
                .padding(.horizontal, MenuTheme.Metrics.rowHorizontalPadding)
                .padding(.vertical, MenuTheme.Metrics.rowVerticalPadding)
            } else {
                if model.usesCompactDevicePresentation {
                    compactDeviceStrip
                } else {
                    VStack(spacing: 0) {
                        ForEach(model.presentationItems) { item in
                            switch item {
                            case let .device(device):
                                DeviceFleetRow(
                                    device: device,
                                    iconSymbol: model.iconSymbol(for: device),
                                    iconOverrideTitle: model.iconOverrideTitle(for: device.id),
                                    isSelected: model.isDeviceSelected(device.id),
                                    isFocused: model.currentTargetDeviceID == device.id,
                                    outcome: model.lastOutcome(for: device.id),
                                    action: { choose(device) }
                                )
                                .contextMenu { deviceContextMenu(for: device) }
                            case .addDevice:
                                AddFleetDeviceRow(action: model.beginAddDeviceFlow)
                            }
                        }
                    }
                }
            }

            if let setupDevice {
                inlineSetup(for: setupDevice)
                    .transition(MenuTheme.Motion.trayTransition(anchor: setupTrayAnchor(for: setupDevice.id)))
            }
        }
        .animation(MenuTheme.Motion.reveal, value: expandedSetupDeviceID)
        .animation(MenuTheme.Motion.reveal, value: setupDevice?.readiness)
    }

    private var compactDeviceStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: MenuTheme.Metrics.moduleSpacing) {
                    ForEach(model.presentationItems) { item in
                        switch item {
                        case let .device(device):
                            CompactFleetDevice(
                                device: device,
                                iconSymbol: model.iconSymbol(for: device),
                                iconOverrideTitle: model.iconOverrideTitle(for: device.id),
                                isSelected: model.isDeviceSelected(device.id),
                                isFocused: model.currentTargetDeviceID == device.id,
                                outcome: model.lastOutcome(for: device.id),
                                action: { choose(device) }
                            )
                            .id(device.id)
                            .contextMenu { deviceContextMenu(for: device) }
                        case .addDevice:
                            CompactAddFleetDevice(action: model.beginAddDeviceFlow)
                                .id(FleetPresentationItem.addDevice.id)
                        }
                    }
                }
                .padding(.horizontal, MenuTheme.Metrics.rowHorizontalPadding)
                .padding(.vertical, MenuTheme.Metrics.moduleRowVerticalPadding)
            }
            .scrollIndicators(.hidden)
            .frame(height: compactStripHeight)
            .onAppear { scrollToCurrentDevice(using: proxy, animated: false) }
            .onChange(of: model.currentTargetDeviceID) {
                scrollToCurrentDevice(using: proxy, animated: true)
            }
        }
        .accessibilityLabel("Device strip")
    }

    private func scrollToCurrentDevice(using proxy: ScrollViewProxy, animated: Bool) {
        guard let deviceID = model.currentTargetDeviceID else { return }
        if animated {
            withAnimation(MenuTheme.Motion.quick) {
                proxy.scrollTo(deviceID, anchor: .center)
            }
        } else {
            proxy.scrollTo(deviceID, anchor: .center)
        }
    }

    private var setupDevice: FleetDevice? {
        guard let expandedSetupDeviceID,
            let device = model.devices.first(where: { $0.id == expandedSetupDeviceID }),
            device.showsInlineSetup
        else { return nil }
        return device
    }

    private func choose(_ device: FleetDevice) {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        let mode: DeviceSelectionMode =
            if modifiers.contains(.command) {
                .toggle
            } else if modifiers.contains(.shift) {
                .range
            } else {
                .click
            }
        withAnimation(MenuTheme.Motion.reveal) {
            model.chooseDevice(device.id, mode: mode)
            if device.showsInlineSetup {
                expandedSetupDeviceID = expandedSetupDeviceID == device.id ? nil : device.id
            } else {
                expandedSetupDeviceID = nil
            }
        }
    }

    private func setupTrayAnchor(for deviceID: DeviceID) -> UnitPoint {
        let ordered = model.presentationOrderedDevices
        guard let index = ordered.firstIndex(where: { $0.id == deviceID }), !ordered.isEmpty else { return .top }
        return UnitPoint(x: (Double(index) + 0.5) / Double(ordered.count), y: 0)
    }

    private func inlineSetup(for device: FleetDevice) -> some View {
        GlassPanel {
            VStack(alignment: .leading, spacing: MenuTheme.Metrics.flowSpacing) {
                HStack(spacing: MenuTheme.Metrics.fieldSpacing) {
                    FleetStatusDot(device: device)
                    Text(inlineSetupTitle(for: device))
                        .font(MenuTheme.Typography.title)
                        .foregroundStyle(Color(nsColor: .labelColor))
                }
                if let detail = device.presentedStatusDetail {
                    Text(detail)
                        .font(MenuTheme.Typography.description)
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !device.isReachable {
                    Text(verbatim: "Connect this device, then refresh. It remains the current device.")
                        .font(MenuTheme.Typography.description)
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .fixedSize(horizontal: false, vertical: true)
                } else if !device.isEnrolled {
                    Button("Enroll device") {
                        Task { await model.enrollFocusedDevice() }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(setupActionsDisabled(for: device))
                    .accessibilityHint("Adds this device to the fleet and keeps it as the current device")
                } else {
                    Button("Refresh status") { model.refresh() }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Setup for \(device.name)")
    }

    private func inlineSetupTitle(for device: FleetDevice) -> String {
        if !device.isEnrolled { return "Set up \(device.name)" }
        return "Check \(device.name)"
    }

    private var powerCapabilities: Set<DeviceCapability> {
        [.lock, .unlock, .restart, .shutdown]
    }

    private func setupActionsDisabled(for device: FleetDevice) -> Bool {
        model.isWorking || !device.isReachable || device.readiness == .interacting
    }

    @ViewBuilder
    private func deviceActions(_ device: FleetDevice) -> some View {
        VStack(alignment: .leading, spacing: MenuTheme.Metrics.fleetActionSpacing) {
            Text(verbatim: "Device controls")
                .font(MenuTheme.Typography.status)
                .foregroundStyle(.secondary)

            LazyVGrid(
                columns: [GridItem(.flexible()), GridItem(.flexible())],
                spacing: MenuTheme.Metrics.fleetActionSpacing
            ) {
                if device.capabilities.contains(.lock) {
                    deviceActionButton("Lock", systemImage: "lock", command: .lock)
                }
                if device.capabilities.contains(.unlock) {
                    deviceActionButton("Unlock", systemImage: "lock.open", command: .unlock)
                }
                if device.capabilities.contains(.restart) {
                    deviceActionButton("Restart", systemImage: "arrow.clockwise", command: .restart)
                }
                if device.capabilities.contains(.shutdown) {
                    deviceActionButton("Shut down", systemImage: "power", command: .shutdown)
                }
            }

            if device.platform == .apple, device.capabilities.contains(.unlock) {
                MenuNote("A passcode-protected Apple device still needs to be unlocked by a person.")
            }
        }
    }

    private func deviceActionButton(
        _ title: String,
        systemImage: String,
        command: DeviceCommand
    ) -> some View {
        Button(title, systemImage: systemImage) {
            Task { await model.performFocusedAction(command) }
        }
        .controlSize(.small)
        .buttonStyle(.bordered)
        .disabled(
            model.focusedDevice.map { setupActionsDisabled(for: $0) || !$0.isEnrolled } ?? true
        )
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var primaryActions: some View {
        if model.hasSelectedDevices {
            VStack(alignment: .leading, spacing: 0) {
                if model.actionableTargetCount > 0 {
                    urlActions
                }
                if model.selectedAppearanceActionVisible {
                    SelectedAppearanceButtons(
                        state: model.selectedAppearanceState,
                        isEnabled: !model.isWorking
                    ) { appearance in
                        Task { await model.setSelectedAppearance(appearance) }
                    }
                    .padding(.horizontal, MenuTheme.Metrics.rowHorizontalPadding)
                    .padding(.vertical, MenuTheme.Metrics.rowVerticalPadding)
                    if let scope = model.selectedActionScope(.setAppearance(.dark)) {
                        Text(scope)
                            .font(MenuTheme.Typography.description)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, MenuTheme.Metrics.rowHorizontalPadding)
                            .padding(.bottom, MenuTheme.Metrics.rowVerticalPadding)
                    }
                }
                if model.canTakeSelectedScreenshots {
                    scopedActionButton(
                        "Save screenshots to Desktop", systemImage: nil, scope: model.screenshotSelectionScope
                    ) {
                        Task { await model.takeSelectedScreenshots() }
                    }
                    .disabled(model.isWorking)
                    .help(model.screenshotSelectionNote ?? "Saves a screenshot from each selected device")
                }
                selectedActionRow("Lock devices", systemImage: "lock", command: .lock)
                if model.selectedVolumeActionVisible {
                    FleetLevelSlider(
                        title: "Volume", value: model.selectedVolumePercent, summary: model.selectedVolumeSummary,
                        scope: model.selectedActionScope(.setVolume(percent: 50)), detail: model.selectedVolumeDetail,
                        minSystemImage: "speaker.wave.1", maxSystemImage: "speaker.wave.3",
                        isEnabled: !model.isWorking && model.canPerformSelectedAction(.setVolume(percent: 50))
                    ) { percentage in
                        Task { await model.commitSelectedVolume(percentage) }
                    }
                    .id("volume:" + selectionIdentity)
                }
                if model.selectedBrightnessActionVisible {
                    FleetLevelSlider(
                        title: "Brightness", value: model.selectedBrightnessPercent,
                        summary: model.selectedBrightnessSummary,
                        scope: model.selectedActionScope(.setBrightness(percent: 50)),
                        detail: model.selectedBrightnessDetail,
                        minSystemImage: "sun.min", maxSystemImage: "sun.max",
                        isEnabled: !model.isWorking && model.canPerformSelectedAction(.setBrightness(percent: 50))
                    ) { percentage in
                        Task { await model.commitSelectedBrightness(percentage) }
                    }
                    .id("brightness:" + selectionIdentity)
                }
                if model.canPerformSelectedAction(.readPreferences) {
                    MenuActionRow("Read device settings", insetToMatchStack: false) {
                        Task { await model.refreshSelectedDevicePreferences() }
                    }
                    .disabled(model.isWorking || model.isRefreshing)
                    .help("Reads settings from selected devices; selecting a device does not start a read")
                }
            }
        }
    }

    @ViewBuilder
    private func selectedActionRow(_ title: String, systemImage: String, command: DeviceCommand) -> some View {
        if model.canPerformSelectedAction(command) {
            scopedActionButton(title, systemImage: systemImage, scope: model.selectedActionScope(command)) {
                Task { await model.performSelectedAction(command) }
            }
            .disabled(model.isWorking)
            .help(model.selectedActionNote(command) ?? title)
        }
    }

    private func scopedActionButton(
        _ title: String, systemImage: String?, scope: String?, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: MenuTheme.Metrics.labelSpacing) {
                if let systemImage {
                    Label(title, systemImage: systemImage)
                } else {
                    Text(title)
                }
                if let scope {
                    Text(scope)
                        .font(MenuTheme.Typography.description)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.menuRow)
    }

    private var selectionIdentity: String {
        model.selectedDeviceIDs.map(\.rawValue).sorted().joined(separator: "|")
    }

    private var urlActions: some View {
        MenuAccordion(title: "Open a URL", initiallyExpanded: previewState?.urlExpanded ?? false) {
            VStack(alignment: .leading, spacing: MenuTheme.Metrics.fleetFieldSpacing) {
                URLSubmitField(
                    text: $model.urlText,
                    isEnabled: model.actionableTargetCount > 0 && !model.urlText.isEmpty && !model.isWorking
                ) {
                    Task { await model.performURLAction() }
                }

                if let note = model.urlSelectionNote {
                    MenuNote(note)
                }

                if !model.urlHistory.isEmpty {
                    VStack(alignment: .leading, spacing: MenuTheme.Metrics.labelSpacing) {
                        ForEach(model.urlHistory, id: \.self) { url in
                            Button {
                                model.selectHistoryURL(url)
                            } label: {
                                HStack(spacing: MenuTheme.Metrics.fleetActionSpacing) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                    Text(url)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.menuRow)
                            .padding(.horizontal, -MenuTheme.Metrics.rowHorizontalPadding)
                            .accessibilityLabel("Use \(url)")
                            .accessibilityHint("Places this address in the URL field")
                        }
                    }
                }
            }
            .padding(.horizontal, MenuTheme.Metrics.rowHorizontalPadding)
        }
    }

    @ViewBuilder
    private var flowTakeover: some View {
        if let activeFlow = model.activeFlow {
            switch activeFlow {
            case .addType:
                addDeviceTypeFlow
            case let .addDiscover(type):
                addDeviceDiscoveryFlow(type: type)
            case let .addEnroll(deviceID, type):
                if let device = model.devices.first(where: { $0.id == deviceID }) {
                    addDeviceEnrollmentFlow(device: device, type: type)
                } else {
                    missingDeviceFlow
                }
            case let .addAutomation(deviceID, type):
                if let device = model.devices.first(where: { $0.id == deviceID }) {
                    addDeviceAutomationFlow(device: device, type: type)
                } else {
                    missingDeviceFlow
                }
            case let .addDone(message):
                MenuFlowDone(title: "Device added", message: message)
            case let .renameDevice(deviceID):
                if let device = model.devices.first(where: { $0.id == deviceID }) {
                    renameDeviceFlow(device: device)
                } else {
                    missingDeviceFlow
                }
            case let .removeConfirmation(deviceID):
                if let device = model.devices.first(where: { $0.id == deviceID }) {
                    removeDeviceFlow(device: device)
                } else {
                    missingDeviceFlow
                }
            case let .removeDone(name):
                MenuFlowDone(title: "Device removed", message: "\(name) was removed from the fleet.")
            }
        }
    }

    private var addDeviceTypeFlow: some View {
        MenuFlowView(
            step: MenuFlowStep(
                title: "Add a device",
                step: 1,
                of: 3,
                instruction: "Choose the kind of device you want Fleet to find."
            ),
            primary: MenuFlowAction("Continue") {
                Task { await model.continueAddDeviceType() }
            },
            cancel: model.isWorking ? nil : MenuFlowAction("Cancel", action: model.cancelMenuFlow),
            isBusy: model.addSelectedDeviceType == nil
        ) {
            VStack(spacing: MenuTheme.Metrics.fleetActionSpacing) {
                ForEach(DeviceSetupType.allCases) { type in
                    DeviceTypeChoice(
                        type: type,
                        isSelected: model.addSelectedDeviceType == type,
                        action: { model.selectAddDeviceType(type) }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func addDeviceDiscoveryFlow(type: DeviceSetupType) -> some View {
        if type == .android {
            androidWirelessDiscoveryFlow
        } else {
            appleDeviceDiscoveryFlow(type: type)
        }
    }

    private func appleDeviceDiscoveryFlow(type: DeviceSetupType) -> some View {
        let hasSelection = model.selectedAddDevice != nil
        return MenuFlowView(
            step: MenuFlowStep(
                title: "Find an \(type.displayName)",
                step: 2,
                of: 3,
                note: type.connectionNote,
                instruction: hasSelection
                    ? "Choose the device to add, then continue."
                    : "No matching un-enrolled device is reachable yet. Complete the connection steps and refresh.",
                problem: model.errorMessage
            ),
            primary: MenuFlowAction(hasSelection ? "Continue" : "Refresh") {
                if hasSelection {
                    model.continueAddDeviceFlow()
                } else {
                    Task { await model.refreshAddDeviceCandidates() }
                }
            },
            cancel: MenuFlowAction("Cancel", action: model.cancelMenuFlow),
            isBusy: model.isRefreshing
        ) {
            VStack(alignment: .leading, spacing: MenuTheme.Metrics.fleetActionSpacing) {
                ForEach(model.addDeviceCandidates) { device in
                    AddDeviceCandidate(
                        device: device,
                        iconSymbol: model.iconSymbol(for: device),
                        isSelected: model.addSelectedDeviceID == device.id,
                        action: { model.selectAddDevice(device.id) }
                    )
                    .disabled(!device.isReachable)
                }

                if model.reachableAddDeviceCandidates.isEmpty {
                    MenuNote(type.connectionGuidance)
                } else {
                    Button("Refresh discovery", systemImage: "arrow.clockwise") {
                        Task { await model.refreshAddDeviceCandidates() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .foregroundStyle(.primary)
                    .disabled(model.isRefreshing)
                }
            }
        }
    }

    private var androidWirelessDiscoveryFlow: some View {
        let hasWirelessSelection = model.selectedAndroidWirelessCandidate != nil
        let hasConnectedWirelessSelection = model.selectedConnectedAndroidWirelessDevice != nil
        let hasConnectedDeviceSelection = model.selectedConnectedAndroidDevice != nil
        let hasSelection = hasWirelessSelection || hasConnectedDeviceSelection
        return MenuFlowView(
            step: MenuFlowStep(
                title: "Find an Android phone",
                step: 2,
                of: 3,
                note: DeviceSetupType.android.connectionNote,
                instruction: hasWirelessSelection && !hasConnectedWirelessSelection
                    ? "Connect this phone to continue setting it up."
                    : hasConnectedWirelessSelection
                        ? "This phone is connected. Continue to enrollment."
                        : hasConnectedDeviceSelection
                            ? "This phone is already connected. Continue to enrollment."
                            : "No Android phone is available yet. Connect by USB or open Wireless debugging on the phone, then refresh.",
                problem: model.errorMessage
            ),
            primary: MenuFlowAction(
                hasWirelessSelection && !hasConnectedWirelessSelection
                    ? "Connect" : hasSelection ? "Continue" : "Refresh"
            ) {
                if hasConnectedWirelessSelection {
                    model.continueSelectedConnectedAndroidWirelessDevice()
                } else if hasWirelessSelection {
                    Task { await model.connectSelectedAndroidWirelessDevice() }
                } else if hasConnectedDeviceSelection {
                    model.continueAddDeviceFlow()
                } else {
                    Task { await model.refreshAddDeviceCandidates() }
                }
            },
            cancel: model.isWorking ? nil : MenuFlowAction("Cancel", action: model.cancelMenuFlow),
            isBusy: model.isWorking || model.isRefreshing
        ) {
            VStack(alignment: .leading, spacing: MenuTheme.Metrics.sectionSpacing) {
                androidWirelessCandidateSection(
                    title: "Connected",
                    candidates: model.connectedAndroidWirelessCandidates
                )
                androidConnectedDeviceSection
                androidWirelessCandidateSection(
                    title: "Available to connect",
                    candidates: model.availableAndroidWirelessCandidates
                )

                if model.androidWirelessCandidates.isEmpty && model.connectedUnadvertisedAndroidDevices.isEmpty {
                    MenuNote(DeviceSetupType.android.connectionGuidance)
                } else {
                    Button("Refresh wireless devices", systemImage: "arrow.clockwise") {
                        Task { await model.refreshAddDeviceCandidates() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .foregroundStyle(.black)
                    .disabled(model.isWorking || model.isRefreshing)
                }
            }
        }
    }

    @ViewBuilder
    private var androidConnectedDeviceSection: some View {
        if !model.connectedUnadvertisedAndroidDevices.isEmpty {
            VStack(alignment: .leading, spacing: MenuTheme.Metrics.fleetActionSpacing) {
                Text("Connected by USB or Wi-Fi")
                    .font(MenuTheme.Typography.description)
                    .foregroundStyle(.secondary)
                ForEach(model.connectedUnadvertisedAndroidDevices) { device in
                    AddDeviceCandidate(
                        device: device,
                        iconSymbol: model.iconSymbol(for: device),
                        isSelected: model.addSelectedDeviceID == device.id,
                        action: { model.selectAddDevice(device.id) }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func androidWirelessCandidateSection(
        title: String,
        candidates: [AndroidWirelessCandidate]
    ) -> some View {
        if !candidates.isEmpty {
            VStack(alignment: .leading, spacing: MenuTheme.Metrics.fleetActionSpacing) {
                Text(title)
                    .font(MenuTheme.Typography.description)
                    .foregroundStyle(.secondary)
                ForEach(candidates) { candidate in
                    AndroidWirelessCandidateRow(
                        candidate: candidate,
                        displayName: model.androidWirelessDisplayName(candidate),
                        status: model.isAndroidWirelessCandidateConnected(candidate)
                            ? "Connected" : "Available to connect",
                        isSelected: model.selectedAndroidWirelessCandidateID == candidate.id,
                        action: { model.selectAndroidWirelessCandidate(candidate.id) }
                    )
                }
            }
        }
    }

    private func addDeviceEnrollmentFlow(device: FleetDevice, type: DeviceSetupType) -> some View {
        MenuFlowView(
            step: MenuFlowStep(
                title: "Enroll \(device.name)",
                step: 3,
                of: 3,
                note: type.connectionNote,
                instruction:
                    "Enrollment remembers this device by its stable identity and makes it the current menu device.",
                problem: model.errorMessage
            ),
            primary: MenuFlowAction("Enroll") {
                Task { await model.enrollAddDevice() }
            },
            cancel: model.isWorking ? nil : MenuFlowAction("Cancel", action: model.cancelMenuFlow),
            isBusy: model.isWorking
        ) {
            AddDeviceSummary(device: device, iconSymbol: model.iconSymbol(for: device))
        }
    }

    private func addDeviceAutomationFlow(device: FleetDevice, type: DeviceSetupType) -> some View {
        MenuFlowView(
            step: MenuFlowStep(
                title: "Check automation",
                step: 4,
                of: 4,
                note: "\(device.name) is enrolled as an \(type.displayName).",
                instruction: "Run the automation health check now so agents can inspect and interact with this device.",
                problem: model.errorMessage
            ),
            primary: MenuFlowAction("Run check") {
                Task { await model.runAddDeviceAutomationCheck() }
            },
            cancel: model.isWorking
                ? nil : MenuFlowAction("Finish later", action: model.finishAddDeviceWithoutAutomation),
            isBusy: model.isWorking
        ) {
            AddDeviceSummary(device: device, iconSymbol: model.iconSymbol(for: device))
        }
    }

    private func renameDeviceFlow(device: FleetDevice) -> some View {
        MenuFlowView(
            step: MenuFlowStep(
                title: "Rename device",
                instruction: "Choose a name for this device in Fleet. Its name on the device stays the same.",
                problem: model.errorMessage
            ),
            primary: MenuFlowAction("Save name") {
                Task { await model.saveDeviceName() }
            },
            cancel: model.isWorking ? nil : MenuFlowAction("Cancel", action: model.cancelMenuFlow),
            isBusy: model.isWorking || model.renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ) {
            TextField(device.name, text: $model.renameText)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Device name in Fleet")
                .onSubmit {
                    guard !model.isWorking,
                        !model.renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else { return }
                    Task { await model.saveDeviceName() }
                }
        }
    }

    private func removeDeviceFlow(device: FleetDevice) -> some View {
        MenuFlowView(
            step: MenuFlowStep(
                title: "Remove \(device.name)?",
                instruction:
                    "This hides \(device.name) from the fleet and clears its saved enrollment and icon. You can add it again later from Add device while it is reachable.",
                problem: model.errorMessage
            ),
            primary: MenuFlowAction("Remove") {
                Task { await model.confirmRemoveDevice() }
            },
            cancel: model.isWorking ? nil : MenuFlowAction("Cancel", action: model.cancelMenuFlow),
            isBusy: model.isWorking
        ) {
            AddDeviceSummary(device: device, iconSymbol: model.iconSymbol(for: device))
        }
    }

    private var missingDeviceFlow: some View {
        MenuFlowView(
            step: MenuFlowStep(
                title: "Device unavailable",
                instruction: "The device is no longer in the discovered inventory. Return to the fleet and refresh."
            ),
            primary: MenuFlowAction("Return", action: model.cancelMenuFlow)
        ) {
            EmptyView()
        }
    }

    @ViewBuilder
    private func deviceContextMenu(for device: FleetDevice) -> some View {
        if device.isAutomationReady {
            Button {
                Task { await model.stopAutomation(deviceID: device.id) }
            } label: {
                Label("Stop automation", systemImage: "stop.circle")
            }
            .disabled(!model.canStopAutomation(deviceID: device.id))
            .accessibilityHint("Stops automation on \(device.name)")
        } else if device.isReachable, device.isEnrolled, device.isPaired,
            device.isDeveloperModeEnabled
        {
            Button {
                Task { await model.startAutomation(deviceID: device.id) }
            } label: {
                Label("Automate", systemImage: "play.circle")
            }
            .disabled(!model.canStartAutomation(deviceID: device.id))
            .accessibilityHint(model.automationUnlockGuidance)
        }

        if device.isAutomationReady
            || device.isReachable && device.isEnrolled && device.isPaired
                && device.isDeveloperModeEnabled
        {
            Divider()
        }

        Button {
            model.beginRenameDevice(device.id)
        } label: {
            Label("Rename…", systemImage: "pencil")
        }
        if device.customName != nil {
            Button {
                Task { await model.resetDeviceName(device.id) }
            } label: {
                Label("Reset name", systemImage: "arrow.uturn.backward")
            }
            .disabled(model.isWorking)
        }

        Menu {
            ForEach(model.availableDeviceIcons) { choice in
                Button {
                    model.setDeviceIcon(choice.symbol, for: device.id)
                } label: {
                    HStack {
                        Label(choice.title, systemImage: choice.symbol ?? device.defaultIconSymbol)
                        if model.deviceIconOverride(for: device.id) == choice.symbol {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Label("Change icon", systemImage: "square.grid.2x2")
        }

        Divider()

        Button(role: .destructive) {
            model.beginRemoveDevice(device.id)
        } label: {
            Label("Remove from fleet", systemImage: "trash")
        }
    }

    private var settings: some View {
        MenuAccordion(initiallyExpanded: previewState?.settingsExpanded ?? false) {
            ScrollView(.vertical) {
                SettingsStack {
                    VStack(alignment: .leading, spacing: MenuTheme.Metrics.fleetActionSpacing) {
                        Text("Device layout")
                        Picker("Device layout", selection: $model.usesCompactDevicePresentation) {
                            Text("Vertical list").tag(false)
                            Text("Horizontal strip").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .accessibilityLabel("Device layout")
                    }

                    SettingRow(
                        title: "Auto-refresh devices",
                        description: "Periodically discovers devices and updates their status.",
                        isOn: $model.automaticallyRefreshDevices
                    )

                    if let device = model.focusedDevice {
                        VStack(alignment: .leading, spacing: MenuTheme.Metrics.fleetActionSpacing) {
                            HStack(spacing: MenuTheme.Metrics.fieldSpacing) {
                                FleetStatusDot(device: device)
                                Text(device.name)
                                    .font(MenuTheme.Typography.title)
                                Spacer()
                                Text(device.conciseStatus)
                                    .font(MenuTheme.Typography.status)
                                    .foregroundStyle(.secondary)
                            }
                            DetailLine(title: "Model", value: device.model)
                            DetailLine(title: "Platform", value: device.platform.displayName)
                            DetailLine(title: "Connection", value: device.transportText)
                            if let detail = device.presentedStatusDetail {
                                MenuNote(detail, style: device.readiness == .needsAttention ? .error : .quiet)
                            }
                            if let outcome = model.lastOutcome(for: device.id) {
                                FleetOutcomeView(outcome: outcome)
                            }
                            if !device.capabilities.intersection(powerCapabilities).isEmpty {
                                deviceActions(device)
                            }
                        }
                    }

                    if model.hasSelectedDevices {
                        selectedDeviceSettings
                    }

                    if model.currentJobID != nil {
                        Button("Cancel current action", systemImage: "xmark.circle") {
                            Task { await model.cancelCurrentJob() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if let diagnosticsReport = model.diagnosticsReport {
                        FleetDiagnosticsDisclosure(
                            report: diagnosticsReport,
                            initiallyExpanded: previewState == .diagnostics
                        )
                    }

                    VStack(alignment: .leading, spacing: MenuTheme.Metrics.settingSpacing) {
                        LaunchAtLoginRow(controller: model.loginItem)
                        ShowOnlyWhileConnectedRow(
                            presence: model.presence,
                            deviceNoun: "a device",
                            appName: model.identity.name
                        )
                    }
                }
            }
            .scrollIndicators(.visible)
            // A maximum alone lets the live menu propose a zero-height
            // viewport when this accordion opens. Reserve its usable height.
            .frame(height: MenuTheme.Metrics.fleetSettingsMaximumHeight)
            .accessibilityLabel("Fleet settings")
        }
    }

    private var selectedDeviceSettings: some View {
        VStack(alignment: .leading, spacing: MenuTheme.Metrics.settingSpacing) {
            HStack {
                Text(verbatim: "Selected devices")
                    .font(MenuTheme.Typography.status)
                Spacer()
                Text("\(model.selectedCount)")
                    .font(MenuTheme.Typography.description)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(model.selectedCount) devices selected")

            SelectedAppearanceButtons(
                state: model.selectedAppearanceState,
                isEnabled: model.canChangeSelectedAppearance
            ) { appearance in
                Task { await model.setSelectedAppearance(appearance) }
            }

            if let note = model.appearanceSelectionNote {
                MenuNote(note)
            }

            VStack(alignment: .leading, spacing: MenuTheme.Metrics.fleetActionSpacing) {
                HStack {
                    VStack(alignment: .leading, spacing: MenuTheme.Metrics.labelSpacing) {
                        Text(verbatim: "Default system text size")
                        Text(model.selectedTextSizeSummary)
                            .font(MenuTheme.Typography.description)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Smaller", systemImage: "textformat.size.smaller") {
                        Task { await model.adjustSelectedTextSize(.smaller) }
                    }
                    .labelStyle(.iconOnly)
                    .controlSize(.small)
                    .disabled(!model.canAdjustSelectedTextSize)
                    .accessibilityLabel("Use smaller system text on selected devices")

                    Button("Larger", systemImage: "textformat.size.larger") {
                        Task { await model.adjustSelectedTextSize(.larger) }
                    }
                    .labelStyle(.iconOnly)
                    .controlSize(.small)
                    .disabled(!model.canAdjustSelectedTextSize)
                    .accessibilityLabel("Use larger system text on selected devices")
                }

                if let note = model.textSizeSelectionNote {
                    MenuNote(note)
                }
            }

            if model.canPerformSelectedAction(.readPreferences) {
                Button("Read device settings", systemImage: "arrow.clockwise") {
                    Task { await model.refreshSelectedDevicePreferences() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.isWorking || model.isRefreshing)
                .accessibilityHint("Reads appearance, text size, volume and brightness from eligible selected devices")
            }
        }
    }
}

private struct SelectedAppearanceButtons: View {
    let state: SelectedAppearanceState
    let isEnabled: Bool
    let action: (DeviceAppearance) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: MenuTheme.Metrics.fleetActionSpacing) {
            HStack {
                Text("Appearance")
                Spacer()
                Text(state.title)
                    .font(MenuTheme.Typography.description)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: MenuTheme.Metrics.fleetActionSpacing) {
                appearanceButton("Light", appearance: .light, isSelected: state == .light)
                appearanceButton("Dark", appearance: .dark, isSelected: state == .dark)
            }
        }
    }

    private func appearanceButton(_ title: String, appearance: DeviceAppearance, isSelected: Bool) -> some View {
        Button {
            action(appearance)
        } label: {
            HStack {
                Spacer(minLength: 0)
                Text(title)
                if isSelected {
                    Image(systemName: "checkmark")
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(!isEnabled)
        .accessibilityLabel("Use \(title.lowercased()) appearance on selected devices")
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A local slider draft. Only an explicit release or icon-button activation
/// sends a command; incoming readings never trigger a write.
private struct FleetLevelSlider: View {
    let title: String
    let value: Double?
    let summary: String
    let scope: String?
    let detail: String?
    let minSystemImage: String
    let maxSystemImage: String
    let isEnabled: Bool
    let commit: (Double) -> Void

    @State private var draft: Double
    @State private var hasDraft = false

    init(
        title: String, value: Double?, summary: String, scope: String?, detail: String?,
        minSystemImage: String, maxSystemImage: String, isEnabled: Bool,
        commit: @escaping (Double) -> Void
    ) {
        self.title = title
        self.value = value
        self.summary = summary
        self.scope = scope
        self.detail = detail
        self.minSystemImage = minSystemImage
        self.maxSystemImage = maxSystemImage
        self.isEnabled = isEnabled
        self.commit = commit
        _draft = State(initialValue: value ?? MenuTheme.Metrics.fleetLevelMidpoint)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MenuTheme.Metrics.fleetActionSpacing) {
            HStack {
                Text(title)
                Spacer()
                Text(hasDraft ? "\(Int(draft.rounded()))%" : summary)
                    .font(MenuTheme.Typography.description)
                    .foregroundStyle(.secondary)
            }
            BrightnessSlider(
                value: Binding(
                    get: { draft },
                    set: {
                        draft = $0
                        hasDraft = true
                    }
                ),
                in: 0...100,
                isEnabled: isEnabled,
                minSystemImage: minSystemImage,
                maxSystemImage: maxSystemImage,
                accessibilityLabel: title,
                stepHelp: "Adjusts by 10 percentage points.",
                presets: [],
                onStep: adjustDraft,
                onCommit: commitDraft
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title) target")
            .accessibilityValue(hasDraft ? "\(Int(draft.rounded())) percent" : summary)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: adjustDraft(1)
                case .decrement: adjustDraft(-1)
                @unknown default: break
                }
            }
            .accessibilityHint(
                value == nil
                    ? "Current setting is \(summary.lowercased()). Choose a percentage; it applies when released."
                    : "Changes apply when the slider is released."
            )
            if let scope {
                Text(scope)
                    .font(MenuTheme.Typography.description)
                    .foregroundStyle(.secondary)
            }
            if let detail {
                MenuNote(detail)
            }
        }
        .padding(.horizontal, MenuTheme.Metrics.rowHorizontalPadding)
        .padding(.vertical, MenuTheme.Metrics.rowVerticalPadding)
        .onChange(of: value) {
            guard !hasDraft else { return }
            draft = value ?? MenuTheme.Metrics.fleetLevelMidpoint
        }
        .onChange(of: isEnabled) {
            // Disabling interrupts an unfinished drag. Re-enabling also
            // restores the last read value after a failed command.
            hasDraft = false
            draft = value ?? MenuTheme.Metrics.fleetLevelMidpoint
        }
    }

    private func adjustDraft(_ direction: Double) {
        guard isEnabled else { return }
        draft = min(100, max(0, draft + direction * MenuTheme.Metrics.fleetLevelStep))
        hasDraft = true
        commitDraft()
    }

    private func commitDraft() {
        guard isEnabled, hasDraft else { return }
        let percentage = min(100, max(0, draft))
        hasDraft = false
        commit(percentage)
    }
}

private struct DeviceTypeChoice: View {
    let type: DeviceSetupType
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: MenuTheme.Metrics.sectionSpacing) {
                Image(systemName: type.systemImage)
                    .frame(width: MenuTheme.Metrics.fleetDeviceIconWidth)
                    .accessibilityHidden(true)
                Text(type.displayName)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.menuRow)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint("Selects connection instructions for \(type.displayName)")
    }
}

private struct AddDeviceCandidate: View {
    let device: FleetDevice
    let iconSymbol: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: MenuTheme.Metrics.sectionSpacing) {
                Image(systemName: iconSymbol)
                    .frame(width: MenuTheme.Metrics.fleetDeviceIconWidth)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: MenuTheme.Metrics.labelSpacing) {
                    Text(device.name)
                    Text(device.isReachable ? device.transportText : "Disconnected")
                        .font(MenuTheme.Typography.description)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.menuRow)
        .accessibilityLabel("\(device.name), \(device.isReachable ? device.transportText : "Disconnected")")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(device.isReachable ? "Selects this device for enrollment" : "Bring this device online first")
    }
}

private struct AndroidWirelessCandidateRow: View {
    let candidate: AndroidWirelessCandidate
    let displayName: String
    let status: String
    let isSelected: Bool
    let action: () -> Void

    private var identityText: String {
        candidate.serialHint.map { "Serial \($0)" } ?? candidate.serviceName
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: MenuTheme.Metrics.sectionSpacing) {
                Image(systemName: "smartphone")
                    .frame(width: MenuTheme.Metrics.fleetDeviceIconWidth)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: MenuTheme.Metrics.labelSpacing) {
                    Text(displayName)
                    Text(identityText)
                        .font(MenuTheme.Typography.description)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    HStack(spacing: MenuTheme.Metrics.moduleSpacing) {
                        Color(nsColor: status == "Connected" ? .systemGreen : .systemOrange)
                            .clipShape(Circle())
                            .frame(
                                width: MenuTheme.Metrics.fleetStatusDotSize,
                                height: MenuTheme.Metrics.fleetStatusDotSize
                            )
                            .accessibilityHidden(true)
                        Text(status)
                            .font(MenuTheme.Typography.description)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.menuRow)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(displayName), \(identityText), \(status)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint("Selects only this Android phone for connection")
    }
}

private struct AddDeviceSummary: View {
    let device: FleetDevice
    let iconSymbol: String

    var body: some View {
        HStack(alignment: .top, spacing: MenuTheme.Metrics.sectionSpacing) {
            Image(systemName: iconSymbol)
                .font(MenuTheme.Typography.moduleIcon)
                .frame(width: MenuTheme.Metrics.optionIconSize, height: MenuTheme.Metrics.optionIconSize)
                .background(MenuTheme.Palette.idleFillOnGlass, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: MenuTheme.Metrics.labelSpacing) {
                Text(device.name)
                    .font(MenuTheme.Typography.status)
                Text(device.metadataText)
                    .font(MenuTheme.Typography.description)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(device.name), \(device.metadataText)")
    }
}

private struct CompactAddFleetDevice: View {
    let action: () -> Void
    @ScaledMetric(relativeTo: .body) private var compactDeviceWidth = MenuTheme.Metrics.fleetCompactDeviceWidth

    var body: some View {
        Button(action: action) {
            ControlModuleLabel(title: "Add", status: "Device", systemImage: "plus")
        }
        .buttonStyle(.plain)
        .frame(width: compactDeviceWidth)
        .accessibilityLabel("Add device")
        .accessibilityHint("Opens guided device discovery and enrollment")
    }
}

private struct AddFleetDeviceRow: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Add device", systemImage: "plus.circle")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.menuRow)
        .accessibilityHint("Opens guided device discovery and enrollment")
    }
}

private struct CompactFleetDevice: View {
    let device: FleetDevice
    let iconSymbol: String
    let iconOverrideTitle: String?
    let isSelected: Bool
    let isFocused: Bool
    let outcome: DeviceOperationResult?
    let action: () -> Void
    @ScaledMetric(relativeTo: .body) private var compactDeviceWidth = MenuTheme.Metrics.fleetCompactDeviceWidth

    var body: some View {
        Button(action: action) {
            FleetDeviceModuleLabel(device: device, iconSymbol: iconSymbol, isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            device.accessibilitySummary(
                isSelected: isSelected,
                isFocused: isFocused,
                outcome: outcome,
                iconOverrideTitle: iconOverrideTitle
            )
        )
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityHint(
            (isSelected ? "Click deselects this device. " : "Click selects only this device. ")
                + "Command-click toggles it; Shift-click selects a range."
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .frame(width: compactDeviceWidth)
    }
}

private struct FleetDeviceModuleLabel: View {
    let device: FleetDevice
    let iconSymbol: String
    let isSelected: Bool

    var body: some View {
        VStack(spacing: MenuTheme.Metrics.moduleLabelSpacing) {
            Image(systemName: iconSymbol)
                .font(MenuTheme.Typography.moduleIcon)
                .foregroundStyle(
                    device.readiness == .interacting
                        ? AnyShapeStyle(Color(nsColor: .labelColor))
                        : isSelected ? MenuTheme.Palette.onSelection : AnyShapeStyle(.primary)
                )
                .frame(width: MenuTheme.Metrics.moduleIconSize, height: MenuTheme.Metrics.moduleIconSize)
                .background(
                    device.readiness == .interacting
                        ? MenuTheme.Palette.fleetInUseFill
                        : isSelected ? MenuTheme.Palette.selectionFill : MenuTheme.Palette.idleFill,
                    in: Circle()
                )
                .overlay {
                    if device.readiness == .interacting, isSelected {
                        Circle().strokeBorder(Color.accentColor, lineWidth: MenuTheme.Metrics.fleetUseOutlineWidth)
                    }
                }

            VStack(spacing: MenuTheme.Metrics.moduleTextSpacing) {
                Text(device.name)
                    .font(MenuTheme.Typography.moduleTitle)
                    .lineLimit(1)
                HStack(spacing: MenuTheme.Metrics.moduleSpacing) {
                    FleetStatusDot(device: device)
                    Text(device.conciseStatus)
                        .font(MenuTheme.Typography.status)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

private struct FleetStatusDot: View {
    let device: FleetDevice

    var body: some View {
        Group {
            if device.readiness == .offline || !device.isReachable {
                Circle()
                    .stroke(Color(nsColor: .secondaryLabelColor), lineWidth: MenuTheme.Metrics.fleetStatusOutlineWidth)
            } else if device.readiness == .online
                || !device.isAutomationReady
                    && (device.readiness == .ready || device.readiness == .reserved)
            {
                Circle()
                    .stroke(Color(nsColor: .systemGreen), lineWidth: MenuTheme.Metrics.fleetStatusOutlineWidth)
            } else {
                Circle()
                    .fill(device.statusTint)
            }
        }
        .frame(width: MenuTheme.Metrics.fleetStatusDotSize, height: MenuTheme.Metrics.fleetStatusDotSize)
        .accessibilityHidden(true)
    }
}

private struct URLSubmitField: View {
    @Binding var text: String
    let isEnabled: Bool
    let submit: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            TextField("https://example.com", text: $text)
                .textFieldStyle(.plain)
                .padding(.horizontal, MenuTheme.Metrics.fieldHorizontalPadding)
                .padding(.vertical, MenuTheme.Metrics.fieldVerticalPadding)
                .onSubmit(submitIfEnabled)
                .accessibilityLabel("URL to open")
                .accessibilityHint("Enter an address reachable from the selected physical devices")

            Divider()
                .frame(height: MenuTheme.Metrics.fleetURLSubmitSize - 8)

            Button(action: submitIfEnabled) {
                Image(systemName: "arrow.right")
                    .font(MenuTheme.Typography.choiceIcon)
                    .frame(
                        width: MenuTheme.Metrics.fleetURLSubmitSize,
                        height: MenuTheme.Metrics.fleetURLSubmitSize
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isEnabled)
            .accessibilityLabel("Open URL on selected devices")
            .accessibilityHint("Submits the address to every eligible selected device")
        }
        .background(
            MenuTheme.Palette.fieldFill, in: RoundedRectangle(cornerRadius: MenuTheme.Metrics.fieldCornerRadius)
        )
        .overlay {
            RoundedRectangle(cornerRadius: MenuTheme.Metrics.fieldCornerRadius)
                .stroke(MenuTheme.Palette.hairline, lineWidth: MenuTheme.Metrics.fieldBorderWidth)
        }
    }

    private func submitIfEnabled() {
        guard isEnabled else { return }
        submit()
    }
}

private struct DeviceFleetRow: View {
    let device: FleetDevice
    let iconSymbol: String
    let iconOverrideTitle: String?
    let isSelected: Bool
    let isFocused: Bool
    let outcome: DeviceOperationResult?
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: MenuTheme.Metrics.sectionSpacing) {
                Image(systemName: iconSymbol)
                    .frame(width: MenuTheme.Metrics.fleetDeviceIconWidth)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: MenuTheme.Metrics.labelSpacing) {
                    HStack(spacing: MenuTheme.Metrics.fleetActionSpacing) {
                        Text(device.name)
                            .lineLimit(1)
                        if !device.isEnrolled {
                            Text(verbatim: "SET UP")
                                .font(.caption2.bold())
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(device.metadataText)
                        .font(MenuTheme.Typography.description)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    HStack(spacing: MenuTheme.Metrics.fleetActionSpacing) {
                        FleetStatusLabel(device: device)
                        if let outcome {
                            FleetOutcomeCompact(outcome: outcome)
                        }
                    }
                    if let detail = device.presentedStatusDetail, device.readiness != .ready {
                        Text(detail)
                            .font(MenuTheme.Typography.description)
                            .foregroundStyle(
                                device.readiness == .needsAttention
                                    ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)
                            )
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            device.accessibilitySummary(
                isSelected: isSelected,
                isFocused: isFocused,
                outcome: outcome,
                iconOverrideTitle: iconOverrideTitle
            )
        )
        .accessibilityHint(
            (isSelected ? "Click deselects this device. " : "Click selects only this device. ")
                + "Command-click toggles it; Shift-click selects a range."
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, MenuTheme.Metrics.rowHorizontalPadding)
        .padding(.vertical, MenuTheme.Metrics.rowVerticalPadding)
        .background {
            RoundedRectangle(cornerRadius: MenuTheme.Metrics.rowCornerRadius)
                .fill(AnyShapeStyle(.quaternary))
                .opacity(isHovering ? 1 : 0)
        }
        .contentShape(RoundedRectangle(cornerRadius: MenuTheme.Metrics.rowCornerRadius))
        .onHover { isHovering = $0 }
    }
}

private struct FleetStatusLabel: View {
    let device: FleetDevice

    var body: some View {
        HStack(spacing: MenuTheme.Metrics.moduleSpacing) {
            FleetStatusDot(device: device)
            Text(device.conciseStatus)
                .font(MenuTheme.Typography.description)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Status: \(device.conciseStatus)")
    }
}

private struct FleetOutcomeCompact: View {
    let outcome: DeviceOperationResult

    var body: some View {
        Label(outcome.shortTitle, systemImage: outcome.symbol)
            .font(MenuTheme.Typography.description)
            .foregroundStyle(outcome.isFailure ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            .lineLimit(1)
            .accessibilityLabel("Last job: \(outcome.accessibilityText)")
    }
}

private struct FleetOutcomeView: View {
    let outcome: DeviceOperationResult

    var body: some View {
        VStack(alignment: .leading, spacing: MenuTheme.Metrics.labelSpacing) {
            Label("Last job: \(outcome.shortTitle)", systemImage: outcome.symbol)
                .font(MenuTheme.Typography.status)
                .foregroundStyle(outcome.isFailure ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
            if let message = outcome.presentedMessage {
                MenuNote(message, style: outcome.isFailure ? .error : .quiet)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Last job: \(outcome.accessibilityText)")
    }
}

private struct FleetDiagnosticsDisclosure: View {
    let report: String
    let initiallyExpanded: Bool

    @State private var isExpanded: Bool

    init(report: String, initiallyExpanded: Bool) {
        self.report = report
        self.initiallyExpanded = initiallyExpanded
        _isExpanded = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: MenuTheme.Metrics.fleetActionSpacing) {
                Text(report)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(8)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button("Copy diagnostics", systemImage: "doc.on.doc") {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(report, forType: .string)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityHint("Copies the error code and technical details")
            }
            .padding(.top, MenuTheme.Metrics.labelSpacing)
        } label: {
            Label("Diagnostics", systemImage: "stethoscope")
                .font(MenuTheme.Typography.status)
        }
        .accessibilityHint("Shows technical details for troubleshooting")
    }
}

private struct DetailLine: View {
    let title: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .font(MenuTheme.Typography.description)
        .accessibilityElement(children: .combine)
    }
}

private extension DevicePlatform {
    var displayName: String {
        switch self {
        case .apple: "Apple"
        case .android: "Android"
        }
    }
}

private extension DeviceFormFactor {
    var displayName: String {
        switch self {
        case .phone: "Phone"
        case .tablet: "Tablet"
        case .unknown: "Unknown"
        }
    }
}

private extension DeviceSetupType {
    var displayName: String {
        switch self {
        case .iPhone: "iPhone"
        case .iPad: "iPad"
        case .android: "Android device"
        }
    }

    var systemImage: String {
        switch self {
        case .iPhone: "iphone"
        case .iPad: "ipad"
        case .android: "smartphone"
        }
    }

    var connectionNote: String {
        switch self {
        case .iPhone, .iPad:
            "Trust this Mac, enable Developer Mode, and pair once by cable before using Wi-Fi."
        case .android:
            "Enable Developer options and USB debugging, or use Android 11 or later wireless debugging."
        }
    }

    var connectionGuidance: String {
        switch self {
        case .iPhone:
            "Connect the iPhone by cable, unlock it, tap Trust, and enable Developer Mode. Enable Connect via network in Xcode for wireless use."
        case .iPad:
            "Connect the iPad by cable, unlock it, tap Trust, and enable Developer Mode. Enable Connect via network in Xcode for wireless use."
        case .android:
            "Connect by USB and accept the debugging prompt, or pair from Wireless debugging using ADB on Android 11 or later."
        }
    }
}

private extension DeviceReadiness {
    var title: String {
        switch self {
        case .ready: "Ready"
        case .reserved: "Ready"
        case .interacting: "In use"
        case .online: "Connected"
        case .needsAttention: "Needs attention"
        case .offline: "Disconnected"
        }
    }

    var compactTitle: String {
        switch self {
        case .needsAttention: "Attention"
        default: title
        }
    }

    var tint: Color {
        switch self {
        case .ready: .green
        case .reserved: .green
        case .interacting: .purple
        case .online: .green
        case .needsAttention: .orange
        case .offline: .gray
        }
    }
}

extension FleetDevice {
    var transportText: String {
        if connections.isEmpty { return "Disconnected" }
        return connections.sorted { $0.rawValue < $1.rawValue }.map { connection in
            switch connection {
            case .usb: "USB"
            case .wifi: "Wi-Fi"
            }
        }.joined(separator: " + ")
    }

    var metadataText: String {
        var parts = [platform.displayName, formFactor.displayName, model, transportText]
        if readiness == .offline, let lastSeen {
            parts.append("seen \(lastSeen.formatted(.dateTime.day().month(.abbreviated).hour().minute()))")
        }
        return parts.joined(separator: " · ")
    }

    var presentedStatusDetail: String? {
        guard readiness != .reserved, let statusDetail else { return nil }
        return DeviceFleetErrorPresentation.safeDetail(statusDetail, activity: "Device status")
    }

    var conciseStatus: String {
        guard isReachable, readiness != .offline else { return "Disconnected" }
        guard isEnrolled else { return "Set up" }
        if readiness == .interacting { return "In use" }
        guard isPaired, isDeveloperModeEnabled else { return "Attention" }
        if !isAutomationReady, readiness == .ready || readiness == .reserved { return "Connected" }
        return switch readiness {
        case .ready, .reserved: "Ready"
        case .interacting: "In use"
        case .online: "Connected"
        case .needsAttention: "Attention"
        case .offline: "Disconnected"
        }
    }

    var statusTint: Color {
        guard isReachable, readiness != .offline else { return Color(nsColor: .systemGray) }
        guard isEnrolled else { return Color(nsColor: .systemOrange) }
        if readiness == .interacting { return Color(nsColor: .systemPurple) }
        guard isPaired, isDeveloperModeEnabled else {
            return Color(nsColor: .systemOrange)
        }
        return switch readiness {
        case .ready, .reserved: Color(nsColor: .systemGreen)
        case .interacting: Color(nsColor: .systemPurple)
        case .online: Color(nsColor: .systemGreen)
        case .needsAttention: Color(nsColor: .systemOrange)
        case .offline: Color(nsColor: .systemGray)
        }
    }

    var showsInlineSetup: Bool {
        !isReachable || !isEnrolled || !isPaired || !isDeveloperModeEnabled
            || readiness == .needsAttention
    }

    func accessibilitySummary(
        isSelected: Bool,
        isFocused: Bool,
        outcome: DeviceOperationResult?,
        iconOverrideTitle: String?
    ) -> String {
        var parts = [
            name,
            model,
            platform.displayName,
            formFactor.displayName,
            transportText,
            "Status: \(conciseStatus)",
            isSelected ? "Selected for actions" : "Not selected",
        ]
        if isFocused { parts.append("Focused device") }
        if !isEnrolled { parts.append("Needs setup") }
        if let iconOverrideTitle { parts.append("Custom icon: \(iconOverrideTitle)") }
        if let presentedStatusDetail { parts.append(presentedStatusDetail) }
        if let outcome { parts.append("Last job: \(outcome.accessibilityText)") }
        return parts.joined(separator: ", ")
    }
}

private extension DeviceOperationResult {
    var isFailure: Bool { status == .failed || status == .cancelled }

    var symbol: String {
        switch status {
        case .queued: "clock"
        case .running: "arrow.triangle.2.circlepath"
        case .succeeded: "checkmark.circle.fill"
        case .failed: "xmark.circle.fill"
        case .cancelled: "minus.circle.fill"
        }
    }

    var shortTitle: String {
        switch status {
        case .queued: "Queued"
        case .running: "Running"
        case .succeeded: "Succeeded"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        }
    }

    var accessibilityText: String {
        [shortTitle, presentedMessage].compactMap { $0 }.joined(separator: ", ")
    }

    var presentedMessage: String? {
        guard let message = errorMessage ?? output?.message else { return nil }
        return DeviceFleetErrorPresentation.safeDetail(message, activity: "Device action")
    }
}

private extension DeviceCapability {
    var controlTitle: String {
        switch self {
        case .lock: "Lock"
        case .unlock: "Unlock"
        case .restart: "Restart"
        case .shutdown: "Shut down"
        default: rawValue
        }
    }

    var controlSymbol: String {
        switch self {
        case .lock: "lock"
        case .unlock: "lock.open"
        case .restart: "arrow.clockwise"
        case .shutdown: "power"
        default: "checkmark.circle"
        }
    }
}

#Preview("Mixed fleet") {
    MenuContentView(model: .preview(.mixed), previewState: .mixed)
        .padding()
}

#Preview("Working") {
    MenuContentView(model: .preview(.working), previewState: .working)
        .padding()
}

#Preview("Partial failure") {
    MenuContentView(model: .preview(.partialFailure), previewState: .partialFailure)
        .padding()
}
