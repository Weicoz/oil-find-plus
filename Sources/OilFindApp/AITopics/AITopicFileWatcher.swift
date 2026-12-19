import Foundation
import Darwin

/// Stat-only monitor for external SQLite databases and their WAL files.
/// Avoids O_EVTONLY file descriptors so deleted external databases can be reclaimed immediately by APFS.
final class AITopicFileWatcher {
    struct FileSignature: Equatable {
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let changedSeconds: Int64
        let changedNanoseconds: Int64
    }

    private var paths: [String]
    private let pathsProvider: (() -> [String])?
    private let queue: DispatchQueue
    private let handler: () -> Void
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var interval: TimeInterval
    private var lastSignatures: [String: FileSignature] = [:]
    private var stopped = false

    init(paths: [String], queue: DispatchQueue, interval: TimeInterval = 15, handler: @escaping () -> Void) {
        self.paths = paths; self.pathsProvider = nil; self.queue = queue; self.interval = max(0.25, interval); self.handler = handler
        lastSignatures = Self.snapshot(paths: paths)
        startTimer()
    }
    init(pathsProvider: @escaping () -> [String], queue: DispatchQueue, interval: TimeInterval = 15, handler: @escaping () -> Void) {
        self.paths = []; self.pathsProvider = pathsProvider; self.queue = queue; self.interval = max(0.25, interval); self.handler = handler
        let initial = pathsProvider()
        self.paths = initial
        lastSignatures = Self.snapshot(paths: initial)
        startTimer()
    }
    func rescan(paths updated: [String]? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        if let updated {
            paths = updated
        } else if let pathsProvider {
            paths = pathsProvider()
        }
        lastSignatures = Self.snapshot(paths: paths)
    }
    func setInterval(_ updated: TimeInterval) {
        let clamped = max(0.25, updated)
        lock.lock()
        guard !stopped, abs(interval - clamped) > 0.01 else { lock.unlock(); return }
        interval = clamped
        timer?.cancel(); timer = nil
        lock.unlock()
        startTimer()
    }
    func checkNow() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        let currentPaths = pathsProvider?() ?? paths
        let current = Self.snapshot(paths: currentPaths)
        let changed = current != lastSignatures
        paths = currentPaths
        lastSignatures = current
        lock.unlock()
        if changed { handler() }
    }
    private func startTimer() {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        let nanos = UInt64(interval * 1_000_000_000)
        let leewayNanos = UInt64(min(interval * 0.25, 5.0) * 1_000_000_000)
        source.schedule(deadline: .now() + .nanoseconds(Int(nanos)),
                        repeating: .nanoseconds(Int(nanos)),
                        leeway: .nanoseconds(Int(leewayNanos)))
        source.setEventHandler { [weak self] in self?.checkNow() }
        timer = source
        source.resume()
    }
    private static func snapshot(paths: [String]) -> [String: FileSignature] {
        var result: [String: FileSignature] = [:]
        for path in paths {
            var status = stat()
            if path.withCString({ stat($0, &status) }) == 0 {
                result[path] = FileSignature(
                    device: UInt64(status.st_dev),
                    inode: UInt64(status.st_ino),
                    size: Int64(status.st_size),
                    modifiedSeconds: Int64(status.st_mtimespec.tv_sec),
                    modifiedNanoseconds: Int64(status.st_mtimespec.tv_nsec),
                    changedSeconds: Int64(status.st_ctimespec.tv_sec),
                    changedNanoseconds: Int64(status.st_ctimespec.tv_nsec)
                )
            }
        }
        return result
    }
    func stop() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        timer?.cancel()
        timer = nil
        lastSignatures.removeAll()
    }
    deinit { stop() }
}
