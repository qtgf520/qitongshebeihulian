//go:build windows

package main

import "os/exec"

// openExplorer 在资源管理器里打开共享目录（Windows 专属）。
func openExplorer(path string) {
	_ = exec.Command("explorer", path).Start()
}

// openURL 用系统默认浏览器打开链接（Windows 专属）。
func openURL(url string) {
	_ = exec.Command("rundll32", "url.dll,FileProtocolHandler", url).Start()
}
