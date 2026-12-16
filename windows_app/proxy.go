package main

import (
	"bufio"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// ProxyEngine 是桌面端的「网络共享出口」引擎（v1.7.0）。
//
// 与手机端 lib/core/proxy_engine.dart 语义严格对齐：
//   - 同一端口同时讲 SOCKS5 与 HTTP（CONNECT 隧道 + 普通代理），看首字节分流；
//   - 白名单鉴权前置，未授权 IP 直接断链并计数，绝不成为免费梯子；
//   - 端口占用时自动 +1..+20 退避，与 HTTP 服务同一策略。
//
// 只用标准库，不引第三方依赖，桌面端 exe 体积不受影响。
type ProxyEngine struct {
	mu       sync.Mutex
	ln       net.Listener
	port     int
	authoriz func(string) bool
	logf     func(string, ...any)

	active   int64
	total    int64
	rejected int64
	bytesUp  int64
	bytesDn  int64

	lastErr string
	conns   map[net.Conn]struct{}
}

func newProxyEngine(authorize func(string) bool, logf func(string, ...any)) *ProxyEngine {
	return &ProxyEngine{
		authoriz: authorize,
		logf:     logf,
		conns:    make(map[net.Conn]struct{}),
	}
}

func (p *ProxyEngine) running() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.ln != nil
}

// Snapshot 返回运行态，字段名与 Android 端 /api/share 的 proxy 段完全一致。
func (p *ProxyEngine) Snapshot() map[string]any {
	p.mu.Lock()
	run := p.ln != nil
	port := p.port
	lastErr := p.lastErr
	p.mu.Unlock()
	out := map[string]any{
		"running":   run,
		"port":      port,
		"active":    atomic.LoadInt64(&p.active),
		"total":     atomic.LoadInt64(&p.total),
		"rejected":  atomic.LoadInt64(&p.rejected),
		"bytesUp":   atomic.LoadInt64(&p.bytesUp),
		"bytesDown": atomic.LoadInt64(&p.bytesDn),
	}
	if lastErr != "" {
		out["lastError"] = lastErr
	}
	return out
}

// Start 在 base..base+20 之间找一个可用端口启动代理。
func (p *ProxyEngine) Start(base int) (int, error) {
	p.Stop()
	var lastErr error
	for port := base; port <= base+20; port++ {
		ln, err := net.Listen("tcp4", ":"+strconv.Itoa(port))
		if err != nil {
			lastErr = err
			continue
		}
		p.mu.Lock()
		p.ln = ln
		p.port = port
		p.mu.Unlock()
		go p.acceptLoop(ln)
		p.logf("网络共享代理已启动 0.0.0.0:%d（SOCKS5 / HTTP CONNECT 同端口）", port)
		return port, nil
	}
	p.mu.Lock()
	p.lastErr = "端口全部占用"
	p.mu.Unlock()
	p.logf("代理端口全部占用，网络共享暂不可用")
	if lastErr == nil {
		lastErr = fmt.Errorf("no free port")
	}
	return 0, lastErr
}

func (p *ProxyEngine) Stop() {
	p.mu.Lock()
	ln := p.ln
	p.ln = nil
	p.port = 0
	conns := make([]net.Conn, 0, len(p.conns))
	for c := range p.conns {
		conns = append(conns, c)
	}
	p.conns = make(map[net.Conn]struct{})
	p.mu.Unlock()

	if ln != nil {
		_ = ln.Close()
	}
	for _, c := range conns {
		_ = c.Close()
	}
	atomic.StoreInt64(&p.active, 0)
}

func (p *ProxyEngine) track(c net.Conn, add bool) {
	p.mu.Lock()
	if add {
		p.conns[c] = struct{}{}
	} else {
		delete(p.conns, c)
	}
	p.mu.Unlock()
}

func (p *ProxyEngine) acceptLoop(ln net.Listener) {
	for {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		ip := ""
		if a, ok := c.RemoteAddr().(*net.TCPAddr); ok {
			ip = a.IP.String()
		}
		if !p.authoriz(ip) {
			atomic.AddInt64(&p.rejected, 1)
			p.logf("拒绝未授权设备借用网络：%s", ip)
			_ = c.Close()
			continue
		}
		p.track(c, true)
		atomic.AddInt64(&p.active, 1)
		go func(conn net.Conn, srcIP string) {
			defer func() {
				p.track(conn, false)
				atomic.AddInt64(&p.active, -1)
				_ = conn.Close()
			}()
			p.serve(conn, srcIP)
		}(c, ip)
	}
}

func (p *ProxyEngine) serve(c net.Conn, ip string) {
	_ = c.SetDeadline(time.Now().Add(20 * time.Second))
	br := bufio.NewReaderSize(c, 32*1024)
	first, err := br.Peek(1)
	if err != nil {
		return
	}
	// 握手阶段有超时兜底；进入隧道后清掉 deadline，长连接不能被误杀。
	if first[0] == 0x05 {
		p.serveSocks5(c, br, ip)
	} else {
		p.serveHTTP(c, br, ip)
	}
}

// ---------------------------------------------------------------- SOCKS5

func (p *ProxyEngine) serveSocks5(c net.Conn, br *bufio.Reader, ip string) {
	// VER NMETHODS METHODS...
	ver, err := br.ReadByte()
	if err != nil || ver != 0x05 {
		return
	}
	nm, err := br.ReadByte()
	if err != nil || nm == 0 {
		return
	}
	methods := make([]byte, nm)
	if _, err := io.ReadFull(br, methods); err != nil {
		return
	}
	noAuth := false
	for _, m := range methods {
		if m == 0x00 {
			noAuth = true
		}
	}
	if !noAuth {
		// 无可接受方法
		_, _ = c.Write([]byte{0x05, 0xFF})
		return
	}
	if _, err := c.Write([]byte{0x05, 0x00}); err != nil {
		return
	}

	// VER CMD RSV ATYP
	head := make([]byte, 4)
	if _, err := io.ReadFull(br, head); err != nil {
		return
	}
	cmd, atyp := head[1], head[3]
	var host string
	switch atyp {
	case 0x01:
		b := make([]byte, 4)
		if _, err := io.ReadFull(br, b); err != nil {
			return
		}
		host = net.IP(b).String()
	case 0x03:
		l, err := br.ReadByte()
		if err != nil {
			return
		}
		b := make([]byte, int(l))
		if _, err := io.ReadFull(br, b); err != nil {
			return
		}
		host = string(b)
	case 0x04:
		b := make([]byte, 16)
		if _, err := io.ReadFull(br, b); err != nil {
			return
		}
		host = net.IP(b).String()
	default:
		p.socksReply(c, 0x08) // 地址类型不支持
		return
	}
	pb := make([]byte, 2)
	if _, err := io.ReadFull(br, pb); err != nil {
		return
	}
	port := int(binary.BigEndian.Uint16(pb))

	if cmd != 0x01 {
		p.socksReply(c, 0x07) // 只支持 CONNECT
		return
	}

	remote, err := net.DialTimeout("tcp", net.JoinHostPort(host, strconv.Itoa(port)), 12*time.Second)
	if err != nil {
		p.socksReply(c, 0x05)
		p.setErr("目标不可达 " + net.JoinHostPort(host, strconv.Itoa(port)))
		p.logf("SOCKS5 目标不可达：%s:%d", host, port)
		return
	}
	p.socksReply(c, 0x00)
	atomic.AddInt64(&p.total, 1)
	p.logf("SOCKS5 接通 %s → %s:%d", ip, host, port)
	p.pump(c, br, remote)
}

func (p *ProxyEngine) socksReply(c net.Conn, code byte) {
	_, _ = c.Write([]byte{0x05, code, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
}

func (p *ProxyEngine) setErr(msg string) {
	p.mu.Lock()
	p.lastErr = msg
	p.mu.Unlock()
}

// ----------------------------------------------------------- HTTP 代理

func (p *ProxyEngine) serveHTTP(c net.Conn, br *bufio.Reader, ip string) {
	reqLine, err := br.ReadString('\n')
	if err != nil {
		return
	}
	reqLine = strings.TrimRight(reqLine, "\r\n")
	parts := strings.Fields(reqLine)
	if len(parts) < 2 {
		_, _ = c.Write([]byte("HTTP/1.1 400 Bad Request\r\n\r\n"))
		return
	}
	// 读完请求头（bufio 里多读的 body 由后续 io.Copy 自然带过去，Go 不会丢字节）。
	headers := make([]string, 0, 16)
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			return
		}
		trimmed := strings.TrimRight(line, "\r\n")
		if trimmed == "" {
			break
		}
		headers = append(headers, trimmed)
		if len(headers) > 200 {
			break
		}
	}

	method := strings.ToUpper(parts[0])
	target := parts[1]

	if method == "CONNECT" {
		idx := strings.LastIndex(target, ":")
		if idx <= 0 {
			_, _ = c.Write([]byte("HTTP/1.1 400 Bad Request\r\n\r\n"))
			return
		}
		host := target[:idx]
		port, _ := strconv.Atoi(target[idx+1:])
		if port == 0 {
			port = 443
		}
		remote, err := net.DialTimeout("tcp", net.JoinHostPort(host, strconv.Itoa(port)), 12*time.Second)
		if err != nil {
			_, _ = c.Write([]byte("HTTP/1.1 502 Bad Gateway\r\n\r\n"))
			p.setErr("目标不可达 " + target)
			p.logf("CONNECT 目标不可达：%s", target)
			return
		}
		if _, err := c.Write([]byte("HTTP/1.1 200 Connection Established\r\n\r\n")); err != nil {
			_ = remote.Close()
			return
		}
		atomic.AddInt64(&p.total, 1)
		p.logf("HTTP CONNECT 隧道 %s → %s", ip, target)
		p.pump(c, br, remote)
		return
	}

	// 普通 HTTP 代理：改成 origin-form 并剥掉 proxy-* 头。
	idx := strings.Index(target, "://")
	if idx < 0 {
		_, _ = c.Write([]byte("HTTP/1.1 400 Bad Request\r\n\r\n"))
		return
	}
	rest := target[idx+3:]
	hostPort := rest
	path := "/"
	if slash := strings.IndexByte(rest, '/'); slash >= 0 {
		hostPort = rest[:slash]
		path = rest[slash:]
	}
	host := hostPort
	port := 80
	if colon := strings.LastIndex(hostPort, ":"); colon > 0 {
		host = hostPort[:colon]
		if v, err := strconv.Atoi(hostPort[colon+1:]); err == nil {
			port = v
		}
	}
	if strings.HasPrefix(strings.ToLower(target), "https://") && port == 80 {
		port = 443
	}

	remote, err := net.DialTimeout("tcp", net.JoinHostPort(host, strconv.Itoa(port)), 12*time.Second)
	if err != nil {
		_, _ = c.Write([]byte("HTTP/1.1 502 Bad Gateway\r\n\r\n"))
		return
	}

	var sb strings.Builder
	version := "HTTP/1.1"
	if len(parts) >= 3 {
		version = parts[2]
	}
	sb.WriteString(parts[0] + " " + path + " " + version + "\r\n")
	for _, h := range headers {
		lh := strings.ToLower(h)
		if strings.HasPrefix(lh, "proxy-connection:") ||
			strings.HasPrefix(lh, "proxy-authorization:") {
			continue
		}
		sb.WriteString(h + "\r\n")
	}
	sb.WriteString("\r\n")
	body := []byte(sb.String())
	if _, err := remote.Write(body); err != nil {
		_ = remote.Close()
		return
	}
	atomic.AddInt64(&p.bytesUp, int64(len(body)))
	atomic.AddInt64(&p.total, 1)
	p.logf("HTTP 代理 %s → %s:%d", ip, host, port)
	p.pump(c, br, remote)
}

// pump 双向透传：[br] 里可能已有缓冲字节（首包常与握手同批到达），
// 用 io.Copy 从 br 读即可自然带过去，不会丢首包。
func (p *ProxyEngine) pump(client net.Conn, br *bufio.Reader, remote net.Conn) {
	defer remote.Close()
	_ = client.SetDeadline(time.Time{})
	_ = remote.SetDeadline(time.Time{})

	done := make(chan struct{}, 2)

	go func() {
		n, _ := io.Copy(remote, br)
		atomic.AddInt64(&p.bytesUp, n)
		done <- struct{}{}
	}()
	go func() {
		n, _ := io.Copy(client, remote)
		atomic.AddInt64(&p.bytesDn, n)
		done <- struct{}{}
	}()

	<-done
	_ = client.Close()
	_ = remote.Close()
	<-done
}
