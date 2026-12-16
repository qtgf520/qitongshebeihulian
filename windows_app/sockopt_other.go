//go:build !windows

package main

import "syscall"

// 非 Windows 平台（开发机冒烟测试用）走标准 syscall 常量。
func enableBroadcast(fd uintptr) error {
	if err := syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_BROADCAST, 1); err != nil {
		return err
	}
	_ = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_REUSEADDR, 1)
	return nil
}
