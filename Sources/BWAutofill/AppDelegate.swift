import AppKit
import ServiceManagement
import SwiftUI

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var hotkeyManager: HotkeyManager?
    private var bwAPI: BitwardenAPI?
    private var searchPanelController: SearchPanelController?
    private var autoLockMonitor: AutoLockMonitor?
    /// 단축키나 메뉴를 쓰기 직전에 사용하던 앱
    private var callerApp: NSRunningApplication?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        setupStatusBar()

        let api = BitwardenAPI()
        bwAPI = api
        searchPanelController = SearchPanelController(
            bitwardenAPI: api,
            onRequestUnlock: { [weak self] in
                self?.unlockVaultMenu()
            }
        )
        hotkeyManager = HotkeyManager { [weak self] in
            self?.handleHotkey()
        }
        let registered = hotkeyManager?.register() ?? false
        applyHotkeyRegistrationResult(registered)

        // Keychain에서 세션 복원 → bw serve 자동 시작 (stale 토큰은 resumeSession이 폐기)
        Task {
            let notice = Task {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if !Task.isCancelled, await api.isWaitingForKeychain { setStatusText("키체인 응답 대기 중") }
            }
            _ = await api.resumeSession()
            notice.cancel()
            await updateStatus()
        }

        autoLockMonitor = AutoLockMonitor { [weak self] in
            Log.notice("화면 잠금 또는 잠자기 — Vault 자동 잠금")
            self?.lockVault()
        }
        Log.notice("앱 시작")
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 클립보드에 우리가 복사한 내용이 남아 있으면 먼저 제거 (비밀번호 유출 방지)
        SecurityManager.clearClipboardIfOurs()

        guard let api = bwAPI else { return .terminateNow }
        Task { @MainActor in
            await api.stopServe()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "key.fill", accessibilityDescription: "BW Autofill")
        }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "BW Autofill", action: nil, keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())

        let statusMenuItem = NSMenuItem(title: "상태: 초기화 중...", action: nil, keyEquivalent: "")
        statusMenuItem.tag = 100
        menu.addItem(statusMenuItem)

        menu.addItem(NSMenuItem.separator())

        let loginItem = NSMenuItem(title: "Bitwarden 로그인", action: #selector(loginVaultMenu), keyEquivalent: "i")
        loginItem.target = self
        menu.addItem(loginItem)

        let unlockItem = NSMenuItem(title: "Vault 잠금해제", action: #selector(unlockVaultMenu), keyEquivalent: "u")
        unlockItem.target = self
        menu.addItem(unlockItem)

        menu.addItem(NSMenuItem.separator())

        let lockItem = NSMenuItem(title: "Vault 잠금", action: #selector(lockVault), keyEquivalent: "l")
        lockItem.target = self
        menu.addItem(lockItem)

        menu.addItem(NSMenuItem.separator())

        let autoLockItem = NSMenuItem(title: "화면 잠금·잠자기 때 자동 잠금", action: #selector(toggleAutoLock), keyEquivalent: "")
        autoLockItem.target = self
        autoLockItem.tag = 103
        menu.addItem(autoLockItem)

        let launchItem = NSMenuItem(title: "로그인 시 자동 시작", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchItem.target = self
        launchItem.tag = 102
        menu.addItem(launchItem)

        let updateItem = NSMenuItem(title: "업데이트 실행…", action: #selector(runUpdateMenu), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "종료", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        menu.delegate = self
        statusItem?.menu = menu
    }

    /// 핫키 등록 결과를 UI에 반영
    private func applyHotkeyRegistrationResult(_ success: Bool) {
        guard !success else { return }

        statusItem?.button?.image = NSImage(
            systemSymbolName: "key.slash",
            accessibilityDescription: "BW Autofill (단축키 등록 실패)"
        )

        guard let menu = statusItem?.menu, menu.item(withTag: 101) == nil else { return }
        let warningItem = NSMenuItem(
            title: "⚠️ 단축키 등록 실패 — ⌘\\ 이 다른 앱에서 사용 중",
            action: nil,
            keyEquivalent: ""
        )
        warningItem.tag = 101
        // 상태 메뉴(tag 100) 바로 아래 삽입
        let statusIndex = menu.indexOfItem(withTag: 100)
        let insertIndex = statusIndex >= 0 ? statusIndex + 1 : 3
        menu.insertItem(warningItem, at: insertIndex)
    }

    private func updateStatus() async {
        guard let api = bwAPI else { return }
        setStatusText(await api.getStatus().displayText)
    }

    private func setStatusText(_ text: String) {
        statusItem?.menu?.item(withTag: 100)?.title = "상태: \(text)"
    }

    // MARK: - 로그인 (터미널 안내)

    @objc private func loginVaultMenu() {
        showLoginGuide()
    }

    private func showLoginGuide() {
        let alert = NSAlert()
        alert.messageText = "Bitwarden 로그인 필요"
        alert.informativeText = "Bitwarden CLI가 로그아웃된 상태입니다. 터미널에서 이메일, 마스터 비밀번호, 2단계 인증을 입력해 로그인하세요.\n\n로그인한 뒤 ⌘\\ 를 누르면 됩니다."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "터미널에서 로그인")
        alert.addButton(withTitle: "취소")

        bringToFront()
        guard alert.runModal() == .alertFirstButtonReturn, let api = bwAPI else { return }
        do {
            try TerminalCommand.open(script: TerminalCommand.loginScript(bwPath: api.bwPath), name: "bw-autofill-login")
        } catch {
            showAlert(title: "터미널을 열 수 없음", message: error.localizedDescription)
        }
    }

    // MARK: - 잠금 해제

    @objc private func unlockVaultMenu() {
        captureCallerApp()
        runVaultFlow { [weak self] in
            await self?.unlockVaultAndShowPanel()
        }
    }

    /// 마스터 비밀번호 입력 → 잠금 해제 + serve 기동 → 성공 시에만 검색 패널
    private func unlockVaultAndShowPanel() async {
        guard let api = bwAPI else { return }

        guard let password = promptText(
            message: "Bitwarden 마스터 비밀번호를 입력하세요",
            info: nil,
            placeholder: "",
            secure: true
        ), !password.isEmpty else { return }

        setStatusText("잠금 해제 중...")
        let error = await api.unlockAndServe(password: password)
        await updateStatus()
        if let error {
            // 화면 잠금 등으로 취소된 것이므로 돌아왔을 때 오류 창을 남기지 않음
            if error == .interrupted { return }
            if error == .notLoggedIn {
                showLoginGuide()
                return
            }
            showAlert(title: "잠금 해제 실패", message: error.errorDescription ?? "알 수 없는 오류")
            // 오타는 바로 다시 입력할 수 있게 함
            if error == .wrongPassword { await unlockVaultAndShowPanel() }
            return
        }
        showSearchPanel()
    }

    /// 잠금 해제 · 세션 복원 흐름 중복 실행 방지 (단축키 연타, 메뉴 동시 클릭)
    private var isVaultFlowRunning = false

    private func runVaultFlow(_ flow: @escaping @MainActor () async -> Void) {
        guard !isVaultFlowRunning else { return }
        isVaultFlowRunning = true
        Task {
            await flow()
            isVaultFlowRunning = false
        }
    }

    @objc private func lockVault() {
        searchPanelController?.hide()
        SecurityManager.clearClipboardIfOurs()
        Task {
            guard let api = bwAPI else { return }
            await api.lock()
            await updateStatus()
        }
    }

    @objc private func quitApp() {
        // applicationShouldTerminate가 stopServe를 담당
        NSApp.terminate(nil)
    }

    // MARK: - 핫키 핸들러

    private func handleHotkey() {
        guard let api = bwAPI else { return }
        captureCallerApp()

        Task {
            // 확인 창이 가려져 있으면 단축키가 고장 난 것처럼 보이므로 이유를 안내
            if await api.isWaitingForKeychain {
                showKeychainWaitingAlert()
            } else {
                resumeAndShowPanel(api)
            }
        }
    }

    private var isKeychainAlertVisible = false

    private func showKeychainWaitingAlert() {
        guard !isKeychainAlertVisible else { return }
        isKeychainAlertVisible = true
        defer { isKeychainAlertVisible = false }
        showAlert(
            title: "키체인 확인 창에 응답해 주세요",
            message: "저장된 Bitwarden 세션을 읽으려면 macOS 키체인 확인이 필요합니다. 창이 다른 창 뒤에 가려져 있을 수 있습니다."
        )
    }

    private func resumeAndShowPanel(_ api: BitwardenAPI) {
        runVaultFlow { [weak self] in
            guard let self else { return }

            switch await api.resumeSession() {
            case .unlocked:
                self.showSearchPanel()
                return
            case .serveFailed:
                // 토큰은 유효할 수 있으므로 비밀번호를 다시 묻지 않고 원인만 안내
                self.showAlert(
                    title: "Vault 연결 실패",
                    message: UnlockError.serveFailed.errorDescription ?? ""
                )
                await self.updateStatus()
                return
            case .notLoggedIn:
                await self.updateStatus()
                self.showLoginGuide()
                return
            case .noToken, .tokenExpired:
                break
            }

            // 토큰이 없거나 만료된 경우
            switch await api.getStatus() {
            case .unauthenticated:
                self.showLoginGuide()
            case .locked, .unlocked:
                await self.unlockVaultAndShowPanel()
            case .unknown:
                self.showAlert(
                    title: "Bitwarden 상태 확인 실패",
                    message: "bw CLI가 응답하지 않았습니다. 잠시 후 다시 시도하세요. 반복되면 터미널에서 bw status가 동작하는지 확인하세요."
                )
            }
        }
    }

    // MARK: - 검색 패널

    private func showSearchPanel() {
        searchPanelController?.show(caller: callerApp)
    }

    /// 우리 앱이 앞에 있을 때(비밀번호 입력 직후 등)는 직전에 기억한 앱을 유지
    private func captureCallerApp() {
        guard let app = NSWorkspace.shared.frontmostApplication, app != .current else { return }
        callerApp = app
    }

    // MARK: - UI 헬퍼

    private func promptText(message: String, info: String?, placeholder: String, secure: Bool) -> String? {
        let alert = NSAlert()
        alert.messageText = message
        if let info = info {
            alert.informativeText = info
        }
        alert.alertStyle = .informational
        alert.addButton(withTitle: "확인")
        alert.addButton(withTitle: "취소")

        let input: NSTextField
        if secure {
            input = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        } else {
            input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        }
        input.placeholderString = placeholder
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        // 메뉴바 전용(accessory) 앱은 비활성 상태라 입력창이 키 윈도우가 되지 못하면
        // 입력(마스터 비밀번호)이 이전 앱으로 들어갈 수 있음 → 모달 전에 활성화
        bringToFront()
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return nil }
        return input.stringValue
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        bringToFront()
        alert.runModal()
    }

    /// 모달 다이얼로그가 키 입력을 받도록 앱 활성화
    private func bringToFront() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // MARK: - 메뉴 상태와 자동 시작

    /// 시스템 설정에서 바꿨을 수도 있으므로 메뉴를 열 때마다 실제 상태를 표시
    func menuWillOpen(_ menu: NSMenu) {
        let state: NSControl.StateValue
        switch SMAppService.mainApp.status {
        case .enabled: state = .on
        case .requiresApproval: state = .mixed
        default: state = .off
        }
        menu.item(withTag: 102)?.state = state
        menu.item(withTag: 103)?.state = autoLockMonitor?.isEnabled == true ? .on : .off
    }

    @objc private func toggleAutoLock() {
        autoLockMonitor?.isEnabled.toggle()
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled:
                try service.unregister()
            case .requiresApproval:
                SMAppService.openSystemSettingsLoginItems()
            default:
                try service.register()
                if service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
        } catch {
            showAlert(title: "자동 시작 설정 실패", message: error.localizedDescription)
        }
    }

    // MARK: - 업데이트

    @objc private func runUpdateMenu() {
        UpdateRunner(showAlert: { [weak self] title, message in
            self?.showAlert(title: title, message: message)
        }).run()
    }
}
