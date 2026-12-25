import AppKit

/// 대화형 작업을 Terminal 에서 실행. .command 파일을 여는 방식이라 자동화 권한이 필요 없음
enum TerminalCommand {
    static func open(script: String, name: String) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).command")
        try script.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        NSWorkspace.shared.open(file)
    }

    /// bw login 은 이메일 · 비밀번호 · 2단계 인증을 stderr 로 묻고 세션 키를 stdout 으로 출력
    /// 앱은 이 키를 쓰지 않으므로 화면에 남지 않게 버림
    static func loginScript(bwPath: String) -> String {
        """
        #!/bin/bash
        echo "Bitwarden 로그인"
        echo ""
        if \(UpdateRunner.shellQuote(bwPath)) login --raw > /dev/null; then
            echo ""
            echo "✅ 로그인되었습니다. 이 창을 닫고 ⌘\\\\ 를 누른 뒤 마스터 비밀번호를 입력하세요."
        else
            echo ""
            echo "❌ 로그인하지 못했습니다. 위 메시지를 확인하세요."
        fi
        """
    }
}
