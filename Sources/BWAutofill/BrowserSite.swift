import Foundation

/// 브라우저에서 보고 있는 사이트와 Vault 항목의 주소 비교
enum BrowserSite {
    /// 현재 탭 주소를 읽는 AppleScript. 지원하지 않는 앱이면 nil
    static func script(for bundleId: String) -> String? {
        switch bundleId {
        case "com.apple.Safari":
            return #"tell application id "com.apple.Safari" to get URL of current tab of front window"#
        case "com.google.Chrome", "at.studio.AsideBrowser", "com.microsoft.edgemac", "com.brave.Browser":
            return #"tell application id "\#(bundleId)" to get URL of active tab of front window"#
        default:
            return nil
        }
    }

    /// 현재 탭의 호스트. 권한 거부 · 창 없음 · 웹 페이지가 아니면 nil
    /// 처음에는 macOS 가 자동화 권한을 물으며, 별도 프로세스라 그동안 앱은 멈추지 않음
    static func currentHost(bundleId: String, backend: BitwardenBackend = SystemBitwardenBackend()) async -> String? {
        guard let script = script(for: bundleId) else { return nil }
        let result = await backend.runCLI(
            executable: "/usr/bin/osascript",
            arguments: ["-e", script],
            environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()]
        )
        guard result.exitCode == 0, let output = result.stdout else {
            // -1743: 자동화 권한 거부. stderr 에는 방문 주소가 들어가지 않음
            Log.notice("브라우저 주소 확인 실패 (\(bundleId)): \(Log.sanitize(result.stderr ?? ""))")
            return nil
        }
        let url = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // about:blank 같은 내부 페이지를 호스트로 오해하지 않도록 웹 주소만 허용
        guard url.contains("://") else { return nil }
        return host(from: url)
    }

    /// 주소에서 비교용 호스트를 추출 (소문자, www. 제거). 웹 주소가 아니면 nil
    static func host(from uri: String) -> String? {
        let full = uri.contains("://") ? uri : "https://" + uri
        guard let components = URLComponents(string: full),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              var host = components.host?.lowercased() else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host.isEmpty ? nil : host
    }

    /// 0: 다른 사이트, 1: 상위/하위 도메인, 2: 같은 호스트
    static func score(itemHost: String, pageHost: String) -> Int {
        if itemHost == pageHost { return 2 }
        // "com" 처럼 점이 없는 호스트는 하위 도메인 비교에서 제외
        if itemHost.contains("."), pageHost.hasSuffix("." + itemHost) { return 1 }
        if pageHost.contains("."), itemHost.hasSuffix("." + pageHost) { return 1 }
        return 0
    }
}

extension VaultItem {
    func siteScore(for pageHost: String?) -> Int {
        guard let pageHost else { return 0 }
        return uris.compactMap(BrowserSite.host(from:))
            .map { BrowserSite.score(itemHost: $0, pageHost: pageHost) }
            .max() ?? 0
    }
}
