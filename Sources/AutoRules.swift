import Foundation

/// 利用者が選んだ設定。
struct AutoSettings: Sendable, Equatable {
    /// 手動で ON にしたあと OFF に戻すまでの時間。0 は戻さない。
    let timerHours: Int
    /// 電源アダプタを抜いてから OFF に戻すまでの分数。0 はすぐ、nil は戻さない。
    let unplugOffMinutes: Int?
    let isAutoOnWhenPluggedEnabled: Bool
}

/// アプリが覚えておく状態。画面にも macOS にも触れない。
struct AutoState: Sendable, Equatable {
    /// 最後に正しく読めた状態。一度も読めていないときは nil。
    var status: PowerStatus?
    /// 今の ON が手動によるものか。タイマーは手動で ON にしたときだけ働く。
    var isOnManually = false
    var timerDeadline: Date?
    /// 電源アダプタを抜いたあと、OFF に戻す時刻。
    var unplugDeadline: Date?
    /// 自動 OFF に失敗したあと、この時刻までは再試行しない。
    var autoOffRetryAfter: Date?
}

enum AutoAction: Sendable, Equatable {
    case none
    case turnOff(reason: String)
    case turnOn(reason: String)
}

/// 読み取った状態がどこから来たか。
enum ObservationSource: Sendable {
    /// 起動時、定期的な確認、メニューを開いたときの読み取り。
    case poll
    /// 切り替えの直後に、結果を確かめるために読んだもの。
    case readback
}

/// 自動で ON・OFF にする判断。時刻と状態を引数で受け取るので、macOS を操作せずに確かめられる。
enum AutoRules {
    static let lowBatteryPercent = 20
    /// 自動 OFF に失敗したあと、次に試すまでの間隔。
    static let autoOffRetryInterval: TimeInterval = 300
    private static let secondsPerHour: TimeInterval = 3600
    private static let secondsPerMinute: TimeInterval = 60

    /// 新しく読めた状態を取り込み、次にすべき自動の切り替えを返す。
    static func observing(
        _ latest: PowerStatus,
        from source: ObservationSource,
        state: AutoState,
        settings: AutoSettings,
        now: Date
    ) -> (state: AutoState, action: AutoAction) {
        let previous = state.status
        // 切り替え直後の読み取りは、誰が ON にしたかを切り替えの側が知っているので推測しない。
        let isFirstSighting = previous == nil && source == .poll
        var next = state
        next.status = latest

        guard latest.isSleepDisabled else {
            next.isOnManually = false
            next.timerDeadline = nil
            next.unplugDeadline = nil
            next.autoOffRetryAfter = nil
            return (next, autoOnAction(previous: previous, latest: latest,
                                       isFirstSighting: isFirstSighting, settings: settings))
        }

        if isFirstSighting {
            // 既に ON だった場合、誰が ON にしたかは分からない。自動 ON が有効で電源につながって
            // いるときだけ自動とみなし、それ以外は手動として数える。
            next.isOnManually = !(settings.isAutoOnWhenPluggedEnabled && !latest.isOnBattery)
            next.timerDeadline = timerDeadline(isOnManually: next.isOnManually, settings: settings, now: now)
        }
        if !latest.isOnBattery {
            next.unplugDeadline = nil
        } else if previous?.isOnBattery == false || isFirstSighting {
            // 抜いた瞬間から数える。ON のまま残った状態でバッテリー駆動で見つけたときは、
            // いつ抜かれたか分からないので、見つけた時点から数える。
            next.unplugDeadline = unplugDeadline(settings: settings, now: now)
        }
        if isLowOnBattery(latest), !(previous.map(isLowOnBattery) ?? false) {
            // 残量が下限を割った瞬間は、それまでの失敗に関係なくすぐ試す。
            next.autoOffRetryAfter = nil
        }
        return (next, autoOffAction(state: next, latest: latest, settings: settings, now: now))
    }

    /// 切り替えの結果を取り込む。readback は切り替え直後に読めた状態で、読めなかったときは nil。
    static func switchFinished(
        target isDisabled: Bool,
        isAutomatic: Bool,
        didCommandSucceed: Bool,
        readback: PowerStatus?,
        state: AutoState,
        settings: AutoSettings,
        now: Date
    ) -> (state: AutoState, action: AutoAction) {
        var next = state
        var action = AutoAction.none
        if let readback {
            (next, action) = observing(readback, from: .readback, state: state, settings: settings, now: now)
        }
        if didCommandSucceed, readback?.isSleepDisabled == isDisabled {
            next.isOnManually = isDisabled && !isAutomatic
            next.timerDeadline = isDisabled
                ? timerDeadline(isOnManually: next.isOnManually, settings: settings, now: now)
                : nil
            next.autoOffRetryAfter = nil
            return (next, action)
        }
        if isAutomatic, !isDisabled {
            // 自動 OFF が通らなかった。しばらく置いてから、もう一度試す。
            next.autoOffRetryAfter = now.addingTimeInterval(autoOffRetryInterval)
            return (next, .none)
        }
        return (next, action)
    }

    /// 自動の切り替えの結果を通知するか。成功は毎回知らせる。自動 OFF の失敗は、試し直しのたびに
    /// 繰り返さないよう、最初の 1 回だけ知らせる。
    static func shouldNotify(
        target isDisabled: Bool, isAutomatic: Bool, didSucceed: Bool, wasRetryingAutoOff: Bool
    ) -> Bool {
        guard isAutomatic else { return false }
        if didSucceed || isDisabled { return true }
        return !wasRetryingAutoOff
    }

    static func timerDeadline(isOnManually: Bool, settings: AutoSettings, now: Date) -> Date? {
        guard isOnManually, settings.timerHours > 0 else { return nil }
        return now.addingTimeInterval(TimeInterval(settings.timerHours) * secondsPerHour)
    }

    static func unplugDeadline(settings: AutoSettings, now: Date) -> Date? {
        settings.unplugOffMinutes.map { now.addingTimeInterval(TimeInterval($0) * secondsPerMinute) }
    }

    private static func isLowOnBattery(_ status: PowerStatus) -> Bool {
        guard status.isOnBattery, let percent = status.batteryPercent else { return false }
        return percent < lowBatteryPercent
    }

    private static func autoOffAction(
        state: AutoState, latest: PowerStatus, settings: AutoSettings, now: Date
    ) -> AutoAction {
        if let retryAfter = state.autoOffRetryAfter, now < retryAfter {
            return .none
        }
        if let deadline = state.timerDeadline, now >= deadline {
            return .turnOff(reason: "タイマーの時間が過ぎたため")
        }
        if let deadline = state.unplugDeadline, now >= deadline {
            return .turnOff(reason: settings.unplugOffMinutes == 0
                ? "電源アダプタが抜かれたため"
                : "電源アダプタを抜いてから時間が経ったため")
        }
        if isLowOnBattery(latest) {
            return .turnOff(reason: "バッテリーが \(lowBatteryPercent)% を下回ったため")
        }
        return .none
    }

    /// つないだ瞬間と、つないだ状態で初めて見つけたときだけ ON にする。
    /// つないだまま手動で OFF にした場合は、OFF のまま残す。
    private static func autoOnAction(
        previous: PowerStatus?, latest: PowerStatus, isFirstSighting: Bool, settings: AutoSettings
    ) -> AutoAction {
        guard settings.isAutoOnWhenPluggedEnabled, !latest.isOnBattery else { return .none }
        if isFirstSighting {
            return .turnOn(reason: "電源アダプタにつながっているため")
        }
        return previous?.isOnBattery == true ? .turnOn(reason: "電源アダプタがつながれたため") : .none
    }
}
