//go:build windows

package main

import "os/exec"

// openExplorer 在资源管理器里打开共享目录（Windows 专属）。
func openExplorer(path string) {
	_ = exec.Command("explorer", path).Start()
}