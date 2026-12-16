package main

import (
	"bufio"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

var (
	store  *Store
	peers  *PeerTable
	disco  *Disco
	web    *HTTPServer
	logMu  = make(chan logLine, 256)
	console = bufio.NewReader(os.Stdin)
)

type logLine struct {
	at  time.Time
	msg string
}

// logf 统一日志出口：既能打印到控制台，也不阻塞协议协程。
func logf(format string, args ...any) {
	msg := fmt.Sprintf(format, args...)
	select {
	case logMu <- logLine{at: time.Now(), msg: msg}:
	default:
	}
}

func drainLogs() {
	go func() {
		for l := range logMu {
			fmt.Printf("  %s %s\n", l.at.Format("15:04:05"), l.msg)
		}
	}()
}

func main() {
	fmt.Println()
	fmt.Println("  ╔══════════════════════════════════════════════╗")
	fmt.Println("  ║     綦桐设备端到端组网 · Windows 版          ║")
	fmt.Println("  ║     与手机 App 同一协议，自动互相发现        ║")
	fmt.Println("  ╚══════════════════════════════════════════════╝")
	fmt.Println()

	st, err := openStore()
	if err != nil {
		fmt.Println("  ✗ 初始化失败：", err)
		waitExit()
		return
	}
	store = st
	peers = newPeerTable()
	drainLogs()

	fmt.Printf("  设备名：%s\n", store.ID.Name)
	fmt.Printf("  设备ID：%s\n", store.ID.ID)
	fmt.Printf("  组网IP：%s\n", store.ID.MeshIP)
	fmt.Printf("  共享目录：%s\n", store.Shared)
	fmt.Println()

	port := 0
	web = newHTTPServer(store, peers, logf)
	if port, err = web.start(store.ID.HTTP); err != nil {
		fmt.Println("  ✗ HTTP 服务启动失败：", err)
		waitExit()
		return
	}
	store.ID.HTTP = port
	store.save()
	logf("HTTP 服务已启动：0.0.0.0:%d", port)

	d := newDisco(store, peers, logf)
	if err := d.start(); err != nil {
		fmt.Println("  ✗ UDP 发现启动失败：", err)
		fmt.Println("    可能端口 47777 被占用，或防火墙拦截。")
	} else {
		disco = d
		logf("UDP 发现已启动：端口 %d", store.ID.Disc)
	}

	// 巡检：4 秒判超时离线，6 秒探活已知对端。
	go loop(4*time.Second, func() { peers.sweep(12 * time.Second) })
	go loop(6*time.Second, probeAll)

	printStatus()
	printHelp()

	go func() {
		sig := make(chan os.Signal, 1)
		signal.Notify(sig, os.Interrupt, syscall.SIGTERM)
		<-sig
		shutdown()
		os.Exit(0)
	}()

	repl()
}

func loop(d time.Duration, fn func()) {
	t := time.NewTicker(d)
	defer t.Stop()
	for range t.C {
		fn()
	}
}

// probeAll 对已知对端逐个 GET /api/ping 刷新在线状态与 rtt。
func probeAll() {
	list := peers.snapshot()
	cli := &http.Client{Timeout: 900 * time.Millisecond}
	for _, p := range list {
		if p.IP == "" || p.Port <= 0 {
			continue
		}
		start := time.Now()
		resp, err := cli.Get(fmt.Sprintf("http://%s:%d/api/ping", p.IP, p.Port))
		if err != nil {
			peers.setOnline(p.ID, false, 0)
			continue
		}
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1024))
		resp.Body.Close()
		peers.setOnline(p.ID, resp.StatusCode == 200, time.Since(start).Milliseconds())
	}
}

func shutdown() {
	if disco != nil {
		disco.close()
	}
	if web != nil && web.srv != nil {
		web.close()
	}
}

func waitExit() {
	fmt.Println()
	fmt.Print("  按回车键退出…")
	_, _ = console.ReadString('\n')
}

func printStatus() {
	fmt.Printf("  ▸ 在线设备 %d 台 · 本机端口 %d\n", peers.onlineCount(), store.ID.HTTP)
}

func printHelp() {
	fmt.Println()
	fmt.Println("  ── 命令 ────────────────────────────────────────")
	fmt.Println("   list, ls        查看在线设备")
	fmt.Println("   scan            扫描本网段（找不到设备时用）")
	fmt.Println("   add <ip[:port]> 手动添加设备")
	fmt.Println("   push <n> <文件> 把本机文件推给第 n 台设备")
	fmt.Println("   pull <n> <文件> 从第 n 台设备下载文件")
	fmt.Println("   files [n]       查看设备（或本机）共享的文件")
	fmt.Println("   rename <名字>   修改本机设备名")
	fmt.Println("   open            在资源管理器打开共享目录")
	fmt.Println("   ip              查看本机所有网卡地址")
	fmt.Println("   rescan          重建 UDP/HTTP 服务（换网后卡住时用）")
	fmt.Println("   help, ?         显示本帮助")
	fmt.Println("   quit, exit      退出")
	fmt.Println("  ────────────────────────────────────────────────")
	fmt.Println()
}

func repl() {
	for {
		fmt.Print("  > ")
		line, err := console.ReadString('\n')
		if err != nil {
			// stdin 被重定向到 /dev/null、或以服务方式启动时会立刻 EOF。
			// 这里绝不能退出——否则组网服务就跟着死了。改成原地等待信号。
			if err == io.EOF {
				fmt.Println()
				fmt.Println("  （未检测到控制台输入，服务继续在后台运行）")
				fmt.Println("  如需退出请按 Ctrl+C。")
				select {}
			}
			return
		}
		fields := strings.Fields(strings.TrimSpace(line))
		if len(fields) == 0 {
			continue
		}
		switch strings.ToLower(fields[0]) {
		case "quit", "exit", "q":
			shutdown()
			fmt.Println("  已退出。")
			return
		case "help", "?", "h":
			printHelp()
		case "list", "ls":
			cmdList()
		case "scan":
			cmdScan()
		case "add":
			if len(fields) < 2 {
				fmt.Println("  用法：add 192.168.1.20[:8089]")
				continue
			}
			cmdAdd(fields[1])
		case "push":
			if len(fields) < 3 {
				fmt.Println("  用法：push 1 D:\\照片.jpg")
				continue
			}
			idx, _ := strconv.Atoi(fields[1])
			cmdPush(idx, strings.Join(fields[2:], " "))
		case "pull":
			if len(fields) < 3 {
				fmt.Println("  用法：pull 1 文件名.zip")
				continue
			}
			idx, _ := strconv.Atoi(fields[1])
			cmdPull(idx, strings.Join(fields[2:], " "))
		case "files":
			idx := 0
			if len(fields) >= 2 {
				idx, _ = strconv.Atoi(fields[1])
			}
			cmdFiles(idx)
		case "rename":
			if len(fields) < 2 {
				fmt.Println("  用法：rename 我的电脑")
				continue
			}
			store.ID.Name = strings.Join(fields[1:], " ")
			store.save()
			if disco != nil {
				go disco.beaconNow(3)
			}
			fmt.Printf("  设备名已改为「%s」\n", store.ID.Name)
		case "open":
			fmt.Printf("  共享目录：%s\n", store.Shared)
			openExplorer(store.Shared)
		case "ip":
			for _, a := range localAddrs() {
				fmt.Printf("   %-22s %s/%d\n", a.Iface, a.Address, a.Prefix)
			}
		case "rescan":
			cmdRescan()
		default:
			fmt.Println("  未知命令，输入 help 查看全部命令。")
		}
		fmt.Println()
	}
}

func cmdList() {
	list := peers.snapshot()
	if len(list) == 0 {
		fmt.Println("  暂无设备。若手机已开组网，试试 scan 主动扫描。")
		return
	}
	fmt.Println("   序号  设备名                 地址              组网IP        状态   延迟")
	for i, p := range list {
		state := "离线"
		if p.Online {
			state = "在线"
		}
		rtt := "-"
		if p.RTTms > 0 {
			rtt = strconv.FormatInt(p.RTTms, 10) + "ms"
		}
		fmt.Printf("   %-5d %-22s %-17s %-13s %-6s %s\n",
			i+1, trunc(p.Name, 22), fmt.Sprintf("%s:%d", p.IP, p.Port), p.MeshIP, state, rtt)
	}
}

func trunc(s string, n int) string {
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	return string(r[:n-1]) + "…"
}

func cmdScan() {
	if disco == nil {
		fmt.Println("  UDP 发现未启动，无法扫描。")
		return
	}
	fmt.Println("  正在扫描本网段，请稍候…")
	n := disco.scanSubnet(true, func(p Peer) {
		fmt.Printf("   发现 %s（%s:%d）\n", p.Name, p.IP, p.Port)
	})
	fmt.Printf("  扫描完成，新增/在线 %d 台。\n", n)
	cmdList()
}

func cmdAdd(raw string) {
	ip, port := raw, store.ID.HTTP
	if i := strings.LastIndex(raw, ":"); i > 0 {
		ip = raw[:i]
		if p, err := strconv.Atoi(raw[i+1:]); err == nil {
			port = p
		}
	}
	info, ok := probeInfo(ip, store.ID.HTTP)
	id := info.ID
	if !ok || id == "" {
		// 探不到也先记下来，后面探活循环会持续尝试。
		id = "manual-" + ip
		fmt.Println("  暂时探不到该地址（可能端口不同），已记录并会持续重试。")
	}
	if info.Port > 0 {
		port = info.Port
	}
	peers.markManual(id, ip, port)
	probeAll()
	fmt.Println("  已添加。")
	cmdList()
}

func pickPeer(idx int) (Peer, bool) {
	list := peers.snapshot()
	if idx >= 1 && idx <= len(list) {
		return list[idx-1], true
	}
	if idx == 0 {
		return Peer{}, false
	}
	fmt.Println("  序号超出范围，先执行 list 查看。")
	return Peer{}, false
}

func cmdPush(idx int, path string) {
	p, ok := pickPeer(idx)
	if !ok {
		return
	}
	if p.IP == "" || p.Port <= 0 {
		fmt.Println("  该设备没有可用地址。")
		return
	}
	fi, err := os.Stat(path)
	if err != nil || fi.IsDir() {
		fmt.Println("  文件不存在或是一个目录：", path)
		return
	}
	fmt.Printf("  正在发送 %s（%s）→ %s …\n", filepath.Base(path), sizeLabel(fi.Size()), p.Name)
	start := time.Now()
	f, err := os.Open(path)
	if err != nil {
		fmt.Println("  打开失败：", err)
		return
	}
	defer f.Close()
	target := fmt.Sprintf("http://%s:%d/api/upload?name=%s",
		p.IP, p.Port, url.QueryEscape(filepath.Base(path)))
	req, _ := http.NewRequest(http.MethodPost, target, f)
	req.ContentLength = fi.Size()
	req.Header.Set("Content-Type", "application/octet-stream")
	cli := &http.Client{Timeout: 30 * time.Minute}
	resp, err := cli.Do(req)
	if err != nil {
		fmt.Println("  发送失败：", err)
		return
	}
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 8192))
	resp.Body.Close()
	if resp.StatusCode != 200 {
		fmt.Printf("  对方返回 %d：%s\n", resp.StatusCode, string(body))
		return
	}
	fmt.Printf("  发送成功，耗时 %s\n", time.Since(start).Round(time.Millisecond))
}

func cmdPull(idx int, name string) {
	p, ok := pickPeer(idx)
	if !ok {
		return
	}
	if p.IP == "" || p.Port <= 0 {
		fmt.Println("  该设备没有可用地址。")
		return
	}
	fmt.Printf("  正在从 %s 下载 %s …\n", p.Name, name)
	target := fmt.Sprintf("http://%s:%d/api/download?name=%s",
		p.IP, p.Port, url.QueryEscape(name))
	cli := &http.Client{Timeout: 30 * time.Minute}
	resp, err := cli.Get(target)
	if err != nil {
		fmt.Println("  下载失败：", err)
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		fmt.Printf("  对方返回 %d：%s\n", resp.StatusCode, string(body))
		return
	}
	out := filepath.Join(store.Shared, sanitizeName(name))
	f, err := os.Create(out)
	if err != nil {
		fmt.Println("  本地写入失败：", err)
		return
	}
	n, err := io.Copy(f, resp.Body)
	f.Close()
	if err != nil {
		fmt.Println("  传输中断：", err)
		return
	}
	fmt.Printf("  已保存到 %s（%s）\n", out, sizeLabel(n))
}

func cmdFiles(idx int) {
	if idx == 0 {
		list, err := store.listFiles()
		if err != nil {
			fmt.Println("  读取失败：", err)
			return
		}
		fmt.Printf("  本机共享（%d 个）：\n", len(list))
		for _, f := range list {
			fmt.Printf("   %-46s %10s\n", trunc(f.Name, 46), sizeLabel(f.Size))
		}
		return
	}
	p, ok := pickPeer(idx)
	if !ok {
		return
	}
	cli := &http.Client{Timeout: 8 * time.Second}
	resp, err := cli.Get(fmt.Sprintf("http://%s:%d/api/files", p.IP, p.Port))
	if err != nil {
		fmt.Println("  无法访问该设备：", err)
		return
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	fmt.Printf("  %s 的共享文件：\n%s\n", p.Name, string(raw))
}

func cmdRescan() {
	shutdown()
	time.Sleep(400 * time.Millisecond)
	web = newHTTPServer(store, peers, logf)
	if port, err := web.start(store.ID.HTTP); err == nil {
		store.ID.HTTP = port
		store.save()
		logf("HTTP 已重建：端口 %d", port)
	} else {
		fmt.Println("  HTTP 重建失败：", err)
	}
	d := newDisco(store, peers, logf)
	if err := d.start(); err == nil {
		disco = d
		logf("UDP 已重建")
	} else {
		fmt.Println("  UDP 重建失败：", err)
	}
	go probeAll()
}

func sizeLabel(n int64) string {
	const unit = 1024
	if n < unit {
		return strconv.FormatInt(n, 10) + " B"
	}
	div, exp := int64(unit), 0
	for m := n / unit; m >= unit; m /= unit {
		div *= unit
		exp++
	}
	return fmt.Sprintf("%.1f %cB", float64(n)/float64(div), "KMGTP"[exp])
}