package main

// 传输引擎：断点续传 + 自动重试 + 进度显示。
//
// 设计要点：
// - 上传前先问 /api/upload-status 拿到「对方已收到多少字节」，从那里续传；
//   对端若已 finalized（文件已完整存在），直接跳过，不浪费带宽。
// - 每次失败按 1s/2s/4s 退避重试，最多 3 次；每次重试都重新查 status，
//   因为上一轮的字节可能已部分落地。
// - 下载用 `Range: bytes=<起>-`，先写 .part，完整后改名，中断可续。

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const (
	transferBufSize = 256 * 1024
	maxRetry        = 3
	httpTimeout     = 30 * time.Minute
)

// progressFn 进度回调：已传 / 总量。
type progressFn func(done, total int64)

// newClient 统一的 HTTP 客户端（长超时，适配大文件）。
func newClient() *http.Client {
	return &http.Client{Timeout: httpTimeout}
}

// decodeJSON 把响应体解成结构体，读侧限 64KB 防止恶意大包。
func decodeJSON(r io.Reader, v any) error {
	return json.NewDecoder(io.LimitReader(r, 64*1024)).Decode(v)
}

// uploadStatusOf 查询对端已收到的字节数。
func uploadStatusOf(p Peer, name string) (part int64, finalized bool, ok bool) {
	u := fmt.Sprintf("http://%s:%d/api/upload-status?name=%s",
		p.IP, p.Port, url.QueryEscape(name))
	resp, err := newClient().Get(u)
	if err != nil {
		return 0, false, false
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return 0, false, false
	}
	var m struct {
		Exists    bool  `json:"exists"`
		Size      int64 `json:"size"`
		Finalized bool  `json:"finalized"`
	}
	if err := decodeJSON(resp.Body, &m); err != nil {
		return 0, false, false
	}
	return m.Size, m.Finalized, true
}

// sendFile 把本地文件推给对端，带续传与重试。返回最终发送字节数。
func sendFile(p Peer, path string, showProgress bool) (int64, error) {
	fi, err := os.Stat(path)
	if err != nil {
		return 0, err
	}
	if fi.IsDir() {
		return 0, fmt.Errorf("是目录，不能直接发送：%s", path)
	}
	name := filepath.Base(path)
	total := fi.Size()
	const maxRounds = 1 + maxRetry

	var lastErr error
	for round := 0; round < maxRounds; round++ {
		if round > 0 {
			backoff := time.Duration(1<<uint(round-1)) * time.Second
			fmt.Printf("    第 %d 次重试（%s 后）…\n", round, backoff)
			time.Sleep(backoff)
		}

		// 每轮都重新问对端进度，从真实偏移续传。
		offset, finalized, _ := uploadStatusOf(p, name)
		if finalized {
			fmt.Printf("    对端已存在同名完整文件，跳过：%s\n", name)
			return total, nil
		}
		if offset > total {
			// 对端残留比本地大：不可信，从 0 重来。
			offset = 0
		}

		f, err := os.Open(path)
		if err != nil {
			return offset, err
		}
		if offset > 0 {
			if _, err := f.Seek(offset, io.SeekStart); err != nil {
				f.Close()
				return offset, err
			}
			fmt.Printf("    从第 %s 字节续传（剩余 %s）\n",
				sizeLabel(offset), sizeLabel(total-offset))
		}

		target := fmt.Sprintf("http://%s:%d/api/upload?name=%s&offset=%d",
			p.IP, p.Port, url.QueryEscape(name), offset)
		// 桌面端同样支持限速：套一层令牌桶 Reader，语义与手机端一致。
		var sendBody io.Reader = f
		if bps := currentThrottleBps(); bps > 0 {
			sendBody = newThrottleReader(f, bps)
		}
		req, err := http.NewRequest(http.MethodPost, target, sendBody)
		if err != nil {
			f.Close()
			return offset, err
		}
		req.ContentLength = total - offset
		req.Header.Set("Content-Type", "application/octet-stream")
		// 告知总字节数：对端据此判断「是否收满」，未满则保留 .part 等我们续传。
		req.Header.Set("x-qtlink-total", strconv.FormatInt(total, 10))

		resp, err := newClient().Do(req)
		f.Close()
		if err != nil {
			lastErr = err
			continue
		}
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 8192))
		resp.Body.Close()
		if resp.StatusCode != 200 {
			lastErr = fmt.Errorf("对方返回 %d：%s", resp.StatusCode, strings.TrimSpace(string(body)))
			continue
		}
		// 对端回复 partial:true 说明只收了一部分（连接被掐断等），继续续传而不是当成功。
		var ack struct {
			Partial bool  `json:"partial"`
			Size    int64 `json:"size"`
		}
		_ = json.Unmarshal(body, &ack)
		if ack.Partial {
			lastErr = fmt.Errorf("对端只收到 %s / %s，继续续传", sizeLabel(ack.Size), sizeLabel(total))
			fmt.Printf("    %v\n", lastErr)
			continue
		}
		if showProgress {
			fmt.Printf("    进度 100%%（%s）\n", sizeLabel(total))
		}
		return total, nil
	}
	return 0, fmt.Errorf("重试 %d 次仍失败：%v", maxRetry, lastErr)
}

// fetchFile 从对端下载文件到本地共享目录，带 Range 续传与重试。
func fetchFile(p Peer, name string, showProgress bool) (string, int64, error) {
	safe := sanitizeName(name)
	out := filepath.Join(store.Shared, safe)
	part := out + ".part"

	var lastErr error
	const maxRounds = 1 + maxRetry
	for round := 0; round < maxRounds; round++ {
		if round > 0 {
			backoff := time.Duration(1<<uint(round-1)) * time.Second
			fmt.Printf("    第 %d 次重试（%s 后）…\n", round, backoff)
			time.Sleep(backoff)
		}

		var have int64
		if st, err := os.Stat(part); err == nil {
			have = st.Size()
		}
		flags := os.O_CREATE | os.O_WRONLY
		if have > 0 {
			flags |= os.O_APPEND
			fmt.Printf("    从第 %s 字节续传\n", sizeLabel(have))
		} else {
			flags |= os.O_TRUNC
		}

		target := fmt.Sprintf("http://%s:%d/api/download?name=%s",
			p.IP, p.Port, url.QueryEscape(name))
		req, err := http.NewRequest(http.MethodGet, target, nil)
		if err != nil {
			return out, 0, err
		}
		if have > 0 {
			req.Header.Set("Range", fmt.Sprintf("bytes=%d-", have))
		}
		resp, err := newClient().Do(req)
		if err != nil {
			lastErr = err
			continue
		}
		if resp.StatusCode != 200 && resp.StatusCode != 206 {
			body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
			resp.Body.Close()
			lastErr = fmt.Errorf("对方返回 %d：%s", resp.StatusCode, strings.TrimSpace(string(body)))
			continue
		}
		// 服务端忽略了 Range（返回 200 全量）：必须从头写，不能追加。
		if resp.StatusCode == 200 && have > 0 {
			have = 0
			flags = os.O_CREATE | os.O_WRONLY | os.O_TRUNC
		}

		f, err := os.OpenFile(part, flags, 0o644)
		if err != nil {
			resp.Body.Close()
			return out, 0, err
		}
		var dlReader io.Reader = resp.Body
		if bps := currentThrottleBps(); bps > 0 {
			dlReader = newThrottleReader(resp.Body, bps)
		}
		n, copyErr := copyWithProgress(f, dlReader, have, showProgress)
		resp.Body.Close()
		closeErr := f.Close()
		if copyErr != nil || closeErr != nil {
			lastErr = copyErr
			if lastErr == nil {
				lastErr = closeErr
			}
			continue
		}
		if err := os.Rename(part, out); err != nil {
			return out, n, err
		}
		return out, n, nil
	}
	return out, 0, fmt.Errorf("重试 %d 次仍失败：%v", maxRetry, lastErr)
}

// copyWithProgress 边拷贝边按 10% 粒度打印进度，避免刷屏。
func copyWithProgress(dst io.Writer, src io.Reader, base int64, show bool) (int64, error) {
	buf := make([]byte, transferBufSize)
	written := base
	var nextMark int64 = -1
	for {
		n, err := src.Read(buf)
		if n > 0 {
			if _, wErr := dst.Write(buf[:n]); wErr != nil {
				return written, wErr
			}
			written += int64(n)
			if show && written >= nextMark {
				fmt.Printf("    已接收 %s\n", sizeLabel(written))
				nextMark = written + 4*1024*1024
			}
		}
		if err != nil {
			if err == io.EOF {
				return written, nil
			}
			return written, err
		}
	}
}
