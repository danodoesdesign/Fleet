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
    /// Room under the header for the longest setup step, for when the menu
    /// itself is shorter.
    static let fleetSetupMinimumHeight: CGFloat = 318
    static let fleetSetupButtonWidth: CGFloat = 62
    static let fleetSetupFooterHeight: CGFloat = 28
    static let fleetAppTileSize: CGFloat = 20
    static let fleetAppListHeight: CGFloat = 230
    static let fleetAwayOpacity: Double = 0.6
}

private extension MenuTheme.Palette {
    static let fleetInUseFill = AnyShapeStyle(Color(nsColor: .systemPurple).opacity(0.22))
}

/// The complete Fleet menu: inventory, target selection, coordinated
/// actions, per-device evidence, and the shared BarKit settings and footer.
public struct MenuContentView: View {
    @Bindable private var model: DeviceFleetModel
    private let previewState: DeviceFleetPreviewState?
    @ScaledMetric(relativeTo: .body) private var compactStripHeight: CGFloat = 88
    // Kept here, so a section is still open when a flow gives the menu back.
    @State private var isSettingsOpen: Bool
    @State private var isAwayOpen: Bool

    public init(model: DeviceFleetModel, previewState: DeviceFleetPreviewState? = nil) {
        self.model = model
        self.previewState = previewState
        _isSettingsOpen = State(initialValue: previewState?.settingsExpanded ?? false)
        _isAwayOpen = State(initialValue: previewState?.awayExpanded ?? false)
    }

    public var body: some View {
        // Flows keep the menu's height, so the window doesn't resize under the
        // pointer on the way in or out.
        MenuPanel(keepsHeightDuringTakeover: true) {
            header
        } hero: {
            fleetHero
        } sections: {
            if model.hasSelectedDevices { selectionSection }
        } footer: {
            VStack(spacing: 0) {
                settings
                MenuFooterView(
                    appName: model.identity.name,
                    onRefresh: { model.refresh() },
                    onQuit: { model.quit() }
                )
            }
        } takeover: {
            flowTakeover
            if model.activeFlow != nil, model.setupChecklist == nil, model.errorMessage != nil,
                let words = model.exactErrorWords
            {
                MenuErrorDetails(words)
            }
        }
        .onChange(of: model.awayDevices.isEmpty) { _, isEmpty in
            // Don't spring open again when a device next goes away.
            if isEmpty, model.activeFlow == nil { isAwayOpen = false }
        }
        .overlay(alignment: .bottom) { errorCard }
        .animation(MenuTheme.Motion.quick, value: model.shownError)
    }

    /// Lies over the menu rather than in it, so an error never pushes a button
    /// away from the pointer.
    @ViewBuilder
    private var errorCard: some View {
        if model.activeFlow == nil, let error = model.shownError {
            MenuErrorCard(
                title: error.title, message: error.message, details: error.exactWords, dismiss: model.dismissError
            )
            .id(error)
            .padding(MenuTheme.Metrics.verticalInset)
            .transition(.opacity)
        }
    }

    private var header: some View {
        MenuHeaderView(
            title: model.identity.name,
            // One line, whatever it says: a second would move everything below.
            status: model.activeFlow == nil ? model.currentActivity ?? model.statusText : model.statusText,
            isError: false,
            isBusy: model.isRefreshing || model.isWorking,
            busyAccessibilityLabel: model.currentActivity ?? "Refreshing Fleet"
        )
        .lineLimit(1)
    }

    private var fleetHero: some View {
        VStack(alignment: .leading, spacing: MenuTheme.Metrics.sectionSpacing) {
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
                        ForEach(model.hereDevices) { fleetRow(for: $0) }
                    }
                    .padding(.horizontal, -MenuTheme.Metrics.rowHorizontalPadding)
                }

                if !model.awayDevices.isEmpty {
                    MenuAccordion(
                        title: "Away (\(model.awayDevices.count))",
                        isExpanded: $isAwayOpen
                    ) {
                        VStack(spacing: 0) {
                            ForEach(model.awayDevices) { fleetRow(for: $0) }
                        }
                    }
                    .padding(.horizontal, -MenuTheme.Metrics.rowHorizontalPadding)
                }

                if !model.usesCompactDevicePresentation {
                    AddFleetDeviceRow(action: model.beginAddDeviceFlow)
                        .padding(.horizontal, -MenuTheme.Metrics.rowHorizontalPadding)
                }
            }
        }
    }

    private func fleetRow(for device: FleetDevice) -> some View {
        DeviceFleetRow(
            device: device,
            line: model.line(for: device),
            iconSymbol: model.iconSymbol(for: device),
            accessibilitySummary: device.accessibilitySummary(
                isSelected: model.isDeviceSelected(device.id),
                isFocused: model.currentTargetDeviceID == device.id,
                outcome: model.lastOutcome(for: device.id),
                iconOverrideTitle: model.iconOverrideTitle(for: device.id)
            ),
            isSelected: model.isDeviceSelected(device.id),
            action: { device.isAway ? model.beginSetup(device.id) : choose(device) },
            fix: { model.beginSetup(device.id) }
        )
        .contextMenu { deviceContextMenu(for: device) }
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
            // `.hidden` still shows the bar when a mouse is connected.
            .scrollIndicators(.never)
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
        }
    }

    // MARK: Actions people make

    /// Everything that acts on the picked devices, under one heading.
    private var selectionSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            selectionHeader
            if model.targetDevices.count == 1, let device = model.targetDevices.first, device.setupStage == .ready {
                if device.lacksDeveloperFiles {
                    MenuNote("Opening apps and screenshots need Apple’s developer files for \(device.shortSystemName).")
                        .padding(.horizontal, MenuTheme.Metrics.rowHorizontalPadding)
                } else {
                    ownActions(for: device)
                }
            }
            selectionActions
        }
    }

    /// The same height whatever it says, so a status that changes or a button
    /// that comes and goes leaves the rows below where they were.
    private var selectionHeader: some View {
        let targets = model.targetDevices
        let device = targets.count == 1 ? targets.first : nil
        return HStack(spacing: MenuTheme.Metrics.sectionSpacing) {
            VStack(alignment: .leading, spacing: MenuTheme.Metrics.labelSpacing) {
                Text(device?.name ?? "\(targets.count) devices")
                    .font(MenuTheme.Typography.title)
                // The list already says this beside each device.
                if model.usesCompactDevicePresentation {
                    Text(device.map(model.line(for:)) ?? targets.map(\.name).joined(separator: ", "))
                        .font(MenuTheme.Typography.description)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            ZStack(alignment: .trailing) {
                Button("Fix") {}.hidden()
                if model.currentJobID != nil {
                    Button("Cancel") { Task { await model.cancelCurrentJob() } }
                        .accessibilityLabel("Cancel current action")
                } else if model.usesCompactDevicePresentation, let device, let title = device.setupButtonTitle {
                    Button(title) { model.beginSetup(device.id) }
                        .disabled(model.isWorking)
                        .accessibilityLabel("\(title) \(device.name)")
                        .accessibilityHint("Shows the next step for this device")
                } else if model.canPerformSelectedAction(.readPreferences) {
                    // Not a row of its own: it arrives with full control, and
                    // would push the rest of the menu down.
                    Button("Read device settings", systemImage: "arrow.clockwise") {
                        Task { await model.refreshSelectedDevicePreferences() }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(model.isWorking || model.isRefreshing)
                    .help("Read appearance, text size, volume and brightness")
                }
            }
            .controlSize(.small)
        }
        .padding(.horizontal, MenuTheme.Metrics.rowHorizontalPadding)
        .padding(.vertical, MenuTheme.Metrics.rowVerticalPadding)
    }

    private func ownActions(for device: FleetDevice) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.actions(for: device.id)) { action in
                Button {
                    Task { await model.runDeviceAction(action) }
                } label: {
                    HStack(spacing: MenuTheme.Metrics.sectionSpacing) {
                        AppTile(name: action.appName, identifier: action.appIdentifier)
                        Text(action.title).lineLimit(1)
                    }
                }
                .buttonStyle(.menuRow)
                .disabled(model.isWorking)
                .contextMenu {
                    Button(role: .destructive) {
                        Task { await model.removeDeviceAction(action) }
                    } label: {
                        Label("Remove “\(action.title)”", systemImage: "trash")
                    }
                }
                .accessibilityHint("Opens \(action.appName) on \(device.name)")
                .accessibilityAction(named: "Remove") { Task { await model.removeDeviceAction(action) } }
            }

            Button {
                model.beginCreateAction(device.id)
            } label: {
                HStack(spacing: MenuTheme.Metrics.sectionSpacing) {
                    Image(systemName: "plus")
                        .frame(width: MenuTheme.Metrics.fleetAppTileSize)
                        .accessibilityHidden(true)
                    Text("Create your own action")
                }
            }
            .buttonStyle(.menuRow)
            .disabled(model.isWorking)
            .accessibilityHint("Choose an app on \(device.name) to open with one click")
        }
    }

    private func createActionFlow(device: FleetDevice) -> some View {
        MenuFlowView(
            step: MenuFlowStep(
                title: "Create your own action",
                instruction: "Choose an app for Fleet to open on \(device.name).",
                problem: model.errorMessage
            ),
            primary: MenuFlowAction(model.errorMessage == nil ? "Add" : "Try again") {
                if model.errorMessage == nil {
                    Task { await model.saveNewAction() }
                } else {
                    model.reloadAppChoices()
                }
            },
            cancel: model.isWorking ? nil : MenuFlowAction("Cancel", action: model.cancelMenuFlow),
            isBusy: model.isWorking || (model.errorMessage == nil && model.selectedAppIdentifier == nil)
        ) {
            VStack(alignment: .leading, spacing: MenuTheme.Metrics.flowSpacing) {
                if !model.appChoices.isEmpty {
                    TextField("Search \(model.appChoices.count) apps on \(device.name)", text: $model.appSearchText)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Search apps on \(device.name)")
                    appChoiceList
                }
                if model.isLoadingApps {
                    HStack(spacing: MenuTheme.Metrics.sectionSpacing) {
                        ProgressView().controlSize(.small)
                        Text(model.appChoices.isEmpty ? "Reading the list of apps…" : "Reading the apps’ names…")
                            .font(MenuTheme.Typography.description)
                    }
                    .accessibilityElement(children: .combine)
                }
                ForEach(model.otherActionDevices) { other in
                    Toggle(
                        "Also add to \(other.name)",
                        isOn: Binding(
                            get: { model.otherActionDeviceIDs.contains(other.id) },
                            set: { model.setAlsoAdd($0, to: other.id) }
                        )
                    )
                    .toggleStyle(.checkbox)
                }
            }
        }
    }

    private var appChoiceList: some View {
        let apps = model.filteredAppChoices
        return ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0) {
                appChoiceSection("Your own apps", apps: apps.filter(\.isOwnBuild))
                appChoiceSection(
                    apps.contains(where: \.isOwnBuild) ? "Everything else" : "Apps",
                    apps: apps.filter { !$0.isOwnBuild })
                if apps.isEmpty { MenuNote("No app matches that search.") }
            }
        }
        .frame(height: MenuTheme.Metrics.fleetAppListHeight)
    }

    @ViewBuilder
    private func appChoiceSection(_ title: String, apps: [InstalledApp]) -> some View {
        if !apps.isEmpty {
            Text(title)
                .font(MenuTheme.Typography.description)
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .padding(.vertical, MenuTheme.Metrics.rowVerticalPadding)
                .accessibilityAddTraits(.isHeader)
            ForEach(apps) { app in
                AppChoiceRow(app: app, isSelected: model.selectedAppIdentifier == app.identifier) {
                    model.selectApp(app.identifier)
                }
            }
        }
    }

    // MARK: Setup checklist

    /// A page of fixed size. The title, steps and buttons each keep their place,
    /// and only the words between the steps and the buttons vary in length.
    private func setupFlow(_ checklist: DeviceSetupChecklist) -> some View {
        let prompt = model.setupPrompt
        return GlassPanel {
            VStack(alignment: .leading, spacing: MenuTheme.Metrics.flowSpacing) {
                Text(
                    !model.isWorking
                        ? checklist.title : prompt == nil ? "Starting full control" : "Your turn, on the phone itself"
                )
                .font(MenuTheme.Typography.title)
                .foregroundStyle(Color(nsColor: .labelColor))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: MenuTheme.Metrics.sectionSpacing) {
                    ForEach(checklist.steps) {
                        MenuStepRow($0.title, progress: $0.state.progress, accessibilityDetail: $0.note)
                    }
                }
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: MenuTheme.Metrics.flowSpacing) {
                        ForEach(setupWords(checklist, prompt: prompt), id: \.self) { paragraph in
                            Text(LocalizedStringKey(paragraph))
                                .foregroundStyle(Color(nsColor: .labelColor))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if model.showsSetupDetails, !model.isWorking, let detail = checklist.issue?.detail {
                            Text(detail)
                                .font(MenuTheme.Typography.description.monospaced())
                                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: .infinity)
                setupFooter(checklist)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(SetupPageHeight())
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Setup checklist")
    }

    private func setupWords(_ checklist: DeviceSetupChecklist, prompt: DevicePrompt?) -> [String] {
        guard model.isWorking else { return checklist.instructions }
        return [prompt.map { "\($0.message). It waits for one minute." } ?? "This takes a minute or two."]
    }

    private func setupFooter(_ checklist: DeviceSetupChecklist) -> some View {
        HStack(spacing: MenuTheme.Metrics.sectionSpacing) {
            if model.isWorking {
                ProgressView().controlSize(.small)
            } else if let detail = checklist.issue?.detail {
                Button(model.showsSetupDetails ? "Hide" : "Details") { model.showsSetupDetails.toggle() }
                    .buttonStyle(.link)
                    .accessibilityLabel(model.showsSetupDetails ? "Hide details" : "Details")
                if model.showsSetupDetails { MenuCopyButton(text: detail, accessibilityLabel: "Copy the exact error") }
            } else if let note = checklist.hint ?? checklist.steps.first(where: { $0.state == .current })?.note,
                !checklist.isSetUp
            {
                Text(note)
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            // Both buttons stay put while Fleet works, and the last one is
            // always in the same corner.
            if checklist.action != nil {
                Button(action: model.cancelMenuFlow) {
                    Text("Not now").frame(width: MenuTheme.Metrics.fleetSetupButtonWidth)
                }
                .keyboardShortcut(.cancelAction)
                .disabled(model.isWorking)
            }
            if checklist.action == nil, !checklist.isSetUp {
                lastSetupButton(checklist).buttonStyle(.bordered)
            } else {
                lastSetupButton(checklist).buttonStyle(.borderedProminent)
            }
        }
        .font(MenuTheme.Typography.description)
        .controlSize(.small)
        .frame(height: MenuTheme.Metrics.fleetSetupFooterHeight)
    }

    private func lastSetupButton(_ checklist: DeviceSetupChecklist) -> some View {
        Button {
            if checklist.action == nil {
                model.cancelMenuFlow()
            } else {
                Task { await model.performSetupAction() }
            }
        } label: {
            Text(checklist.action?.buttonTitle ?? (checklist.isSetUp ? "Done" : "Not now"))
                .frame(width: MenuTheme.Metrics.fleetSetupButtonWidth)
        }
        // The default button is blue, and leaving isn't what this page is for.
        .keyboardShortcut(checklist.action == nil && !checklist.isSetUp ? .cancelAction : .defaultAction)
        .disabled(model.isWorking)
    }

    @ViewBuilder
    private var selectionActions: some View {
        if model.actionableTargetCount > 0 {
            urlActions
        }
        if model.selectedAppearanceActionVisible {
            SelectedAppearanceButtons(
                state: model.selectedAppearanceState,
                scope: model.selectedActionScope(.setAppearance(.dark)),
                isEnabled: !model.isWorking
            ) { appearance in
                Task { await model.setSelectedAppearance(appearance) }
            }
            .padding(.horizontal, MenuTheme.Metrics.rowHorizontalPadding)
            .padding(.vertical, MenuTheme.Metrics.rowVerticalPadding)
        }
        if model.canPerformSelectedAction(.adjustTextSize(.larger)) {
            textSizeRow
        }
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
        if model.canTakeSelectedScreenshots {
            selectionRow("Save screenshots to Desktop", command: .screenshot(destinationPath: "")) {
                Task { await model.takeSelectedScreenshots() }
            }
        }
        if model.canPerformSelectedAction(.lock) {
            selectionRow("Lock", command: .lock) {
                Task { await model.performSelectedAction(.lock) }
            }
        }
    }

    private var textSizeRow: some View {
        HStack(spacing: MenuTheme.Metrics.fleetActionSpacing) {
            Text("Text size")
            Spacer()
            Text(model.selectedTextSizeSummary)
                .font(MenuTheme.Typography.description)
                .foregroundStyle(.secondary)
            Button("Smaller", systemImage: "textformat.size.smaller") {
                Task { await model.adjustSelectedTextSize(.smaller) }
            }
            .accessibilityLabel("Use smaller system text on selected devices")
            Button("Larger", systemImage: "textformat.size.larger") {
                Task { await model.adjustSelectedTextSize(.larger) }
            }
            .accessibilityLabel("Use larger system text on selected devices")
        }
        .labelStyle(.iconOnly)
        .controlSize(.small)
        .disabled(model.isWorking)
        .padding(.horizontal, MenuTheme.Metrics.rowHorizontalPadding)
        .padding(.vertical, MenuTheme.Metrics.rowVerticalPadding)
    }

    /// A row for the picked devices, with "1 of 2" at the end when some can't do it.
    private func selectionRow(
        _ title: String, command: DeviceCommand, action: @escaping () -> Void
    ) -> some View {
        let scope = model.selectedActionScope(command)
        return Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if let scope {
                    Text(scope)
                        .font(MenuTheme.Typography.description)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.menuRow)
        .disabled(model.isWorking)
        .help(model.selectedActionNote(command) ?? title)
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
            case let .setup(deviceID):
                if let checklist = model.setupChecklist, checklist.deviceID == deviceID {
                    setupFlow(checklist)
                } else {
                    missingDeviceFlow
                }
            case let .createAction(deviceID):
                if let device = model.devices.first(where: { $0.id == deviceID }) {
                    createActionFlow(device: device)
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
        Text(device.factsText)
        Divider()

        if device.isAutomationReady {
            Button {
                Task { await model.stopAutomation(deviceID: device.id) }
            } label: {
                Label("Stop full control", systemImage: "stop.circle")
            }
            .disabled(!model.canStopAutomation(deviceID: device.id))
            .accessibilityHint("Stops tapping, typing and settings on \(device.name)")
        } else if device.isReachable, device.isEnrolled, device.isPaired,
            device.isDeveloperModeEnabled, !device.isOlderApple
        {
            Button {
                Task { await model.startAutomation(deviceID: device.id) }
            } label: {
                Label("Start full control", systemImage: "play.circle")
            }
            .disabled(!model.canStartAutomation(deviceID: device.id))
            .accessibilityHint(model.automationUnlockGuidance)
        }

        if device.isAutomationReady
            || device.isReachable && device.isEnrolled && device.isPaired
                && device.isDeveloperModeEnabled && !device.isOlderApple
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

        let power: [(DeviceCapability, String, String, DeviceCommand)] = [
            (.unlock, "Unlock", "lock.open", .unlock),
            (.restart, "Restart", "arrow.clockwise", .restart),
            (.shutdown, "Shut down", "power", .shutdown),
        ].filter { device.capabilities.contains($0.0) }
        if !power.isEmpty {
            Divider()
            ForEach(power, id: \.1) { _, title, symbol, command in
                Button(title, systemImage: symbol) { Task { await model.perform(command, on: device.id) } }
                    .disabled(
                        model.isWorking || !device.isReachable || !device.isEnrolled
                            || device.readiness == .interacting)
            }
        }

        Divider()

        Button(role: .destructive) {
            model.beginRemoveDevice(device.id)
        } label: {
            Label("Remove from fleet", systemImage: "trash")
        }
    }

    /// Fleet's own settings only. Anything about a device is with the device.
    private var settings: some View {
        MenuAccordion(isExpanded: $isSettingsOpen) {
            SettingsStack {
                HStack {
                    Text("Devices")
                    Spacer()
                    Picker("Device layout", selection: $model.usesCompactDevicePresentation) {
                        Text("List").tag(false)
                        Text("Strip").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Device layout")
                }
                VStack(alignment: .leading, spacing: MenuTheme.Metrics.settingSpacing) {
                    SettingRow(title: "Refresh automatically", isOn: $model.automaticallyRefreshDevices)
                    LaunchAtLoginRow(controller: model.loginItem)
                    SettingRow(
                        title: "Hide when nothing is connected",
                        isOn: Binding(
                            get: { model.presence.showsOnlyWhileConnected },
                            set: { model.presence.setShowsOnlyWhileConnected($0) }
                        )
                    )
                    .help("Open \(model.identity.name) again to bring it back")
                }
            }
            .padding(.bottom, MenuTheme.Metrics.sectionSpacing)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Fleet settings")
        }
    }
}

private struct SelectedAppearanceButtons: View {
    let state: SelectedAppearanceState
    let scope: String?
    let isEnabled: Bool
    let action: (DeviceAppearance) -> Void

    private var note: String {
        let title = state == .mixed || state == .automatic ? state.title : nil
        return [scope, title].compactMap(\.self).joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MenuTheme.Metrics.fleetActionSpacing) {
            HStack {
                Text("Appearance")
                Spacer()
                // The ticked button says Light or Dark, and an unread one says nothing.
                Text(note)
                    .font(MenuTheme.Typography.description)
                    .foregroundStyle(.secondary)
                    .help(state == .automatic ? "Choosing one turns Automatic off" : "")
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
                Text([scope, reading].compactMap(\.self).joined(separator: " · "))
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
            // Only a slider that can't be moved needs to explain itself.
            if !isEnabled, let detail { MenuNote(detail) }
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

    private var reading: String { hasDraft ? "\(Int(draft.rounded()))%" : summary }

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
            Label("Add a device", systemImage: "plus")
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
            "Click selects only this device. Command-click toggles it; Shift-click selects a range."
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
    let line: String
    let iconSymbol: String
    let accessibilitySummary: String
    let isSelected: Bool
    let action: () -> Void
    let fix: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: MenuTheme.Metrics.sectionSpacing) {
            Button(action: action) {
                HStack(spacing: MenuTheme.Metrics.sectionSpacing) {
                    circle
                    VStack(alignment: .leading, spacing: MenuTheme.Metrics.moduleTextSpacing) {
                        Text(device.name)
                            .font(MenuTheme.Typography.title)
                            .lineLimit(1)
                        Text(line)
                            .font(MenuTheme.Typography.status)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilitySummary)
            .accessibilityValue(line)
            .accessibilityHint(
                device.isAway
                    ? "Shows how to bring this device back"
                    : "Click selects only this device. Command-click toggles it; Shift-click selects a range."
            )
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)

            if let title = device.setupButtonTitle {
                Button(title, action: fix)
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .accessibilityLabel("\(title) \(device.name)")
                    .accessibilityHint("Shows the next step for this device")
            }
        }
        .opacity(device.isAway && device.setupButtonTitle == nil ? MenuTheme.Metrics.fleetAwayOpacity : 1)
        .padding(.horizontal, MenuTheme.Metrics.rowHorizontalPadding)
        .padding(.vertical, MenuTheme.Metrics.rowVerticalPadding)
        .background {
            RoundedRectangle(cornerRadius: MenuTheme.Metrics.rowCornerRadius)
                .fill(AnyShapeStyle(.quaternary))
                .opacity(isHovering ? 1 : 0)
        }
        .onHover { isHovering = $0 }
    }

    private var circle: some View {
        let isInUse = device.readiness == .interacting
        return Image(systemName: iconSymbol)
            .font(MenuTheme.Typography.optionIcon)
            .foregroundStyle(isSelected && !isInUse ? MenuTheme.Palette.onSelection : AnyShapeStyle(.primary))
            .frame(width: MenuTheme.Metrics.optionIconSize, height: MenuTheme.Metrics.optionIconSize)
            .background(
                isInUse
                    ? MenuTheme.Palette.fleetInUseFill
                    : isSelected ? MenuTheme.Palette.selectionFill : MenuTheme.Palette.idleFill,
                in: Circle()
            )
            .overlay {
                if isInUse, isSelected {
                    Circle().strokeBorder(Color.accentColor, lineWidth: MenuTheme.Metrics.fleetUseOutlineWidth)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                FleetStatusDot(device: device)
                    .padding(MenuTheme.Metrics.labelSpacing)
                    .background(Color(nsColor: .windowBackgroundColor), in: Circle())
                    .offset(x: MenuTheme.Metrics.labelSpacing, y: MenuTheme.Metrics.labelSpacing)
            }
            .accessibilityHidden(true)
    }
}

/// A coloured square with an app's initials. Devices don't hand over real
/// icons, and a made-up one would look like it was the app's.
private struct AppTile: View {
    let name: String
    let identifier: String

    private static let colours: [NSColor] = [
        .systemBlue, .systemGreen, .systemOrange, .systemPurple, .systemPink, .systemTeal, .systemIndigo, .systemBrown,
    ]

    private var initials: String {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let letters = words.count > 1 ? words.prefix(2).compactMap(\.first) : Array(words.first?.prefix(1) ?? "?")
        return String(letters).uppercased()
    }

    private var colour: Color {
        // Swift's own hash changes on every launch, which would change the colour too.
        let sum = identifier.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return Color(nsColor: Self.colours[sum % Self.colours.count])
    }

    var body: some View {
        Text(initials)
            .font(.caption2.bold())
            .foregroundStyle(.white)
            .frame(width: MenuTheme.Metrics.fleetAppTileSize, height: MenuTheme.Metrics.fleetAppTileSize)
            .background(colour, in: RoundedRectangle(cornerRadius: MenuTheme.Metrics.fieldCornerRadius))
            .accessibilityHidden(true)
    }
}

private struct AppChoiceRow: View {
    let app: InstalledApp
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: MenuTheme.Metrics.sectionSpacing) {
                AppTile(name: app.name, identifier: app.identifier)
                VStack(alignment: .leading, spacing: 0) {
                    Text(app.name).lineLimit(1)
                    if app.isOwnBuild {
                        Text(app.identifier)
                            .font(MenuTheme.Typography.description)
                            .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(isSelected ? MenuTheme.Palette.onSelection : AnyShapeStyle(.primary))
            .padding(.horizontal, MenuTheme.Metrics.fieldSpacing)
            .padding(.vertical, MenuTheme.Metrics.rowVerticalPadding)
            .background(
                isSelected ? MenuTheme.Palette.selectionFill : AnyShapeStyle(.clear),
                in: RoundedRectangle(cornerRadius: MenuTheme.Metrics.rowCornerRadius)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The rest of the menu's height, so the page fills the space the menu had.
private struct SetupPageHeight: ViewModifier {
    @Environment(\.menuTakeoverHeight) private var available

    func body(content: Content) -> some View {
        content.frame(
            height: max(available ?? 0, MenuTheme.Metrics.fleetSetupMinimumHeight) - MenuTheme.Metrics.trayPadding * 2)
    }
}

private extension DeviceSetupChecklist.StepState {
    var progress: MenuStepRow.Progress {
        switch self {
        case .done: .done
        case .current: .current
        case .later: .later
        }
    }
}

private extension DeviceSetupChecklist.FleetAction {
    var buttonTitle: String {
        switch self {
        case .startFullControl: "Turn on"
        case .retryFullControl: "Try again"
        case .fixMac: "Fix it"
        }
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

    /// What it is, in one line, for the menu that opens from the device itself.
    var factsText: String {
        let system = platform == .android ? "Android" : formFactor == .tablet ? "iPadOS" : "iOS"
        return [
            model, osVersion.map { "\(system) \($0)" },
            connections.isEmpty ? nil : transportText, liveState?.batteryLevel.map { "\($0)%" },
        ].compactMap(\.self).joined(separator: ", ")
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

    /// The button beside a device, only when Fleet has a next step to show.
    var setupButtonTitle: String? {
        guard activeOwner == nil else { return nil }
        return switch setupStage {
        case .away: nil
        case .unpaired: "Pair"
        case .locked, .developerModeOff, .notAdded: "Fix"
        case .ready: automationIssue != nil && !isAutomationReady ? "Fix" : nil
        }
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
