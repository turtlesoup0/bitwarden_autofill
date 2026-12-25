import Foundation

// MARK: - 외부 의존 경계 (테스트에서 가짜로 대체)

/// CLI 실행 결과
struct CLIResult {
    let stdout: String?
    let stderr: String?
    let exitCode: Int32
    /// 제한 시간을 넘겨 강제 종료됨
    var timedOut = false
}

/// 실행 중인 bw serve 프로세스 핸들
protocol ServeHandle: AnyObject {
    var isRunning: Bool { get }
    func terminate()
}

extension Process: ServeHandle {}

/// bw CLI 실행 · bw serve 기동 · HTTP 호출
protocol BitwardenBackend {
    func runCLI(executable: String, arguments: [String], environment: [String: String]) async -> CLIResult
    func launchServe(executable: String, arguments: [String], environment: [String: String]) throws -> ServeHandle
    /// 포트를 점유한 고아 bw serve(이전 실행이 강제 종료되며 남긴 것) 종료. 하나라도 종료했으면 true
    func terminateOrphanServe(port: Int) async -> Bool
    func httpGet(_ url: URL) async -> Data?
    func httpPost(_ url: URL) async -> Data?
}

/// 세션 토큰 영속 저장소. 키체인 확인 창 때문에 오래 걸릴 수 있어 async
protocol SessionTokenStore {
    @discardableResult func save(_ token: String) async -> Bool
    func load() async -> String?
    @discardableResult func delete() async -> Bool
}

/// Keychain 기반 토큰 저장소 (SecurityManager 위임)
struct KeychainSessionTokenStore: SessionTokenStore {
    func save(_ token: String) async -> Bool { await Self.run { SecurityManager.saveSessionToken(token) } }
    func load() async -> String? { await Self.run { SecurityManager.loadSessionToken() } }
    func delete() async -> Bool { await Self.run { SecurityManager.deleteSessionToken() } }

    /// Keychain API 는 확인 창에 응답할 때까지 스레드를 막으므로 별도 스레드에서 실행
    private static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }
}

/// 실제 Process / URLSession 기반 백엔드
struct SystemBitwardenBackend: BitwardenBackend {
    /// CLI 한 번 실행의 제한 시간 (초)
    var cliTimeout: TimeInterval = 30

    /// HTTP 세션 (캐시/쿠키 없는 ephemeral 사용)
    private let urlSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        return URLSession(configuration: config)
    }()

    func launchServe(executable: String, arguments: [String], environment: [String: String]) throws -> ServeHandle {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    func terminateOrphanServe(port: Int) async -> Bool {
        let env = ["PATH": "/usr/sbin:/usr/bin:/bin"]
        let lsof = await runCLI(
            executable: "/usr/sbin/lsof",
            arguments: ["-nP", "-t", "-iTCP:\(port)", "-sTCP:LISTEN"],
            environment: env
        )
        let pids = (lsof.stdout ?? "")
            .split(whereSeparator: \.isNewline)
            .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }

        var terminated = false
        for pid in pids {
            let ps = await runCLI(executable: "/bin/ps", arguments: ["-o", "command=", "-p", String(pid)], environment: env)
            let command = ps.stdout ?? ""
            // 우리가 띄우는 형태의 bw serve 만 종료 — 다른 프로세스는 건드리지 않음
            guard command.contains("bw serve"), command.contains("--port \(port)") else { continue }
            if kill(pid, SIGTERM) == 0 {
                Log.notice("고아 bw serve 종료 (pid \(pid))")
                terminated = true
            }
        }
        return terminated
    }

    func runCLI(executable: String, arguments: [String], environment: [String: String]) async -> CLIResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let run = CLIRun()
        // 종료와 두 파이프의 EOF 를 모두 기다림. 실행 중에 읽어야 큰 출력에서 파이프가 막히지 않음
        let group = DispatchGroup()
        group.enter()
        process.terminationHandler = { _ in group.leave() }

        do {
            try process.run()
        } catch {
            Log.error("실행할 수 없음: \(executable) — \(error.localizedDescription)")
            process.terminationHandler = nil
            group.leave()
            return CLIResult(stdout: nil, stderr: nil, exitCode: -1)
        }

        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.async(group: group) { run.stdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile() }
        queue.async(group: group) { run.stderr = stderrPipe.fileHandleForReading.readDataToEndOfFile() }

        // 제한 시간 초과 시 SIGTERM, 2초 뒤에도 살아 있으면 SIGKILL
        let timeout = DispatchWorkItem {
            guard process.isRunning else { return }
            run.timedOut = true
            process.terminate()
            queue.asyncAfter(deadline: .now() + 2) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        queue.asyncAfter(deadline: .now() + cliTimeout, execute: timeout)

        return await withCheckedContinuation { continuation in
            group.notify(queue: queue) {
                timeout.cancel()
                continuation.resume(returning: CLIResult(
                    stdout: String(data: run.stdout, encoding: .utf8),
                    stderr: String(data: run.stderr, encoding: .utf8),
                    exitCode: process.terminationStatus,
                    timedOut: run.timedOut
                ))
            }
        }
    }

    /// runCLI 한 번의 결과를 모으는 상자. 각 필드는 한 곳에서만 쓰고 프로세스 종료 후에 읽음
    private final class CLIRun: @unchecked Sendable {
        private let lock = NSLock()
        private var _stdout = Data()
        private var _stderr = Data()
        private var _timedOut = false

        var stdout: Data {
            get { lock.withLock { _stdout } }
            set { lock.withLock { _stdout = newValue } }
        }
        var stderr: Data {
            get { lock.withLock { _stderr } }
            set { lock.withLock { _stderr = newValue } }
        }
        var timedOut: Bool {
            get { lock.withLock { _timedOut } }
            set { lock.withLock { _timedOut = newValue } }
        }
    }

    func httpGet(_ url: URL) async -> Data? {
        await send(URLRequest(url: url))
    }

    func httpPost(_ url: URL) async -> Data? {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        // 클라우드 동기화는 로컬 조회보다 오래 걸림
        request.timeoutInterval = 30
        return await send(request)
    }

    private func send(_ request: URLRequest) async -> Data? {
        do {
            let (data, response) = try await urlSession.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                // 실패 응답의 message 만 기록 (예: "Syncing failed: ...")
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                let message = json?["message"] as? String ?? ""
                Log.error("bw serve 오류 \(Self.label(request)): HTTP \(status) \(Log.sanitize(message))")
                return nil
            }
            return data
        } catch let error as URLError where error.code == .cannotConnectToHost {
            // serve 기동 전 준비 확인에서 늘 발생하므로 기록하지 않음
            return nil
        } catch {
            Log.error("bw serve 통신 실패 \(Self.label(request)): \((error as NSError).code)")
            return nil
        }
    }

    /// 항목 ID 가 든 경로는 앞부분만 기록
    private static func label(_ request: URLRequest) -> String {
        "/" + (request.url?.pathComponents.dropFirst().prefix(2).joined(separator: "/") ?? "")
    }
}
