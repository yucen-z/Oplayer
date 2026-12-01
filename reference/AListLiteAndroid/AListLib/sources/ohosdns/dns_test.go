package ohosdns

import (
	"context"
	"encoding/binary"
	"net"
	"sync/atomic"
	"testing"
	"time"
)

func TestParseAnswers_MixedLabelAndCompressionPointer(t *testing.T) {
	// 构造含「标签 + 尾部压缩指针」混合名称的 DNS 应答：
	// Question @12: example.com (A)
	// Answer NAME: [3]sub [0xC0, 0x0C] -> 指向 offset 12 的 example.com
	q := buildQuery("example.com", dnsTypeA)
	msg := append([]byte(nil), q...)
	msg[2] = 0x81
	msg[3] = 0x80
	binary.BigEndian.PutUint16(msg[6:8], 1) // ANCOUNT = 1

	// Mixed name: label "sub" + compression pointer 0xC00C
	msg = append(msg, 3, 's', 'u', 'b', 0xC0, 0x0C)
	// TYPE=A, CLASS=IN, TTL=42, RDLEN=4, RDATA=1.2.3.4
	rr := make([]byte, 14)
	binary.BigEndian.PutUint16(rr[0:2], dnsTypeA)
	binary.BigEndian.PutUint16(rr[2:4], 1)
	binary.BigEndian.PutUint32(rr[4:8], 42)
	binary.BigEndian.PutUint16(rr[8:10], 4)
	copy(rr[10:14], []byte{1, 2, 3, 4})
	msg = append(msg, rr...)

	ips, ttl := parseAnswersWithTTL(msg, dnsTypeA)
	if len(ips) != 1 || !ips[0].Equal(net.IPv4(1, 2, 3, 4)) {
		t.Fatalf("got ips=%v, want [1.2.3.4]", ips)
	}
	if ttl != 42 {
		t.Fatalf("got ttl=%d, want 42", ttl)
	}
}

func TestHandle_NegativeCacheAvoidsTripleDoHAmplification(t *testing.T) {
	cacheMu.Lock()
	cache = map[string]cacheEntry{}
	cacheMu.Unlock()

	var dohCalls atomic.Int32
	oldFn := dohExchangeFn
	dohExchangeFn = func(ctx context.Context, q []byte, ep dohEndpoint, timeout time.Duration) []byte {
		dohCalls.Add(1)
		_, _, qend, _ := parseQuestion(q)
		// 返回合法的 NODATA (NOERROR, ANCOUNT=0)
		return buildEmptyReply(q, qend, 0)
	}
	defer func() { dohExchangeFn = oldFn }()

	srv := &dnsServer{}
	q := buildQuery("ipv4only.example.test", dnsTypeAAAA)
	r1 := srv.handle(context.Background(), q)
	if r1 == nil || len(r1) < 12 || r1[3]&0x0F != 0 {
		t.Fatalf("unexpected first reply: %x", r1)
	}
	// 单次 AAAA NODATA 只应打一次 DoH（不能落入第二个 DoH 或 forwardDoH 第三次查询）
	if got := dohCalls.Load(); got != 1 {
		t.Fatalf("DoH calls on first NODATA = %d, want 1", got)
	}

	// 第二次查询应命中负缓存，DoH 次数仍为 1
	r2 := srv.handle(context.Background(), q)
	if r2 == nil || len(r2) < 12 {
		t.Fatalf("unexpected cached negative reply")
	}
	if got := dohCalls.Load(); got != 1 {
		t.Fatalf("DoH calls after negative cache hit = %d, want 1", got)
	}
}

func TestHandle_LocalhostNonANeverLeaksToDoH(t *testing.T) {
	var dohCalls atomic.Int32
	oldFn := dohExchangeFn
	dohExchangeFn = func(ctx context.Context, q []byte, ep dohEndpoint, timeout time.Duration) []byte {
		dohCalls.Add(1)
		return nil
	}
	defer func() { dohExchangeFn = oldFn }()

	srv := &dnsServer{}
	// TXT = 16 for localhost
	q := buildQuery("localhost", 16)
	r := srv.handle(context.Background(), q)
	if r == nil || len(r) < 12 {
		t.Fatalf("expected local empty reply for localhost TXT")
	}
	if got := dohCalls.Load(); got != 0 {
		t.Fatalf("localhost TXT leaked %d calls to DoH", got)
	}
}

func TestEnsureResolverAndRebind(t *testing.T) {
	EnsureResolver()
	if !DNSReady() {
		t.Fatalf("expected DNSReady() == true")
	}
	s := dnsSrv.Load()
	s.rebindUDP()
	if s.packetConn() == nil {
		t.Fatalf("rebindUDP left packetConn nil")
	}
	s.rebindTCP()
	if s.listener() == nil {
		t.Fatalf("rebindTCP left listener nil")
	}
}

// 服务失效后 EnsureResolver 必须重建，而不是看到旧对象就返回。
func TestEnsureResolverRebuildsDeadServer(t *testing.T) {
	EnsureResolver()
	old := dnsSrv.Load()
	if old == nil {
		t.Fatalf("expected a DNS server")
	}
	old.close()
	if DNSReady() {
		t.Fatalf("DNSReady() should be false after server died")
	}
	EnsureResolver()
	s := dnsSrv.Load()
	if s == nil || s == old {
		t.Fatalf("EnsureResolver did not rebuild the dead server")
	}
	if !DNSReady() || s.packetConn() == nil || s.listener() == nil {
		t.Fatalf("rebuilt server is not serving")
	}
}
