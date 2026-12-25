import Foundation

/// 앱에 맞는 초기 검색어 추정
enum AppContextDetector {
    /// 번들 ID에서 서비스명 매핑
    static func guessServiceName(from bundleId: String) -> String? {
        let mapping: [String: String] = [
            "com.tinyspeck.slackmacgap": "slack",
            "com.spotify.client": "spotify",
            "com.figma.Desktop": "figma",
            "com.linear": "linear",
            "com.notion.id": "notion",
            "com.github.GitHubClient": "github",
            "com.microsoft.teams2": "teams",
            "com.microsoft.Outlook": "outlook",
            "com.apple.mail": "mail",
            "com.discord.Discord": "discord",
            "com.openai.chat": "chatgpt",
            "us.zoom.xos": "zoom",
            "com.docker.docker": "docker",
            "com.jetbrains.intellij.ce": "jetbrains",
            "com.microsoft.VSCode": "vscode",
        ]
        return mapping[bundleId]
    }
}
