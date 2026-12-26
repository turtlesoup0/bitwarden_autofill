import Foundation

/// bw serve REST API 클라이언트
/// localhost:8087 에서 동작하는 bw serve 프로세스와 통신
actor BitwardenAPI {
    private let baseURL: String
    private let port: Int
    nonisolated let bwPath: String
    private let backend: BitwardenBackend
    private let tokenStore: SessionTokenStore
    private let serveStartTimeout: TimeInterval
    private var serveProcess: ServeHandle?
    private var sessionToken: String?

    /// 잠금 · 잠금 해제마다 증가. await 사이에 값이 바뀌었으면 그 전에 시작한 작업의 결과를 버림
    private var sessionEpoch = 0
    private var resumeTask: Task<ResumeResult, Never>?
    private var lockTask: Task<Void, Never>?
    /// 저장된 토큰을 읽는 중 (키체인 확인 창에 응답할 때까지 true)
    private(set) var isWaitingForKeychain = false

    /// 캐시
    private var cachedItems: [VaultItem]?
    private var cacheTimestamp: Date?
    private let cacheTTL: TimeInterval = 300

    init(
        port: Int = 8087,
        backend: BitwardenBackend = SystemBitwardenBackend(),
        tokenStore: SessionTokenStore = KeychainSessionTokenStore(),
        serveStartTimeout: TimeInterval = 5.0
    ) {
        self.port = port
        self.baseURL = "http://127.0.0.1:\(port)"
        self.backend = backend
        self.tokenStore = tokenStore
        self.serveStartTimeout = serveStartTimeout

        let possiblePaths = [
            "/opt/homebrew/bin/bw",
            "/usr/local/bin/bw",
            "/usr/bin/bw"
        ]
        self.bwPath = possiblePaths.first { FileManager.default.fileExists(atPath: $0) } ?? "bw"
    }

    // MARK: - bw serve 프로세스 관리

    /// bw serve 시작 (세션 토큰으로 unlocked 상태)
    func startServe(sessionToken: String) async -> Bool {
        let epoch = sessionEpoch
        await stopServe()
        guard epoch == sessionEpoch else { return false }
        self.sessionToken = sessionToken

        guard await ensurePortAvailable() else {
            Log.error("포트 \(port) 점유 중 — bw serve 시작 불가")
            return false
        }
        // 준비하는 동안 잠갔다면 띄우지 않음
        guard epoch == sessionEpoch else { return false }

        // loopback 바인딩으로 외부 접근 차단
        let arguments = ["serve", "--hostname", "127.0.0.1", "--port", String(port)]

        // 최소한의 환경변수만 전달
        let environment = [
            "BW_SESSION": sessionToken,
            "NO_COLOR": "1",
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/usr/local/bin",
            "HOME": ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        ]

        do {
            serveProcess = try backend.launchServe(executable: bwPath, arguments: arguments, environment: environment)

            let ready = await waitForServer(timeout: serveStartTimeout)
            if !ready {
                Log.error(isServing
                    ? "bw serve 가 \(serveStartTimeout)초 안에 준비되지 않음"
                    : "bw serve 가 준비되기 전에 종료됨")
                // 잠금 뒤 새로 시작된 serve 를 건드리지 않도록 확인
                if epoch == sessionEpoch { await stopServe() }
            }
            return ready
        } catch {
            Log.error("bw serve 시작 실패: \(error.localizedDescription)")
            return false
        }
    }

    /// bw serve 중지
    func stopServe() async {
        let processToStop = serveProcess
        serveProcess = nil
        cachedItems = nil
        cacheTimestamp = nil

        guard let process = processToStop, process.isRunning else { return }
        process.terminate()

        // 최대 3초 대기 (actor 스레드 블로킹 없이 폴링)
        for _ in 0..<30 {
            if !process.isRunning { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// 서버 준비 대기
    /// 우리 프로세스가 죽었으면(포트 충돌 등) 다른 서버의 응답을 "준비됨"으로 믿지 않음
    private func waitForServer(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard isServing else { return false }
            if await httpGet(path: "/status") != nil {
                return isServing
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return false
    }

    /// 우리 serve 를 띄우기 전, 포트를 이미 점유한 서버(이전 실행의 고아 bw serve)를 정리
    /// stopServe 직후이므로 이 시점에 응답하는 서버는 우리 것이 아님
    private func ensurePortAvailable() async -> Bool {
        guard await httpGet(path: "/status") != nil else { return true }

        guard await backend.terminateOrphanServe(port: port) else { return false }

        // 종료 후 포트가 비워질 때까지 최대 3초 대기
        for _ in 0..<30 {
            if await httpGet(path: "/status") == nil { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    var isServing: Bool {
        serveProcess?.isRunning == true
    }

    // MARK: - 상태 관리

    func getStatus() async -> VaultStatus {
        guard isServing else {
            return await getStatusViaCLI()
        }

        guard let data = await httpGet(path: "/status"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["success"] as? Bool == true,
              let dataObj = json["data"] as? [String: Any],
              let template = dataObj["template"] as? [String: Any] else {
            return .unknown
        }
        return parseStatus(template["status"] as? String)
    }

    private func getStatusViaCLI() async -> VaultStatus {
        let result = await runCLI(["status"])
        guard let data = result.stdout?.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .unknown
        }
        return parseStatus(json["status"] as? String)
    }

    private func parseStatus(_ status: String?) -> VaultStatus {
        switch status {
        case "unlocked": return .unlocked
        case "locked": return .locked
        case "unauthenticated": return .unauthenticated
        default: return .unknown
        }
    }

    // MARK: - 잠금해제 (로그인은 터미널에서 `bw login` 직접 수행)

    /// bw unlock (비밀번호는 BW_PASSWORD 환경변수로 전달) → 세션 토큰 반환
    func unlock(password: String) async -> Result<String, UnlockError> {
        // 진행 중인 bw lock 이 새 세션까지 잠그지 않도록 먼저 끝냄
        if let lockTask { await lockTask.value }

        let epoch = sessionEpoch
        let result = await runCLI(["unlock", "--passwordenv", "BW_PASSWORD", "--raw"], passwordEnv: password)
        if result.timedOut { return .failure(.timedOut) }
        if result.exitCode == -1 && result.stdout == nil {
            return .failure(.launchFailed)
        }
        guard result.exitCode == 0 else {
            return .failure(.classify(exitCode: result.exitCode, stderr: result.stderr ?? ""))
        }

        let token = (result.stdout ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return .failure(.emptyToken) }
        guard epoch == sessionEpoch else { return .failure(.interrupted) }

        sessionEpoch += 1
        let unlockedEpoch = sessionEpoch
        sessionToken = token
        if await !tokenStore.save(token) { Log.error("세션 토큰을 키체인에 저장하지 못함") }
        guard unlockedEpoch == sessionEpoch else {
            await tokenStore.delete()
            return .failure(.interrupted)
        }
        return .success(token)
    }

    /// 잠금 해제 + bw serve 기동. 성공 시 nil
    /// serve 기동 실패 시에도 토큰은 저장된 상태로 유지 (다음 resumeSession 에서 재시도)
    func unlockAndServe(password: String) async -> UnlockError? {
        switch await unlock(password: password) {
        case .failure(let error):
            return error
        case .success(let token):
            let epoch = sessionEpoch
            if await startServe(sessionToken: token) { return nil }
            guard epoch == sessionEpoch else { return .interrupted }
            return await getStatus() == .unauthenticated ? .notLoggedIn : .serveFailed
        }
    }

    /// 저장된 토큰으로 bw serve 를 띄워 unlocked 세션 복원
    /// 이미 복원 중이면 그 결과를 함께 기다림 (키체인 확인 창이 여러 번 뜨지 않도록)
    func resumeSession() async -> ResumeResult {
        if let resumeTask { return await resumeTask.value }
        let task = Task {
            defer { resumeTask = nil }
            return await performResume()
        }
        resumeTask = task
        return await task.value
    }

    private func performResume() async -> ResumeResult {
        if isServing, await getStatus() == .unlocked {
            return .unlocked
        }

        let epoch = sessionEpoch
        isWaitingForKeychain = true
        let stored = await tokenStore.load()
        isWaitingForKeychain = false

        // 기다리는 동안 잠갔거나 비밀번호로 잠금 해제했다면 읽어 온 토큰은 쓰지 않음
        guard epoch == sessionEpoch else { return isServing ? .unlocked : .noToken }
        guard let token = stored else { return .noToken }

        let started = await startServe(sessionToken: token)
        guard epoch == sessionEpoch else { return isServing ? .unlocked : .noToken }

        let status = await getStatus()
        guard epoch == sessionEpoch else { return isServing ? .unlocked : .noToken }
        if started, status == .unlocked { return .unlocked }
        // 로그아웃된 상태면 bw serve 가 바로 종료됨. 그 밖의 기동 실패는 포트 점유 등 환경 문제일 수 있어 토큰 유지
        let isLoggedOut = status == .unauthenticated
        guard started || isLoggedOut else { return .serveFailed }

        // 로그아웃됐거나, serve 는 떴지만 locked (다른 곳에서 bw lock 등) → 토큰을 더 쓸 수 없음
        Log.notice(isLoggedOut ? "bw 가 로그아웃된 상태 — 저장된 세션 폐기" : "저장된 세션이 만료되어 폐기")
        sessionToken = nil
        await stopServe()
        guard epoch == sessionEpoch else { return isServing ? .unlocked : .noToken }
        await tokenStore.delete()
        return isLoggedOut ? .notLoggedIn : .tokenExpired
    }

    /// serve 종료 → 저장된 토큰 삭제 → bw lock
    func lock() async {
        sessionEpoch += 1
        sessionToken = nil
        if let lockTask { return await lockTask.value }
        let task = Task {
            defer { lockTask = nil }
            await stopServe()
            await tokenStore.delete()
            _ = await runCLI(["lock"])
        }
        lockTask = task
        await task.value
    }

    // MARK: - 데이터 조회 (REST API)

    /// 로그인 항목 검색 (클라이언트 사이드 필터링 + 점수 기반 정렬)
    /// siteHost: 브라우저에서 보고 있는 사이트. 일치하는 항목을 앞에 놓음
    func listItems(search: String?, siteHost: String? = nil) async throws -> [VaultItem] {
        let allItems = try await loadAllItems()

        let words = (search ?? "").lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let scored = allItems.compactMap { item -> (item: VaultItem, score: Int, site: Int)? in
            let score = words.isEmpty ? 1 : Self.matchScore(for: item, words: words)
            return score > 0 ? (item, score, item.siteScore(for: siteHost)) : nil
        }
        // Swift sorted(by:)는 stable 정렬 — 동점 시 원본 순서 유지
        return scored
            .sorted { ($0.score, $0.site) > ($1.score, $1.site) }
            .map { $0.item }
    }

    /// 검색어 매칭 점수 (0이면 제외). 모든 단어가 이름 · 아이디 · 도메인 중 어디든 있어야 함
    /// 단어별 점수의 합과, 검색어 전체를 이름과 비교한 점수(단어 수만큼 가중) 중 큰 값
    private static func matchScore(for item: VaultItem, words: [String]) -> Int {
        let name = item.name.lowercased()
        let username = (item.username ?? "").lowercased()
        let hosts = item.uris.compactMap(BrowserSite.host(from:))

        var total = 0
        for word in words {
            let score = max(
                nameScore(name, query: word),
                username.contains(word) ? 100 : 0,
                hosts.map { domainScore($0, word: word) }.max() ?? 0
            )
            guard score > 0 else { return 0 }
            total += score
        }
        return max(total, nameScore(name, query: words.joined(separator: " ")) * words.count)
    }

    /// 이름 정확 일치 > 접두사 > 부분
    private static func nameScore(_ name: String, query: String) -> Int {
        if name == query { return 1000 }
        if name.hasPrefix(query) { return 500 }
        return name.contains(query) ? 300 : 0
    }

    /// 도메인 마디의 첫 글자부터 맞으면 이름 부분 일치보다 위. 중간이나 공용 도메인(com, co.kr)만 맞으면 아래
    private static func domainScore(_ host: String, word: String) -> Int {
        // 붙여 넣은 주소는 도메인만 비교
        let isAddress = word.contains("/") || word.hasPrefix("www.")
        let target = isAddress ? BrowserSite.host(from: word) ?? word : word
        guard host.contains(target) else { return 0 }

        let labels = host.split(separator: ".")
        let ownLabelCount = max(1, labels.count - BrowserSite.publicSuffixLabelCount(of: host))
        let startsAtLabel = (0..<ownLabelCount).contains {
            labels[$0...].joined(separator: ".").hasPrefix(target)
        }
        return startsAtLabel ? 400 : 100
    }

    private func loadAllItems() async throws -> [VaultItem] {
        if let cached = cachedItems,
           let timestamp = cacheTimestamp,
           Date().timeIntervalSince(timestamp) < cacheTTL {
            return cached
        }

        guard isServing else {
            throw LoadError.notServing
        }

        guard let data = await httpGet(path: "/list/object/items") else {
            throw LoadError.httpFailure
        }
        // 응답을 기다리는 동안 잠갔다면 목록을 다시 캐시에 남기지 않음
        guard isServing else { throw LoadError.notServing }

        do {
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let success = json["success"] as? Bool, success,
                  let dataObj = json["data"] as? [String: Any],
                  let itemsArray = dataObj["data"] else {
                throw LoadError.parseFailure
            }
            let itemsData = try JSONSerialization.data(withJSONObject: itemsArray)
            let allItems = try JSONDecoder().decode([VaultItem].self, from: itemsData)
            let loginItems = allItems.filter { $0.isLogin }
            cachedItems = loginItems
            cacheTimestamp = Date()
            return loginItems
        } catch let error as LoadError {
            throw error
        } catch {
            // 오류 설명에 항목 값이 들어갈 수 있어 종류만 기록
            Log.error("항목 목록 해석 실패: \(type(of: error))")
            throw LoadError.parseFailure
        }
    }

    /// Bitwarden 클라우드 동기화. 성공했을 때만 캐시를 비워, 오프라인에서도 기존 목록을 계속 쓸 수 있음
    func sync() async -> Bool {
        guard isServing, await httpPost(path: "/sync") != nil else { return false }
        cachedItems = nil
        cacheTimestamp = nil
        return true
    }

    /// 2단계 인증 코드. 코드가 없거나 계정에서 지원하지 않으면 nil
    func totpCode(itemId: String) async -> String? {
        guard isServing,
              let data = await httpGet(path: "/object/totp/\(itemId)"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["success"] as? Bool == true,
              let code = (json["data"] as? [String: Any])?["data"] as? String,
              !code.isEmpty else { return nil }
        return code
    }

    // MARK: - HTTP 클라이언트 (비동기)

    private func httpGet(path: String) async -> Data? {
        guard let url = URL(string: baseURL + path) else { return nil }
        return await backend.httpGet(url)
    }

    private func httpPost(path: String) async -> Data? {
        guard let url = URL(string: baseURL + path) else { return nil }
        return await backend.httpPost(url)
    }

    // MARK: - CLI 직접 호출 (login/unlock 전용)

    /// CLI 실행 (비밀번호는 BW_PASSWORD 환경변수로 전달 — ps 명령어에 노출되지 않음)
    private func runCLI(_ args: [String], passwordEnv: String? = nil) async -> CLIResult {
        // 최소한의 환경변수만 전달
        var env: [String: String] = [
            "NO_COLOR": "1",
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/usr/local/bin",
            "HOME": ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        ]
        if let token = sessionToken {
            env["BW_SESSION"] = token
        }
        // bw CLI가 BW_PASSWORD 환경변수를 인식하여 대화형 프롬프트를 건너뜀
        if let password = passwordEnv {
            env["BW_PASSWORD"] = password
        }

        let result = await backend.runCLI(executable: bwPath, arguments: args, environment: env)
        if result.timedOut || result.exitCode != 0 {
            let secrets = [passwordEnv, env["BW_SESSION"]].compactMap { $0 }
            let reason = result.timedOut ? "시간 초과" : "종료 코드 \(result.exitCode)"
            Log.error("bw \(args.first ?? "") 실패 (\(reason)): \(Log.sanitize(result.stderr ?? "", removing: secrets))")
        }
        return result
    }
}
