//go:build windows

package main

import (
	"syscall"
)

// Windows 的常量不在 syscall 里统一导出，这里写死数值：
// SOL_SOCKET=0xffff，SO_BROADCAST=0x20，SO_REUSEADDR=0x4。
const (
	solSocket   = 0xffff
	soBroadcast = 0x0020
	soReuseAddr = 0x0004
)

// enableBroadcast 让 socket 能往 255.255.255.255 发包，并允许端口复用。
// Windows 默认禁止广播，不开会静默失败（WriteTo 返回 nil 但包根本没出去）。
func enableBroadcast(fd uintptr) error {
	h := syscall.Handle(fd)
	if err := syscall.SetsockoptInt(h, solSocket, soBroadcast, 1); err != nil {
		return err
	}
	_ = syscall.SetsockoptInt(h, solSocket, soReuseAddr, 1)
	return nil
}
