import Foundation
import Testing
@testable import BWAutofill

// MARK: - 테스트 더블

final class FakeServe: ServeHandle {
    var isRunning = true
    private(set) var terminateCount = 0

    func terminate() {
        terminateCount += 1
        isRunning = false
    }
}

final class FakeBackend: BitwardenBackend {
    /// 첫 번째 CLI 인자(서브커맨드) → 결과
    var cliResults: [String: CLIResult] = [:]
    /// URL path → GET 응답. 포트에서 서버(우리 serve 또는 고아 serve)가 떠 있을 때만 응답
    var getResponses: [String: Data] = [:]
    var launchError: Error?
    /// CLI 결과를 돌려주기 전에 실행할 훅 (서브커맨드별 경쟁 상황 재현용)
    var onCLI: ((String) async -> Void)?

    /// 이전 실행이 남긴 고아 bw serve 가 포트를 점유 중인지
    var orphanServeRunning = false
    /// terminateOrphanServe 가 고아 프로세스를 종료할 수 있는지
    var canTerminateOrphan = true
    /// 기동 직후 바로 죽는 serve (포트 충돌 시 bw serve 동작)
    var launchedServeDiesImmediately = false
    /// launchServe 직후 실행할 훅 (경쟁 상황 재현용)
    var onLaunch: (() -> Void)?

    var onOrphanTermination: (() async -> Void)?
    /// POST 성공 여부 (false = 오프라인 등으로 동기화 실패)
    var postSucceeds = true
    /// POST 응답 전에 실행할 훅
    var onPost: (() async -> Void)?

    private(set) var cliCalls: [(arguments: [String], environment: [String: String])] = []
    private(set) var launches: [(arguments: [String], environment: [String: String], serve: FakeServe)] = []
    private(set) var postPaths: [String] = []
    private(set) var orphanTerminationPorts: [Int] = []

    func runCLI(executable: String, arguments: [String], environment: [String: String]) async -> CLIResult {
        cliCalls.append((arguments, environment))
        await onCLI?(arguments.first ?? "")
        return cliResults[arguments.first ?? ""] ?? CLIResult(stdout: nil, stderr: nil, exitCode: 1)
    }

    func launchServe(executable: String, arguments: [String], environment: [String: String]) throws -> ServeHandle {
        if let launchError { throw launchError }
        let serve = FakeServe()
        if launchedServeDiesImmediately { serve.isRunning = false }
        launches.append((arguments, environment, serve))
        onLaunch?()
        return serve
    }

    func terminateOrphanServe(port: Int) async -> Bool {
        orphanTerminationPorts.append(port)
        await onOrphanTermination?()
        guard orphanServeRunning, canTerminateOrphan else { return false }
        orphanServeRunning = false
        return true
    }

    func httpGet(_ url: URL) async -> Data? {
        let anyServerListening = orphanServeRunning || launches.contains { $0.serve.isRunning }
        return anyServerListening ? getResponses[url.path] : nil
    }

    func httpPost(_ url: URL) async -> Data? {
        postPaths.append(url.path)
        await onPost?()
        return postSucceeds ? Data() : nil
    }
}

final class FakeTokenStore: SessionTokenStore {
    var token: String?

    func save(_ token: String) -> Bool {
        self.token = token
        return true
    }

    func load() -> String? { token }

    func delete() -> Bool {
        token = nil
        return true
    }
}

/// load 가 키체인 확인 창처럼 응답을 기다리는 저장소
final class PromptingTokenStore: SessionTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<String?, Never>] = []
    private var _loadCount = 0
    var loadCount: Int { lock.withLock { _loadCount } }

    func save(_ token: String) async -> Bool { true }
    func delete() async -> Bool { true }
    func load() async -> String? {
        await withCheckedContinuation { continuation in
            lock.withLock {
                _loadCount += 1
                waiters.append(continuation)
            }
        }
    }

    /// 확인 창에 응답
    func answer(_ token: String?) {
        let pending = lock.withLock { () -> [CheckedContinuation<String?, Never>] in
            defer { waiters = [] }
            return waiters
        }
        pending.forEach { $0.resume(returning: token) }
    }
}

/// 조건이 참이 될 때까지 최대 2초 대기
func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return false
}

// MARK: - 응답 픽스처

enum Fixture {
    static func cliStatus(_ status: String) -> CLIResult {
        CLIResult(stdout: #"{"serverUrl":null,"status":"\#(status)"}"#, stderr: "", exitCode: 0)
    }

    static func serveStatus(_ status: String) -> Data {
        Data(#"{"success":true,"data":{"object":"template","template":{"status":"\#(status)"}}}"#.utf8)
    }

    static func items(_ items: [[String: Any]]) -> Data {
        let body: [String: Any] = ["success": true, "data": ["object": "list", "data": items]]
        return try! JSONSerialization.data(withJSONObject: body)
    }

    static func login(_ id: String, name: String, username: String? = nil, uri: String? = nil) -> [String: Any] {
        var login: [String: Any] = ["password": "pw-\(id)"]
        if let username { login["username"] = username }
        if let uri { login["uris"] = [["uri": uri]] }
        return ["id": id, "type": 1, "name": name, "login": login]
    }

    static func secureNote(_ id: String, name: String) -> [String: Any] {
        ["id": id, "type": 2, "name": name]
    }
}

private func makeAPI(
    backend: FakeBackend = FakeBackend(),
    store: FakeTokenStore = FakeTokenStore()
) -> BitwardenAPI {
    BitwardenAPI(port: 18087, backend: backend, tokenStore: store, serveStartTimeout: 0.5)
}

// MARK: - CLI 실행

@Suite("CLI 실행")
struct SystemBackendTests {
    private let env = ["PATH": "/usr/bin:/bin"]

    // 버그: bw 가 응답하지 않으면 영원히 대기 → 잠금 해제 흐름이 끝나지 않아 단축키도 무시됨
    @Test("제한 시간을 넘긴 프로세스는 종료하고 timedOut 반환", .timeLimit(.minutes(1)))
    func timesOut() async {
        let started = Date()
        let result = await SystemBitwardenBackend(cliTimeout: 0.3)
            .runCLI(executable: "/bin/sleep", arguments: ["20"], environment: env)

        #expect(result.timedOut)
        #expect(Date().timeIntervalSince(started) < 10)
    }

    @Test("SIGTERM 을 무시하는 프로세스도 종료", .timeLimit(.minutes(1)))
    func killsStubbornProcess() async {
        let started = Date()
        let result = await SystemBitwardenBackend(cliTimeout: 0.3)
            .runCLI(executable: "/bin/sh", arguments: ["-c", "trap '' TERM; while :; do :; done"], environment: env)

        #expect(result.timedOut)
        #expect(Date().timeIntervalSince(started) < 10)
    }

    @Test("파이프 버퍼(64KB)보다 큰 출력도 끝까지 읽음", .timeLimit(.minutes(1)))
    func largeOutput() async {
        let result = await SystemBitwardenBackend(cliTimeout: 10)
            .runCLI(executable: "/usr/bin/head", arguments: ["-c", "300000", "/dev/zero"], environment: env)

        #expect(result.exitCode == 0)
        #expect(!result.timedOut)
        #expect(result.stdout?.utf8.count == 300_000)
    }

    @Test("실행 파일이 없으면 exitCode -1")
    func missingExecutable() async {
        let result = await SystemBitwardenBackend()
            .runCLI(executable: "/nonexistent/bw", arguments: [], environment: env)
        #expect(result.exitCode == -1)
        #expect(result.stdout == nil)
    }
}

// MARK: - 상태 조회

@Suite("상태 조회")
struct StatusTests {
    @Test("serve 미실행 시 CLI status 결과를 파싱", arguments: [
        ("locked", VaultStatus.locked),
        ("unlocked", VaultStatus.unlocked),
        ("unauthenticated", VaultStatus.unauthenticated),
    ])
    func statusViaCLI(raw: String, expected: VaultStatus) async {
        let backend = FakeBackend()
        backend.cliResults["status"] = Fixture.cliStatus(raw)
        let api = makeAPI(backend: backend)

        #expect(await api.getStatus() == expected)
        #expect(backend.cliCalls.map(\.arguments) == [["status"]])
    }

    // 버그: 상태 조회 실패를 "로그인 필요"로 표시해, 로그인된 사용자에게 bw login 을 안내함
    @Test("CLI 실행 실패는 로그인 필요가 아니라 unknown")
    func statusViaCLIFailure() async {
        let api = makeAPI()
        #expect(await api.getStatus() == .unknown)
    }

    @Test("serve 가 /status 에 응답하지 않으면 unknown")
    func statusViaServeFailure() async {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        let api = makeAPI(backend: backend)
        #expect(await api.startServe(sessionToken: "tok"))

        backend.getResponses["/status"] = nil
        #expect(await api.getStatus() == .unknown)
    }

    @Test("serve 실행 중이면 /status 응답을 파싱하고 CLI는 호출하지 않음")
    func statusViaServe() async {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        let api = makeAPI(backend: backend)

        #expect(await api.startServe(sessionToken: "tok"))
        #expect(await api.getStatus() == .unlocked)
        #expect(backend.cliCalls.isEmpty)
    }
}

// MARK: - 잠금 해제 / 잠금

@Suite("잠금 해제와 잠금")
struct UnlockTests {
    @Test("성공 시 토큰을 trim 하여 반환하고 저장소에 저장")
    func unlockSuccess() async throws {
        let backend = FakeBackend()
        backend.cliResults["unlock"] = CLIResult(stdout: "session-token\n", stderr: "", exitCode: 0)
        let store = FakeTokenStore()
        let api = makeAPI(backend: backend, store: store)

        let result = await api.unlock(password: "master")

        #expect(try result.get() == "session-token")
        #expect(store.token == "session-token")
        let call = try #require(backend.cliCalls.first)
        #expect(call.arguments == ["unlock", "--passwordenv", "BW_PASSWORD", "--raw"])
        #expect(call.environment["BW_PASSWORD"] == "master")
    }

    @Test("비밀번호가 프로세스 인자에 노출되지 않음")
    func passwordNotInArguments() async {
        let backend = FakeBackend()
        backend.cliResults["unlock"] = CLIResult(stdout: "tok", stderr: "", exitCode: 0)
        let api = makeAPI(backend: backend)

        _ = await api.unlock(password: "s3cret")

        #expect(!backend.cliCalls.flatMap(\.arguments).contains { $0.contains("s3cret") })
    }

    // 버그 A: 실패 원인과 무관하게 "비밀번호가 올바르지 않습니다"만 표시됨
    @Test("CLI 실패 시 bw stderr 를 실패 원인으로 전달, 저장하지 않음")
    func unlockFailureCarriesStderr() async {
        let backend = FakeBackend()
        backend.cliResults["unlock"] = CLIResult(stdout: "", stderr: "Invalid master password.\n", exitCode: 1)
        let store = FakeTokenStore()
        let api = makeAPI(backend: backend, store: store)

        let result = await api.unlock(password: "wrong")

        #expect(result == .failure(.wrongPassword))
        #expect(store.token == nil)
    }

    // 버그: 오프라인에서 bw 의 영어 원문이 그대로 표시됨
    @Test("네트워크 오류는 offline 으로 구분", arguments: [
        "FetchError: request to https://api.bitwarden.com/sync failed, reason: getaddrinfo ENOTFOUND api.bitwarden.com",
        "TypeError: fetch failed",
        "connect ECONNREFUSED 127.0.0.1:443",
        "error sending request for url (https://api.bitwarden.com/)",
    ])
    func unlockOffline(stderr: String) async {
        let backend = FakeBackend()
        backend.cliResults["unlock"] = CLIResult(stdout: "", stderr: stderr, exitCode: 1)
        let api = makeAPI(backend: backend)

        #expect(await api.unlock(password: "master") == .failure(.offline))
    }

    @Test("시간 초과는 timedOut")
    func unlockTimedOut() async {
        let backend = FakeBackend()
        backend.cliResults["unlock"] = CLIResult(stdout: "", stderr: "", exitCode: 15, timedOut: true)
        let api = makeAPI(backend: backend)

        #expect(await api.unlock(password: "master") == .failure(.timedOut))
    }

    @Test("분류할 수 없는 오류는 bw 원문을 유지")
    func unlockUnknownErrorKeepsMessage() async {
        let backend = FakeBackend()
        backend.cliResults["unlock"] = CLIResult(stdout: "", stderr: "Something new\n", exitCode: 1)
        let api = makeAPI(backend: backend)

        #expect(await api.unlock(password: "master")
            == .failure(.cliFailed(exitCode: 1, message: "Something new")))
    }

    @Test("bw 실행 자체가 불가하면 launchFailed")
    func unlockLaunchFailure() async {
        let backend = FakeBackend()
        backend.cliResults["unlock"] = CLIResult(stdout: nil, stderr: nil, exitCode: -1)
        let api = makeAPI(backend: backend)

        #expect(await api.unlock(password: "master") == .failure(.launchFailed))
    }

    @Test("exit 0 이지만 출력이 비어 있으면 emptyToken")
    func unlockEmptyOutput() async {
        let backend = FakeBackend()
        backend.cliResults["unlock"] = CLIResult(stdout: "  \n", stderr: "", exitCode: 0)
        let api = makeAPI(backend: backend)

        #expect(await api.unlock(password: "master") == .failure(.emptyToken))
    }

    @Test("unlockAndServe 성공 시 serve 기동 + 토큰 저장")
    func unlockAndServeSuccess() async throws {
        let backend = FakeBackend()
        backend.cliResults["unlock"] = CLIResult(stdout: "tok\n", stderr: "", exitCode: 0)
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        let store = FakeTokenStore()
        let api = makeAPI(backend: backend, store: store)

        #expect(await api.unlockAndServe(password: "master") == nil)
        #expect(await api.isServing)
        #expect(store.token == "tok")
        #expect(backend.launches.first?.environment["BW_SESSION"] == "tok")
    }

    // 버그 C: serve 기동 실패를 무시하고 검색 패널을 띄워 "잠금 해제 필요" 무한 루프
    @Test("unlockAndServe: 잠금 해제는 됐지만 serve 가 안 뜨면 serveFailed, 토큰은 유지")
    func unlockAndServeServeFails() async {
        struct LaunchFailed: Error {}
        let backend = FakeBackend()
        backend.cliResults["unlock"] = CLIResult(stdout: "tok\n", stderr: "", exitCode: 0)
        backend.launchError = LaunchFailed()
        let store = FakeTokenStore()
        let api = makeAPI(backend: backend, store: store)

        #expect(await api.unlockAndServe(password: "master") == .serveFailed)
        #expect(await !api.isServing)
        #expect(store.token == "tok")
    }

    @Test("unlockAndServe: 잠금 해제 실패 시 serve 를 띄우지 않음")
    func unlockAndServeUnlockFails() async {
        let backend = FakeBackend()
        backend.cliResults["unlock"] = CLIResult(stdout: "", stderr: "Invalid master password.", exitCode: 1)
        let api = makeAPI(backend: backend)

        #expect(await api.unlockAndServe(password: "wrong") == .wrongPassword)
        #expect(backend.launches.isEmpty)
    }

    @Test("lock 은 serve 종료 → bw lock → 토큰 삭제")
    func lockStopsServeAndClearsToken() async throws {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        let store = FakeTokenStore()
        store.token = "tok"
        let api = makeAPI(backend: backend, store: store)
        #expect(await api.startServe(sessionToken: "tok"))

        await api.lock()

        let serve = try #require(backend.launches.first?.serve)
        #expect(serve.terminateCount == 1)
        #expect(await !api.isServing)
        #expect(backend.cliCalls.map(\.arguments) == [["lock"]])
        #expect(store.token == nil)
    }
}

// MARK: - bw serve

@Suite("bw serve 관리")
struct ServeTests {
    @Test("loopback 바인딩 + BW_SESSION 환경변수로 기동")
    func launchArguments() async throws {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        let api = makeAPI(backend: backend)

        #expect(await api.startServe(sessionToken: "tok"))
        #expect(await api.isServing)

        let launch = try #require(backend.launches.first)
        #expect(launch.arguments == ["serve", "--hostname", "127.0.0.1", "--port", "18087"])
        #expect(launch.environment["BW_SESSION"] == "tok")
    }

    @Test("/status 응답이 없으면 타임아웃 후 false + 프로세스 종료")
    func startTimeout() async throws {
        let backend = FakeBackend()
        let api = makeAPI(backend: backend)

        #expect(await !api.startServe(sessionToken: "tok"))
        #expect(await !api.isServing)
        let serve = try #require(backend.launches.first?.serve)
        #expect(serve.terminateCount == 1)
    }

    @Test("프로세스 실행 자체가 실패하면 false")
    func launchFailure() async {
        struct LaunchFailed: Error {}
        let backend = FakeBackend()
        backend.launchError = LaunchFailed()
        let api = makeAPI(backend: backend)

        #expect(await !api.startServe(sessionToken: "tok"))
        #expect(await !api.isServing)
    }

    @Test("재기동 시 이전 serve 를 먼저 종료")
    func restartTerminatesPrevious() async {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        let api = makeAPI(backend: backend)

        #expect(await api.startServe(sessionToken: "a"))
        #expect(await api.startServe(sessionToken: "b"))

        #expect(backend.launches.count == 2)
        #expect(backend.launches[0].serve.terminateCount == 1)
        #expect(backend.launches[1].serve.isRunning)
    }

    @Test("포트가 비어 있으면 고아 정리를 시도하지 않음")
    func noOrphanNoTermination() async {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        let api = makeAPI(backend: backend)

        #expect(await api.startServe(sessionToken: "tok"))
        #expect(backend.orphanTerminationPorts.isEmpty)
    }

    // 버그 D: 이전 실행이 남긴 고아 bw serve 가 포트를 점유 → 새 serve 는 bind 실패로 죽지만
    // 고아의 /status 응답 때문에 "준비됨"으로 오판 → isServing=false → "잠금 해제 필요" 무한 루프
    @Test("고아 serve 가 포트를 점유 중이면 먼저 종료한 뒤 기동")
    func orphanTerminatedBeforeLaunch() async throws {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("locked")
        backend.orphanServeRunning = true
        let api = makeAPI(backend: backend)

        #expect(await api.startServe(sessionToken: "tok"))
        #expect(backend.orphanTerminationPorts == [18087])
        #expect(backend.launches.count == 1)
        #expect(await api.isServing)
    }

    @Test("고아 serve 를 종료할 수 없으면 기동하지 않고 false")
    func orphanCannotBeTerminated() async {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("locked")
        backend.orphanServeRunning = true
        backend.canTerminateOrphan = false
        let api = makeAPI(backend: backend)

        #expect(await !api.startServe(sessionToken: "tok"))
        #expect(backend.launches.isEmpty)
    }

    @Test("우리 serve 가 죽었는데 다른 서버가 응답하면 준비됨으로 오판하지 않음")
    func deadServeWithForeignResponder() async {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        backend.launchedServeDiesImmediately = true
        backend.onLaunch = { [unowned backend] in backend.orphanServeRunning = true }
        let api = makeAPI(backend: backend)

        #expect(await !api.startServe(sessionToken: "tok"))
        #expect(await !api.isServing)
    }
}

// MARK: - 세션 복원

@Suite("저장된 토큰으로 세션 복원")
struct ResumeSessionTests {
    @Test("저장된 토큰이 없으면 noToken, serve 를 띄우지 않음")
    func noToken() async {
        let backend = FakeBackend()
        let api = makeAPI(backend: backend)

        #expect(await api.resumeSession() == .noToken)
        #expect(backend.launches.isEmpty)
    }

    @Test("유효한 토큰이면 serve 기동 후 unlocked")
    func validToken() async {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        let store = FakeTokenStore()
        store.token = "tok"
        let api = makeAPI(backend: backend, store: store)

        #expect(await api.resumeSession() == .unlocked)
        #expect(await api.isServing)
        #expect(backend.launches.first?.environment["BW_SESSION"] == "tok")
        #expect(store.token == "tok")
    }

    @Test("이미 serve 가 unlocked 상태면 재기동하지 않음")
    func alreadyServing() async {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        let store = FakeTokenStore()
        store.token = "tok"
        let api = makeAPI(backend: backend, store: store)
        #expect(await api.resumeSession() == .unlocked)

        #expect(await api.resumeSession() == .unlocked)
        #expect(backend.launches.count == 1)
    }

    // 버그 E-1: Keychain 에서는 지우지만 actor 메모리의 stale 토큰이 남아 이후 CLI 호출에 BW_SESSION 으로 전달됨
    @Test("stale 토큰이면 tokenExpired: 저장소·메모리 모두 비우고 serve 종료")
    func staleToken() async throws {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("locked")
        backend.cliResults["status"] = Fixture.cliStatus("locked")
        let store = FakeTokenStore()
        store.token = "stale"
        let api = makeAPI(backend: backend, store: store)

        #expect(await api.resumeSession() == .tokenExpired)
        #expect(store.token == nil)
        #expect(await !api.isServing)

        _ = await api.getStatus()
        let lastCall = try #require(backend.cliCalls.last)
        #expect(lastCall.environment["BW_SESSION"] == nil)
    }

    // 버그 E-2: serve 가 일시적으로 실패해도 토큰을 폐기해 매번 마스터 비밀번호를 다시 요구
    @Test("serve 기동 실패는 serveFailed: 토큰은 유지")
    func serveLaunchFails() async {
        struct LaunchFailed: Error {}
        let backend = FakeBackend()
        backend.launchError = LaunchFailed()
        let store = FakeTokenStore()
        store.token = "tok"
        let api = makeAPI(backend: backend, store: store)

        #expect(await api.resumeSession() == .serveFailed)
        #expect(store.token == "tok")
    }
}

// MARK: - 로그아웃 상태

/// 버그: bw 가 로그아웃되면 bw serve 가 바로 종료되는데, 이를 포트 문제로 안내함
@Suite("bw 가 로그아웃된 상태")
struct LoggedOutTests {
    private func loggedOutBackend() -> FakeBackend {
        let backend = FakeBackend()
        backend.launchedServeDiesImmediately = true
        backend.cliResults["status"] = Fixture.cliStatus("unauthenticated")
        return backend
    }

    @Test("세션 복원: notLoggedIn 을 반환하고 쓸 수 없는 토큰은 폐기")
    func resume() async {
        let store = FakeTokenStore()
        store.token = "old"
        let api = makeAPI(backend: loggedOutBackend(), store: store)

        #expect(await api.resumeSession() == .notLoggedIn)
        #expect(store.token == nil)
    }

    @Test("로그인된 상태에서 serve 만 실패하면 기존처럼 serveFailed, 토큰 유지")
    func serveFailureWhileLoggedIn() async {
        let backend = loggedOutBackend()
        backend.cliResults["status"] = Fixture.cliStatus("locked")
        let store = FakeTokenStore()
        store.token = "tok"
        let api = makeAPI(backend: backend, store: store)

        #expect(await api.resumeSession() == .serveFailed)
        #expect(store.token == "tok")
    }

    @Test("잠금 해제: bw 의 영어 원문 대신 notLoggedIn")
    func unlock() async {
        let backend = loggedOutBackend()
        backend.cliResults["unlock"] = CLIResult(stdout: "", stderr: "You are not logged in.\n", exitCode: 1)

        #expect(await makeAPI(backend: backend).unlockAndServe(password: "master") == .notLoggedIn)
    }
}

// MARK: - 키체인 대기

@Suite("키체인 확인 창 대기")
struct KeychainPromptTests {
    private func makeWaitingAPI() async -> (BitwardenAPI, FakeBackend, PromptingTokenStore, Task<ResumeResult, Never>) {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        backend.cliResults["status"] = Fixture.cliStatus("locked")
        let store = PromptingTokenStore()
        let api = BitwardenAPI(port: 18087, backend: backend, tokenStore: store, serveStartTimeout: 0.5)
        let resume = Task { await api.resumeSession() }
        _ = await eventually { store.loadCount > 0 }
        return (api, backend, store, resume)
    }

    // 버그: 키체인 창이 떠 있는 동안 actor 가 막혀 단축키 · 상태 조회 · 앱 종료가 모두 멈춤
    @Test("응답을 기다리는 동안에도 다른 호출은 동작", .timeLimit(.minutes(1)))
    func otherCallsWorkWhileWaiting() async {
        let (api, _, store, resume) = await makeWaitingAPI()

        #expect(await api.isWaitingForKeychain)
        #expect(await api.getStatus() == .locked)
        await api.stopServe()

        store.answer("tok")
        #expect(await resume.value == .unlocked)
        #expect(await !api.isWaitingForKeychain)
    }

    @Test("동시에 복원을 요청해도 키체인은 한 번만 읽고 serve 도 한 번만 기동", .timeLimit(.minutes(1)))
    func concurrentResumesShareOnePrompt() async {
        let (api, backend, store, first) = await makeWaitingAPI()
        let second = Task { await api.resumeSession() }
        try? await Task.sleep(nanoseconds: 100_000_000)

        #expect(store.loadCount == 1)
        store.answer("tok")
        #expect(await first.value == .unlocked)
        #expect(await second.value == .unlocked)
        #expect(backend.launches.count == 1)
    }

    @Test("기다리는 동안 잠갔다면 나중에 응답해도 다시 열리지 않음", .timeLimit(.minutes(1)))
    func lockWhileWaiting() async {
        let (api, backend, store, resume) = await makeWaitingAPI()

        await api.lock()
        store.answer("tok")

        #expect(await resume.value == .noToken)
        #expect(backend.launches.isEmpty)
    }
}

@Suite("잠금과 잠금 해제가 겹칠 때")
struct LockRaceTests {
    @Test("bw unlock 도중 잠그면 토큰을 버리고 interrupted")
    func lockDuringUnlock() async {
        let backend = FakeBackend()
        backend.cliResults["unlock"] = CLIResult(stdout: "tok", stderr: "", exitCode: 0)
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        let store = FakeTokenStore()
        let api = makeAPI(backend: backend, store: store)
        backend.onCLI = { if $0 == "unlock" { await api.lock() } }

        #expect(await api.unlockAndServe(password: "master") == .interrupted)
        #expect(store.token == nil)
        #expect(backend.launches.isEmpty)
    }

    @Test("bw lock 이 끝나기 전에 시작한 잠금 해제는 그 뒤에 실행되어 새 토큰을 유지", .timeLimit(.minutes(1)))
    func unlockWaitsForLock() async {
        let backend = FakeBackend()
        backend.cliResults["unlock"] = CLIResult(stdout: "new", stderr: "", exitCode: 0)
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        let store = FakeTokenStore()
        let api = makeAPI(backend: backend, store: store)
        backend.onCLI = { if $0 == "lock" { try? await Task.sleep(nanoseconds: 200_000_000) } }

        let locking = Task { await api.lock() }
        _ = await eventually { !backend.cliCalls.isEmpty }
        #expect(await api.unlockAndServe(password: "master") == nil)
        await locking.value

        #expect(backend.cliCalls.compactMap(\.arguments.first) == ["lock", "unlock"])
        #expect(store.token == "new")
        #expect(await api.isServing)
    }

    @Test("serve 기동 준비 중 잠그면 serve 를 띄우지 않음")
    func lockWhilePreparingPort() async {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("locked")
        backend.orphanServeRunning = true
        let api = makeAPI(backend: backend)
        backend.onOrphanTermination = { await api.lock() }

        #expect(await !api.startServe(sessionToken: "tok"))
        #expect(backend.launches.isEmpty)
    }
}

// MARK: - 항목 검색

@Suite("항목 검색")
struct ListItemsTests {
    private func servingAPI(items: [[String: Any]]) async -> (BitwardenAPI, FakeBackend) {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        backend.getResponses["/list/object/items"] = Fixture.items(items)
        let api = makeAPI(backend: backend)
        _ = await api.startServe(sessionToken: "tok")
        return (api, backend)
    }

    @Test("serve 미실행이면 notServing 에러")
    func notServing() async {
        let api = makeAPI()
        await #expect(throws: LoadError.notServing) {
            try await api.listItems(search: nil)
        }
    }

    @Test("로그인 타입(type == 1)만 반환")
    func onlyLoginItems() async throws {
        let (api, _) = await servingAPI(items: [
            Fixture.login("1", name: "GitHub"),
            Fixture.secureNote("2", name: "Memo"),
        ])

        let items = try await api.listItems(search: nil)
        #expect(items.map(\.id) == ["1"])
    }

    @Test("이름 정확 일치 > 접두사 > 도메인 > 이름 부분 일치 > 아이디 순 정렬, 불일치 제외")
    func scoring() async throws {
        let (api, _) = await servingAPI(items: [
            Fixture.login("username", name: "Other", username: "my-git"),
            Fixture.login("uri", name: "Work", uri: "https://git.example.com"),
            Fixture.login("contains", name: "My Git Server"),
            Fixture.login("prefix", name: "GitHub"),
            Fixture.login("exact", name: "git"),
            Fixture.login("none", name: "Slack"),
        ])

        let items = try await api.listItems(search: "GIT")
        #expect(items.map(\.id) == ["exact", "prefix", "uri", "contains", "username"])
    }

    @Test("모든 단어가 이름·아이디·주소 중 어디든 있으면 일치, 순서와 공백은 무관", arguments: [
        "google kim", "kim google", "  google   kim ", "GOOGLE\tKim", "work kim google",
    ])
    func multipleWords(query: String) async throws {
        let (api, _) = await servingAPI(items: [
            Fixture.login("both", name: "Work", username: "kim@example.com", uri: "https://accounts.google.com"),
            Fixture.login("google", name: "Work Google", username: "lee"),
            Fixture.login("kim", name: "Work", username: "kim"),
        ])
        #expect(try await api.listItems(search: query).map(\.id) == ["both"])
    }

    @Test("공백만 입력하면 전체 목록")
    func blankQuery() async throws {
        let (api, _) = await servingAPI(items: [Fixture.login("1", name: "A"), Fixture.login("2", name: "B")])
        #expect(try await api.listItems(search: "  ").count == 2)
    }

    @Test("여러 단어: 이름 전체 일치 > 이름 접두사 > 단어별 일치")
    func multipleWordsRanking() async throws {
        let (api, _) = await servingAPI(items: [
            Fixture.login("words", name: "Work", username: "kim", uri: "https://google.com"),
            Fixture.login("prefix", name: "Google Kim Backup"),
            Fixture.login("exact", name: "Google Kim"),
        ])
        #expect(try await api.listItems(search: "google kim").map(\.id) == ["exact", "prefix", "words"])
    }

    @Test("주소의 경로·쿼리·프로토콜은 검색하지 않음", arguments: ["login", "https", "redirect", "token"])
    func ignoresPath(query: String) async throws {
        let (api, _) = await servingAPI(items: [
            Fixture.login("1", name: "Work", uri: "https://example.com/login?redirect=token"),
        ])
        #expect(try await api.listItems(search: query).isEmpty)
    }

    @Test("도메인 중간이나 공용 도메인 부분만 맞으면 이름보다 아래", arguments: [
        ("git", "https://digital.com"),
        ("co", "https://shop.co.kr"),
        ("com", "https://shop.com"),
    ])
    func weakDomainMatch(query: String, uri: String) async throws {
        let (api, _) = await servingAPI(items: [
            Fixture.login("domain", name: "Work", uri: uri),
            Fixture.login("name", name: "My \(query)"),
        ])
        #expect(try await api.listItems(search: query).map(\.id) == ["name", "domain"])
    }

    @Test("전체 주소를 붙여 넣으면 도메인으로 검색", arguments: [
        "https://www.github.com/login?a=1", "github.com/login", "www.github.com",
    ])
    func pastedURL(query: String) async throws {
        let (api, _) = await servingAPI(items: [
            Fixture.login("1", name: "Work", uri: "https://github.com/session"),
            Fixture.login("2", name: "Other", uri: "https://example.com/login"),
        ])
        #expect(try await api.listItems(search: query).map(\.id) == ["1"])
    }

    @Test("이메일 전체로 검색하면 메일 도메인의 항목은 나오지 않음")
    func emailQuery() async throws {
        let (api, _) = await servingAPI(items: [
            Fixture.login("mail", name: "Mail", username: "lee", uri: "https://example.com"),
            Fixture.login("user", name: "Work", username: "kim@example.com"),
        ])
        #expect(try await api.listItems(search: "kim@example.com").map(\.id) == ["user"])
    }

    @Test("두 번째 이후 주소로도 검색됨")
    func searchesAllURIs() async throws {
        var item = Fixture.login("1", name: "Work")
        item["login"] = ["uris": [["uri": "https://a.example.com"], ["uri": "https://intranet.test"]]]
        let (api, _) = await servingAPI(items: [item])

        #expect(try await api.listItems(search: "intranet").map(\.id) == ["1"])
    }

    @Test("HTTP 실패 시 httpFailure")
    func httpFailure() async {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        let api = makeAPI(backend: backend)
        _ = await api.startServe(sessionToken: "tok")

        await #expect(throws: LoadError.httpFailure) {
            try await api.listItems(search: nil)
        }
    }

    @Test("응답 형식이 다르면 parseFailure")
    func parseFailure() async {
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        backend.getResponses["/list/object/items"] = Data(#"{"success":false}"#.utf8)
        let api = makeAPI(backend: backend)
        _ = await api.startServe(sessionToken: "tok")

        await #expect(throws: LoadError.parseFailure) {
            try await api.listItems(search: nil)
        }
    }

    @Test("sync 성공 시 /sync 요청 후 목록을 새로 읽음")
    func syncReloads() async throws {
        let (api, backend) = await servingAPI(items: [Fixture.login("1", name: "Old")])
        _ = try await api.listItems(search: nil)
        backend.getResponses["/list/object/items"] = Fixture.items([Fixture.login("1", name: "New")])

        #expect(await api.sync())

        #expect(backend.postPaths == ["/sync"])
        #expect(try await api.listItems(search: nil).map(\.name) == ["New"])
    }

    // 버그: 동기화 실패를 무시하고 캐시부터 지움
    @Test("sync 실패 시 false 를 반환하고 기존 목록을 유지")
    func syncFailureKeepsCache() async throws {
        let (api, backend) = await servingAPI(items: [Fixture.login("1", name: "Old")])
        _ = try await api.listItems(search: nil)
        backend.postSucceeds = false
        backend.getResponses["/list/object/items"] = nil

        #expect(await !api.sync())
        #expect(try await api.listItems(search: nil).map(\.name) == ["Old"])
    }

    @Test("serve 미실행이면 sync 는 요청 없이 false")
    func syncNotServing() async {
        let backend = FakeBackend()
        #expect(await !makeAPI(backend: backend).sync())
        #expect(backend.postPaths.isEmpty)
    }
}
