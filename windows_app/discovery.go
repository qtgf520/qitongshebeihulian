package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"runtime"
	"sort"
	"sync"
	"syscall"
	"time"
)

// BeaconPacket 与 Android 端 DiscoveryService 的广播报文严格同构。
// 字段名必须一字不差，否则对端解析不出 t="qtlink" 就当无效包丢弃。
type BeaconPacket struct {
	T        string   `json:"t"`
	Rev      int      `json:"rev"`
	ID       string   `json:"id"`
	Name     string   `json:"name"`
	Port     int      `json:"port"`
	IPs      []string `json:"ips"`
	Platform string   `json:"platform"`
	Model    string   `json:"model"`
	MeshIP   string   `json:"meshIp"`
	Probe    bool     `json:"probe,omitempty"`
}

// Peer 是对端设备在本机的记录。
type Peer struct {
	ID       string
	Name     string
	IP       string
	Port     int
	Platform string
	Model    string
	MeshIP   string
	Online   bool
	RTTms    int64
	LastSeen time.Time
	FromBLES bool
}

// PeerTable 是并发安全的对端表（UDP 接收协程写，HTTP/UI 读）。
type PeerTable struct {
	mu    sync.RWMutex
	items map[string]*Peer
}

func newPeerTable() *PeerTable {
	return &PeerTable{items: make(map[string]*Peer)}
}

// upsert 收到广播后更新对端：优先用报文里报的 IP（选与自己同网段的那一个）。
func (t *PeerTable) upsert(p BeaconPacket, srcIP string) *Peer {
	ip := pickSameSubnet(p.IPs, srcIP)
	if ip == "" {
		ip = srcIP
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	cur, ok := t.items[p.ID]
	if !ok {
		cur = &Peer{ID: p.ID}
		t.items[p.ID] = cur
	}
	cur.Name = p.Name
	cur.IP = ip
	cur.Port = p.Port
	cur.Platform = p.Platform
	cur.Model = p.Model
	cur.MeshIP = p.MeshIP
	cur.Online = true
	cur.LastSeen = time.Now()
	return cur
}

// markManual 手动添加的设备（无广播，只能靠探活续命）。
func (t *PeerTable) markManual(id, ip string, port int) *Peer {
	t.mu.Lock()
	defer t.mu.Unlock()
	cur, ok := t.items[id]
	if !ok {
		cur = &Peer{ID: id, Name: ip}
		t.items[id] = cur
	}
	cur.IP = ip
	cur.Port = port
	return cur
}

func (t *PeerTable) setOnline(id string, online bool, rtt int64) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if p, ok := t.items[id]; ok {
		p.Online = online
		p.RTTms = rtt
		if online {
			p.LastSeen = time.Now()
		}
	}
}

// sweep 把超时未见的对端标离线（与 Android 端 12 秒超时一致）。
func (t *PeerTable) sweep(timeout time.Duration) {
	t.mu.Lock()
	defer t.mu.Unlock()
	now := time.Now()
	for _, p := range t.items {
		if p.Online && now.Sub(p.LastSeen) > timeout {
			p.Online = false
		}
	}
}

// snapshot 返回设备快照，顺序稳定（在线优先 → 名字 → ID）。
//
// 关键：items 是 map，Go 的 map 遍历顺序每次随机。若这里不排序，
// cmdList 显示的序号与 pickPeer 取到的设备就会错位，用户会把文件
// 发给错误的设备。必须是确定性顺序。
func (t *PeerTable) snapshot() []Peer {
	t.mu.RLock()
	defer t.mu.RUnlock()
	out := make([]Peer, 0, len(t.items))
	for _, p := range t.items {
		out = append(out, *p)
	}
	sort.SliceStable(out, func(i, j int) bool {
		if out[i].Online != out[j].Online {
			return out[i].Online
		}
		if out[i].Name != out[j].Name {
			return out[i].Name < out[j].Name
		}
		return out[i].ID < out[j].ID
	})
	return out
}

func (t *PeerTable) onlineCount() int {
	t.mu.RLock()
	defer t.mu.RUnlock()
	n := 0
	for _, p := range t.items {
		if p.Online {
			n++
		}
	}
	return n
}

// pickSameSubnet 从对端上报的 IP 列表里挑一个与本机同网段的。
// 多网卡设备（有线+无线+虚拟网卡）会报多个 IP，选错了就 ping 不通。
func pickSameSubnet(ips []string, srcIP string) string {
	if len(ips) == 0 {
		return ""
	}
	src := net.ParseIP(srcIP)
	if src == nil {
		return ips[0]
	}
	mine := localAddrs()
	for _, cand := range ips {
		ip := net.ParseIP(cand)
		if ip == nil {
			continue
		}
		for _, m := range mine {
			if sameSubnet(ip, net.ParseIP(m.Address), m.Prefix) {
				return cand
			}
		}
	}
	return ips[0]
}

func sameSubnet(a, b net.IP, prefix int) bool {
	a4, b4 := a.To4(), b.To4()
	if a4 == nil || b4 == nil || prefix <= 0 || prefix > 32 {
		return false
	}
	mask := net.CIDRMask(prefix, 32)
	return a4.Mask(mask).Equal(b4.Mask(mask))
}

// Disco 是 UDP 发现服务。
type Disco struct {
	conn *net.UDPConn
	port int
	st   *Store
	pt   *PeerTable
	stop chan struct{}
	once sync.Once
	logf func(string, ...any)
}

func newDisco(st *Store, pt *PeerTable, logf func(string, ...any)) *Disco {
	return &Disco{st: st, pt: pt, stop: make(chan struct{}), logf: logf}
}

func (d *Disco) start() error {
	d.once = sync.Once{}
	lc := net.ListenConfig{}
	// SO_REUSEADDR/SO_REUSEPORT 必须在 bind「之前」设好。
	// 之前写成 bind 后再 SetSockopt 是无效的——而实际场景里 47777 常常
	// 被上一轮没退干净的进程占着（或同机跑两个客户端），bind 直接失败。
	lc.Control = func(network, address string, c syscall.RawConn) error {
		var inner error
		_ = c.Control(func(fd uintptr) {
			inner = enableBroadcast(fd)
		})
		return inner
	}
	pc, err := lc.ListenPacket(context.Background(), "udp4", ":"+itoa(d.st.ID.Disc))
	if err != nil {
		return err
	}
	conn, ok := pc.(*net.UDPConn)
	if !ok {
		_ = pc.Close()
		return fmt.Errorf("unexpected conn type")
	}
	d.conn = conn
	d.port = d.st.ID.Disc
	go d.readLoop()
	go d.beaconLoop()
	return nil
}

func (d *Disco) close() {
	d.once.Do(func() {
		close(d.stop)
		if d.conn != nil {
			_ = d.conn.Close()
		}
	})
}

func (d *Disco) packet(probe bool) []byte {
	ips := make([]string, 0, 4)
	for _, a := range localAddrs() {
		ips = append(ips, a.Address)
	}
	b, _ := json.Marshal(BeaconPacket{
		T:        "qtlink",
		Rev:      1,
		ID:       d.st.ID.ID,
		Name:     d.st.ID.Name,
		Port:     d.st.ID.HTTP,
		IPs:      ips,
		Platform: runtime.GOOS,
		Model:    platformModel(),
		MeshIP:   d.st.ID.MeshIP,
		Probe:    probe,
	})
	return b
}

// beaconLoop 每 2500ms 广播一次，与 Android 端周期完全一致。
func (d *Disco) beaconLoop() {
	tick := time.NewTicker(2500 * time.Millisecond)
	defer tick.Stop()
	d.beaconNow(3)
	for {
		select {
		case <-d.stop:
			return
		case <-tick.C:
			d.beaconNow(1)
		}
	}
}

// beaconNow 发 burst 轮广播。同时发受限广播（255.255.255.255）与各网卡
// 子网定向广播（192.168.1.255）——部分路由器只放行其中一种。
func (d *Disco) beaconNow(burst int) {
	if d.conn == nil {
		return
	}
	payload := d.packet(false)
	targets := map[string]bool{"255.255.255.255": true}
	for _, a := range localAddrs() {
		if b := broadcastOf(a); b != "" {
			targets[b] = true
		}
	}
	for round := 0; round < burst; round++ {
		for t := range targets {
			if addr, err := net.ResolveUDPAddr("udp4", t+":"+itoa(d.port)); err == nil {
				_, _ = d.conn.WriteToUDP(payload, addr)
			}
		}
		if round+1 < burst {
			time.Sleep(120 * time.Millisecond)
		}
	}
}

func (d *Disco) readLoop() {
	buf := make([]byte, 8192)
	for {
		select {
		case <-d.stop:
			return
		default:
		}
		_ = d.conn.SetReadDeadline(time.Now().Add(2 * time.Second))
		n, src, err := d.conn.ReadFromUDP(buf)
		if err != nil {
			if ne, ok := err.(net.Error); ok && ne.Timeout() {
				continue
			}
			return
		}
		if n <= 0 || n > len(buf) {
			continue
		}
		var p BeaconPacket
		if json.Unmarshal(buf[:n], &p) != nil {
			continue
		}
		if p.T != "qtlink" || p.ID == "" || p.ID == d.st.ID.ID {
			continue // 不是本协议 / 是自己的广播回声
		}
		d.pt.upsert(p, src.IP.String())
		// 对端在扫网（probe=true）：立刻回一轮广播，让对方马上看到我。
		if p.Probe {
			go d.beaconNow(2)
		}
	}
}

// scanSubnet 主动扫本网段（AP 隔离 / 多播过滤时广播到不了对端的关键兜底）。
// 阶段一：UDP 单播逐 IP 打探测包；阶段二：HTTP /api/info 兜底探活。
func (d *Disco) scanSubnet(deep bool, onFound func(Peer)) int {
	type netInfo struct {
		self   string
		prefix int
	}
	infos := make([]netInfo, 0, 4)
	for _, a := range localAddrs() {
		infos = append(infos, netInfo{self: a.Address, prefix: a.Prefix})
	}
	payload := d.packet(true)
	before := d.pt.onlineCount()
	seen := map[string]bool{}
	for _, ni := range infos {
		hosts := hostIPs(ni.self, ni.prefix, 254)
		for i := 0; i < len(hosts); i += 64 {
			end := i + 64
			if end > len(hosts) {
				end = len(hosts)
			}
			for _, h := range hosts[i:end] {
				if h == ni.self {
					continue
				}
				if addr, err := net.ResolveUDPAddr("udp4", h+":"+itoa(d.port)); err == nil {
					_, _ = d.conn.WriteToUDP(payload, addr)
				}
			}
			time.Sleep(25 * time.Millisecond)
		}
	}
	time.Sleep(400 * time.Millisecond)
	if deep {
		for _, ni := range infos {
			hosts := hostIPs(ni.self, ni.prefix, 254)
			for i := 0; i < len(hosts); i += 24 {
				end := i + 24
				if end > len(hosts) {
					end = len(hosts)
				}
				done := make(chan struct{}, end-i)
				for _, h := range hosts[i:end] {
					if h == ni.self {
						done <- struct{}{}
						continue
					}
					go func(host string) {
						defer func() { done <- struct{}{} }()
						if info, ok := probeInfo(host, d.st.ID.HTTP); ok {
							if info.ID != "" && info.ID != d.st.ID.ID && !seen[info.ID] {
								seen[info.ID] = true
								p := d.pt.upsert(BeaconPacket{
									T: "qtlink", Rev: 1, ID: info.ID, Name: info.Name,
									Port: info.Port, IPs: []string{host},
									Platform: info.Platform, Model: info.Model, MeshIP: info.MeshIP,
								}, host)
								if onFound != nil {
									onFound(*p)
								}
							}
						}
					}(h)
				}
				for k := 0; k < end-i; k++ {
					<-done
				}
			}
		}
	}
	return d.pt.onlineCount() - before
}

// hostIPs 枚举某网段内的可用主机 IP（排除网络号与广播号）。
func hostIPs(self string, prefix, maxHosts int) []string {
	ip := net.ParseIP(self).To4()
	if ip == nil || prefix <= 0 || prefix > 30 {
		return nil
	}
	mask := net.CIDRMask(prefix, 32)
	netIP := make(net.IP, 4)
	for i := 0; i < 4; i++ {
		netIP[i] = ip[i] & mask[i]
	}
	total := 1 << uint(32-prefix)
	if total > 1024 || total < 4 {
		total = 254 // 大网段只扫前 254 个，避免扫一整个 /16 卡死
	}
	out := make([]string, 0, total)
	for i := 1; i < total; i++ {
		cand := make(net.IP, 4)
		v := int(netIP[0])<<24 | int(netIP[1])<<16 | int(netIP[2])<<8 | int(netIP[3])
		v += i
		cand[0] = byte(v >> 24)
		cand[1] = byte(v >> 16)
		cand[2] = byte(v >> 8)
		cand[3] = byte(v)
		out = append(out, cand.String())
		if len(out) >= maxHosts {
			break
		}
	}
	return out
}
