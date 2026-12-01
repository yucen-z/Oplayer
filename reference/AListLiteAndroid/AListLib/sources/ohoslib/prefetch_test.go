package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"sync/atomic"
	"testing"
)

func TestValidatePlayTarget_SSRFBlocked(t *testing.T) {
	oldPort := pfAllowedPortOvr
	pfAllowedPortOvr = "5244"
	defer func() { pfAllowedPortOvr = oldPort }()

	allowed := []struct {
		raw      string
		wantPath string
		wantSign string
	}{
		{"http://127.0.0.1:5244/p/movies/a+b%20c.mp4?sign=abc:123", "/movies/a+b c.mp4", "abc:123"},
		{"http://localhost:5244/d/dir/ep01.mkv", "/dir/ep01.mkv", ""},
	}
	for _, tc := range allowed {
		p, s, ok := validatePlayTarget(tc.raw)
		if !ok || p != tc.wantPath || s != tc.wantSign {
			t.Fatalf("validatePlayTarget(%q) = (%q, %q, %v), want (%q, %q, true)",
				tc.raw, p, s, ok, tc.wantPath, tc.wantSign)
		}
	}

	blocked := []string{
		"http://169.254.169.254/latest/meta-data/",
		"https://127.0.0.1:5244/p/file.mp4",
		"http://127.0.0.1:9000/p/secret",
		"http://127.0.0.1:5244/api/admin/user/list",
		"http://evil.com/d/movie.mp4",
		"file:///etc/passwd",
		"http://127.0.0.1:5244/p/",
	}
	for _, raw := range blocked {
		if _, _, ok := validatePlayTarget(raw); ok {
			t.Fatalf("expected SSRF/invalid target %q to be blocked", raw)
		}
	}
}

func TestParseByteRange(t *testing.T) {
	// bytes=0-0 必须精准返回 1 字节，不能退化成整个文件
	st, en, partial, hasEnd, err := parseByteRange("bytes=0-0", 1000)
	if err != nil || !partial || !hasEnd || st != 0 || en != 0 {
		t.Fatalf("bytes=0-0 got (%d,%d,%v,%v,%v), want (0,0,true,true,nil)", st, en, partial, hasEnd, err)
	}

	// 开区间 bytes=100-
	st, en, partial, hasEnd, err = parseByteRange("bytes=100-", 1000)
	if err != nil || !partial || !hasEnd || st != 100 || en != 999 {
		t.Fatalf("bytes=100- got (%d,%d,%v,%v,%v), want (100,999,true,true,nil)", st, en, partial, hasEnd, err)
	}

	// 超出文件尾部的 end 自动截断到 total-1
	st, en, partial, hasEnd, err = parseByteRange("bytes=500-999999999999", 1000)
	if err != nil || st != 500 || en != 999 {
		t.Fatalf("clamped range got (%d,%d,%v)", st, en, err)
	}

	// 非法 Range 必须拒绝
	badRanges := []string{
		"bytes=10-abc",
		"bytes=10--5",
		"bytes=200-100",
		"bytes=1000-1001",
		"items=0-10",
		"bytes=-10-20",
	}
	for _, rh := range badRanges {
		if _, _, _, _, err := parseByteRange(rh, 1000); err == nil {
			t.Fatalf("expected bad range %q to fail", rh)
		}
	}
}

func TestPrefetchHandler_AuthRangeSmallFileAndPlusFilename(t *testing.T) {
	payload := bytes.Repeat([]byte("0123456789ABCDEF"), 1024) // 16 KiB (< pfChunk)
	var hits atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		// 模拟上游对含 + 的路径校验：如果代理做了二次解码，+ 会变成空格导致 404
		if r.URL.Path != "/p/a+b.mp4" {
			http.Error(w, "wrong path: "+r.URL.Path, http.StatusNotFound)
			return
		}
		// 模拟返回 200 OK 且不带 Content-Range 的小文件
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(payload)
	}))
	defer upstream.Close()

	u, _ := url.Parse(upstream.URL)
	oldPort := pfAllowedPortOvr
	oldVerify := pfVerifyAccessFunc
	oldResolve := pfResolveLinkFunc
	pfAllowedPortOvr = u.Port()
	pfVerifyAccessFunc = func(rawPath, signParam string) error {
		if signParam != "goodsig" {
			return errors.New("invalid sign")
		}
		return nil
	}
	pfResolveLinkFunc = func(rawPath, fallbackURL string) (string, http.Header, bool) {
		return fallbackURL, nil, false
	}
	defer func() {
		pfAllowedPortOvr = oldPort
		pfVerifyAccessFunc = oldVerify
		pfResolveLinkFunc = oldResolve
		StopPrefetchServer()
	}()

	mux := newPrefetchMux()
	tok := GetPrefetchToken()
	target := upstream.URL + "/p/a+b.mp4?sign=goodsig"

	// 1. 缺 tok 返回 401
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/play?u="+url.QueryEscape(target), nil)
	mux.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("missing tok status = %d, want 401", rec.Code)
	}

	// 2. 错 sign 返回 401
	rec = httptest.NewRecorder()
	badTarget := upstream.URL + "/p/a+b.mp4?sign=badsig"
	req = httptest.NewRequest(http.MethodGet, "/play?tok="+tok+"&u="+url.QueryEscape(badTarget), nil)
	mux.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("bad sign status = %d, want 401", rec.Code)
	}

	// 3. bytes=0-0 只返回 1 字节，且带 + 的文件名保持完好，小文件 200 OK 不报 short read
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "/play?tok="+tok+"&u="+url.QueryEscape(target), nil)
	req.Header.Set("Range", "bytes=0-0")
	mux.ServeHTTP(rec, req)
	if rec.Code != http.StatusPartialContent {
		t.Fatalf("bytes=0-0 status = %d, body=%q", rec.Code, rec.Body.String())
	}
	if rec.Body.Len() != 1 || rec.Body.Bytes()[0] != '0' {
		t.Fatalf("bytes=0-0 len=%d body=%q, want 1 byte '0'", rec.Body.Len(), rec.Body.String())
	}
	wantCR := fmt.Sprintf("bytes 0-0/%d", len(payload))
	if got := rec.Header().Get("Content-Range"); got != wantCR {
		t.Fatalf("Content-Range = %q, want %q", got, wantCR)
	}
	if got := rec.Header().Get("Content-Length"); got != strconv.Itoa(1) {
		t.Fatalf("Content-Length = %q, want 1", got)
	}

	// 4. 取消 context 不会挂死
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "/play?tok="+tok+"&u="+url.QueryEscape(target), nil).WithContext(ctx)
	req.Header.Set("Range", "bytes=0-15")
	mux.ServeHTTP(rec, req)
	if rec.Body.Len() != 0 {
		t.Fatalf("canceled request should not write body, got %d bytes", rec.Body.Len())
	}
}

func TestTouchLocked_EnforcesHardCap(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s := &pfStream{
		ctx:     ctx,
		cancel:  cancel,
		chunks:  make(map[int64][]byte),
		loading: make(map[int64]chan struct{}),
	}
	// 插入超过 pfMaxUsed 的块（即便 readPos == 0 处于窗口内，硬上限也必须淘汰旧块）
	totalBlocks := int64(pfMaxUsed/pfChunk) + 10
	s.mu.Lock()
	for i := int64(0); i < totalBlocks; i++ {
		b := make([]byte, pfChunk)
		s.chunks[i] = b
		s.used += int64(len(b))
		s.touchLocked(i)
	}
	used := s.used
	s.mu.Unlock()
	if used > pfMaxUsed {
		t.Fatalf("used=%d exceeds pfMaxUsed=%d", used, pfMaxUsed)
	}
	if _, err := io.ReadAll(bytes.NewReader(nil)); err != nil {
		t.Fatal(err)
	}
}

func TestTouchLocked_PrioritizesBehindBeforeAhead(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	curIdx := int64(1056) // ~4224 MB
	s := &pfStream{
		ctx:     ctx,
		cancel:  cancel,
		readPos: curIdx * pfChunk,
		chunks:  make(map[int64][]byte),
		loading: make(map[int64]chan struct{}),
	}
	s.mu.Lock()
	// 先放入已提前预读好的前方块 [curIdx .. curIdx+63]（在 LRU 队头，最老）
	for i := curIdx; i < curIdx+64; i++ {
		s.chunks[i] = make([]byte, pfChunk)
		s.used += pfChunk
		s.touchLocked(i)
	}
	// 再模拟 AVPlayer 刚刚读过 curIdx 之前的 20 块（排在 LRU 队尾，最新），把总占用顶超 pfMaxUsed
	for i := curIdx - 20; i < curIdx; i++ {
		s.chunks[i] = make([]byte, pfChunk)
		s.used += pfChunk
		s.touchLocked(i)
	}
	// 最后再写入一个远端新块触发二次回收
	far := curIdx + 64
	s.chunks[far] = make([]byte, pfChunk)
	s.used += pfChunk
	s.touchLocked(far)
	s.mu.Unlock()

	if s.used > pfMaxUsed {
		t.Fatalf("s.used=%d exceeds pfMaxUsed=%d", s.used, pfMaxUsed)
	}
	// 紧邻 readPos 前方的 8 块（32MB）绝不可被误杀
	for i := curIdx; i < curIdx+8; i++ {
		if _, ok := s.chunks[i]; !ok {
			t.Fatalf("upcoming chunk %d immediately ahead of readPos (%d) was wrongly evicted", i, curIdx)
		}
	}
	// 最早的已播旧块应当已被淘汰
	if _, ok := s.chunks[curIdx-20]; ok {
		t.Fatalf("stale chunk %d behind readPos should have been evicted", curIdx-20)
	}
}
