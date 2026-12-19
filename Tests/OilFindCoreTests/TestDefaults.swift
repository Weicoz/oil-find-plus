import Foundation
import XCTest

extension UserDefaults {
    /// 测试 suite 落在临时目录。普通 suite 名即使调用 removePersistentDomain，cfprefsd 也会在进程退出后
    /// 往 ~/Library/Preferences 回写 42 字节的空 plist（实测删掉后仍会再出现），绝对路径的 suite 则写进临时目录。
    static func testSuitePath(_ name: String) -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("oilfind-test-defaults", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(name).path
    }
    convenience init?(testSuite name: String) { self.init(suiteName: Self.testSuitePath(name)) }
    func removeTestSuite(_ name: String) {
        let path = Self.testSuitePath(name)
        removePersistentDomain(forName: path)
        try? FileManager.default.removeItem(atPath: path + ".plist")
    }
}

/// 拦住这一类问题：测试不得直接用 UserDefaults(suiteName:) 或 removePersistentDomain(forName:)，
/// 统一走 UserDefaults(testSuite:) 与 removeTestSuite(_:)。
final class CoreTestDefaultsHygieneTests: XCTestCase {
    func testSuitesLiveInTemporaryDirectory() throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "TestDefaults.swift" }
        let offenders = try files.filter { file in
            let source = try String(contentsOf: file, encoding: .utf8)
            return source.contains("UserDefaults(suiteName") || source.contains("removePersistentDomain(forName")
        }
        XCTAssertEqual(offenders.map(\.lastPathComponent), [], "改用 UserDefaults(testSuite:) 与 removeTestSuite(_:)")
    }
}
