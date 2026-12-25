import Foundation

enum LoadState {
    case idle
    case loading
    case loaded([VaultItem])
    /// 에러 메시지 + 잠금해제로 복구 가능한지 여부
    case error(message: String, needsUnlock: Bool)
}

/// 클라우드 동기화 상태 (목록 표시와 별개로 진행)
enum SyncState {
    case idle
    case syncing
    case failed
}

/// 복사할 필드
enum CopyField {
    case username
    case password

    var label: String {
        switch self {
        case .username: return "ID"
        case .password: return "비밀번호"
        }
    }

    var isSecret: Bool { self == .password }

    func value(in item: VaultItem) -> String? {
        let value = self == .username ? item.username : item.password
        return value?.isEmpty == false ? value : nil
    }
}

/// 패널 상단에 잠깐 표시하는 안내
struct Notice: Equatable {
    let text: String
    let isSuccess: Bool
}

@MainActor
class SearchViewModel: ObservableObject {
    @Published var query: String {
        didSet { if query != oldValue { debounceSearch() } }
    }
    @Published private(set) var loadState: LoadState = .idle
    @Published private(set) var syncState: SyncState = .idle
    @Published private(set) var selectedIndex = 0
    @Published private(set) var expandedItemId: String?
    @Published private(set) var notice: Notice?

    /// 목록에 표시하는 최대 항목 수
    static let maxVisibleItems = 20

    var items: [VaultItem] {
        if case .loaded(let items) = loadState { return items }
        return []
    }

    /// 화면에 표시되는 항목 (선택 이동 · 복사도 이 범위 안에서만 동작)
    var visibleItems: [VaultItem] {
        Array(items.prefix(Self.maxVisibleItems))
    }

    private var selectedItem: VaultItem? {
        let visible = visibleItems
        return visible.indices.contains(selectedIndex) ? visible[selectedIndex] : nil
    }

    private let bitwardenAPI: BitwardenAPI
    private let initialItemId: String?
    private let copy: (_ text: String, _ isSecret: Bool) -> Void
    private let onUsed: (_ query: String, _ itemId: String) -> Void
    private let onDismiss: () -> Void
    private let onRequestUnlock: () -> Void

    private var searchTask: Task<Void, Never>?
    /// 가장 최근에 시작한 조회 번호. 늦게 도착한 이전 조회 결과를 버리는 데 사용
    private var loadGeneration = 0
    /// 현재 loadState 를 만든 검색어
    private var loadedQuery: String?

    init(
        bitwardenAPI: BitwardenAPI,
        initialSearch: String,
        initialItemId: String? = nil,
        copy: @escaping (_ text: String, _ isSecret: Bool) -> Void = {
            SecurityManager.secureClipboard(text: $0, concealed: $1)
        },
        onUsed: @escaping (_ query: String, _ itemId: String) -> Void = { _, _ in },
        onDismiss: @escaping () -> Void,
        onRequestUnlock: @escaping () -> Void
    ) {
        self.query = initialSearch
        self.bitwardenAPI = bitwardenAPI
        self.initialItemId = initialItemId
        self.copy = copy
        self.onUsed = onUsed
        self.onDismiss = onDismiss
        self.onRequestUnlock = onRequestUnlock
    }

    // MARK: - 조회와 동기화

    /// 패널이 열릴 때: 가진 목록을 먼저 표시하고 동기화는 그 뒤에 진행
    func open() async {
        await search()
        if let index = visibleItems.firstIndex(where: { $0.id == initialItemId }) {
            selectedIndex = index
        }
        await sync()
    }

    func refresh() {
        Task { await sync() }
    }

    func sync() async {
        guard syncState != .syncing else { return }
        syncState = .syncing
        let succeeded = await bitwardenAPI.sync()
        syncState = succeeded ? .idle : .failed
        // 실패해도 조회는 다시 시도 (로컬 serve 의 일시적 오류 복구)
        await load(keepingSelection: true)
    }

    func search() async {
        await load(keepingSelection: false)
    }

    private func debounceSearch() {
        searchTask?.cancel()
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            await search()
        }
    }

    private func load(keepingSelection: Bool) async {
        loadGeneration += 1
        let generation = loadGeneration
        let currentQuery = query
        // 이미 목록이 있으면 로딩 표시로 깜빡이지 않음
        if case .loaded = loadState {} else { loadState = .loading }

        let newState = await fetch(currentQuery)
        guard generation == loadGeneration else { return }

        let keptItemId = keepingSelection && loadedQuery == currentQuery ? selectedItem?.id : nil
        loadedQuery = currentQuery
        loadState = newState
        selectedIndex = visibleItems.firstIndex { $0.id == keptItemId } ?? 0
        if keptItemId == nil || expandedItemId != selectedItem?.id { expandedItemId = nil }
    }

    private func fetch(_ query: String) async -> LoadState {
        do {
            return .loaded(try await bitwardenAPI.listItems(search: query))
        } catch {
            return .error(
                message: error.localizedDescription,
                needsUnlock: error as? LoadError == .notServing
            )
        }
    }

    // MARK: - 선택

    func moveUp() {
        if selectedIndex > 0 { selectedIndex -= 1 }
    }

    func moveDown() {
        if selectedIndex < visibleItems.count - 1 { selectedIndex += 1 }
    }

    /// 선택 항목 펼치기. 이미 펼쳐져 있거나 항목이 없으면 false
    func expandSelected() -> Bool {
        guard let item = selectedItem, expandedItemId != item.id else { return false }
        expandedItemId = item.id
        return true
    }

    /// 선택 항목 접기. 펼쳐져 있지 않으면 false
    func collapseSelected() -> Bool {
        guard let item = selectedItem, expandedItemId == item.id else { return false }
        expandedItemId = nil
        return true
    }

    /// 마우스 클릭: 선택하면서 펼치기/접기
    func toggle(at index: Int) {
        guard visibleItems.indices.contains(index) else { return }
        selectedIndex = index
        if !expandSelected() { _ = collapseSelected() }
    }

    // MARK: - 복사

    /// 키보드: 선택 항목의 필드를 복사하고 패널 닫기
    func copySelected(_ field: CopyField) async {
        // 입력 직후라 목록이 아직 이전 검색어의 결과라면, 엉뚱한 항목을 복사하지 않도록 새로 조회
        if loadedQuery != query {
            searchTask?.cancel()
            await search()
            guard loadedQuery == query else { return }
        }
        if case .error(_, needsUnlock: true) = loadState {
            requestUnlock()
            return
        }
        guard let item = selectedItem, copyValue(field, of: item) else { return }
        onUsed(query, item.id)
        dismiss()
    }

    /// 필드 복사 + 안내 표시. 값이 없으면 false
    @discardableResult
    func copyValue(_ field: CopyField, of item: VaultItem) -> Bool {
        guard let value = field.value(in: item) else {
            show(Notice(text: "\(field.label) 없음", isSuccess: false))
            return false
        }
        copy(value, field.isSecret)
        show(Notice(text: "\(field.label) 복사됨", isSuccess: true))
        return true
    }

    private func show(_ newNotice: Notice) {
        notice = newNotice
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if notice == newNotice { notice = nil }
        }
    }

    // MARK: - 패널

    /// 잠금 해제 플로우 트리거 (검색 패널 닫고 메뉴 unlock 호출)
    func requestUnlock() {
        onRequestUnlock()
    }

    func dismiss() {
        onDismiss()
    }
}
