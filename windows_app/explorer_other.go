//go:build !windows

package main

import "os/exec"

// openExplorer 非 Windows 平台的等价实现（开发机冒烟测试用）。
func openExplorer(path string) {
	_ = exec.Command("xdg-open", path).Start()
}

// openURL 非 Windows 平台的等价实现（开发机冒烟测试用）。
func openURL(url string) {
	_ = exec.Command("xdg-open", url).Start()
}
