import AppKit
import XCTest
@testable import OilFindApp

final class AITopicOrcaTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("oilfind-orca-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func script(_ body: String, in root: URL) throws -> String {
        let url = root.appendingPathComponent("orca-" + UUID().uuidString)
        try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }
    private func topic(_ provider: AITopicProvider, project: String, title: String) -> AITopic {
        AITopic(id: UUID().uuidString, provider: provider, title: title, project: project)
    }
    private let payload = """
    {"ok":true,"result":{"terminals":[
      {"handle":"term_old","worktreePath":"/Users/dev/project-a","title":"Fix login bug","agentIdentity":"claude","lastOutputAt":1000,"connected":true,"verdict":"live"},
      {"handle":"term_new","worktreePath":"/Users/dev/project-a/","title":"  fix LOGIN bug ","agentIdentity":"claude","lastOutputAt":5000,"connected":true},
      {"handle":"term_codex","worktreePath":"/Users/dev/project-a","title":"Fix login bug","agentIdentity":"codex","lastOutputAt":9000},
      {"handle":"term_other","worktreePath":"/Users/dev/project-b","title":"Fix login bug","agentIdentity":"claude","lastOutputAt":9500},
      {"handle":"term_short","worktreePath":"/Users/dev/project-a","title":"ab","agentIdentity":"claude","lastOutputAt":1},
      {"handle":"term_down","worktreePath":"/Users/dev/project-a","title":"Fix login bug","agentIdentity":"claude","lastOutputAt":99999,"connected":false},
      {"handle":"term_plain","worktreePath":"/Users/dev/project-a","title":"shell"}
    ],"totalCount":7,"truncated":false}}
    """
    private func terminals() -> [AITopicOrca.Terminal] { AITopicOrca.parse(Data(payload.utf8)) }

    func testParseReadsTerminalsAndSkipsDisconnectedOnes() {
        let list = terminals()
        XCTAssertEqual(list.map(\.handle), ["term_old", "term_new", "term_codex", "term_other", "term_short", "term_plain"])
        XCTAssertEqual(list[0].worktreePath, "/Users/dev/project-a")
        XCTAssertEqual(list[0].agent, "claude")
        XCTAssertEqual(list[0].lastOutput, 1000)
        XCTAssertEqual(list[5].agent, "")
        XCTAssertEqual(list[5].lastOutput, 0)
    }
    func testParseRejectsUnusablePayloads() {
        XCTAssertTrue(AITopicOrca.parse(Data("not json".utf8)).isEmpty)
        XCTAssertTrue(AITopicOrca.parse(Data(#"{"result":{"terminals":[{"title":"x"}]}}"#.utf8)).isEmpty)
        XCTAssertTrue(AITopicOrca.parse(Data(#"{"ok":true}"#.utf8)).isEmpty)
    }
    func testMatchNeedsAgentDirectoryAndTitleAndPrefersNewestOutput() {
        let match = topic(.claude, project: "/Users/dev/project-a", title: "Fix login bug")
        XCTAssertEqual(AITopicOrca.terminal(for: match, in: terminals()), "term_new")
        // Only the older terminal remains: it matches on its own.
        XCTAssertEqual(AITopicOrca.terminal(for: match, in: terminals().filter { $0.handle != "term_new" }), "term_old")
        // Another agent in the same directory and title is a different conversation.
        XCTAssertEqual(AITopicOrca.terminal(for: topic(.codex, project: "/Users/dev/project-a", title: "Fix login bug"), in: terminals()), "term_codex")
        XCTAssertNil(AITopicOrca.terminal(for: topic(.dsh, project: "/Users/dev/project-a", title: "Fix login bug"), in: terminals()))
    }
    func testMismatchedDirectoryTitleOrShortTitleNeverMatches() {
        XCTAssertNil(AITopicOrca.terminal(for: topic(.claude, project: "/Users/dev/elsewhere", title: "Fix login bug"), in: terminals()))
        XCTAssertNil(AITopicOrca.terminal(for: topic(.claude, project: "/Users/dev/project-a", title: "Fix login"), in: terminals()))
        XCTAssertNil(AITopicOrca.terminal(for: topic(.claude, project: "", title: "Fix login bug"), in: terminals()))
        XCTAssertNil(AITopicOrca.terminal(for: topic(.claude, project: "/Users/dev/project-a", title: "ab"), in: terminals()))
        XCTAssertNil(AITopicOrca.terminal(for: topic(.claude, project: "/Users/dev/project-a", title: ""), in: terminals()))
    }
    func testExecutablePrefersOverrideThenTheStandardInstallPaths() throws {
        let root = try directory(), fake = try script("exit 0", in: root)
        XCTAssertEqual(AITopicOrca.executable(environment: ["OILFIND_ORCA_BIN": fake], home: root.path), fake)
        let local = root.appendingPathComponent(".local/bin/orca")
        try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: local)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: local.path)
        // A broken override falls through to the next candidate; with a fixed app path this is either that path or ~/.local/bin.
        let fallback = AITopicOrca.executable(environment: ["OILFIND_ORCA_BIN": root.appendingPathComponent("absent").path], home: root.path)
        let appPath = "/Applications/Orca.app/Contents/Resources/bin/orca"
        XCTAssertEqual(fallback, FileManager.default.isExecutableFile(atPath: appPath) ? appPath : local.path)
        XCTAssertEqual(AITopicOrca.executable(environment: ["OILFIND_ORCA_BIN": ""], home: root.path), fallback)
        // The override wins over everything else.
        XCTAssertEqual(AITopicOrca.executable(environment: ["OILFIND_ORCA_BIN": fake], home: root.path), fake)
    }
    func testFocusSwitchesToTheMatchedTerminalOnly() throws {
        let root = try directory(), record = root.appendingPathComponent("switched"), list = root.appendingPathComponent("list.json")
        try Data(payload.utf8).write(to: list)
        let body = "if [ \"$1 $2\" = \"terminal list\" ]; then cat '" + list.path + "'; exit 0; fi; "
            + "if [ \"$1 $2 $3\" = \"terminal switch --terminal\" ]; then echo \"$4\" >> '" + record.path + "'; exit 0; fi; exit 2"
        let fake = try script(body, in: root)
        XCTAssertEqual(AITopicOrca.list(binary: fake, timeout: 5)?.count, 6)
        XCTAssertTrue(AITopicOrca.focus(topic(.claude, project: "/Users/dev/project-a", title: "Fix login bug"), binary: fake, timeout: 5))
        XCTAssertEqual(try String(contentsOf: record, encoding: .utf8), "term_new\n")
        XCTAssertFalse(AITopicOrca.focus(topic(.codex, project: "/Users/dev/elsewhere", title: "Fix login bug"), binary: fake, timeout: 5))
        XCTAssertEqual(try String(contentsOf: record, encoding: .utf8), "term_new\n")
    }
    func testFailuresAndTimeoutsReportNothing() throws {
        let root = try directory()
        let failing = try script("exit 1", in: root)
        XCTAssertNil(AITopicOrca.list(binary: failing, timeout: 5))
        XCTAssertFalse(AITopicOrca.focus(handle: "term_x", binary: failing, timeout: 5))
        let slow = try script("sleep 5", in: root)
        let started = Date()
        XCTAssertNil(AITopicOrca.run(slow, [], timeout: 0.3))
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }
    func testChildEnvironmentDropsAllOrcaVariables() throws {
        let root = try directory()
        let fake = try script("echo \"$ORCA_ENVIRONMENT|$ORCA_PAIRING_CODE|$ORCA_TERMINAL_HANDLE|$KEPT\"", in: root)
        let output = AITopicOrca.run(fake, [], timeout: 5, environment: [
            "ORCA_ENVIRONMENT": "remote", "ORCA_PAIRING_CODE": "abc", "ORCA_TERMINAL_HANDLE": "term_x", "KEPT": "yes"])
        XCTAssertEqual(output.map { String(decoding: $0.data, as: UTF8.self) }, "|||yes\n")
    }
    func testCachedTerminalIgnoresStaleSnapshots() {
        let stale = topic(.claude, project: "/Users/dev/project-a", title: "Fix login bug")
        let later = Date().addingTimeInterval(3600)
        XCTAssertTrue(AITopicOrca.cachedTerminals(now: later).isEmpty)
        XCTAssertNil(AITopicOrca.cachedTerminal(for: stale, now: later))
    }
    func testOpenTargetPreferenceDefaultsToOrcaAndPersists() throws {
        let suite = "oilfind-orca-target-" + UUID().uuidString
        let defaults = UserDefaults(testSuite: suite)!
        defer { defaults.removeTestSuite(suite) }
        func make() throws -> AITopicManager {
            AITopicManager(defaults: defaults, url: try directory().appendingPathComponent("index.sqlite"), detectProviders: { [] })
        }
        let manager = try make()
        XCTAssertEqual(manager.openTarget, .orca)
        manager.openTarget = .app
        XCTAssertEqual(defaults.string(forKey: AITopicOpenTarget.defaultsKey), "app")
        XCTAssertEqual(try make().openTarget, .app)
    }
    func testLegacyHerdrPreferenceMigratesToOrcaAndPersists() throws {
        let suite = "oilfind-orca-legacy-" + UUID().uuidString
        let defaults = UserDefaults(testSuite: suite)!
        defer { defaults.removeTestSuite(suite) }
        defaults.set("herdr", forKey: AITopicOpenTarget.defaultsKey)
        let manager = AITopicManager(defaults: defaults, url: try directory().appendingPathComponent("index.sqlite"), detectProviders: { [] })
        XCTAssertEqual(manager.openTarget, .orca)
        XCTAssertEqual(defaults.string(forKey: AITopicOpenTarget.defaultsKey), "orca")
    }
    func testClosedOrcaListsNothingWithoutSpawningTheCLI() {
        // Empty (not nil), so the shared cache drops terminals of an Orca that has since quit.
        XCTAssertEqual(AITopicOrca.list(environment: ["OILFIND_ORCA_HOST_BUNDLE": "invalid.oilfind.absent"])?.count, 0)
    }
    func testHostBundleOverrideIsAccepted() {
        // raiseHost only reaches NSWorkspace; an unknown bundle must fail without side effects.
        XCTAssertFalse(AITopicOrca.raiseHost(environment: ["OILFIND_ORCA_HOST_BUNDLE": "invalid.oilfind.absent"]))
    }
    /// 实机只读联调：本机装有 Orca 时只调 `terminal list`，不切换终端。
    func testRealOrcaBinaryListsTerminalsWhenInstalled() throws {
        guard let binary = AITopicOrca.executable() else { throw XCTSkip("本机未安装 Orca") }
        guard let terminals = AITopicOrca.list(binary: binary, timeout: 5) else { throw XCTSkip("Orca 未运行，terminal list 不可用") }
        for terminal in terminals { XCTAssertTrue(terminal.handle.hasPrefix("term_")) }
    }

    /// 真实跳转只在显式给出终端句柄时运行：按该终端的标题与目录构造话题，走匹配、切换与拉起 Orca 的完整路径。
    func testLiveSwitchToRequestedTerminal() throws {
        guard let handle = ProcessInfo.processInfo.environment["OILFIND_ORCA_LIVE_SWITCH"], !handle.isEmpty else {
            throw XCTSkip("需用 OILFIND_ORCA_LIVE_SWITCH 指定 Orca 终端句柄")
        }
        let terminals = try XCTUnwrap(AITopicOrca.list(timeout: 5))
        let target = try XCTUnwrap(terminals.first { $0.handle == handle })
        let provider = try XCTUnwrap(AITopicProvider(rawValue: target.agent))
        let topic = AITopic(id: UUID().uuidString, provider: provider, title: target.title, project: target.worktreePath)
        XCTAssertEqual(AITopicOrca.terminal(for: topic, in: terminals), handle)
        XCTAssertTrue(AITopicOrca.focus(topic, timeout: 5))
        XCTAssertTrue(AITopicOrca.raiseHost())
    }
}
