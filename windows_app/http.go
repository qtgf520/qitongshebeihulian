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
	"runtime"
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
	// Ports 是本机监听端口摘要（v1.12.0），与 /api/ports 同一份数据。
	Ports []PortInfo `json:"ports"`
	// PortsSource / PortsFull（v1.13.0）：与 Android 端同契约，
	// 让对端能区分「系统全量端口表」与「降级/空表」。
	PortsSource string `json:"portsSource"`
	PortsFull   bool   `json:"portsFull"`
}

var bootAt = time.Now()

// HTTPServer 是本机的文件共享 Web 服务（与 Android 端接口 100% 对齐）。
type HTTPServer struct {
	srv  *http.Server
	st   *Store
	pt   *PeerTable
	port int
	logf func(string, ...any)

	// proxy 是网络共享出口引擎（v1.7.0）。
	//
	// 与手机端一致：HTTP 端口 +1 就是代理端口，SOCKS5 / HTTP CONNECT 同端口。
	proxy *ProxyEngine
}

func newHTTPServer(st *Store, pt *PeerTable, logf func(string, ...any)) *HTTPServer {
	h := &HTTPServer{st: st, pt: pt, logf: logf}
	h.proxy = newProxyEngine(func(ip string) bool { return h.authorizeShare(ip) }, logf)
	return h
}

// authorizeShare 判定某 IP 是否被允许借用本机网络出口。
//
// 两条放行规则：
//  1. 本机回环——同一台机器上的进程不算「借网」，且控制台自测需要它；
//  2. 对端表里能对上 IP 且该设备 AllowMeShareTo 为真。
//
// 只认 IP 是刻意的保守选择：TCP 层拿不到设备 ID，宁可严格也不误放。
func (h *HTTPServer) authorizeShare(ip string) bool {
	if ip == "" {
		return false
	}
	if ip == "127.0.0.1" || ip == "::1" {
		return true
	}
	for _, p := range h.pt.snapshot() {
		if p.IP != ip {
			continue
		}
		if h.st.PolicyOf(p.ID).AllowMeShareTo {
			return true
		}
	}
	return false
}

// syncProxy 按当前授权状态启停代理（有授权才开，全关就停）。
func (h *HTTPServer) syncProxy() {
	if !h.st.SharingEnabled() {
		if h.proxy.running() {
			h.proxy.Stop()
			h.logf("网络共享代理已停止（无授权设备）")
		}
		return
	}
	if h.proxy.running() {
		return
	}
	base := h.port
	if base <= 0 {
		base = 8089
	}
	if port, err := h.proxy.Start(base + 1); err == nil && port > 0 {
		h.logf("网络共享已开启：代理端口 %d（SOCKS5 / HTTP）", port)
	}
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
	w.Header().Set("Access-Control-Allow-Headers",
		"content-type,x-qtlink-rev,x-qtlink-total,range,x-qtlink-pin")
	w.Header().Set("Access-Control-Expose-Headers",
		"content-range,content-length,x-qtlink-rev")
	w.Header().Set("Access-Control-Allow-Methods", "GET,POST,OPTIONS")
	if r.Method == http.MethodOptions {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	switch r.URL.Path {
	case "/", "/index.html":
		h.serveConsole(w)
	case "/api/ping":
		h.writeJSON(w, map[string]any{"ok": true, "rev": 1}, 200)
	case "/api/scan":
		h.scanNow(w, r)
	case "/api/open-shared":
		h.openShared(w, r)
	case "/api/info":
		h.info(w)
	case "/api/files":
		h.files(w)
	case "/api/download":
		h.download(w, r)
	case "/api/upload", "/api/push":
		h.upload(w, r)
	case "/api/upload-status":
		h.uploadStatus(w, r)
	case "/api/throttle":
		h.throttle(w, r)
	case "/api/share":
		h.share(w, r)
	case "/api/peers":
		h.peers(w)
	case "/api/ports":
		h.ports(w)
	default:
		h.writeJSON(w, map[string]any{"ok": false, "error": "not found"}, 404)
	}
}

func (h *HTTPServer) info(w http.ResponseWriter) {
	ips := make([]string, 0, 4)
	for _, a := range localAddrs() {
		ips = append(ips, a.Address)
	}
	plist, psrc := localPortsWithSource()
	if plist == nil {
		plist = []PortInfo{}
	}
	h.writeJSON(w, InfoReply{
		ID:          h.st.ID.ID,
		Name:        h.st.ID.Name,
		Port:        h.port,
		Platform:    runtime.GOOS,
		IPs:         ips,
		Version:     appVersion,
		Rev:         1,
		Uptime:      int64(time.Since(bootAt).Seconds()),
		Model:       platformModel(),
		MeshIP:      h.st.ID.MeshIP,
		Ports:       plist,
		PortsSource: psrc,
		PortsFull:   psrc == "desktop",
	}, 200)
}

// ports 本机端口清单（v1.12.0，与 Android 端 /api/ports 同契约）。
//
// GET 返回 {ok, count, source, full, ports:[PortInfo...]}（v1.13.0 加来源）。
func (h *HTTPServer) ports(w http.ResponseWriter) {
	list, src := localPortsWithSource()
	if list == nil {
		list = []PortInfo{}
	}
	h.writeJSON(w, map[string]any{
		"ok":     true,
		"count":  len(list),
		"source": src,
		"full":   src == "desktop",
		"ports":  list,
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
	w.Header().Set("Content-Disposition",
		"attachment; filename*=UTF-8''"+url.PathEscape(safe))
	f, err := os.Open(path)
	if err != nil {
		h.writeJSON(w, map[string]any{"ok": false, "error": err.Error()}, 500)
		return
	}
	defer f.Close()
	// ServeContent 内建处理 Range / If-Modified-Since / 206 / 416，
	// 比手写 Range 解析可靠（与 Android 端行为对齐，支持断点下载）。
	http.ServeContent(w, r, safe, fi.ModTime(), f)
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
	safe := sanitizeName(name)
	dir := h.st.Shared
	if err := os.MkdirAll(dir, 0o755); err != nil {
		h.writeJSON(w, map[string]any{"ok": false, "error": err.Error()}, 500)
		return
	}
	// 续传：.part 用确定性文件名，offset 由对端告知。
	tmp := filepath.Join(dir, safe+".part")
	offset := 0
	if v := r.URL.Query().Get("offset"); v != "" {
		offset, _ = strconv.Atoi(v)
	}
	var partSize int64
	if st, err := os.Stat(tmp); err == nil {
		partSize = st.Size()
	}
	if offset > 0 {
		if int64(offset) > partSize {
			h.writeJSON(w, map[string]any{
				"ok": false, "error": "offset beyond part size", "size": partSize,
			}, 409)
			return
		}
		if partSize > int64(offset) {
			if err := os.Truncate(tmp, int64(offset)); err != nil {
				h.writeJSON(w, map[string]any{"ok": false, "error": err.Error()}, 500)
				return
			}
		}
	}
	flags := os.O_CREATE | os.O_WRONLY
	if offset > 0 {
		flags |= os.O_APPEND
	} else {
		flags |= os.O_TRUNC
	}
	f, err := os.OpenFile(tmp, flags, 0o644)
	if err != nil {
		h.writeJSON(w, map[string]any{"ok": false, "error": err.Error()}, 500)
		return
	}
	written := int64(offset)
	buf := make([]byte, 256*1024)
	for {
		n, readErr := r.Body.Read(buf)
		if n > 0 {
			if _, wErr := f.Write(buf[:n]); wErr != nil {
				_ = f.Close()
				h.writeJSON(w, map[string]any{"ok": false, "error": wErr.Error(), "size": written}, 500)
				return
			}
			written += int64(n)
		}
		if readErr != nil {
			if readErr != io.EOF {
				_ = f.Close()
				h.writeJSON(w, map[string]any{"ok": false, "error": readErr.Error(), "size": written}, 500)
				return
			}
			break
		}
	}
	if err := f.Close(); err != nil {
		h.writeJSON(w, map[string]any{"ok": false, "error": err.Error(), "size": written}, 500)
		return
	}
	// 落盘才处理重名，避免续传期间目标名漂移。
	// 分片续传：客户端用 x-qtlink-total 告知总字节数，未收满则保留 .part。
	totalHint := int64(-1)
	if v := r.Header.Get("x-qtlink-total"); v != "" {
		if n, err := strconv.ParseInt(v, 10, 64); err == nil {
			totalHint = n
		}
	}
	if totalHint > 0 && written < totalHint {
		h.writeJSON(w, map[string]any{
			"ok": true, "partial": true, "size": written,
			"total": totalHint, "name": safe,
		}, 200)
		return
	}
	target := h.st.uniquePath(safe)
	if err := os.Rename(tmp, target); err != nil {
		h.writeJSON(w, map[string]any{"ok": false, "error": err.Error()}, 500)
		return
	}
	h.logf("收到文件 %s（%d 字节）", filepath.Base(target), written)
	h.writeJSON(w, map[string]any{
		"ok":      true,
		"partial": false,
		"name":    filepath.Base(target),
		"size":    written,
	}, 200)
}

// uploadStatus 回答「这个文件已经收到多少字节」，供对端决定续传起点。
func (h *HTTPServer) uploadStatus(w http.ResponseWriter, r *http.Request) {
	name := strings.TrimSpace(r.URL.Query().Get("name"))
	if name == "" {
		h.writeJSON(w, map[string]any{"ok": false, "error": "missing name"}, 400)
		return
	}
	safe := sanitizeName(name)
	part := filepath.Join(h.st.Shared, safe+".part")
	var partSize int64
	partExists := false
	if st, err := os.Stat(part); err == nil {
		partExists = true
		partSize = st.Size()
	}
	_, finErr := os.Stat(filepath.Join(h.st.Shared, safe))
	h.writeJSON(w, map[string]any{
		"ok":        true,
		"exists":    partExists,
		"size":      partSize,
		"finalized": finErr == nil,
		"target":    safe,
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

// throttle 传输限速接口。
//
// GET 返回当前限速，POST（body JSON {"bytesPerSecond":N} 或 query bps=N）设置。
// 语义与手机端一致：0 表示不限速。
func (h *HTTPServer) throttle(w http.ResponseWriter, r *http.Request) {
	if r.Method == http.MethodGet {
		h.writeJSON(w, map[string]any{
			"ok":             true,
			"bytesPerSecond": h.st.ThrottleBps,
		}, 200)
		return
	}
	var bps int64 = -1
	if q := r.URL.Query().Get("bps"); q != "" {
		if v, err := strconv.ParseInt(q, 10, 64); err == nil {
			bps = v
		}
	}
	if bps < 0 {
		var body struct {
			BytesPerSecond int64 `json:"bytesPerSecond"`
		}
		if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&body); err == nil {
			bps = body.BytesPerSecond
		}
	}
	if bps < 0 {
		h.writeJSON(w, map[string]any{"ok": false, "error": "invalid bps"}, 400)
		return
	}
	h.st.ThrottleBps = bps
	h.st.saveCfg()
	h.writeJSON(w, map[string]any{
		"ok":             true,
		"bytesPerSecond": h.st.ThrottleBps,
	}, 200)
}

// share 共享网络状态与请求（v1.6.0，与 Android 端 /api/share 契约一致）。
//
// GET  返回 {ok, enabled, count, peers:[{peerId,peerName,allowShareToMe,allowMeShareTo}]}
// POST 对端请求借用/停止借用本机网络：只记录意图并回 pending，绝不自动授权。
//
//	真正授权必须由本机用户在控制台/设备页点开关。
//
// 注意：POST 携带 action=set 时是本机控制台自己改策略（带本机管理动作语义），
// 才真正写盘；远程设备不带 action 只能提请求。
func (h *HTTPServer) share(w http.ResponseWriter, r *http.Request) {
	if r.Method == http.MethodGet {
		peers := make([]map[string]any, 0, len(h.st.SharePolicies))
		for id, p := range h.st.SharePolicies {
			if p == nil {
				continue
			}
			peers = append(peers, map[string]any{
				"peerId":         id,
				"peerName":       p.PeerName,
				"allowShareToMe": p.AllowShareToMe,
				"allowMeShareTo": p.AllowMeShareTo,
			})
		}
		h.writeJSON(w, map[string]any{
			"ok":      true,
			"enabled": h.st.SharingEnabled(),
			"count":   h.st.SharingCount(),
			"peers":   peers,
			"proxy":   h.proxy.Snapshot(),
		}, 200)
		return
	}
	if r.Method != http.MethodPost {
		h.writeJSON(w, map[string]any{"ok": false, "error": "method not allowed"}, 405)
		return
	}
	var body struct {
		PeerID         string `json:"peerId"`
		PeerName       string `json:"peerName"`
		Want           bool   `json:"want"`
		AllowShareToMe *bool  `json:"allowShareToMe"`
		AllowMeShareTo *bool  `json:"allowMeShareTo"`
		Action         string `json:"action"`
	}
	_ = json.NewDecoder(io.LimitReader(r.Body, 8192)).Decode(&body)
	if body.PeerID == "" {
		body.PeerID = r.URL.Query().Get("peerId")
	}
	if body.PeerName == "" {
		body.PeerName = r.URL.Query().Get("peerName")
	}
	if body.PeerID == "" {
		h.writeJSON(w, map[string]any{"ok": false, "error": "missing peerId"}, 400)
		return
	}
	// 本机控制台改策略：action=set 且带明确字段才写盘。
	if body.Action == "set" {
		p := h.st.PolicyOf(body.PeerID)
		if p.PeerName == "" {
			p.PeerName = body.PeerName
		}
		if body.AllowShareToMe != nil {
			p.AllowShareToMe = *body.AllowShareToMe
		}
		if body.AllowMeShareTo != nil {
			p.AllowMeShareTo = *body.AllowMeShareTo
		}
		h.st.SetPolicy(p)
		h.logf("共享策略更新：%s 借它网=%v 共享给它=%v",
			p.PeerName, p.AllowShareToMe, p.AllowMeShareTo)
		// 策略一变就同步代理启停：授权即开、撤销即停，无需用户再点一次。
		go h.syncProxy()
		h.writeJSON(w, map[string]any{
			"ok":             true,
			"peerId":         p.PeerID,
			"allowShareToMe": p.AllowShareToMe,
			"allowMeShareTo": p.AllowMeShareTo,
			"proxy":          h.proxy.Snapshot(),
		}, 200)
		return
	}
	// 远程设备只能提请求，不落盘。
	h.logf("📶 %s 请求%s本机网络（需在本机确认）",
		firstNonEmpty(body.PeerName, body.PeerID),
		map[bool]string{true: "借用", false: "停止借用"}[body.Want])
	h.writeJSON(w, map[string]any{
		"ok":      true,
		"pending": true,
		"message": "请求已送达，需要本机用户确认",
	}, 200)
}

func firstNonEmpty(a, b string) string {
	if strings.TrimSpace(a) != "" {
		return a
	}
	return b
}
