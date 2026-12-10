import Foundation

/// 外部コマンドの実行結果。
struct CommandResult: Sendable {
    let status: Int32
    let output: String
}

enum Shell {
    /// コマンドを実行し、標準出力と標準エラーをまとめて返す。
    static func run(_ path: String, _ arguments: [String]) -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return CommandResult(status: -1, output: error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return CommandResult(
            status: process.terminationStatus,
            output: String(data: data, encoding: .utf8) ?? ""
        )
    }
}

/// ある時点の電源の状態。
struct PowerStatus: Sendable, Equatable {
    let isSleepDisabled: Bool
    let isOnBattery: Bool
    let batteryPercent: Int?
    /// パスワードなしの sudo で OFF に戻せるか。自動 OFF はこれが true のときだけ働く。
    let canTurnOffWithoutPassword: Bool
    /// パスワードなしの sudo で ON にできるか。自動 ON はこれが true のときだけ働く。
    let canTurnOnWithoutPassword: Bool
}

enum StatusReading: Sendable {
    case ok(PowerStatus)
    case failed(String)
}

enum ToggleOutcome: Sendable {
    case succeeded
    case cancelled
    case failed(String)
}

enum PowerControl {
    private static let pmsetPath = "/usr/bin/pmset"
    private static let sudoPath = "/usr/bin/sudo"
    private static let osascriptPath = "/usr/bin/osascript"
    /// osascript で認証ダイアログをキャンセルしたときのエラー番号。
    private static let userCancelledCode = "-128"
    /// `pmset -g` が正常に出力したときに必ず含まれる見出し。
    private static let settingsHeader = "System-wide power settings:"
    private static let batteryPowerMarker = "'Battery Power'"
    private static let acPowerMarker = "'AC Power'"

    /// macOS の設定そのものを読む。アプリ側では状態を持たない。
    static func readStatus() -> StatusReading {
        let settings = Shell.run(pmsetPath, ["-g"])
        guard settings.status == 0, let isSleepDisabled = parseSleepDisabled(settings.output) else {
            return .failed("スリープ防止の設定を読み取れません")
        }
        let battery = Shell.run(pmsetPath, ["-g", "batt"])
        guard battery.status == 0, let isOnBattery = parseIsOnBattery(battery.output) else {
            return .failed("電源の状態を読み取れません")
        }
        let sudoList = Shell.run(sudoPath, ["-n", "-l"]).output
        return .ok(PowerStatus(
            isSleepDisabled: isSleepDisabled,
            isOnBattery: isOnBattery,
            batteryPercent: parseBatteryPercent(battery.output),
            canTurnOffWithoutPassword: parseCanSwitchWithoutPassword(sudoList, to: false),
            canTurnOnWithoutPassword: parseCanSwitchWithoutPassword(sudoList, to: true)
        ))
    }

    /// どちらの電源で動いているか。どちらの印も無いときは、電源接続と見なさずに nil を返す。
    static func parseIsOnBattery(_ text: String) -> Bool? {
        if text.contains(batteryPowerMarker) { return true }
        if text.contains(acPowerMarker) { return false }
        return nil
    }

    /// `sudo -n -l` の一覧に、ON または OFF に切り替えるコマンドをパスワードなしで許可する行が
    /// あるかを調べる。`sudo -n -l <コマンド>` の終了コードは、パスワードが要る許可でも 0 に
    /// なるので使わない。
    static func parseCanSwitchWithoutPassword(_ text: String, to isDisabled: Bool) -> Bool {
        let command = "\(pmsetPath) -a disablesleep \(isDisabled ? "1" : "0")"
        return text.split(separator: "\n").contains { line in
            guard let marker = line.range(of: "NOPASSWD:") else { return false }
            let commands = line[marker.upperBound...]
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            return commands.contains(command) || commands.contains("ALL")
        }
    }

    /// `SleepDisabled 1` の行があれば ON。見出しはあるのに行が無いのは、一度も設定していない正常な OFF。
    /// 見出しも無いときは読み取りの失敗なので、OFF と見なさずに nil を返す。
    static func parseSleepDisabled(_ text: String) -> Bool? {
        guard text.contains(settingsHeader) else { return nil }
        return firstMatch(in: text, pattern: #"SleepDisabled\s+(\d+)"#) == "1"
    }

    static func parseBatteryPercent(_ text: String) -> Int? {
        firstMatch(in: text, pattern: #"(\d+)%"#).flatMap { Int($0) }
    }

    /// まずパスワードなしの sudo を試す。通らず、かつ allowPrompt が true のときだけ
    /// macOS の認証ダイアログを出す。自動 OFF のように人がいない場面では false にする。
    static func setSleepDisabled(_ isDisabled: Bool, allowPrompt: Bool) -> ToggleOutcome {
        let value = isDisabled ? "1" : "0"
        let sudo = Shell.run(sudoPath, ["-n", pmsetPath, "-a", "disablesleep", value])
        if sudo.status == 0 {
            return .succeeded
        }
        guard allowPrompt else {
            return .failed("パスワードなしの設定 (sudoers) が無いため切り替えられませんでした")
        }
        let script = """
            do shell script "\(pmsetPath) -a disablesleep \(value)" \
            with prompt "LidAwake がスリープ防止の設定を切り替えます。" \
            with administrator privileges
            """
        let prompt = Shell.run(osascriptPath, ["-e", script])
        if prompt.status == 0 {
            return .succeeded
        }
        if prompt.output.contains(userCancelledCode) {
            return .cancelled
        }
        return .failed(prompt.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func firstMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text)
        else {
            return nil
        }
        return String(text[range])
    }
}
