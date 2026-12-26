import AppKit
import SwiftUI

struct SearchView: View {
    @ObservedObject var viewModel: SearchViewModel

    var body: some View {
        VStack(spacing: 0) {
            SearchInputView(
                query: $viewModel.query,
                onCopy: { field in Task { await viewModel.copySelected(field) } },
                onMoveUp: { viewModel.moveUp() },
                onMoveDown: { viewModel.moveDown() },
                onExpand: { viewModel.expandSelected() },
                onCollapse: { viewModel.collapseSelected() },
                onEscape: { viewModel.dismiss() }
            )
            .padding(12)

            Divider()

            if let notice = viewModel.notice {
                NoticeBar(notice: notice)
            }

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            // 보여 줄 목록이 없으면 본문의 오류 안내로 충분하므로 동기화 실패는 표시하지 않음
            FooterBar(syncState: viewModel.syncState == .failed && viewModel.items.isEmpty ? .idle : viewModel.syncState)
        }
        .frame(width: 420, height: 360)
        .background(VisualEffectView(material: .hudWindow, blendingMode: .behindWindow))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .animation(.easeInOut(duration: 0.15), value: viewModel.notice)
        .animation(.easeInOut(duration: 0.15), value: viewModel.expandedItemId)
    }

    @ViewBuilder
    private var content: some View {
        switch viewModel.loadState {
        case .idle, .loading:
            ProgressView()
        case .error(let message, let needsUnlock):
            ErrorView(message: message, needsUnlock: needsUnlock) { viewModel.requestUnlock() }
        case .loaded(let items) where items.isEmpty:
            Text(viewModel.query.isEmpty ? "저장된 로그인 항목이 없습니다" : "결과 없음")
                .foregroundColor(.secondary)
        case .loaded:
            itemList
        }
    }

    private var itemList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    if let site = viewModel.matchedSite {
                        Text("현재 사이트: \(site)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 2)
                    }
                    ForEach(Array(viewModel.visibleItems.enumerated()), id: \.element.id) { idx, item in
                        ItemRow(
                            item: item,
                            isSelected: idx == viewModel.selectedIndex,
                            isExpanded: viewModel.expandedItemId == item.id,
                            onTap: { viewModel.toggle(at: idx) },
                            onCopy: { field in Task { await viewModel.copyValue(field, of: item) } }
                        )
                    }
                    if viewModel.items.count > viewModel.visibleItems.count {
                        Text("외 \(viewModel.items.count - viewModel.visibleItems.count)개 — 검색어를 입력해 좁혀 보세요")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .padding(.vertical, 6)
                    }
                }
                .padding(8)
            }
            .onChange(of: viewModel.selectedIndex) { newIndex in
                guard viewModel.visibleItems.indices.contains(newIndex) else { return }
                proxy.scrollTo(viewModel.visibleItems[newIndex].id, anchor: .center)
            }
        }
    }
}

/// 복사 결과 안내
private struct NoticeBar: View {
    let notice: Notice

    private var color: Color { notice.isSuccess ? .green : .orange }

    var body: some View {
        HStack {
            Image(systemName: notice.isSuccess ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundColor(color)
            Text(notice.text)
                .font(.system(size: 12, weight: .medium))
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(color.opacity(0.1))
        .transition(.opacity)
    }
}

private struct ErrorView: View {
    let message: String
    let needsUnlock: Bool
    let onUnlock: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: needsUnlock ? "lock.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 24))
                .foregroundColor(needsUnlock ? .accentColor : .orange)
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .multilineTextAlignment(.center)
            if needsUnlock {
                Button(action: onUnlock) {
                    Text("잠금 해제")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Text("⌘R 로 재시도")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
        }
        .padding()
    }
}

/// 단축키 안내 + 동기화 상태
private struct FooterBar: View {
    let syncState: SyncState

    var body: some View {
        HStack(spacing: 6) {
            switch syncState {
            case .idle:
                Text("↵ 비밀번호   ⌥↵ ID   ⇧↵ 인증 코드   → 펼치기")
                Spacer()
                Text("⌘R 동기화")
            case .syncing:
                Text("↵ 비밀번호   ⌥↵ ID   ⇧↵ 인증 코드   → 펼치기")
                Spacer()
                Text("동기화 중…")
            case .failed:
                Image(systemName: "wifi.exclamationmark")
                    .foregroundColor(.orange)
                Text("동기화 실패 — 이전 데이터를 표시합니다")
                Spacer()
                Text("⌘R 재시도")
            }
        }
        .font(.system(size: 11))
        .foregroundColor(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

struct SearchInputView: NSViewRepresentable {
    @Binding var query: String
    let onCopy: (CopyField) -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    /// 처리했으면 true, false 면 커서 이동으로 넘김
    let onExpand: () -> Bool
    let onCollapse: () -> Bool
    let onEscape: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = "검색..."
        field.isBordered = false
        field.backgroundColor = .clear
        field.font = .systemFont(ofSize: 18, weight: .light)
        field.focusRingType = .none
        field.delegate = context.coordinator

        DispatchQueue.main.async {
            field.window?.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        if nsView.stringValue != query {
            nsView.stringValue = query
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject, NSTextFieldDelegate {
        let parent: SearchInputView

        init(_ parent: SearchInputView) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            if let field = obj.object as? NSTextField {
                parent.query = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                // ⌥Enter 가 이 셀렉터로 오는 키 바인딩도 있어 수정키를 함께 확인
                let modifiers = NSApp.currentEvent?.modifierFlags ?? []
                if modifiers.contains(.option) {
                    parent.onCopy(.username)
                } else if modifiers.contains(.shift) {
                    parent.onCopy(.totp)
                } else {
                    parent.onCopy(.password)
                }
                return true
            case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                parent.onCopy(.username)
                return true
            case #selector(NSResponder.moveRight(_:)):
                // 커서가 검색어 끝에 있을 때만 펼치기로 사용
                let isAtEnd = NSMaxRange(textView.selectedRange()) == (textView.string as NSString).length
                return isAtEnd && parent.onExpand()
            case #selector(NSResponder.moveLeft(_:)):
                return parent.onCollapse()
            case #selector(NSResponder.moveUp(_:)):
                parent.onMoveUp()
                return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onMoveDown()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onEscape()
                return true
            default:
                return false
            }
        }
    }
}

struct ItemRow: View {
    let item: VaultItem
    let isSelected: Bool
    let isExpanded: Bool
    let onTap: () -> Void
    let onCopy: (CopyField) -> Void

    var body: some View {
        VStack(spacing: 0) {
            // 항목 헤더
            HStack(spacing: 10) {
                Image(systemName: "globe")
                    .font(.system(size: 16))
                    .foregroundColor(.secondary)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(1)

                    if let username = item.username {
                        Text(username)
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .onTapGesture { onTap() }

            // 펼쳐진 상태: 복사 버튼들
            if isExpanded {
                VStack(spacing: 4) {
                    if CopyField.username.isAvailable(in: item), let username = item.username {
                        CopyButton(label: CopyField.username.label, value: username) { onCopy(.username) }
                    }
                    if CopyField.password.isAvailable(in: item) {
                        CopyButton(label: CopyField.password.label, value: "••••••••") { onCopy(.password) }
                    }
                    if CopyField.totp.isAvailable(in: item) {
                        CopyButton(label: CopyField.totp.label, value: "••••••") { onCopy(.totp) }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
                .padding(.leading, 34)
            }
        }
        .background(isSelected ? Color.accentColor.opacity(0.2) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

struct CopyButton: View {
    let label: String
    let value: String
    let onCopy: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)
                .frame(width: 60, alignment: .leading)

            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.primary)
                .lineLimit(1)

            Spacer()

            Image(systemName: "doc.on.doc")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .contentShape(Rectangle())
        .onTapGesture { onCopy() }
    }
}

/// macOS 블러 배경 효과
struct VisualEffectView: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
