import AppKit

/// A menu item that runs a closure, so the App Mixer submenu can bind each
/// row to its app or process without a selector per case.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, keyEquivalent: String = "", handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run(_:)), keyEquivalent: keyEquivalent)
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func run(_ sender: Any?) { handler() }
}

/// Builds the menu bar's "App Mixer" submenu.
///
/// Each app playing audio (or muted / sent past the EQ) gets a row with its
/// own submenu: "Mute" and "Play Without EQ" act on the app's running
/// processes until they quit; the "Always ..." entries save a rule by bundle
/// ID. With the advanced per-helper setting on, the app's helper processes
/// are listed underneath, each with its own toggle.
@available(macOS 14.2, *)
@MainActor
enum AppMixerMenuBuilder {
    static func makeItem(controller: AppMixerController, captureRunning: Bool) -> NSMenuItem {
        let groups = controller.visibleGroups()
        let mutedCount = controller.routing.muted.count
        let title = mutedCount > 0 ? "App Mixer (\(mutedCount) muted)" : "App Mixer"
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = makeSubmenu(controller: controller, groups: groups, captureRunning: captureRunning)
        return item
    }

    private static func makeSubmenu(controller: AppMixerController, groups: [AppMixerGroup],
                                    captureRunning: Bool) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        if !captureRunning {
            menu.addItem(note("Capture is off. Muting resumes when it is back on."))
            menu.addItem(.separator())
        }

        if groups.isEmpty {
            menu.addItem(note("No app is playing audio"))
        } else {
            menu.addItem(header("Playing Now"))
            for group in groups {
                menu.addItem(appItem(group, controller: controller))
            }
        }

        let orphanRules = controller.rulesWithoutRunningApp(excluding: groups)
        if !orphanRules.isEmpty {
            menu.addItem(.separator())
            menu.addItem(header("Saved Rules"))
            for rule in orphanRules {
                let verb = rule.route == .muted ? "Always Muted" : "Always Without EQ"
                let item = ClosureMenuItem(title: "\(rule.key) — \(verb)") {
                    try? controller.setRoute(.normal, for: .bundleID(rule.key))
                }
                item.state = .on
                item.toolTip = "Click to remove this rule."
                menu.addItem(item)
            }
        }
        return menu
    }

    private static func appItem(_ group: AppMixerGroup, controller: AppMixerController) -> NSMenuItem {
        let shared = controller.sharedRoute(of: group)
        var title = group.name
        switch shared {
        case .muted: title += " — Muted"
        case .bypassed: title += " — Without EQ"
        case .normal: break
        case nil: title += " — Mixed"
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.state = shared == .muted ? .on : (shared == nil ? .mixed : .off)

        let submenu = NSMenu()
        submenu.autoenablesItems = false

        let mute = ClosureMenuItem(title: "Mute") {
            controller.setRoute(shared == .muted ? .normal : .muted, forProcessesOf: group)
        }
        mute.state = shared == .muted ? .on : .off
        submenu.addItem(mute)

        let bypass = ClosureMenuItem(title: "Play Without EQ") {
            controller.setRoute(shared == .bypassed ? .normal : .bypassed, forProcessesOf: group)
        }
        bypass.state = shared == .bypassed ? .on : .off
        submenu.addItem(bypass)

        if let key = group.ruleKey {
            submenu.addItem(.separator())
            let rule = controller.rules.route(forKey: key)
            let alwaysMute = ClosureMenuItem(title: "Always Mute \(group.name)") {
                try? controller.setRoute(rule == .muted ? .normal : .muted, for: .bundleID(key))
            }
            alwaysMute.state = rule == .muted ? .on : .off
            submenu.addItem(alwaysMute)

            let alwaysBypass = ClosureMenuItem(title: "Always Play \(group.name) Without EQ") {
                try? controller.setRoute(rule == .bypassed ? .normal : .bypassed, for: .bundleID(key))
            }
            alwaysBypass.state = rule == .bypassed ? .on : .off
            submenu.addItem(alwaysBypass)
        }

        if group.hasHelpers {
            submenu.addItem(.separator())
            submenu.addItem(note("Mutes all of \(group.name)'s web content, voice included."))
        }

        if controller.rules.perHelperRules, group.processes.count > 1 {
            submenu.addItem(.separator())
            submenu.addItem(header("Processes"))
            for process in group.processes {
                submenu.addItem(processItem(process, controller: controller))
                if let alternate = helperRuleItem(process, controller: controller) {
                    submenu.addItem(alternate)
                }
            }
        }

        item.submenu = submenu
        return item
    }

    /// One process: click toggles its mute until it quits. With ⌥ held, the
    /// alternate item toggles a saved rule for its own bundle ID.
    private static func processItem(_ process: AudioProcessInfo, controller: AppMixerController) -> NSMenuItem {
        let route = controller.resolvedRoute(for: process).route
        let label = (process.bundleID ?? process.appName)
            + " · PID \(process.pid)"
            + (process.isPlaying ? " · playing" : "")
        let item = ClosureMenuItem(title: label) {
            try? controller.setRoute(route == .muted ? .normal : .muted, for: .process(process.pid))
        }
        item.state = route == .muted ? .on : .off
        item.indentationLevel = 1
        return item
    }

    /// ⌥ alternate of a helper's row: "Always Mute <helper bundle ID>".
    private static func helperRuleItem(_ process: AudioProcessInfo, controller: AppMixerController) -> NSMenuItem? {
        guard process.isHelper, let key = process.bundleID else { return nil }
        let rule = controller.rules.route(forKey: key)
        let item = ClosureMenuItem(title: "Always Mute \(key)") {
            try? controller.setRoute(rule == .muted ? .normal : .muted, for: .bundleID(key))
        }
        item.state = rule == .muted ? .on : .off
        item.indentationLevel = 1
        item.isAlternate = true
        item.keyEquivalentModifierMask = [.option]
        return item
    }

    private static func header(_ title: String) -> NSMenuItem {
        NSMenuItem.sectionHeader(title: title)
    }

    private static func note(_ text: String) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }
}
