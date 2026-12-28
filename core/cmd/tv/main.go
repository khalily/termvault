package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

type cliRequest struct {
	Command string `json:"command"`
	Ref     string `json:"ref,omitempty"`
	Field   string `json:"field,omitempty"`
	Kind    string `json:"kind,omitempty"`
}

type cliResponse struct {
	OK    bool            `json:"ok"`
	Data  json.RawMessage `json:"data,omitempty"`
	Error string          `json:"error,omitempty"`
}

func defaultSocketPath() string {
	if env := os.Getenv("TERMVAULT_CLI_SOCK"); env != "" {
		return env
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "/tmp/termvault/cli.sock"
	}
	return filepath.Join(home, "Library", "Application Support", "TermVault", "cli.sock")
}

func sendCLI(req cliRequest) (cliResponse, error) {
	sock := defaultSocketPath()
	conn, err := net.DialTimeout("unix", sock, 2*time.Second)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) || errors.Is(err, syscall.ENOENT) {
			return cliResponse{}, fmt.Errorf("无法连接到 TermVault（%s）：请确认 TermVault.app 已启动，且未在「设置 → tv CLI 访问控制」中关闭 CLI 访问", sock)
		}
		return cliResponse{}, fmt.Errorf("无法连接到 TermVault（%s），请检查 TermVault.app 运行状态或 CLI 访问策略: %w", sock, err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(65 * time.Second))

	payload, err := json.Marshal(req)
	if err != nil {
		return cliResponse{}, err
	}
	if _, err := conn.Write(append(payload, '\n')); err != nil {
		return cliResponse{}, err
	}
	scanner := bufio.NewScanner(conn)
	scanner.Buffer(make([]byte, 64*1024), 4*1024*1024)
	if !scanner.Scan() {
		if err := scanner.Err(); err != nil {
			return cliResponse{}, err
		}
		return cliResponse{}, fmt.Errorf("TermVault 连接已提前关闭")
	}
	var resp cliResponse
	if err := json.Unmarshal(scanner.Bytes(), &resp); err != nil {
		return cliResponse{}, fmt.Errorf("无效响应: %w", err)
	}
	return resp, nil
}

func usage() {
	fmt.Fprintln(os.Stderr, `用法: tv <命令> [参数]
  tv list [--type password|ssh]        列出条目摘要（不含明文，需弹窗/Touch ID 授权）
  tv get <条目名|UUID> [--field ...]   获取 password / username / otp（每次默认弹 Touch ID 确认，禁止导出 SSH 私钥口令）
  tv ssh-list                          列出受管 SSH 公钥与指纹
  tv status                            查看锁定、同步与 CLI 策略状态
  tv lock                              立即锁定并清空内存密钥及 CLI 临时授权
  tv backup                            立即向 iCloud Vault/Backups 生成快照备份（需弹窗/Touch ID 授权）`)
}

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	cmd := os.Args[1]
	switch cmd {
	case "status", "lock", "backup":
		resp, err := sendCLI(cliRequest{Command: cmd})
		if err != nil {
			fmt.Fprintln(os.Stderr, "错误:", err)
			os.Exit(1)
		}
		if !resp.OK {
			fmt.Fprintln(os.Stderr, "错误:", resp.Error)
			os.Exit(1)
		}
		if cmd == "backup" {
			var path string
			if err := json.Unmarshal(resp.Data, &path); err == nil {
				fmt.Println(path)
				return
			}
		}
		fmt.Println(string(resp.Data))

	case "ssh-list":
		resp, err := sendCLI(cliRequest{Command: "ssh-list"})
		if err != nil {
			fmt.Fprintln(os.Stderr, "错误:", err)
			os.Exit(1)
		}
		if !resp.OK {
			fmt.Fprintln(os.Stderr, "错误:", resp.Error)
			os.Exit(1)
		}
		var keys []struct {
			Title       string `json:"title"`
			Format      string `json:"format"`
			Fingerprint string `json:"fingerprint"`
			Comment     string `json:"comment"`
		}
		if err := json.Unmarshal(resp.Data, &keys); err != nil {
			fmt.Fprintln(os.Stderr, "错误:", err)
			os.Exit(1)
		}
		for _, k := range keys {
			fmt.Printf("%s\t%s\t%s\t%s\n", k.Title, k.Format, k.Fingerprint, k.Comment)
		}

	case "list":
		fs := flag.NewFlagSet("list", flag.ExitOnError)
		kind := fs.String("type", "", "filter by password or ssh")
		_ = fs.Parse(os.Args[2:])
		resp, err := sendCLI(cliRequest{Command: "list", Kind: strings.TrimSpace(*kind)})
		if err != nil {
			fmt.Fprintln(os.Stderr, "错误:", err)
			os.Exit(1)
		}
		if !resp.OK {
			fmt.Fprintln(os.Stderr, "错误:", resp.Error)
			os.Exit(1)
		}
		var entries []struct {
			UUID     string `json:"uuid"`
			Kind     string `json:"kind"`
			Title    string `json:"title"`
			Username string `json:"username"`
			HasTOTP  bool   `json:"hasTOTP"`
		}
		if err := json.Unmarshal(resp.Data, &entries); err != nil {
			fmt.Fprintln(os.Stderr, "错误:", err)
			os.Exit(1)
		}
		for _, e := range entries {
			otpTag := ""
			if e.HasTOTP {
				otpTag = " [TOTP]"
			}
			fmt.Printf("%s\t%s\t%s\t%s%s\n", e.UUID[:8], e.Kind, e.Title, e.Username, otpTag)
		}

	case "get":
		if len(os.Args) < 3 {
			fmt.Fprintln(os.Stderr, "错误: 缺少条目名称或 UUID")
			usage()
			os.Exit(2)
		}
		fs := flag.NewFlagSet("get", flag.ExitOnError)
		field := fs.String("field", "password", "password | username | otp")
		// Allow flags either before or after the positional ref.
		var ref string
		var flagArgs []string
		for i := 2; i < len(os.Args); i++ {
			a := os.Args[i]
			if strings.HasPrefix(a, "-") {
				flagArgs = append(flagArgs, a)
				if a == "--field" || a == "-field" {
					if i+1 < len(os.Args) {
						i++
						flagArgs = append(flagArgs, os.Args[i])
					}
				}
			} else if ref == "" {
				ref = a
			}
		}
		_ = fs.Parse(flagArgs)
		if ref == "" {
			fmt.Fprintln(os.Stderr, "错误: 缺少条目名称或 UUID")
			os.Exit(2)
		}
		resp, err := sendCLI(cliRequest{Command: "get", Ref: ref, Field: *field})
		if err != nil {
			fmt.Fprintln(os.Stderr, "错误:", err)
			os.Exit(1)
		}
		if !resp.OK {
			fmt.Fprintln(os.Stderr, "错误:", resp.Error)
			os.Exit(1)
		}
		var val string
		if err := json.Unmarshal(resp.Data, &val); err != nil {
			fmt.Fprintln(os.Stderr, "错误:", err)
			os.Exit(1)
		}
		fmt.Print(val)

	default:
		usage()
		os.Exit(2)
	}
}
