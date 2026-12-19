import AppKit
import Foundation

/// Which surface an AI topic opens in.
enum AITopicOpenTarget: String, CaseIterable {
    case orca, app
    static let defaultsKey = "aiTopicsOpenTarget"
    var labelKey: String { self == .orca ? "topicsOpenOrcaPreferred" : "topicsOpenAlwaysApp" }
}

/// Bridges AI topics to running Orca terminals.
///
/// Orca owns the terminals, so its CLI is the only stable interface: `terminal list` reports every
/// terminal with its worktree, title and agent, and `terminal switch` shows one in the Orca window.
/// Switching does not bring the application forward, so the caller raises it afterwards.
/// Orca Bot chats have no terminal and never appear in the list.
enum AITopicOrca {
    struct Terminal: Equatable {
        let handle: String
        let title: String
        let worktreePath: String
        let agent: String
        /// Milliseconds since 1970 of the last output; 0 when unknown.
        let lastOutput: Double
    }

    static let defaultHostBundleIdentifier = "com.stablyai.orca"
    /// `orca terminal list` answers in about 0.3 seconds; anything slower means Orca is stuck.
    static let commandTimeout: TimeInterval = 1.5
    private static let cacheLifetime: TimeInterval = 3

    // MARK: - Discovery

    static func executable(environment: [String: String] = ProcessInfo.processInfo.environment,
                           home: String = NSHomeDirectory(), fileManager: FileManager = .default) -> String? {
        if let override = environment["OILFIND_ORCA_BIN"], !override.isEmpty,
           fileManager.isExecutableFile(atPath: override) { return override }
        for path in ["/Applications/Orca.app/Contents/Resources/bin/orca", "\(home)/.local/bin/orca",
                     "/opt/homebrew/bin/orca", "/usr/local/bin/orca"]
        where fileManager.isExecutableFile(atPath: path) { return path }
        return nil
    }

    static func parse(_ data: Data) -> [Terminal] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let entries = result["terminals"] as? [[String: Any]] else { return [] }
        return entries.compactMap { entry in
            guard let handle = entry["handle"] as? String, !handle.isEmpty,
                  entry["connected"] as? Bool ?? true else { return nil }
            return Terminal(handle: handle, title: entry["title"] as? String ?? "",
                            worktreePath: entry["worktreePath"] as? String ?? "",
                            agent: entry["agentIdentity"] as? String ?? "",
                            lastOutput: (entry["lastOutputAt"] as? NSNumber)?.doubleValue ?? 0)
        }
    }

    // MARK: - Matching

    /// Matches a topic to a live terminal. Orca's ids are not the agent's session ids, so the match
    /// needs the same agent, the same project directory and the same title. When several terminals
    /// qualify, the one with the newest output wins; a wrong jump is worse than no jump.
    static func terminal(for topic: AITopic, in terminals: [Terminal]) -> String? {
        let project = canonical(topic.project)
        let title = normalized(topic.title)
        guard !project.isEmpty, title.count >= 3 else { return nil }
        let provider = topic.provider.rawValue
        return terminals
            .filter { $0.agent == provider && canonical($0.worktreePath) == project && normalized($0.title) == title }
            .max { $0.lastOutput < $1.lastOutput }?.handle
    }

    private static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func canonical(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let standard = (trimmed as NSString).expandingTildeInPath as NSString
        let resolved = standard.standardizingPath
        return resolved.count > 1 && resolved.hasSuffix("/") ? String(resolved.dropLast()) : resolved
    }

    // MARK: - Cache

    private static let lock = NSLock()
    private static var cached: (terminals: [Terminal], at: Date)?
    private static var refreshing = false
    /// A forced refresh that arrived mid-run; the running one may have started before the caller's change.
    private static var rerunRequested = false

    /// Returns cached terminals without spawning a process, so menus can ask for free.
    static func cachedTerminals(now: Date = Date()) -> [Terminal] {
        cachedTerminalsIfFresh(now: now) ?? []
    }

    private static func cachedTerminalsIfFresh(now: Date = Date()) -> [Terminal]? {
        lock.lock(); defer { lock.unlock() }
        guard let cached, now.timeIntervalSince(cached.at) < cacheLifetime else { return nil }
        return cached.terminals
    }

    /// Last known terminals for display, including a stale snapshot; kicks a background refresh when stale.
    /// Stale rows only affect ordering and the Orca capsule; opening a stale terminal fails visibly.
    static func displayTerminals(now: Date = Date()) -> [Terminal] {
        lock.lock()
        let snapshot = cached
        let stale = snapshot.map { now.timeIntervalSince($0.at) >= cacheLifetime } ?? true
        lock.unlock()
        if stale { refresh() }
        return snapshot?.terminals ?? []
    }

    /// Terminals for list-style results. Waits for at most one CLI call and refreshes the shared cache.
    static func liveTerminals(timeout: TimeInterval = commandTimeout) -> [Terminal] {
        if let fresh = cachedTerminalsIfFresh() { return fresh }
        guard let terminals = list(timeout: timeout) else { return cachedTerminalsIfFresh() ?? [] }
        lock.lock(); cached = (terminals, Date()); lock.unlock()
        return terminals
    }

    static func cachedTerminal(for topic: AITopic, now: Date = Date()) -> String? {
        let terminals = cachedTerminals(now: now)
        return terminals.isEmpty ? nil : terminal(for: topic, in: terminals)
    }

    /// Refreshes the cache off the main thread; repeated calls inside the lifetime are no-ops.
    static func refresh(force: Bool = false) {
        lock.lock()
        let fresh = cached.map { Date().timeIntervalSince($0.at) < cacheLifetime } ?? false
        if refreshing { rerunRequested = rerunRequested || force; lock.unlock(); return }
        if fresh && !force { lock.unlock(); return }
        refreshing = true
        lock.unlock()
        DispatchQueue.global(qos: .utility).async {
            while true {
                let terminals = list()
                lock.lock()
                if let terminals { cached = (terminals, Date()) }
                if rerunRequested { rerunRequested = false; lock.unlock(); continue }
                refreshing = false
                lock.unlock()
                return
            }
        }
    }

    // MARK: - Actions

    /// Whether the Orca app runs. The CLI is a Node process (~0.3 s); without a running app it has
    /// nothing to list, so the default binary is never spawned then. Overrides (tests) skip the check.
    static func hostRunning(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        let identifier = environment["OILFIND_ORCA_HOST_BUNDLE"].flatMap { $0.isEmpty ? nil : $0 } ?? defaultHostBundleIdentifier
        return !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty
    }

    /// Runs `orca terminal list --json`; empty when the Orca app is closed, nil when the CLI is missing, stuck or unhappy.
    static func list(binary: String? = nil, timeout: TimeInterval = commandTimeout,
                     environment: [String: String] = ProcessInfo.processInfo.environment) -> [Terminal]? {
        let overridden = binary != nil || !(environment["OILFIND_ORCA_BIN"] ?? "").isEmpty
        // A closed Orca has no terminals: an empty list (not nil) clears the cache, so stale capsules disappear.
        guard overridden || hostRunning(environment: environment) else { return [] }
        guard let binary = binary ?? executable(environment: environment),
              let output = run(binary, ["terminal", "list", "--json"], timeout: timeout), output.status == 0 else { return nil }
        return parse(output.data)
    }

    /// Switches to the terminal that runs `topic`, if any.
    static func focus(_ topic: AITopic, binary: String? = nil, timeout: TimeInterval = commandTimeout) -> Bool {
        // Pass the caller's binary through unchanged: resolving the default here would bypass list()'s running check.
        guard let terminals = list(binary: binary, timeout: timeout),
              let handle = terminal(for: topic, in: terminals) else { return false }
        return focus(handle: handle, binary: binary, timeout: timeout)
    }

    @discardableResult
    static func focus(handle: String, binary: String? = nil, timeout: TimeInterval = commandTimeout) -> Bool {
        guard let binary = binary ?? executable() else { return false }
        return run(binary, ["terminal", "switch", "--terminal", handle, "--json"], timeout: timeout)?.status == 0
    }

    /// Brings the Orca window forward; switching a terminal does not raise the application.
    @discardableResult
    static func raiseHost(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        let identifier = environment["OILFIND_ORCA_HOST_BUNDLE"].flatMap { $0.isEmpty ? nil : $0 } ?? defaultHostBundleIdentifier
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first {
            return running.activate(from: .current, options: [.activateAllWindows])
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in }
        return true
    }

    // MARK: - Process

    private final class Output { var data = Data() }

    static func run(_ binary: String, _ arguments: [String], timeout: TimeInterval,
                    environment inherited: [String: String]? = nil) -> (data: Data, status: Int32)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        // ORCA_ENVIRONMENT and ORCA_PAIRING_CODE steer the CLI to a remote runtime and ORCA_TERMINAL_HANDLE
        // impersonates a caller terminal, so none of them may leak into the child.
        var environment = inherited ?? ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("ORCA_") { environment.removeValue(forKey: key) }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        do { try process.run() } catch { return nil }
        // Read to EOF before waiting, otherwise a full pipe deadlocks the child.
        let box = Output(), done = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "com.oiloil.find.orca.output")
        queue.async { box.data = pipe.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        guard done.wait(timeout: .now() + timeout) == .success else { process.terminate(); return nil }
        process.waitUntilExit()
        var data = Data()
        queue.sync { data = box.data }
        return (data, process.terminationStatus)
    }
}
