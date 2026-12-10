import AppKit

// `--status` を付けると、画面を出さずに読み取った状態だけを表示して終わる (動作確認用)。
if CommandLine.arguments.contains("--status") {
    switch PowerControl.readStatus() {
    case .ok(let status):
        print("sleepDisabled=\(status.isSleepDisabled) onBattery=\(status.isOnBattery) "
            + "battery=\(status.batteryPercent.map(String.init) ?? "unknown") "
            + "passwordlessOff=\(status.canTurnOffWithoutPassword) "
            + "passwordlessOn=\(status.canTurnOnWithoutPassword) "
            + "chargeLimit=\(status.chargeLimit.text)")
    case .failed(let reason):
        print("failed=\(reason)")
    }
    exit(0)
}

// `--check-sudoers` は、標準入力の `sudo -l` の出力を判定して結果だけを表示する (動作確認用)。
if CommandLine.arguments.contains("--check-sudoers") {
    let input = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
    print("off=\(PowerControl.parseCanSwitchWithoutPassword(input, to: false)) "
        + "on=\(PowerControl.parseCanSwitchWithoutPassword(input, to: true))")
    exit(0)
}

// `--login-item on|off|status` は、ログイン時の自動起動を切り替えるか、状態だけを表示する。
if let index = CommandLine.arguments.firstIndex(of: "--login-item") {
    let argument = CommandLine.arguments.dropFirst(index + 1).first ?? "status"
    if argument == "on" || argument == "off", let failure = LoginItem.setEnabled(argument == "on") {
        print(failure)
    }
    print("loginItem=\(LoginItem.state)")
    exit(0)
}

// `--notification-status` は、通知の許可の状態と、通知センターに残っている通知を表示する (動作確認用)。
if CommandLine.arguments.contains("--notification-status") {
    let done = DispatchSemaphore(value: 0)
    Notifier.describeAuthorization { text in
        Notifier.deliveredBodies { bodies in
            print("notification=\(text) delivered=\(bodies)")
            done.signal()
        }
    }
    done.wait()
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
