package main

import (
	"bufio"
	"math/bits"
	"os"
	"os/exec"
	"runtime"
	"sort"
	"strconv"
	"strings"
)

// PortInfo 对应 Android 端 LocalPortInfo（v1.12.0 端口清单互通）。
//
// 两端字段名与语义完全一致，便于任意一端（含 Web 控制台 / 第三方脚本）
// 用同一套解析代码消费 /api/ports 与 /api/info 里的 ports 字段。
type PortInfo struct {
	Port      int    `json:"port"`
	Protocol  string `json:"protocol"`
	LocalAddr string `json:"localAddr"`
	UID       int    `json:"uid"`
	Own       bool   `json:"own"`
	System    bool   `json:"system"`
	Owner     string `json:"owner"`
	// AppName 归属应用的显示名（v1.14.0，手机端用来展示「哪个 App 在监听」）。
	// Windows 侧取进程可执行文件名（如 chrome.exe）；Linux 侧取 /proc/<pid>/comm。
	// 取不到就空串，由对端 UI 回落显示 Owner。
	AppName  string `json:"appName"`
	Endpoint string `json:"endpoint"`
}

// localPorts 取本机全部监听端口（TCP LISTEN + UDP 绑定）。
//
// 为什么两条路：
//   - Windows / macOS：解析 `netstat -ano`（不做三方依赖，系统自带）；
//   - Linux：直接读 /proc/net/tcp|udp（比 netstat 稳，容器里 netstat 常缺）。
//
// 任何一条路失败都返回空表而不是报错——端口清单是增强能力，
// 不能因为它把 /api/info 之类的主链路带崩。
// localPortsWithSource 取端口清单并回报来源（v1.13.0）。
//
// 为什么带来源：Android 端新加了 source 字段（direct / shizuku / own / none），
// 桌面端也用同一套契约，对端（手机）才能用同一份 UI 逻辑判断「这是不是全量」。
// 这里 desktop 端两种取法都等价于系统全量，统一报 "desktop"；都没有报 "none"。
func localPortsWithSource() ([]PortInfo, string) {
	list := localPorts()
	if len(list) == 0 {
		return list, "none"
	}
	return list, "desktop"
}
func localPorts() []PortInfo {
	var raw []PortInfo
	if runtime.GOOS == "linux" {
		raw = portsFromProc()
	}
	if len(raw) == 0 {
		raw = portsFromNetstat()
	}
	// 去重（同一端口可能在 IPv4/IPv6 各绑一次）+ 排序，保证多端看到同一顺序。
	seen := make(map[string]bool, len(raw))
	out := make([]PortInfo, 0, len(raw))
	for _, p := range raw {
		key := p.Protocol + ":" + strconv.Itoa(p.Port) + ":" + p.LocalAddr
		if seen[key] {
			continue
		}
		seen[key] = true
		if p.Endpoint == "" {
			p.Endpoint = p.LocalAddr + ":" + strconv.Itoa(p.Port)
		}
		out = append(out, p)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Protocol != out[j].Protocol {
			return out[i].Protocol < out[j].Protocol
		}
		return out[i].Port < out[j].Port
	})
	return out
}

// portsFromNetstat 解析系统 netstat 输出（Windows: `-ano`，*nix: `-lntu`）。
func portsFromNetstat() []PortInfo {
	args := []string{"-lntu"}
	if runtime.GOOS == "windows" {
		args = []string{"-ano"}
	}
	cmd := exec.Command("netstat", args...)
	outBytes, err := cmd.Output()
	if err != nil {
		return nil
	}
	sc := bufio.NewScanner(strings.NewReader(string(outBytes)))
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	var out []PortInfo
	for sc.Scan() {
		fields := strings.Fields(sc.Text())
		if len(fields) < 4 {
			continue
		}
		proto := strings.ToLower(fields[0])
		if !strings.HasPrefix(proto, "tcp") && !strings.HasPrefix(proto, "udp") {
			continue
		}
		// TCP 必须处于 LISTEN 态；UDP 无状态列。
		isUDP := strings.HasPrefix(proto, "udp")
		if !isUDP {
			state := strings.ToUpper(fields[3])
			if !strings.Contains(state, "LISTEN") {
				continue
			}
		}
		local := fields[1]
		idx := strings.LastIndex(local, ":")
		if idx <= 0 {
			continue
		}
		port, err := strconv.Atoi(local[idx+1:])
		if err != nil || port <= 0 {
			continue
		}
		addr := strings.Trim(local[:idx], "[]")
		norm := addr
		if addr == "0.0.0.0" || addr == "::" || addr == "*" {
			norm = "*"
		}
		// 归属：Windows netstat 末尾是 PID（UDP 行没有状态列，PID 在索引 3）。
		owner := ""
		pidVal := 0
		pidIdx := len(fields) - 1
		if isUDP && len(fields) >= 4 {
			pidIdx = 3
		}
		if pidIdx >= 0 && pidIdx < len(fields) {
			if pid, e := strconv.Atoi(fields[pidIdx]); e == nil && pid > 0 {
				pidVal = pid
				owner = "PID " + strconv.Itoa(pid)
			}
		}
		out = append(out, PortInfo{
			Port:      port,
			Protocol:  map[bool]string{true: "udp", false: "tcp"}[isUDP],
			LocalAddr: norm,
			UID:       -1,
			Owner:     owner,
			AppName:   processNameOf(pidVal),
			Endpoint:  norm + ":" + strconv.Itoa(port),
		})
	}
	return out
}

// portsFromProc 读 Linux /proc/net/{tcp,tcp6,udp,udp6}。
//
// 各列含义同 Android 侧实现：第 2 列 local_address（hexIP:hexPort），
// 第 4 列 state（0A = LISTEN），第 8 列 uid。
func portsFromProc() []PortInfo {
	var out []PortInfo
	for _, name := range []string{"tcp", "tcp6", "udp", "udp6"} {
		f, err := os.Open("/proc/net/" + name)
		if err != nil {
			continue
		}
		isUDP := strings.HasPrefix(name, "udp")
		sc := bufio.NewScanner(f)
		first := true
		for sc.Scan() {
			if first {
				first = false
				continue // 表头
			}
			cols := strings.Fields(sc.Text())
			if len(cols) < 8 {
				continue
			}
			if !isUDP && cols[3] != "0A" {
				continue // 非 LISTEN
			}
			hostHex, portHex, ok := strings.Cut(cols[1], ":")
			if !ok {
				continue
			}
			port, err := strconv.ParseInt(portHex, 16, 32)
			if err != nil || port <= 0 {
				continue
			}
			addr := hexAddr(hostHex)
			if addr == "0.0.0.0" || addr == "::" || addr == "*" {
				addr = "*"
			}
			uid, _ := strconv.Atoi(cols[7])
			out = append(out, PortInfo{
				Port:      int(port),
				Protocol:  map[bool]string{true: "udp", false: "tcp"}[isUDP],
				LocalAddr: addr,
				UID:       uid,
				System:    uid >= 0 && uid < 1000,
				Endpoint:  addr + ":" + strconv.Itoa(int(port)),
			})
		}
		_ = f.Close()
	}
	return out
}

// processNameOf 按 PID 取进程可执行名（v1.14.0，供手机端展示「哪个 App 在监听」）。
//
// 为什么不去查窗口标题/文件描述：跨平台能稳定拿到的只有「可执行名」，
// 而对端 UI 需要的正是这类人类可读名（chrome.exe / qq.exe），够用且零依赖。
// 任何一步失败都返回空串，由对端回落显示 Owner（PID xxx），绝不影响主链路。
func processNameOf(pid int) string {
	if pid <= 0 {
		return ""
	}
	if runtime.GOOS == "linux" {
		// Linux：/proc/<pid>/comm 是一行短名，比解析 ps 快得多。
		b, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/comm")
		if err != nil {
			return ""
		}
		return strings.TrimSpace(string(b))
	}
	// Windows：tasklist /FI "PID eq N" /FO CSV /NH → "chrome.exe","1234",...
	// 输出含中文表头/本地化字段，这里只取第一列并去掉引号。
	out, err := exec.Command(
		"tasklist", "/FI", "PID eq "+strconv.Itoa(pid), "/FO", "CSV", "/NH",
	).Output()
	if err != nil {
		return ""
	}
	line := strings.TrimSpace(string(out))
	if line == "" || strings.HasPrefix(line, "INFO:") {
		return ""
	}
	first := line
	if i := strings.Index(line, ","); i > 0 {
		first = line[:i]
	}
	return strings.Trim(first, "\" ")
}

// hexAddr 把 /proc/net 的小端十六进制地址还原成可读 IP。
//
// IPv4：“0100007F” → 127.0.0.1（4 字节小端反转）；
// IPv6：4 个 32bit 小端字，反字节序后拼成 8 组 16bit。
func hexAddr(hex string) string {
switch len(hex) {
case 8:
v, err := strconv.ParseUint(hex, 16, 32)
if err != nil {
return "*"
}
b := bits.ReverseBytes32(uint32(v))
return strconv.Itoa(int(b>>24)) + "." +
strconv.Itoa(int((b>>16)&0xff)) + "." +
strconv.Itoa(int((b>>8)&0xff)) + "." +
strconv.Itoa(int(b&0xff))
case 32:
segs := make([]string, 0, 8)
for g := 0; g < 4; g++ {
chunk := hex[g*8 : g*8+8]
v, err := strconv.ParseUint(chunk, 16, 32)
if err != nil {
return "*"
}
w := bits.ReverseBytes32(uint32(v))
segs = append(segs,
strconv.FormatUint(uint64(w>>16), 16),
strconv.FormatUint(uint64(w&0xffff), 16))
}
return strings.Join(segs, ":")
default:
return "*"
}
}
