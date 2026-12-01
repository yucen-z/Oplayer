// 鸿蒙真机上的进程内 DNS 服务（UDP + TCP），接管 net.DefaultResolver：
//  1. localhost 一类全部本地回答，永不外发；
//  2. 外部域名优先 DoH（443 端口，校验证书），按真实 TTL 正/负缓存并 singleflight 去重；
//  3. DoH 传输失败才退回 UDP 上游轮询；
//  4. 支持被系统冻结回收后的 UDP/TCP 同端口安全重建。
package ohosdns

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	dnsTypeA       = 1
	dnsTypeAAAA    = 28
	dnsDefaultTTL  = 60
	dnsMinTTL      = 5
	dnsMaxTTL      = 300
	dnsNegativeTTL = 15
	maxUDPGoroutines = 64
)

type dohEndpoint struct {
	ip  string
	sni string
}

var dohEndpoints = []dohEndpoint{
	{"223.5.5.5", "dns.alidns.com"},
	{"1.1.1.1", "cloudflare-dns.com"},
}

var dnsUpstreams = []string{
	"223.5.5.5:53",
	"119.29.29.29:53",
	"192.168.1.1:53",
	"8.8.8.8:53",
}

var (
	dnsInitMu sync.Mutex
	dnsSrv    atomic.Pointer[dnsServer]

	cacheMu sync.Mutex
	cache   = map[string]cacheEntry{}

	// 轻量 singleflight，合并对同一域名+记录类型的并发 DoH 查询
	sfMu       sync.Mutex
	sfInflight = map[string]*sfCall{}

	// 测试可覆盖 DoH 传输函数
	dohExchangeFn = exchangeDoH
)

type sfCall struct {
	done chan struct{}
	res  resolveResult
}

type resolveResult struct {
	ips   []net.IP
	ttl   uint32
	rcode byte
	valid bool // true 表示上游返回了合法 DNS 应答（含 NODATA/NXDOMAIN），无需再次放大重试
}

type cacheEntry struct {
	exp      time.Time
	ips      []net.IP
	negative bool
	rcode    byte
}

// ---- 进程内 DNS 服务 ----

type dnsServer struct {
	pcMu sync.Mutex
	pc   net.PacketConn

	lnMu sync.Mutex
	ln   net.Listener

	port int
	sem  chan struct{}

	// 任一服务循环因重建失败而退出后置位。EnsureResolver 据此重建整个服务，
	// 否则内核“停止→启动”看到旧对象就直接返回，DNS 永久失效，只能杀进程恢复。
	dead atomic.Bool
}

func (s *dnsServer) packetConn() net.PacketConn {
	s.pcMu.Lock()
	defer s.pcMu.Unlock()
	return s.pc
}

func (s *dnsServer) listener() net.Listener {
	s.lnMu.Lock()
	defer s.lnMu.Unlock()
	return s.ln
}

// rebindUDP 先关闭旧 socket 再在同一端口重建，避免 EADDRINUSE 导致重建永久失败。
func (s *dnsServer) rebindUDP() {
	s.pcMu.Lock()
	old := s.pc
	s.pc = nil
	s.pcMu.Unlock()
	if old != nil {
		_ = old.Close()
	}
	addr := "127.0.0.1:" + strconv.Itoa(s.port)
	for attempt := 0; attempt < 5; attempt++ {
		pc, err := net.ListenPacket("udp", addr)
		if err == nil {
			s.pcMu.Lock()
			s.pc = pc
			s.pcMu.Unlock()
			return
		}
		time.Sleep(time.Duration(20*(attempt+1)) * time.Millisecond)
	}
}

// rebindTCP 先关闭旧 listener 再在同一端口重建，恢复冻结/回收后的 TCP 通道。
func (s *dnsServer) rebindTCP() {
	s.lnMu.Lock()
	old := s.ln
	s.ln = nil
	s.lnMu.Unlock()
	if old != nil {
		_ = old.Close()
	}
	addr := "127.0.0.1:" + strconv.Itoa(s.port)
	for attempt := 0; attempt < 5; attempt++ {
		ln, err := net.Listen("tcp", addr)
		if err == nil {
			s.lnMu.Lock()
			s.ln = ln
			s.lnMu.Unlock()
			return
		}
		time.Sleep(time.Duration(20*(attempt+1)) * time.Millisecond)
	}
}

func startDNSServer() *dnsServer {
	// UDP 与 TCP 端口空间独立，偶发冲突时重试随机端口对
	for attempt := 0; attempt < 32; attempt++ {
		pc, err := net.ListenPacket("udp", "127.0.0.1:0")
		if err != nil {
			continue
		}
		port := pc.LocalAddr().(*net.UDPAddr).Port
		ln, err := net.Listen("tcp", "127.0.0.1:"+strconv.Itoa(port))
		if err != nil {
			_ = pc.Close()
			continue
		}
		s := &dnsServer{
			pc:   pc,
			ln:   ln,
			port: port,
			sem:  make(chan struct{}, maxUDPGoroutines),
		}
		go s.serveUDP()
		go s.serveTCP()
		return s
	}
	return nil
}

func (s *dnsServer) serveUDP() {
	buf := make([]byte, 1500)
	fails := 0
	for {
		if s.dead.Load() {
			return
		}
		pc := s.packetConn()
		if pc == nil {
			time.Sleep(50 * time.Millisecond)
			s.rebindUDP()
			if s.packetConn() == nil {
				s.dead.Store(true)
				return
			}
			continue
		}
		n, addr, err := pc.ReadFrom(buf)
		if err != nil {
			fails++
			if fails >= 10 || errors.Is(err, net.ErrClosed) {
				fails = 0
				s.rebindUDP()
			} else {
				time.Sleep(5 * time.Millisecond)
			}
			continue
		}
		fails = 0
		q := append([]byte(nil), buf[:n]...)
		select {
		case s.sem <- struct{}{}:
			go func(q []byte, addr net.Addr) {
				defer func() { <-s.sem }()
				if resp := s.handle(context.Background(), q); resp != nil {
					if c := s.packetConn(); c != nil {
						_, _ = c.WriteTo(resp, addr)
					}
				}
			}(q, addr)
		default:
			// 并发已满，直接在当前循环丢弃过载包防止 goroutine 风暴
		}
	}
}

func (s *dnsServer) serveTCP() {
	fails := 0
	for {
		if s.dead.Load() {
			return
		}
		ln := s.listener()
		if ln == nil {
			time.Sleep(50 * time.Millisecond)
			s.rebindTCP()
			if s.listener() == nil {
				s.dead.Store(true)
				return
			}
			continue
		}
		c, err := ln.Accept()
		if err != nil {
			fails++
			if fails >= 10 || errors.Is(err, net.ErrClosed) {
				fails = 0
				s.rebindTCP()
			} else {
				time.Sleep(5 * time.Millisecond)
			}
			continue
		}
		fails = 0
		go func(c net.Conn) {
			defer c.Close()
			for {
				_ = c.SetDeadline(time.Now().Add(10 * time.Second))
				var l [2]byte
				if _, err := io.ReadFull(c, l[:]); err != nil {
					return
				}
				n := int(binary.BigEndian.Uint16(l[:]))
				if n <= 0 || n > 4096 {
					return
				}
				q := make([]byte, n)
				if _, err := io.ReadFull(c, q); err != nil {
					return
				}
				resp := s.handle(context.Background(), q)
				if resp == nil {
					return
				}
				out := make([]byte, 2+len(resp))
				binary.BigEndian.PutUint16(out[:2], uint16(len(resp)))
				copy(out[2:], resp)
				if _, err := c.Write(out); err != nil {
					return
				}
			}
		}(c)
	}
}

func (s *dnsServer) handle(ctx context.Context, q []byte) []byte {
	if len(q) < 12 || q[2]&0x80 != 0 {
		return nil
	}
	name, qtype, qend, ok := parseQuestion(q)
	if !ok {
		return forwardUDP(q)
	}
	if isLocalHost(name) {
		if ips := localAnswer(name, qtype); len(ips) > 0 {
			return buildReply(q, qend, qtype, ips, dnsDefaultTTL)
		}
		// localhost 的非 A/AAAA 记录直接返回空 NOERROR，绝不外泄给公网 DoH
		return buildEmptyReply(q, qend, 0)
	}
	if qtype != dnsTypeA && qtype != dnsTypeAAAA {
		if r := forwardDoH(ctx, q); r != nil {
			return r
		}
		return forwardUDP(q)
	}
	if entry, hit := cachedEntry(name, qtype); hit {
		if entry.negative {
			return buildEmptyReply(q, qend, entry.rcode)
		}
		return buildReply(q, qend, qtype, entry.ips, dnsDefaultTTL)
	}
	res := resolveSingleflight(ctx, name, qtype)
	if res.valid {
		if len(res.ips) > 0 {
			storePositive(name, qtype, res.ips, res.ttl)
			return buildReply(q, qend, qtype, res.ips, res.ttl)
		}
		storeNegative(name, qtype, res.rcode)
		return buildEmptyReply(q, qend, res.rcode)
	}
	// DoH 全部不可达时仅退回 UDP 上游，不再重复发第二轮 DoH
	return forwardUDP(q)
}

func parseQuestion(q []byte) (name string, qtype uint16, qend int, ok bool) {
	i := 12
	var sb strings.Builder
	for {
		if i >= len(q) {
			return "", 0, 0, false
		}
		l := int(q[i])
		if l == 0 {
			i++
			break
		}
		if l&0xC0 != 0 {
			return "", 0, 0, false
		}
		i++
		if i+l > len(q) {
			return "", 0, 0, false
		}
		sb.Write(q[i : i+l])
		sb.WriteByte('.')
		i += l
	}
	if i+4 > len(q) {
		return "", 0, 0, false
	}
	qtype = binary.BigEndian.Uint16(q[i : i+2])
	name = strings.TrimSuffix(strings.ToLower(sb.String()), ".")
	return name, qtype, i + 4, true
}

func isLocalHost(name string) bool {
	switch name {
	case "localhost", "localhost.localdomain", "ip6-localhost", "ip6-loopback":
		return true
	default:
		return false
	}
}

func localAnswer(name string, qtype uint16) []net.IP {
	if !isLocalHost(name) {
		return nil
	}
	switch qtype {
	case dnsTypeA:
		return []net.IP{net.IPv4(127, 0, 0, 1)}
	case dnsTypeAAAA:
		return []net.IP{net.IPv6loopback}
	}
	return nil
}

func clampTTL(ttl uint32) uint32 {
	if ttl == 0 {
		return dnsDefaultTTL
	}
	if ttl < dnsMinTTL {
		return dnsMinTTL
	}
	if ttl > dnsMaxTTL {
		return dnsMaxTTL
	}
	return ttl
}

func buildEmptyReply(q []byte, qend int, rcode byte) []byte {
	hdr := make([]byte, 12)
	hdr[0], hdr[1] = q[0], q[1]
	hdr[2] = 0x81
	hdr[3] = 0x80 | (rcode & 0x0F)
	binary.BigEndian.PutUint16(hdr[4:6], 1)
	binary.BigEndian.PutUint16(hdr[6:8], 0)
	return append(hdr, q[12:qend]...)
}

func buildReply(q []byte, qend int, qtype uint16, ips []net.IP, ttl uint32) []byte {
	ttl = clampTTL(ttl)
	recs := make([][]byte, 0, len(ips))
	for _, ip := range ips {
		var rdata []byte
		if qtype == dnsTypeAAAA {
			rdata = ip.To16()
		} else {
			rdata = ip.To4()
		}
		if rdata == nil {
			continue
		}
		rec := make([]byte, 12+len(rdata))
		rec[0], rec[1] = 0xC0, 0x0C
		binary.BigEndian.PutUint16(rec[2:4], qtype)
		binary.BigEndian.PutUint16(rec[4:6], 1)
		binary.BigEndian.PutUint32(rec[6:10], ttl)
		binary.BigEndian.PutUint16(rec[10:12], uint16(len(rdata)))
		copy(rec[12:], rdata)
		recs = append(recs, rec)
	}
	if len(recs) == 0 {
		return buildEmptyReply(q, qend, 0)
	}

	hdr := make([]byte, 12)
	hdr[0], hdr[1] = q[0], q[1]
	hdr[2] = 0x81
	hdr[3] = 0x80
	binary.BigEndian.PutUint16(hdr[4:6], 1)
	binary.BigEndian.PutUint16(hdr[6:8], uint16(len(recs)))

	resp := append(hdr, q[12:qend]...)
	for _, rec := range recs {
		resp = append(resp, rec...)
	}
	return resp
}

// ---- 缓存与 singleflight 解析 ----

func cacheKey(name string, qtype uint16) string {
	return name + "|" + strconv.Itoa(int(qtype))
}

func cachedEntry(name string, qtype uint16) (cacheEntry, bool) {
	cacheMu.Lock()
	defer cacheMu.Unlock()
	k := cacheKey(name, qtype)
	e, ok := cache[k]
	if !ok {
		return cacheEntry{}, false
	}
	if time.Now().After(e.exp) {
		delete(cache, k)
		return cacheEntry{}, false
	}
	return e, true
}

func pruneCacheLocked() {
	if len(cache) <= 512 {
		return
	}
	now := time.Now()
	for k, e := range cache {
		if now.After(e.exp) {
			delete(cache, k)
		}
	}
	if len(cache) > 512 {
		cache = map[string]cacheEntry{}
	}
}

func storePositive(name string, qtype uint16, ips []net.IP, ttl uint32) {
	cacheMu.Lock()
	defer cacheMu.Unlock()
	pruneCacheLocked()
	cache[cacheKey(name, qtype)] = cacheEntry{
		exp: time.Now().Add(time.Duration(clampTTL(ttl)) * time.Second),
		ips: ips,
	}
}

func storeNegative(name string, qtype uint16, rcode byte) {
	cacheMu.Lock()
	defer cacheMu.Unlock()
	pruneCacheLocked()
	cache[cacheKey(name, qtype)] = cacheEntry{
		exp:      time.Now().Add(dnsNegativeTTL * time.Second),
		negative: true,
		rcode:    rcode,
	}
}

func resolveSingleflight(ctx context.Context, name string, qtype uint16) resolveResult {
	key := cacheKey(name, qtype)
	sfMu.Lock()
	if call, ok := sfInflight[key]; ok {
		sfMu.Unlock()
		select {
		case <-call.done:
			return call.res
		case <-ctx.Done():
			return resolveResult{}
		}
	}
	call := &sfCall{done: make(chan struct{})}
	sfInflight[key] = call
	sfMu.Unlock()

	res := resolve(ctx, name, qtype)
	call.res = res
	sfMu.Lock()
	delete(sfInflight, key)
	sfMu.Unlock()
	close(call.done)
	return res
}

func resolve(ctx context.Context, name string, qtype uint16) resolveResult {
	q := buildQuery(name, qtype)
	if len(q) == 0 {
		return resolveResult{}
	}
	for _, ep := range dohEndpoints {
		if ctx.Err() != nil {
			return resolveResult{}
		}
		msg := dohExchangeFn(ctx, q, ep, 5*time.Second)
		if len(msg) < 12 {
			continue
		}
		rcode := msg[3] & 0x0F
		// SERVFAIL(2) / REFUSED(5) 尝试下一个 DoH 端点；NOERROR(0) / NXDOMAIN(3) 直接采用
		if rcode == 2 || rcode == 5 {
			continue
		}
		ips, ttl := parseAnswersWithTTL(msg, qtype)
		return resolveResult{
			ips:   ips,
			ttl:   clampTTL(ttl),
			rcode: rcode,
			valid: true,
		}
	}
	return resolveResult{}
}

func buildQuery(name string, qtype uint16) []byte {
	buf := make([]byte, 12)
	binary.BigEndian.PutUint16(buf[0:2], uint16(time.Now().UnixNano()))
	buf[2] = 0x01
	binary.BigEndian.PutUint16(buf[4:6], 1)
	for _, label := range strings.Split(strings.TrimSuffix(name, "."), ".") {
		if len(label) == 0 || len(label) > 63 {
			return nil
		}
		buf = append(buf, byte(len(label)))
		buf = append(buf, label...)
	}
	buf = append(buf, 0)
	var tail [4]byte
	binary.BigEndian.PutUint16(tail[0:2], qtype)
	binary.BigEndian.PutUint16(tail[2:4], 1)
	return append(buf, tail[:]...)
}

// skipDNSName 跳过 RFC 1035 域名（支持纯标签、纯压缩指针，以及「标签 + 尾部压缩指针」混合格式）。
func skipDNSName(msg []byte, i int) (int, bool) {
	for i < len(msg) {
		l := int(msg[i])
		if l == 0 {
			return i + 1, true
		}
		if l&0xC0 == 0xC0 {
			if i+2 > len(msg) {
				return 0, false
			}
			return i + 2, true
		}
		if l&0xC0 != 0 {
			return 0, false
		}
		i += 1 + l
		if i > len(msg) {
			return 0, false
		}
	}
	return 0, false
}

func parseAnswers(msg []byte, qtype uint16) []net.IP {
	ips, _ := parseAnswersWithTTL(msg, qtype)
	return ips
}

func parseAnswersWithTTL(msg []byte, qtype uint16) ([]net.IP, uint32) {
	if len(msg) < 12 {
		return nil, dnsDefaultTTL
	}
	qd := int(binary.BigEndian.Uint16(msg[4:6]))
	an := int(binary.BigEndian.Uint16(msg[6:8]))
	if an == 0 {
		return nil, dnsDefaultTTL
	}
	i := 12
	for k := 0; k < qd; k++ {
		next, ok := skipDNSName(msg, i)
		if !ok || next+4 > len(msg) {
			return nil, dnsDefaultTTL
		}
		i = next + 4
	}
	var ips []net.IP
	var minTTL uint32
	for k := 0; k < an && i < len(msg); k++ {
		next, ok := skipDNSName(msg, i)
		if !ok || next+10 > len(msg) {
			break
		}
		i = next
		typ := binary.BigEndian.Uint16(msg[i : i+2])
		ttl := binary.BigEndian.Uint32(msg[i+4 : i+8])
		rdlen := int(binary.BigEndian.Uint16(msg[i+8 : i+10]))
		i += 10
		if i+rdlen > len(msg) {
			break
		}
		if typ == qtype {
			if minTTL == 0 || (ttl > 0 && ttl < minTTL) {
				minTTL = ttl
			}
			switch typ {
			case dnsTypeA:
				if rdlen == 4 {
					ips = append(ips, net.IPv4(msg[i], msg[i+1], msg[i+2], msg[i+3]))
				}
			case dnsTypeAAAA:
				if rdlen == 16 {
					ip := make(net.IP, 16)
					copy(ip, msg[i:i+16])
					ips = append(ips, ip)
				}
			}
		}
		i += rdlen
	}
	return ips, clampTTL(minTTL)
}

// ---- 传输 ----

var (
	dohMu      sync.Mutex
	dohClients = map[string]*http.Client{}
)

func dohClient(ep dohEndpoint) *http.Client {
	dohMu.Lock()
	defer dohMu.Unlock()
	if c, ok := dohClients[ep.sni]; ok {
		return c
	}
	tr := &http.Transport{
		Proxy: nil,
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			d := &net.Dialer{Timeout: 6 * time.Second}
			return d.DialContext(ctx, "tcp", net.JoinHostPort(ep.ip, "443"))
		},
		TLSClientConfig: &tls.Config{
			ServerName: ep.sni,
			MinVersion: tls.VersionTLS12,
		},
		ForceAttemptHTTP2: true,
	}
	c := &http.Client{Transport: tr, Timeout: 8 * time.Second}
	dohClients[ep.sni] = c
	return c
}

func exchangeDoH(ctx context.Context, q []byte, ep dohEndpoint, timeout time.Duration) []byte {
	if len(q) == 0 {
		return nil
	}
	reqCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, "https://"+ep.sni+"/dns-query", bytes.NewReader(q))
	if err != nil {
		return nil
	}
	req.Header.Set("Content-Type", "application/dns-message")
	req.Header.Set("Accept", "application/dns-message")
	resp, err := dohClient(ep).Do(req)
	if err != nil {
		return nil
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 4096))
	if err != nil || len(body) < 12 {
		return nil
	}
	return body
}

func forwardDoH(ctx context.Context, q []byte) []byte {
	if len(q) == 0 {
		return nil
	}
	for _, ep := range dohEndpoints {
		if ctx.Err() != nil {
			return nil
		}
		if r := dohExchangeFn(ctx, q, ep, 5*time.Second); r != nil {
			return r
		}
	}
	return nil
}

func forwardUDP(q []byte) []byte {
	for _, up := range dnsUpstreams {
		if r := exchangeUDP(q, up, 1200*time.Millisecond); r != nil {
			return r
		}
	}
	return nil
}

func exchangeUDP(q []byte, server string, timeout time.Duration) []byte {
	c, err := net.DialTimeout("udp", server, timeout)
	if err != nil {
		return nil
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(timeout))
	if _, err := c.Write(q); err != nil {
		return nil
	}
	buf := make([]byte, 4096)
	n, err := c.Read(buf)
	if err != nil || n < 12 {
		return nil
	}
	if buf[0] != q[0] || buf[1] != q[1] {
		return nil
	}
	return append([]byte(nil), buf[:n]...)
}

// ---- 对外接口 ----

func LookupIP(ctx context.Context, host string) ([]net.IP, error) {
	EnsureResolver()
	h := strings.TrimSuffix(strings.ToLower(strings.TrimSpace(host)), ".")
	if h == "" {
		return nil, errors.New("empty host")
	}
	if ip := net.ParseIP(h); ip != nil {
		return []net.IP{ip}, nil
	}
	if ips := localAnswer(h, dnsTypeA); len(ips) > 0 {
		return ips, nil
	}
	if entry, hit := cachedEntry(h, dnsTypeA); hit {
		if !entry.negative && len(entry.ips) > 0 {
			return entry.ips, nil
		}
		return nil, errors.New("no address for " + h)
	}
	res := resolveSingleflight(ctx, h, dnsTypeA)
	if res.valid {
		if len(res.ips) > 0 {
			storePositive(h, dnsTypeA, res.ips, res.ttl)
			return res.ips, nil
		}
		storeNegative(h, dnsTypeA, res.rcode)
		return nil, errors.New("no address for " + h)
	}
	addrs, err := net.DefaultResolver.LookupIPAddr(ctx, h)
	if err != nil {
		return nil, err
	}
	ips := make([]net.IP, 0, len(addrs))
	for _, a := range addrs {
		ips = append(ips, a.IP)
	}
	if len(ips) == 0 {
		return nil, errors.New("no address for " + h)
	}
	return ips, nil
}

func DNSReady() bool {
	s := dnsSrv.Load()
	return s != nil && !s.dead.Load()
}

// close 关闭旧服务的 socket，让残留的服务循环退出。
func (s *dnsServer) close() {
	s.dead.Store(true)
	s.pcMu.Lock()
	pc := s.pc
	s.pc = nil
	s.pcMu.Unlock()
	if pc != nil {
		_ = pc.Close()
	}
	s.lnMu.Lock()
	ln := s.ln
	s.ln = nil
	s.lnMu.Unlock()
	if ln != nil {
		_ = ln.Close()
	}
}

// FlushCache 清空正/负缓存。内核重启时调用，避免断网期间写入的负缓存在恢复后继续生效。
func FlushCache() {
	cacheMu.Lock()
	cache = map[string]cacheEntry{}
	cacheMu.Unlock()
}

// EnsureResolver 保证进程内 DNS 服务可用；服务已失效（被冻结回收且重建失败）时整体重建。
func EnsureResolver() {
	if DNSReady() {
		return
	}
	dnsInitMu.Lock()
	defer dnsInitMu.Unlock()
	if DNSReady() {
		return
	}
	if old := dnsSrv.Load(); old != nil {
		old.close()
	}
	s := startDNSServer()
	if s == nil {
		return
	}
	dnsSrv.Store(s)
	addr := net.JoinHostPort("127.0.0.1", strconv.Itoa(s.port))
	net.DefaultResolver = &net.Resolver{
		PreferGo: true,
		Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
			d := &net.Dialer{}
			return d.DialContext(ctx, network, addr)
		},
	}
}
