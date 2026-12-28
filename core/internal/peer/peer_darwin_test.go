//go:build darwin

package peer

import (
	"encoding/binary"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestInspectConnLocalUnixSocket(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "tv-peer-*")
	if err != nil {
		t.Fatalf("mkdirtemp: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })

	sockPath := filepath.Join(dir, "peer.sock")
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatalf("listen unix: %v", err)
	}
	defer ln.Close()

	infoCh := make(chan Info, 1)
	errCh := make(chan error, 1)
	go func() {
		conn, aerr := ln.Accept()
		if aerr != nil {
			errCh <- aerr
			return
		}
		defer conn.Close()
		info, ierr := InspectConn(conn)
		if ierr != nil {
			errCh <- ierr
			return
		}
		infoCh <- info
	}()

	client, err := net.DialTimeout("unix", sockPath, 2*time.Second)
	if err != nil {
		t.Fatalf("dial unix: %v", err)
	}
	defer client.Close()

	select {
	case err := <-errCh:
		t.Fatalf("InspectConn failed: %v", err)
	case info := <-infoCh:
		if info.UID != uint32(os.Getuid()) {
			t.Fatalf("expected UID %d, got %d", os.Getuid(), info.UID)
		}
		if info.PID != os.Getpid() {
			t.Fatalf("expected PID %d, got %d", os.Getpid(), info.PID)
		}
		if info.StartSec <= 0 {
			t.Fatalf("expected positive StartSec, got %d", info.StartSec)
		}
		if info.RealExecPath == "" || !filepath.IsAbs(info.RealExecPath) {
			t.Fatalf("expected absolute RealExecPath, got %q", info.RealExecPath)
		}
		if len(info.ProcessChain) == 0 {
			t.Fatalf("expected non-empty ProcessChain")
		}
		if info.ProcessChain[len(info.ProcessChain)-1] != filepath.Base(info.RealExecPath) {
			t.Fatalf("expected innermost ProcessChain entry %q, got %v", filepath.Base(info.RealExecPath), info.ProcessChain)
		}
		if info.Command == "" {
			t.Fatalf("expected non-empty Command")
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("timed out waiting for InspectConn")
	}
}

func TestParseProcArgs2(t *testing.T) {
	buf := make([]byte, 4)
	binary.LittleEndian.PutUint32(buf, 3)
	buf = append(buf, []byte("/usr/local/bin/tv\x00\x00\x00")...)
	buf = append(buf, []byte("tv\x00get\x00bastion\x00")...)
	buf = append(buf, []byte("SECRET_ENV=do-not-read\x00")...)

	execPath, args, err := parseProcArgs2(buf)
	if err != nil {
		t.Fatalf("parseProcArgs2 failed: %v", err)
	}
	if execPath != "/usr/local/bin/tv" {
		t.Fatalf("unexpected execPath: %q", execPath)
	}
	if len(args) != 3 || args[0] != "tv" || args[1] != "get" || args[2] != "bastion" {
		t.Fatalf("unexpected args: %v", args)
	}
}

func TestVerifyTVClientPoliciesLiveBindingAndCaching(t *testing.T) {
	cwd, err := os.Getwd()
	if err != nil {
		t.Fatalf("getwd: %v", err)
	}
	safeDir, err := os.MkdirTemp(cwd, ".peer-test-*")
	if err != nil {
		t.Fatalf("mkdirtemp in cwd: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(safeDir) })
	if err := os.Chmod(safeDir, 0o755); err != nil {
		t.Fatalf("chmod safeDir: %v", err)
	}

	writeFakeMachO := func(path string, perm os.FileMode) {
		t.Helper()
		data := []byte{0xCF, 0xFA, 0xED, 0xFE, 0x00, 0x00, 0x00, 0x00}
		if err := os.WriteFile(path, data, perm); err != nil {
			t.Fatalf("write fake macho %s: %v", path, err)
		}
		if err := os.Chmod(path, perm); err != nil {
			t.Fatalf("chmod %s: %v", path, err)
		}
	}

	tvPath := filepath.Join(safeDir, "tv")
	writeFakeMachO(tvPath, 0o755)
	realTVPath, err := filepath.EvalSymlinks(tvPath)
	if err != nil {
		t.Fatalf("evalsymlinks: %v", err)
	}

	const goodCDHash = "aabbccddeeff00112233445566778899aabbccdd"
	const evilCDHash = "1111111111111111111111111111111111111111"

	var diskInspectCalls atomic.Int32
	fakeDisk := func(id, team, cdhash string, failErr error) CodeSignInspector {
		return func(path string) (CodeSignResult, error) {
			diskInspectCalls.Add(1)
			if failErr != nil {
				return CodeSignResult{}, failErr
			}
			return CodeSignResult{Executable: path, Identifier: id, TeamIdentifier: team, CDHash: cdhash}, nil
		}
	}
	fakeLive := func(exe, id, team, cdhash string, failErr error) LivePIDCodeSignInspector {
		return func(pid int) (CodeSignResult, error) {
			if failErr != nil {
				return CodeSignResult{}, failErr
			}
			return CodeSignResult{Executable: exe, Identifier: id, TeamIdentifier: team, CDHash: cdhash}, nil
		}
	}
	stableStart := func(pid int) (int64, int32, error) {
		return 1700000000, 123, nil
	}

	goodInfo := Info{
		PID:          4242,
		StartSec:     1700000000,
		StartUsec:    123,
		RealExecPath: realTVPath,
	}

	// 1. Ad-hoc mode: allowed identifier passes and caches on-disk verification.
	vAdHoc := NewClientVerifierWithConfig(VerifierConfig{
		SelfTeamID:    "not set",
		HomeDir:       "/Users/alice",
		MyUID:         uint32(os.Getuid()),
		Inspect:       fakeDisk("io.termvault.app.cli", "not set", goodCDHash, nil),
		InspectPID:    fakeLive(realTVPath, "io.termvault.app.cli", "not set", goodCDHash, nil),
		CheckPIDStart: stableStart,
	})
	if err := vAdHoc.VerifyTVClient(goodInfo); err != nil {
		t.Fatalf("expected ad-hoc tv to pass, got: %v", err)
	}
	if err := vAdHoc.VerifyTVClient(goodInfo); err != nil {
		t.Fatalf("expected cached ad-hoc tv to pass, got: %v", err)
	}
	if diskInspectCalls.Load() != 1 {
		t.Fatalf("expected disk codesign inspector called once due to cache, got %d", diskInspectCalls.Load())
	}

	// 1b. Relative exec path (RealExecPath empty in Info) resolves safely via live kernel Executable.
	relInfo := goodInfo
	relInfo.ExecPath = "./tv"
	relInfo.RealExecPath = ""
	if err := vAdHoc.VerifyTVClient(relInfo); err != nil {
		t.Fatalf("expected relative ./tv resolved via live PID to pass, got: %v", err)
	}

	// 1c. Post-exec binary swap attack: live CDHash differs from on-disk binary CDHash -> REJECTED!
	vSwapAttack := NewClientVerifierWithConfig(VerifierConfig{
		SelfTeamID:    "TEAM123456",
		HomeDir:       "/Users/alice",
		MyUID:         uint32(os.Getuid()),
		Inspect:       fakeDisk("io.termvault.app.cli", "TEAM123456", goodCDHash, nil),
		InspectPID:    fakeLive(realTVPath, "io.termvault.app.cli", "TEAM123456", evilCDHash, nil),
		CheckPIDStart: stableStart,
	})
	if err := vSwapAttack.VerifyTVClient(goodInfo); err == nil || !strings.Contains(err.Error(), "CDHash") {
		t.Fatalf("expected post-exec binary swap (CDHash mismatch) to be rejected, got: %v", err)
	}

	// 1d. PID reuse between InspectConn and VerifyTVClient -> REJECTED!
	vPIDReuse := NewClientVerifierWithConfig(VerifierConfig{
		SelfTeamID: "not set",
		HomeDir:    "/Users/alice",
		MyUID:      uint32(os.Getuid()),
		Inspect:    fakeDisk("io.termvault.app.cli", "not set", goodCDHash, nil),
		InspectPID: fakeLive(realTVPath, "io.termvault.app.cli", "not set", goodCDHash, nil),
		CheckPIDStart: func(pid int) (int64, int32, error) {
			return 1700009999, 999, nil
		},
	})
	if err := vPIDReuse.VerifyTVClient(goodInfo); err == nil || !strings.Contains(err.Error(), "reused") {
		t.Fatalf("expected PID reuse to be rejected, got: %v", err)
	}

	// 2. Ad-hoc mode rejects copied Apple system binary (com.apple.ls) and generic a.out.
	for _, badID := range []string{"com.apple.ls", "a.out"} {
		vReject := NewClientVerifierWithConfig(VerifierConfig{
			SelfTeamID:    "",
			HomeDir:       "/Users/alice",
			MyUID:         uint32(os.Getuid()),
			Inspect:       fakeDisk(badID, "not set", goodCDHash, nil),
			InspectPID:    fakeLive(realTVPath, badID, "not set", goodCDHash, nil),
			CheckPIDStart: stableStart,
		})
		if err := vReject.VerifyTVClient(goodInfo); err == nil {
			t.Fatalf("expected %q renamed to tv to be rejected", badID)
		}
	}

	// 3. Official TeamID mode: requires matching TeamID and official identifier (including custom bundle ID).
	vTeamOK := NewClientVerifierWithConfig(VerifierConfig{
		SelfTeamID:    "TEAM123456",
		BundleID:      "org.example.customtv",
		HomeDir:       "/Users/alice",
		MyUID:         uint32(os.Getuid()),
		Inspect:       fakeDisk("org.example.customtv.cli", "TEAM123456", goodCDHash, nil),
		InspectPID:    fakeLive(realTVPath, "org.example.customtv.cli", "TEAM123456", goodCDHash, nil),
		CheckPIDStart: stableStart,
	})
	if err := vTeamOK.VerifyTVClient(goodInfo); err != nil {
		t.Fatalf("expected matching TeamID + custom bundle identifier to pass, got: %v", err)
	}

	vTeamMismatch := NewClientVerifierWithConfig(VerifierConfig{
		SelfTeamID:    "TEAM123456",
		HomeDir:       "/Users/alice",
		MyUID:         uint32(os.Getuid()),
		Inspect:       fakeDisk("io.termvault.app.cli", "OTHER99999", goodCDHash, nil),
		InspectPID:    fakeLive(realTVPath, "io.termvault.app.cli", "OTHER99999", goodCDHash, nil),
		CheckPIDStart: stableStart,
	})
	if err := vTeamMismatch.VerifyTVClient(goodInfo); err == nil {
		t.Fatalf("expected mismatched TeamID to be rejected")
	}

	vTeamWrongID := NewClientVerifierWithConfig(VerifierConfig{
		SelfTeamID:    "TEAM123456",
		HomeDir:       "/Users/alice",
		MyUID:         uint32(os.Getuid()),
		Inspect:       fakeDisk("tv", "TEAM123456", goodCDHash, nil),
		InspectPID:    fakeLive(realTVPath, "tv", "TEAM123456", goodCDHash, nil),
		CheckPIDStart: stableStart,
	})
	if err := vTeamWrongID.VerifyTVClient(goodInfo); err == nil {
		t.Fatalf("expected non-official identifier under TeamID mode to be rejected")
	}

	// 4. Live codesign verification failure rejects client.
	vSignFail := NewClientVerifierWithConfig(VerifierConfig{
		SelfTeamID:    "",
		HomeDir:       "/Users/alice",
		MyUID:         uint32(os.Getuid()),
		Inspect:       fakeDisk("io.termvault.app.cli", "not set", goodCDHash, nil),
		InspectPID:    fakeLive("", "", "", "", errors.New("invalid signature")),
		CheckPIDStart: stableStart,
	})
	if err := vSignFail.VerifyTVClient(goodInfo); err == nil {
		t.Fatalf("expected live codesign failure to reject client")
	}

	// 5. Non-tv basename rejected.
	pyPath := filepath.Join(safeDir, "python3")
	writeFakeMachO(pyPath, 0o755)
	vPy := NewClientVerifierWithConfig(VerifierConfig{
		SelfTeamID:    "",
		HomeDir:       "/Users/alice",
		MyUID:         uint32(os.Getuid()),
		Inspect:       fakeDisk("io.termvault.app.cli", "not set", goodCDHash, nil),
		InspectPID:    fakeLive(pyPath, "io.termvault.app.cli", "not set", goodCDHash, nil),
		CheckPIDStart: stableStart,
	})
	if err := vPy.VerifyTVClient(Info{PID: 4242, RealExecPath: pyPath}); err == nil {
		t.Fatalf("expected non-tv basename to be rejected")
	}

	// 6. Missing PID or empty / relative path rejected.
	if err := vAdHoc.VerifyTVClient(Info{PID: 0, RealExecPath: realTVPath}); err == nil {
		t.Fatalf("expected missing PID to be rejected")
	}

	// 7. Untrusted directories rejected (/tmp, /var/folders, ~/Downloads, ~/Desktop).
	for _, bad := range []string{
		"/tmp/tv",
		"/private/tmp/sub/tv",
		"/var/tmp/tv",
		"/private/var/folders/xx/yy/T/tv",
		"/Users/alice/Downloads/tv",
		"/Users/alice/Desktop/tv",
	} {
		vBadDir := NewClientVerifierWithConfig(VerifierConfig{
			SelfTeamID:    "",
			HomeDir:       "/Users/alice",
			MyUID:         uint32(os.Getuid()),
			Inspect:       fakeDisk("io.termvault.app.cli", "not set", goodCDHash, nil),
			InspectPID:    fakeLive("", "io.termvault.app.cli", "not set", goodCDHash, nil),
			CheckPIDStart: stableStart,
		})
		if err := vBadDir.VerifyTVClient(Info{PID: 4242, RealExecPath: bad}); err == nil || !strings.Contains(err.Error(), "untrusted directory") {
			t.Fatalf("expected %s rejected as untrusted directory, got: %v", bad, err)
		}
	}

	// 8. Non-Mach-O script named tv rejected.
	scriptDir := filepath.Join(safeDir, "script-case")
	if err := os.MkdirAll(scriptDir, 0o755); err != nil {
		t.Fatalf("mkdir script-case: %v", err)
	}
	scriptTV := filepath.Join(scriptDir, "tv")
	if err := os.WriteFile(scriptTV, []byte("#!/bin/sh\necho fake\n"), 0o755); err != nil {
		t.Fatalf("write script tv: %v", err)
	}
	vScript := NewClientVerifierWithConfig(VerifierConfig{
		SelfTeamID:    "",
		HomeDir:       "/Users/alice",
		MyUID:         uint32(os.Getuid()),
		Inspect:       fakeDisk("io.termvault.app.cli", "not set", goodCDHash, nil),
		InspectPID:    fakeLive(scriptTV, "io.termvault.app.cli", "not set", goodCDHash, nil),
		CheckPIDStart: stableStart,
	})
	if err := vScript.VerifyTVClient(Info{PID: 4242, RealExecPath: scriptTV}); err == nil || !strings.Contains(err.Error(), "Mach-O") {
		t.Fatalf("expected shell script named tv to fail Mach-O check, got: %v", err)
	}

	// 9. World-writable file rejected.
	wwFileDir := filepath.Join(safeDir, "ww-file")
	if err := os.MkdirAll(wwFileDir, 0o755); err != nil {
		t.Fatalf("mkdir ww-file: %v", err)
	}
	wwTV := filepath.Join(wwFileDir, "tv")
	writeFakeMachO(wwTV, 0o777)
	vWW := NewClientVerifierWithConfig(VerifierConfig{
		SelfTeamID:    "",
		HomeDir:       "/Users/alice",
		MyUID:         uint32(os.Getuid()),
		Inspect:       fakeDisk("io.termvault.app.cli", "not set", goodCDHash, nil),
		InspectPID:    fakeLive(wwTV, "io.termvault.app.cli", "not set", goodCDHash, nil),
		CheckPIDStart: stableStart,
	})
	if err := vWW.VerifyTVClient(Info{PID: 4242, RealExecPath: wwTV}); err == nil || !strings.Contains(err.Error(), "world-writable") {
		t.Fatalf("expected world-writable binary to be rejected, got: %v", err)
	}

	// 10. World-writable grandparent (non-sticky) rejected.
	wwGrand := filepath.Join(safeDir, "ww-grand")
	wwChild := filepath.Join(wwGrand, "bin")
	if err := os.MkdirAll(wwChild, 0o755); err != nil {
		t.Fatalf("mkdir ww-grand/bin: %v", err)
	}
	if err := os.Chmod(wwGrand, 0o777); err != nil {
		t.Fatalf("chmod ww-grand: %v", err)
	}
	wwGrandTV := filepath.Join(wwChild, "tv")
	writeFakeMachO(wwGrandTV, 0o755)
	vWWGrand := NewClientVerifierWithConfig(VerifierConfig{
		SelfTeamID:    "",
		HomeDir:       "/Users/alice",
		MyUID:         uint32(os.Getuid()),
		Inspect:       fakeDisk("io.termvault.app.cli", "not set", goodCDHash, nil),
		InspectPID:    fakeLive(wwGrandTV, "io.termvault.app.cli", "not set", goodCDHash, nil),
		CheckPIDStart: stableStart,
	})
	if err := vWWGrand.VerifyTVClient(Info{PID: 4242, RealExecPath: wwGrandTV}); err == nil || !strings.Contains(err.Error(), "world-writable") {
		t.Fatalf("expected binary under world-writable non-sticky grandparent to be rejected, got: %v", err)
	}
}

func TestDetectHostApp(t *testing.T) {
	cases := []struct {
		execPath string
		comm     string
		want     string
	}{
		{"/Applications/Ghostty.app/Contents/MacOS/ghostty", "ghostty", "Ghostty"},
		{"/Applications/Orca.app/Contents/MacOS/Orca", "Orca", "Orca"},
		{"/Applications/iTerm.app/Contents/MacOS/iTerm2", "iTerm2", "iTerm2"},
		{"/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal", "Terminal", "Terminal"},
		{"/Applications/Visual Studio Code.app/Contents/MacOS/Electron", "Electron", "VS Code"},
		{"/Applications/Cursor.app/Contents/MacOS/Cursor", "Cursor", "Cursor"},
		{"/Applications/Warp.app/Contents/MacOS/stable", "stable", "Warp"},
		{"/Applications/WezTerm.app/Contents/MacOS/wezterm-gui", "wezterm-gui", "WezTerm"},
		{"/Applications/Alacritty.app/Contents/MacOS/alacritty", "alacritty", "Alacritty"},
		{"/Applications/kitty.app/Contents/MacOS/kitty", "kitty", "Kitty"},
		{"/Applications/T3 Code.app/Contents/MacOS/T3 Code", "T3 Code", "T3 Code"},
		{"/opt/homebrew/bin/tmux", "tmux: server", "tmux"},
	}
	for _, tc := range cases {
		if got := detectHostApp(tc.execPath, nil, tc.comm); got != tc.want {
			t.Errorf("detectHostApp(%q, %q) = %q, want %q", tc.execPath, tc.comm, got, tc.want)
		}
	}
}
