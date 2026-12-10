import ServiceManagement

/// ログイン項目としての登録の状態。
enum LoginItemState: Sendable, Equatable {
    case enabled
    /// 登録はしたが、システム設定で利用者の許可を待っている。
    case requiresApproval
    case disabled
}

/// ログイン時の自動起動。macOS の「ログイン項目」にこのアプリ自身を登録する。
enum LoginItem {
    static var state: LoginItemState {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        default: return .disabled
        }
    }

    /// 切り替える。うまくいかなかったときは、利用者に見せる文を返す。
    static func setEnabled(_ isEnabled: Bool) -> String? {
        do {
            if isEnabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            return "ログイン時の自動起動を切り替えられませんでした: \(error.localizedDescription)"
        }
        if isEnabled, state == .requiresApproval {
            return "システム設定の「ログイン項目」で LidAwake を許可してください"
        }
        return nil
    }

    /// 許可は利用者にしか出せないので、システム設定の「ログイン項目」を開く。
    static func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
