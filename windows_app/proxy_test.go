package main

import (
	"bufio"
	"encoding/binary"
	"io"
	"net"
	"strconv"
	"strings"
	"testing"
	"time"
)

// TestProxyEngineSMOKE 端到端验证桌面端代理引擎（v1.7.0）。
//
// 锁死四条底线，与手机端 proxy_engine_test.dart 一一对应：
//  1. 未授权 IP 拒绝并计数；
//  2. SOCKS5 握手 + CONNECT 到本地 echo 能双向透传；
//  3. HTTP CONNECT 隧道能透传；
//  4. 普通 HTTP 代理改写为 origin-form 并剥掉 proxy-* 头。
func TestProxyEngineSMOKE(t *testing.T) {
	echo, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("echo listen: %v", err)
	}
	defer echo.Close()
	go func() {
		for {
			c, err := echo.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_, _ = io.Copy(conn, conn)
			}(c)
		}
	}()

	t.Run("未授权拒绝", func(t *testing.T) {
		p := newProxyEngine(func(string) bool { return false }, func(string, ...any) {})
		port, err := p.Start(freePort(t))
		if err != nil {
			t.Fatalf("start: %v", err)
		}
		defer p.Stop()
		c, err := net.Dial("tcp", "127.0.0.1:"+strconv.Itoa(port))
		if err != nil {
			t.Fatalf("dial: %v", err)
		}
		defer c.Close()
		_, _ = c.Write([]byte{0x05, 0x01, 0x00})
		time.Sleep(200 * time.Millisecond)
		if got := p.Snapshot()["rejected"].(int64); got < 1 {
			t.Fatalf("rejected 期望 >=1，实际 %d", got)
		}
	})

	t.Run("SOCKS5 CONNECT 透传", func(t *testing.T) {
		p := newProxyEngine(func(string) bool { return true }, func(string, ...any) {})
		port, err := p.Start(freePort(t))
		if err != nil {
			t.Fatalf("start: %v", err)
		}
		defer p.Stop()

		c, err := net.Dial("tcp", "127.0.0.1:"+strconv.Itoa(port))
		if err != nil {
			t.Fatalf("dial: %v", err)
		}
		defer c.Close()
		br := bufio.NewReader(c)

		_, _ = c.Write([]byte{0x05, 0x01, 0x00})
		neg := make([]byte, 2)
		if _, err := io.ReadFull(br, neg); err != nil {
			t.Fatalf("neg read: %v", err)
		}
		if neg[0] != 0x05 || neg[1] != 0x00 {
			t.Fatalf("neg 期望 [5 0]，实际 %v", neg)
		}

		echoPort := echo.Addr().(*net.TCPAddr).Port
		req := []byte{0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1, 0, 0}
		binary.BigEndian.PutUint16(req[8:], uint16(echoPort))
		_, _ = c.Write(req)
		rep := make([]byte, 10)
		if _, err := io.ReadFull(br, rep); err != nil {
			t.Fatalf("rep read: %v", err)
		}
		if rep[1] != 0x00 {
			t.Fatalf("REP 期望 0，实际 %d", rep[1])
		}

		_, _ = c.Write([]byte("ping"))
		back := make([]byte, 4)
		if _, err := io.ReadFull(br, back); err != nil {
			t.Fatalf("echo read: %v", err)
		}
		if string(back) != "ping" {
			t.Fatalf("echo 期望 ping，实际 %q", string(back))
		}
	})

	t.Run("HTTP CONNECT 隧道", func(t *testing.T) {
		p := newProxyEngine(func(string) bool { return true }, func(string, ...any) {})
		port, err := p.Start(freePort(t))
		if err != nil {
			t.Fatalf("start: %v", err)
		}
		defer p.Stop()

		c, err := net.Dial("tcp", "127.0.0.1:"+strconv.Itoa(port))
		if err != nil {
			t.Fatalf("dial: %v", err)
		}
		defer c.Close()
		br := bufio.NewReader(c)

		echoPort := echo.Addr().(*net.TCPAddr).Port
		head := "CONNECT 127.0.0.1:" + itoa(echoPort) + " HTTP/1.1\r\nHost: x\r\n\r\n"
		// 头与 payload 一次性写出，模拟 TLS ClientHello 与 CONNECT 同批到达。
		_, _ = c.Write([]byte(head + "early"))
		line, err := br.ReadString('\n')
		if err != nil {
			t.Fatalf("status read: %v", err)
		}
		if !strings.Contains(line, "200") {
			t.Fatalf("状态行期望 200，实际 %q", line)
		}
		// 吃掉剩余空行
		for {
			l, err := br.ReadString('\n')
			if err != nil {
				t.Fatalf("header read: %v", err)
			}
			if strings.TrimRight(l, "\r\n") == "" {
				break
			}
		}
		back := make([]byte, 5)
		if _, err := io.ReadFull(br, back); err != nil {
			t.Fatalf("echo read: %v", err)
		}
		if string(back) != "early" {
			t.Fatalf("首包期望 early，实际 %q", string(back))
		}
	})

	t.Run("普通 HTTP 代理改写", func(t *testing.T) {
		got := make(chan string, 1)
		target, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatalf("target listen: %v", err)
		}
		defer target.Close()
		go func() {
			c, err := target.Accept()
			if err != nil {
				return
			}
			defer c.Close()
			br := bufio.NewReader(c)
			var sb strings.Builder
			for {
				l, err := br.ReadString('\n')
				if err != nil {
					break
				}
				sb.WriteString(l)
				if strings.TrimRight(l, "\r\n") == "" {
					break
				}
			}
			got <- sb.String()
			_, _ = c.Write([]byte("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"))
		}()

		p := newProxyEngine(func(string) bool { return true }, func(string, ...any) {})
		port, err := p.Start(freePort(t))
		if err != nil {
			t.Fatalf("start: %v", err)
		}
		defer p.Stop()

		c, err := net.Dial("tcp", "127.0.0.1:"+strconv.Itoa(port))
		if err != nil {
			t.Fatalf("dial: %v", err)
		}
		defer c.Close()

		tp := target.Addr().(*net.TCPAddr).Port
		req := "GET http://127.0.0.1:" + itoa(tp) + "/abc?x=1 HTTP/1.1\r\n" +
			"Host: 127.0.0.1:" + itoa(tp) + "\r\n" +
			"Proxy-Connection: keep-alive\r\n" +
			"Proxy-Authorization: Basic zzz\r\n\r\n"
		_, _ = c.Write([]byte(req))

		select {
		case forwarded := <-got:
			if !strings.Contains(forwarded, "GET /abc?x=1 HTTP/1.1") {
				t.Fatalf("改写期望 origin-form，实际 %q", forwarded)
			}
			low := strings.ToLower(forwarded)
			if strings.Contains(low, "proxy-connection") || strings.Contains(low, "proxy-authorization") {
				t.Fatalf("proxy-* 头未剥离：%q", forwarded)
			}
		case <-time.After(5 * time.Second):
			t.Fatal("目标端未收到请求")
		}
	})
}

func freePort(t *testing.T) int {
	t.Helper()
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("freePort: %v", err)
	}
	p := l.Addr().(*net.TCPAddr).Port
	_ = l.Close()
	return p
}
