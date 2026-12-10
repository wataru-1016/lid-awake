import AppKit

// `--status` を付けると、画面を出さずに読み取った状態だけを表示して終わる (動作確認用)。
if CommandLine.arguments.contains("--status") {
    let status = PowerControl.readStatus()
    print("sleepDisabled=\(status.isSleepDisabled) onBattery=\(status.isOnBattery) "
        + "battery=\(status.batteryPercent.map(String.init) ?? "unknown") "
        + "passwordless=\(status.canSwitchWithoutPassword) "
        + "chargeLimit=\(status.chargeLimit.text)")
    exit(0)
}

// `--check-battlimit` は、標準入力の `pmset -g battlimit` の出力を判定して結果だけを表示する (動作確認用)。
if CommandLine.arguments.contains("--check-battlimit") {
    let input = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
    print(PowerControl.parseChargeLimit(input).text)
    exit(0)
}

// `--check-sudoers` は、標準入力の `sudo -l` の出力を判定して結果だけを表示する (動作確認用)。
if CommandLine.arguments.contains("--check-sudoers") {
    let input = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
    print(PowerControl.parseCanTurnOffWithoutPassword(input))
    exit(0)
}

// `--login-item on|off|status` は、ログイン時の自動起動を切り替えるか、状態だけを表示する。
if let index = CommandLine.arguments.firstIndex(of: "--login-item") {
    let argument = CommandLine.arguments.dropFirst(index + 1).first ?? "status"
    if argument == "on" || argument == "off", let failure = LoginItem.setEnabled(argument == "on") {
        print(failure)
    }
    print("loginItem=\(LoginItem.isEnabled)")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
