import AppKit

/// 화면 잠금 · 잠자기 때 Vault 자동 잠금
@MainActor
final class AutoLockMonitor: NSObject {
    nonisolated static let screenLocked = Notification.Name("com.apple.screenIsLocked")
    nonisolated static let willSleep = NSWorkspace.willSleepNotification
    private static let enabledKey = "autoLockEnabled"

    private let defaults: UserDefaults
    private let onLock: () -> Void

    /// 기본값은 켜짐
    var isEnabled: Bool {
        get { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Self.enabledKey) }
    }

    init(
        defaults: UserDefaults = .standard,
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        screenLockCenter: NotificationCenter = DistributedNotificationCenter.default(),
        onLock: @escaping () -> Void
    ) {
        self.defaults = defaults
        self.onLock = onLock
        super.init()
        workspaceCenter.addObserver(self, selector: #selector(lockIfEnabled), name: Self.willSleep, object: nil)
        if let distributed = screenLockCenter as? DistributedNotificationCenter {
            // 기본 방식은 앱이 비활성일 때 전달이 미뤄질 수 있음 (메뉴바 앱은 거의 항상 비활성)
            distributed.addObserver(
                self, selector: #selector(lockIfEnabled), name: Self.screenLocked, object: nil,
                suspensionBehavior: .deliverImmediately
            )
        } else {
            screenLockCenter.addObserver(self, selector: #selector(lockIfEnabled), name: Self.screenLocked, object: nil)
        }
    }

    /// 두 알림 모두 메인 스레드로 전달됨
    @objc private func lockIfEnabled() {
        if isEnabled { onLock() }
    }
}
