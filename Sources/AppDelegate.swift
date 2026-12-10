import AppKit
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let pollInterval: TimeInterval = 30
    private static let timerChoicesInHours = [1, 2, 4, 8]
    /// 以前の版の設定 (有効か無効かだけ)。新しい設定が無いときの初期値に使う。
    private static let legacyAutoOffOnUnplugKey = "autoOffOnUnplug"
    private static let unplugOffMinutesKey = "unplugOffMinutes"
    private static let unplugOffNever = -1
    private static let unplugOffChoicesInMinutes = [0, 5, 15, 30, 60, 120, 180, 240]
    private static let batterySettingsURL = "x-apple.systempreferences:com.apple.Battery-Settings.extension"
    private static let timerHoursKey = "timerHours"
    private static let autoOnWhenPluggedKey = "autoOnWhenPlugged"

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()

    /// 自動の判断に使う状態。書き換えは AutoRules の結果を代入するときだけ行う。
    private var state = AutoState()
    /// 直近の読み取りが失敗した理由。読めているときは nil。
    private var readFailure: String?
    private var isBusy = false
    private var isMenuOpen = false
    /// 終了の手続きに入ったら、新しい切り替えを始めない。
    private var isTerminating = false
    /// 切り替えを始めるたびと終えるたびに進める。古い読み取り結果を捨てる判定に使う。
    private var switchEpoch = 0
    private var currentSwitch: Task<Void, Never>?
    private var message: String?
    private var pollTimer: Timer?

    private var isOn: Bool { state.status?.isSleepDisabled ?? false }
    /// 状態を正しく読めているか。読めていない間は、ON へ切り替える操作を出さない。
    private var isStateKnown: Bool { state.status != nil && readFailure == nil }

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

    private var settings: AutoSettings {
        AutoSettings(
            timerHours: timerHours,
            unplugOffMinutes: unplugOffMinutes == Self.unplugOffNever ? nil : unplugOffMinutes,
            isAutoOnWhenPluggedEnabled: isAutoOnWhenPluggedEnabled
        )
    }

    // MARK: - 起動と終了

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        Notifier.requestAuthorization()
        apply(PowerControl.readStatus())
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    /// ON のまま終了すると設定が残り続けるので、OFF を確かめてから終了する。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        Task { @MainActor in
            let failure = await turnOffBeforeTerminating()
            if let failure {
                isTerminating = false
                message = failure
                render()
            }
            sender.reply(toApplicationShouldTerminate: failure == nil)
        }
        return .terminateLater
    }

    /// 進行中の切り替えを待ち、読み直してから OFF に戻す。終了してよいときは nil、
    /// 取りやめるときは理由を返す。
    private func turnOffBeforeTerminating() async -> String? {
        await currentSwitch?.value
        let reading = await Task.detached { PowerControl.readStatus() }.value
        if case .ok(let status) = reading, !status.isSleepDisabled {
            return nil
        }
        // ON のとき、または状態が分からないときは、OFF を送る。
        let (outcome, readback) = await Task.detached {
            (PowerControl.setSleepDisabled(false, allowPrompt: true), PowerControl.readStatus())
        }.value
        switch (outcome, readback) {
        case (_, .ok(let status)) where !status.isSleepDisabled:
            return nil
        case (.succeeded, .failed):
            // 読み直しはできなかったが、OFF にするコマンド自体は成功したので、終了してよいとみなす。
            return nil
        default:
            return "OFF に戻せなかったため、終了を取りやめました"
        }
    }

    // MARK: - メニューの開閉

    /// 開く直前に最新の状態を読む。開いている間はメニューを作り直さない。
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard !isBusy else { return }
        apply(PowerControl.readStatus())
    }

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
    }

    // MARK: - 状態の読み取りと自動の切り替え

    private func refresh() async {
        let epoch = switchEpoch
        let reading = await Task.detached { PowerControl.readStatus() }.value
        // 読んでいる間に切り替えが始まった、または終わった場合、この結果は古いので捨てる。
        guard epoch == switchEpoch, !isBusy else { return }
        apply(reading)
    }

    private func apply(_ reading: StatusReading) {
        switch reading {
        case .failed(let reason):
            // 読めなかったときは、状態も期限も変えず、自動の切り替えもしない。
            readFailure = reason
            render()
        case .ok(let latest):
            readFailure = nil
            let result = AutoRules.observing(latest, from: .poll, state: state, settings: settings, now: Date())
            state = result.state
            render()
            perform(result.action)
        }
    }

    private func perform(_ action: AutoAction) {
        switch action {
        case .none:
            return
        case .turnOff(let reason):
            startSwitch(to: false, allowPrompt: false, reason: reason)
        case .turnOn(let reason):
            startSwitch(to: true, allowPrompt: false, reason: reason)
        }
    }

    // MARK: - 切り替え

    /// 切り替えを 1 つだけ走らせる。走っている間と終了の手続き中は、新しい切り替えを始めない。
    private func startSwitch(to isDisabled: Bool, allowPrompt: Bool, reason: String?) {
        guard !isBusy, !isTerminating else { return }
        isBusy = true
        switchEpoch += 1
        message = nil
        render()
        currentSwitch = Task { @MainActor in
            await runSwitch(to: isDisabled, allowPrompt: allowPrompt, reason: reason)
        }
    }

    private func runSwitch(to isDisabled: Bool, allowPrompt: Bool, reason: String?) async {
        let (outcome, reading) = await Task.detached {
            // 実際に切り替わったかは、設定を読み直して判断する。
            (PowerControl.setSleepDisabled(isDisabled, allowPrompt: allowPrompt), PowerControl.readStatus())
        }.value
        isBusy = false
        switchEpoch += 1

        var readback: PowerStatus?
        switch reading {
        case .ok(let status):
            readback = status
            readFailure = nil
        case .failed(let failure):
            readFailure = failure
        }
        var didCommandSucceed = false
        if case .succeeded = outcome { didCommandSucceed = true }

        let wasRetryingAutoOff = state.autoOffRetryAfter != nil
        let result = AutoRules.switchFinished(
            target: isDisabled, isAutomatic: reason != nil, didCommandSucceed: didCommandSucceed,
            readback: readback, state: state, settings: settings, now: Date()
        )
        state = result.state
        message = Self.resultMessage(target: isDisabled, reason: reason, outcome: outcome, readback: readback)
        let shouldNotify = AutoRules.shouldNotify(
            target: isDisabled, isAutomatic: reason != nil,
            didSucceed: didCommandSucceed && readback?.isSleepDisabled == isDisabled,
            wasRetryingAutoOff: wasRetryingAutoOff
        )
        if shouldNotify, let message {
            Notifier.post(message)
        }
        render()
        perform(result.action)
    }

    private static func resultMessage(
        target isDisabled: Bool, reason: String?, outcome: ToggleOutcome, readback: PowerStatus?
    ) -> String? {
        switch outcome {
        case .succeeded:
            guard let readback else { return "切り替えましたが、結果を読み取れませんでした" }
            guard readback.isSleepDisabled == isDisabled else {
                return "コマンドは通りましたが、設定が変わっていません"
            }
            return reason.map { "\($0)、\(isDisabled ? "ON にしました" : "OFF に戻しました")" }
        case .cancelled:
            return "キャンセルされました"
        case .failed(let detail):
            return reason.map { "\($0) \(isDisabled ? "ON" : "OFF") に切り替えようとして失敗: \(detail)" }
                ?? "失敗: \(detail)"
        }
    }

    @objc private func toggle() {
        // 状態を読めていないときは、安全な側の OFF だけを送る。
        startSwitch(to: isStateKnown ? !isOn : false, allowPrompt: true, reason: nil)
    }

    @objc private func chooseTimer(_ sender: NSMenuItem) {
        timerHours = sender.tag
        if isOn {
            state.timerDeadline = AutoRules.timerDeadline(
                isOnManually: state.isOnManually, settings: settings, now: Date()
            )
            state.autoOffRetryAfter = nil
        }
        render()
    }

    /// 充電上限の設定は外から変えられないので、変更はシステム設定の画面で行ってもらう。
    @objc private func openBatterySettings() {
        let isOpened = URL(string: Self.batterySettingsURL).map { NSWorkspace.shared.open($0) } ?? false
        message = isOpened ? nil : "バッテリー設定を開けませんでした"
        render()
    }

    @objc private func toggleLaunchAtLogin() {
        switch LoginItem.state {
        case .requiresApproval:
            LoginItem.openSettings()
        case .enabled:
            message = LoginItem.setEnabled(false)
        case .disabled:
            message = LoginItem.setEnabled(true)
        }
        render()
    }

    @objc private func chooseUnplugOff(_ sender: NSMenuItem) {
        unplugOffMinutes = sender.tag
        // 抜いたあとの待ち時間の途中で選び直したら、その時点から数え直す。
        if state.unplugDeadline != nil {
            state.unplugDeadline = AutoRules.unplugDeadline(settings: settings, now: Date())
            state.autoOffRetryAfter = nil
        }
        render()
    }

    @objc private func toggleAutoOnWhenPlugged() {
        isAutoOnWhenPluggedEnabled.toggle()
        render()
        // 有効にした時点で既につながっていれば、その場で ON にする。
        if isAutoOnWhenPluggedEnabled, isStateKnown, let status = state.status,
           !status.isSleepDisabled, !status.isOnBattery {
            startSwitch(to: true, allowPrompt: false, reason: "電源アダプタにつながっているため")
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
        menu.addItem(infoItem(stateText()))
        menu.addItem(infoItem(powerText()))
        if let readFailure {
            menu.addItem(infoItem("状態を読み取れません: \(readFailure)"))
        }
        if let deadline = state.timerDeadline {
            menu.addItem(infoItem("自動 OFF まで: \(remainingText(until: deadline))"))
        }
        if let unplugDeadline = state.unplugDeadline {
            menu.addItem(infoItem("電源を抜いたための OFF まで: \(remainingText(until: unplugDeadline))"))
        }
        if state.autoOffRetryAfter != nil {
            let retryMinutes = Int(AutoRules.autoOffRetryInterval / 60)
            menu.addItem(infoItem("自動 OFF に失敗しました。\(retryMinutes) 分おきに試し直します"))
        }
        if state.status?.canTurnOffWithoutPassword == false {
            menu.addItem(infoItem("自動 OFF は使えません (パスワードなしの設定が未導入)"))
        }
        if isAutoOnWhenPluggedEnabled, state.status?.canTurnOnWithoutPassword == false {
            menu.addItem(infoItem("自動 ON は使えません (ON にするパスワードなしの設定が未導入)"))
        }
        if let message {
            menu.addItem(infoItem(message))
        }
        menu.addItem(.separator())

        menu.addItem(headerItem("手動"))
        let toggleTitle = isStateKnown ? (isOn ? "OFF にする" : "ON にする") : "OFF にする (状態が不明)"
        let toggleItem = actionItem(isBusy ? "切り替え中…" : toggleTitle, #selector(toggle))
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
        let limitText = state.status?.chargeLimit.text ?? "確認中…"
        menu.addItem(actionItem("今かかっている充電上限: \(limitText) — バッテリー設定を開く", #selector(openBatterySettings)))
        menu.addItem(.separator())

        menu.addItem(loginMenuItem())

        menu.addItem(.separator())
        // 状態が不明のときも、終了時には OFF を送る。
        menu.addItem(actionItem(isOn || !isStateKnown ? "OFF に戻して終了" : "終了", #selector(quit)))
    }

    private func loginMenuItem() -> NSMenuItem {
        let title = "ログイン時に自動で起動する"
        switch LoginItem.state {
        case .enabled:
            let item = actionItem(title, #selector(toggleLaunchAtLogin))
            item.state = .on
            return item
        case .requiresApproval:
            // 許可待ちのあいだは、選ぶとシステム設定の「ログイン項目」を開く。
            let item = actionItem("\(title) (システム設定での許可待ち)", #selector(toggleLaunchAtLogin))
            item.state = .mixed
            return item
        case .disabled:
            return actionItem(title, #selector(toggleLaunchAtLogin))
        }
    }

    private func stateText() -> String {
        guard isStateKnown else { return "スリープ防止: 不明" }
        return isOn
            ? "スリープ防止: ON (蓋を閉じても動き続けます)"
            : "スリープ防止: OFF (蓋を閉じるとスリープします)"
    }

    private func renderIcon() {
        let label: String
        let symbol: String
        let fallbackTitle: String
        if !isStateKnown {
            (label, symbol, fallbackTitle) = ("スリープ防止 状態不明", "questionmark.circle", "?")
        } else if isOn, state.autoOffRetryAfter != nil {
            (label, symbol, fallbackTitle) =
                ("スリープ防止 ON (自動 OFF に失敗)", "exclamationmark.triangle.fill", "ON!")
        } else if isOn {
            (label, symbol, fallbackTitle) = ("スリープ防止 ON", "cup.and.saucer.fill", "ON")
        } else {
            (label, symbol, fallbackTitle) = ("スリープ防止 OFF", "moon.zzz", "OFF")
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.title = image == nil ? fallbackTitle : ""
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
        guard let status = state.status else { return "電源: 確認中…" }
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
