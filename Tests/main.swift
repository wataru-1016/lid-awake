import Foundation

// 自動の判断と読み取りの判定を、macOS を操作せずに確かめる。`./test.sh` で実行する。

var failureCount = 0

@MainActor
func expect<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
    if actual == expected {
        print("PASS  \(name)")
    } else {
        failureCount += 1
        print("FAIL  \(name)\n      期待: \(expected)\n      実際: \(actual)")
    }
}

func status(on isSleepDisabled: Bool, battery isOnBattery: Bool, percent: Int = 80) -> PowerStatus {
    PowerStatus(
        isSleepDisabled: isSleepDisabled, isOnBattery: isOnBattery, batteryPercent: percent,
        canTurnOffWithoutPassword: true, canTurnOnWithoutPassword: true, chargeLimit: .notSet
    )
}

func settings(timer: Int = 0, unplug: Int? = 0, autoOn: Bool = false) -> AutoSettings {
    AutoSettings(timerHours: timer, unplugOffMinutes: unplug, isAutoOnWhenPluggedEnabled: autoOn)
}

func known(_ status: PowerStatus) -> AutoState {
    var state = AutoState()
    state.status = status
    return state
}

func isTurnOff(_ action: AutoAction) -> Bool {
    if case .turnOff = action { return true }
    return false
}

func isTurnOn(_ action: AutoAction) -> Bool {
    if case .turnOn = action { return true }
    return false
}

let t0 = Date(timeIntervalSince1970: 1_800_000_000)
func after(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

// MARK: - 読み取りの判定 (修正 1)

let headersOnly = "System-wide power settings:\nCurrently in use:\n standby 1\n"
expect("設定: 見出しはあり行が無い → OFF", PowerControl.parseSleepDisabled(headersOnly), false)
expect("設定: SleepDisabled 1 → ON",
       PowerControl.parseSleepDisabled("System-wide power settings:\n SleepDisabled\t\t1\n"), true)
expect("設定: SleepDisabled 0 → OFF",
       PowerControl.parseSleepDisabled("System-wide power settings:\n SleepDisabled\t\t0\n"), false)
expect("設定: 空の出力 → 不明", PowerControl.parseSleepDisabled(""), nil)
expect("設定: 別の出力 → 不明", PowerControl.parseSleepDisabled("Usage: pmset <options>\n"), nil)
expect("電源: Battery Power → バッテリー",
       PowerControl.parseIsOnBattery("Now drawing from 'Battery Power'\n"), true)
expect("電源: AC Power → 電源アダプタ", PowerControl.parseIsOnBattery("Now drawing from 'AC Power'\n"), false)
expect("電源: 空の出力 → 不明", PowerControl.parseIsOnBattery(""), nil)
expect("電源: 別の出力 → 不明", PowerControl.parseIsOnBattery("Usage: pmset <options>\n"), nil)

// MARK: - パスワードなしの許可の判定

do {
    let both = "    (root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1\n"
    let offOnly = "    (root) NOPASSWD: /usr/bin/pmset -a disablesleep 0\n"
    let onOnly = "    (root) NOPASSWD: /usr/bin/pmset -a disablesleep 1\n"
    let other = "    (ALL) ALL\n    (root) NOPASSWD: /usr/bin/true\n"
    expect("許可: 両方あり → OFF 可", PowerControl.parseCanSwitchWithoutPassword(both, to: false), true)
    expect("許可: 両方あり → ON 可", PowerControl.parseCanSwitchWithoutPassword(both, to: true), true)
    expect("許可: OFF だけ → OFF 可", PowerControl.parseCanSwitchWithoutPassword(offOnly, to: false), true)
    expect("許可: OFF だけ → ON 不可", PowerControl.parseCanSwitchWithoutPassword(offOnly, to: true), false)
    expect("許可: ON だけ → OFF 不可", PowerControl.parseCanSwitchWithoutPassword(onOnly, to: false), false)
    expect("許可: ON だけ → ON 可", PowerControl.parseCanSwitchWithoutPassword(onOnly, to: true), true)
    expect("許可: 別のコマンドだけ → ON 不可", PowerControl.parseCanSwitchWithoutPassword(other, to: true), false)
    expect("許可: 全コマンド許可 → ON 可",
           PowerControl.parseCanSwitchWithoutPassword("    (ALL) NOPASSWD: ALL\n", to: true), true)
    expect("許可: 空の出力 → OFF 不可", PowerControl.parseCanSwitchWithoutPassword("", to: false), false)
}

// MARK: - 充電上限の読み取り

do {
    let limited = "Battery level limits:\n(\n        {\n        chargeSocLimitSoc = 80;\n    }\n)\n"
    expect("充電上限: 80 → 80%", PowerControl.parseChargeLimit(limited), .percent(80))
    expect("充電上限: 上限なしの文言 → なし",
           PowerControl.parseChargeLimit("No battery level limits set\n"), .notSet)
    expect("充電上限: 見出しだけ → なし", PowerControl.parseChargeLimit("Battery level limits:\n(\n)\n"), .notSet)
    expect("充電上限: 空の出力 → 取得エラー",
           PowerControl.parseChargeLimit(""), .unavailable("pmset の出力が想定と違う"))
}

// MARK: - これまでの動きが変わっていないこと

do {
    let plugged = AutoRules.observing(
        status(on: false, battery: false), from: .poll,
        state: known(status(on: false, battery: true)), settings: settings(autoOn: true), now: t0)
    expect("つないだら ON (設定あり)", isTurnOn(plugged.action), true)

    let pluggedDisabled = AutoRules.observing(
        status(on: false, battery: false), from: .poll,
        state: known(status(on: false, battery: true)), settings: settings(autoOn: false), now: t0)
    expect("つないでも何もしない (設定なし)", pluggedDisabled.action, .none)

    let launchOnAC = AutoRules.observing(
        status(on: false, battery: false), from: .poll,
        state: AutoState(), settings: settings(autoOn: true), now: t0)
    expect("起動時につながっていれば ON", isTurnOn(launchOnAC.action), true)

    let launchOnBattery = AutoRules.observing(
        status(on: false, battery: true), from: .poll,
        state: AutoState(), settings: settings(autoOn: true), now: t0)
    expect("起動時にバッテリーなら何もしない", launchOnBattery.action, .none)

    let manualOff = AutoRules.observing(
        status(on: false, battery: false), from: .poll,
        state: known(status(on: true, battery: false)), settings: settings(autoOn: true), now: t0)
    expect("つないだまま手動 OFF にしたら OFF のまま", manualOff.action, .none)
}

do {
    let at20 = AutoRules.observing(
        status(on: true, battery: true, percent: 20), from: .poll,
        state: known(status(on: true, battery: true, percent: 21)), settings: settings(unplug: nil), now: t0)
    expect("残量 20% ちょうどでは戻さない", at20.action, .none)

    let at19 = AutoRules.observing(
        status(on: true, battery: true, percent: 19), from: .poll,
        state: known(status(on: true, battery: true, percent: 20)), settings: settings(unplug: nil), now: t0)
    expect("残量 19% で OFF に戻す", isTurnOff(at19.action), true)

    let lowOnAC = AutoRules.observing(
        status(on: true, battery: false, percent: 10), from: .poll,
        state: known(status(on: true, battery: false, percent: 10)), settings: settings(unplug: nil), now: t0)
    expect("電源につないでいれば残量 10% でも戻さない", lowOnAC.action, .none)
}

do {
    let manualOn = AutoRules.switchFinished(
        target: true, isAutomatic: false, didCommandSucceed: true,
        readback: status(on: true, battery: false),
        state: known(status(on: false, battery: false)), settings: settings(timer: 1), now: t0)
    expect("手動 ON でタイマーが始まる", manualOn.state.timerDeadline, after(3600))

    let beforeDeadline = AutoRules.observing(
        status(on: true, battery: false), from: .poll,
        state: manualOn.state, settings: settings(timer: 1), now: after(3599))
    expect("タイマーの期限前は戻さない", beforeDeadline.action, .none)

    let afterDeadline = AutoRules.observing(
        status(on: true, battery: false), from: .poll,
        state: manualOn.state, settings: settings(timer: 1), now: after(3600))
    expect("タイマーの期限で OFF に戻す", isTurnOff(afterDeadline.action), true)

    let autoOn = AutoRules.switchFinished(
        target: true, isAutomatic: true, didCommandSucceed: true,
        readback: status(on: true, battery: false),
        state: known(status(on: false, battery: false)), settings: settings(timer: 1, autoOn: true), now: t0)
    expect("自動 ON ではタイマーが始まらない", autoOn.state.timerDeadline, nil)

    let manualOnBattery = AutoRules.switchFinished(
        target: true, isAutomatic: false, didCommandSucceed: true,
        readback: status(on: true, battery: true),
        state: known(status(on: false, battery: true)), settings: settings(unplug: 0), now: t0)
    expect("バッテリー駆動中の手動 ON は、抜いたあとの OFF の対象外", manualOnBattery.state.unplugDeadline, nil)
    expect("バッテリー駆動中の手動 ON は、すぐには戻さない", manualOnBattery.action, .none)
}

do {
    let unplugged = AutoRules.observing(
        status(on: true, battery: true), from: .poll,
        state: known(status(on: true, battery: false)), settings: settings(unplug: 30), now: t0)
    expect("抜いたら待ち時間が始まる", unplugged.state.unplugDeadline, after(1800))
    expect("待ち時間の間は戻さない", unplugged.action, .none)

    let replugged = AutoRules.observing(
        status(on: true, battery: false), from: .poll,
        state: unplugged.state, settings: settings(unplug: 30), now: after(600))
    expect("つなぎ直したら待ち時間を取りやめる", replugged.state.unplugDeadline, nil)

    let expired = AutoRules.observing(
        status(on: true, battery: true), from: .poll,
        state: unplugged.state, settings: settings(unplug: 30), now: after(1800))
    expect("待ち時間が過ぎたら OFF に戻す", isTurnOff(expired.action), true)

    let turnedOff = AutoRules.switchFinished(
        target: false, isAutomatic: true, didCommandSucceed: true,
        readback: status(on: false, battery: false),
        state: known(status(on: true, battery: false)), settings: settings(timer: 1, autoOn: true), now: t0)
    expect("自動 OFF のあと、つないだままでも ON に戻さない", turnedOff.action, .none)
    expect("OFF になったら期限を消す", turnedOff.state.timerDeadline, nil)
}

// MARK: - 修正 2: 自動 OFF の失敗後も試し直す

do {
    var waiting = known(status(on: true, battery: true, percent: 50))
    waiting.unplugDeadline = t0
    let config = settings(unplug: 0)

    let failed = AutoRules.switchFinished(
        target: false, isAutomatic: true, didCommandSucceed: false,
        readback: status(on: true, battery: true, percent: 50),
        state: waiting, settings: config, now: t0)
    expect("自動 OFF の失敗直後は、すぐには繰り返さない", failed.action, .none)
    expect("失敗したら、次に試す時刻を決める", failed.state.autoOffRetryAfter, after(300))

    let tooSoon = AutoRules.observing(
        status(on: true, battery: true, percent: 50), from: .poll,
        state: failed.state, settings: config, now: after(299))
    expect("次に試す時刻の前は試さない", tooSoon.action, .none)

    let retry = AutoRules.observing(
        status(on: true, battery: true, percent: 50), from: .poll,
        state: failed.state, settings: config, now: after(300))
    expect("次に試す時刻になったら試し直す", isTurnOff(retry.action), true)

    let lowBattery = AutoRules.observing(
        status(on: true, battery: true, percent: 19), from: .poll,
        state: failed.state, settings: config, now: after(60))
    expect("残量が 20% を割ったら、待たずに試す", isTurnOff(lowBattery.action), true)

    let failedAgain = AutoRules.switchFinished(
        target: false, isAutomatic: true, didCommandSucceed: false,
        readback: status(on: true, battery: true, percent: 19),
        state: lowBattery.state, settings: config, now: after(60))
    let stillLow = AutoRules.observing(
        status(on: true, battery: true, percent: 18), from: .poll,
        state: failedAgain.state, settings: config, now: after(90))
    expect("残量が低いままのときは、間隔を空けて試す", stillLow.action, .none)

    let recovered = AutoRules.switchFinished(
        target: false, isAutomatic: true, didCommandSucceed: true,
        readback: status(on: false, battery: true, percent: 18),
        state: failedAgain.state, settings: config, now: after(360))
    expect("成功したら、試し直しの予定を消す", recovered.state.autoOffRetryAfter, nil)
}

// MARK: - 修正 3: ON が残った状態で起動したとき

do {
    let withDelay = AutoRules.observing(
        status(on: true, battery: true), from: .poll,
        state: AutoState(), settings: settings(unplug: 120), now: t0)
    expect("起動時に ON でバッテリー駆動なら、起動時から待ち時間を数える", withDelay.state.unplugDeadline, after(7200))
    expect("待ち時間が残っていれば、起動時には戻さない", withDelay.action, .none)

    let later = AutoRules.observing(
        status(on: true, battery: true), from: .poll,
        state: withDelay.state, settings: settings(unplug: 120), now: after(7200))
    expect("起動時から数えた待ち時間が過ぎたら OFF に戻す", isTurnOff(later.action), true)

    let immediate = AutoRules.observing(
        status(on: true, battery: true), from: .poll,
        state: AutoState(), settings: settings(unplug: 0), now: t0)
    expect("設定が「すぐに」なら、起動時に OFF に戻す", isTurnOff(immediate.action), true)

    let never = AutoRules.observing(
        status(on: true, battery: true), from: .poll,
        state: AutoState(), settings: settings(unplug: nil), now: t0)
    expect("設定が「戻さない」なら、起動時にも戻さない", never.action, .none)

    let onAC = AutoRules.observing(
        status(on: true, battery: false), from: .poll,
        state: AutoState(), settings: settings(timer: 2, autoOn: true), now: t0)
    expect("起動時に ON で電源接続 (自動 ON あり) なら、自動とみなしタイマーなし", onAC.state.timerDeadline, nil)

    let onACManual = AutoRules.observing(
        status(on: true, battery: false), from: .poll,
        state: AutoState(), settings: settings(timer: 2, autoOn: false), now: t0)
    expect("起動時に ON で自動 ON なしなら、手動とみなしタイマーを数える", onACManual.state.timerDeadline, after(7200))
}

// MARK: - 修正 5: 切り替え直後の読み取りを取りこぼさない

do {
    let unpluggedDuringSwitch = AutoRules.switchFinished(
        target: true, isAutomatic: false, didCommandSucceed: true,
        readback: status(on: true, battery: true),
        state: known(status(on: false, battery: false)), settings: settings(timer: 1, unplug: 30), now: t0)
    expect("切り替え中に抜かれたら、待ち時間が始まる", unpluggedDuringSwitch.state.unplugDeadline, after(1800))
    expect("切り替え中に抜かれても、タイマーは始まる", unpluggedDuringSwitch.state.timerDeadline, after(3600))

    let firstStatusFromReadback = AutoRules.switchFinished(
        target: true, isAutomatic: false, didCommandSucceed: true,
        readback: status(on: true, battery: false),
        state: AutoState(), settings: settings(timer: 1, autoOn: true), now: t0)
    expect("最初に読めた状態が切り替え直後でも、手動 ON として扱う", firstStatusFromReadback.state.isOnManually, true)
    expect("最初に読めた状態が切り替え直後でも、タイマーが始まる",
           firstStatusFromReadback.state.timerDeadline, after(3600))

    let noReadback = AutoRules.switchFinished(
        target: true, isAutomatic: false, didCommandSucceed: true, readback: nil,
        state: known(status(on: false, battery: false)), settings: settings(timer: 1), now: t0)
    expect("結果を読めなかったときは、状態を変えない", noReadback.state, known(status(on: false, battery: false)))
}

// MARK: - 通知を出す場面

expect("通知: 手動の切り替えでは出さない",
       AutoRules.shouldNotify(target: true, isAutomatic: false, didSucceed: true, wasRetryingAutoOff: false), false)
expect("通知: 自動 ON の成功で出す",
       AutoRules.shouldNotify(target: true, isAutomatic: true, didSucceed: true, wasRetryingAutoOff: false), true)
expect("通知: 自動 OFF の成功で出す",
       AutoRules.shouldNotify(target: false, isAutomatic: true, didSucceed: true, wasRetryingAutoOff: false), true)
expect("通知: 自動 ON の失敗で出す",
       AutoRules.shouldNotify(target: true, isAutomatic: true, didSucceed: false, wasRetryingAutoOff: false), true)
expect("通知: 自動 OFF の最初の失敗で出す",
       AutoRules.shouldNotify(target: false, isAutomatic: true, didSucceed: false, wasRetryingAutoOff: false), true)
expect("通知: 自動 OFF の試し直しの失敗では繰り返さない",
       AutoRules.shouldNotify(target: false, isAutomatic: true, didSucceed: false, wasRetryingAutoOff: true), false)
expect("通知: 試し直しで成功したら出す",
       AutoRules.shouldNotify(target: false, isAutomatic: true, didSucceed: true, wasRetryingAutoOff: true), true)

print(failureCount == 0 ? "\nすべて通りました" : "\n\(failureCount) 件が失敗しました")
exit(failureCount == 0 ? 0 : 1)
