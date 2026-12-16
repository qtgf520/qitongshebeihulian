package main

import (
	"io"
	"time"
)

// throttleReader 给任意 io.Reader 套一层令牌桶限速。
//
// 为什么需要：桌面端往手机推大文件时，如果不限速，会把整条 WiFi 的
// 上行吃满，同网段其他设备（包括正在拉文件的手机本身）都会明显卡顿。
// 桌面端与手机端必须用同一套语义，否则用户在两端看到的效果不一致。
//
// 设计取舍：
// - 桶容量取「速率 × 0.25 秒」，够吸收小突发，又不会让限速形同虚设；
// - 用 sleep 精确等待而非 time.Ticker，空闲时零开销；
// - bps<=0 时直接返回原 Reader，零包装开销。
type throttleReader struct {
	src      io.Reader
	bps      int64
	capacity float64
	tokens   float64
	last     time.Time
}

func newThrottleReader(src io.Reader, bps int64) io.Reader {
	if bps <= 0 {
		return src
	}
	cap := float64(bps) * 0.25
	if cap < 1 {
		cap = 1
	}
	return &throttleReader{
		src:      src,
		bps:      bps,
		capacity: cap,
		tokens:   cap,
		last:     time.Now(),
	}
}

func (t *throttleReader) Read(p []byte) (int, error) {
	// 单次读取量不得超过桶容量，否则永远凑不够令牌。
	if int64(len(p)) > int64(t.capacity) {
		p = p[:int64(t.capacity)]
	}
	// 等到令牌足够再真正读取，保证稳态速率不超过 bps。
	for {
		t.refill()
		if t.tokens >= float64(len(p)) {
			t.tokens -= float64(len(p))
			break
		}
		need := float64(len(p)) - t.tokens
		wait := time.Duration(need / float64(t.bps) * float64(time.Second))
		if wait < time.Millisecond {
			wait = time.Millisecond
		}
		if wait > 500*time.Millisecond {
			wait = 500 * time.Millisecond
		}
		time.Sleep(wait)
	}
	return t.src.Read(p)
}

func (t *throttleReader) refill() {
	now := time.Now()
	elapsed := now.Sub(t.last).Seconds()
	if elapsed <= 0 {
		return
	}
	t.last = now
	t.tokens += float64(t.bps) * elapsed
	if t.tokens > t.capacity {
		t.tokens = t.capacity
	}
}
