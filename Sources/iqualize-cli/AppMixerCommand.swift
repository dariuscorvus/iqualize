import ArgumentParser
import Foundation
import IQControlProtocol

struct Apps: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "apps",
        abstract: "List audio processes and their App Mixer state (normal, muted, bypassed)."
    )

    @Flag(name: .shortAndLong, help: "Also list processes that are silent and unrouted.")
    var all = false

    @Flag(help: "Show quick usage examples for this command.")
    var tldr = false

    func run() {
        if tldr { printTldr(matching: "apps"); return }
        let response = requireOK(sendOrExit(CLIRequest(command: CLICommand.listApps)))
        print(formatAppMixer(apps: response.apps ?? [], status: response.status, includeIdle: all))
    }
}

/// Shared shape of `mute` and `bypass-app`: a target plus on/off/toggle.
enum AppRouteAction: String, ExpressibleByArgument, CaseIterable {
    case on, off, toggle
}

private func runAppRoute(route: String, target: String, action: AppRouteAction) {
    let request: CLIRequest
    switch action {
    case .on:
        request = CLIRequest(command: CLICommand.setAppRoute, stringArg: target, stringArg2: route)
    case .off:
        request = CLIRequest(command: CLICommand.setAppRoute, stringArg: target, stringArg2: CLIAppRoute.normal)
    case .toggle:
        request = CLIRequest(command: CLICommand.toggleAppRoute, stringArg: target, stringArg2: route)
    }
    let response = requireOK(sendOrExit(request))
    print(describeTarget(target, apps: response.apps ?? [], status: response.status))
}

struct Mute: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mute",
        abstract: "Silence an app or a single process. A PID lasts until the process exits; a bundle ID is saved as a rule."
    )

    @Argument(help: "A PID (one process) or a bundle ID (every process of that app, saved). Use 'tldr' for examples.")
    var target: String

    @Argument(help: "on (default), off, or toggle.")
    var action: AppRouteAction = .on

    func run() {
        if target == "tldr" { printTldr(matching: "mute"); return }
        runAppRoute(route: CLIAppRoute.muted, target: target, action: action)
    }
}

struct BypassApp: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bypass-app",
        abstract: "Let an app or a single process play natively, without EQ. A PID lasts until the process exits; a bundle ID is saved as a rule."
    )

    @Argument(help: "A PID (one process) or a bundle ID (every process of that app, saved). Use 'tldr' for examples.")
    var target: String

    @Argument(help: "on (default), off, or toggle.")
    var action: AppRouteAction = .on

    func run() {
        if target == "tldr" { printTldr(matching: "bypass-app"); return }
        runAppRoute(route: CLIAppRoute.bypassed, target: target, action: action)
    }
}

// MARK: - Output

func formatAppMixer(apps: [CLIAppSummary], status: CLIStatusPayload?, includeIdle: Bool) -> String {
    let shown = apps.filter { includeIdle || $0.isPlaying || $0.route != CLIAppRoute.normal }
    var lines: [String] = []
    if shown.isEmpty {
        lines.append(includeIdle ? "No audio processes." : "No process is playing audio. Use --all to list idle ones.")
    } else {
        func row(_ pid: String, _ state: String, _ audio: String, _ app: String) -> String {
            pad(pid, 7) + " " + pad(state, 10) + " " + pad(audio, 8) + " " + app
        }
        lines.append(row("PID", "STATE", "AUDIO", "APP"))
        for app in shown {
            lines.append(row(String(app.pid), formatRoute(app),
                             app.isPlaying ? "playing" : "-", formatAppName(app)))
        }
    }
    let ruleLines = formatRules(status)
    if !ruleLines.isEmpty {
        lines.append("")
        lines.append(contentsOf: ruleLines)
    }
    if status?.isRunning == false {
        lines.append("")
        lines.append("Note: capture is off, so nothing is muted or bypassed until it is back on.")
    }
    return lines.joined(separator: "\n")
}

private func pad(_ text: String, _ width: Int) -> String {
    text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
}

/// "muted" for a per-process override, "muted*" when a saved rule applies.
private func formatRoute(_ app: CLIAppSummary) -> String {
    guard app.route != CLIAppRoute.normal else { return app.route }
    return app.routeSource == "process" ? app.route : app.route + "*"
}

private func formatAppName(_ app: CLIAppSummary) -> String {
    var text = app.name
    if app.isHelper, let own = app.bundleID {
        text += " — helper \(own)"
    } else if let bundle = app.appBundleID {
        text += " (\(bundle))"
    }
    return text
}

private func formatRules(_ status: CLIStatusPayload?) -> [String] {
    var lines: [String] = []
    if let muted = status?.appMixerMutedApps, !muted.isEmpty {
        lines.append("Muted by rule: " + muted.joined(separator: ", "))
    }
    if let bypassed = status?.appMixerBypassedApps, !bypassed.isEmpty {
        lines.append("Bypassed by rule: " + bypassed.joined(separator: ", "))
    }
    if !lines.isEmpty {
        lines.append("(* = set by a saved rule)")
    }
    return lines
}

private func describeTarget(_ target: String, apps: [CLIAppSummary], status: CLIStatusPayload?) -> String {
    var lines: [String]
    if let pid = Int32(target), let app = apps.first(where: { $0.pid == pid }) {
        lines = ["\(app.name) (PID \(pid)): \(app.route)"]
    } else {
        let muted = status?.appMixerMutedApps?.contains(target) == true
        let bypassed = status?.appMixerBypassedApps?.contains(target) == true
        let rule = muted ? CLIAppRoute.muted : bypassed ? CLIAppRoute.bypassed : CLIAppRoute.normal
        let covered = apps.filter { $0.appBundleID == target || $0.bundleID == target }
        lines = ["\(target): \(rule) (saved rule)"]
        if !covered.isEmpty {
            lines.append("Applies now to PID " + covered.map { String($0.pid) }.joined(separator: ", "))
        }
    }
    if status?.isRunning == false {
        lines.append("Note: capture is off, so this takes effect when capture is back on.")
    }
    return lines.joined(separator: "\n")
}
