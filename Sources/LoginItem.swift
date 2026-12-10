import ServiceManagement

/// ログイン時の自動起動。macOS の「ログイン項目」にこのアプリ自身を登録する。
enum LoginItem {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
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
        if isEnabled, SMAppService.mainApp.status == .requiresApproval {
            return "システム設定の「ログイン項目」で LidAwake を許可してください"
        }
        return nil
    }
}
