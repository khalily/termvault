import Carbon
import Darwin
import Foundation

public struct TmuxPaneInfo: Equatable, Sendable {
    public let paneID: String
    public let paneTTY: String
    public let currentCommand: String
    public let panePID: Int32
    public let title: String
    public let cursorY: Int?
    public let cursorX: Int?

    public init(
        paneID: String,
        paneTTY: String,
        currentCommand: String,
        panePID: Int32,
        title: String,
        cursorY: Int? = nil,
        cursorX: Int? = nil
    ) {
        self.paneID = paneID
        self.paneTTY = paneTTY
        self.currentCommand = currentCommand
        self.panePID = panePID
        self.title = title
        self.cursorY = cursorY
        self.cursorX = cursorX
    }
}

public struct TTYInspectionProbes: Sendable {
    public let scanProcessTable: @Sendable () -> [ProcessRow]
    public let isSecureInputActive: @Sendable (pid_t) -> Bool
    public let readTTYFlags: @Sendable (String) -> (isCanon: Bool, isEcho: Bool)?
    public let resolveTmuxActivePane: @Sendable (String) -> TmuxPaneInfo?
    public let captureTmuxActivePromptLine: @Sendable (TmuxPaneInfo) -> String?
    public let readAXFocusedTerminalTail: @Sendable (pid_t) -> AXTerminalTextSnapshot?

    public init(
        scanProcessTable: @escaping @Sendable () -> [ProcessRow] = { TTYInspector.scanUserProcessTable() },
        isSecureInputActive: @escaping @Sendable (pid_t) -> Bool = { TTYInspector.isSecureInputActiveForPID($0) },
        readTTYFlags: @escaping @Sendable (String) -> (isCanon: Bool, isEcho: Bool)? = { TTYInspector.readTTYFlags(ttyPath: $0) },
        resolveTmuxActivePane: @escaping @Sendable (String) -> TmuxPaneInfo? = { TTYInspector.resolveTmuxActivePane(clientTTY: $0) },
        captureTmuxActivePromptLine: @escaping @Sendable (TmuxPaneInfo) -> String? = { TTYInspector.captureTmuxCursorContext(paneID: $0.paneID, cursorY: $0.cursorY, cursorX: $0.cursorX) },
        readAXFocusedTerminalTail: @escaping @Sendable (pid_t) -> AXTerminalTextSnapshot? = { TerminalAccessibilityReader.readFocusedTerminalTail(appPID: $0) }
    ) {
        self.scanProcessTable = scanProcessTable
        self.isSecureInputActive = isSecureInputActive
        self.readTTYFlags = readTTYFlags
        self.resolveTmuxActivePane = resolveTmuxActivePane
        self.captureTmuxActivePromptLine = captureTmuxActivePromptLine
        self.readAXFocusedTerminalTail = readAXFocusedTerminalTail
    }

    public static let live = TTYInspectionProbes()
}

public enum PromptScanOutcome: Equatable, Sendable {
    case detected(DetectedTerminalSnapshot)
    case detectedAXNeedsFocusResolution(candidates: [ProcessRow], matchedLine: String, isUnverifiedSplitPane: Bool = false)
    case needsFocusedTerminalFallback(candidates: [ProcessRow])
    case none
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
        "net.kovidgoyal.kitty",
        "com.stablyai.orca"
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
        let pattern = #"(?i)(password|passphrase|passcode|verification\s+code|one[- ]time\s+(password|code)|(?:2fa|mfa)\s+code|auth(?:entication|enticator)?\s+code|\botp\b|密码|验证码|动态码)(\s+for\s+[^:\r\n]{1,128})?\s*[:：]\s*$"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let tmuxColonWindowTabRegex: NSRegularExpression? = {
        let pattern = #"(?:^|[\s\[│|])\d+:[^\s:*#-]*[^\s\d:*#-][^\s:*#│|]{0,31}\*[Z!~M#*-]{0,3}(?=$|[\s│|])"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let tmuxColonSecondaryWindowTabRegex: NSRegularExpression? = {
        let pattern = #"(?:^|[\s\[│|])\d+:[^\s:*#-]*[^\s\d:*#-][^\s:*#│|]{0,31}[#-][Z!~M#*-]{0,3}(?=$|[\s│|])"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let tmuxSpacedActiveWindowRegex: NSRegularExpression? = {
        let pattern = #"(?:^|[\s│|❐])\d+\s+[^\s:*#-]*[^\s\d:*#-][^\s:*#│|]{0,31}\*[Z!~M#*-]{0,2}(?=$|[\s│|])"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let tmuxPowerlineWindowTabRegex: NSRegularExpression? = {
        let pattern = #"(?:^|[\s│|])\d+\s*[│]\s*(?![/~])[^\s:*#-]*[^\s\d:*#-][^\s:*#│|]{0,31}(?=$|[\s│|])"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let tmuxRoundedWindowBadgeRegex: NSRegularExpression? = {
        let pattern = #"\d+\s+[^\s:*#-]*[^\s\d:*#-][^\s:*#│|]{0,31}"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let tmuxSessionWindowPrefixRegex: NSRegularExpression? = {
        let pattern = #"^\[(?!(?i:error|warn|warning|info|debug|trace|fatal|sudo)\])[^\]\s]{1,32}\]\s+\d+:(?!\d{2}(?:[:\s]|$))[^\s:*#-]*[^\s\d:*#-][^\s]{0,31}"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let gnuScreenActiveWindowRegex: NSRegularExpression? = {
        let pattern = #"(?:^|\s)\d+\*\$(?=\s|$)"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let statusBarClockRegex: NSRegularExpression? = {
        let pattern = #"\b(?:[01]?\d|2[0-3]):[0-5]\d(?::[0-5]\d)?\b"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let verticalBorderChars: Set<Character> = [
        "│", "┃", "║", "├", "┤", "┼", "┣", "┫", "╋", "╠", "╣", "╬"
    ]

    private static let pureVerticalBorderChars: Set<Character> = [
        "│", "┃", "║"
    ]

    private static let horizontalDividerChars: Set<Character> = [
        "─", "━", "═"
    ]

    private static let dividerJunctionChars: Set<Character> = [
        "─", "━", "═", "┬", "┴", "┼", "├", "┤", "┳", "┻", "╋", "╦", "╩", "╬", "╠", "╣", "┣", "┫"
    ]

    private static let boxCornerChars: Set<Character> = [
        "┌", "┐", "└", "┘", "┏", "┓", "┗", "┛", "╔", "╗", "╚", "╝", "╭", "╮", "╰", "╯"
    ]

    private static let remotePasswordCommands: Set<String> = [
        "kinit", "kpasswd", "passwd"
    ]

    private static let allowedStandardBinDirs: Set<String> = [
        "/usr/bin", "/usr/sbin", "/bin", "/sbin",
        "/usr/local/bin", "/opt/homebrew/bin", "/usr/kerberos/bin"
    ]

    private static let nonInteractivePasswordCmdFlags: Set<String> = [
        "-R", "-k", "-kt", "-tk", "-t", "--keytab",
        "-h", "--help", "-V", "--version", "-v", "--validate", "-D"
    ]

    private static let nonCommandTitlePrefixes: Set<String> = [
        "man", "vim", "nvim", "vi", "less", "more", "cat", "echo", "grep", "rg", "awk", "sed"
    ]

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

    public static func isOrcaBundleID(_ bundleID: String?) -> Bool {
        guard let bid = bundleID?.lowercased(), !bid.isEmpty else { return false }
        return bid == "com.stablyai.orca"
            || bid.hasPrefix("com.stablyai.orca.")
            || bid.hasPrefix("com.stablyai.orca-")
    }

    public static func isSupportedTerminal(bundleID: String?, name: String?) -> Bool {
        if let bid = bundleID {
            if supportedTerminalBundleIDs.contains(bid) || isOrcaBundleID(bid) {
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

    private static func extractExecutablePath(from args: String) -> String {
        let chars = Array(args)
        var idx = 0
        while idx + 2 < chars.count {
            if chars[idx] == " ", chars[idx + 1] == "-", !chars[idx + 2].isWhitespace {
                return String(chars[..<idx]).trimmingCharacters(in: .whitespaces)
            }
            idx += 1
        }
        return args
    }

    public static func isOrcaTerminalHostRow(_ row: ProcessRow) -> Bool {
        guard row.tty == "??" else { return false }
        let trimmed = row.args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let execPart = extractExecutablePath(from: trimmed)
        if execPart == "orca-terminal-host" {
            return row.comm.isEmpty || "orca-terminal-host".hasPrefix(row.comm)
        }
        guard execPart.hasPrefix("/"), execPart.hasSuffix("/orca-terminal-host") else {
            return false
        }
        if execPart.contains(" ") {
            let toolBinPrefixes = ["/bin/", "/sbin/", "/usr/bin/", "/usr/sbin/", "/usr/local/bin/", "/opt/homebrew/bin/"]
            if toolBinPrefixes.contains(where: { execPart.hasPrefix($0) }) {
                return false
            }
            guard execPart.hasSuffix("/Contents/MacOS/orca-terminal-host") else {
                return false
            }
            if execPart.contains(" /") {
                return false
            }
        }
        return true
    }

    public static func isOrcaLoginSessionRow(_ row: ProcessRow) -> Bool {
        row.tty.hasPrefix("ttys")
            && (row.comm == "/usr/bin/login" || row.comm == "login")
            && row.args.contains(" orca-tcc-login ")
    }

    private static func orcaHostMatchesChannel(_ hostRow: ProcessRow, bundleID: String) -> Bool {
        let bundleIsDev = bundleID.lowercased().contains("dev")
        let lowArgs = hostRow.args.lowercased()
        let argsHasDev = lowArgs.contains("/orca-dev/") || lowArgs.contains("orca-dev.app")
        let argsHasProd = lowArgs.contains("/orca/") || lowArgs.contains("/orca.app/")
        if bundleIsDev {
            return argsHasDev || !argsHasProd
        }
        return !argsHasDev
    }

    public static func terminalRootPIDs(
        frontAppPID: pid_t,
        frontAppBundleID: String,
        rows: [ProcessRow]
    ) -> Set<Int32> {
        var roots = Set<Int32>()
        if frontAppPID > 0 {
            roots.insert(frontAppPID)
        }
        if isOrcaBundleID(frontAppBundleID) {
            let allHostRows = rows.filter(isOrcaTerminalHostRow)
            if !allHostRows.isEmpty {
                for host in allHostRows where orcaHostMatchesChannel(host, bundleID: frontAppBundleID) {
                    roots.insert(host.pid)
                }
            } else {
                for loginRow in rows where isOrcaLoginSessionRow(loginRow) {
                    roots.insert(loginRow.pid)
                }
            }
        }
        return roots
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
        isDescendant(pid: pid, ofAny: [ancestorPID], rows: rows)
    }

    public static func isDescendant(pid: Int32, ofAny ancestorPIDs: Set<Int32>, rows: [ProcessRow]) -> Bool {
        guard !ancestorPIDs.isEmpty else { return false }
        var parentMap: [Int32: Int32] = [:]
        parentMap.reserveCapacity(rows.count)
        for r in rows {
            parentMap[r.pid] = r.ppid
        }
        return isDescendant(pid: pid, ofAny: ancestorPIDs, parentMap: parentMap)
    }

    private static func isDescendant(pid: Int32, ofAny ancestorPIDs: Set<Int32>, parentMap: [Int32: Int32]) -> Bool {
        var cur = pid
        for _ in 0..<24 {
            if ancestorPIDs.contains(cur) { return true }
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
                let cursorY = cols.count >= 7 ? Int(cols[6].trimmingCharacters(in: .whitespacesAndNewlines)) : nil
                let cursorX = cols.count >= 8 ? Int(cols[7].trimmingCharacters(in: .whitespacesAndNewlines)) : nil
                return TmuxPaneInfo(
                    paneID: cols[1],
                    paneTTY: cols[2],
                    currentCommand: cols[3],
                    panePID: pid,
                    title: title,
                    cursorY: cursorY,
                    cursorX: cursorX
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
            "#{client_tty}\t#{pane_id}\t#{pane_tty}\t#{pane_current_command}\t#{pane_pid}\t#{pane_title}\t#{cursor_y}\t#{cursor_x}"
        ])
        return parseTmuxClientOutput(out, clientTTY: clientTTY)
    }

    /// Reads only the last 3 non-empty lines of a tmux pane in memory to detect remote SSH password/OTP prompts.
    public static func captureTmuxLastLines(paneID: String, socketName: String? = nil) -> String? {
        guard !paneID.isEmpty else { return nil }
        var args: [String] = []
        if let socketName, !socketName.isEmpty {
            args.append(contentsOf: ["-L", socketName])
        }
        args.append(contentsOf: ["capture-pane", "-p", "-t", paneID, "-S", "-4"])
        let out = runTmuxCommand(args)
        let nonEmpty = out.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return nil }
        return nonEmpty.suffix(3).joined(separator: "\n")
    }

    public static func stablePromptKeyHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    public static func matchCursorLines(previousLine: String?, cursorLine: String) -> String? {
        let trimmedCursor = cursorLine.trimmingCharacters(in: .whitespaces)
        guard !trimmedCursor.isEmpty else { return nil }
        if matchesPasswordPromptLine(trimmedCursor) {
            return trimmedCursor
        }
        if (trimmedCursor.hasSuffix(":") || trimmedCursor.hasSuffix("：")),
           let prev = previousLine?.trimmingCharacters(in: .whitespaces),
           !prev.isEmpty {
            let joinedTight = prev + trimmedCursor
            if matchesPasswordPromptLine(joinedTight) {
                return joinedTight
            }
            let joinedSpaced = prev + " " + trimmedCursor
            if matchesPasswordPromptLine(joinedSpaced) {
                return joinedSpaced
            }
        }
        return nil
    }

    private static func matchesRegex(_ regex: NSRegularExpression?, in text: String) -> Bool {
        guard let regex, !text.isEmpty else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func looksLikeShellPromptLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains("❯") || trimmed.contains("➜") || trimmed.contains("✔") || trimmed.contains("✘") {
            return true
        }
        if let last = trimmed.last {
            if ["$", "#", "❯", "➜", "λ", ">"].contains(last) {
                return true
            }
            if last == "%" {
                let prev = trimmed.dropLast().last
                if prev == nil || prev?.isNumber != true {
                    return true
                }
            }
        }
        if trimmed.hasPrefix("~/") || trimmed.contains(" ~/") {
            return true
        }
        return false
    }

    public static func isTmuxStatusBarLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !matchesPasswordPromptLine(trimmed),
              !looksLikeShellPromptLine(trimmed) else {
            return false
        }

        if matchesRegex(tmuxColonWindowTabRegex, in: trimmed) {
            return true
        }
        if matchesRegex(tmuxRoundedWindowBadgeRegex, in: trimmed) {
            return true
        }
        if matchesRegex(gnuScreenActiveWindowRegex, in: trimmed) {
            return true
        }

        let hasMultiplexerDecor = trimmed.contains("")
            || trimmed.contains("")
            || trimmed.contains("")
            || trimmed.contains("")
            || trimmed.contains("")
            || trimmed.contains("")
            || trimmed.contains("❐")
            || trimmed.contains("│")
            || trimmed.contains("|")
            || trimmed.contains("   ")
            || matchesRegex(statusBarClockRegex, in: trimmed)

        if matchesRegex(tmuxColonSecondaryWindowTabRegex, in: trimmed) && hasMultiplexerDecor {
            return true
        }
        if matchesRegex(tmuxSpacedActiveWindowRegex, in: trimmed) && hasMultiplexerDecor {
            return true
        }
        if trimmed.contains("❐") && (trimmed.contains("│") || matchesRegex(statusBarClockRegex, in: trimmed)) {
            return true
        }
        if matchesRegex(tmuxPowerlineWindowTabRegex, in: trimmed)
            && (trimmed.contains("") || trimmed.contains("") || matchesRegex(statusBarClockRegex, in: trimmed)) {
            return true
        }
        if matchesRegex(tmuxSessionWindowPrefixRegex, in: trimmed) && hasMultiplexerDecor {
            return true
        }
        return false
    }

    private static func isLikelyCustomStatusBarLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !matchesPasswordPromptLine(trimmed),
              !looksLikeShellPromptLine(trimmed) else {
            return false
        }
        let hasClock = matchesRegex(statusBarClockRegex, in: trimmed)
        let hasBarStructure = trimmed.contains("   ")
            || trimmed.contains("│")
            || trimmed.contains("|")
            || trimmed.contains("")
            || trimmed.contains("")
            || trimmed.contains("")
            || trimmed.contains("")
        return hasClock && hasBarStructure
    }

    private static func isLikelySecondaryStatusBarLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !matchesPasswordPromptLine(trimmed),
              !looksLikeShellPromptLine(trimmed) else {
            return false
        }
        return trimmed.contains("|")
            || trimmed.contains("│")
            || trimmed.contains("")
            || trimmed.contains("")
            || trimmed.contains("   ")
            || matchesRegex(statusBarClockRegex, in: trimmed)
    }

    private static func stripTrailingTmuxStatusBar(from lines: [String]) -> (contentLines: [String], strippedStatusBar: Bool) {
        var endIdx = lines.count
        while endIdx > 0 && lines[endIdx - 1].trimmingCharacters(in: .whitespaces).isEmpty {
            endIdx -= 1
        }
        guard endIdx > 0 else { return ([], false) }

        let lastIdx = endIdx - 1
        var blanksAboveLast = 0
        var scan = lastIdx - 1
        while scan >= 0 && lines[scan].trimmingCharacters(in: .whitespaces).isEmpty {
            blanksAboveLast += 1
            scan -= 1
        }

        // Case 1: Bottom line is itself a recognized tmux/multiplexer status bar (or custom bar pinned after >=2 blank lines).
        if isTmuxStatusBarLine(lines[lastIdx])
            || (blanksAboveLast >= 2 && isLikelyCustomStatusBarLine(lines[lastIdx])) {
            var cutIdx = lastIdx
            // Support 2-line bottom status bars where status-format[0] sits directly above status-format[1].
            if blanksAboveLast == 0 && cutIdx >= 1 {
                let aboveLine = lines[cutIdx - 1]
                if isTmuxStatusBarLine(aboveLine) {
                    cutIdx -= 1
                } else if isLikelySecondaryStatusBarLine(aboveLine) {
                    var blanksAboveSecond = 0
                    var s2 = cutIdx - 2
                    while s2 >= 0 && lines[s2].trimmingCharacters(in: .whitespaces).isEmpty {
                        blanksAboveSecond += 1
                        s2 -= 1
                    }
                    if blanksAboveSecond >= 2 {
                        cutIdx -= 1
                    }
                }
            }
            return (Array(lines[0..<cutIdx]), true)
        }

        // Case 2: 2-line bottom status bar where primary tmux bar is on row H-2 and secondary status line sits directly below on row H-1.
        if blanksAboveLast == 0 && lastIdx >= 1
            && isTmuxStatusBarLine(lines[lastIdx - 1])
            && isLikelySecondaryStatusBarLine(lines[lastIdx]) {
            return (Array(lines[0..<(lastIdx - 1)]), true)
        }

        return (Array(lines[0..<endIdx]), false)
    }

    private static func displayCellWidth(of ch: Character) -> Int {
        var width = 0
        for scalar in ch.unicodeScalars {
            let v = scalar.value
            if scalar.properties.generalCategory == .nonspacingMark
                || scalar.properties.generalCategory == .enclosingMark
                || scalar.properties.generalCategory == .format {
                continue
            }
            if scalar.properties.isEmojiPresentation
                || (0x1100...0x115F).contains(v)
                || (0x2329...0x232A).contains(v)
                || (0x2E80...0x303E).contains(v)
                || (0x3040...0xA4CF).contains(v)
                || (0xAC00...0xD7A3).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0xFE10...0xFE19).contains(v)
                || (0xFE30...0xFE6F).contains(v)
                || (0xFF00...0xFF60).contains(v)
                || (0xFFE0...0xFFE6).contains(v)
                || (0x1F300...0x1FAFF).contains(v)
                || (0x20000...0x3FFFD).contains(v) {
                width = max(width, 2)
            } else {
                width = max(width, 1)
            }
        }
        return width
    }

    private static func lineDisplayWidth(_ line: String) -> Int {
        line.reduce(0) { $0 + displayCellWidth(of: $1) }
    }

    private static func isHorizontalPaneDivider(_ line: String, requiredMinWidth: Int) -> Bool {
        // Must start at the left edge of the slice with a horizontal divider or junction char
        // (prevents right-half `├───` in main-vertical splits from slicing across the left pane).
        guard let first = line.first, dividerJunctionChars.contains(first) else {
            return false
        }
        let trimmedRight = String(line.reversed().drop(while: { $0.isWhitespace }).reversed())
        let width = lineDisplayWidth(trimmedRight)
        guard width >= max(16, requiredMinWidth) else { return false }

        var horizCount = 0
        var allowedCount = 0
        for ch in trimmedRight {
            if boxCornerChars.contains(ch) {
                return false
            }
            if horizontalDividerChars.contains(ch) {
                horizCount += 1
                allowedCount += 1
            } else if dividerJunctionChars.contains(ch) || ch.isWhitespace {
                allowedCount += 1
            }
        }
        guard horizCount >= max(12, requiredMinWidth * 6 / 10) else { return false }
        return allowedCount * 10 >= trimmedRight.count * 7
    }

    private static func findVerticalPaneDividerColumns(in lines: [String]) -> [Int] {
        let nonEmpty = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard nonEmpty.count >= 2, let lastNonEmpty = nonEmpty.last else { return [] }
        // Fast path: 99% of non-split frames have no vertical border on the last non-empty row.
        guard lastNonEmpty.contains(where: { verticalBorderChars.contains($0) }) else {
            return []
        }

        var countsByCol: [Int: Int] = [:]
        var lastLineCols = Set<Int>()
        var cornerDisqualifiedCols = Set<Int>()
        for (idx, line) in nonEmpty.enumerated() {
            let isLast = idx == nonEmpty.count - 1
            var col = 0
            for ch in line {
                if boxCornerChars.contains(ch) {
                    cornerDisqualifiedCols.insert(col)
                } else if verticalBorderChars.contains(ch) {
                    countsByCol[col, default: 0] += 1
                    if isLast {
                        lastLineCols.insert(col)
                    }
                }
                col += displayCellWidth(of: ch)
            }
        }

        let minHits = max(2, (nonEmpty.count + 1) / 2)
        return countsByCol
            .filter { col, count in
                col > 0
                    && count >= minHits
                    && lastLineCols.contains(col)
                    && !cornerDisqualifiedCols.contains(col)
            }
            .map(\.key)
            .sorted()
    }

    private static func splitLine(_ line: String, atDisplayColumns splitCols: [Int]) -> [String] {
        guard !splitCols.isEmpty else { return [line] }
        var segments = Array(repeating: "", count: splitCols.count + 1)
        var segIdx = 0
        var col = 0
        for ch in line {
            while segIdx < splitCols.count && col > splitCols[segIdx] {
                segIdx += 1
            }
            if segIdx < splitCols.count && col == splitCols[segIdx] && verticalBorderChars.contains(ch) {
                segIdx += 1
                col += displayCellWidth(of: ch)
                continue
            }
            segments[segIdx].append(ch)
            col += displayCellWidth(of: ch)
        }
        return segments
    }

    private static func matchLastNonEmptyLine(in lines: [String]) -> String? {
        var trimmed = lines
        while let last = trimmed.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            trimmed.removeLast()
        }
        guard let lastLine = trimmed.last else { return nil }
        let prevLine = trimmed.count >= 2 ? trimmed[trimmed.count - 2] : nil
        return matchCursorLines(previousLine: prevLine, cursorLine: lastLine)
    }

    private static func extractPromptFromTmuxPaneGrid(_ lines: [String], depth: Int = 0) -> String? {
        guard depth < 4, !lines.isEmpty else { return nil }

        // 1. Check slice-spanning horizontal pane dividers (starting at col 0 and spanning >=80% of slice width).
        let maxWidth = lines.reduce(0) { max($0, lineDisplayWidth($1)) }
        let requiredHorizWidth = max(16, maxWidth * 8 / 10)
        let horizIndices = lines.indices.filter { isHorizontalPaneDivider(lines[$0], requiredMinWidth: requiredHorizWidth) }
        if !horizIndices.isEmpty {
            var bands: [[String]] = []
            var start = 0
            for dividerIdx in horizIndices {
                if dividerIdx > start {
                    bands.append(Array(lines[start..<dividerIdx]))
                }
                start = dividerIdx + 1
            }
            if start < lines.count {
                bands.append(Array(lines[start..<lines.count]))
            }
            for band in bands {
                if let matched = extractPromptFromTmuxPaneGrid(band, depth: depth + 1) {
                    return matched
                }
            }
            return nil
        }

        // 2. Check vertical pane dividers spanning this slice.
        let splitCols = findVerticalPaneDividerColumns(in: lines)
        if !splitCols.isEmpty {
            let paneCount = splitCols.count + 1
            var paneLines = Array(repeating: [String](), count: paneCount)
            for line in lines {
                let parts = splitLine(line, atDisplayColumns: splitCols)
                for i in 0..<paneCount {
                    paneLines[i].append(parts[i])
                }
            }
            for subPane in paneLines {
                if let matched = extractPromptFromTmuxPaneGrid(subPane, depth: depth + 1) {
                    return matched
                }
            }
            return nil
        }

        // 3. Leaf pane: inspect only its own last non-empty line (and predecessor for wrapped prompts).
        return matchLastNonEmptyLine(in: lines)
    }

    private static func matchVerticalSplitCursorLine(
        previousLine: String?,
        cursorLine: String,
        cursorX: Int?
    ) -> String? {
        var borderCols: [Int] = []
        var col = 0
        for ch in cursorLine {
            if pureVerticalBorderChars.contains(ch) {
                borderCols.append(col)
            }
            col += displayCellWidth(of: ch)
        }
        guard !borderCols.isEmpty else { return nil }

        let currParts = splitLine(cursorLine, atDisplayColumns: borderCols)
        let prevParts = previousLine.map { splitLine($0, atDisplayColumns: borderCols) }

        if let cursorX, cursorX >= 0 {
            var segIdx = 0
            while segIdx < borderCols.count && cursorX > borderCols[segIdx] {
                segIdx += 1
            }
            if segIdx < currParts.count {
                let prevSeg = (prevParts != nil && segIdx < prevParts!.count) ? prevParts![segIdx] : nil
                return matchCursorLines(previousLine: prevSeg, cursorLine: currParts[segIdx])
            }
        }

        // Without cursorX, reject table-like rows framed by a leading border (`│ cell │`) or box corners.
        let trimmed = cursorLine.trimmingCharacters(in: .whitespaces)
        if let first = trimmed.first, pureVerticalBorderChars.contains(first) || boxCornerChars.contains(first) {
            return nil
        }

        for idx in 0..<currParts.count {
            let prevSeg = (prevParts != nil && idx < prevParts!.count) ? prevParts![idx] : nil
            if let matched = matchCursorLines(previousLine: prevSeg, cursorLine: currParts[idx]) {
                return matched
            }
        }
        return nil
    }

    public struct ActivePromptMatch: Equatable, Sendable {
        public let line: String
        public let isUnverifiedSplitPane: Bool
    }

    public static func extractActivePromptMatch(
        fromScreenText text: String,
        cursorUTF16Offset: Int? = nil
    ) -> ActivePromptMatch? {
        if let offset = cursorUTF16Offset, offset > 0, offset <= text.utf16.count {
            let utf16 = text.utf16
            let cursorIdx = utf16.index(utf16.startIndex, offsetBy: offset)

            var lineStart = cursorIdx
            while lineStart > utf16.startIndex {
                let prev = utf16.index(before: lineStart)
                if utf16[prev] == 0x0A {
                    break
                }
                lineStart = prev
            }

            var lineEnd = cursorIdx
            while lineEnd < utf16.endIndex {
                if utf16[lineEnd] == 0x0A {
                    break
                }
                lineEnd = utf16.index(after: lineEnd)
            }

            let cursorLine = String(decoding: utf16[lineStart..<lineEnd], as: UTF16.self)
                .replacingOccurrences(of: "\r", with: "")

            var prevLine: String?
            if lineStart > utf16.startIndex {
                let prevEnd = utf16.index(before: lineStart)
                var prevStart = prevEnd
                while prevStart > utf16.startIndex {
                    let before = utf16.index(before: prevStart)
                    if utf16[before] == 0x0A {
                        break
                    }
                    prevStart = before
                }
                prevLine = String(decoding: utf16[prevStart..<prevEnd], as: UTF16.self)
                    .replacingOccurrences(of: "\r", with: "")
            }

            if let direct = matchCursorLines(previousLine: prevLine, cursorLine: cursorLine) {
                return ActivePromptMatch(line: direct, isUnverifiedSplitPane: false)
            }
            let prefixToCursor = String(decoding: utf16[lineStart..<cursorIdx], as: UTF16.self)
            let cursorCol = prefixToCursor.reduce(0) { $0 + displayCellWidth(of: $1) }
            if let splitMatch = matchVerticalSplitCursorLine(previousLine: prevLine, cursorLine: cursorLine, cursorX: cursorCol) {
                return ActivePromptMatch(line: splitMatch, isUnverifiedSplitPane: false)
            }
            return nil
        }

        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let allLines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var (contentLines, strippedStatusBar) = stripTrailingTmuxStatusBar(from: allLines)

        // Also detect top tmux status bar (`status-position top`) without disturbing single-pane content.
        var hasTopStatusBar = false
        if !strippedStatusBar,
           let firstNonEmptyIdx = contentLines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
           isTmuxStatusBarLine(contentLines[firstNonEmptyIdx]) {
            hasTopStatusBar = true
            contentLines = Array(contentLines[(firstNonEmptyIdx + 1)...])
        }

        if let direct = matchLastNonEmptyLine(in: contentLines) {
            return ActivePromptMatch(line: direct, isUnverifiedSplitPane: false)
        }

        let hasTmuxContext = strippedStatusBar || hasTopStatusBar
        if hasTmuxContext || !findVerticalPaneDividerColumns(in: contentLines).isEmpty {
            if let splitMatch = extractPromptFromTmuxPaneGrid(contentLines) {
                return ActivePromptMatch(line: splitMatch, isUnverifiedSplitPane: true)
            }
        }

        return nil
    }

    public static func extractActivePromptLine(fromScreenText text: String, cursorUTF16Offset: Int? = nil) -> String? {
        extractActivePromptMatch(fromScreenText: text, cursorUTF16Offset: cursorUTF16Offset)?.line
    }

    public static func captureTmuxCursorContext(
        paneID: String,
        cursorY: Int?,
        cursorX: Int? = nil,
        socketName: String? = nil
    ) -> String? {
        guard !paneID.isEmpty else { return nil }
        if let y = cursorY, y >= 0 {
            let startRow = max(0, y - 1)
            var args: [String] = []
            if let socketName, !socketName.isEmpty {
                args.append(contentsOf: ["-L", socketName])
            }
            args.append(contentsOf: ["capture-pane", "-p", "-t", paneID, "-S", "\(startRow)", "-E", "\(y)"])
            var out = runTmuxCommand(args)
            guard !out.isEmpty else { return nil }
            if out.hasSuffix("\n") {
                out.removeLast()
            }
            let lines = out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard let cursorLine = lines.last else { return nil }
            let prevLine = lines.count >= 2 ? lines[lines.count - 2] : nil
            if let direct = matchCursorLines(previousLine: prevLine, cursorLine: cursorLine) {
                return direct
            }
            return matchVerticalSplitCursorLine(previousLine: prevLine, cursorLine: cursorLine, cursorX: cursorX)
        }

        guard let tail = captureTmuxLastLines(paneID: paneID, socketName: socketName) else { return nil }
        return extractActivePromptLine(fromScreenText: tail, cursorUTF16Offset: nil)
    }

    public static func matchesRemotePasswordCommandTitle(_ title: String) -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let direct = matchPasswordCommandSegment(trimmed) {
            return direct
        }

        // Recognize tmux `set-titles` default format `<session>:<index>:<cmd>` (with optional ` - "<pane_title>"` suffix).
        let beforeDash = trimmed.range(of: " - ").map { String(trimmed[..<$0.lowerBound]) } ?? trimmed
        let colonParts = beforeDash.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        if colonParts.count == 3,
           !colonParts[0].isEmpty,
           !colonParts[0].contains(" "),
           !nonCommandTitlePrefixes.contains(colonParts[0].lowercased()),
           let windowIdx = Int(colonParts[1]), windowIdx >= 0,
           let matched = matchPasswordCommandSegment(String(colonParts[2])) {
            return matched
        }

        for separator in [": ", " — ", " – ", " - "] {
            if let range = trimmed.range(of: separator) {
                let prefix = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                if prefix.isEmpty || prefix.contains(" ") {
                    continue
                }
                if nonCommandTitlePrefixes.contains(prefix.lowercased()) {
                    continue
                }
                let segment = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if let matched = matchPasswordCommandSegment(segment) {
                    return matched
                }
            }
        }
        return nil
    }

    private static func matchPasswordCommandSegment(_ segment: String) -> String? {
        let tokens = segment.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let first = tokens.first, !first.isEmpty else { return nil }

        if first.contains("/") {
            if first.hasPrefix("~") || first.hasPrefix("./") || first.hasPrefix("../") {
                return nil
            }
            let dir = (first as NSString).deletingLastPathComponent
            guard allowedStandardBinDirs.contains(dir) else {
                return nil
            }
        }

        let base = (first as NSString).lastPathComponent.lowercased()
        guard remotePasswordCommands.contains(base) else { return nil }

        for tok in tokens.dropFirst() where tok.hasPrefix("-") {
            if nonInteractivePasswordCmdFlags.contains(tok) {
                return nil
            }
            if tok.hasPrefix("-kt") || tok.hasPrefix("--keytab") {
                return nil
            }
        }
        return base
    }

    private static func isKerberosRealmPrompt(_ line: String) -> Bool {
        guard let atIdx = line.lastIndex(of: "@") else { return false }
        let afterAt = line[line.index(after: atIdx)...]
        let realmEnd = afterAt.firstIndex(where: { $0 == "'" || $0 == ":" || $0 == "：" || $0.isWhitespace }) ?? afterAt.endIndex
        let realm = String(afterAt[..<realmEnd])
        guard !realm.isEmpty else { return false }
        let allowedChars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard realm.unicodeScalars.allSatisfy({ allowedChars.contains($0) }) else { return false }
        return realm.unicodeScalars.contains(where: { $0.value >= 65 && $0.value <= 90 })
    }

    public static func inferPromptHint(matchedLine: String?, remoteCommandTitle: String?) -> String? {
        var parts: [String] = []
        if let cmd = remoteCommandTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty {
            parts.append(cmd)
        }
        if let line = matchedLine?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty {
            if isKerberosRealmPrompt(line) && !parts.contains(where: { $0.lowercased() == "kinit" }) {
                parts.append("kinit")
            }
            parts.append(line)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    public static func scanActivePromptInFrontmostApp(
        frontAppPID: pid_t,
        frontAppBundleID: String,
        frontAppName: String,
        checkRemotePrompt: Bool = true,
        probes: TTYInspectionProbes = .live
    ) -> PromptScanOutcome {
        let rows = probes.scanProcessTable()
        let secureForApp = !isOrcaBundleID(frontAppBundleID) && probes.isSecureInputActive(frontAppPID)
        let roots = terminalRootPIDs(frontAppPID: frontAppPID, frontAppBundleID: frontAppBundleID, rows: rows)
        let fgByTTY = foregroundProcessesByTTY(underAny: roots, rows: rows)

        var directRemoteCandidates: [ProcessRow] = []

        // Branch A & B: check tmux-attached clients first (inner pane is more specific), then direct TTYs.
        for (_, row) in fgByTTY.sorted(by: { $0.key < $1.key }) {
            let cmd = truncateCommand(row.args)

            if isTmuxCommand(row.comm) || isTmuxCommand(row.args) {
                if let pane = probes.resolveTmuxActivePane(row.ttyPath) {
                    let paneFg = foregroundProcess(onTTY: pane.paneTTY, rows: rows)
                    let effectiveCmdRaw = paneFg?.args ?? pane.currentCommand
                    let effectiveCmd = truncateCommand(effectiveCmdRaw)
                    let effectivePID = paneFg?.pid ?? pane.panePID
                    let title = pane.title.isEmpty ? "tmux · \(pane.currentCommand)" : "tmux · \(pane.title)"

                    if !isLocalInteractiveShell(effectiveCmdRaw),
                       let flags = probes.readTTYFlags(pane.paneTTY) {
                        if flags.isCanon && !flags.isEcho {
                            let hint = inferPromptHint(
                                matchedLine: nil,
                                remoteCommandTitle: matchesRemotePasswordCommandTitle(effectiveCmdRaw)
                            )
                            let info = GhosttyTerminalInfo(
                                id: pane.paneID,
                                name: title,
                                tty: pane.paneTTY,
                                pid: effectivePID,
                                safety: .safePasswordPrompt(terminalTitle: title),
                                foregroundCommand: effectiveCmd,
                                tmuxPaneID: pane.paneID,
                                appBundleID: frontAppBundleID,
                                appPID: frontAppPID,
                                promptHint: hint
                            )
                            return .detected(DetectedTerminalSnapshot(
                                terminal: info,
                                autoPromptKey: "tmux|\(pane.paneID)|\(pane.paneTTY)|\(effectivePID)"
                            ))
                        }
                        if checkRemotePrompt && !flags.isCanon && !flags.isEcho
                            && (isRemoteInteractiveCommand(effectiveCmdRaw) || isRemoteInteractiveCommand(pane.currentCommand)),
                           let matchedLine = probes.captureTmuxActivePromptLine(pane) {
                            let hint = inferPromptHint(
                                matchedLine: matchedLine,
                                remoteCommandTitle: matchesRemotePasswordCommandTitle(pane.title)
                            )
                            let info = GhosttyTerminalInfo(
                                id: pane.paneID,
                                name: title,
                                tty: pane.paneTTY,
                                pid: effectivePID,
                                safety: .safePasswordPrompt(terminalTitle: title),
                                foregroundCommand: effectiveCmd,
                                tmuxPaneID: pane.paneID,
                                appBundleID: frontAppBundleID,
                                appPID: frontAppPID,
                                promptHint: hint
                            )
                            return .detected(DetectedTerminalSnapshot(
                                terminal: info,
                                autoPromptKey: "tmux-remote|\(pane.paneID)|\(stablePromptKeyHash(matchedLine))"
                            ))
                        }
                    }
                }
                continue
            }

            // Direct TTY under terminal app (Ghostty window, Ghostty Quick Terminal, iTerm2, T3 Code, etc.).
            if isLocalInteractiveShell(row.args) {
                continue
            }
            if let flags = probes.readTTYFlags(row.ttyPath) {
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
                        appPID: frontAppPID,
                        promptHint: matchesRemotePasswordCommandTitle(row.args)
                    )
                    return .detected(DetectedTerminalSnapshot(
                        terminal: info,
                        autoPromptKey: "direct|\(row.ttyPath)|\(row.pid)"
                    ))
                }
                if checkRemotePrompt && !flags.isCanon && !flags.isEcho
                    && (isRemoteInteractiveCommand(row.comm) || isRemoteInteractiveCommand(row.args)) {
                    directRemoteCandidates.append(row)
                }
            }
        }

        if !directRemoteCandidates.isEmpty {
            if let axSnap = probes.readAXFocusedTerminalTail(frontAppPID),
               let promptMatch = extractActivePromptMatch(
                   fromScreenText: axSnap.text,
                   cursorUTF16Offset: axSnap.cursorUTF16Offset
               ) {
                if directRemoteCandidates.count == 1,
                   let resolved = resolveDetectedAXRemotePrompt(
                       candidates: directRemoteCandidates,
                       matchedLine: promptMatch.line,
                       isUnverifiedSplitPane: promptMatch.isUnverifiedSplitPane,
                       focusedGhostty: nil,
                       frontAppPID: frontAppPID,
                       frontAppBundleID: frontAppBundleID,
                       frontAppName: frontAppName
                   ) {
                    return .detected(resolved)
                }
                return .detectedAXNeedsFocusResolution(
                    candidates: directRemoteCandidates,
                    matchedLine: promptMatch.line,
                    isUnverifiedSplitPane: promptMatch.isUnverifiedSplitPane
                )
            }
            return .needsFocusedTerminalFallback(candidates: directRemoteCandidates)
        }

        return .none
    }

    public static func resolveDetectedAXRemotePrompt(
        candidates: [ProcessRow],
        matchedLine: String,
        isUnverifiedSplitPane: Bool = false,
        focusedGhostty: FocusedGhosttyTerminal?,
        frontAppPID: pid_t,
        frontAppBundleID: String,
        frontAppName: String
    ) -> DetectedTerminalSnapshot? {
        guard !candidates.isEmpty else { return nil }
        let chosen: ProcessRow
        if let focused = focusedGhostty,
           let matchedRow = candidates.first(where: { $0.ttyPath == focused.tty }) {
            chosen = matchedRow
        } else {
            chosen = candidates[0]
        }
        let cmd = truncateCommand(chosen.args)
        let title = "\(frontAppName) · \(cmd)"
        let matchedTitleCmd = focusedGhostty.flatMap { matchesRemotePasswordCommandTitle($0.title) }
        let hint = inferPromptHint(matchedLine: matchedLine, remoteCommandTitle: matchedTitleCmd)
        let termID = (focusedGhostty?.tty == chosen.ttyPath ? focusedGhostty?.id : nil) ?? chosen.ttyPath
        let safety: TerminalSafetyState = isUnverifiedSplitPane
            ? .remoteRawSession(terminalTitle: title, command: cmd)
            : .safePasswordPrompt(terminalTitle: title)
        let info = GhosttyTerminalInfo(
            id: termID,
            name: title,
            tty: chosen.ttyPath,
            pid: chosen.pid,
            safety: safety,
            foregroundCommand: cmd,
            tmuxPaneID: nil,
            appBundleID: frontAppBundleID,
            appPID: frontAppPID,
            promptHint: hint
        )
        return DetectedTerminalSnapshot(
            terminal: info,
            autoPromptKey: "direct-ax|\(chosen.ttyPath)|\(chosen.pid)|\(stablePromptKeyHash(matchedLine))"
        )
    }

    public static func evaluateDirectRemoteFallback(
        candidates: [ProcessRow],
        focusedGhostty: FocusedGhosttyTerminal?,
        frontAppPID: pid_t,
        frontAppBundleID: String,
        frontAppName: String
    ) -> DetectedTerminalSnapshot? {
        guard let focused = focusedGhostty,
              let row = candidates.first(where: { $0.ttyPath == focused.tty }),
              let matchedCmd = matchesRemotePasswordCommandTitle(focused.title) else {
            return nil
        }
        let cmd = truncateCommand(row.args)
        let bannerTitle = "\(frontAppName) · \(matchedCmd)"
        let info = GhosttyTerminalInfo(
            id: focused.id,
            name: "\(bannerTitle) (\(cmd))",
            tty: row.ttyPath,
            pid: row.pid,
            safety: .remoteRawSession(terminalTitle: bannerTitle, command: cmd),
            foregroundCommand: cmd,
            tmuxPaneID: nil,
            appBundleID: frontAppBundleID,
            appPID: frontAppPID,
            promptHint: matchedCmd
        )
        return DetectedTerminalSnapshot(
            terminal: info,
            autoPromptKey: "direct-title|\(row.ttyPath)|\(row.pid)|\(matchedCmd)"
        )
    }

    private static func foregroundProcessesByTTY(underAny ancestorPIDs: Set<Int32>, rows: [ProcessRow]) -> [String: ProcessRow] {
        guard !ancestorPIDs.isEmpty else { return [:] }
        var parentMap: [Int32: Int32] = [:]
        parentMap.reserveCapacity(rows.count)
        for r in rows {
            parentMap[r.pid] = r.ppid
        }
        var candidatesByTTY: [String: [ProcessRow]] = [:]
        for row in rows where row.isForegroundOnTTY {
            if isDescendant(pid: row.pid, ofAny: ancestorPIDs, parentMap: parentMap) {
                candidatesByTTY[row.tty, default: []].append(row)
            }
        }
        var fgByTTY: [String: ProcessRow] = [:]
        fgByTTY.reserveCapacity(candidatesByTTY.count)
        for (tty, candidates) in candidatesByTTY {
            let candidatePIDs = Set(candidates.map(\.pid))
            var ancestorPIDsOnTTY = Set<Int32>()
            for candidate in candidates {
                var cur = parentMap[candidate.pid]
                var visited = Set<Int32>([candidate.pid])
                for _ in 0..<24 {
                    guard let next = cur, next > 1, visited.insert(next).inserted else { break }
                    if candidatePIDs.contains(next) {
                        ancestorPIDsOnTTY.insert(next)
                    }
                    cur = parentMap[next]
                }
            }
            let leaves = candidates.filter { !ancestorPIDsOnTTY.contains($0.pid) }
            let pool = leaves.isEmpty ? candidates : leaves
            if let chosen = pool.max(by: { $0.pid < $1.pid }) {
                fgByTTY[tty] = chosen
            }
        }
        return fgByTTY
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
        return ["ssh", "autossh", "mosh", "mosh-client", "et", "telnet", "sftp", "scp"].contains(base)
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
        checkRemotePrompt: Bool = true,
        focusedGhostty: FocusedGhosttyTerminal? = nil,
        probes: TTYInspectionProbes = .live
    ) -> DetectedTerminalSnapshot? {
        switch scanActivePromptInFrontmostApp(
            frontAppPID: frontAppPID,
            frontAppBundleID: frontAppBundleID,
            frontAppName: frontAppName,
            checkRemotePrompt: checkRemotePrompt,
            probes: probes
        ) {
        case let .detected(snap):
            return snap
        case let .detectedAXNeedsFocusResolution(candidates, matchedLine, isUnverifiedSplitPane):
            return resolveDetectedAXRemotePrompt(
                candidates: candidates,
                matchedLine: matchedLine,
                isUnverifiedSplitPane: isUnverifiedSplitPane,
                focusedGhostty: focusedGhostty,
                frontAppPID: frontAppPID,
                frontAppBundleID: frontAppBundleID,
                frontAppName: frontAppName
            )
        case let .needsFocusedTerminalFallback(candidates):
            return evaluateDirectRemoteFallback(
                candidates: candidates,
                focusedGhostty: focusedGhostty,
                frontAppPID: frontAppPID,
                frontAppBundleID: frontAppBundleID,
                frontAppName: frontAppName
            )
        case .none:
            return nil
        }
    }

    /// Best-effort snapshot for manual Quick Access (⌥⌘\): returns active prompt if found, or a safe fallback info.
    public static func inspectFrontmostTerminalForHUD(
        frontAppPID: pid_t,
        frontAppBundleID: String,
        frontAppName: String,
        focusedGhostty: FocusedGhosttyTerminal? = nil,
        probes: TTYInspectionProbes = .live
    ) -> GhosttyTerminalInfo? {
        if let active = findActivePromptInFrontmostApp(
            frontAppPID: frontAppPID,
            frontAppBundleID: frontAppBundleID,
            frontAppName: frontAppName,
            checkRemotePrompt: true,
            focusedGhostty: focusedGhostty,
            probes: probes
        ) {
            return active.terminal
        }

        let rows = probes.scanProcessTable()
        let roots = terminalRootPIDs(frontAppPID: frontAppPID, frontAppBundleID: frontAppBundleID, rows: rows)
        let fgByTTY = foregroundProcessesByTTY(underAny: roots, rows: rows)
        let orderedRows = fgByTTY.values.sorted { lhs, rhs in
            let lhsFocused = focusedGhostty?.tty == lhs.ttyPath
            let rhsFocused = focusedGhostty?.tty == rhs.ttyPath
            if lhsFocused != rhsFocused {
                return lhsFocused
            }
            return lhs.tty < rhs.tty
        }

        for row in orderedRows {
            if isTmuxCommand(row.comm) || isTmuxCommand(row.args),
               let pane = probes.resolveTmuxActivePane(row.ttyPath) {
                let paneFg = foregroundProcess(onTTY: pane.paneTTY, rows: rows)
                let cmdRaw = paneFg?.args ?? pane.currentCommand
                let title = pane.title.isEmpty ? "tmux · \(pane.currentCommand)" : "tmux · \(pane.title)"
                let state = classifyTTY(
                    ttyPath: pane.paneTTY,
                    terminalTitle: title,
                    foregroundCommand: truncateCommand(cmdRaw),
                    secureInputActiveForGhostty: false,
                    readTTYFlags: probes.readTTYFlags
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

            if !isLocalInteractiveShell(row.args),
               (isRemoteInteractiveCommand(row.comm) || isRemoteInteractiveCommand(row.args)),
               let flags = probes.readTTYFlags(row.ttyPath),
               !flags.isCanon && !flags.isEcho {
                let cmd = truncateCommand(row.args)
                let title = "\(frontAppName) · \(cmd)"
                let termID = (focusedGhostty?.tty == row.ttyPath ? focusedGhostty?.id : nil) ?? row.ttyPath
                return GhosttyTerminalInfo(
                    id: termID,
                    name: title,
                    tty: row.ttyPath,
                    pid: row.pid,
                    safety: .remoteRawSession(terminalTitle: title, command: cmd),
                    foregroundCommand: cmd,
                    tmuxPaneID: nil,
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

    private static func classifyTTY(
        ttyPath: String,
        terminalTitle: String,
        foregroundCommand: String,
        secureInputActiveForGhostty: Bool,
        readTTYFlags: (String) -> (isCanon: Bool, isEcho: Bool)?
    ) -> TerminalSafetyState {
        if secureInputActiveForGhostty {
            return .safePasswordPrompt(terminalTitle: terminalTitle)
        }
        guard !ttyPath.isEmpty else {
            return .unknown(reason: "未获取到终端 TTY")
        }
        guard let flags = readTTYFlags(ttyPath) else {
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

    /// Classifies a TTY into green (safe password prompt), yellow (remote raw session), or red (plain echo blocked).
    public static func inspect(
        ttyPath: String,
        terminalTitle: String,
        foregroundCommand: String,
        secureInputActiveForGhostty: Bool
    ) -> TerminalSafetyState {
        classifyTTY(
            ttyPath: ttyPath,
            terminalTitle: terminalTitle,
            foregroundCommand: foregroundCommand,
            secureInputActiveForGhostty: secureInputActiveForGhostty,
            readTTYFlags: { readTTYFlags(ttyPath: $0) }
        )
    }
}

public extension GhosttyTerminalInfo {
    var supportsDirectInjectionChannel: Bool {
        if let paneID = tmuxPaneID, !paneID.isEmpty {
            return true
        }
        return appBundleID == GhosttyBridge.bundleIdentifier && !tty.isEmpty
    }

    var willDirectInjectOnPrimaryAction: Bool {
        safety.allowsDirectInjection && supportsDirectInjectionChannel
    }
}
