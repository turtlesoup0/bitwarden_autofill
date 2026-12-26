import Foundation
import Testing
@testable import BWAutofill

/// 뷰모델이 바깥으로 내보낸 동작 기록 (실제 클립보드는 건드리지 않음)
@MainActor
private final class Recorder {
    var copies: [(text: String, isSecret: Bool)] = []
    var used: [(query: String, itemId: String, siteHost: String?)] = []
    var dismissCount = 0
    var unlockCount = 0
}

@MainActor
private struct Harness {
    let backend = FakeBackend()
    let recorder = Recorder()
    let viewModel: SearchViewModel

    init(
        items: [[String: Any]], query: String = "", isAutomatic: Bool = false, initialItemId: String? = nil, initialSiteHost: String? = nil,
        site: (() async -> String?)? = nil, serving: Bool = true
    ) async {
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        backend.getResponses["/list/object/items"] = Fixture.items(items)
        let api = BitwardenAPI(port: 18087, backend: backend, tokenStore: FakeTokenStore(), serveStartTimeout: 0.5)
        if serving { _ = await api.startServe(sessionToken: "tok") }

        let recorder = recorder
        viewModel = SearchViewModel(
            bitwardenAPI: api,
            initialSearch: query,
            isAutomaticSearch: isAutomatic,
            initialItemId: initialItemId,
            initialSiteHost: initialSiteHost,
            resolveSiteHost: site,
            copy: { recorder.copies.append(($0, $1)) },
            onUsed: { recorder.used.append(($0, $1, $2)) },
            onDismiss: { recorder.dismissCount += 1 },
            onRequestUnlock: { recorder.unlockCount += 1 }
        )
    }

    static func numbered(_ count: Int) -> [[String: Any]] {
        (0..<count).map { Fixture.login("\($0)", name: "item \($0)", username: "user\($0)") }
    }
}

@MainActor
@Suite("검색 패널 선택 이동")
struct SearchSelectionTests {
    // 버그: 목록은 20개만 표시하는데 ↓ 이동은 전체 개수까지 가능 → 화면에 없는 항목이 선택·펼쳐짐
    @Test("결과가 표시 한도(20)보다 많아도 선택은 마지막 표시 항목에서 멈춤")
    func moveDownStopsAtLastVisibleItem() async {
        let vm = await Harness(items: Harness.numbered(25)).viewModel
        await vm.search()
        #expect(vm.items.count == 25)

        for _ in 0..<30 { vm.moveDown() }

        #expect(vm.selectedIndex == SearchViewModel.maxVisibleItems - 1)
        #expect(vm.expandSelected())
        #expect(vm.expandedItemId == vm.visibleItems.last?.id)
    }

    @Test("결과가 한도보다 적으면 실제 개수에서, 위로는 0 에서 멈춤")
    func moveStopsAtEnds() async {
        let vm = await Harness(items: Harness.numbered(3)).viewModel
        await vm.search()

        for _ in 0..<10 { vm.moveDown() }
        #expect(vm.selectedIndex == 2)

        for _ in 0..<10 { vm.moveUp() }
        #expect(vm.selectedIndex == 0)
    }

    @Test("→ 펼치기, ← 접기: 할 일이 없으면 false 를 돌려 커서 이동에 맡김")
    func expandAndCollapse() async {
        let vm = await Harness(items: Harness.numbered(1)).viewModel
        #expect(!vm.expandSelected())
        await vm.search()

        #expect(!vm.collapseSelected())
        #expect(vm.expandSelected())
        #expect(!vm.expandSelected())
        #expect(vm.collapseSelected())
        #expect(vm.expandedItemId == nil)
    }
}

@MainActor
@Suite("검색 패널 열기와 동기화")
struct SearchSyncTests {
    // 버그: 동기화가 끝날 때까지(오프라인이면 최대 5초) 목록이 뜨지 않음
    @Test("동기화가 끝나기 전에 목록을 먼저 표시, 검색어가 없어도 표시")
    func showsItemsBeforeSyncFinishes() async {
        let h = await Harness(items: Harness.numbered(3))
        let vm = h.viewModel
        var countDuringSync: Int?
        var stateDuringSync: SyncState?
        h.backend.onPost = { @MainActor in
            countDuringSync = vm.items.count
            stateDuringSync = vm.syncState
        }

        await vm.open()

        #expect(countDuringSync == 3)
        #expect(stateDuringSync == .syncing)
        #expect(vm.syncState == .idle)
    }

    @Test("동기화 실패 시 목록은 유지하고 실패를 표시")
    func syncFailureIsVisible() async {
        let h = await Harness(items: Harness.numbered(3))
        h.backend.postSucceeds = false

        await h.viewModel.open()

        #expect(h.viewModel.items.count == 3)
        #expect(h.viewModel.syncState == .failed)
    }

    @Test("동기화로 목록 순서가 바뀌어도 선택한 항목을 유지")
    func syncKeepsSelectedItem() async {
        let h = await Harness(items: Harness.numbered(3))
        let vm = h.viewModel
        h.backend.onPost = { @MainActor in
            vm.moveDown()
            _ = vm.expandSelected()
            h.backend.getResponses["/list/object/items"] = Fixture.items(
                [Fixture.login("new", name: "added")] + Harness.numbered(3)
            )
        }

        await vm.open()

        #expect(vm.items.count == 4)
        #expect(vm.visibleItems[vm.selectedIndex].id == "1")
        #expect(vm.expandedItemId == "1")
    }

    @Test("직전에 쓴 항목을 선택한 채로 열기")
    func restoresLastItem() async {
        let vm = await Harness(items: Harness.numbered(3), query: "item", initialItemId: "2").viewModel
        await vm.open()
        #expect(vm.visibleItems[vm.selectedIndex].id == "2")
    }
}

@MainActor
@Suite("키보드 복사")
struct SearchCopyTests {
    @Test("Enter: 비밀번호를 비밀로 복사하고 닫기")
    func copiesPassword() async {
        let h = await Harness(items: Harness.numbered(3), query: "item")
        await h.viewModel.search()
        h.viewModel.moveDown()

        await h.viewModel.copySelected(.password)

        #expect(h.recorder.copies.map(\.text) == ["pw-1"])
        #expect(h.recorder.copies.map(\.isSecret) == [true])
        #expect(h.recorder.used.map(\.itemId) == ["1"])
        #expect(h.recorder.used.map(\.query) == ["item"])
        #expect(h.recorder.dismissCount == 1)
    }

    @Test("⌥Enter: ID 를 복사하고 닫기")
    func copiesUsername() async {
        let h = await Harness(items: Harness.numbered(1))
        await h.viewModel.search()

        await h.viewModel.copySelected(.username)

        #expect(h.recorder.copies.map(\.text) == ["user0"])
        #expect(h.recorder.copies.map(\.isSecret) == [false])
        #expect(h.recorder.dismissCount == 1)
    }

    @Test("검색어 입력 직후 Enter 를 눌러도 이전 결과가 아닌 새 검색어의 항목을 복사")
    func copyWaitsForCurrentQuery() async {
        let h = await Harness(items: [
            Fixture.login("a", name: "alpha"),
            Fixture.login("b", name: "beta"),
        ])
        await h.viewModel.search()

        h.viewModel.query = "beta"
        await h.viewModel.copySelected(.password)

        #expect(h.recorder.copies.map(\.text) == ["pw-b"])
    }

    @Test("값이 없으면 복사하지 않고 패널을 유지한 채 안내")
    func missingValue() async {
        let h = await Harness(items: [Fixture.login("a", name: "no username")])
        await h.viewModel.search()

        await h.viewModel.copySelected(.username)

        #expect(h.recorder.copies.isEmpty)
        #expect(h.recorder.dismissCount == 0)
        #expect(h.viewModel.notice?.isSuccess == false)
    }

    @Test("결과가 없으면 아무 일도 하지 않음")
    func noResults() async {
        let h = await Harness(items: Harness.numbered(1), query: "zzz")
        await h.viewModel.search()
        await h.viewModel.copySelected(.password)
        #expect(h.recorder.copies.isEmpty)
        #expect(h.recorder.dismissCount == 0)
    }

    @Test("잠긴 상태에서 Enter 는 잠금 해제로 이어짐")
    func enterWhileLocked() async {
        let h = await Harness(items: [], serving: false)
        await h.viewModel.search()
        await h.viewModel.copySelected(.password)
        #expect(h.recorder.unlockCount == 1)
    }
}

@MainActor
@Suite("현재 사이트 우선 표시")
struct SearchSiteTests {
    private let items = [
        Fixture.login("a", name: "Alpha", uri: "https://alpha.test/login"),
        Fixture.login("b", name: "Beta", uri: "https://beta.test"),
        Fixture.login("c", name: "Gamma", uri: "https://gamma.test"),
    ]

    @Test("검색어 없이 열면 현재 사이트 항목이 맨 위에 선택됨")
    func siteFirst() async {
        let h = await Harness(items: items, site: { "beta.test" })
        await h.viewModel.open()
        await h.viewModel.copySelected(.password)

        #expect(h.viewModel.visibleItems.map(\.id) == ["b", "a", "c"])
        #expect(h.viewModel.matchedSite == "beta.test")
        #expect(h.recorder.copies.map(\.text) == ["pw-b"])
        #expect(h.recorder.used.first?.siteHost == "beta.test")
    }

    @Test("상위 도메인만 같은 항목도 올리되 정확히 일치하는 항목보다 아래")
    func siblingBelowExact() async {
        let h = await Harness(items: [
            Fixture.login("other", name: "Other", uri: "https://other.test"),
            Fixture.login("sibling", name: "Accounts", uri: "https://accounts.google.com"),
            Fixture.login("parent", name: "Google", uri: "https://google.com"),
            Fixture.login("exact", name: "Mail", uri: "https://mail.google.com"),
        ], site: { "mail.google.com" })
        await h.viewModel.open()
        #expect(h.viewModel.visibleItems.map(\.id) == ["exact", "parent", "sibling", "other"])
    }

    @Test("사이트 확인이 끝나기 전에 Enter 를 눌러도 현재 사이트 항목을 복사", .timeLimit(.minutes(1)))
    func copyWaitsForSite() async {
        let h = await Harness(items: items, site: {
            try? await Task.sleep(nanoseconds: 200_000_000)
            return "gamma.test"
        })
        await h.viewModel.open()
        await h.viewModel.copySelected(.password)
        #expect(h.recorder.copies.map(\.text) == ["pw-c"])
    }

    @Test("그사이 다른 사이트로 옮겼으면 직전 항목과 검색어를 쓰지 않음")
    func otherSiteDropsMemory() async {
        let h = await Harness(items: items, query: "alpha", initialItemId: "a", initialSiteHost: "alpha.test", site: { "beta.test" })
        await h.viewModel.open()
        await h.viewModel.copySelected(.password)
        #expect(h.viewModel.query.isEmpty)
        #expect(h.recorder.copies.map(\.text) == ["pw-b"])
    }

    @Test("같은 사이트면 직전 항목을 이어서 선택")
    func sameSiteKeepsMemory() async {
        let h = await Harness(items: items, initialItemId: "c", initialSiteHost: "alpha.test", site: { "alpha.test" })
        await h.viewModel.open()
        await h.viewModel.copySelected(.password)
        #expect(h.recorder.copies.map(\.text) == ["pw-c"])
    }

    @Test("사용자가 이미 선택을 옮겼으면 그 항목을 유지", .timeLimit(.minutes(1)))
    func keepsUserSelection() async {
        let h = await Harness(items: items, site: {
            try? await Task.sleep(nanoseconds: 200_000_000)
            return "gamma.test"
        })
        let vm = h.viewModel
        await vm.open()
        vm.moveDown()
        #expect(await eventually { vm.siteHost != nil && vm.visibleItems.first?.id == "c" })
        await vm.copySelected(.password)
        #expect(h.recorder.copies.map(\.text) == ["pw-b"])
    }

    @Test("권한 거부 등으로 사이트를 모르면 기존처럼 동작")
    func unknownSite() async {
        let h = await Harness(items: items, initialItemId: "b", site: { nil })
        await h.viewModel.open()
        await h.viewModel.copySelected(.password)
        #expect(h.viewModel.matchedSite == nil)
        #expect(h.recorder.copies.map(\.text) == ["pw-b"])
    }
}

@MainActor
@Suite("자동 입력한 앱 이름으로 결과가 없을 때")
struct AutomaticSearchTests {
    @Test("검색어를 비우고 전체 목록 표시")
    func fallsBackToAll() async {
        let vm = await Harness(items: Harness.numbered(3), query: "slack", isAutomatic: true).viewModel
        await vm.open()
        #expect(vm.query.isEmpty)
        #expect(vm.items.count == 3)
    }

    @Test("결과가 있으면 자동 입력한 검색어를 유지")
    func keepsMatchingQuery() async {
        let items = Harness.numbered(2) + [Fixture.login("s", name: "Slack")]
        let vm = await Harness(items: items, query: "slack", isAutomatic: true).viewModel
        await vm.open()
        #expect(vm.query == "slack")
        #expect(vm.items.map(\.id) == ["s"])
    }

    @Test("직전에 쓴 검색어는 결과가 없어도 유지")
    func keepsRememberedQuery() async {
        let vm = await Harness(items: Harness.numbered(3), query: "slack").viewModel
        await vm.open()
        #expect(vm.query == "slack")
        #expect(vm.items.isEmpty)
    }

    @Test("직접 입력한 검색어는 자동 입력과 같은 말이어도 유지")
    func keepsTypedQuery() async {
        let vm = await Harness(items: Harness.numbered(3), query: "slack", isAutomatic: true).viewModel
        vm.query = "slac"
        vm.query = "slack"
        await vm.search()
        #expect(vm.query == "slack")
        #expect(vm.items.isEmpty)
    }

    @Test("잠긴 상태에서는 검색어를 유지하고 오류 표시")
    func keepsQueryOnError() async {
        let vm = await Harness(items: [], query: "slack", isAutomatic: true, serving: false).viewModel
        await vm.open()
        #expect(vm.query == "slack")
        guard case .error(_, needsUnlock: true) = vm.loadState else {
            Issue.record("잠금 오류가 표시되어야 함")
            return
        }
    }

    @Test("저장된 항목이 하나도 없으면 빈 목록으로 끝남", .timeLimit(.minutes(1)))
    func emptyVault() async {
        for query in ["slack", ""] {
            let vm = await Harness(items: [], query: query, isAutomatic: true).viewModel
            await vm.open()
            #expect(vm.query.isEmpty)
            #expect(vm.items.isEmpty)
        }
    }

    @Test("목록이 뜨기 전에 누른 Enter 로 전체 목록의 첫 항목을 복사하지 않음")
    func earlyEnterCopiesNothing() async {
        let h = await Harness(items: Harness.numbered(3), query: "slack", isAutomatic: true)
        await h.viewModel.copySelected(.password)
        #expect(h.recorder.copies.isEmpty)
        #expect(h.recorder.dismissCount == 0)
        #expect(h.viewModel.items.count == 3)
    }
}

@MainActor
@Suite("인증 코드 복사")
struct SearchTOTPTests {
    private func item() -> [String: Any] {
        ["id": "a", "type": 1, "name": "A", "login": ["password": "pw", "totp": "SECRETSEED"]]
    }

    @Test("⇧Enter: 코드를 받아 비밀로 복사하고 닫기")
    func copiesCode() async {
        let h = await Harness(items: [item()])
        h.backend.getResponses["/object/totp/a"] = Data(#"{"success":true,"data":{"object":"string","data":"123456"}}"#.utf8)
        await h.viewModel.search()
        await h.viewModel.copySelected(.totp)
        #expect(h.recorder.copies.map(\.text) == ["123456"])
        #expect(h.recorder.copies.map(\.isSecret) == [true])
        #expect(h.recorder.dismissCount == 1)
    }

    @Test("코드를 받지 못하면 시드를 복사하지 않고 안내")
    func failure() async {
        let h = await Harness(items: [item()])
        await h.viewModel.search()
        await h.viewModel.copySelected(.totp)
        #expect(h.recorder.copies.isEmpty)
        #expect(h.recorder.dismissCount == 0)
        #expect(h.viewModel.notice?.isSuccess == false)
    }
}

@Suite("사이트 주소 비교")
struct BrowserSiteTests {
    @Test("주소에서 호스트 추출", arguments: [
        ("https://www.GitHub.com/login?a=1", "github.com"),
        ("github.com", "github.com"),
        ("http://localhost:3000/x", "localhost"),
        ("androidapp://com.example.app", nil),
        ("chrome://settings", nil),
        ("", nil),
    ] as [(String, String?)])
    func hosts(uri: String, expected: String?) {
        #expect(BrowserSite.host(from: uri) == expected)
    }

    @Test("같은 호스트 > 상위·하위 도메인 > 상위 도메인만 같음 > 무관", arguments: [
        ("naver.com", "naver.com", 3),
        ("naver.com", "nid.naver.com", 2),
        ("nid.naver.com", "naver.com", 2),
        ("accounts.google.com", "mail.google.com", 1),
        ("a.b.google.com", "mail.google.com", 1),
        ("login.shop.co.kr", "www2.shop.co.kr", 1),
        ("a.me.github.io", "b.me.github.io", 1),
        ("evil-naver.com", "naver.com", 0),
        ("naver.com.evil.test", "naver.com", 0),
        ("com", "naver.com", 0),
    ])
    func scores(item: String, page: String, expected: Int) {
        #expect(BrowserSite.score(itemHost: item, pageHost: page) == expected)
    }

    @Test("공용 도메인만 같거나 IP 주소면 다른 사이트", arguments: [
        ("a.co.kr", "b.co.kr"),
        ("a.co.uk", "b.co.uk"),
        ("a.github.io", "b.github.io"),
        ("a.vercel.app", "b.vercel.app"),
        ("github.io", "a.github.io"),
        ("co.kr", "a.co.kr"),
        ("192.168.0.1", "10.0.0.1"),
        ("192.168.0.1", "10.168.0.1"),
        ("localhost", "naver.com"),
    ])
    func publicSuffixes(item: String, page: String) {
        #expect(BrowserSite.score(itemHost: item, pageHost: page) == 0)
        #expect(BrowserSite.score(itemHost: page, pageHost: item) == 0)
    }

    @Test("공용 도메인 자체도 정확히 같으면 같은 호스트")
    func exactPublicSuffix() {
        #expect(BrowserSite.score(itemHost: "github.io", pageHost: "github.io") == 3)
    }

    @Test("지원하지 않는 앱은 확인하지 않음")
    func unsupported() async {
        let backend = FakeBackend()
        #expect(await BrowserSite.currentHost(bundleId: "com.apple.mail", backend: backend) == nil)
        #expect(backend.cliCalls.isEmpty)
    }

    @Test("osascript 결과 해석, 실패와 내부 페이지는 nil", arguments: [
        ("https://nid.naver.com/x\n", Int32(0), "nid.naver.com"),
        ("about:blank\n", Int32(0), nil),
        ("", Int32(1), nil),
    ] as [(String, Int32, String?)])
    func currentHost(output: String, exitCode: Int32, expected: String?) async {
        let backend = FakeBackend()
        backend.cliResults["-e"] = CLIResult(stdout: output, stderr: "", exitCode: exitCode)
        #expect(await BrowserSite.currentHost(bundleId: "com.apple.Safari", backend: backend) == expected)
    }
}

@Suite("직전 항목 기억")
struct PanelMemoryTests {
    private let memory = PanelMemory(query: "git", itemId: "1", bundleId: "com.apple.Safari", siteHost: nil, date: Date(timeIntervalSince1970: 1000))

    @Test("같은 앱에서 2분 안에 다시 열 때만 유효")
    func validity() {
        #expect(memory.isValid(for: "com.apple.Safari", now: Date(timeIntervalSince1970: 1119)))
        #expect(!memory.isValid(for: "com.apple.Safari", now: Date(timeIntervalSince1970: 1121)))
        #expect(!memory.isValid(for: "com.google.Chrome", now: Date(timeIntervalSince1970: 1001)))
        #expect(!memory.isValid(for: nil, now: Date(timeIntervalSince1970: 1001)))
    }
}
