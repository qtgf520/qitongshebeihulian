package main

// Web 控制台静态资源：用 go:embed 打进单 exe，无需额外文件，双击即可用。
//
// 访问方式：程序启动后浏览器打开 http://127.0.0.1:<端口>/
// 特点：拖拽传文件、看在线设备、看共享目录、一键打开共享目录。

import (
	_ "embed"
	"net/http"
)

//go:embed ui/index.html
var consoleHTML []byte

// serveConsole 输出控制台页面。
func (h *HTTPServer) serveConsole(w http.ResponseWriter) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(consoleHTML)
}

// scanNow 手动触发一次发现（控制台「重新查找」按钮）。
func (h *HTTPServer) scanNow(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		h.writeJSON(w, map[string]any{"ok": false, "error": "method not allowed"}, 405)
		return
	}
	if disco != nil {
		disco.beaconNow(3)
		// scanSubnet 内部已把结果 upsert 进 PeerTable，这里不需要回调。
		go disco.scanSubnet(true, nil)
	}
	h.writeJSON(w, map[string]any{"ok": true}, 200)
}

// openShared 在资源管理器里打开共享目录。
func (h *HTTPServer) openShared(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		h.writeJSON(w, map[string]any{"ok": false, "error": "method not allowed"}, 405)
		return
	}
	openExplorer(h.st.Shared)
	h.writeJSON(w, map[string]any{"ok": true, "path": h.st.Shared}, 200)
}
