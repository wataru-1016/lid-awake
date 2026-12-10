import AppKit

// `--status` を付けると、画面を出さずに読み取った状態だけを表示して終わる (動作確認用)。
if CommandLine.arguments.contains("--status") {
    let status = PowerControl.readStatus()
    print("sleepDisabled=\(status.isSleepDisabled) onBattery=\(status.isOnBattery) "
        + "battery=\(status.batteryPercent.map(String.init) ?? "unknown") "
        + "passwordless=\(status.canSwitchWithoutPassword)")
    exit(0)
}

// `--check-sudoers` は、標準入力の `sudo -l` の出力を判定して結果だけを表示する (動作確認用)。
if CommandLine.arguments.contains("--check-sudoers") {
    let input = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
    print(PowerControl.parseCanTurnOffWithoutPassword(input))
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
