import AppKit
import SwiftUI

/// 포커스를 빼앗지 않는 Floating 패널
/// 1Password Quick Access 스타일의 검색 UI
class SearchPanel: NSPanel {
    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 360),
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        // 패널 설정
        isFloatingPanel = true
        level = .floating
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true

        // 항상 키 입력을 받을 수 있도록
        becomesKeyOnlyIfNeeded = false

        // 화면 중앙 상단에 표시
        positionCenter()
    }

    private func positionCenter() {
        guard let screen = NSScreen.main else { return }
        let screenFrame = screen.visibleFrame
        let x = screenFrame.midX - frame.width / 2
        // 화면 상단에서 약간 아래 (1Password 스타일)
        let y = screenFrame.maxY - frame.height - 120
        setFrameOrigin(NSPoint(x: x, y: y))
    }

    // ESC로 닫기
    override func cancelOperation(_ sender: Any?) {
        close()
    }

    // 패널이 key window가 될 수 있도록
    override var canBecomeKey: Bool { true }
}

/// 직전에 쓴 항목. ID 복사 → 붙여넣기 → 다시 열어 비밀번호 복사하는 흐름을 잇기 위해 잠깐 기억
struct PanelMemory {
    let query: String
    let itemId: String
    let bundleId: String
    let date: Date

    static let lifetime: TimeInterval = 120

    func isValid(for bundleId: String?, now: Date = Date()) -> Bool {
        bundleId == self.bundleId && now.timeIntervalSince(date) <= Self.lifetime
    }
}

/// 검색 패널을 관리하는 컨트롤러
@MainActor
class SearchPanelController {
    private var panel: SearchPanel?
    private var keyMonitor: Any?
    private var memory: PanelMemory?
    private let bitwardenAPI: BitwardenAPI
    private let onRequestUnlock: () -> Void

    init(bitwardenAPI: BitwardenAPI, onRequestUnlock: @escaping () -> Void) {
        self.bitwardenAPI = bitwardenAPI
        self.onRequestUnlock = onRequestUnlock
    }

    func show() {
        // 이미 열려있으면 포커스만 다시 줌
        if let panel, panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
            return
        }

        // 현재 앱 컨텍스트 캡처 (패널 표시 전)
        let bundleId = AppContextDetector.frontmostApp()?.bundleIdentifier
        let recent = memory.flatMap { $0.isValid(for: bundleId) ? $0 : nil }
        let initialSearch = recent?.query
            ?? bundleId.flatMap(AppContextDetector.guessServiceName(from:))
            ?? ""

        let viewModel = SearchViewModel(
            bitwardenAPI: bitwardenAPI,
            initialSearch: initialSearch,
            initialItemId: recent?.itemId,
            onUsed: { [weak self] query, itemId in
                guard let bundleId else { return }
                self?.memory = PanelMemory(query: query, itemId: itemId, bundleId: bundleId, date: Date())
            },
            onDismiss: { [weak self] in
                self?.hide()
            },
            onRequestUnlock: { [weak self] in
                self?.hide()
                self?.onRequestUnlock()
            }
        )

        let panel = SearchPanel()
        panel.contentView = NSHostingView(rootView: SearchView(viewModel: viewModel))
        self.panel = panel

        // 키보드 이벤트 모니터 (ESC + Cmd+R)
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak viewModel, weak panel] event in
            // 비밀번호 입력창 등 다른 창의 키 입력은 건드리지 않음
            guard let panel, event.window === panel else { return event }
            if event.keyCode == 53 { // ESC
                self?.hide()
                return nil
            }
            // 한글 입력 상태에서도 동작하도록 문자 대신 R 키의 키코드도 확인
            if event.modifierFlags.contains(.command),
               event.keyCode == 15 || event.charactersIgnoringModifiers == "r" {
                viewModel?.refresh()
                return nil
            }
            return event
        }

        panel.makeKeyAndOrderFront(nil)
        Task { await viewModel.open() }
    }

    func hide() {
        removeKeyMonitor()
        panel?.close()
        panel = nil
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }
}
