import Foundation
import os

/// 문제 진단용 기록. 확인: log show --last 1d --predicate 'subsystem == "com.bwautofill.app"'
/// 비밀번호 · 토큰 · 항목 내용 · 방문 주소는 기록하지 않음
enum Log {
    private static let logger = Logger(subsystem: "com.bwautofill.app", category: "app")

    static func notice(_ message: String) { logger.notice("\(message, privacy: .public)") }
    static func error(_ message: String) { logger.error("\(message, privacy: .public)") }

    /// 외부(bw)에서 온 문구를 기록하기 전에 비밀 정보를 지우고 한 줄로 줄임
    static func sanitize(_ text: String, removing secrets: [String] = []) -> String {
        var result = text
        for secret in secrets where !secret.isEmpty {
            result = result.replacingOccurrences(of: secret, with: "<removed>")
        }
        let patterns = [
            (#"[^\s@<>]+@[^\s@<>]+\.[A-Za-z]{2,}"#, "<email>"),
            // 세션 토큰 등 긴 base64 문자열 (호스트명 · 경로에 있는 '.' 은 포함하지 않아 걸리지 않음)
            (#"[A-Za-z0-9+_=-]{40,}"#, "<token>"),
            (#"\s+"#, " "),
        ]
        for (pattern, replacement) in patterns {
            result = result.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return String(result.trimmingCharacters(in: .whitespaces).prefix(300))
    }
}
