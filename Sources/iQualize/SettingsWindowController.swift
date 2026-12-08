import AppKit
import ServiceManagement

@available(macOS 14.2, *)
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let audioEngine: AudioEngine
    private let presetStore: PresetStore
    private let settings: SettingsStore
    private weak var eqWindowController: EQWindowController?

    private var peakLimiterCheckbox: NSButton!
    private var maxGainPicker: NSPopUpButton!
    private var autoScaleCheckbox: NSButton!
    private var preEqCheckbox: NSButton!
    private var postEqCheckbox: NSButton!
    private var preEqLineColorWell: NSColorWell!
    private var postEqLineColorWell: NSColorWell!
    private var preEqLineResetButton: NSButton!
    private var postEqLineResetButton: NSButton!
    private var preEqFillCheckbox: NSButton!
    private var postEqFillCheckbox: NSButton!
    private var preEqFillColorWell: NSColorWell!
    private var postEqFillColorWell: NSColorWell!
    private var preEqFillResetButton: NSButton!
    private var postEqFillResetButton: NSButton!
    private var bandwidthModeSegment: NSSegmentedControl!
    private var themeSegment: NSSegmentedControl!
    private var hideFromDockCheckbox: NSButton!
    private var startAtLoginCheckbox: NSButton!
    private var linkGainCheckbox: NSButton!
    private var installCLIButton: NSButton!
    private var perHelperRulesCheckbox: NSButton!
    /// Lets the owner re-resolve App Mixer routing after a setting changes.
    var onAppMixerSettingsChanged: (() -> Void)?

    init(audioEngine: AudioEngine, presetStore: PresetStore, settings: SettingsStore, eqWindowController: EQWindowController?) {
        self.audioEngine = audioEngine
        self.presetStore = presetStore
        self.settings = settings
        self.eqWindowController = eqWindowController

        let window = ShortcutAwareWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 0),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: true
        )
        window.title = "Settings"
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self

        let contentView = buildContent()
        window.contentView = contentView
        let fitting = contentView.fittingSize
        window.setContentSize(NSSize(width: max(fitting.width, 320), height: fitting.height))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func updateEQWindowController(_ controller: EQWindowController?) {
        eqWindowController = controller
    }

    func windowDidBecomeKey(_ notification: Notification) {
        let state = settings.state
        peakLimiterCheckbox.state = audioEngine.peakLimiter ? .on : .off
        maxGainPicker.selectItem(withTag: Int(audioEngine.maxGainDB))
        autoScaleCheckbox.state = state.autoScale ? .on : .off
        maxGainPicker.isEnabled = !state.autoScale
        preEqCheckbox.state = state.preEqSpectrumEnabled ? .on : .off
        postEqCheckbox.state = state.postEqSpectrumEnabled ? .on : .off
        preEqLineColorWell.color = (state.preEqLineColorHex.flatMap(NSColor.init(srgbHexRGB:))) ?? .systemCyan
        postEqLineColorWell.color = (state.postEqLineColorHex.flatMap(NSColor.init(srgbHexRGB:))) ?? .systemOrange
        preEqFillCheckbox.state = state.preEqFillEnabled ? .on : .off
        postEqFillCheckbox.state = state.postEqFillEnabled ? .on : .off
        preEqFillColorWell.color = (state.preEqFillColorHex.flatMap(NSColor.init(srgbHexRGB:))) ?? .systemCyan
        postEqFillColorWell.color = (state.postEqFillColorHex.flatMap(NSColor.init(srgbHexRGB:))) ?? .systemOrange
        applyPostEqEnabled(!audioEngine.bypassed)
        bandwidthModeSegment.selectedSegment = state.showBandwidthAsQ ? 0 : 1
        themeSegment.selectedSegment = Self.themeIndex(for: state.dreamTheme)
        linkGainCheckbox.state = state.linkGainGlobally ? .on : .off
    }

    func syncBypass(_ on: Bool) {
        applyPostEqEnabled(!on)
    }

    private func applyPostEqEnabled(_ enabled: Bool) {
        for control in [postEqCheckbox, postEqLineColorWell, postEqLineResetButton,
                        postEqFillCheckbox, postEqFillColorWell, postEqFillResetButton] as [NSControl] {
            control.isEnabled = enabled
        }
    }

    private func buildContent() -> NSView {
        let state = settings.state

        let mainStack = NSStackView()
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 16
        mainStack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        mainStack.translatesAutoresizingMaskIntoConstraints = false

        // ── Audio ──
        let audioHeader = makeSectionHeader("Audio")
        mainStack.addArrangedSubview(audioHeader)

        peakLimiterCheckbox = NSButton(checkboxWithTitle: "Peak Limiter",
                                        target: self, action: #selector(togglePeakLimiter(_:)))
        peakLimiterCheckbox.state = audioEngine.peakLimiter ? .on : .off
        mainStack.addArrangedSubview(peakLimiterCheckbox)

        let maxGainRow = NSStackView()
        maxGainRow.orientation = .horizontal
        maxGainRow.spacing = 6

        let maxGainLabel = NSTextField(labelWithString: "Max Gain:")
        maxGainLabel.font = .systemFont(ofSize: 13)
        maxGainRow.addArrangedSubview(maxGainLabel)

        maxGainPicker = NSPopUpButton(frame: .zero, pullsDown: false)
        maxGainPicker.font = .systemFont(ofSize: 13)
        for db: Float in [6, 12, 18, 24] {
            maxGainPicker.addItem(withTitle: "±\(Int(db)) dB")
            maxGainPicker.lastItem?.tag = Int(db)
        }
        maxGainPicker.selectItem(withTag: Int(audioEngine.maxGainDB))
        maxGainPicker.target = self
        maxGainPicker.action = #selector(maxGainChanged(_:))
        maxGainPicker.isEnabled = !state.autoScale
        maxGainRow.addArrangedSubview(maxGainPicker)

        autoScaleCheckbox = NSButton(checkboxWithTitle: "Auto Scale",
                                       target: self, action: #selector(toggleAutoScale(_:)))
        autoScaleCheckbox.state = state.autoScale ? .on : .off
        maxGainRow.addArrangedSubview(autoScaleCheckbox)

        mainStack.addArrangedSubview(maxGainRow)

        perHelperRulesCheckbox = NSButton(checkboxWithTitle: "App Mixer: control helper processes separately",
                                          target: self, action: #selector(togglePerHelperRules(_:)))
        perHelperRulesCheckbox.state = state.appMixerPerHelperRules ? .on : .off
        mainStack.addArrangedSubview(perHelperRulesCheckbox)

        let perHelperHint = NSTextField(wrappingLabelWithString:
            "Lists the helper processes that play an app's sound (such as a built-in browser's audio service) and lets you mute each one on its own.")
        perHelperHint.font = .systemFont(ofSize: 11)
        perHelperHint.textColor = .secondaryLabelColor
        // Same width cap as the CLI hint below, so the label wraps instead of widening the window.
        perHelperHint.preferredMaxLayoutWidth = 280
        mainStack.addArrangedSubview(perHelperHint)

        // ── Display ──
        let displayHeader = makeSectionHeader("Display")
        mainStack.addArrangedSubview(displayHeader)

        preEqCheckbox = NSButton(checkboxWithTitle: "Pre-EQ Spectrum",
                                   target: self, action: #selector(togglePreEqSpectrum(_:)))
        preEqCheckbox.state = state.preEqSpectrumEnabled ? .on : .off
        preEqLineColorWell = makeColorWell(action: #selector(preEqLineColorChanged(_:)))
        preEqLineColorWell.color = (state.preEqLineColorHex.flatMap(NSColor.init(srgbHexRGB:))) ?? .systemCyan
        preEqLineResetButton = makeResetButton(action: #selector(resetPreEqLineColor(_:)))
        preEqFillCheckbox = NSButton(checkboxWithTitle: "Fill",
                                      target: self, action: #selector(togglePreEqFill(_:)))
        preEqFillCheckbox.state = state.preEqFillEnabled ? .on : .off
        preEqFillColorWell = makeColorWell(action: #selector(preEqFillColorChanged(_:)))
        preEqFillColorWell.color = (state.preEqFillColorHex.flatMap(NSColor.init(srgbHexRGB:))) ?? .systemCyan
        preEqFillResetButton = makeResetButton(action: #selector(resetPreEqFillColor(_:)))
        mainStack.addArrangedSubview(makeSpectrumGroup(
            checkbox: preEqCheckbox,
            lineWell: preEqLineColorWell, lineReset: preEqLineResetButton,
            fillCheckbox: preEqFillCheckbox,
            fillWell: preEqFillColorWell, fillReset: preEqFillResetButton
        ))

        postEqCheckbox = NSButton(checkboxWithTitle: "Post-EQ Spectrum",
                                    target: self, action: #selector(togglePostEqSpectrum(_:)))
        postEqCheckbox.state = state.postEqSpectrumEnabled ? .on : .off
        postEqLineColorWell = makeColorWell(action: #selector(postEqLineColorChanged(_:)))
        postEqLineColorWell.color = (state.postEqLineColorHex.flatMap(NSColor.init(srgbHexRGB:))) ?? .systemOrange
        postEqLineResetButton = makeResetButton(action: #selector(resetPostEqLineColor(_:)))
        postEqFillCheckbox = NSButton(checkboxWithTitle: "Fill",
                                       target: self, action: #selector(togglePostEqFill(_:)))
        postEqFillCheckbox.state = state.postEqFillEnabled ? .on : .off
        postEqFillColorWell = makeColorWell(action: #selector(postEqFillColorChanged(_:)))
        postEqFillColorWell.color = (state.postEqFillColorHex.flatMap(NSColor.init(srgbHexRGB:))) ?? .systemOrange
        postEqFillResetButton = makeResetButton(action: #selector(resetPostEqFillColor(_:)))
        let postEqEnabled = !audioEngine.bypassed
        for control in [postEqCheckbox, postEqLineColorWell, postEqLineResetButton,
                        postEqFillCheckbox, postEqFillColorWell, postEqFillResetButton] as [NSControl] {
            control.isEnabled = postEqEnabled
        }
        mainStack.addArrangedSubview(makeSpectrumGroup(
            checkbox: postEqCheckbox,
            lineWell: postEqLineColorWell, lineReset: postEqLineResetButton,
            fillCheckbox: postEqFillCheckbox,
            fillWell: postEqFillColorWell, fillReset: postEqFillResetButton
        ))

        let bwRow = NSStackView()
        bwRow.orientation = .horizontal
        bwRow.spacing = 6

        let bwLabel = NSTextField(labelWithString: "Bandwidth:")
        bwLabel.font = .systemFont(ofSize: 13)
        bwRow.addArrangedSubview(bwLabel)

        bandwidthModeSegment = NSSegmentedControl(labels: ["Q", "Oct"], trackingMode: .selectOne,
                                                    target: self, action: #selector(bandwidthModeChanged(_:)))
        bandwidthModeSegment.selectedSegment = state.showBandwidthAsQ ? 0 : 1
        bwRow.addArrangedSubview(bandwidthModeSegment)

        mainStack.addArrangedSubview(bwRow)

        // ── General ──
        let generalHeader = makeSectionHeader("General")
        mainStack.addArrangedSubview(generalHeader)

        let themeRow = NSStackView()
        themeRow.orientation = .horizontal
        themeRow.spacing = 6

        let themeLabel = NSTextField(labelWithString: "Theme:")
        themeLabel.font = .systemFont(ofSize: 13)
        themeRow.addArrangedSubview(themeLabel)

        themeSegment = NSSegmentedControl(labels: ["Auto", "Light", "Dark"], trackingMode: .selectOne,
                                          target: self, action: #selector(themeChanged(_:)))
        themeSegment.selectedSegment = Self.themeIndex(for: state.dreamTheme)
        themeRow.addArrangedSubview(themeSegment)

        mainStack.addArrangedSubview(themeRow)

        hideFromDockCheckbox = NSButton(checkboxWithTitle: "Hide from Dock",
                                          target: self, action: #selector(toggleHideFromDock(_:)))
        hideFromDockCheckbox.state = state.hideFromDock ? .on : .off
        mainStack.addArrangedSubview(hideFromDockCheckbox)

        startAtLoginCheckbox = NSButton(checkboxWithTitle: "Start at Login",
                                          target: self, action: #selector(toggleStartAtLogin(_:)))
        startAtLoginCheckbox.state = SMAppService.mainApp.status == .enabled ? .on : .off
        mainStack.addArrangedSubview(startAtLoginCheckbox)

        linkGainCheckbox = NSButton(checkboxWithTitle: "Share In/Out dB across all presets",
                                      target: self, action: #selector(toggleLinkGainGlobally(_:)))
        linkGainCheckbox.state = state.linkGainGlobally ? .on : .off
        mainStack.addArrangedSubview(linkGainCheckbox)

        installCLIButton = NSButton(title: Self.cliInstallButtonTitle,
                                     target: self, action: #selector(installCLITool(_:)))
        installCLIButton.bezelStyle = .rounded
        installCLIButton.isEnabled = !Self.cliAlreadyInstalled
        mainStack.addArrangedSubview(installCLIButton)

        let cliHint = NSTextField(wrappingLabelWithString:
            "Adds the `iqualize` command to Terminal. Open a new Terminal window after installing.")
        cliHint.font = .systemFont(ofSize: 11)
        cliHint.textColor = .secondaryLabelColor
        // Without a capped layout width, a wrapping label reports its unwrapped single-line
        // width as its intrinsic size — which would make it the widest row and blow out the
        // window instead of wrapping. Cap it to the window's base content width so it wraps
        // in place and never becomes the width driver.
        cliHint.preferredMaxLayoutWidth = 280
        mainStack.addArrangedSubview(cliHint)

        return mainStack
    }

    private func makeSectionHeader(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .boldSystemFont(ofSize: 13)
        return label
    }

    private func makeColorWell(action: Selector) -> NSColorWell {
        let well = NSColorWell(style: .minimal)
        well.target = self
        well.action = action
        well.widthAnchor.constraint(equalToConstant: 24).isActive = true
        well.heightAnchor.constraint(equalToConstant: 18).isActive = true
        return well
    }

    private func makeResetButton(action: Selector) -> NSButton {
        let image = NSImage(systemSymbolName: "arrow.counterclockwise",
                            accessibilityDescription: "Reset to default")
        let button = NSButton(image: image ?? NSImage(), target: self, action: action)
        button.isBordered = false
        button.toolTip = "Reset to default"
        button.widthAnchor.constraint(equalToConstant: 16).isActive = true
        button.heightAnchor.constraint(equalToConstant: 16).isActive = true
        return button
    }

    private func makeSpectrumRow(checkbox: NSButton, colorWell: NSColorWell, resetButton: NSButton) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 6
        row.alignment = .centerY
        row.addArrangedSubview(checkbox)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(spacer)
        row.addArrangedSubview(colorWell)
        row.addArrangedSubview(resetButton)
        return row
    }

    private func makeSpectrumGroup(checkbox: NSButton,
                                   lineWell: NSColorWell, lineReset: NSButton,
                                   fillCheckbox: NSButton,
                                   fillWell: NSColorWell, fillReset: NSButton) -> NSStackView {
        let group = NSStackView()
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = 4
        group.addArrangedSubview(makeSpectrumRow(checkbox: checkbox,
                                                  colorWell: lineWell,
                                                  resetButton: lineReset))
        let fillRow = makeSpectrumRow(checkbox: fillCheckbox,
                                       colorWell: fillWell,
                                       resetButton: fillReset)
        fillRow.edgeInsets = NSEdgeInsets(top: 0, left: 18, bottom: 0, right: 0)
        group.addArrangedSubview(fillRow)
        return group
    }

    // MARK: - Actions

    @objc private func togglePerHelperRules(_ sender: NSButton) {
        settings.set(\.appMixerPerHelperRules, sender.state == .on)
        onAppMixerSettingsChanged?()
    }

    @objc private func togglePeakLimiter(_ sender: NSButton) {
        audioEngine.peakLimiter = sender.state == .on
        settings.set(\.peakLimiter, audioEngine.peakLimiter)
        eqWindowController?.syncPeakLimiter(audioEngine.peakLimiter)
    }

    @objc private func toggleLinkGainGlobally(_ sender: NSButton) {
        let makeGlobal = sender.state == .on
        if makeGlobal {
            // Per-preset -> Global: current per-preset gain becomes the new shared baseline.
            settings.update {
                $0.inputGainDB = audioEngine.inputGainDB
                $0.outputGainDB = audioEngine.outputGainDB
                $0.linkGainGlobally = true
            }
            audioEngine.gainIsGlobal = true
        } else {
            // Global -> Per-preset: seed the active preset with the current global gain,
            // saved in place whether it's a built-in or a custom preset.
            audioEngine.gainIsGlobal = false
            var preset = audioEngine.activePreset
            preset.inputGainDB = audioEngine.inputGainDB
            preset.outputGainDB = audioEngine.outputGainDB
            if preset.isBuiltIn {
                presetStore.saveBuiltInOverride(preset)
            } else {
                presetStore.saveCustomPreset(preset)
            }
            audioEngine.activePreset = preset
            settings.set(\.linkGainGlobally, false)
        }
        eqWindowController?.syncGainIsGlobal(audioEngine.gainIsGlobal)
        eqWindowController?.syncUIToPreset()
    }

    @objc private func maxGainChanged(_ sender: NSPopUpButton) {
        guard let item = sender.selectedItem else { return }
        audioEngine.maxGainDB = Float(item.tag)
        settings.set(\.maxGainDB, audioEngine.maxGainDB)
        eqWindowController?.syncMaxGain(audioEngine.maxGainDB)
    }

    @objc private func toggleAutoScale(_ sender: NSButton) {
        let on = sender.state == .on
        maxGainPicker.isEnabled = !on
        settings.set(\.autoScale, on)
        eqWindowController?.syncAutoScale(on)
    }

    @objc private func togglePreEqSpectrum(_ sender: NSButton) {
        let on = sender.state == .on
        settings.set(\.preEqSpectrumEnabled, on)
        eqWindowController?.syncPreEqSpectrum(on)
    }

    @objc private func togglePostEqSpectrum(_ sender: NSButton) {
        let on = sender.state == .on
        settings.set(\.postEqSpectrumEnabled, on)
        eqWindowController?.syncPostEqSpectrum(on)
    }

    @objc private func preEqLineColorChanged(_ sender: NSColorWell) {
        let srgb = sender.color.usingColorSpace(.sRGB) ?? sender.color
        settings.set(\.preEqLineColorHex, srgb.srgbHexRGB)
        eqWindowController?.syncPreEqLineColor(srgb)
    }

    @objc private func postEqLineColorChanged(_ sender: NSColorWell) {
        let srgb = sender.color.usingColorSpace(.sRGB) ?? sender.color
        settings.set(\.postEqLineColorHex, srgb.srgbHexRGB)
        eqWindowController?.syncPostEqLineColor(srgb)
    }

    @objc private func resetPreEqLineColor(_ sender: NSButton) {
        settings.set(\.preEqLineColorHex, nil)
        preEqLineColorWell.color = .systemCyan
        eqWindowController?.syncPreEqLineColor(.systemCyan)
    }

    @objc private func resetPostEqLineColor(_ sender: NSButton) {
        settings.set(\.postEqLineColorHex, nil)
        postEqLineColorWell.color = .systemOrange
        eqWindowController?.syncPostEqLineColor(.systemOrange)
    }

    @objc private func togglePreEqFill(_ sender: NSButton) {
        let on = sender.state == .on
        settings.set(\.preEqFillEnabled, on)
        eqWindowController?.syncPreEqFillEnabled(on)
    }

    @objc private func togglePostEqFill(_ sender: NSButton) {
        let on = sender.state == .on
        settings.set(\.postEqFillEnabled, on)
        eqWindowController?.syncPostEqFillEnabled(on)
    }

    @objc private func preEqFillColorChanged(_ sender: NSColorWell) {
        let srgb = sender.color.usingColorSpace(.sRGB) ?? sender.color
        settings.set(\.preEqFillColorHex, srgb.srgbHexRGB)
        eqWindowController?.syncPreEqFillColor(srgb)
    }

    @objc private func postEqFillColorChanged(_ sender: NSColorWell) {
        let srgb = sender.color.usingColorSpace(.sRGB) ?? sender.color
        settings.set(\.postEqFillColorHex, srgb.srgbHexRGB)
        eqWindowController?.syncPostEqFillColor(srgb)
    }

    @objc private func resetPreEqFillColor(_ sender: NSButton) {
        settings.set(\.preEqFillColorHex, nil)
        preEqFillColorWell.color = .systemCyan
        eqWindowController?.syncPreEqFillColor(.systemCyan)
    }

    @objc private func resetPostEqFillColor(_ sender: NSButton) {
        settings.set(\.postEqFillColorHex, nil)
        postEqFillColorWell.color = .systemOrange
        eqWindowController?.syncPostEqFillColor(.systemOrange)
    }

    @objc private func bandwidthModeChanged(_ sender: NSSegmentedControl) {
        let asQ = sender.selectedSegment == 0
        settings.set(\.showBandwidthAsQ, asQ)
        eqWindowController?.syncBandwidthMode(asQ: asQ)
    }

    @objc private func themeChanged(_ sender: NSSegmentedControl) {
        let preference = Self.themePreference(for: sender.selectedSegment)
        settings.set(\.dreamTheme, preference.rawValue)
        eqWindowController?.syncTheme(preference)
    }

    /// Map a persisted `dreamTheme` raw value to a segment index (0 = Auto, 1 = Light, 2 = Dark).
    private static func themeIndex(for raw: String?) -> Int {
        switch DreamThemePreference(rawValue: raw ?? "") {
        case .light: return 1
        case .dark:  return 2
        default:     return 0
        }
    }

    private static func themePreference(for index: Int) -> DreamThemePreference {
        switch index {
        case 1:  return .light
        case 2:  return .dark
        default: return .auto
        }
    }

    @objc private func toggleHideFromDock(_ sender: NSButton) {
        let hide = sender.state == .on
        settings.set(\.hideFromDock, hide)
        NSApp.setActivationPolicy(hide ? .accessory : .regular)
        if !hide {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @objc private func toggleStartAtLogin(_ sender: NSButton) {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Failed to update login item"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
        sender.state = SMAppService.mainApp.status == .enabled ? .on : .off
        settings.set(\.startAtLogin, SMAppService.mainApp.status == .enabled)
    }

    // MARK: - Command Line Tool

    private static let cliInstallPath = "/usr/local/bin/iqualize"
    private static var bundledCLIPath: String {
        Bundle.main.bundlePath + "/Contents/Resources/bin/iqualize"
    }

    private static var cliAlreadyInstalled: Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: cliInstallPath)) == bundledCLIPath
    }

    private static var cliInstallButtonTitle: String {
        cliAlreadyInstalled ? "Command Line Tool Installed" : "Install Command Line Tool…"
    }

    /// Symlinks the CLI bundled in this app (Contents/Resources/bin/iqualize) into
    /// /usr/local/bin, prompting for admin privileges once — the same pattern VS Code and
    /// Sublime Text use for their `code`/`subl` shell commands.
    @objc private func installCLITool(_ sender: NSButton) {
        let cliPath = Self.bundledCLIPath
        guard FileManager.default.fileExists(atPath: cliPath) else {
            let alert = NSAlert()
            alert.messageText = "Command line tool not found"
            alert.informativeText = "The iqualize CLI binary wasn't found in this app bundle."
            alert.runModal()
            return
        }

        let script = "do shell script \"ln -sf '\(cliPath)' '\(Self.cliInstallPath)'\" with administrator privileges"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        do {
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus == 0 {
                sender.title = Self.cliInstallButtonTitle
                sender.isEnabled = !Self.cliAlreadyInstalled
            }
            // Non-zero exit is the user cancelling the admin prompt — not an error worth alerting on.
        } catch {
            let alert = NSAlert()
            alert.messageText = "Failed to install command line tool"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}
