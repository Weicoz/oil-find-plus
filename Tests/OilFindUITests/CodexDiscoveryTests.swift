import Foundation
import Darwin
import XCTest
@testable import OilFindApp

final class CodexDiscoveryTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("oilfind-codex-discovery-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func line(_ value: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: value)
        data.append(10)
        return data
    }

    private func rolloutHeader(_ id: String, project: String = "/demo", subagent: Bool = false) throws -> Data {
        var payload: [String: Any] = ["id": id, "cwd": project]
        if subagent { payload["source"] = ["subagent": true] }
        return try line(["type": "session_meta", "payload": payload])
    }

    private func userMessage(_ text: String) throws -> Data {
        try line(["type": "response_item", "payload": ["type": "message", "role": "user",
            "content": [["type": "input_text", "text": text]]]])
    }

    func testKnownHistoryRolloutIsSkippedBeforeOpeningItsHeader() throws {
        let root = try temporaryDirectory(), home = root.appendingPathComponent("home")
        let codex = home.appendingPathComponent(".codex"), sessions = codex.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased(), rollout = sessions.appendingPathComponent("rollout-" + id + ".jsonl")
        try (rolloutHeader(id) + userMessage("legacy rollout body must stay unused")).write(to: rollout)

        let state = try AITopicSQL(codex.appendingPathComponent("state_5.sqlite"))
        try state.run("CREATE TABLE threads(id TEXT PRIMARY KEY,title TEXT,name TEXT,cwd TEXT,updated_at REAL,rollout_path TEXT,archived INTEGER,thread_source TEXT,source TEXT,first_user_message TEXT)")
        let thread = try state.prepare("INSERT INTO threads VALUES(?,?,?,?,?,?,?,?,?,?)")
        thread.bind([id, "metadata title", "", "/demo", "1", rollout.path, "0", "user", "user", ""])
        _ = try thread.next()

        let history = try AITopicSQL(codex.appendingPathComponent("thread_history_1.sqlite"))
        try history.run("CREATE TABLE thread_items(thread_id TEXT,item_id TEXT,item_type TEXT,item_json TEXT,rollout_ordinal INTEGER,updated_at_ordinal INTEGER,PRIMARY KEY(thread_id,item_id))")
        let historyObject = try JSONSerialization.data(withJSONObject: ["type": "agentMessage", "text": "canonical history body"])
        let item = try history.prepare("INSERT INTO thread_items VALUES(?,?,?,?,?,?)")
        item.bind([id, "message-1", "agentMessage", String(decoding: historyObject, as: UTF8.self), "1", "1"])
        _ = try item.next()

        let index = try AITopicIndex(url: root.appendingPathComponent("index.sqlite"))
        let importer = AITopicIndexer(index: index, locations: .init(home: home, codex: codex))
        try importer.refresh(providers: [.codex])

        XCTAssertEqual(try index.search("canonical history body").topics.count, 1)
        XCTAssertTrue(try index.search("legacy rollout body").topics.isEmpty)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.canonicalHistoryPathsSkipped, 1)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.headerBytesRead, 0)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.headersParsed, 0)

        try importer.refresh(providers: [.codex])
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.canonicalHistoryPathsSkipped, 1)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.headerBytesRead, 0)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.headersParsed, 0)
    }

    func testLegacyDiscoveryReusesHeadersAndKeepsMoveRewriteAndDeleteBehavior() throws {
        let root = try temporaryDirectory(), home = root.appendingPathComponent("home")
        let codex = home.appendingPathComponent(".codex"), sessions = codex.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased(), subagentID = UUID().uuidString.lowercased()
        let file = sessions.appendingPathComponent("legacy.jsonl")
        let subagent = sessions.appendingPathComponent("delegated.jsonl")
        let initialText = "legacy body original unique marker " + String(repeating: "padding ", count: 6_000)
        try (rolloutHeader(id) + userMessage(initialText)).write(to: file)
        try (rolloutHeader(subagentID, subagent: true) + userMessage("subagent body must stay excluded")).write(to: subagent)

        let index = try AITopicIndex(url: root.appendingPathComponent("index.sqlite"))
        let importer = AITopicIndexer(index: index, locations: .init(home: home, codex: codex))
        try importer.refresh(providers: [.codex])
        XCTAssertEqual(try index.search("original unique marker").topics.map(\.id), [id])
        XCTAssertTrue(try index.search("subagent body").topics.isEmpty)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.headersParsed, 2)
        XCTAssertLessThanOrEqual(importer.lastCodexDiscoveryMetrics.headerBytesRead, 2 * 4096)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.codexHistorySortDateLookups, 2)

        try importer.refresh(providers: [.codex])
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.cachedHeadersReused, 2)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.headerBytesRead, 0)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.headersParsed, 0)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.codexHistorySortDateLookups, 2)

        let replacement = "legacy body rewritten unique marker with the same session header " + String(repeating: "longer ", count: 7_000)
        try (rolloutHeader(id) + userMessage(replacement)).write(to: file)
        try importer.refresh(providers: [.codex])
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.headersParsed, 1)
        XCTAssertTrue(try index.search("original unique marker").topics.isEmpty)
        XCTAssertEqual(try index.search("rewritten unique marker").topics.map(\.id), [id])

        let archive = codex.appendingPathComponent("archived_sessions")
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let archived = archive.appendingPathComponent(file.lastPathComponent)
        try FileManager.default.moveItem(at: file, to: archived)
        try importer.refresh(providers: [.codex])
        XCTAssertTrue(try index.search("rewritten unique marker").topics.isEmpty)
        XCTAssertEqual(try index.topic("codex:" + id)?.archived, true)

        try FileManager.default.moveItem(at: archived, to: file)
        try importer.refresh(providers: [.codex])
        XCTAssertEqual(try index.search("rewritten unique marker").topics.map(\.id), [id])
        XCTAssertEqual(try index.topic("codex:" + id)?.archived, false)

        try FileManager.default.removeItem(at: subagent)
        try FileManager.default.removeItem(at: file)
        try importer.refresh(providers: [.codex])
        XCTAssertTrue(try index.search("rewritten unique marker").topics.isEmpty)
        XCTAssertNil(try index.topic("codex:" + id))
    }

    func testCodexMetadataReuseSkipsOnlyUnchangedAuthoritativeRows() throws {
        let root = try temporaryDirectory(), home = root.appendingPathComponent("home")
        let codex = home.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        let stateURL = codex.appendingPathComponent("state_1.sqlite")
        let state = try AITopicSQL(stateURL)
        try state.run("PRAGMA journal_mode=WAL")
        try state.run("CREATE TABLE threads(id TEXT PRIMARY KEY,title TEXT,name TEXT,cwd TEXT,updated_at REAL,rollout_path TEXT,archived INTEGER,thread_source TEXT,source TEXT,first_user_message TEXT)")
        let rowCount = 64
        for row in 0..<rowCount {
            let id = String(format: "thread-%04d", row)
            let title = row == rowCount - 1 ? "" : "Metadata title \(row)"
            let excerpt = row == rowCount - 2 ? "" : "Prompt excerpt \(row)"
            try state.run("INSERT INTO threads VALUES('\(id)','\(title)','','/demo',\(row + 1),'',0,'user','user','\(excerpt)')")
        }

        let index = try AITopicIndex(url: root.appendingPathComponent("index.sqlite"))
        let importer = AITopicIndexer(index: index, locations: .init(home: home, codex: codex))
        try importer.refreshMetadata(providers: [.codex])
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.codexMetadataRowsRead, rowCount)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.codexMetadataRowsReused, 0)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.codexMetadataRowsUpserted, rowCount)

        // Unchanged database and WAL: the stat gate answers from the cache without opening the source.
        try importer.refreshMetadata(providers: [.codex])
        XCTAssertTrue(importer.lastCodexDiscoveryMetrics.codexMetadataSourceSkipped)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.codexMetadataRowsRead, 0)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.codexMetadataRowsReused, rowCount)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.codexMetadataRowsUpserted, 0)
        XCTAssertEqual(try index.search("", providers: [.codex], limit: Int.max).topics.count, rowCount)

        // A live WAL update changes one authoritative row without requiring index work for its peers.
        try state.run("UPDATE threads SET title='Updated metadata title', first_user_message='Updated prompt excerpt', archived=1 WHERE id='thread-0000'")
        try importer.refreshMetadata(providers: [.codex])
        XCTAssertFalse(importer.lastCodexDiscoveryMetrics.codexMetadataSourceSkipped)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.codexMetadataRowsRead, rowCount)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.codexMetadataRowsReused, rowCount - 3)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.codexMetadataRowsUpserted, 3)
        let updated = try XCTUnwrap(index.topic("codex:thread-0000"))
        XCTAssertEqual(updated.title, "Updated metadata title")
        XCTAssertEqual(updated.excerpt, "Updated prompt excerpt")
        XCTAssertTrue(updated.archived)
    }

    private func openFileDescriptors(matching substring: String) throws -> Set<String> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-Fn", "-p", String(getpid())]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return [] }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        var currentFD = ""
        var result = Set<String>()
        for raw in lines {
            if raw.hasPrefix("f") {
                currentFD = String(raw.dropFirst())
            } else if raw.hasPrefix("n") {
                let path = String(raw.dropFirst())
                if path.contains(substring) {
                    result.insert("\(currentFD):\(path)")
                }
            }
        }
        return result
    }

    private func openFDModes(matching substring: String) throws -> [(fd: String, mode: String, path: String)] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-Fna", "-p", String(getpid())]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return [] }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        var currentFD = "", currentMode = ""
        var result: [(String, String, String)] = []
        for raw in lines {
            if raw.hasPrefix("f") {
                currentFD = String(raw.dropFirst()); currentMode = ""
            } else if raw.hasPrefix("a") {
                currentMode = String(raw.dropFirst())
            } else if raw.hasPrefix("n") {
                let path = String(raw.dropFirst())
                if path.contains(substring) {
                    result.append((currentFD, currentMode, path))
                }
            }
        }
        return result
    }

    private final class ExternalSQLiteHost {
        private let process = Process()
        private let input = Pipe()
        private let output = Pipe()

        init(scripts: [String]) throws {
            let py = """
            import sqlite3, sys
            conns = {}
            sys.stdout.write("READY\\n")
            sys.stdout.flush()
            for line in sys.stdin:
                line = line.strip()
                if line == "QUIT":
                    break
                name, sql = line.split("\\t", 1)
                if name not in conns:
                    conns[name] = sqlite3.connect(name)
                conns[name].executescript(sql)
                conns[name].commit()
                sys.stdout.write("OK\\n")
                sys.stdout.flush()
            for c in conns.values():
                c.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall()
                c.close()
            """
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-c", py]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            _ = readLine()
            for script in scripts { try send(script) }
        }

        private func readLine() -> String {
            var data = Data()
            while let byte = try? output.fileHandleForReading.read(upToCount: 1), let b = byte.first {
                if b == 10 { break }
                data.append(b)
            }
            return String(decoding: data, as: UTF8.self)
        }

        func send(_ command: String) throws {
            input.fileHandleForWriting.write(Data((command + "\n").utf8))
            let reply = readLine()
            guard reply == "OK" else { throw NSError(domain: "ExternalSQLiteHost", code: 1, userInfo: [NSLocalizedDescriptionKey: reply]) }
        }

        func execute(db: URL, sql: String) throws {
            try send(db.path + "\t" + sql)
        }

        func stop() {
            guard process.isRunning else { return }
            try? input.fileHandleForWriting.write(contentsOf: Data("QUIT\n".utf8))
            process.waitUntilExit()
        }

        deinit { stop() }
    }

    func testExternalReadOnlyModesAvoidWritableShmAndHandleClosedAndOrphanWAL() throws {
        let root = try temporaryDirectory()
        let dbURL = root.appendingPathComponent("host #1?%.sqlite")
        let host = try ExternalSQLiteHost(scripts: [])
        defer { host.stop() }
        try host.execute(db: dbURL, sql: "PRAGMA journal_mode=WAL; CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT); INSERT INTO t VALUES(1, 'live-wal');")

        do {
            let reader = try AITopicSQL(dbURL, externalReadOnly: true)
            let stmt = try reader.prepare("SELECT v FROM t")
            XCTAssertTrue(try stmt.next())
            XCTAssertEqual(stmt.text(0), "live-wal")
            let open = try openFDModes(matching: dbURL.path).filter { $0.fd != "txt" }
            XCTAssertFalse(open.isEmpty)
            XCTAssertTrue(open.allSatisfy { $0.mode == "r" }, "Expected all external reader FDs to be read-only, got: \(open)")
        }
        XCTAssertTrue(try openFileDescriptors(matching: dbURL.path).isEmpty, "External FDs must be released immediately after close")

        // External host exits cleanly after WAL checkpoint: remove empty sidecars if SQLite left them behind.
        host.stop()
        let shmURL = URL(fileURLWithPath: dbURL.path + "-shm")
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        let walBytes = (try? FileManager.default.attributesOfItem(atPath: walURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        XCTAssertEqual(walBytes, 0, "Expected checkpointed WAL to be empty after clean host stop")
        try? FileManager.default.removeItem(at: walURL)
        try? FileManager.default.removeItem(at: shmURL)
        do {
            let reader = try AITopicSQL(dbURL, externalReadOnly: true)
            let stmt = try reader.prepare("SELECT v FROM t")
            XCTAssertTrue(try stmt.next())
            XCTAssertEqual(stmt.text(0), "live-wal")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: shmURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: walURL.path))
        XCTAssertTrue(try openFileDescriptors(matching: dbURL.path).isEmpty)

        // Non-empty WAL with missing SHM: refuse to create -shm in external directory.
        let orphanURL = root.appendingPathComponent("orphan.sqlite")
        let orphanHost = try ExternalSQLiteHost(scripts: [])
        defer { orphanHost.stop() }
        try orphanHost.execute(db: orphanURL, sql: "PRAGMA journal_mode=WAL; CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT); INSERT INTO t VALUES(1, 'base'); PRAGMA wal_checkpoint(TRUNCATE); INSERT INTO t VALUES(2, 'wal-only');")
        let copyURL = root.appendingPathComponent("copy.sqlite")
        try FileManager.default.copyItem(at: orphanURL, to: copyURL)
        try FileManager.default.copyItem(atPath: orphanURL.path + "-wal", toPath: copyURL.path + "-wal")
        orphanHost.stop()
        XCTAssertThrowsError(try AITopicSQL(copyURL, externalReadOnly: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: copyURL.path + "-shm"))
    }

    func testRemovingExternalProjectionDatabasePreservesIndexedHistoryWithoutFallbackOrError() throws {
        let root = try temporaryDirectory(), home = root.appendingPathComponent("home")
        let codex = home.appendingPathComponent(".codex"), sessions = codex.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased(), rollout = sessions.appendingPathComponent("rollout-" + id + ".jsonl")
        try (rolloutHeader(id) + userMessage("legacy rollout body must stay unused")).write(to: rollout)

        let stateURL = codex.appendingPathComponent("state_5.sqlite")
        let state = try AITopicSQL(stateURL)
        try state.run("CREATE TABLE threads(id TEXT PRIMARY KEY,title TEXT,name TEXT,cwd TEXT,updated_at REAL,rollout_path TEXT,archived INTEGER,thread_source TEXT,source TEXT,first_user_message TEXT)")
        let thread = try state.prepare("INSERT INTO threads VALUES(?,?,?,?,?,?,?,?,?,?)")
        thread.bind([id, "metadata title", "", "/demo", "1", rollout.path, "0", "user", "user", ""])
        _ = try thread.next()

        let historyURL = codex.appendingPathComponent("thread_history_1.sqlite")
        do {
            let history = try AITopicSQL(historyURL)
            try history.run("CREATE TABLE thread_items(thread_id TEXT,item_id TEXT,item_type TEXT,item_json TEXT,rollout_ordinal INTEGER,updated_at_ordinal INTEGER,PRIMARY KEY(thread_id,item_id))")
            let historyObject = try JSONSerialization.data(withJSONObject: ["type": "agentMessage", "text": "preserved history body"])
            let item = try history.prepare("INSERT INTO thread_items VALUES(?,?,?,?,?,?)")
            item.bind([id, "message-1", "agentMessage", String(decoding: historyObject, as: UTF8.self), "1", "1"])
            _ = try item.next()
        }

        let index = try AITopicIndex(url: root.appendingPathComponent("index.sqlite"))
        let importer = AITopicIndexer(index: index, locations: .init(home: home, codex: codex))
        try importer.refresh(providers: [.codex])
        XCTAssertEqual(try index.search("preserved history body").topics.count, 1)
        XCTAssertTrue(try index.search("legacy rollout body").topics.isEmpty)

        // User deletes thread_history_1.sqlite* to reclaim disk space.
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: historyURL.path + suffix)
        }
        try importer.refresh(providers: [.codex])
        XCTAssertEqual(try index.search("preserved history body").topics.count, 1)
        XCTAssertTrue(try index.search("legacy rollout body").topics.isEmpty)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.canonicalHistoryPathsSkipped, 1)
        XCTAssertEqual(importer.lastCodexDiscoveryMetrics.headerBytesRead, 0)

        // The session continues after the projection is gone: JSONL becomes the source and replaces the stale copy.
        try (rolloutHeader(id) + userMessage("legacy rollout body must stay unused") + userMessage("continued rollout body")).write(to: rollout)
        try state.run("UPDATE threads SET updated_at=2 WHERE id='\(id)'")
        try importer.refresh(providers: [.codex])
        XCTAssertEqual(try index.search("continued rollout body").topics.count, 1)
        // The replacement is a full read: the earlier part of the rollout is searchable too.
        XCTAssertEqual(try index.search("legacy rollout body").topics.count, 1)
        XCTAssertTrue(try index.search("preserved history body").topics.isEmpty)
        XCTAssertNotNil(try index.topic("codex:" + id))
    }

    func testHistoryTakeoverThenRemovalKeepsBodyWhenRolloutIsUnchanged() throws {
        let root = try temporaryDirectory(), home = root.appendingPathComponent("home")
        let codex = home.appendingPathComponent(".codex"), sessions = codex.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased(), rollout = sessions.appendingPathComponent("rollout-" + id + ".jsonl")
        try (rolloutHeader(id) + userMessage("early rollout body")).write(to: rollout)
        let state = try AITopicSQL(codex.appendingPathComponent("state_5.sqlite"))
        try state.run("CREATE TABLE threads(id TEXT PRIMARY KEY,title TEXT,name TEXT,cwd TEXT,updated_at REAL,rollout_path TEXT,archived INTEGER,thread_source TEXT,source TEXT,first_user_message TEXT)")
        try state.run("INSERT INTO threads VALUES('\(id)','title','','/demo',1,'\(rollout.path)',0,'user','user','')")
        let index = try AITopicIndex(url: root.appendingPathComponent("index.sqlite"))
        let importer = AITopicIndexer(index: index, locations: .init(home: home, codex: codex))
        // 1. Imported from JSONL: a file cursor at the end of the rollout.
        try importer.refresh(providers: [.codex])
        XCTAssertEqual(try index.search("early rollout body").topics.count, 1)

        // 2. Codex starts projecting history; it takes over the body.
        let historyURL = codex.appendingPathComponent("thread_history_1.sqlite")
        do {
            let history = try AITopicSQL(historyURL)
            try history.run("CREATE TABLE thread_items(thread_id TEXT,item_id TEXT,item_type TEXT,item_json TEXT,rollout_ordinal INTEGER,updated_at_ordinal INTEGER,PRIMARY KEY(thread_id,item_id))")
            let json = String(decoding: try JSONSerialization.data(withJSONObject: ["type": "agentMessage", "text": "projected history body"]), as: UTF8.self)
            let item = try history.prepare("INSERT INTO thread_items VALUES(?,?,?,?,?,?)")
            item.bind([id, "m1", "agentMessage", json, "1", "1"])
            _ = try item.next()
        }
        try state.run("UPDATE threads SET updated_at=2 WHERE id='\(id)'")
        try importer.refresh(providers: [.codex])
        XCTAssertEqual(try index.search("projected history body").topics.count, 1)

        // 3. The projection is deleted and the topic changes (rename) while the rollout stays the same:
        // the body must come back from the whole rollout, never vanish.
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: historyURL.path + suffix) }
        try state.run("UPDATE threads SET updated_at=3, title='renamed' WHERE id='\(id)'")
        try importer.refresh(providers: [.codex])
        XCTAssertEqual(try index.search("early rollout body").topics.count, 1)
    }

    func testRecreatedOrUnusableProjectionDatabaseKeepsEarlierHistoryBody() throws {
        let root = try temporaryDirectory(), home = root.appendingPathComponent("home")
        let codex = home.appendingPathComponent(".codex"), sessions = codex.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased(), rollout = sessions.appendingPathComponent("rollout-" + id + ".jsonl")
        try (rolloutHeader(id) + userMessage("legacy rollout body must stay unused")).write(to: rollout)
        let state = try AITopicSQL(codex.appendingPathComponent("state_5.sqlite"))
        try state.run("CREATE TABLE threads(id TEXT PRIMARY KEY,title TEXT,name TEXT,cwd TEXT,updated_at REAL,rollout_path TEXT,archived INTEGER,thread_source TEXT,source TEXT,first_user_message TEXT)")
        let thread = try state.prepare("INSERT INTO threads VALUES(?,?,?,?,?,?,?,?,?,?)")
        thread.bind([id, "metadata title", "", "/demo", "1", rollout.path, "0", "user", "user", ""])
        _ = try thread.next()
        let historyURL = codex.appendingPathComponent("thread_history_1.sqlite")
        let schema = "CREATE TABLE thread_items(thread_id TEXT,item_id TEXT,item_type TEXT,item_json TEXT,rollout_ordinal INTEGER,updated_at_ordinal INTEGER,PRIMARY KEY(thread_id,item_id))"
        do {
            let history = try AITopicSQL(historyURL)
            try history.run(schema)
            let body = try JSONSerialization.data(withJSONObject: ["type": "agentMessage", "text": "earlier history body"])
            let item = try history.prepare("INSERT INTO thread_items VALUES(?,?,?,?,?,?)")
            item.bind([id, "message-1", "agentMessage", String(decoding: body, as: UTF8.self), "1", "1"])
            _ = try item.next()
        }
        let index = try AITopicIndex(url: root.appendingPathComponent("index.sqlite"))
        let importer = AITopicIndexer(index: index, locations: .init(home: home, codex: codex))
        try importer.refresh(providers: [.codex])
        XCTAssertEqual(try index.search("earlier history body").topics.count, 1)

        func replaceHistory(_ setup: (AITopicSQL) throws -> Void) throws {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: historyURL.path + suffix) }
            try setup(try AITopicSQL(historyURL))
        }
        // Codex recreates the projection (new inode) before it has re-projected this session.
        try replaceHistory { try $0.run(schema) }
        try importer.refresh(providers: [.codex])
        XCTAssertEqual(try index.search("earlier history body").topics.count, 1)
        XCTAssertTrue(try index.search("legacy rollout body").topics.isEmpty)
        // A file without the expected table cannot vouch for anything either.
        try replaceHistory { try $0.run("CREATE TABLE unrelated(x)") }
        try importer.refresh(providers: [.codex])
        XCTAssertEqual(try index.search("earlier history body").topics.count, 1)
        XCTAssertTrue(try index.search("legacy rollout body").topics.isEmpty)
    }

    func testFailedHistoryPassDoesNotResumeWithStaleMetadata() throws {
        let root = try temporaryDirectory(), home = root.appendingPathComponent("home")
        let codex = home.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        let state = try AITopicSQL(codex.appendingPathComponent("state_5.sqlite"))
        try state.run("CREATE TABLE threads(id TEXT PRIMARY KEY,title TEXT,name TEXT,cwd TEXT,updated_at REAL,rollout_path TEXT,archived INTEGER,thread_source TEXT,source TEXT,first_user_message TEXT)")
        try state.run("INSERT INTO threads VALUES('alpha','alpha title','','/demo',1,'',0,'user','user','')")
        let schema = "CREATE TABLE thread_items(thread_id TEXT,item_id TEXT,item_type TEXT,item_json TEXT,rollout_ordinal INTEGER,updated_at_ordinal INTEGER,PRIMARY KEY(thread_id,item_id))"
        func row(_ thread: String, _ text: String) throws -> String {
            let json = String(decoding: try JSONSerialization.data(withJSONObject: ["type": "agentMessage", "text": text]), as: UTF8.self)
            return "INSERT INTO thread_items VALUES('\(thread)','m-\(thread)','agentMessage','\(json)',1,1);"
        }
        // A history DB left by a crashed host: committed rows only in a WAL that has no -shm beside it.
        let orphan = root.appendingPathComponent("orphan.sqlite"), historyURL = codex.appendingPathComponent("thread_history_1.sqlite")
        let host = try ExternalSQLiteHost(scripts: [])
        try host.execute(db: orphan, sql: "PRAGMA journal_mode=WAL; \(schema); PRAGMA wal_checkpoint(TRUNCATE); \(try row("alpha", "alpha body"))")
        try FileManager.default.copyItem(at: orphan, to: historyURL)
        try FileManager.default.copyItem(atPath: orphan.path + "-wal", toPath: historyURL.path + "-wal")
        host.stop()

        let index = try AITopicIndex(url: root.appendingPathComponent("index.sqlite"))
        let importer = AITopicIndexer(index: index, locations: .init(home: home, codex: codex))
        XCTAssertThrowsError(try importer.refresh(providers: [.codex]))

        // The host comes back with a healthy projection and a session the failed pass never saw.
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: historyURL.path + suffix) }
        let history = try AITopicSQL(historyURL)
        try history.run(schema + ";" + (try row("alpha", "alpha body")) + (try row("bravo", "bravo body")))
        try state.run("INSERT INTO threads VALUES('bravo','bravo title','','/demo',2,'',0,'user','user','')")
        try importer.refresh(providers: [.codex])
        XCTAssertEqual(try index.search("bravo body").topics.count, 1)
        XCTAssertEqual(try index.search("alpha body").topics.count, 1)
    }

    func testRemovingWorkBuddyDatabasePreservesIndexedTopicsWithoutError() throws {
        let root = try temporaryDirectory(), home = root.appendingPathComponent("home")
        let workbuddy = home.appendingPathComponent(".workbuddy")
        let snapshot = workbuddy.appendingPathComponent("storage/skeleton/account-snapshot.json")
        try FileManager.default.createDirectory(at: snapshot.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["primary": ["version": 1, "uid": "owner", "nickname": "Test", "type": "private", "savedAt": Date().timeIntervalSince1970 * 1000]]).write(to: snapshot)
        let dbURL = workbuddy.appendingPathComponent("workbuddy.db")
        do {
            let db = try AITopicSQL(dbURL)
            try db.run("CREATE TABLE sessions(id TEXT PRIMARY KEY,cwd TEXT,user_id TEXT,title TEXT,custom_title TEXT,status TEXT,created_at INTEGER,updated_at INTEGER,last_activity_at INTEGER,deleted_at INTEGER,transport TEXT,session_settings TEXT)")
            try db.run("INSERT INTO sessions VALUES('wb-1','/demo','owner','WB title','WB custom','completed',1000,2000,3000,NULL,'local','')")
        }
        let index = try AITopicIndex(url: root.appendingPathComponent("index.sqlite"))
        let importer = AITopicIndexer(index: index, locations: .init(home: home))
        try importer.refresh(providers: [.workbuddy])
        XCTAssertEqual(try index.search("WB custom").topics.count, 1)

        try FileManager.default.removeItem(at: dbURL)
        try importer.refresh(providers: [.workbuddy])
        XCTAssertEqual(try index.search("WB custom").topics.count, 1)
    }

    func testManagerHoldsNoExternalSQLiteHandlesAfterSyncAndDetectsWALUpdates() throws {
        let root = try temporaryDirectory(), home = root.appendingPathComponent("home")
        let locations = AITopicLocations(home: home)
        try FileManager.default.createDirectory(at: locations.codex, withIntermediateDirectories: true)
        let snapshot = locations.workbuddy.appendingPathComponent("storage/skeleton/account-snapshot.json")
        try FileManager.default.createDirectory(at: snapshot.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["primary": ["version": 1, "uid": "owner", "nickname": "Test", "type": "private", "savedAt": Date().timeIntervalSince1970 * 1000]]).write(to: snapshot)

        let stateURL = locations.codex.appendingPathComponent("state_5.sqlite")
        let wbURL = locations.workbuddy.appendingPathComponent("workbuddy.db")
        let host = try ExternalSQLiteHost(scripts: [])
        defer { host.stop() }
        try host.execute(db: stateURL, sql: "PRAGMA journal_mode=WAL; CREATE TABLE threads(id TEXT PRIMARY KEY,title TEXT,updated_at INTEGER,archived INTEGER); INSERT INTO threads VALUES('codex-live','codex topic',1,0);")
        try host.execute(db: wbURL, sql: "PRAGMA journal_mode=WAL; CREATE TABLE sessions(id TEXT PRIMARY KEY,cwd TEXT,user_id TEXT,title TEXT,custom_title TEXT,status TEXT,created_at INTEGER,updated_at INTEGER,last_activity_at INTEGER,deleted_at INTEGER,transport TEXT,session_settings TEXT); INSERT INTO sessions VALUES('wb-live','/demo','owner','wb topic','', 'completed',1000,2000,3000,NULL,'local','');")

        let suite = "oilfind-ext-fd-" + UUID().uuidString
        let defaults = UserDefaults(testSuite: suite)!
        defer { defaults.removeTestSuite(suite) }
        let manager = AITopicManager(defaults: defaults, url: root.appendingPathComponent("index/index.sqlite"), locations: locations, detectProviders: { [.codex, .workbuddy] })
        manager.backgroundDebounce = 1.0
        manager.start(); defer { manager.stop() }

        func eventually(timeout: Double = 6, _ body: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while !body() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            return body()
        }

        XCTAssertTrue(eventually { manager.count == 2 && !manager.indexing && !manager.failed })
        let afterInitialSync = try openFileDescriptors(matching: home.path)
        XCTAssertTrue(afterInitialSync.isEmpty, "Manager must not hold persistent external FDs after sync: \(afterInitialSync)")

        try host.execute(db: stateURL, sql: "UPDATE threads SET archived=1 WHERE id='codex-live';")
        try host.execute(db: wbURL, sql: "UPDATE sessions SET status='archived' WHERE id='wb-live';")
        XCTAssertTrue(eventually { manager.count == 0 && !manager.indexing && !manager.failed })
        let afterUpdateSync = try openFileDescriptors(matching: home.path)
        XCTAssertTrue(afterUpdateSync.isEmpty, "Manager must release external FDs after WAL update sync: \(afterUpdateSync)")
    }
}
