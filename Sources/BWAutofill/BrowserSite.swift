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

    /// 0: 다른 사이트, 1: 상위 도메인만 같음, 2: 상위/하위 도메인, 3: 같은 호스트
    static func score(itemHost: String, pageHost: String) -> Int {
        if itemHost == pageHost { return 3 }
        // 공용 도메인(github.io, co.kr)이나 "com" 은 registrableDomain 이 없어 비교에서 제외됨
        guard let itemDomain = registrableDomain(of: itemHost),
              itemDomain == registrableDomain(of: pageHost) else { return 0 }
        return pageHost.hasSuffix("." + itemHost) || itemHost.hasSuffix("." + pageHost) ? 2 : 1
    }

    /// 한 주체가 등록해 쓰는 도메인 (mail.google.com → google.com, a.shop.co.kr → shop.co.kr)
    /// IP 주소, 점 없는 호스트, 공용 도메인 자체는 nil
    static func registrableDomain(of host: String) -> String? {
        let labels = host.split(separator: ".")
        guard !host.contains(":"), !labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return nil }
        let suffixCount = publicSuffixLabelCount(of: host)
        guard labels.count > suffixCount else { return nil }
        return labels.suffix(suffixCount + 1).joined(separator: ".")
    }

    /// 끝에서부터 공용 도메인에 해당하는 부분의 개수 (google.com → 1, a.co.kr → 2)
    static func publicSuffixLabelCount(of host: String) -> Int {
        if let hosting = hostingSuffixes.first(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return hosting.split(separator: ".").count
        }
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count >= 2, let country = labels.last, country.count == 2 else { return 1 }
        let second = labels[labels.count - 2]
        let isShared = countrySecondLevels.contains(second) || (country == "kr" && koreanSecondLevels.contains(second))
        return isShared ? 2 : 1
    }

    // 전체 Public Suffix List 대신 자주 쓰는 것만 둠. 빠진 공용 도메인은 여기에 추가

    /// 국가 도메인 앞에 붙는 공용 구분 (co.kr, com.au, ac.uk ...)
    private static let countrySecondLevels: Set<String> = [
        "co", "com", "or", "org", "ne", "net", "go", "gov", "gob", "gouv", "ac", "edu", "mil", "ltd", "plc", "nom",
    ]

    /// kr 전용 구분 (개인 · 연구 · 학교 · 지역)
    private static let koreanSecondLevels: Set<String> = [
        "pe", "re", "hs", "ms", "es", "sc", "kg",
        "seoul", "busan", "daegu", "incheon", "gwangju", "daejeon", "ulsan", "gyeonggi", "gangwon",
        "chungbuk", "chungnam", "jeonbuk", "jeonnam", "gyeongbuk", "gyeongnam", "jeju",
    ]

    /// 서로 다른 사용자가 하위 도메인을 나눠 쓰는 호스팅 · 블로그 서비스
    private static let hostingSuffixes = [
        "github.io", "gitlab.io", "vercel.app", "netlify.app", "pages.dev", "workers.dev",
        "web.app", "firebaseapp.com", "run.app", "appspot.com", "herokuapp.com", "fly.dev", "onrender.com",
        "azurewebsites.net", "cloudfront.net", "amazonaws.com", "ngrok.io", "ngrok-free.app", "ts.net",
        "blogspot.com", "wordpress.com", "tistory.com", "myshopify.com", "cafe24.com", "synology.me", "duckdns.org",
    ]
}

extension VaultItem {
    func siteScore(for pageHost: String?) -> Int {
        guard let pageHost else { return 0 }
        return uris.compactMap(BrowserSite.host(from:))
            .map { BrowserSite.score(itemHost: $0, pageHost: pageHost) }
            .max() ?? 0
    }
}
