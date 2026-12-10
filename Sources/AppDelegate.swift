import AppKit
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let pollInterval: TimeInterval = 30
    private static let lowBatteryPercent = 20
    private static let secondsPerHour: TimeInterval = 3600
    private static let timerChoicesInHours = [1, 2, 4, 8]
    /// 以前の版の設定 (有効か無効かだけ)。新しい設定が無いときの初期値に使う。
    private static let legacyAutoOffOnUnplugKey = "autoOffOnUnplug"
    private static let unplugOffMinutesKey = "unplugOffMinutes"
    private static let unplugOffNever = -1
    private static let unplugOffChoicesInMinutes = [0, 5, 15, 30, 60, 120, 180, 240]
    private static let secondsPerMinute: TimeInterval = 60
    private static let batterySettingsURL = "x-apple.systempreferences:com.apple.Battery-Settings.extension"
    private static let timerHoursKey = "timerHours"
    private static let autoOnWhenPluggedKey = "autoOnWhenPlugged"

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()

    private var status: PowerStatus?
    private var isBusy = false
    private var isMenuOpen = false
    /// 自動 OFF に失敗したら、状態が変わるまで再試行しない。
    private var hasAutoOffFailed = false
    private var message: String?
    private var deadline: Date?
    /// 電源アダプタを抜いたあと、OFF に戻す時刻。抜かれていないときは nil。
    private var unplugDeadline: Date?
    /// 今の ON が手動によるものか。タイマーは手動で ON にしたときだけ働く。
    private var isOnManually = false
    private var pollTimer: Timer?

    private var isOn: Bool { status?.isSleepDisabled ?? false }

    /// 電源アダプタを抜いてから OFF に戻すまでの分数。0 はすぐ、unplugOffNever は戻さない。
    private var unplugOffMinutes: Int {
        get {
            if let minutes = UserDefaults.standard.object(forKey: Self.unplugOffMinutesKey) as? Int {
                return minutes
            }
            let wasEnabled = UserDefaults.standard.object(forKey: Self.legacyAutoOffOnUnplugKey) as? Bool ?? true
            return wasEnabled ? 0 : Self.unplugOffNever
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.unplugOffMinutesKey) }
    }

    private var isAutoOnWhenPluggedEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.autoOnWhenPluggedKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.autoOnWhenPluggedKey) }
    }

    /// 0 は「タイマーなし」。
    private var timerHours: Int {
        get { UserDefaults.standard.integer(forKey: Self.timerHoursKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.timerHoursKey) }
    }

    // MARK: - 起動と終了

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        apply(PowerControl.readStatus())
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    /// ON のまま終了すると設定が残り続けるので、OFF に戻せたときだけ終了する。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard isOn else { return .terminateNow }
        Task { @MainActor in
            await switchSleepDisabled(to: false, allowPrompt: true, reason: nil)
            let isRestored = !isOn
            if !isRestored {
                message = "OFF に戻せなかったため、終了を取りやめました"
                render()
            }
            sender.reply(toApplicationShouldTerminate: isRestored)
        }
        return .terminateLater
    }

    // MARK: - メニューの開閉

    /// 開く直前に最新の状態を読む。開いている間はメニューを作り直さない。
    func menuNeedsUpdate(_ menu: NSMenu) {
        apply(PowerControl.readStatus())
    }

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
    }

    // MARK: - 状態の読み取りと安全装置

    private func refresh() async {
        let latest = await Task.detached { PowerControl.readStatus() }.value
        apply(latest)
    }

    private func apply(_ latest: PowerStatus) {
        let previous = status
        status = latest
        if !latest.isSleepDisabled {
            deadline = nil
            hasAutoOffFailed = false
        } else if previous == nil {
            // 起動した時点で既に ON だった場合、誰が ON にしたかは分からない。
            // 自動 ON が有効で電源につながっているときだけ自動とみなし、それ以外は手動として数える。
            isOnManually = !(isAutoOnWhenPluggedEnabled && !latest.isOnBattery)
            deadline = newDeadline()
        }
        updateUnplugDeadline(previous: previous, latest: latest)
        render()
        if let reason = autoOffReason(previous: previous, latest: latest) {
            switchAutomatically(to: false, reason: reason)
        } else if let reason = autoOnReason(previous: previous, latest: latest) {
            switchAutomatically(to: true, reason: reason)
        }
    }

    /// ON にした時点で既にバッテリー駆動だった場合は数えない。抜いた瞬間から数え始める。
    private func updateUnplugDeadline(previous: PowerStatus?, latest: PowerStatus) {
        guard latest.isSleepDisabled, latest.isOnBattery else {
            unplugDeadline = nil
            return
        }
        if previous?.isOnBattery == false {
            unplugDeadline = newUnplugDeadline()
        }
    }

    private func newUnplugDeadline() -> Date? {
        guard unplugOffMinutes != Self.unplugOffNever else { return nil }
        return Date().addingTimeInterval(TimeInterval(unplugOffMinutes) * Self.secondsPerMinute)
    }

    private func switchAutomatically(to isDisabled: Bool, reason: String) {
        Task { @MainActor in
            await switchSleepDisabled(to: isDisabled, allowPrompt: false, reason: reason)
        }
    }

    /// 自動で ON にする理由。しなくてよいときは nil。
    /// つないだ瞬間と起動時だけ反応するので、つないだまま手動で OFF にした場合は OFF のまま残る。
    private func autoOnReason(previous: PowerStatus?, latest: PowerStatus) -> String? {
        guard isAutoOnWhenPluggedEnabled, !latest.isSleepDisabled, !latest.isOnBattery, !isBusy else {
            return nil
        }
        guard let previous else { return "電源アダプタにつながっているため" }
        return previous.isOnBattery ? "電源アダプタがつながれたため" : nil
    }

    /// 自動で OFF に戻す理由。戻さなくてよいときは nil。
    private func autoOffReason(previous: PowerStatus?, latest: PowerStatus) -> String? {
        guard latest.isSleepDisabled, !isBusy, !hasAutoOffFailed else { return nil }
        if let deadline, Date() >= deadline {
            return "タイマーの時間が過ぎたため"
        }
        if let unplugDeadline, Date() >= unplugDeadline {
            return unplugOffMinutes == 0 ? "電源アダプタが抜かれたため" : "電源アダプタを抜いてから時間が経ったため"
        }
        if latest.isOnBattery, let percent = latest.batteryPercent, percent < Self.lowBatteryPercent {
            return "バッテリーが \(Self.lowBatteryPercent)% を下回ったため"
        }
        return nil
    }

    // MARK: - 切り替え

    private func switchSleepDisabled(to isDisabled: Bool, allowPrompt: Bool, reason: String?) async {
        guard !isBusy else { return }
        isBusy = true
        message = nil
        render()
        let (outcome, latest) = await Task.detached {
            let outcome = PowerControl.setSleepDisabled(isDisabled, allowPrompt: allowPrompt)
            // 実際に切り替わったかは、設定を読み直して判断する。
            return (outcome, PowerControl.readStatus())
        }.value
        isBusy = false
        status = latest
        let isAutomatic = reason != nil
        switch outcome {
        case .succeeded where latest.isSleepDisabled == isDisabled:
            message = reason.map { "\($0)、\(isDisabled ? "ON にしました" : "OFF に戻しました")" }
            hasAutoOffFailed = false
            isOnManually = isDisabled && !isAutomatic
            deadline = newDeadline()
        case .succeeded:
            message = "コマンドは通りましたが、設定が変わっていません"
            hasAutoOffFailed = isAutomatic && !isDisabled
        case .cancelled:
            message = "キャンセルされました"
        case .failed(let detail):
            message = reason.map { "\($0) \(isDisabled ? "ON" : "OFF") に切り替えようとして失敗: \(detail)" }
                ?? "失敗: \(detail)"
            hasAutoOffFailed = isAutomatic && !isDisabled
        }
        render()
    }

    @objc private func toggle() {
        let target = !isOn
        Task { @MainActor in
            await switchSleepDisabled(to: target, allowPrompt: true, reason: nil)
        }
    }

    @objc private func chooseTimer(_ sender: NSMenuItem) {
        timerHours = sender.tag
        if isOn {
            deadline = newDeadline()
            hasAutoOffFailed = false
        }
        render()
    }

    /// 手動で ON にしていて、タイマーが選ばれているときだけ期限を返す。
    private func newDeadline() -> Date? {
        guard isOnManually, timerHours > 0 else { return nil }
        return Date().addingTimeInterval(TimeInterval(timerHours) * Self.secondsPerHour)
    }

    /// 充電上限の設定は外から変えられないので、変更はシステム設定の画面で行ってもらう。
    @objc private func openBatterySettings() {
        let isOpened = URL(string: Self.batterySettingsURL).map { NSWorkspace.shared.open($0) } ?? false
        message = isOpened ? nil : "バッテリー設定を開けませんでした"
        render()
    }

    @objc private func toggleLaunchAtLogin() {
        message = LoginItem.setEnabled(!LoginItem.isEnabled)
        render()
    }

    @objc private func chooseUnplugOff(_ sender: NSMenuItem) {
        unplugOffMinutes = sender.tag
        // 抜いたあとの待ち時間の途中で選び直したら、その時点から数え直す。
        if unplugDeadline != nil {
            unplugDeadline = newUnplugDeadline()
            hasAutoOffFailed = false
        }
        render()
    }

    @objc private func toggleAutoOnWhenPlugged() {
        isAutoOnWhenPluggedEnabled.toggle()
        render()
        // 有効にした時点で既につながっていれば、その場で ON にする。
        if isAutoOnWhenPluggedEnabled, let status, !status.isSleepDisabled, !status.isOnBattery {
            switchAutomatically(to: true, reason: "電源アダプタにつながっているため")
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: - 表示

    private func render() {
        renderIcon()
        guard !isMenuOpen else { return }
        menu.removeAllItems()
        menu.addItem(infoItem(isOn
            ? "スリープ防止: ON (蓋を閉じても動き続けます)"
            : "スリープ防止: OFF (蓋を閉じるとスリープします)"))
        menu.addItem(infoItem(powerText()))
        if let deadline {
            menu.addItem(infoItem("自動 OFF まで: \(remainingText(until: deadline))"))
        }
        if let unplugDeadline {
            menu.addItem(infoItem("電源を抜いたための OFF まで: \(remainingText(until: unplugDeadline))"))
        }
        if status?.canSwitchWithoutPassword == false {
            menu.addItem(infoItem("自動 OFF は使えません (パスワードなしの設定が未導入)"))
        }
        if let message {
            menu.addItem(infoItem(message))
        }
        menu.addItem(.separator())

        menu.addItem(headerItem("手動"))
        let toggleItem = actionItem(isBusy ? "切り替え中…" : (isOn ? "OFF にする" : "ON にする"), #selector(toggle))
        toggleItem.isEnabled = !isBusy
        menu.addItem(toggleItem)

        let timerItem = NSMenuItem(title: "手動で ON にしたら、時間が経つと OFF に戻す", action: nil, keyEquivalent: "")
        timerItem.submenu = timerMenu()
        menu.addItem(timerItem)
        menu.addItem(.separator())

        menu.addItem(headerItem("自動"))

        let plugItem = actionItem("電源アダプタをつないだら自動で ON にする", #selector(toggleAutoOnWhenPlugged))
        plugItem.state = isAutoOnWhenPluggedEnabled ? .on : .off
        menu.addItem(plugItem)

        let unplugItem = NSMenuItem(title: "電源アダプタを抜いたら OFF に戻す", action: nil, keyEquivalent: "")
        unplugItem.submenu = unplugOffMenu()
        menu.addItem(unplugItem)
        menu.addItem(.separator())

        menu.addItem(headerItem("バッテリー"))
        let limitText = status?.chargeLimit.text ?? "確認中…"
        menu.addItem(actionItem("今かかっている充電上限: \(limitText) — バッテリー設定を開く", #selector(openBatterySettings)))
        menu.addItem(.separator())

        let loginItem = actionItem("ログイン時に自動で起動する", #selector(toggleLaunchAtLogin))
        loginItem.state = LoginItem.isEnabled ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(.separator())
        menu.addItem(actionItem(isOn ? "OFF に戻して終了" : "終了", #selector(quit)))
    }

    private func renderIcon() {
        let label = isOn ? "スリープ防止 ON" : "スリープ防止 OFF"
        let image = NSImage(
            systemSymbolName: isOn ? "cup.and.saucer.fill" : "moon.zzz",
            accessibilityDescription: label
        )
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.title = image == nil ? (isOn ? "ON" : "OFF") : ""
        statusItem.button?.toolTip = label
    }

    private func unplugOffMenu() -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for minutes in [Self.unplugOffNever] + Self.unplugOffChoicesInMinutes {
            let item = actionItem(Self.unplugOffTitle(minutes: minutes), #selector(chooseUnplugOff(_:)))
            item.tag = minutes
            item.state = unplugOffMinutes == minutes ? .on : .off
            submenu.addItem(item)
        }
        return submenu
    }

    private static func unplugOffTitle(minutes: Int) -> String {
        switch minutes {
        case unplugOffNever: return "戻さない"
        case 0: return "すぐに"
        case let value where value % 60 == 0: return "\(value / 60) 時間後"
        default: return "\(minutes) 分後"
        }
    }

    private func timerMenu() -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for hours in [0] + Self.timerChoicesInHours {
            let item = actionItem(hours == 0 ? "戻さない" : "\(hours) 時間後", #selector(chooseTimer(_:)))
            item.tag = hours
            item.state = timerHours == hours ? .on : .off
            submenu.addItem(item)
        }
        return submenu
    }

    private func powerText() -> String {
        guard let status else { return "電源: 確認中…" }
        let source = status.isOnBattery ? "バッテリー" : "電源アダプタ"
        return status.batteryPercent.map { "電源: \(source) (\($0)%)" } ?? "電源: \(source)"
    }

    private func remainingText(until deadline: Date) -> String {
        let minutes = max(0, Int(deadline.timeIntervalSinceNow / 60))
        return minutes >= 60 ? "\(minutes / 60) 時間 \(minutes % 60) 分" : "\(minutes) 分"
    }

    /// グループ名の行。macOS 14 より前には専用の見た目が無いので、押せない行で代える。
    private func headerItem(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) {
            return NSMenuItem.sectionHeader(title: title)
        }
        return infoItem(title)
    }

    private func infoItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func actionItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }
}
