package main

import (
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"time"
)

// Identity 是本机在对端眼里的身份，与 Android 端字段一一对应。
type Identity struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	HTTP    int    `json:"httpPort"`
	Disc    int    `json:"discoveryPort"`
	MeshIP  string `json:"meshIp"`
	Model   string `json:"model"`
	Version string `json:"version"`
}

// NetAddr 是网卡地址（与 Android 端 NetAddr 同构）。
type NetAddr struct {
	Iface   string
	Address string
	Prefix  int
}

// Store 负责身份持久化与共享目录文件操作。
type Store struct {
	Root   string
	Shared string
	ID     Identity

	// ThrottleBps 传输限速（字节/秒），0 表示不限速。
	//
	// 与手机端 advanced.json 的 throttleBps 同一语义，方便用户两端看到一致的数值。
	ThrottleBps int64 `json:"throttleBps"`

	// SharePolicies 每台设备独立的网络共享策略（v1.6.0）。
	//
	// 与手机端 advanced.json 的 sharePolicies 同构：
	// key 是对端设备 ID，value 是双向授权。
	SharePolicies map[string]*SharePolicy `json:"sharePolicies"`
}

// SharePolicy 单台设备的网络共享授权（双向）。
//
// AllowShareToMe：允许对端把网络共享给我（我走它的出口）。
// AllowMeShareTo：允许对端使用我的网络出口（它走我的网络）。
// 两个方向独立授权，因为「借网」和「给网」是两种完全不同的信任。
type SharePolicy struct {
	PeerID         string `json:"peerId"`
	PeerName       string `json:"peerName"`
	AllowShareToMe bool   `json:"allowShareToMe"`
	AllowMeShareTo bool   `json:"allowMeShareTo"`
}

// AnyEnabled 是否至少一个方向开启。
func (p *SharePolicy) AnyEnabled() bool {
	if p == nil {
		return false
	}
	return p.AllowShareToMe || p.AllowMeShareTo
}

const appVersion = "1.10.0"

// sanitizeName 与 Android 端 LocalStore.sanitizeName 保持同一套规则，
// 保证两端对「非法文件名」的处理完全一致，不会出现一端能存另一端拒收。
func sanitizeName(raw string) string {
	name := strings.ReplaceAll(raw, "\\", "/")
	if i := strings.LastIndex(name, "/"); i >= 0 {
		name = name[i+1:]
	}
	var b strings.Builder
	for _, r := range name {
		switch {
		case r < 0x20, r == '<', r == '>', r == ':', r == '"', r == '|', r == '?', r == '*':
			b.WriteRune('_')
		default:
			b.WriteRune(r)
		}
	}
	name = strings.TrimSpace(b.String())
	if name == "" || name == "." || name == ".." {
		name = "unnamed"
	}
	if len(name) > 180 {
		if dot := strings.LastIndex(name, "."); dot > 0 {
			name = name[:172] + name[dot:]
		} else {
			name = name[:180]
		}
	}
	return name
}

// meshIPFor 用与 Android 端完全相同的 FNV-1a 算法，保证同一个 id
// 在两端算出的虚拟 IP 一致（否则对端显示的地址会对不上）。
func meshIPFor(id string) string {
	var h uint32 = 0x811C9DC5
	for _, c := range []byte(id) {
		h ^= uint32(c)
		h *= 0x01000193
	}
	return "10.66.0." + itoa(2+int(h%253))
}

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	var buf [8]byte
	i := len(buf)
	for n > 0 {
		i--
		buf[i] = byte('0' + n%10)
		n /= 10
	}
	return string(buf[i:])
}

func openStore() (*Store, error) {
	base := os.Getenv("APPDATA")
	if base == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			base = "."
		} else {
			base = home
		}
	}
	root := filepath.Join(base, "qtlink")
	// 便携模式：设置 QTLINK_HOME 即可把配置与共享目录放到指定位置（U 盘/绿色版）。
	if env := strings.TrimSpace(os.Getenv("QTLINK_HOME")); env != "" {
		root = env
	}
	shared := filepath.Join(root, "shared")
	if err := os.MkdirAll(shared, 0o755); err != nil {
		return nil, err
	}
	s := &Store{Root: root, Shared: shared}
	s.load()
	return s, nil
}

func (s *Store) identPath() string { return filepath.Join(s.Root, "identity.json") }

// cfgPath 限速等运行配置的落盘位置（与手机端 advanced.json 对应）。
func (s *Store) cfgPath() string { return filepath.Join(s.Root, "advanced.json") }

// cfgFile 是 advanced.json 的落盘结构（与手机端同文件名、同键名）。
//
// SharePolicies 用 omitempty，读不到就不覆盖内存里的授权，避免旧配置把授权抹掉。
type cfgFile struct {
	ThrottleBps   int64                   `json:"throttleBps"`
	SharePolicies map[string]*SharePolicy `json:"sharePolicies,omitempty"`
}

// loadCfg 读取限速/共享策略配置；文件缺失/损坏时保持默认（不限速、无授权）。
func (s *Store) loadCfg() {
	raw, err := os.ReadFile(s.cfgPath())
	if err != nil {
		return
	}
	var v cfgFile
	if json.Unmarshal(raw, &v) != nil {
		return
	}
	if v.ThrottleBps >= 0 {
		s.ThrottleBps = v.ThrottleBps
	}
	if len(v.SharePolicies) > 0 {
		clean := make(map[string]*SharePolicy, len(v.SharePolicies))
		for k, p := range v.SharePolicies {
			if p == nil {
				continue
			}
			if p.PeerID == "" {
				p.PeerID = k
			}
			clean[k] = p
		}
		s.SharePolicies = clean
	}
}

// saveCfg 写配置（先写 .part 再改名，避免半截文件）。
func (s *Store) saveCfg() {
	raw, err := json.MarshalIndent(cfgFile{
		ThrottleBps:   s.ThrottleBps,
		SharePolicies: s.SharePolicies,
	}, "", "  ")
	if err != nil {
		return
	}
	tmp := s.cfgPath() + ".part"
	if os.WriteFile(tmp, raw, 0o644) == nil {
		_ = os.Rename(tmp, s.cfgPath())
	}
}

// currentThrottleBps 供传输层读取当前限速值。
func currentThrottleBps() int64 {
	if store == nil {
		return 0
	}
	return store.ThrottleBps
}

// PolicyOf 取某台设备的共享策略；无记录时返回临时空策略（不落盘）。
func (s *Store) PolicyOf(peerID string) *SharePolicy {
	if s.SharePolicies != nil {
		if p, ok := s.SharePolicies[peerID]; ok && p != nil {
			return p
		}
	}
	return &SharePolicy{PeerID: peerID}
}

// SetPolicy 写入一台设备的共享策略并落盘。
func (s *Store) SetPolicy(p *SharePolicy) {
	if p == nil || p.PeerID == "" {
		return
	}
	if s.SharePolicies == nil {
		s.SharePolicies = make(map[string]*SharePolicy)
	}
	s.SharePolicies[p.PeerID] = p
	s.saveCfg()
}

// SharingEnabled 本机是否正在对外共享网络（任一设备被授权即算开启）。
func (s *Store) SharingEnabled() bool {
	for _, p := range s.SharePolicies {
		if p != nil && p.AllowMeShareTo {
			return true
		}
	}
	return false
}

// SharingCount 被授权使用本机网络的设备数。
func (s *Store) SharingCount() int {
	n := 0
	for _, p := range s.SharePolicies {
		if p != nil && p.AllowMeShareTo {
			n++
		}
	}
	return n
}

func (s *Store) load() {
	s.ID = Identity{
		HTTP:    8089,
		Disc:    47777,
		Name:    defaultName(),
		Model:   platformModel(),
		Version: appVersion,
	}
	raw, err := os.ReadFile(s.identPath())
	if err == nil {
		var v Identity
		if json.Unmarshal(raw, &v) == nil {
			if v.HTTP > 0 {
				s.ID.HTTP = v.HTTP
			}
			if v.Disc > 0 {
				s.ID.Disc = v.Disc
			}
			if v.Name != "" {
				s.ID.Name = v.Name
			}
			if v.ID != "" {
				s.ID.ID = v.ID
			}
			if v.MeshIP != "" {
				s.ID.MeshIP = v.MeshIP
			}
		}
	}
	if s.ID.ID == "" {
		s.ID.ID = newID()
	}
	if s.ID.MeshIP == "" {
		s.ID.MeshIP = meshIPFor(s.ID.ID)
	}
	s.ID.Version = appVersion
	s.save()
	// 限速等运行配置（缺失则保持不变，不影响首次启动）。
	s.loadCfg()
}

// platformModel 返回平台标识，让对端设备列表能区分 Windows / macOS / Linux。
func platformModel() string {
	switch runtime.GOOS {
	case "windows":
		return "Windows"
	case "darwin":
		return "macOS"
	case "linux":
		return "Linux"
	default:
		return runtime.GOOS
	}
}
func defaultName() string {
	h, err := os.Hostname()
	if err != nil || h == "" {
		return "Windows 设备"
	}
	return h
}

func newID() string {
	// 16 位十六进制，与 Android 端 _generateId 的格式一致（8 字节 → 32 字符时
	// 也没关系，ID 只用于互相识别，不校验长度）。
	buf := make([]byte, 8)
	seed := time.Now().UnixNano()
	for i := range buf {
		seed = seed*6364136223846793005 + 1442695040888963407
		buf[i] = byte(seed >> 33)
	}
	const hex = "0123456789abcdef"
	out := make([]byte, 0, 16)
	for _, b := range buf {
		out = append(out, hex[b>>4], hex[b&0xf])
	}
	return string(out)
}

func (s *Store) save() {
	raw, err := json.MarshalIndent(s.ID, "", "  ")
	if err != nil {
		return
	}
	_ = os.WriteFile(s.identPath(), raw, 0o644)
}

// SharedFile 是共享目录里的一条文件记录。
type SharedFile struct {
	Name     string
	Size     int64
	Modified int64
}

func (s *Store) listFiles() ([]SharedFile, error) {
	entries, err := os.ReadDir(s.Shared)
	if err != nil {
		return nil, err
	}
	out := make([]SharedFile, 0, len(entries))
	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		// 跳过 .part 续传临时文件与隐藏文件，避免对端列表里出现半截垃圾。
		if strings.HasSuffix(e.Name(), ".part") || strings.HasPrefix(e.Name(), ".") {
			continue
		}
		info, err := e.Info()
		if err != nil {
			continue
		}
		out = append(out, SharedFile{
			Name:     e.Name(),
			Size:     info.Size(),
			Modified: info.ModTime().UnixMilli(),
		})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Modified > out[j].Modified })
	return out, nil
}

// uniquePath 处理重名：与 Android 端一致，用「名字 (i).ext」的形态。
func (s *Store) uniquePath(name string) string {
	safe := sanitizeName(name)
	target := filepath.Join(s.Shared, safe)
	if _, err := os.Stat(target); err != nil {
		return target
	}
	stem, ext := safe, ""
	if dot := strings.LastIndex(safe, "."); dot > 0 {
		stem, ext = safe[:dot], safe[dot:]
	}
	for i := 1; i < 1000; i++ {
		cand := filepath.Join(s.Shared, stem+" ("+itoa(i)+")"+ext)
		if _, err := os.Stat(cand); err != nil {
			return cand
		}
	}
	return target
}

// localAddrs 枚举本机所有非回环 IPv4 地址（含掩码前缀长度）。
func localAddrs() []NetAddr {
	var out []NetAddr
	ifaces, err := net.Interfaces()
	if err != nil {
		return out
	}
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, a := range addrs {
			ipnet, ok := a.(*net.IPNet)
			if !ok {
				continue
			}
			ip4 := ipnet.IP.To4()
			if ip4 == nil || ip4.IsLoopback() {
				continue
			}
			ones, _ := ipnet.Mask.Size()
			out = append(out, NetAddr{Iface: iface.Name, Address: ip4.String(), Prefix: ones})
		}
	}
	return out
}

// broadcastOf 按掩码算子网定向广播地址（如 192.168.1.255）。
func broadcastOf(a NetAddr) string {
	ip := net.ParseIP(a.Address).To4()
	if ip == nil || a.Prefix <= 0 || a.Prefix >= 32 {
		return ""
	}
	mask := net.CIDRMask(a.Prefix, 32)
	b := make(net.IP, 4)
	for i := 0; i < 4; i++ {
		b[i] = ip[i] | ^mask[i]
	}
	return b.String()
}
