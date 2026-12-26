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

    public init(
        paneID: String,
        paneTTY: String,
        currentCommand: String,
        panePID: Int32,
        title: String,
        cursorY: Int? = nil
    ) {
        self.paneID = paneID
        self.paneTTY = paneTTY
        self.currentCommand = currentCommand
        self.panePID = panePID
        self.title = title
        self.cursorY = cursorY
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
        captureTmuxActivePromptLine: @escaping @Sendable (TmuxPaneInfo) -> String? = { TTYInspector.captureTmuxCursorContext(paneID: $0.paneID, cursorY: $0.cursorY) },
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
    case detectedAXNeedsFocusResolution(candidates: [ProcessRow], matchedLine: String)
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
                return TmuxPaneInfo(
                    paneID: cols[1],
                    paneTTY: cols[2],
                    currentCommand: cols[3],
                    panePID: pid,
                    title: title,
                    cursorY: cursorY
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
            "#{client_tty}\t#{pane_id}\t#{pane_tty}\t#{pane_current_command}\t#{pane_pid}\t#{pane_title}\t#{cursor_y}"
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

    public static func extractActivePromptLine(fromScreenText text: String, cursorUTF16Offset: Int? = nil) -> String? {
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

            return matchCursorLines(previousLine: prevLine, cursorLine: cursorLine)
        }

        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        guard let lastLine = lines.last else { return nil }
        let prevLine = lines.count >= 2 ? lines[lines.count - 2] : nil
        return matchCursorLines(previousLine: prevLine, cursorLine: lastLine)
    }

    public static func captureTmuxCursorContext(
        paneID: String,
        cursorY: Int?,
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
            return matchCursorLines(previousLine: prevLine, cursorLine: cursorLine)
        }

        guard let tail = captureTmuxLastLines(paneID: paneID) else { return nil }
        return extractActivePromptLine(fromScreenText: tail, cursorUTF16Offset: nil)
    }

    public static func matchesRemotePasswordCommandTitle(_ title: String) -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let direct = matchPasswordCommandSegment(trimmed) {
            return direct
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
               let matchedLine = extractActivePromptLine(
                   fromScreenText: axSnap.text,
                   cursorUTF16Offset: axSnap.cursorUTF16Offset
               ) {
                if directRemoteCandidates.count == 1,
                   let resolved = resolveDetectedAXRemotePrompt(
                       candidates: directRemoteCandidates,
                       matchedLine: matchedLine,
                       focusedGhostty: nil,
                       frontAppPID: frontAppPID,
                       frontAppBundleID: frontAppBundleID,
                       frontAppName: frontAppName
                   ) {
                    return .detected(resolved)
                }
                return .detectedAXNeedsFocusResolution(candidates: directRemoteCandidates, matchedLine: matchedLine)
            }
            return .needsFocusedTerminalFallback(candidates: directRemoteCandidates)
        }

        return .none
    }

    public static func resolveDetectedAXRemotePrompt(
        candidates: [ProcessRow],
        matchedLine: String,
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
        let info = GhosttyTerminalInfo(
            id: termID,
            name: title,
            tty: chosen.ttyPath,
            pid: chosen.pid,
            safety: .safePasswordPrompt(terminalTitle: title),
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
        case let .detectedAXNeedsFocusResolution(candidates, matchedLine):
            return resolveDetectedAXRemotePrompt(
                candidates: candidates,
                matchedLine: matchedLine,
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
