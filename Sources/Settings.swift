import AppKit

/// Settings panel for switching, clipboard and file behavior.
final class SettingsWindowController: NSWindowController {
    private let model: AppModel

    private let edgeCheck = NSButton(checkboxWithTitle: "Switch when the pointer leaves the screen edge", target: nil, action: nil)
    private let middleCheck = NSButton(checkboxWithTitle: "Switch with the middle mouse button", target: nil, action: nil)
    private let cornerCheck = NSButton(checkboxWithTitle: "Switch from the top-left hot corner", target: nil, action: nil)
    private let toleranceSlider = NSSlider(value: 1, minValue: 0, maxValue: 20, target: nil, action: nil)
    private let sensitivitySlider = NSSlider(value: 1, minValue: 0.25, maxValue: 2.5, target: nil, action: nil)
    private let toleranceLabel = NSTextField(labelWithString: "1 px")
    private let sensitivityLabel = NSTextField(labelWithString: "1.00×")

    private let clipboardSendCheck = NSButton(checkboxWithTitle: "Send this Mac's clipboard", target: nil, action: nil)
    private let clipboardReceiveCheck = NSButton(checkboxWithTitle: "Receive the other PC's clipboard", target: nil, action: nil)
    private let blockSendCheck = NSButton(checkboxWithTitle: "Block outgoing file transfers", target: nil, action: nil)
    private let receiveFolderPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let chooseFolderButton = NSButton(title: "Choose…", target: nil, action: nil)
    private let autoCleanPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let openFolderButton = NSButton(title: "Open Folder", target: nil, action: nil)
    private let cleanNowButton = NSButton(title: "Clean Now", target: nil, action: nil)
    private let folderStatsLabel = NSTextField(labelWithString: "")

    private let hostModeCheck = NSButton(checkboxWithTitle: "Host mode: forward this Mac's mouse to the other PC", target: nil, action: nil)
    private let launchAtLoginCheck = NSButton(checkboxWithTitle: "Launch KMLink when I log in", target: nil, action: nil)
    private let autoConnectCheck = NSButton(checkboxWithTitle: "Connect automatically when the bridge is attached", target: nil, action: nil)

    init(model: AppModel) {
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 670),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = "KMLink Settings"
        super.init(window: window)
        build()
        loadValues()
    }

    required init?(coder: NSCoder) { nil }

    private func build() {
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)

        root.addArrangedSubview(section("STARTUP"))
        for control in [launchAtLoginCheck, autoConnectCheck] {
            control.target = self
            control.action = #selector(changed)
            root.addArrangedSubview(control)
        }

        root.addArrangedSubview(hostModeCheck)
        let hostHint = NSTextField(wrappingLabelWithString:
            "On (default): when the pointer leaves this screen, KMLink reads the local mouse and sends it over "
            + "the bridge — needed for the Mac's own trackpad or mouse to drive the other PC. "
            + "Off: only announce that control moved and stay passive, e.g. when the physical mouse is attached "
            + "to the other PC or behind a hardware switch.")
        hostHint.font = .systemFont(ofSize: 11)
        hostHint.textColor = .secondaryLabelColor
        hostHint.preferredMaxLayoutWidth = 440
        root.addArrangedSubview(hostHint)

        root.addArrangedSubview(section("SWITCHING"))

        for control in [edgeCheck, middleCheck, cornerCheck] {
            control.target = self
            control.action = #selector(changed)
            root.addArrangedSubview(control)
        }

        root.addArrangedSubview(sliderRow(title: "Edge tolerance", slider: toleranceSlider, value: toleranceLabel))
        root.addArrangedSubview(sliderRow(title: "Pointer speed", slider: sensitivitySlider, value: sensitivityLabel))
        let speedHint = NSTextField(wrappingLabelWithString:
            "1.00× keeps the macOS default. Below 1.00× slows the pointer of the bridge's "
            + "virtual mouse (the one that moves while the other PC is controlling this Mac); "
            + "above 1.00× speeds it up.")
        speedHint.font = .systemFont(ofSize: 11)
        speedHint.textColor = .secondaryLabelColor
        speedHint.preferredMaxLayoutWidth = 440
        root.addArrangedSubview(speedHint)

        root.addArrangedSubview(section("CLIPBOARD"))
        for control in [clipboardSendCheck, clipboardReceiveCheck] {
            control.target = self
            control.action = #selector(changed)
            root.addArrangedSubview(control)
        }

        root.addArrangedSubview(section("FILES"))
        blockSendCheck.target = self
        blockSendCheck.action = #selector(changed)
        root.addArrangedSubview(blockSendCheck)

        for loc in AppSettings.ReceiveFolderLocation.allCases {
            receiveFolderPopup.addItem(withTitle: loc.displayTitle)
        }
        receiveFolderPopup.target = self
        receiveFolderPopup.action = #selector(receiveFolderSelectionChanged)
        receiveFolderPopup.widthAnchor.constraint(equalToConstant: 265).isActive = true
        chooseFolderButton.bezelStyle = .rounded
        chooseFolderButton.target = self
        chooseFolderButton.action = #selector(chooseCustomFolder)
        let receiveLabel = NSTextField(labelWithString: "Receive folder")
        receiveLabel.font = .systemFont(ofSize: 12)
        let receiveRow = NSStackView(views: [receiveLabel, receiveFolderPopup, chooseFolderButton])
        receiveRow.orientation = .horizontal
        receiveRow.spacing = 8
        receiveRow.alignment = .centerY
        root.addArrangedSubview(receiveRow)

        for retention in AppSettings.ReceiveAutoCleanRetention.allCases {
            autoCleanPopup.addItem(withTitle: retention.displayTitle)
        }
        autoCleanPopup.target = self
        autoCleanPopup.action = #selector(changed)
        root.addArrangedSubview(popupRow(title: "Auto-clean received files", popup: autoCleanPopup, width: 170))

        openFolderButton.bezelStyle = .rounded
        openFolderButton.target = self
        openFolderButton.action = #selector(openReceivedFolder)
        cleanNowButton.bezelStyle = .rounded
        cleanNowButton.target = self
        cleanNowButton.action = #selector(cleanNow)
        folderStatsLabel.font = .systemFont(ofSize: 11)
        folderStatsLabel.textColor = .secondaryLabelColor
        let folderActions = NSStackView(views: [openFolderButton, cleanNowButton, folderStatsLabel])
        folderActions.orientation = .horizontal
        folderActions.spacing = 8
        folderActions.alignment = .centerY
        root.addArrangedSubview(folderActions)

        let filesHint = NSTextField(wrappingLabelWithString:
            "Windows-to-Mac clipboard files are saved here so ⌘V can paste them in Finder. "
            + "Auto-clean checks on startup and hourly, skipping active downloads, clipboard files, "
            + "and any non-KMLink files in custom folders.")
        filesHint.font = .systemFont(ofSize: 11)
        filesHint.textColor = .secondaryLabelColor
        filesHint.preferredMaxLayoutWidth = 460
        root.addArrangedSubview(filesHint)

        let hint = NSTextField(wrappingLabelWithString:
            "Edge switching uses the screen side chosen in the main window. The hot corner is the top-left 24×24 px of the virtual desktop.")
        hint.font = .systemFont(ofSize: 10)
        hint.textColor = .tertiaryLabelColor
        root.addArrangedSubview(hint)

        let close = NSButton(title: "Done", target: self, action: #selector(closePanel))
        close.bezelStyle = .rounded
        close.keyEquivalent = "\r"
        root.addArrangedSubview(close)

        for view in root.arrangedSubviews {
            view.widthAnchor.constraint(lessThanOrEqualToConstant: 480).isActive = true
        }

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 670))
        container.addSubview(root)
        root.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            root.topAnchor.constraint(equalTo: container.topAnchor),
            root.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -18)
        ])
        window?.contentView = container
        window?.setContentSize(NSSize(width: 520, height: 670))
    }

    private func popupRow(title: String, popup: NSPopUpButton, width: CGFloat) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12)
        popup.widthAnchor.constraint(equalToConstant: width).isActive = true
        let row = NSStackView(views: [label, popup])
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .centerY
        return row
    }

    private func section(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func sliderRow(title: String, slider: NSSlider, value: NSTextField) -> NSView {
        slider.target = self
        slider.action = #selector(changed)
        slider.isContinuous = true
        slider.widthAnchor.constraint(equalToConstant: 240).isActive = true
        value.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12)
        let row = NSStackView(views: [label, slider, value])
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .centerY
        return row
    }

    private func loadValues() {
        let settings = AppSettings.shared
        hostModeCheck.state = settings.forwardLocalInput ? .on : .off
        hostModeCheck.target = self
        hostModeCheck.action = #selector(changed)
        launchAtLoginCheck.state = settings.launchAtLogin ? .on : .off
        autoConnectCheck.state = settings.autoConnectUSB ? .on : .off
        edgeCheck.state = settings.edgeSwitchingEnabled ? .on : .off
        middleCheck.state = settings.middleButtonSwitch ? .on : .off
        cornerCheck.state = settings.hotCornerSwitch ? .on : .off
        toleranceSlider.doubleValue = settings.edgeTolerance
        sensitivitySlider.doubleValue = settings.mouseSensitivity
        clipboardSendCheck.state = settings.clipboardSendEnabled ? .on : .off
        clipboardReceiveCheck.state = settings.clipboardReceiveEnabled ? .on : .off
        blockSendCheck.state = settings.blockFileSending ? .on : .off
        updateReceiveFolderPopup()
        if let retIdx = AppSettings.ReceiveAutoCleanRetention.allCases.firstIndex(of: settings.receiveAutoCleanRetention) {
            autoCleanPopup.selectItem(at: retIdx)
        }
        updateLabels()
        refreshFolderStats()
    }

    private func updateReceiveFolderPopup() {
        let settings = AppSettings.shared
        let locations = AppSettings.ReceiveFolderLocation.allCases
        if let customIdx = locations.firstIndex(of: .custom),
           let item = receiveFolderPopup.item(at: customIdx) {
            if let customPath = settings.customReceiveFolderPath {
                item.title = "Custom (\(abbreviatePath(customPath)))"
            } else {
                item.title = AppSettings.ReceiveFolderLocation.custom.displayTitle
            }
        }
        if let locIdx = locations.firstIndex(of: settings.receiveFolderLocation) {
            receiveFolderPopup.selectItem(at: locIdx)
        }
        receiveFolderPopup.toolTip = settings.downloadsDirectory.path
    }

    private func abbreviatePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let short = path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
        if short.count <= 28 { return short }
        return "…/" + URL(fileURLWithPath: path).lastPathComponent
    }

    func refreshFolderStats() {
        model.loadReceivedFolderStats { [weak self] stats in
            self?.applyFolderStats(stats)
        }
    }

    private func applyFolderStats(_ stats: ReceivedFileCleanup.FolderStats, suffix: String? = nil) {
        let base: String
        let onlyTagged = AppSettings.shared.cleanOnlyTaggedReceivedFiles
        if stats.fileCount == 0 {
            base = onlyTagged ? "No KMLink files" : "Empty"
        } else {
            let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(stats.totalBytes), countStyle: .file)
            let noun = onlyTagged
                ? (stats.fileCount == 1 ? "KMLink file" : "KMLink files")
                : (stats.fileCount == 1 ? "file" : "files")
            base = "\(stats.fileCount) \(noun) (\(sizeStr))"
        }
        folderStatsLabel.stringValue = suffix.map { "\(base) · \($0)" } ?? base
    }

    private func updateLabels() {
        toleranceLabel.stringValue = "\(Int(toleranceSlider.doubleValue.rounded())) px"
        sensitivityLabel.stringValue = String(format: "%.2f×", sensitivitySlider.doubleValue)
    }

    @objc private func receiveFolderSelectionChanged() {
        let settings = AppSettings.shared
        let locations = AppSettings.ReceiveFolderLocation.allCases
        let idx = receiveFolderPopup.indexOfSelectedItem
        guard locations.indices.contains(idx) else { return }
        let chosen = locations[idx]
        if chosen == .custom && settings.customReceiveFolderURL == nil {
            chooseCustomFolder()
            return
        }
        settings.receiveFolderLocation = chosen
        updateReceiveFolderPopup()
        model.applySettings()
        refreshFolderStats()
    }

    @objc private func chooseCustomFolder() {
        let settings = AppSettings.shared
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Select"
        panel.message = "Choose where KMLink saves received files from Windows. Auto-clean will only remove files received by KMLink."
        let currentDir = settings.downloadsDirectory
        if FileManager.default.fileExists(atPath: currentDir.path) {
            panel.directoryURL = currentDir
        }
        if panel.runModal() == .OK, let url = panel.url {
            settings.customReceiveFolderPath = url.path
            settings.receiveFolderLocation = .custom
            updateReceiveFolderPopup()
            model.applySettings()
            refreshFolderStats()
        } else {
            updateReceiveFolderPopup()
        }
    }

    @objc private func changed() {
        let settings = AppSettings.shared
        settings.edgeSwitchingEnabled = edgeCheck.state == .on
        settings.middleButtonSwitch = middleCheck.state == .on
        settings.hotCornerSwitch = cornerCheck.state == .on
        settings.edgeTolerance = toleranceSlider.doubleValue.rounded()
        settings.mouseSensitivity = sensitivitySlider.doubleValue
        settings.clipboardSendEnabled = clipboardSendCheck.state == .on
        settings.clipboardReceiveEnabled = clipboardReceiveCheck.state == .on
        settings.blockFileSending = blockSendCheck.state == .on
        let retIndex = autoCleanPopup.indexOfSelectedItem
        let retentions = AppSettings.ReceiveAutoCleanRetention.allCases
        if retentions.indices.contains(retIndex) {
            settings.receiveAutoCleanRetention = retentions[retIndex]
        }
        let wantLaunch = launchAtLoginCheck.state == .on
        if wantLaunch != settings.launchAtLogin {
            settings.launchAtLogin = wantLaunch
            let mechanism = LaunchAtLogin.setEnabled(wantLaunch)
            model.appendLog("Launch at login: \(mechanism)")
        }
        settings.forwardLocalInput = hostModeCheck.state == .on
        settings.autoConnectUSB = autoConnectCheck.state == .on
        updateLabels()
        model.applySettings()
        refreshFolderStats()
    }

    @objc private func openReceivedFolder() {
        model.openReceivedFilesFolder()
    }

    @objc private func cleanNow() {
        cleanNowButton.isEnabled = false
        model.runReceivedFileCleanup(manual: true) { [weak self] result, stats in
            guard let self else { return }
            self.cleanNowButton.isEnabled = true
            let suffix: String?
            if result.removedCount > 0 {
                suffix = "removed \(result.removedCount)"
            } else if result.skippedProtectedCount > 0 {
                suffix = "\(result.skippedProtectedCount) on clipboard"
            } else {
                suffix = nil
            }
            self.applyFolderStats(stats, suffix: suffix)
        }
    }

    @objc private func closePanel() {
        window?.orderOut(nil)
    }
}
