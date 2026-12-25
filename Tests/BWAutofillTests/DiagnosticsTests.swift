import Foundation
import Testing
@testable import BWAutofill

@Suite("오류 기록 정리")
struct LogSanitizeTests {
    @Test("비밀번호 · 토큰 · 이메일은 남기지 않음")
    func removesSecrets() {
        let token = "q1W2e3R4t5Y6u7I8o9P0a1S2d3F4g5H6j7K8l9Z0x1C2v3B4n5M6=="
        let text = "user me@example.com pw hunter2 key \(token) failed"
        let result = Log.sanitize(text, removing: ["hunter2"])
        #expect(result == "user <email> pw <removed> key <token> failed")
    }

    @Test("원인 파악에 필요한 네트워크 오류 문구는 유지하고 한 줄로 만듦")
    func keepsNetworkErrors() {
        let result = Log.sanitize("request failed,\nreason: getaddrinfo ENOTFOUND api.bitwarden.com")
        #expect(result == "request failed, reason: getaddrinfo ENOTFOUND api.bitwarden.com")
    }

    @Test("긴 출력은 300자로 자름")
    func truncates() {
        #expect(Log.sanitize(String(repeating: "ab ", count: 500)).count == 300)
    }
}

@MainActor
@Suite("자동 잠금")
struct AutoLockMonitorTests {
    private func makeMonitor() -> (AutoLockMonitor, NotificationCenter, UserDefaults, () -> Int) {
        final class Counter { var value = 0 }
        let counter = Counter()
        let center = NotificationCenter()
        let defaults = UserDefaults(suiteName: "bwautofill-tests-\(UUID().uuidString)")!
        let monitor = AutoLockMonitor(defaults: defaults, workspaceCenter: center, screenLockCenter: center) {
            counter.value += 1
        }
        return (monitor, center, defaults, { counter.value })
    }

    @Test("기본값은 켜짐, 화면 잠금과 잠자기 때 실행")
    func locksByDefault() {
        let (monitor, center, _, count) = makeMonitor()
        #expect(monitor.isEnabled)

        center.post(name: AutoLockMonitor.screenLocked, object: nil)
        #expect(count() == 1)
        center.post(name: AutoLockMonitor.willSleep, object: nil)
        #expect(count() == 2)
    }

    @Test("끄면 실행하지 않고, 설정은 유지됨")
    func disabled() {
        let (monitor, center, defaults, count) = makeMonitor()
        monitor.isEnabled = false

        center.post(name: AutoLockMonitor.screenLocked, object: nil)

        #expect(count() == 0)
        #expect(!AutoLockMonitor(defaults: defaults, workspaceCenter: center, screenLockCenter: center) {}.isEnabled)
    }
}

@Suite("앱 교체 스크립트")
struct ReplaceAppTests {
    private let script = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("scripts/replace_app.sh").path

    private func makeApp(_ url: URL, version: String) throws {
        let dir = url.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try version.write(to: dir.appendingPathComponent("BWAutofill"), atomically: true, encoding: .utf8)
    }

    private func version(_ url: URL) -> String? {
        try? String(contentsOf: url.appendingPathComponent("Contents/MacOS/BWAutofill"), encoding: .utf8)
    }

    private func run(_ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func withTempDir(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("replace app \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }

    @Test("교체 후 이전 앱을 하나 보관")
    func replacesAndKeepsPrevious() throws {
        try withTempDir { dir in
            let target = dir.appendingPathComponent("BW Autofill.app")
            let new = dir.appendingPathComponent("dist/BW Autofill.app")
            try makeApp(target, version: "old")
            for v in ["new1", "new2"] {
                try? FileManager.default.removeItem(at: new)
                try makeApp(new, version: v)
                #expect(try run([new.path, target.path]) == 0)
                #expect(version(target) == v)
            }
            #expect(version(dir.appendingPathComponent(".BW Autofill.previous")) == "new1")
        }
    }

    @Test("설치된 앱이 없어도 설치")
    func freshInstall() throws {
        try withTempDir { dir in
            let new = dir.appendingPathComponent("dist/BW Autofill.app")
            let target = dir.appendingPathComponent("Applications/BW Autofill.app")
            try makeApp(new, version: "new")
            #expect(try run([new.path, target.path]) == 0)
            #expect(version(target) == "new")
        }
    }

    // 버그: 기존 앱을 먼저 지우므로 복사에 실패하면 앱이 사라짐
    @Test("새 앱을 복사할 수 없으면 기존 앱을 그대로 둠")
    func keepsOldAppOnFailure() throws {
        try withTempDir { dir in
            let target = dir.appendingPathComponent("BW Autofill.app")
            let broken = dir.appendingPathComponent("dist/BW Autofill.app")
            try makeApp(target, version: "old")
            try makeApp(broken, version: "new")
            let binary = broken.appendingPathComponent("Contents/MacOS/BWAutofill").path
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: binary)

            #expect(try run([broken.path, target.path]) != 0)
            #expect(version(target) == "old")
        }
    }
}
