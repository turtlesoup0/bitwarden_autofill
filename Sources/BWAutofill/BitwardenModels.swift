import Foundation

/// Bitwarden Vault 상태
enum VaultStatus {
    case unauthenticated
    case locked
    case unlocked
    /// bw 실행·응답 실패로 상태를 알 수 없음 (로그인 여부와 무관)
    case unknown

    var displayText: String {
        switch self {
        case .unauthenticated: return "로그인 필요"
        case .locked: return "잠금됨"
        case .unlocked: return "잠금 해제됨"
        case .unknown: return "확인 실패"
        }
    }
}

/// Vault 항목 로드 실패 원인
enum LoadError: Error, LocalizedError {
    case notServing
    case httpFailure
    case parseFailure

    var errorDescription: String? {
        switch self {
        case .notServing: return "Vault 연결 안 됨 — 잠금 해제 필요"
        case .httpFailure: return "bw serve 응답 없음"
        case .parseFailure: return "응답 해석 실패"
        }
    }
}

/// 잠금 해제 실패 원인
enum UnlockError: Error, Equatable, LocalizedError {
    /// bw 가 로그아웃된 상태 (bw login 필요)
    case notLoggedIn
    /// 마스터 비밀번호 불일치
    case wrongPassword
    /// 서버에 연결할 수 없음
    case offline
    /// bw 가 제한 시간 안에 끝나지 않음
    case timedOut
    /// 그 밖의 bw unlock 비정상 종료 (message: bw stderr)
    case cliFailed(exitCode: Int32, message: String)
    /// bw 실행 파일을 실행할 수 없음
    case launchFailed
    /// exit 0 이지만 세션 토큰이 비어 있음
    case emptyToken
    /// 잠금 해제는 됐지만 bw serve 기동 실패
    case serveFailed
    /// 잠금 해제 도중 Vault 가 잠김 (화면 잠금 등)
    case interrupted

    var errorDescription: String? {
        switch self {
        case .notLoggedIn:
            return "Bitwarden에서 로그아웃된 상태입니다. 다시 로그인하세요."
        case .wrongPassword:
            return "마스터 비밀번호가 올바르지 않습니다."
        case .offline:
            return "Bitwarden 서버에 연결할 수 없습니다. 인터넷 연결을 확인한 뒤 다시 시도하세요."
        case .timedOut:
            return "bw가 제한 시간 안에 응답하지 않았습니다. 인터넷 연결을 확인한 뒤 다시 시도하세요."
        case .cliFailed(let exitCode, let message):
            return message.isEmpty ? "bw unlock 실패 (종료 코드 \(exitCode))" : message
        case .launchFailed:
            return "bw CLI를 실행할 수 없습니다. bitwarden-cli 설치(brew install bitwarden-cli)를 확인하세요."
        case .emptyToken:
            return "bw unlock이 세션 토큰을 반환하지 않았습니다."
        case .interrupted:
            return "잠금 해제 도중 Vault가 잠겨 취소되었습니다."
        case .serveFailed:
            return "잠금 해제는 됐지만 bw serve를 시작하지 못했습니다. 잠시 후 다시 시도하세요. 반복되면 포트 8087을 다른 프로세스가 사용 중인지 확인하세요."
        }
    }

    /// bw unlock 의 stderr 를 원인별로 분류. 모르는 문구는 원문을 유지
    static func classify(exitCode: Int32, stderr: String) -> UnlockError {
        let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = message.lowercased()
        func matches(_ patterns: [String]) -> Bool { patterns.contains { lowered.contains($0) } }

        if matches(["you are not logged in"]) { return .notLoggedIn }
        if matches(["invalid master password", "wrong password"]) { return .wrongPassword }
        if matches([
            "fetch failed", "fetcherror", "failed to fetch", "error sending request",
            "enotfound", "eai_again", "econnrefused", "econnreset", "etimedout",
            "enetunreach", "enetdown", "ehostunreach",
        ]) { return .offline }
        return .cliFailed(exitCode: exitCode, message: message)
    }
}

/// 저장된 토큰으로 세션 복원 결과
enum ResumeResult: Equatable {
    /// serve 실행 중 + unlocked
    case unlocked
    /// 저장된 토큰 없음
    case noToken
    /// serve 는 떴지만 unlocked 가 아님 → 토큰 폐기됨
    case tokenExpired
    /// bw 가 로그아웃된 상태 → 토큰 폐기됨
    case notLoggedIn
    /// serve 기동 실패 (환경 문제) → 토큰 유지
    case serveFailed
}

/// Vault 항목 모델
struct VaultItem: Codable, Identifiable {
    let id: String
    let type: Int?
    let name: String
    let login: LoginInfo?

    var isLogin: Bool { type == 1 }
    var username: String? { login?.username }
    var password: String? { login?.password }
    var uris: [String] { login?.uris?.compactMap(\.uri) ?? [] }
    var hasTOTP: Bool { login?.totp?.isEmpty == false }

    struct LoginInfo: Codable {
        let username: String?
        let password: String?
        let uris: [URIInfo]?
        let totp: String?
    }

    struct URIInfo: Codable {
        let uri: String?
    }
}
