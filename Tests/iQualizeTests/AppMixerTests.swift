import XCTest
import IQCaptureProtocol
import IQControlProtocol
@testable import iQualize

/// App Mixer: the app-to-helper routing contract, the policy that turns
/// rules and overrides into PID sets, and the bundle-path logic that ties a
/// helper process to its app.
final class AppMixerTests: XCTestCase {

    // MARK: - CaptureProcessRouting

    func testRoutingArgumentsRoundTrip() {
        let routing = CaptureProcessRouting(muted: [42, 7], bypassed: [99])
        XCTAssertEqual(routing.arguments, ["--muted-pids", "7,42", "--bypassed-pids", "99"])
        XCTAssertEqual(CaptureProcessRouting.fromArguments(["helper"] + routing.arguments), routing)
    }

    func testEmptyRoutingAddsNoArguments() {
        XCTAssertEqual(CaptureProcessRouting.empty.arguments, [])
        XCTAssertEqual(CaptureProcessRouting.fromArguments(["helper", "--device-uid", "X"]), .empty)
    }

    func testRoutingCoexistsWithDeviceUIDArgument() {
        let args = ["helper", CaptureTapChoice.deviceUIDArgument, "BuiltInHeadphones",
                    "--muted-pids", "12"]
        XCTAssertEqual(CaptureTapChoice.deviceUID(fromArguments: args), "BuiltInHeadphones")
        XCTAssertEqual(CaptureProcessRouting.fromArguments(args).muted, [12])
    }

    func testMalformedPIDsAreDropped() {
        let routing = CaptureProcessRouting.fromArguments(["--muted-pids", "12,abc,-3,0,,40"])
        XCTAssertEqual(routing.muted, [12, 40])
    }

    func testMutedWinsOverBypassedForTheSamePID() {
        let routing = CaptureProcessRouting(muted: [5], bypassed: [5, 6])
        XCTAssertEqual(routing.muted, [5])
        XCTAssertEqual(routing.bypassed, [6])
    }

    func testControlLineRoundTrip() throws {
        let routing = CaptureProcessRouting(muted: [3, 1], bypassed: [2])
        let line = try routing.encodedLine()
        XCTAssertEqual(line.last, 0x0a)
        XCTAssertEqual(CaptureProcessRouting.decodeLine(line), routing)
    }

    func testUnknownOrMalformedLinesAreIgnored() {
        XCTAssertNil(CaptureProcessRouting.decodeLine(Data(#"{"type":"other","muted":[],"bypassed":[]}"#.utf8)))
        XCTAssertNil(CaptureProcessRouting.decodeLine(Data("not json\n".utf8)))
        XCTAssertNil(CaptureProcessRouting.decodeLine(Data()))
    }

    func testLineSplitterHandlesPartialAndMultipleLines() {
        var splitter = CaptureLineSplitter(maxLineBytes: 64)
        XCTAssertEqual(splitter.append(Data("ab".utf8)), [])
        XCTAssertEqual(splitter.append(Data("c\nde\nf".utf8)), [Data("abc".utf8), Data("de".utf8)])
        XCTAssertEqual(splitter.append(Data("\n".utf8)), [Data("f".utf8)])
    }

    func testLineSplitterDropsOversizedLineWhole() {
        var splitter = CaptureLineSplitter(maxLineBytes: 4)
        let lines = splitter.append(Data("123456789\nok\n".utf8))
        XCTAssertEqual(lines, [Data("ok".utf8)])
    }

    // MARK: - Bundle paths

    func testHelperResolvesToItsOutermostApp() {
        let path = "/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper"
        XCTAssertEqual(AudioProcessCatalog.outermostAppBundlePath(executablePath: path), "/Applications/Claude.app")
        XCTAssertEqual(AudioProcessCatalog.innermostAppBundlePath(executablePath: path),
                       "/Applications/Claude.app/Contents/Frameworks/Claude Helper.app")
    }

    func testMainExecutableIsItsOwnApp() {
        let path = "/Applications/Music.app/Contents/MacOS/Music"
        XCTAssertEqual(AudioProcessCatalog.outermostAppBundlePath(executablePath: path), "/Applications/Music.app")
        XCTAssertEqual(AudioProcessCatalog.innermostAppBundlePath(executablePath: path), "/Applications/Music.app")
    }

    func testProcessOutsideABundleHasNoApp() {
        XCTAssertNil(AudioProcessCatalog.outermostAppBundlePath(executablePath: "/usr/bin/afplay"))
    }

    // MARK: - Policy

    private let claudeMain = AudioProcessInfo(pid: 100, bundleID: "com.anthropic.claudefordesktop",
                                              isPlaying: false, appBundleID: "com.anthropic.claudefordesktop",
                                              appName: "Claude", isHelper: false)
    private let claudeAudio = AudioProcessInfo(pid: 101, bundleID: "com.anthropic.claudefordesktop.helper",
                                               isPlaying: true, appBundleID: "com.anthropic.claudefordesktop",
                                               appName: "Claude", isHelper: true)
    private let music = AudioProcessInfo(pid: 200, bundleID: "com.apple.Music", isPlaying: true,
                                         appBundleID: "com.apple.Music", appName: "Music", isHelper: false)
    private let afplay = AudioProcessInfo(pid: 300, bundleID: nil, isPlaying: true,
                                          appBundleID: nil, appName: "afplay", isHelper: false)

    private var all: [AudioProcessInfo] { [claudeMain, claudeAudio, music, afplay] }

    func testNoRulesRouteNothing() {
        XCTAssertEqual(AppMixerPolicy.routing(processes: all, rules: .none, overrides: [:]), .empty)
    }

    func testAppRuleCoversItsHelpers() {
        var rules = AppMixerRules.none
        rules.set(.muted, forKey: "com.anthropic.claudefordesktop")
        let routing = AppMixerPolicy.routing(processes: all, rules: rules, overrides: [:])
        XCTAssertEqual(routing.muted, [100, 101])
        XCTAssertEqual(AppMixerPolicy.resolve(claudeAudio, rules: rules, overrides: [:]).source, .app)
    }

    func testHelperRuleNeedsTheAdvancedSetting() {
        var rules = AppMixerRules.none
        rules.set(.muted, forKey: "com.anthropic.claudefordesktop.helper")
        XCTAssertEqual(AppMixerPolicy.routing(processes: all, rules: rules, overrides: [:]), .empty)

        rules.perHelperRules = true
        let routing = AppMixerPolicy.routing(processes: all, rules: rules, overrides: [:])
        XCTAssertEqual(routing.muted, [101])
        XCTAssertEqual(AppMixerPolicy.resolve(claudeAudio, rules: rules, overrides: [:]).source, .helper)
    }

    func testHelperRuleBeatsAppRule() {
        var rules = AppMixerRules(mutedApps: [], bypassedApps: [], perHelperRules: true)
        rules.set(.muted, forKey: "com.anthropic.claudefordesktop")
        rules.set(.bypassed, forKey: "com.anthropic.claudefordesktop.helper")
        let routing = AppMixerPolicy.routing(processes: all, rules: rules, overrides: [:])
        XCTAssertEqual(routing.muted, [100])
        XCTAssertEqual(routing.bypassed, [101])
    }

    func testProcessOverrideBeatsRules() {
        var rules = AppMixerRules.none
        rules.set(.muted, forKey: "com.apple.Music")
        let routing = AppMixerPolicy.routing(processes: all, rules: rules,
                                             overrides: [200: .normal, 300: .muted])
        XCTAssertEqual(routing.muted, [300])
        XCTAssertEqual(AppMixerPolicy.resolve(music, rules: rules, overrides: [200: .normal]).source, nil)
    }

    func testBypassRuleRoutesPastTheEQ() {
        var rules = AppMixerRules.none
        rules.set(.bypassed, forKey: "com.apple.Music")
        XCTAssertEqual(AppMixerPolicy.routing(processes: all, rules: rules, overrides: [:]).bypassed, [200])
    }

    func testOverrideIsOnlyStoredWhenItDiffersFromTheRule() {
        var rules = AppMixerRules.none
        rules.set(.muted, forKey: "com.apple.Music")
        XCTAssertNil(AppMixerPolicy.override(setting: .muted, on: music, rules: rules))
        XCTAssertEqual(AppMixerPolicy.override(setting: .normal, on: music, rules: rules), .normal)
        XCTAssertEqual(AppMixerPolicy.override(setting: .muted, on: afplay, rules: rules), .muted)
    }

    func testSettingARuleReplacesTheOtherRoute() {
        var rules = AppMixerRules.none
        rules.set(.muted, forKey: "x")
        rules.set(.bypassed, forKey: "x")
        XCTAssertEqual(rules.mutedApps, [])
        XCTAssertEqual(rules.bypassedApps, ["x"])
        rules.set(.normal, forKey: "x")
        XCTAssertTrue(rules.isEmpty)
    }

    // MARK: - Targets

    func testTargetParsing() {
        XCTAssertEqual(AppMixerTarget("4242"), .process(4242))
        XCTAssertEqual(AppMixerTarget(" com.apple.Music "), .bundleID("com.apple.Music"))
        XCTAssertNil(AppMixerTarget(""))
        XCTAssertNil(AppMixerTarget("0"))
    }

    // MARK: - Persistence

    func testOlderStateDecodesWithEmptyMixer() throws {
        let legacy = try JSONEncoder().encode(iQualizeState.defaultState)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        object.removeValue(forKey: "mutedApps")
        object.removeValue(forKey: "bypassedApps")
        object.removeValue(forKey: "appMixerPerHelperRules")
        let data = try JSONSerialization.data(withJSONObject: object)
        let state = try JSONDecoder().decode(iQualizeState.self, from: data)
        XCTAssertEqual(state.mutedApps, [])
        XCTAssertEqual(state.bypassedApps, [])
        XCTAssertFalse(state.appMixerPerHelperRules)
    }

    func testMixerRulesPersist() throws {
        var state = iQualizeState.defaultState
        state.mutedApps = ["com.anthropic.claudefordesktop"]
        state.bypassedApps = ["com.apple.logic10"]
        state.appMixerPerHelperRules = true
        let decoded = try JSONDecoder().decode(iQualizeState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(decoded.mutedApps, state.mutedApps)
        XCTAssertEqual(decoded.bypassedApps, state.bypassedApps)
        XCTAssertTrue(decoded.appMixerPerHelperRules)
    }

    // MARK: - Menu grouping and diagnostics

    func testGroupsCollectAHelperUnderItsApp() {
        let groups = AppMixerGroup.make(from: all)
        XCTAssertEqual(groups.map(\.name), ["Claude", "Music", "afplay"])
        XCTAssertEqual(groups[0].pids, [100, 101])
        XCTAssertTrue(groups[0].hasHelpers)
        XCTAssertEqual(groups[0].ruleKey, "com.anthropic.claudefordesktop")
        XCTAssertNil(groups[2].ruleKey)
    }

    func testDiagnosticsDescribeRouting() {
        XCTAssertEqual(RuntimeDiagnosticsPresentation.formatRouting(.empty), "No processes muted or bypassed")
        XCTAssertEqual(RuntimeDiagnosticsPresentation.formatRouting(CaptureProcessRouting(muted: [9, 3], bypassed: [4])),
                       "Muted: PID 3, 9; Without EQ: PID 4")
    }
}
