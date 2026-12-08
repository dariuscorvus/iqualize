// App Mixer — silence individual processes, or let them play past the EQ
// (#212), without touching the rest of the system's audio.
//
// AppMixerPolicy decides, per process, from three sources in this order:
//   1. a per-process override (a PID, gone when the process exits),
//   2. a helper bundle-ID rule (only with the advanced per-helper setting),
//   3. an app bundle-ID rule (the outermost app, so a rule for Claude also
//      covers its Chromium audio helper).
// AppMixerController keeps the catalog fresh, resolves the policy and hands
// the PID sets to AudioEngine, which forwards them to the capture helper.

import Foundation
import IQCaptureProtocol
import IQControlProtocol

enum AppRoute: String, Sendable, CaseIterable {
    case normal, muted, bypassed
}

enum AppRouteSource: String, Sendable {
    case process, helper, app
}

struct AppMixerRules: Equatable, Sendable {
    var mutedApps: [String]
    var bypassedApps: [String]
    var perHelperRules: Bool

    static let none = AppMixerRules(mutedApps: [], bypassedApps: [], perHelperRules: false)

    var isEmpty: Bool { mutedApps.isEmpty && bypassedApps.isEmpty }

    /// Muted wins if a key somehow sits in both lists.
    func route(forKey key: String) -> AppRoute? {
        if mutedApps.contains(key) { return .muted }
        if bypassedApps.contains(key) { return .bypassed }
        return nil
    }

    /// Stores `route` for `key`, replacing whatever was there; `.normal`
    /// removes the rule.
    mutating func set(_ route: AppRoute, forKey key: String) {
        mutedApps.removeAll { $0 == key }
        bypassedApps.removeAll { $0 == key }
        switch route {
        case .normal: break
        case .muted: mutedApps.append(key)
        case .bypassed: bypassedApps.append(key)
        }
    }
}

struct ResolvedAppRoute: Equatable, Sendable {
    let route: AppRoute
    let source: AppRouteSource?
}

enum AppMixerPolicy {
    /// The route a process would have from rules alone, ignoring overrides.
    static func ruleRoute(for process: AudioProcessInfo, rules: AppMixerRules) -> ResolvedAppRoute {
        if rules.perHelperRules, process.isHelper, let own = process.bundleID,
           let route = rules.route(forKey: own) {
            return ResolvedAppRoute(route: route, source: .helper)
        }
        if let key = process.appRuleKey, let route = rules.route(forKey: key) {
            return ResolvedAppRoute(route: route, source: .app)
        }
        return ResolvedAppRoute(route: .normal, source: nil)
    }

    static func resolve(_ process: AudioProcessInfo, rules: AppMixerRules,
                        overrides: [Int32: AppRoute]) -> ResolvedAppRoute {
        if let override = overrides[process.pid] {
            return ResolvedAppRoute(route: override, source: override == .normal ? nil : .process)
        }
        return ruleRoute(for: process, rules: rules)
    }

    static func routing(processes: [AudioProcessInfo], rules: AppMixerRules,
                        overrides: [Int32: AppRoute]) -> CaptureProcessRouting {
        var muted: Set<Int32> = []
        var bypassed: Set<Int32> = []
        for process in processes {
            switch resolve(process, rules: rules, overrides: overrides).route {
            case .normal: break
            case .muted: muted.insert(process.pid)
            case .bypassed: bypassed.insert(process.pid)
            }
        }
        return CaptureProcessRouting(muted: muted, bypassed: bypassed)
    }

    /// The override to store when the user sets `route` on one process:
    /// nil (no override) when the rules already give that route.
    static func override(setting route: AppRoute, on process: AudioProcessInfo,
                         rules: AppMixerRules) -> AppRoute? {
        ruleRoute(for: process, rules: rules).route == route ? nil : route
    }
}

/// The processes of one app, as the menu shows them: grouped by the app's
/// rule key (its outermost bundle ID), or alone when outside any bundle.
struct AppMixerGroup: Equatable, Sendable {
    let name: String
    /// Bundle ID an "Always ..." rule is saved under; nil outside a bundle.
    let ruleKey: String?
    let processes: [AudioProcessInfo]

    var pids: [Int32] { processes.map(\.pid) }
    var hasHelpers: Bool { processes.contains(where: \.isHelper) }
    var isPlaying: Bool { processes.contains(where: \.isPlaying) }

    /// Groups in catalog order, which is already sorted by app name.
    static func make(from processes: [AudioProcessInfo]) -> [AppMixerGroup] {
        var order: [String] = []
        var byKey: [String: [AudioProcessInfo]] = [:]
        for process in processes {
            let key = process.appRuleKey ?? "pid:\(process.pid)"
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(process)
        }
        return order.compactMap { key in
            guard let members = byKey[key], let first = members.first else { return nil }
            return AppMixerGroup(name: first.appName, ruleKey: first.appRuleKey, processes: members)
        }
    }
}

/// Target of a mixer command: one process, or every process of a bundle ID.
enum AppMixerTarget: Equatable {
    case process(Int32)
    case bundleID(String)

    /// All digits means a PID; anything else is a bundle ID.
    init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.allSatisfy(\.isNumber) {
            guard let pid = Int32(trimmed), pid > 0 else { return nil }
            self = .process(pid)
        } else {
            self = .bundleID(trimmed)
        }
    }
}

@available(macOS 14.2, *)
@MainActor
final class AppMixerController {
    private let audioEngine: AudioEngine
    private let settings: SettingsStore
    private(set) var processes: [AudioProcessInfo] = []
    /// Per-PID overrides, dropped when the process leaves the catalog.
    private var overrides: [Int32: AppRoute] = [:]
    private var pollTimer: DispatchSourceTimer?
    /// Fired after any change to rules, overrides or the routed sets.
    var onChange: (() -> Void)?

    init(audioEngine: AudioEngine, settings: SettingsStore) {
        self.audioEngine = audioEngine
        self.settings = settings
        refresh()
    }

    var rules: AppMixerRules {
        AppMixerRules(mutedApps: settings.state.mutedApps,
                      bypassedApps: settings.state.bypassedApps,
                      perHelperRules: settings.state.appMixerPerHelperRules)
    }

    var routing: CaptureProcessRouting { audioEngine.processRouting }

    /// Re-reads the catalog, drops overrides for exited processes and pushes
    /// the resolved sets to the engine. Polls once a second while any rule
    /// or override exists, so a newly started process of a ruled app is
    /// caught within a second, and stops polling once there is nothing to do.
    func refresh() {
        processes = AudioProcessCatalog.snapshot()
        let alive = Set(processes.map(\.pid))
        overrides = overrides.filter { alive.contains($0.key) }
        let previous = audioEngine.processRouting
        let next = AppMixerPolicy.routing(processes: processes, rules: rules, overrides: overrides)
        audioEngine.setProcessRouting(next)
        updatePolling()
        if next != previous { onChange?() }
    }

    func resolvedRoute(for process: AudioProcessInfo) -> ResolvedAppRoute {
        AppMixerPolicy.resolve(process, rules: rules, overrides: overrides)
    }

    /// Current route of a target: a process's resolved route, or a bundle
    /// ID's saved rule.
    func route(of target: AppMixerTarget) throws -> AppRoute {
        switch target {
        case .process(let pid):
            return resolvedRoute(for: try catalogProcess(pid)).route
        case .bundleID(let key):
            return rules.route(forKey: key) ?? .normal
        }
    }

    func setRoute(_ route: AppRoute, for target: AppMixerTarget) throws {
        refresh()
        switch target {
        case .process(let pid):
            let process = try catalogProcess(pid)
            overrides[pid] = AppMixerPolicy.override(setting: route, on: process, rules: rules)
        case .bundleID(let key):
            settings.update { state in
                var rules = AppMixerRules(mutedApps: state.mutedApps,
                                          bypassedApps: state.bypassedApps,
                                          perHelperRules: state.appMixerPerHelperRules)
                rules.set(route, forKey: key)
                state.mutedApps = rules.mutedApps
                state.bypassedApps = rules.bypassedApps
            }
            // A fresh rule should be what the user hears: clear overrides on
            // the processes it covers.
            for process in processes where process.appRuleKey == key || process.bundleID == key {
                overrides[process.pid] = nil
            }
        }
        refresh()
        onChange?()
    }

    /// Sets `route`, or back to normal when the target already has it.
    @discardableResult
    func toggleRoute(_ route: AppRoute, for target: AppMixerTarget) throws -> AppRoute {
        refresh()
        let next: AppRoute = try self.route(of: target) == route ? .normal : route
        try setRoute(next, for: target)
        return next
    }

    func summaries() -> [CLIAppSummary] {
        refresh()
        return processes.map { process in
            let resolved = resolvedRoute(for: process)
            return CLIAppSummary(pid: process.pid, name: process.appName,
                                 bundleID: process.bundleID, appBundleID: process.appBundleID,
                                 isHelper: process.isHelper, isPlaying: process.isPlaying,
                                 route: resolved.route.rawValue,
                                 routeSource: resolved.source?.rawValue)
        }
    }

    // MARK: Menu support

    /// Apps worth listing: playing now, or routed by an override or rule.
    func visibleGroups() -> [AppMixerGroup] {
        refresh()
        let visible = processes.filter { $0.isPlaying || resolvedRoute(for: $0).route != .normal }
        return AppMixerGroup.make(from: visible)
    }

    /// The route all of a group's processes share, or nil when they differ.
    func sharedRoute(of group: AppMixerGroup) -> AppRoute? {
        let routes = Set(group.processes.map { resolvedRoute(for: $0).route })
        return routes.count == 1 ? routes.first : nil
    }

    /// Sets `route` on each of the group's processes until they exit,
    /// leaving any saved rule alone.
    func setRoute(_ route: AppRoute, forProcessesOf group: AppMixerGroup) {
        for pid in group.pids {
            try? setRoute(route, for: .process(pid))
        }
    }

    /// Saved rules whose app is not among `groups`, for the menu's rule list.
    func rulesWithoutRunningApp(excluding groups: [AppMixerGroup]) -> [(key: String, route: AppRoute)] {
        let shown = Set(groups.compactMap(\.ruleKey) + groups.flatMap { $0.processes.compactMap(\.bundleID) })
        let rules = self.rules
        return rules.mutedApps.filter { !shown.contains($0) }.map { ($0, AppRoute.muted) }
            + rules.bypassedApps.filter { !shown.contains($0) }.map { ($0, AppRoute.bypassed) }
    }

    private func catalogProcess(_ pid: Int32) throws -> AudioProcessInfo {
        guard let process = processes.first(where: { $0.pid == pid }) else {
            throw CLIHandlerError(message: "no audio process with PID \(pid) (see `iqualize apps`)")
        }
        return process
    }

    private func updatePolling() {
        let needed = !rules.isEmpty || !overrides.isEmpty
        if needed, pollTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
            timer.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.refresh() }
            }
            timer.resume()
            pollTimer = timer
        } else if !needed, let timer = pollTimer {
            timer.cancel()
            pollTimer = nil
        }
    }
}
