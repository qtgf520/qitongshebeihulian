package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// InfoReply 对应 Android 端 /api/info 的返回体。
type InfoReply struct {
	ID       string   `json:"id"`
	Name     string   `json:"name"`
	Port     int      `json:"port"`
	Platform string   `json:"platform"`
	IPs      []string `json:"ips"`
	Version  string   `json:"version"`
	Rev      int      `json:"rev"`
	Uptime   int64    `json:"uptime"`
	Model    string   `json:"model"`
	MeshIP   string   `json:"meshIp"`
}

var bootAt = time.Now()

// HTTPServer 是本机的文件共享 Web 服务（与 Android 端接口 100% 对齐）。
type HTTPServer struct {
	srv  *http.Server
	st   *Store
	pt   *PeerTable
	port int
	logf func(string, ...any)
}

func newHTTPServer(st *Store, pt *PeerTable, logf func(string, ...any)) *HTTPServer {
	return &HTTPServer{st: st, pt: pt, logf: logf}
}

// start 尝试在指定端口起服务；被占用时自动 +1..+20 退避（与 Android 一致）。
func (h *HTTPServer) start(port int) (int, error) {
	var lastErr error
	for p := port; p <= port+20; p++ {
		ln, err := net.Listen("tcp4", ":"+strconv.Itoa(p))
		if err != nil {
			lastErr = err
			continue
		}
		h.port = p
		h.srv = &http.Server{Handler: http.HandlerFunc(h.handle)}
		go func() {
			if err := h.srv.Serve(ln); err != nil && err != http.ErrServerClosed {
				h.logf("HTTP 服务退出：%v", err)
			}
		}()
		return p, nil
	}
	return 0, lastErr
}

func (h *HTTPServer) close() {
	if h.srv != nil {
		_ = h.srv.Close()
	}
}

func (h *HTTPServer) writeJSON(w http.ResponseWriter, v any, code int) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Access-Control-Allow-Origin", "*")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func (h *HTTPServer) handle(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("x-qtlink-rev", "1")
	w.Header().Set("Access-Control-Allow-Origin", "*")
	w.Header().Set("Access-Control-Allow-Headers", "content-type,x-qtlink-rev")
	w.Header().Set("Access-Control-Allow-Methods", "GET,POST,OPTIONS")
	if r.Method == http.MethodOptions {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	switch r.URL.Path {
	case "/", "/index.html":
		h.page(w)
	case "/api/ping":
		h.writeJSON(w, map[string]any{"ok": true, "rev": 1}, 200)
	case "/api/info":
		h.info(w)
	case "/api/files":
		h.files(w)
	case "/api/download":
		h.download(w, r)
	case "/api/upload", "/api/push":
		h.upload(w, r)
	case "/api/peers":
		h.peers(w)
	default:
		h.writeJSON(w, map[string]any{"ok": false, "error": "not found"}, 404)
	}
}

func (h *HTTPServer) info(w http.ResponseWriter) {
	ips := make([]string, 0, 4)
	for _, a := range localAddrs() {
		ips = append(ips, a.Address)
	}
	h.writeJSON(w, InfoReply{
		ID:       h.st.ID.ID,
		Name:     h.st.ID.Name,
		Port:     h.port,
		Platform: "windows",
		IPs:      ips,
		Version:  appVersion,
		Rev:      1,
		Uptime:   int64(time.Since(bootAt).Seconds()),
		Model:    "Windows",
		MeshIP:   h.st.ID.MeshIP,
	}, 200)
}

func (h *HTTPServer) files(w http.ResponseWriter) {
	list, err := h.st.listFiles()
	if err != nil {
		h.writeJSON(w, map[string]any{"ok": false, "error": err.Error()}, 500)
		return
	}
	type item struct {
		Name     string `json:"name"`
		Size     int64  `json:"size"`
		Modified int64  `json:"modified"`
	}
	out := make([]item, 0, len(list))
	for _, f := range list {
		out = append(out, item{Name: f.Name, Size: f.Size, Modified: f.Modified})
	}
	h.writeJSON(w, map[string]any{"files": out}, 200)
}

func (h *HTTPServer) peers(w http.ResponseWriter) {
	type item struct {
		ID       string `json:"id"`
		Name     string `json:"name"`
		IP       string `json:"ip"`
		Port     int    `json:"port"`
		Mode     string `json:"mode"`
		Platform string `json:"platform"`
		Model    string `json:"model"`
		MeshIP   string `json:"meshIp"`
		Online   bool   `json:"online"`
		RTT      int64  `json:"rtt"`
	}
	list := h.pt.snapshot()
	out := make([]item, 0, len(list))
	for _, p := range list {
		out = append(out, item{
			ID: p.ID, Name: p.Name, IP: p.IP, Port: p.Port, Mode: "lan",
			Platform: p.Platform, Model: p.Model, MeshIP: p.MeshIP,
			Online: p.Online, RTT: p.RTTms,
		})
	}
	h.writeJSON(w, map[string]any{"peers": out}, 200)
}

func (h *HTTPServer) download(w http.ResponseWriter, r *http.Request) {
	name := strings.TrimSpace(r.URL.Query().Get("name"))
	if name == "" {
		h.writeJSON(w, map[string]any{"ok": false, "error": "missing name"}, 400)
		return
	}
	safe := sanitizeName(name)
	path := filepath.Join(h.st.Shared, safe)
	fi, err := os.Stat(path)
	if err != nil || fi.IsDir() {
		h.writeJSON(w, map[string]any{"ok": false, "error": "file not found"}, 404)
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Length", strconv.FormatInt(fi.Size(), 10))
	w.Header().Set("Content-Disposition",
		"attachment; filename*=UTF-8''"+url.PathEscape(safe))
	f, err := os.Open(path)
	if err != nil {
		return
	}
	defer f.Close()
	_, _ = io.Copy(w, f)
}

func (h *HTTPServer) upload(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		h.writeJSON(w, map[string]any{"ok": false, "error": "method not allowed"}, 405)
		return
	}
	name := strings.TrimSpace(r.URL.Query().Get("name"))
	if name == "" {
		h.writeJSON(w, map[string]any{"ok": false, "error": "missing name"}, 400)
		return
	}
	target := h.st.uniquePath(name)
	tmp := target + ".part"
	f, err := os.Create(tmp)
	if err != nil {
		h.writeJSON(w, map[string]any{"ok": false, "error": err.Error()}, 500)
		return
	}
	n, copyErr := io.Copy(f, r.Body)
	closeErr := f.Close()
	if copyErr != nil || closeErr != nil {
		_ = os.Remove(tmp)
		msg := "write failed"
		if copyErr != nil {
			msg = copyErr.Error()
		} else if closeErr != nil {
			msg = closeErr.Error()
		}
		h.writeJSON(w, map[string]any{"ok": false, "error": msg}, 500)
		return
	}
	if err := os.Rename(tmp, target); err != nil {
		_ = os.Remove(tmp)
		h.writeJSON(w, map[string]any{"ok": false, "error": err.Error()}, 500)
		return
	}
	h.logf("收到文件 %s（%d 字节）", filepath.Base(target), n)
	h.writeJSON(w, map[string]any{
		"ok":   true,
		"name": filepath.Base(target),
		"size": n,
	}, 200)
}

// page 提供一个极简状态页，浏览器直接打开 http://ip:port/ 就能看到在线设备。
func (h *HTTPServer) page(w http.ResponseWriter) {
	list := h.pt.snapshot()
	var sb strings.Builder
	sb.WriteString("<!doctype html><html lang=\"zh-CN\"><head><meta charset=\"utf-8\">")
	sb.WriteString("<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">")
	sb.WriteString("<title>綦桐组网 · Windows</title><style>")
	sb.WriteString("body{background:#0F172A;color:#E2E8F0;font-family:system-ui,sans-serif;margin:0;padding:24px}")
	sb.WriteString("h1{font-size:19px;color:#06B6D4;margin:0 0 4px}")
	sb.WriteString(".sub{font-size:12px;color:#94A3B8;margin-bottom:18px}")
	sb.WriteString(".card{background:#1E293B;border:1px solid #334155;border-radius:12px;padding:14px;margin-bottom:10px}")
	sb.WriteString(".n{font-size:15px;font-weight:600}.m{font-size:12px;color:#94A3B8;font-family:monospace}")
	sb.WriteString("</style></head><body>")
	sb.WriteString("<h1>綦桐设备端到端组网</h1>")
	sb.WriteString(fmt.Sprintf("<div class=\"sub\">%s · windows · v%s · 端口 %d</div>",
		htmlEscape(h.st.ID.Name), appVersion, h.port))
	sb.WriteString(fmt.Sprintf("<div class=\"card\"><div class=\"n\">本机</div><div class=\"m\">%s · %s</div></div>",
		htmlEscape(h.st.ID.MeshIP), htmlEscape(h.st.ID.ID)))
	sb.WriteString("<div class=\"card\"><div class=\"n\">在线设备 ")
	sb.WriteString(strconv.Itoa(h.pt.onlineCount()))
	sb.WriteString(" 台</div>")
	for _, p := range list {
		state := "离线"
		if p.Online {
			state = "在线"
		}
		sb.WriteString(fmt.Sprintf("<div class=\"m\">%s · %s:%d · %s · %s</div>",
			htmlEscape(p.Name), htmlEscape(p.IP), p.Port, htmlEscape(p.MeshIP), state))
	}
	sb.WriteString("</div></body></html>")
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	_, _ = io.WriteString(w, sb.String())
}

func htmlEscape(s string) string {
	// 注意：这里刻意用 \x26 代替 &，避免源码经过某些会解析 HTML 实体的
	// 管道时把 " 之类误当成实体而破坏字符串字面量。
	r := strings.NewReplacer(
		"\x26", "\x26amp;",
		"<", "\x26lt;",
		">", "\x26gt;",
		"\"", "\x26quot;",
	)
	return r.Replace(s)
}

// probeInfo 用 GET /api/info 探活单个 IP（AP 隔离时的兜底发现手段）。
func probeInfo(ip string, fallbackPort int) (InfoReply, bool) {
	cli := &http.Client{Timeout: 600 * time.Millisecond}
	// fallbackPort 是「我自己的端口」，对端端口可能不同，这里试常见区间。
	ports := []int{}
	if fallbackPort > 0 {
		ports = append(ports, fallbackPort)
	}
	for p := 8089; p <= 8109 && len(ports) < 6; p++ {
		dup := false
		for _, e := range ports {
			if e == p {
				dup = true
				break
			}
		}
		if !dup {
			ports = append(ports, p)
		}
	}
	for _, p := range ports {
		resp, err := cli.Get(fmt.Sprintf("http://%s:%d/api/info", ip, p))
		if err != nil {
			continue
		}
		var info InfoReply
		decErr := json.NewDecoder(io.LimitReader(resp.Body, 64*1024)).Decode(&info)
		resp.Body.Close()
		if decErr == nil && info.ID != "" && info.Rev == 1 {
			return info, true
		}
	}
	return InfoReply{}, false
}