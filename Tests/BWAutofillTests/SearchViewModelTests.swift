import Foundation
import Testing
@testable import BWAutofill

/// 뷰모델이 바깥으로 내보낸 동작 기록 (실제 클립보드는 건드리지 않음)
@MainActor
private final class Recorder {
    var copies: [(text: String, isSecret: Bool)] = []
    var used: [(query: String, itemId: String)] = []
    var dismissCount = 0
    var unlockCount = 0
}

@MainActor
private struct Harness {
    let backend = FakeBackend()
    let recorder = Recorder()
    let viewModel: SearchViewModel

    init(items: [[String: Any]], query: String = "", initialItemId: String? = nil, serving: Bool = true) async {
        backend.getResponses["/status"] = Fixture.serveStatus("unlocked")
        backend.getResponses["/list/object/items"] = Fixture.items(items)
        let api = BitwardenAPI(port: 18087, backend: backend, tokenStore: FakeTokenStore(), serveStartTimeout: 0.5)
        if serving { _ = await api.startServe(sessionToken: "tok") }

        let recorder = recorder
        viewModel = SearchViewModel(
            bitwardenAPI: api,
            initialSearch: query,
            initialItemId: initialItemId,
            copy: { recorder.copies.append(($0, $1)) },
            onUsed: { recorder.used.append(($0, $1)) },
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

@Suite("직전 항목 기억")
struct PanelMemoryTests {
    private let memory = PanelMemory(query: "git", itemId: "1", bundleId: "com.apple.Safari", date: Date(timeIntervalSince1970: 1000))

    @Test("같은 앱에서 2분 안에 다시 열 때만 유효")
    func validity() {
        #expect(memory.isValid(for: "com.apple.Safari", now: Date(timeIntervalSince1970: 1119)))
        #expect(!memory.isValid(for: "com.apple.Safari", now: Date(timeIntervalSince1970: 1121)))
        #expect(!memory.isValid(for: "com.google.Chrome", now: Date(timeIntervalSince1970: 1001)))
        #expect(!memory.isValid(for: nil, now: Date(timeIntervalSince1970: 1001)))
    }
}
