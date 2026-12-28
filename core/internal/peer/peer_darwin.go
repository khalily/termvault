//go:build darwin

package peer

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf8"

	"golang.org/x/sys/unix"
)

const (
	maxCommandRunes = 160
	maxChainDepth   = 8
	codesignTimeout = 5 * time.Second

	defaultBundleID = "io.termvault.app"
)

// Info describes kernel-verified identity and ancestry of a local Unix socket peer.
type Info struct {
	UID              uint32
	PID              int
	PPID             int
	StartSec         int64
	StartUsec        int32
	ExecPath         string
	RealExecPath     string
	Command          string
	App              string
	ProcessChain     []string
	TTYDevice        int32
	HasTTY           bool
	SessionPID       int
	SessionStartSec  int64
	SessionStartUsec int32
}

// InspectConn extracts UID, PID, executable path, process chain, and TTY session
// metadata for a local Unix domain socket peer using pure-Go XNU sysctl calls.
func InspectConn(conn net.Conn) (Info, error) {
	uc, ok := conn.(*net.UnixConn)
	if !ok {
		return Info{}, fmt.Errorf("peer is not a unix socket connection")
	}
	raw, err := uc.SyscallConn()
	if err != nil {
		return Info{}, fmt.Errorf("access raw unix conn: %w", err)
	}

	var peerPID int
	var peerUID uint32
	var sockErr error
	if err := raw.Control(func(fd uintptr) {
		cred, cerr := unix.GetsockoptXucred(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERCRED)
		if cerr != nil {
			sockErr = fmt.Errorf("getsockopt LOCAL_PEERCRED: %w", cerr)
			return
		}
		peerUID = cred.Uid
		pid, perr := unix.GetsockoptInt(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERPID)
		if perr != nil {
			sockErr = fmt.Errorf("getsockopt LOCAL_PEERPID: %w", perr)
			return
		}
		peerPID = pid
	}); err != nil {
		return Info{}, fmt.Errorf("raw.Control: %w", err)
	}
	if sockErr != nil {
		return Info{}, sockErr
	}

	myUID := uint32(os.Getuid())
	if peerUID != myUID {
		return Info{}, fmt.Errorf("rejected peer UID %d (expected %d)", peerUID, myUID)
	}

	info := Info{
		UID: peerUID,
		PID: peerPID,
	}
	if peerPID <= 0 {
		return info, nil
	}

	populateProcessInfo(&info, peerPID)
	return info, nil
}

// InspectPID inspects a local process by PID using pure-Go XNU sysctl calls.
func InspectPID(pid int) Info {
	info := Info{
		UID: uint32(os.Getuid()),
		PID: pid,
	}
	if pid > 0 {
		populateProcessInfo(&info, pid)
	}
	return info
}

func populateProcessInfo(info *Info, peerPID int) {
	visited := make(map[int]struct{}, maxChainDepth)
	chainInnerToOuter := make([]string, 0, maxChainDepth)

	cur := peerPID
	for depth := 0; depth < maxChainDepth && cur > 1; depth++ {
		if _, seen := visited[cur]; seen {
			break
		}
		visited[cur] = struct{}{}

		kp, err := unix.SysctlKinfoProc("kern.proc.pid", cur)
		if err != nil || kp == nil {
			break
		}

		ppid := int(kp.Eproc.Ppid)
		tdev := kp.Eproc.Tdev
		comm := cString(kp.Proc.P_comm[:])

		execPath, args, argsErr := readProcArgs2(cur)
		if depth == 0 {
			info.PPID = ppid
			info.StartSec = kp.Proc.P_starttime.Sec
			info.StartUsec = kp.Proc.P_starttime.Usec
			info.TTYDevice = tdev
			info.HasTTY = tdev != 0 && tdev != -1
			if argsErr == nil {
				info.ExecPath = execPath
				if execPath != "" && filepath.IsAbs(execPath) {
					if resolved, rerr := filepath.EvalSymlinks(execPath); rerr == nil {
						info.RealExecPath = filepath.Clean(resolved)
					}
				}
				info.Command = formatCommand(execPath, args)
			} else if comm != "" {
				info.Command = truncateRunes(comm, maxCommandRunes)
			}
			// If KERN_PROCARGS2 held a relative path (e.g. ./build/tv) or failed,
			// resolve the canonical kernel vnode path via codesign on the live PID.
			if info.RealExecPath == "" {
				if liveInfo, lerr := inspectCodeSignInfo(strconv.Itoa(peerPID)); lerr == nil && filepath.IsAbs(liveInfo.Executable) {
					if resolved, rerr := filepath.EvalSymlinks(liveInfo.Executable); rerr == nil {
						info.RealExecPath = filepath.Clean(resolved)
						if info.ExecPath == "" {
							info.ExecPath = liveInfo.Executable
						}
					}
				}
			}
		}

		label := processLabel(execPath, comm)
		if depth == 0 && info.RealExecPath != "" {
			label = filepath.Base(info.RealExecPath)
		}
		if label != "" {
			chainInnerToOuter = append(chainInnerToOuter, label)
		}

		if detected := detectHostApp(execPath, args, comm); detected != "" {
			if info.App == "" || (info.App == "tmux" && detected != "tmux") {
				info.App = detected
			}
		}

		if depth >= 1 && info.HasTTY && info.SessionPID == 0 && tdev == info.TTYDevice {
			if isSessionAnchor(execPath, comm) {
				info.SessionPID = cur
				info.SessionStartSec = kp.Proc.P_starttime.Sec
				info.SessionStartUsec = kp.Proc.P_starttime.Usec
			}
		}

		if ppid <= 1 || ppid == cur {
			break
		}
		cur = ppid
	}

	if info.Command == "" {
		info.Command = fmt.Sprintf("pid %d", peerPID)
	}
	if len(chainInnerToOuter) > 0 {
		info.ProcessChain = make([]string, len(chainInnerToOuter))
		for i := range chainInnerToOuter {
			info.ProcessChain[i] = chainInnerToOuter[len(chainInnerToOuter)-1-i]
		}
	}
}

func readProcArgs2(pid int) (string, []string, error) {
	raw, err := unix.SysctlRaw("kern.procargs2", pid)
	if err != nil {
		return "", nil, err
	}
	return parseProcArgs2(raw)
}

func parseProcArgs2(raw []byte) (string, []string, error) {
	if len(raw) < 4 {
		return "", nil, errors.New("procargs2 buffer too short")
	}
	argc := int(int32(binary.LittleEndian.Uint32(raw[:4])))
	if argc < 0 || argc > 4096 {
		return "", nil, fmt.Errorf("invalid procargs2 argc %d", argc)
	}

	pos := 4
	execEnd := bytes.IndexByte(raw[pos:], 0)
	if execEnd < 0 {
		return "", nil, errors.New("unterminated exec_path in procargs2")
	}
	execPath := string(raw[pos : pos+execEnd])
	pos += execEnd + 1

	// Skip NUL alignment padding between exec_path and argv[0].
	for pos < len(raw) && raw[pos] == 0 {
		pos++
	}

	args := make([]string, 0, argc)
	for i := 0; i < argc && pos < len(raw); i++ {
		end := bytes.IndexByte(raw[pos:], 0)
		if end < 0 {
			args = append(args, string(raw[pos:]))
			break
		}
		args = append(args, string(raw[pos:pos+end]))
		pos += end + 1
	}
	return execPath, args, nil
}

func cString(b []byte) string {
	if idx := bytes.IndexByte(b, 0); idx >= 0 {
		b = b[:idx]
	}
	return strings.TrimSpace(string(b))
}

func processLabel(execPath, comm string) string {
	if execPath != "" {
		return filepath.Base(execPath)
	}
	return comm
}

func formatCommand(execPath string, args []string) string {
	if len(args) > 0 {
		return truncateRunes(strings.Join(args, " "), maxCommandRunes)
	}
	if execPath != "" {
		return truncateRunes(execPath, maxCommandRunes)
	}
	return ""
}

func truncateRunes(s string, max int) string {
	if max <= 0 {
		return ""
	}
	if utf8.RuneCountInString(s) <= max {
		return s
	}
	var b strings.Builder
	b.Grow(max * 2)
	count := 0
	for _, r := range s {
		if count >= max-1 {
			b.WriteRune('…')
			break
		}
		b.WriteRune(r)
		count++
	}
	return b.String()
}

func detectHostApp(execPath string, args []string, comm string) string {
	var parts []string
	if execPath != "" {
		parts = append(parts, execPath)
	}
	if comm != "" {
		parts = append(parts, comm)
	}
	if len(args) > 0 {
		parts = append(parts, args[0])
	}
	low := strings.ToLower(strings.Join(parts, " "))
	base := strings.ToLower(strings.TrimPrefix(processLabel(execPath, comm), "-"))

	switch {
	case strings.Contains(low, "ghostty"):
		return "Ghostty"
	case strings.Contains(low, "orca.app") || base == "orca":
		return "Orca"
	case strings.Contains(low, "iterm"):
		return "iTerm2"
	case strings.Contains(low, "terminal.app"):
		return "Terminal"
	case strings.Contains(low, "t3 code") || strings.Contains(low, "t3code"):
		return "T3 Code"
	case strings.Contains(low, "visual studio code") || strings.Contains(low, "/code.app"):
		return "VS Code"
	case strings.Contains(low, "cursor.app") || base == "cursor":
		return "Cursor"
	case strings.Contains(low, "warp.app") || base == "warp":
		return "Warp"
	case strings.Contains(low, "wezterm"):
		return "WezTerm"
	case strings.Contains(low, "alacritty"):
		return "Alacritty"
	case strings.Contains(low, "kitty.app") || base == "kitty":
		return "Kitty"
	case base == "tmux" || strings.HasPrefix(base, "tmux:"):
		return "tmux"
	default:
		return ""
	}
}

func isSessionAnchor(execPath, comm string) bool {
	base := strings.ToLower(strings.TrimPrefix(processLabel(execPath, comm), "-"))
	switch base {
	case "zsh", "bash", "sh", "fish", "nu", "nushell", "tcsh", "csh", "ksh", "dash", "elvish", "pwsh", "tmux":
		return true
	default:
		return strings.HasPrefix(base, "tmux:")
	}
}

// CodeSignResult represents parsed output from codesign verification and inspection.
type CodeSignResult struct {
	Executable     string
	Identifier     string
	TeamIdentifier string
	CDHash         string
}

// CodeSignInspector verifies and inspects code signatures for an on-disk Mach-O binary.
type CodeSignInspector func(path string) (CodeSignResult, error)

// LivePIDCodeSignInspector verifies and inspects the dynamic code signature of a live PID.
type LivePIDCodeSignInspector func(pid int) (CodeSignResult, error)

// PIDStartChecker queries the process start timestamp for a PID to detect PID reuse.
type PIDStartChecker func(pid int) (int64, int32, error)

// VerifierConfig allows unit tests to inject environment and codesign hooks.
type VerifierConfig struct {
	SelfTeamID    string
	BundleID      string
	HomeDir       string
	MyUID         uint32
	Inspect       CodeSignInspector
	InspectPID    LivePIDCodeSignInspector
	CheckPIDStart PIDStartChecker
}

type verifyCacheKey struct {
	realPath      string
	dev           int32
	ino           uint64
	mtimeUnixNano int64
	size          int64
}

type diskVerifyEntry struct {
	res CodeSignResult
	err error
}

// ClientVerifier validates that a cli.sock peer is a legitimate, signed tv binary
// by binding the live running process's kernel code signature (CDHash/Executable)
// to the verified on-disk Mach-O binary.
type ClientVerifier struct {
	selfTeamID    string
	bundleID      string
	myUID         uint32
	untrustedDirs []string
	inspect       CodeSignInspector
	inspectPID    LivePIDCodeSignInspector
	checkPIDStart PIDStartChecker

	mu    sync.RWMutex
	cache map[verifyCacheKey]diskVerifyEntry
}

// NewClientVerifier creates a verifier calibrated against the running vaultcore binary.
func NewClientVerifier() *ClientVerifier {
	bundleID := strings.TrimSpace(os.Getenv("TERMVAULT_BUNDLE_ID"))
	if bundleID == "" {
		bundleID = defaultBundleID
	}
	homeDir, _ := os.UserHomeDir()
	selfTeamID := ""
	if exe, err := os.Executable(); err == nil && exe != "" {
		if resolved, rerr := filepath.EvalSymlinks(exe); rerr == nil {
			exe = resolved
		}
		if res, serr := inspectCodeSignInfo(exe); serr == nil {
			selfTeamID = normalizeTeamID(res.TeamIdentifier)
		}
	}
	return NewClientVerifierWithConfig(VerifierConfig{
		SelfTeamID:    selfTeamID,
		BundleID:      bundleID,
		HomeDir:       homeDir,
		MyUID:         uint32(os.Getuid()),
		Inspect:       defaultCodeSignInspector,
		InspectPID:    defaultLivePIDCodeSignInspector,
		CheckPIDStart: defaultPIDStartChecker,
	})
}

// NewClientVerifierWithConfig constructs a ClientVerifier with explicit configuration (for testing).
func NewClientVerifierWithConfig(cfg VerifierConfig) *ClientVerifier {
	bundleID := strings.TrimSpace(cfg.BundleID)
	if bundleID == "" {
		bundleID = defaultBundleID
	}
	inspect := cfg.Inspect
	if inspect == nil {
		inspect = defaultCodeSignInspector
	}
	inspectPID := cfg.InspectPID
	if inspectPID == nil {
		inspectPID = defaultLivePIDCodeSignInspector
	}
	checkPIDStart := cfg.CheckPIDStart
	if checkPIDStart == nil {
		checkPIDStart = defaultPIDStartChecker
	}
	dirs := buildUntrustedDirs(cfg.HomeDir)
	return &ClientVerifier{
		selfTeamID:    normalizeTeamID(cfg.SelfTeamID),
		bundleID:      bundleID,
		myUID:         cfg.MyUID,
		untrustedDirs: dirs,
		inspect:       inspect,
		inspectPID:    inspectPID,
		checkPIDStart: checkPIDStart,
		cache:         make(map[verifyCacheKey]diskVerifyEntry),
	}
}

func normalizeTeamID(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || strings.EqualFold(trimmed, "not set") {
		return ""
	}
	return trimmed
}

func buildUntrustedDirs(homeDir string) []string {
	rawDirs := []string{
		"/tmp",
		"/private/tmp",
		"/var/tmp",
		"/private/var/tmp",
		"/var/folders",
		"/private/var/folders",
	}
	if strings.TrimSpace(homeDir) != "" {
		for _, sub := range []string{"Downloads", "Desktop"} {
			p := filepath.Join(homeDir, sub)
			rawDirs = append(rawDirs, p)
			if resolved, err := filepath.EvalSymlinks(p); err == nil && resolved != "" {
				rawDirs = append(rawDirs, resolved)
			}
		}
	}
	seen := make(map[string]struct{}, len(rawDirs))
	out := make([]string, 0, len(rawDirs))
	for _, d := range rawDirs {
		c := filepath.Clean(d)
		if _, ok := seen[c]; ok {
			continue
		}
		seen[c] = struct{}{}
		out = append(out, c)
	}
	return out
}

// VerifyTVClient enforces strict live-process and on-disk binary, filesystem, Mach-O,
// and codesign checks for sensitive CLI commands.
func (v *ClientVerifier) VerifyTVClient(info Info) error {
	if info.PID <= 0 {
		return errors.New("rejected untrusted CLI client: missing peer PID")
	}

	// Guard against PID reuse before inspecting the live process's code signature.
	if info.StartSec > 0 {
		sec, usec, err := v.checkPIDStart(info.PID)
		if err != nil || sec != info.StartSec || usec != info.StartUsec {
			return errors.New("rejected CLI client: peer process exited or PID was reused")
		}
	}

	// Verify the LIVE running process directly (immune to post-exec unlink/symlink swap).
	liveRes, err := v.inspectPID(info.PID)
	if err != nil {
		return fmt.Errorf("rejected CLI client pid=%d: live code signature verification failed: %w", info.PID, err)
	}

	// Re-check process start timestamp after codesign to close PID reuse window.
	if info.StartSec > 0 {
		sec, usec, err := v.checkPIDStart(info.PID)
		if err != nil || sec != info.StartSec || usec != info.StartUsec {
			return errors.New("rejected CLI client: peer PID changed during verification")
		}
	}

	liveCDHash := strings.TrimSpace(liveRes.CDHash)
	if liveCDHash == "" {
		return fmt.Errorf("rejected CLI client pid=%d: missing live CDHash", info.PID)
	}

	// Resolve canonical executable path from the kernel-authoritative live Executable.
	realPath := ""
	if liveExe := strings.TrimSpace(liveRes.Executable); liveExe != "" {
		if !filepath.IsAbs(liveExe) {
			return fmt.Errorf("rejected CLI client pid=%d: non-absolute live executable path %q", info.PID, liveExe)
		}
		resolved, rerr := filepath.EvalSymlinks(liveExe)
		if rerr != nil {
			return fmt.Errorf("rejected CLI client pid=%d: unable to resolve live executable %q: %w", info.PID, liveExe, rerr)
		}
		realPath = filepath.Clean(resolved)
		if infoPath := strings.TrimSpace(info.RealExecPath); infoPath != "" && filepath.Clean(infoPath) != realPath {
			return fmt.Errorf("rejected CLI client pid=%d: executable path mismatch (%q != %q)", info.PID, infoPath, realPath)
		}
	} else {
		realPath = strings.TrimSpace(info.RealExecPath)
		if realPath == "" || !filepath.IsAbs(realPath) {
			return errors.New("rejected untrusted CLI client: unresolved executable path")
		}
		realPath = filepath.Clean(realPath)
	}

	if filepath.Base(realPath) != "tv" {
		return fmt.Errorf("rejected untrusted CLI client %q: only official tv binary is permitted", filepath.Base(realPath))
	}

	for _, dir := range v.untrustedDirs {
		if realPath == dir || strings.HasPrefix(realPath, dir+string(os.PathSeparator)) {
			return fmt.Errorf("rejected CLI client in untrusted directory: %s", realPath)
		}
	}

	fi, err := os.Lstat(realPath)
	if err != nil {
		return fmt.Errorf("rejected CLI client: stat failed: %w", err)
	}
	if !fi.Mode().IsRegular() {
		return fmt.Errorf("rejected CLI client %s: not a regular file", realPath)
	}
	stat, ok := fi.Sys().(*syscall.Stat_t)
	if !ok {
		return errors.New("rejected CLI client: unable to inspect file ownership")
	}
	if stat.Uid != v.myUID && stat.Uid != 0 {
		return fmt.Errorf("rejected CLI client %s: untrusted owner uid %d", realPath, stat.Uid)
	}
	if fi.Mode().Perm()&0o002 != 0 {
		return fmt.Errorf("rejected CLI client %s: binary is world-writable", realPath)
	}

	if err := verifyAncestorDirsSafe(realPath); err != nil {
		return fmt.Errorf("rejected CLI client %s: %w", realPath, err)
	}

	key := verifyCacheKey{
		realPath:      realPath,
		dev:           stat.Dev,
		ino:           stat.Ino,
		mtimeUnixNano: fi.ModTime().UnixNano(),
		size:          fi.Size(),
	}
	v.mu.RLock()
	cached, hit := v.cache[key]
	v.mu.RUnlock()

	var diskRes CodeSignResult
	var diskErr error
	if hit {
		diskRes, diskErr = cached.res, cached.err
	} else {
		diskRes, diskErr = v.verifyDiskBinaryAndSignature(realPath)
		v.mu.Lock()
		if len(v.cache) > 64 {
			v.cache = make(map[verifyCacheKey]diskVerifyEntry)
		}
		v.cache[key] = diskVerifyEntry{res: diskRes, err: diskErr}
		v.mu.Unlock()
	}
	if diskErr != nil {
		return diskErr
	}

	// Bind live process CDHash, Identifier, and TeamIdentifier to the verified on-disk binary.
	diskCDHash := strings.TrimSpace(diskRes.CDHash)
	if diskCDHash == "" || !strings.EqualFold(liveCDHash, diskCDHash) {
		return fmt.Errorf("rejected CLI client %s: live process CDHash does not match on-disk binary", realPath)
	}
	liveID := strings.TrimSpace(liveRes.Identifier)
	diskID := strings.TrimSpace(diskRes.Identifier)
	if liveID != diskID {
		return fmt.Errorf("rejected CLI client %s: live identifier %q does not match on-disk %q", realPath, liveID, diskID)
	}
	liveTeam := normalizeTeamID(liveRes.TeamIdentifier)
	diskTeam := normalizeTeamID(diskRes.TeamIdentifier)
	if liveTeam != diskTeam {
		return fmt.Errorf("rejected CLI client %s: live team identifier mismatch", realPath)
	}

	return v.verifySignaturePolicy(realPath, liveID, liveTeam, liveRes.TeamIdentifier)
}

func verifyAncestorDirsSafe(realPath string) error {
	dir := filepath.Dir(realPath)
	isImmediateParent := true
	for {
		dirFI, err := os.Stat(dir)
		if err != nil {
			return fmt.Errorf("ancestor directory %s stat failed: %w", dir, err)
		}
		mode := dirFI.Mode()
		if mode.Perm()&0o002 != 0 {
			// Immediate parent must never be world-writable (even with sticky bit);
			// higher ancestors must not be world-writable without sticky bit.
			if isImmediateParent || mode&os.ModeSticky == 0 {
				return fmt.Errorf("ancestor directory %s is world-writable", dir)
			}
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			break
		}
		dir = parent
		isImmediateParent = false
	}
	return nil
}

func (v *ClientVerifier) verifyDiskBinaryAndSignature(realPath string) (CodeSignResult, error) {
	if err := verifyMachOMagic(realPath); err != nil {
		return CodeSignResult{}, fmt.Errorf("rejected CLI client %s: %w", realPath, err)
	}

	res, err := v.inspect(realPath)
	if err != nil {
		return CodeSignResult{}, fmt.Errorf("rejected CLI client %s: code signature verification failed: %w", realPath, err)
	}
	if err := v.verifySignaturePolicy(realPath, strings.TrimSpace(res.Identifier), normalizeTeamID(res.TeamIdentifier), res.TeamIdentifier); err != nil {
		return CodeSignResult{}, err
	}
	return res, nil
}

func (v *ClientVerifier) verifySignaturePolicy(realPath, peerID, peerTeam, rawPeerTeam string) error {
	if v.selfTeamID != "" {
		if peerTeam != v.selfTeamID {
			return fmt.Errorf("rejected CLI client %s: team identifier mismatch (got %q)", realPath, rawPeerTeam)
		}
		if !v.isOfficialIdentifier(peerID) {
			return fmt.Errorf("rejected CLI client %s: unexpected code signature identifier %q", realPath, peerID)
		}
		return nil
	}

	if !v.isAdHocAllowedIdentifier(peerID) {
		return fmt.Errorf("rejected CLI client %s: untrusted code signature identifier %q", realPath, peerID)
	}
	return nil
}

func (v *ClientVerifier) isOfficialIdentifier(id string) bool {
	if id == defaultBundleID+".cli" {
		return true
	}
	if v.bundleID != "" && id == v.bundleID+".cli" {
		return true
	}
	return false
}

func (v *ClientVerifier) isAdHocAllowedIdentifier(id string) bool {
	if v.isOfficialIdentifier(id) {
		return true
	}
	switch id {
	case "io.termvault.app.cli", "io.termvault.cli", "tv":
		return true
	}
	return strings.HasPrefix(id, "io.termvault.")
}

func verifyMachOMagic(path string) error {
	f, err := os.Open(path)
	if err != nil {
		return fmt.Errorf("open binary: %w", err)
	}
	defer f.Close()

	var hdr [4]byte
	if _, err := io.ReadFull(f, hdr[:]); err != nil {
		return fmt.Errorf("read Mach-O header: %w", err)
	}
	magic := binary.BigEndian.Uint32(hdr[:])
	switch magic {
	case 0xFEEDFACE, 0xCEFAEDFE, 0xFEEDFACF, 0xCFFAEDFE, 0xCAFEBABE, 0xBEBAFECA:
		return nil
	default:
		return fmt.Errorf("invalid Mach-O magic 0x%08x", magic)
	}
}

func defaultPIDStartChecker(pid int) (int64, int32, error) {
	kp, err := unix.SysctlKinfoProc("kern.proc.pid", pid)
	if err != nil || kp == nil {
		return 0, 0, fmt.Errorf("sysctl kern.proc.pid(%d): %w", pid, err)
	}
	return kp.Proc.P_starttime.Sec, kp.Proc.P_starttime.Usec, nil
}

func defaultLivePIDCodeSignInspector(pid int) (CodeSignResult, error) {
	target := strconv.Itoa(pid)
	return verifyAndInspectCodeSignTarget(target)
}

func defaultCodeSignInspector(path string) (CodeSignResult, error) {
	return verifyAndInspectCodeSignTarget(path)
}

func verifyAndInspectCodeSignTarget(target string) (CodeSignResult, error) {
	ctx, cancel := context.WithTimeout(context.Background(), codesignTimeout)
	defer cancel()

	verifyCmd := exec.CommandContext(ctx, "/usr/bin/codesign", "--verify", "--strict", target)
	if out, err := verifyCmd.CombinedOutput(); err != nil {
		return CodeSignResult{}, fmt.Errorf("codesign --verify failed: %w (%s)", err, strings.TrimSpace(string(out)))
	}
	return inspectCodeSignInfo(target)
}

func inspectCodeSignInfo(target string) (CodeSignResult, error) {
	ctx, cancel := context.WithTimeout(context.Background(), codesignTimeout)
	defer cancel()

	infoCmd := exec.CommandContext(ctx, "/usr/bin/codesign", "-dv", "--verbose=4", target)
	out, err := infoCmd.CombinedOutput()
	if err != nil {
		return CodeSignResult{}, fmt.Errorf("codesign -dv failed: %w (%s)", err, strings.TrimSpace(string(out)))
	}
	return parseCodeSignOutput(string(out)), nil
}

func parseCodeSignOutput(out string) CodeSignResult {
	var res CodeSignResult
	for _, line := range strings.Split(out, "\n") {
		trimmed := strings.TrimSpace(line)
		switch {
		case strings.HasPrefix(trimmed, "Executable="):
			res.Executable = strings.TrimSpace(strings.TrimPrefix(trimmed, "Executable="))
		case strings.HasPrefix(trimmed, "Identifier="):
			res.Identifier = strings.TrimSpace(strings.TrimPrefix(trimmed, "Identifier="))
		case strings.HasPrefix(trimmed, "TeamIdentifier="):
			res.TeamIdentifier = strings.TrimSpace(strings.TrimPrefix(trimmed, "TeamIdentifier="))
		case strings.HasPrefix(trimmed, "CDHash="):
			res.CDHash = strings.TrimSpace(strings.TrimPrefix(trimmed, "CDHash="))
		}
	}
	return res
}
