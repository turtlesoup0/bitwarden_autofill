import AppKit
import SwiftUI
import Testing
@testable import BWAutofill

/// 실제 화면을 그려 확인 (뷰모델의 목록이 맞아도 화면에 이전 행이 남을 수 있음)
@MainActor
@Suite("검색 화면 표시", .serialized)
struct SearchViewRenderTests {
    private func makePanel(query: String) async -> (SearchViewModel, NSWindow) {
        _ = NSApplication.shared
        let backend = FakeBackend()
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        backend.getResponses["/list/object/items"] = Fixture.items(
            ["Alpha", "Beta", "Gamma", "Google", "GitHub", "Naver"].map { Fixture.login($0, name: $0) }
                + (0..<12).map { Fixture.login("i\($0)", name: "item \($0)") }
        )
        let api = BitwardenAPI(port: 18087, backend: backend, tokenStore: FakeTokenStore(), serveStartTimeout: 0.5)
        _ = await api.startServe(sessionToken: "tok")
        let vm = SearchViewModel(
            bitwardenAPI: api, initialSearch: query, copy: { _, _ in }, onDismiss: {}, onRequestUnlock: {}
        )
        let window = NSWindow(
            contentRect: NSRect(x: -3000, y: -3000, width: 420, height: 360),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SearchView(viewModel: vm))
        window.orderFrontRegardless()
        await vm.search()
        return (vm, window)
    }

    /// 입력창과 하단 안내를 뺀 목록 영역의 픽셀
    private func listPixels(_ window: NSWindow) async throws -> Data {
        try await Task.sleep(nanoseconds: 500_000_000)
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        let rect = NSRect(x: 0, y: 50, width: 420, height: 270)
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: rect))
        view.cacheDisplay(in: rect, to: rep)
        return try #require(rep.tiffRepresentation)
    }

    @Test("검색어를 바꾸면 화면의 행도 새 결과로 바뀜", arguments: ["naver", "g"])
    func rowsFollowQuery(query: String) async throws {
        let (changed, changedWindow) = await makePanel(query: "")
        let (_, freshWindow) = await makePanel(query: query)
        defer { changedWindow.close(); freshWindow.close() }
        let before = try await listPixels(changedWindow)
        changed.query = query
        await changed.search()
        let after = try await listPixels(changedWindow)
        #expect(after != before)
        #expect(try await listPixels(freshWindow) == after)
    }

    @Test("화면 밖 항목을 선택하면 그 항목까지 스크롤")
    func scrollsToSelection() async throws {
        let (vm, window) = await makePanel(query: "")
        defer { window.close() }
        let before = try await listPixels(window)
        for _ in 0..<15 { vm.moveDown() }
        let after = try await listPixels(window)
        #expect(after != before)
        let scroll = try #require(findScrollView(in: window.contentView))
        #expect(scroll.contentView.bounds.origin.y > 0)
    }

    private func findScrollView(in view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { findScrollView(in: $0) }.first
    }
}
