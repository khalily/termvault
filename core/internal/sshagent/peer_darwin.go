//go:build darwin

package sshagent

import (
	"fmt"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"
)

type PeerInfo struct {
	UID     uint32
	PID     int
	Command string
	App     string
}

func InspectPeer(conn net.Conn) (PeerInfo, error) {
	uc, ok := conn.(*net.UnixConn)
	if !ok {
		return PeerInfo{}, fmt.Errorf("peer is not a unix socket connection")
	}
	raw, err := uc.SyscallConn()
	if err != nil {
		return PeerInfo{}, fmt.Errorf("access raw unix conn: %w", err)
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
		if perr == nil {
			peerPID = pid
		}
	}); err != nil {
		return PeerInfo{}, fmt.Errorf("raw.Control: %w", err)
	}
	if sockErr != nil {
		return PeerInfo{}, sockErr
	}

	myUID := uint32(os.Getuid())
	if peerUID != myUID {
		return PeerInfo{}, fmt.Errorf("rejected peer UID %d (expected %d)", peerUID, myUID)
	}

	info := PeerInfo{UID: peerUID, PID: peerPID}
	if peerPID > 0 {
		cmd, app := describeProcessChain(peerPID)
		info.Command = cmd
		info.App = app
	}
	return info, nil
}

func queryProcess(pid int) (ppid int, comm string, args string) {
	out, err := exec.Command("/bin/ps", "-o", "ppid=,comm=,args=", "-p", strconv.Itoa(pid)).Output()
	if err != nil {
		return 0, "", ""
	}
	line := strings.TrimSpace(string(out))
	if line == "" {
		return 0, "", ""
	}
	fields := strings.Fields(line)
	if len(fields) < 2 {
		return 0, "", ""
	}
	p, _ := strconv.Atoi(fields[0])
	comm = fields[1]
	if len(fields) >= 3 {
		args = strings.Join(fields[2:], " ")
	} else {
		args = comm
	}
	return p, comm, args
}

func describeProcessChain(pid int) (command string, app string) {
	cur := pid
	for i := 0; i < 6 && cur > 1; i++ {
		ppid, comm, args := queryProcess(cur)
		if comm == "" {
			break
		}
		if i == 0 {
			if len(args) > 120 {
				args = args[:120] + "…"
			}
			command = args
		}
		low := strings.ToLower(comm + " " + args)
		switch {
		case strings.Contains(low, "ghostty"):
			app = "Ghostty"
		case strings.Contains(low, "iterm"):
			app = "iTerm2"
		case strings.Contains(low, "terminal.app"):
			app = "Terminal"
		case strings.Contains(low, "visual studio code") || strings.Contains(low, "code.app"):
			app = "VS Code"
		}
		if app != "" {
			break
		}
		cur = ppid
	}
	if command == "" {
		command = fmt.Sprintf("pid %d", pid)
	}
	return command, app
}
