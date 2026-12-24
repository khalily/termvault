import Carbon
import Darwin
import Foundation

public struct TmuxPaneInfo: Equatable, Sendable {
    public let paneID: String
    public let paneTTY: String
    public let currentCommand: String
    public let panePID: Int32
    public let title: String
}

public struct ProcessRow: Equatable, Sendable {
    public let pid: Int32
    public let ppid: Int32
    public let tty: String   // e.g. "ttys008" or "??"
    public let stat: String
    public let comm: String
    public let args: String

    public var isForegroundOnTTY: Bool {
        tty.hasPrefix("ttys") && stat.contains("+")
    }

    public var ttyPath: String {
        tty.hasPrefix("/dev/") ? tty : "/dev/\(tty)"
    }
}

public enum TTYInspector {
    public static let supportedTerminalBundleIDs: Set<String> = [
        "com.mitchellh.ghostty",
        "com.googlecode.iterm2",
        "com.apple.Terminal",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "dev.warp.Warp-Stable",
        "com.github.wez.wezterm",
        "org.alacritty",
        "net.kovidgoyal.kitty"
    ]

    private static let localShellNames: Set<String> = [
        "zsh", "-zsh", "bash", "-bash", "sh", "-sh", "fish", "-fish", "nu", "pwsh", "csh", "-csh", "tcsh", "-tcsh"
    ]

    public static func tmuxCandidatePaths(
        pathEnv: String? = ProcessInfo.processInfo.environment["PATH"],
        homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> [String] {
        var candidates: [String] = []
        if let pathEnv = pathEnv {
            for rawDir in pathEnv.split(separator: ":") {
                let dir = String(rawDir).trimmingCharacters(in: .whitespacesAndNewlines)
                if !dir.isEmpty {
                    candidates.append((dir as NSString).appendingPathComponent("tmux"))
                }
            }
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/tmux",
            "/usr/local/bin/tmux",
            "\(homeDir)/.tmux/bin/tmux"
        ])
        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted }
    }

    private static let passwordPromptRegex: NSRegularExpression? = {
        let pattern = #"(?i)(password|passphrase|verification\s+code|one[- ]time\s+(password|code)|2fa\s+code|\botp\b|密码|验证码)(\s+for\s+[^:\r\n]{1,128})?\s*[:：]\s*$"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    public static func findTmuxExecutable(
        pathEnv: String? = ProcessInfo.processInfo.environment["PATH"]
    ) -> String? {
        tmuxCandidatePaths(pathEnv: pathEnv).first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func tmuxEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env = base
        let localeKeys = ["LC_ALL", "LC_CTYPE", "LANG"]
        let hasUTF8 = localeKeys.contains { key in
            guard let val = env[key]?.lowercased() else { return false }
            return val.contains("utf-8") || val.contains("utf8")
        }
        if !hasUTF8 {
            env["LC_CTYPE"] = "UTF-8"
        }
        return env
    }

    public static func runTmuxCommand(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let env = tmuxEnvironment(base: environment)
        guard let tmux = findTmuxExecutable(pathEnv: env["PATH"]) else { return "" }
        let args = arguments.first == "-u" ? arguments : ["-u"] + arguments
        return runCommand(tmux, args, environment: env)
    }

    public static func isSupportedTerminal(bundleID: String?, name: String?) -> Bool {
        if let bid = bundleID {
            if supportedTerminalBundleIDs.contains(bid) {
                return true
            }
            let low = bid.lowercased()
            if low.contains("ghostty") || low.contains("t3code") || low.contains("t3-code") || low.contains("iterm") {
                return true
            }
        }
        if let nm = name?.lowercased() {
            if nm.contains("ghostty") || nm.contains("t3 code") || nm.contains("terminal") || nm.contains("iterm") {
                return true
            }
        }
        return false
    }

    /// Returns true if command is a local interactive shell (e.g. zsh ZLE uses ICANON=0, ECHO=0!).
    public static func isLocalInteractiveShell(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let first = trimmed.split(separator: " ").first.map(String.init) ?? trimmed
        let cleaned = first.hasPrefix("-") ? String(first.dropFirst()) : first
        let base = (cleaned as NSString).lastPathComponent.lowercased()
        return localShellNames.contains(base) || localShellNames.contains("-\(base)")
    }

    /// Checks macOS Secure Event Input state and identifies whether targetPID owns it.
    public static func isSecureInputActiveForPID(_ targetPID: pid_t?) -> Bool {
        guard IsSecureEventInputEnabled() else {
            return false
        }
        guard let targetPID = targetPID, targetPID > 0 else {
            return true
        }
        if let ownerPID = secureInputOwnerPID() {
            return ownerPID == targetPID
        }
        return false
    }

    private static func secureInputOwnerPID() -> pid_t? {
        let out = runCommand("/usr/sbin/ioreg", ["-l", "-w", "0"])
        for line in out.split(separator: "\n") where line.contains("kCGSSessionSecureInputPID") {
            let digits = line.split(separator: "=").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let pid = pid_t(digits) {
                return pid
            }
        }
        return nil
    }

    public static func parseProcessTable(_ output: String) -> [ProcessRow] {
        var rows: [ProcessRow] = []
        rows.reserveCapacity(128)
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let fields = line.split(maxSplits: 5, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
            guard fields.count >= 5 else { continue }
            guard let pid = Int32(fields[0]), let ppid = Int32(fields[1]) else { continue }
            let tty = String(fields[2])
            let stat = String(fields[3])
            let comm = String(fields[4])
            let args = fields.count >= 6 ? String(fields[5]).trimmingCharacters(in: .whitespaces) : comm
            rows.append(ProcessRow(pid: pid, ppid: ppid, tty: tty, stat: stat, comm: comm, args: args))
        }
        return rows
    }

    public static func scanUserProcessTable() -> [ProcessRow] {
        let uid = "\(getuid())"
        let out = runCommand("/bin/ps", ["-u", uid, "-o", "pid=,ppid=,tty=,stat=,comm=,args="])
        return parseProcessTable(out)
    }

    public static func isDescendant(pid: Int32, of ancestorPID: Int32, rows: [ProcessRow]) -> Bool {
        var parentMap: [Int32: Int32] = [:]
        parentMap.reserveCapacity(rows.count)
        for r in rows {
            parentMap[r.pid] = r.ppid
        }
        var cur = pid
        for _ in 0..<24 {
            if cur == ancestorPID { return true }
            guard let next = parentMap[cur], next > 1, next != cur else { return false }
            cur = next
        }
        return false
    }

    public static func foregroundProcess(onTTY ttyPath: String, rows: [ProcessRow]) -> ProcessRow? {
        let shortTTY = (ttyPath as NSString).lastPathComponent
        let candidates = rows.filter { $0.tty == shortTTY && $0.stat.contains("+") }
        // Prefer the deepest child (highest PID usually, or one whose pid is not another candidate's ppid).
        let ppids = Set(candidates.map(\.ppid))
        if let leaf = candidates.last(where: { !ppids.contains($0.pid) }) {
            return leaf
        }
        return candidates.last
    }

    public static func parseTmuxClientOutput(_ output: String, clientTTY: String) -> TmuxPaneInfo? {
        for rawLine in output.split(separator: "\n") {
            let cols = String(rawLine).components(separatedBy: "\t")
            guard cols.count >= 5 else { continue }
            if cols[0] == clientTTY {
                let pid = Int32(cols[4].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                let title = cols.count >= 6 ? cols[5] : ""
                return TmuxPaneInfo(
                    paneID: cols[1],
                    paneTTY: cols[2],
                    currentCommand: cols[3],
                    panePID: pid,
                    title: title
                )
            }
        }
        return nil
    }

    public static func resolveTmuxActivePane(clientTTY: String) -> TmuxPaneInfo? {
        guard !clientTTY.isEmpty else { return nil }
        let out = runTmuxCommand([
            "list-clients",
            "-F",
            "#{client_tty}\t#{pane_id}\t#{pane_tty}\t#{pane_current_command}\t#{pane_pid}\t#{pane_title}"
        ])
        return parseTmuxClientOutput(out, clientTTY: clientTTY)
    }

    /// Reads only the last 3 non-empty lines of a tmux pane in memory to detect remote SSH password/OTP prompts.
    public static func captureTmuxLastLines(paneID: String) -> String? {
        guard !paneID.isEmpty else { return nil }
        let out = runTmuxCommand(["capture-pane", "-p", "-t", paneID, "-S", "-4"])
        let nonEmpty = out.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return nil }
        return nonEmpty.suffix(3).joined(separator: "\n")
    }

    public static func matchesPasswordPromptLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let regex = passwordPromptRegex else { return false }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        return regex.firstMatch(in: trimmed, range: range) != nil
    }

    public static func isRemoteInteractiveCommand(_ command: String) -> Bool {
        let low = command.lowercased()
        let first = low.split(separator: " ").first.map(String.init) ?? low
        let base = (first as NSString).lastPathComponent
        return ["ssh", "mosh", "mosh-client", "telnet", "sftp", "scp"].contains(base)
    }

    public static func isTmuxCommand(_ command: String) -> Bool {
        let low = command.lowercased()
        let first = low.split(separator: " ").first.map(String.init) ?? low
        let base = (first as NSString).lastPathComponent
        return base == "tmux"
    }

    private static func truncateCommand(_ raw: String) -> String {
        if raw.count > 48 {
            return String(raw.prefix(48)) + "…"
        }
        return raw
    }

    public static func decodeCommandOutput(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
    }

    private static func runCommand(
        _ executable: String,
        _ arguments: [String],
        environment: [String: String]? = nil
    ) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let environment {
            proc.environment = environment
        }
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return decodeCommandOutput(data)
    }

    /// Reads termios flags for a TTY path without blocking.
    public static func readTTYFlags(ttyPath: String) -> (isCanon: Bool, isEcho: Bool)? {
        guard !ttyPath.isEmpty else { return nil }
        let fd = open(ttyPath, O_RDONLY | O_NONBLOCK | O_NOCTTY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tio = termios()
        guard tcgetattr(fd, &tio) == 0 else { return nil }
        let isCanon = (tio.c_lflag & tcflag_t(ICANON)) != 0
        let isEcho = (tio.c_lflag & tcflag_t(ECHO)) != 0
        return (isCanon, isEcho)
    }

    /// Pure kernel-level discovery (zero AppleScript, zero TCC prompts):
    /// Inspects all foreground TTY processes descending from `frontAppPID` (including Ghostty Quick Terminal
    /// and local tmux panes attached to it).
    public static func findActivePromptInFrontmostApp(
        frontAppPID: pid_t,
        frontAppBundleID: String,
        frontAppName: String,
        checkRemotePrompt: Bool = true
    ) -> DetectedTerminalSnapshot? {
        let rows = scanUserProcessTable()
        let secureForApp = isSecureInputActiveForPID(frontAppPID)

        // Collect all foreground processes attached to TTYs under frontAppPID.
        var fgByTTY: [String: ProcessRow] = [:]
        for row in rows where row.isForegroundOnTTY {
            if isDescendant(pid: row.pid, of: frontAppPID, rows: rows) {
                if let existing = fgByTTY[row.tty] {
                    if row.pid > existing.pid {
                        fgByTTY[row.tty] = row
                    }
                } else {
                    fgByTTY[row.tty] = row
                }
            }
        }

        // Branch A & B: check tmux-attached clients first (inner pane is more specific), then direct TTYs.
        for (_, row) in fgByTTY.sorted(by: { $0.key < $1.key }) {
            let cmd = truncateCommand(row.args)

            if isTmuxCommand(row.comm) || isTmuxCommand(row.args) {
                if let pane = resolveTmuxActivePane(clientTTY: row.ttyPath) {
                    let paneFg = foregroundProcess(onTTY: pane.paneTTY, rows: rows)
                    let effectiveCmdRaw = paneFg?.args ?? pane.currentCommand
                    let effectiveCmd = truncateCommand(effectiveCmdRaw)
                    let effectivePID = paneFg?.pid ?? pane.panePID
                    let title = pane.title.isEmpty ? "tmux · \(pane.currentCommand)" : "tmux · \(pane.title)"

                    if !isLocalInteractiveShell(effectiveCmdRaw),
                       let flags = readTTYFlags(ttyPath: pane.paneTTY) {
                        if flags.isCanon && !flags.isEcho {
                            let info = GhosttyTerminalInfo(
                                id: pane.paneID,
                                name: title,
                                tty: pane.paneTTY,
                                pid: effectivePID,
                                safety: .safePasswordPrompt(terminalTitle: title),
                                foregroundCommand: effectiveCmd,
                                tmuxPaneID: pane.paneID,
                                appBundleID: frontAppBundleID,
                                appPID: frontAppPID
                            )
                            return DetectedTerminalSnapshot(
                                terminal: info,
                                autoPromptKey: "tmux|\(pane.paneID)|\(pane.paneTTY)|\(effectivePID)"
                            )
                        }
                        if checkRemotePrompt && !flags.isCanon && !flags.isEcho && isRemoteInteractiveCommand(effectiveCmdRaw),
                           let tail = captureTmuxLastLines(paneID: pane.paneID),
                           let matchedLine = tail.split(separator: "\n").reversed().map(String.init).first(where: { matchesPasswordPromptLine($0) }) {
                            let info = GhosttyTerminalInfo(
                                id: pane.paneID,
                                name: title,
                                tty: pane.paneTTY,
                                pid: effectivePID,
                                safety: .safePasswordPrompt(terminalTitle: title),
                                foregroundCommand: effectiveCmd,
                                tmuxPaneID: pane.paneID,
                                appBundleID: frontAppBundleID,
                                appPID: frontAppPID
                            )
                            return DetectedTerminalSnapshot(
                                terminal: info,
                                autoPromptKey: "tmux-remote|\(pane.paneID)|\(matchedLine.hashValue)"
                            )
                        }
                    }
                }
                continue
            }

            // Direct TTY under terminal app (Ghostty window, Ghostty Quick Terminal, iTerm2, T3 Code, etc.).
            if isLocalInteractiveShell(row.args) {
                continue
            }
            if let flags = readTTYFlags(ttyPath: row.ttyPath) {
                if (flags.isCanon && !flags.isEcho) || secureForApp {
                    let title = "\(frontAppName) · \(cmd)"
                    let info = GhosttyTerminalInfo(
                        id: row.ttyPath,
                        name: title,
                        tty: row.ttyPath,
                        pid: row.pid,
                        safety: .safePasswordPrompt(terminalTitle: title),
                        foregroundCommand: cmd,
                        tmuxPaneID: nil,
                        appBundleID: frontAppBundleID,
                        appPID: frontAppPID
                    )
                    return DetectedTerminalSnapshot(
                        terminal: info,
                        autoPromptKey: "direct|\(row.ttyPath)|\(row.pid)"
                    )
                }
            }
        }
        return nil
    }

    /// Best-effort snapshot for manual Quick Access (⌥⌘\): returns active prompt if found, or a safe fallback info.
    public static func inspectFrontmostTerminalForHUD(
        frontAppPID: pid_t,
        frontAppBundleID: String,
        frontAppName: String
    ) -> GhosttyTerminalInfo? {
        if let active = findActivePromptInFrontmostApp(
            frontAppPID: frontAppPID,
            frontAppBundleID: frontAppBundleID,
            frontAppName: frontAppName,
            checkRemotePrompt: true
        ) {
            return active.terminal
        }

        // Check if there is an attached tmux pane in raw remote mode (e.g., ssh/tmux without matched prompt line).
        let rows = scanUserProcessTable()
        for row in rows where row.isForegroundOnTTY && isDescendant(pid: row.pid, of: frontAppPID, rows: rows) {
            if isTmuxCommand(row.comm) || isTmuxCommand(row.args),
               let pane = resolveTmuxActivePane(clientTTY: row.ttyPath) {
                let paneFg = foregroundProcess(onTTY: pane.paneTTY, rows: rows)
                let cmdRaw = paneFg?.args ?? pane.currentCommand
                let title = pane.title.isEmpty ? "tmux · \(pane.currentCommand)" : "tmux · \(pane.title)"
                let state = inspect(
                    ttyPath: pane.paneTTY,
                    terminalTitle: title,
                    foregroundCommand: truncateCommand(cmdRaw),
                    secureInputActiveForGhostty: false
                )
                return GhosttyTerminalInfo(
                    id: pane.paneID,
                    name: title,
                    tty: pane.paneTTY,
                    pid: paneFg?.pid ?? pane.panePID,
                    safety: state,
                    foregroundCommand: truncateCommand(cmdRaw),
                    tmuxPaneID: pane.paneID,
                    appBundleID: frontAppBundleID,
                    appPID: frontAppPID
                )
            }
        }

        return GhosttyTerminalInfo(
            id: "",
            name: frontAppName,
            tty: "",
            pid: frontAppPID,
            safety: .plainEchoBlocked(terminalTitle: frontAppName, command: "shell"),
            foregroundCommand: "",
            tmuxPaneID: nil,
            appBundleID: frontAppBundleID,
            appPID: frontAppPID
        )
    }

    /// Classifies a TTY into green (safe password prompt), yellow (remote raw session), or red (plain echo blocked).
    public static func inspect(
        ttyPath: String,
        terminalTitle: String,
        foregroundCommand: String,
        secureInputActiveForGhostty: Bool
    ) -> TerminalSafetyState {
        if secureInputActiveForGhostty {
            return .safePasswordPrompt(terminalTitle: terminalTitle)
        }
        guard !ttyPath.isEmpty else {
            return .unknown(reason: "未获取到终端 TTY")
        }
        guard let flags = readTTYFlags(ttyPath: ttyPath) else {
            return .unknown(reason: "无法读取 TTY 状态")
        }

        // Idle local shells (e.g. zsh ZLE) disable ICANON and ECHO; always hard-block injection!
        if isLocalInteractiveShell(foregroundCommand) && !(flags.isCanon && !flags.isEcho) {
            return .plainEchoBlocked(terminalTitle: terminalTitle, command: foregroundCommand)
        }

        if flags.isCanon && !flags.isEcho {
            return .safePasswordPrompt(terminalTitle: terminalTitle)
        }
        if !flags.isCanon && !flags.isEcho {
            return .remoteRawSession(terminalTitle: terminalTitle, command: foregroundCommand)
        }
        return .plainEchoBlocked(terminalTitle: terminalTitle, command: foregroundCommand)
    }
}
