import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let pollInterval: TimeInterval = 30
    private static let lowBatteryPercent = 20
    private static let secondsPerHour: TimeInterval = 3600
    private static let timerChoicesInHours = [1, 2, 4, 8]
    private static let autoOffOnUnplugKey = "autoOffOnUnplug"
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
    private var pollTimer: Timer?

    private var isOn: Bool { status?.isSleepDisabled ?? false }

    private var isAutoOffOnUnplugEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.autoOffOnUnplugKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.autoOffOnUnplugKey) }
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
        } else if previous == nil, timerHours > 0 {
            // 起動した時点で既に ON だった場合は、起動時からタイマーを数える。
            deadline = Date().addingTimeInterval(TimeInterval(timerHours) * Self.secondsPerHour)
        }
        render()
        if let reason = autoOffReason(previous: previous, latest: latest) {
            switchAutomatically(to: false, reason: reason)
        } else if let reason = autoOnReason(previous: previous, latest: latest) {
            switchAutomatically(to: true, reason: reason)
        }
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
        // ON にした時点で既にバッテリー駆動だった場合は戻さない。抜いた瞬間だけ反応する。
        if isAutoOffOnUnplugEnabled, previous?.isOnBattery == false, latest.isOnBattery {
            return "電源アダプタが抜かれたため"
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
            deadline = isDisabled && timerHours > 0
                ? Date().addingTimeInterval(TimeInterval(timerHours) * Self.secondsPerHour)
                : nil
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
            deadline = sender.tag > 0
                ? Date().addingTimeInterval(TimeInterval(sender.tag) * Self.secondsPerHour)
                : nil
            hasAutoOffFailed = false
        }
        render()
    }

    @objc private func toggleAutoOffOnUnplug() {
        isAutoOffOnUnplugEnabled.toggle()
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
        if status?.canSwitchWithoutPassword == false {
            menu.addItem(infoItem("自動 OFF は使えません (パスワードなしの設定が未導入)"))
        }
        if let message {
            menu.addItem(infoItem(message))
        }
        menu.addItem(.separator())

        let toggleItem = actionItem(isBusy ? "切り替え中…" : (isOn ? "OFF にする" : "ON にする"), #selector(toggle))
        toggleItem.isEnabled = !isBusy
        menu.addItem(toggleItem)

        let timerItem = NSMenuItem(title: "時間が経ったら OFF に戻す", action: nil, keyEquivalent: "")
        timerItem.submenu = timerMenu()
        menu.addItem(timerItem)

        let plugItem = actionItem("電源アダプタをつないだら自動で ON にする", #selector(toggleAutoOnWhenPlugged))
        plugItem.state = isAutoOnWhenPluggedEnabled ? .on : .off
        menu.addItem(plugItem)

        let unplugItem = actionItem("電源アダプタを抜いたら OFF に戻す", #selector(toggleAutoOffOnUnplug))
        unplugItem.state = isAutoOffOnUnplugEnabled ? .on : .off
        menu.addItem(unplugItem)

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
