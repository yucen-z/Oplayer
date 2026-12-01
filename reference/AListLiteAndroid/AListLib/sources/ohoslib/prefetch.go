package main

// 预读代理（AVPlayer 专用）
//
// 背景：AVPlayer 取流是「每次 2MB、串行」的。而 AList 代理夸克文件时，每个 Range
// 请求都要重新调一次 /file/download 拿地址，固定开销约 400ms。通过本地 5247 端口
// 维护 4MB 分块缓存与 6 路并发预读，把随机读与高码率连续读都直接命中内存。

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"crypto/tls"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/OpenListTeam/OpenList/v4/internal/conf"
	"github.com/OpenListTeam/OpenList/v4/internal/errs"
	"github.com/OpenListTeam/OpenList/v4/internal/fs"
	"github.com/OpenListTeam/OpenList/v4/internal/model"
	"github.com/OpenListTeam/OpenList/v4/internal/op"
	"github.com/OpenListTeam/OpenList/v4/internal/setting"
	"github.com/OpenListTeam/OpenList/v4/internal/sign"
	"github.com/OpenListTeam/OpenList/v4/pkg/utils"
	"github.com/OpenListTeam/OpenList/v4/server/common"
	pkgerrors "github.com/pkg/errors"
)

const pfPatchEnabled = true

const (
	// 块 4MB：折中 seek 等待与回源开销，AVPlayer 每次取 2MB，一块整命中两次。
	pfChunk = 4 << 20
	// 前向预读半径 128MB（原 256MB）。跳转或换集时窗口内已下数据全部作废，窗口越大浪费越多；
	// 128MB 对 10Mbps 码率约 100 秒缓冲，足以抹平回源抖动。
	pfWindow = 128 << 20
	// 超过这么久没有读请求就暂停预读（播放器已关闭或暂停）。
	pfIdlePause = 30 * time.Second
	// 后向保留半径 32MB（覆盖 10~30s 回退），避免已播旧块长期挤占 160MB 硬上限。
	pfBehind = 32 << 20
	// 硬内存上限 160MB（128MB 前向窗口 + 32MB 后向窗口），防止随机读或冷启动期间内存无限膨胀。
	pfMaxUsed = pfWindow + pfBehind
	// 6 路并发，吃满夸克直链限速且不空耗连接。
	pfWorkers = 6
	pfPort    = "5247"
)

var (
	errBadRange      = errors.New("bad range")
	errAuthExpired   = errors.New("upstream auth expired")
	pfTokenOnce      sync.Once
	pfTokenVal       string
	pfAllowedPortOvr string // 仅供单测覆盖允许的 OpenList 端口
	pfMu             sync.Mutex
	pfStreams        = map[string]*pfStream{}
	pfSrv            *http.Server

	// 测试可注入钩子（生产默认走真实 OpenList 校验与 fs.Link）
	pfVerifyAccessFunc = verifyOpenListAccess
	pfResolveLinkFunc  = resolveQuarkLink

	pfClient = &http.Client{
		Timeout: 120 * time.Second,
		Transport: &http.Transport{
			DialContext: (&net.Dialer{
				Timeout:   10 * time.Second,
				KeepAlive: 60 * time.Second,
			}).DialContext,
			MaxIdleConns:          64,
			MaxIdleConnsPerHost:   pfWorkers * 2,
			IdleConnTimeout:       300 * time.Second,
			ExpectContinueTimeout: 0,
			DisableCompression:    true,
			// 强制 HTTP/1.1，避免 HTTP/2 复用单连接把并发压扁。
			ForceAttemptHTTP2: false,
			TLSNextProto:      map[string]func(string, *tls.Conn) http.RoundTripper{},
		},
	}
)

// GetPrefetchToken 返回当前进程随机生成的预读代理鉴权令牌。
func GetPrefetchToken() string {
	pfTokenOnce.Do(func() {
		var b [16]byte
		if _, err := rand.Read(b[:]); err != nil {
			// 极端退路：避免空令牌
			pfTokenVal = strconv.FormatInt(time.Now().UnixNano(), 16)
			return
		}
		pfTokenVal = hex.EncodeToString(b[:])
	})
	return pfTokenVal
}

func checkPrefetchToken(r *http.Request) bool {
	want := GetPrefetchToken()
	got := r.URL.Query().Get("tok")
	if got == "" {
		got = r.Header.Get("X-PF-Token")
	}
	if len(got) != len(want) {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(got), []byte(want)) == 1
}

func allowedOpenListPort() string {
	if pfAllowedPortOvr != "" {
		return pfAllowedPortOvr
	}
	if conf.Conf != nil && conf.Conf.Scheme.HttpPort > 0 {
		return strconv.Itoa(conf.Conf.Scheme.HttpPort)
	}
	return "5244"
}

// validatePlayTarget 仅放行本机 OpenList HTTP 端口的 /d/ 与 /p/ 路径，杜绝 SSRF。
func validatePlayTarget(raw string) (rawPath string, signParam string, ok bool) {
	u, err := url.Parse(raw)
	if err != nil {
		return "", "", false
	}
	if u.Scheme != "http" {
		return "", "", false
	}
	host := u.Hostname()
	if host != "127.0.0.1" && host != "localhost" {
		return "", "", false
	}
	port := u.Port()
	if port == "" {
		port = "80"
	}
	if port != allowedOpenListPort() {
		return "", "", false
	}
	switch {
	case strings.HasPrefix(u.Path, "/d/"):
		rawPath = utils.FixAndCleanPath(strings.TrimPrefix(u.Path, "/d"))
	case strings.HasPrefix(u.Path, "/p/"):
		rawPath = utils.FixAndCleanPath(strings.TrimPrefix(u.Path, "/p"))
	default:
		return "", "", false
	}
	if rawPath == "" || rawPath == "/" {
		return "", "", false
	}
	return rawPath, u.Query().Get("sign"), true
}

// verifyOpenListAccess 复用 OpenList 下载中间件的签名与目录密码规则，防止绕过鉴权直连 fs.Link。
func verifyOpenListAccess(rawPath, signParam string) error {
	meta, err := op.GetNearestMeta(rawPath)
	if err != nil && !errors.Is(pkgerrors.Cause(err), errs.MetaNotFound) {
		return err
	}
	needSign := false
	if setting.GetBool(conf.SignAll) || common.IsStorageSignEnabled(rawPath) {
		needSign = true
	} else if meta != nil && meta.Password != "" {
		if meta.PSub || common.MetaCoversPath(meta.Path, rawPath, false) {
			needSign = true
		}
	}
	if !needSign {
		return nil
	}
	return sign.Verify(rawPath, strings.TrimSuffix(signParam, "/"))
}

// parseByteRange 精确解析单段 HTTP Range 头，显式区分缺省 end 与 bytes=0-0。
func parseByteRange(rh string, total int64) (start, end int64, partial, hasEnd bool, err error) {
	if rh == "" {
		if total > 0 {
			return 0, total - 1, false, true, nil
		}
		return 0, 0, false, false, nil
	}
	eq := strings.IndexByte(rh, '=')
	if eq < 0 || !strings.EqualFold(strings.TrimSpace(rh[:eq]), "bytes") {
		return 0, 0, false, false, errBadRange
	}
	spec := strings.TrimSpace(rh[eq+1:])
	if comma := strings.IndexByte(spec, ','); comma >= 0 {
		spec = strings.TrimSpace(spec[:comma])
	}
	dash := strings.IndexByte(spec, '-')
	if dash < 0 {
		return 0, 0, false, false, errBadRange
	}
	a := strings.TrimSpace(spec[:dash])
	b := strings.TrimSpace(spec[dash+1:])
	if a == "" {
		// suffix-byte-range (bytes=-N)
		if b == "" || total <= 0 {
			return 0, 0, false, false, errBadRange
		}
		suffix, e := strconv.ParseInt(b, 10, 64)
		if e != nil || suffix <= 0 {
			return 0, 0, false, false, errBadRange
		}
		if suffix >= total {
			return 0, total - 1, true, true, nil
		}
		return total - suffix, total - 1, true, true, nil
	}
	sa, e1 := strconv.ParseInt(a, 10, 64)
	if e1 != nil || sa < 0 {
		return 0, 0, false, false, errBadRange
	}
	start = sa
	partial = true
	if b != "" {
		sb, e2 := strconv.ParseInt(b, 10, 64)
		if e2 != nil || sb < sa {
			return 0, 0, false, false, errBadRange
		}
		end = sb
		hasEnd = true
	}
	if total > 0 {
		if start >= total {
			return 0, 0, false, false, errBadRange
		}
		if !hasEnd || end >= total {
			end = total - 1
			hasEnd = true
		}
	}
	return start, end, partial, hasEnd, nil
}

// 最近若干次上游拉取的耗时，用来判断是"拉得慢"还是"根本没在拉"
var pfFetchStats struct {
	mu    sync.Mutex
	costs []int64 // 毫秒
	bytes int64
	since time.Time
	rate  float64 // MB/s，定期结算
}

func pfRecordFetch(ms int64) {
	pfFetchStats.mu.Lock()
	pfFetchStats.costs = append(pfFetchStats.costs, ms)
	if len(pfFetchStats.costs) > 30 {
		pfFetchStats.costs = pfFetchStats.costs[len(pfFetchStats.costs)-30:]
	}
	pfFetchStats.mu.Unlock()
}

func pfRecordBytes(n int) {
	st := &pfFetchStats
	st.mu.Lock()
	defer st.mu.Unlock()
	if st.since.IsZero() {
		st.since = time.Now()
	}
	st.bytes += int64(n)
	if el := time.Since(st.since); el >= 2*time.Second {
		st.rate = float64(st.bytes) / 1048576.0 / el.Seconds()
		st.bytes = 0
		st.since = time.Now()
	}
}

var pfStats struct {
	mu   sync.Mutex
	reqs []string
}

func pfNote(s string) {
	pfStats.mu.Lock()
	pfStats.reqs = append(pfStats.reqs, s)
	if len(pfStats.reqs) > 60 {
		pfStats.reqs = pfStats.reqs[len(pfStats.reqs)-60:]
	}
	pfStats.mu.Unlock()
}

type pfStream struct {
	rawPath     string
	fallbackURL string
	clean       bool

	ctx    context.Context
	cancel context.CancelFunc
	total  atomic.Int64

	mu          sync.Mutex
	upstream    string
	authHeader  http.Header
	lastRefresh time.Time
	chunks      map[int64][]byte        // 块索引 → 数据
	loading     map[int64]chan struct{} // 正在拉的块，读完 close
	order       []int64                 // 访问顺序，用于淘汰
	used        int64                   // chunks 里实际驻留的字节数
	readPos     int64                   // 当前顺序读位置，预读起点
	lastOff     int64                   // 上一次 read 的偏移
	lastN       int64                   // 上一次 read 的长度
	seqN        int64                   // 连续顺序读的次数，≥2 才更新 readPos
	gen         int64
	err         error
	stop        bool
	lastUse     time.Time
}

func cloneHeader(h http.Header) http.Header {
	if h == nil {
		return nil
	}
	return h.Clone()
}

func newPfStream(rawPath, fallbackURL, upstream string, authHeader http.Header, clean bool) *pfStream {
	ctx, cancel := context.WithCancel(context.Background())
	s := &pfStream{
		rawPath:     rawPath,
		fallbackURL: fallbackURL,
		upstream:    upstream,
		authHeader:  cloneHeader(authHeader),
		clean:       clean,
		ctx:         ctx,
		cancel:      cancel,
		chunks:      make(map[int64][]byte),
		loading:     make(map[int64]chan struct{}),
		lastUse:     time.Now(),
	}
	for i := 0; i < pfWorkers; i++ {
		go s.worker(i)
	}
	return s
}

func (s *pfStream) refreshDirectLink() {
	if s.rawPath == "" {
		return
	}
	s.mu.Lock()
	if s.stop || time.Since(s.lastRefresh) < 10*time.Second {
		s.mu.Unlock()
		return
	}
	s.lastRefresh = time.Now()
	fallback := s.fallbackURL
	s.mu.Unlock()

	resolvedURL, authHeader, ok := pfResolveLinkFunc(s.rawPath, fallback)
	if !ok {
		return
	}
	s.mu.Lock()
	if !s.stop {
		s.upstream = resolvedURL
		s.authHeader = cloneHeader(authHeader)
	}
	s.mu.Unlock()
}

func (s *pfStream) fetch(off, n int64) ([]byte, error) {
	t0 := time.Now()
	defer func() { pfRecordFetch(time.Since(t0).Milliseconds()) }()

	var lastErr error
	for attempt := 0; attempt < 3; attempt++ {
		if s.ctx.Err() != nil {
			return nil, errors.New("stream closed")
		}
		data, err := s.fetchOnce(off, n)
		if err == nil {
			return data, nil
		}
		lastErr = err
		if errors.Is(err, errAuthExpired) {
			s.refreshDirectLink()
		}
		if attempt < 2 {
			select {
			case <-s.ctx.Done():
				return nil, errors.New("stream closed")
			case <-time.After(time.Duration(150*(attempt+1)) * time.Millisecond):
			}
		}
	}
	return nil, lastErr
}

func (s *pfStream) fetchOnce(off, n int64) ([]byte, error) {
	ctx, cancel := context.WithTimeout(s.ctx, 20*time.Second)
	defer cancel()

	s.mu.Lock()
	upstream := s.upstream
	hdr := cloneHeader(s.authHeader)
	s.mu.Unlock()

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, upstream, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", off, off+n-1))
	for k, vs := range hdr {
		for _, v := range vs {
			req.Header.Add(k, v)
		}
	}
	resp, err := pfClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusForbidden || resp.StatusCode == http.StatusPreconditionFailed {
		return nil, fmt.Errorf("%w: status %d", errAuthExpired, resp.StatusCode)
	}
	if resp.StatusCode != http.StatusPartialContent && resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("upstream status %d", resp.StatusCode)
	}
	if cr := resp.Header.Get("Content-Range"); cr != "" {
		if i := strings.LastIndexByte(cr, '/'); i >= 0 && i+1 < len(cr) {
			if tot, e := strconv.ParseInt(strings.TrimSpace(cr[i+1:]), 10, 64); e == nil && tot > 0 {
				s.total.CompareAndSwap(0, tot)
			}
		}
	} else if resp.StatusCode == http.StatusOK && off == 0 && resp.ContentLength > 0 {
		s.total.CompareAndSwap(0, resp.ContentLength)
	}
	if resp.StatusCode == http.StatusOK && off > 0 {
		return nil, fmt.Errorf("upstream ignored range at %d", off)
	}
	want := n
	if tot := s.total.Load(); tot > 0 && off+want > tot {
		want = tot - off
	}
	if want <= 0 {
		return nil, io.EOF
	}
	buf := make([]byte, want)
	got, rerr := io.ReadFull(resp.Body, buf)
	if rerr != nil {
		// 小于 pfChunk 且上游返回 200 OK 无 Content-Range 的小文件，EOF 即文件真实长度
		if (errors.Is(rerr, io.ErrUnexpectedEOF) || errors.Is(rerr, io.EOF)) &&
			resp.StatusCode == http.StatusOK && off == 0 && got > 0 && s.total.Load() == 0 {
			s.total.CompareAndSwap(0, int64(got))
			buf = buf[:got]
		} else {
			return nil, fmt.Errorf("short read %d/%d @%d: %v", got, want, off, rerr)
		}
	}
	pfRecordBytes(len(buf))
	if s.clean && off == 0 && pfPatchEnabled {
		patchSubTracks(buf)
	}
	return buf, nil
}

// touchLocked 更新 LRU，优先清理落后 pfBehind 的已播块；若仍超过 pfMaxUsed，
// 严格按「先淘汰 readPos 之前的旧块 → 再淘汰最远的未来块」顺序回收，绝不误杀紧邻 readPos 前方的即将播放块。
func (s *pfStream) touchLocked(idx int64) {
	for i, v := range s.order {
		if v == idx {
			s.order = append(s.order[:i], s.order[i+1:]...)
			break
		}
	}
	s.order = append(s.order, idx)

	behindBytes := int64(pfBehind)
	// 第一遍：淘汰所有落后 readPos 超过 pfBehind 且非 loading 的已播块
	kept := s.order[:0]
	for _, old := range s.order {
		if old == idx {
			kept = append(kept, old)
			continue
		}
		if _, busy := s.loading[old]; busy {
			kept = append(kept, old)
			continue
		}
		oldStart := old * pfChunk
		if s.readPos > behindBytes && oldStart+pfChunk <= s.readPos-behindBytes {
			if d, ok := s.chunks[old]; ok {
				s.used -= int64(len(d))
				delete(s.chunks, old)
			}
			continue
		}
		kept = append(kept, old)
	}
	s.order = kept

	// 第二遍：硬上限兜底（pfMaxUsed）。
	// 绝不能按 LRU 队头直接删，否则刚刚播过的块（刚被 ensure touch）排在队尾，
	// 而提前预读好、马上要播的前方块反而排在队头被误杀，导致实时卡顿与反复重下！
	if s.used > pfMaxUsed {
		curIdx := s.readPos / pfChunk
		evictOne := func(target int64) bool {
			d, ok := s.chunks[target]
			if !ok {
				return false
			}
			s.used -= int64(len(d))
			delete(s.chunks, target)
			for i, v := range s.order {
				if v == target {
					s.order = append(s.order[:i], s.order[i+1:]...)
					break
				}
			}
			return true
		}

		// 2a. 先淘汰所有在 curIdx 之前的已播块（离 curIdx 最远即最小 idx 优先）
		for s.used > pfMaxUsed {
			best := int64(-1)
			for k := range s.chunks {
				if k == idx || k >= curIdx {
					continue
				}
				if _, busy := s.loading[k]; busy {
					continue
				}
				if best < 0 || k < best {
					best = k
				}
			}
			if best < 0 || !evictOne(best) {
				break
			}
		}

		// 2b. 若仍超限（如跳读），淘汰距离 curIdx 最远的未来块（最大 idx 优先），保护紧邻前方 8 块（32MB）
		for s.used > pfMaxUsed {
			best := int64(-1)
			for k := range s.chunks {
				if k == idx || (k >= curIdx && k < curIdx+8) {
					continue
				}
				if _, busy := s.loading[k]; busy {
					continue
				}
				if best < 0 || k > best {
					best = k
				}
			}
			if best < 0 || !evictOne(best) {
				break
			}
		}

		// 2c. 极端兜底：仅当所有非保护块都清空仍超限时，淘汰非 idx 最远块
		for s.used > pfMaxUsed {
			best := int64(-1)
			for k := range s.chunks {
				if k == idx {
					continue
				}
				if _, busy := s.loading[k]; busy {
					continue
				}
				if best < 0 || k > best {
					best = k
				}
			}
			if best < 0 || !evictOne(best) {
				break
			}
		}
	}
}

func (s *pfStream) chunkBounds(idx int64) (int64, int64) {
	start := idx * pfChunk
	end := start + pfChunk
	if tot := s.total.Load(); tot > 0 && end > tot {
		end = tot
	}
	return start, end
}

func (s *pfStream) loadChunk(idx int64, ch chan struct{}, gen int64) {
	start, end := s.chunkBounds(idx)
	data, err := s.fetch(start, end-start)

	s.mu.Lock()
	if !s.stop && s.gen == gen && err == nil {
		if old, ok := s.chunks[idx]; ok {
			s.used -= int64(len(old))
		}
		s.chunks[idx] = data
		s.used += int64(len(data))
		s.touchLocked(idx)
	}
	delete(s.loading, idx)
	s.mu.Unlock()
	close(ch)
}

func (s *pfStream) ensure(ctx context.Context, idx int64) ([]byte, error) {
	s.mu.Lock()
	if s.stop {
		s.mu.Unlock()
		return nil, errors.New("stream closed")
	}
	if d, ok := s.chunks[idx]; ok {
		s.touchLocked(idx)
		s.mu.Unlock()
		return d, nil
	}
	if ch, ok := s.loading[idx]; ok {
		s.mu.Unlock()
		select {
		case <-ch:
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-s.ctx.Done():
			return nil, errors.New("stream closed")
		}
		s.mu.Lock()
		d, ok2 := s.chunks[idx]
		e := s.err
		s.mu.Unlock()
		if ok2 {
			return d, nil
		}
		if e != nil {
			return nil, e
		}
		return nil, errors.New("chunk load failed")
	}
	ch := make(chan struct{})
	s.loading[idx] = ch
	gen := s.gen
	s.mu.Unlock()

	s.loadChunk(idx, ch, gen)

	s.mu.Lock()
	d, ok := s.chunks[idx]
	e := s.err
	s.mu.Unlock()
	if ok {
		return d, nil
	}
	if e != nil {
		return nil, e
	}
	return nil, errors.New("chunk load failed")
}

func (s *pfStream) worker(id int) {
	span := int64(pfWindow / pfChunk)
	if span < 1 {
		span = 1
	}
	for {
		s.mu.Lock()
		if s.stop {
			s.mu.Unlock()
			return
		}
		// 播放器关闭或长时间暂停后不再读流，此时继续预读纯属浪费流量：
		// 流只会在打开新片时被淘汰，关掉播放器后 worker 会把整个前向窗口下完。
		if time.Since(s.lastUse) > pfIdlePause {
			s.mu.Unlock()
			select {
			case <-s.ctx.Done():
				return
			case <-time.After(500 * time.Millisecond):
			}
			continue
		}
		first := s.readPos / pfChunk
		target := int64(-1)
		tot := s.total.Load()
		// 严格由近及远补齐缺块：优先把 readPos 紧邻前方填满，避免远端预读与实时播放争抢带宽。
		for k := int64(0); k < span; k++ {
			i := first + k
			if tot > 0 && i*pfChunk >= tot {
				break
			}
			if _, ok := s.chunks[i]; ok {
				continue
			}
			if _, ok := s.loading[i]; ok {
				continue
			}
			// 缓存已逼近硬上限且超过紧急区（前 8 块 = 32MB）时，暂停远端预读避免无意义抖动
			if k >= 8 && s.used+int64(len(s.loading))*pfChunk >= pfMaxUsed {
				break
			}
			target = i
			break
		}
		if target < 0 {
			s.mu.Unlock()
			select {
			case <-s.ctx.Done():
				return
			case <-time.After(40 * time.Millisecond):
			}
			continue
		}
		ch := make(chan struct{})
		s.loading[target] = ch
		gen := s.gen
		s.mu.Unlock()

		s.loadChunk(target, ch, gen)
	}
}

func (s *pfStream) read(ctx context.Context, off, n int64) ([]byte, error) {
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	s.mu.Lock()
	if s.stop {
		s.mu.Unlock()
		return nil, errors.New("stream closed")
	}
	s.lastUse = time.Now()
	if off == s.lastOff && s.seqN >= 1 {
		s.seqN++
		if s.seqN >= 2 {
			s.readPos = off
		}
	} else if off == s.lastOff+s.lastN {
		s.seqN++
		if s.seqN >= 2 {
			s.readPos = off
		}
	} else {
		s.seqN = 0
		if s.readPos > 0 && (off < s.readPos-pfWindow/2 || off > s.readPos+pfWindow/2) {
			s.gen++ // 作废在途旧位置的 worker 写回
			s.chunks = make(map[int64][]byte)
			s.order = s.order[:0]
			s.used = 0
			s.readPos = off
			s.seqN = 2
		}
	}
	s.lastOff = off
	s.lastN = n
	total := s.total.Load()
	s.mu.Unlock()

	if total > 0 && off+n > total {
		n = total - off
	}
	if n <= 0 {
		return nil, io.EOF
	}

	out := make([]byte, 0, n)
	pos := off
	end := off + n
	for pos < end {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		idx := pos / pfChunk
		d, err := s.ensure(ctx, idx)
		if err != nil {
			return nil, err
		}
		cstart, _ := s.chunkBounds(idx)
		if len(d) == 0 || cstart >= end {
			break
		}
		from := pos - cstart
		to := int64(len(d))
		if end-cstart < to {
			to = end - cstart
		}
		if from >= to {
			break
		}
		out = append(out, d[from:to]...)
		pos = cstart + to
	}
	return out, nil
}

// ---------- mkv 字幕轨屏蔽 ----------

func ebmlVint(b []byte, i int) (int, int, bool) {
	if i >= len(b) {
		return 0, 0, false
	}
	mask := byte(0x80)
	n := 1
	for n <= 8 && b[i]&mask == 0 {
		mask >>= 1
		n++
	}
	if n > 8 || i+n > len(b) {
		return 0, 0, false
	}
	v := int(b[i] & (mask - 1))
	for k := 1; k < n; k++ {
		v = v<<8 | int(b[i+k])
	}
	if v == (1<<(7*n))-1 {
		return 0, 0, false
	}
	return v, n, true
}

func ebmlIDLen(b []byte, i int) int {
	for n := 1; n <= 4; n++ {
		if i+n > len(b) {
			return 0
		}
		if b[i]&(0x80>>(n-1)) != 0 {
			return n
		}
	}
	return 0
}

func ebmlID(b []byte, i, n int) int {
	v := 0
	for k := 0; k < n; k++ {
		v = v<<8 | int(b[i+k])
	}
	return v
}

func patchSubTracks(buf []byte) {
	for i := 0; i+4 <= len(buf); i++ {
		if buf[i] != 0x16 || buf[i+1] != 0x54 || buf[i+2] != 0xAE || buf[i+3] != 0x6B {
			continue
		}
		size, sizeLen, ok := ebmlVint(buf, i+4)
		if !ok || size <= 0 || size > 1<<22 {
			continue
		}
		p := i + 4 + sizeLen
		end := p + size
		if end > len(buf) || p+2 > len(buf) || buf[p] != 0xAE {
			continue
		}
		for q := p; q < end-1; {
			il := ebmlIDLen(buf, q)
			if il == 0 {
				break
			}
			id := ebmlID(buf, q, il)
			sz, sl, ok2 := ebmlVint(buf, q+il)
			if !ok2 {
				break
			}
			body := q + il + sl
			if body+sz > end {
				break
			}
			if id == 0xAE {
				for t := body; t < body+sz-1; {
					cil := ebmlIDLen(buf, t)
					if cil == 0 {
						break
					}
					cid := ebmlID(buf, t, cil)
					cs, csl, ok3 := ebmlVint(buf, t+cil)
					if !ok3 {
						break
					}
					cb := t + cil + csl
					if cb+cs > body+sz {
						break
					}
					if cid == 0x83 && cs == 1 && buf[cb] == 0x11 {
						buf[cb] = 0x12
					}
					t = cb + cs
				}
			}
			q = body + sz
		}
	}
}

func (s *pfStream) close() {
	s.mu.Lock()
	s.stop = true
	s.gen++
	s.chunks = make(map[int64][]byte)
	s.order = nil
	s.used = 0
	s.mu.Unlock()
	s.cancel()
}

// resolveQuarkLink 通过 OpenList 内部 fs.Link 取直链与鉴权头。
func resolveQuarkLink(rawPath, fallbackURL string) (string, http.Header, bool) {
	if rawPath == "" {
		return fallbackURL, nil, false
	}
	link, _, err := fs.Link(context.Background(), rawPath, model.LinkArgs{
		Redirect: true,
	})
	if err != nil {
		println("[prefetch] resolveQuarkLink failed:", err.Error())
		return fallbackURL, nil, false
	}
	if link == nil || link.URL == "" {
		return fallbackURL, nil, false
	}
	hasCookie := link.Header != nil && link.Header.Get("Cookie") != ""
	hasReferer := link.Header != nil && link.Header.Get("Referer") != ""
	cdnHost := ""
	if pu, e := url.Parse(link.URL); e == nil {
		cdnHost = pu.Host
	}
	println("[prefetch] resolveQuarkLink OK host=", cdnHost, "cookie=", hasCookie, "referer=", hasReferer)
	return link.URL, link.Header, true
}

func pfGet(rawPath, fallbackURL string, clean bool) *pfStream {
	// 以稳定的 OpenList 逻辑路径为缓存 Key，避免 CDN 直链签名轮转导致整桶预读缓存失效
	key := rawPath
	if clean {
		key += "|clean"
	}

	pfMu.Lock()
	if s, ok := pfStreams[key]; ok {
		s.mu.Lock()
		s.lastUse = time.Now()
		s.mu.Unlock()
		pfMu.Unlock()
		return s
	}
	pfMu.Unlock()

	// 仅在新建流时解析一次直链（锁外执行避免阻塞其他请求）
	upstream := fallbackURL
	var authHeader http.Header
	if resolvedURL, hdr, ok := pfResolveLinkFunc(rawPath, fallbackURL); ok {
		upstream = resolvedURL
		authHeader = hdr
	}

	pfMu.Lock()
	defer pfMu.Unlock()
	if s, ok := pfStreams[key]; ok {
		s.mu.Lock()
		s.lastUse = time.Now()
		s.mu.Unlock()
		return s
	}
	// 只保留当前一部，淘汰旧流并立即释放缓存与取消在途请求
	if len(pfStreams) >= 1 {
		oldest := ""
		var t time.Time
		for k, v := range pfStreams {
			v.mu.Lock()
			lu := v.lastUse
			v.mu.Unlock()
			if oldest == "" || lu.Before(t) {
				oldest, t = k, lu
			}
		}
		if old, ok := pfStreams[oldest]; ok {
			old.close()
			delete(pfStreams, oldest)
		}
	}
	s := newPfStream(rawPath, fallbackURL, upstream, authHeader, clean)
	pfStreams[key] = s
	return s
}

func pfHandlePlay(w http.ResponseWriter, r *http.Request) {
	if !checkPrefetchToken(r) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	// r.URL.Query().Get("u") 已经做过一次 URL 解码，禁止二次解码破坏文件名中的 + / %
	raw := r.URL.Query().Get("u")
	if raw == "" {
		http.Error(w, "missing u", http.StatusBadRequest)
		return
	}
	rawPath, signParam, ok := validatePlayTarget(raw)
	if !ok {
		http.Error(w, "forbidden target", http.StatusForbidden)
		return
	}
	if err := pfVerifyAccessFunc(rawPath, signParam); err != nil {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}

	ctx := r.Context()
	s := pfGet(rawPath, raw, r.URL.Query().Get("clean") == "sub")
	total := s.total.Load()
	rh := r.Header.Get("Range")
	pfNote(fmt.Sprintf("REQ %s", rh))

	if total <= 0 {
		// 首次拉取第 0 块以确定文件总长
		if _, err := s.read(ctx, 0, pfChunk); err == nil {
			total = s.total.Load()
		}
	}

	start, end, partial, hasEnd, rerr := parseByteRange(rh, total)
	if rerr != nil {
		http.Error(w, "bad range", http.StatusRequestedRangeNotSatisfiable)
		return
	}
	if !hasEnd && total <= 0 {
		if partial {
			http.Error(w, "bad range", http.StatusRequestedRangeNotSatisfiable)
			return
		}
	}
	if hasEnd && (end < start || end-start == math.MaxInt64) {
		http.Error(w, "bad range", http.StatusRequestedRangeNotSatisfiable)
		return
	}

	const maxBuffered = 16 << 20
	if hasEnd && total > 0 {
		respLen := end - start + 1
		if respLen <= maxBuffered {
			var buf []byte
			var readErr error
			for attempt := 0; attempt < 20; attempt++ {
				if ctx.Err() != nil {
					return
				}
				buf, readErr = s.read(ctx, start, respLen)
				if readErr == nil && int64(len(buf)) == respLen {
					break
				}
				select {
				case <-ctx.Done():
					return
				case <-time.After(200 * time.Millisecond):
				}
			}
			if readErr != nil || int64(len(buf)) != respLen {
				pfNote(fmt.Sprintf("FAIL %s len=%d/%d err=%v", rh, len(buf), respLen, readErr))
				http.Error(w, "upstream read failed", http.StatusServiceUnavailable)
				return
			}
			h := w.Header()
			h.Set("Accept-Ranges", "bytes")
			h.Set("Content-Type", "application/octet-stream")
			h.Set("Content-Length", strconv.FormatInt(respLen, 10))
			if partial {
				h.Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, total))
				w.WriteHeader(http.StatusPartialContent)
			} else {
				w.WriteHeader(http.StatusOK)
			}
			_, _ = w.Write(buf)
			return
		}
	}

	// 超长请求（>16MB）或总长未知流走流式输出
	h := w.Header()
	h.Set("Accept-Ranges", "bytes")
	h.Set("Content-Type", "application/octet-stream")
	if partial && total > 0 && hasEnd {
		h.Set("Content-Length", strconv.FormatInt(end-start+1, 10))
		h.Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, total))
		w.WriteHeader(http.StatusPartialContent)
	} else if total > 0 {
		h.Set("Content-Length", strconv.FormatInt(total, 10))
		w.WriteHeader(http.StatusOK)
	} else {
		w.WriteHeader(http.StatusOK)
	}

	flusher, _ := w.(http.Flusher)
	pos := start
	const outStep = 512 << 10
	for total <= 0 || !hasEnd || pos <= end {
		if ctx.Err() != nil {
			return
		}
		n := int64(outStep)
		if hasEnd && pos+n-1 > end {
			n = end - pos + 1
		}
		if n <= 0 {
			return
		}
		var data []byte
		var err error
		for attempt := 0; attempt < 8; attempt++ {
			if ctx.Err() != nil {
				return
			}
			data, err = s.read(ctx, pos, n)
			if err == nil && len(data) > 0 {
				break
			}
			if errors.Is(err, io.EOF) {
				return
			}
			select {
			case <-ctx.Done():
				return
			case <-time.After(200 * time.Millisecond):
			}
		}
		if err != nil || len(data) == 0 {
			return
		}
		if _, werr := w.Write(data); werr != nil {
			return
		}
		if flusher != nil {
			flusher.Flush()
		}
		pos += int64(len(data))
	}
}

func newPrefetchMux() *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("/play", pfHandlePlay)
	mux.HandleFunc("/stream", func(w http.ResponseWriter, r *http.Request) {
		if !checkPrefetchToken(r) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		pfMu.Lock()
		for _, st := range pfStreams {
			st.mu.Lock()
			lo, hi := int64(-1), int64(-1)
			for k := range st.chunks {
				if lo < 0 || k < lo {
					lo = k
				}
				if k > hi {
					hi = k
				}
			}
			totMB := st.total.Load() / 1048576
			fmt.Fprintf(w, "readPos=%dMB cachedMB=%d 范围=[%d..%d]MB loading=%d total=%dMB usedMB=%d minMB=%d\n",
				st.readPos/1048576, st.used/1048576,
				lo*pfChunk/1048576, (hi+1)*pfChunk/1048576,
				len(st.loading), totMB,
				st.used/1048576, int64(pfWindow)/1048576)
			st.mu.Unlock()
		}
		pfMu.Unlock()

		pfFetchStats.mu.Lock()
		cs := append([]int64(nil), pfFetchStats.costs...)
		rate := pfFetchStats.rate
		pfFetchStats.mu.Unlock()
		fmt.Fprintf(w, "总吞吐 %.2f MB/s (并发 %d)\n", rate, pfWorkers)
		if len(cs) > 0 {
			var sum, mx, mn int64 = 0, 0, 1 << 30
			for _, c := range cs {
				sum += c
				if c > mx {
					mx = c
				}
				if c < mn {
					mn = c
				}
			}
			avg := sum / int64(len(cs))
			chunkMB := float64(pfChunk) / 1048576.0
			if avg > 0 {
				fmt.Fprintf(w, "\n上游单请求(%.0fMB): n=%d avg=%dms min=%dms max=%dms  => %.2f MB/s\n",
					chunkMB, len(cs), avg, mn, mx, chunkMB/(float64(avg)/1000.0))
			}
			fmt.Fprint(w, "recent: ")
			for _, c := range cs {
				fmt.Fprintf(w, "%d ", c)
			}
			fmt.Fprintln(w)
		}
	})
	mux.HandleFunc("/stats", func(w http.ResponseWriter, r *http.Request) {
		if !checkPrefetchToken(r) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		pfStats.mu.Lock()
		lines := append([]string(nil), pfStats.reqs...)
		pfStats.mu.Unlock()
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		for _, l := range lines {
			fmt.Fprintln(w, l)
		}
	})
	return mux
}

// StartPrefetchServer 起预读代理。
func StartPrefetchServer() {
	_ = GetPrefetchToken()
	srv := &http.Server{
		Addr:              "127.0.0.1:" + pfPort,
		Handler:           newPrefetchMux(),
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       0,
		WriteTimeout:      0,
	}
	pfMu.Lock()
	if pfSrv != nil {
		pfMu.Unlock()
		return
	}
	pfSrv = srv
	pfMu.Unlock()

	go func() {
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			println("[prefetch] listen failed:", err.Error())
		}
	}()
	println("[prefetch] listening on 127.0.0.1:" + pfPort)
}

// StopPrefetchServer 关闭预读代理并释放全部驻留缓存与工作协程。
func StopPrefetchServer() {
	pfMu.Lock()
	srv := pfSrv
	pfSrv = nil
	streams := pfStreams
	pfStreams = map[string]*pfStream{}
	pfMu.Unlock()

	for _, s := range streams {
		s.close()
	}
	if srv != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = srv.Shutdown(ctx)
	}
}
