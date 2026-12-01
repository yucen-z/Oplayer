//go:build restart_it

// 集成测试：同一进程内 启动 → 停止 → 启动，复现“内核重启无效、必须杀后台”的问题。
// 会真实监听 127.0.0.1:5244，因此用 build tag 隔离，默认不跑：
//   go test -tags restart_it -run TestRestartInProcess -v ./ohoslib
package main

import (
	"fmt"
	"net/http"
	"testing"
	"time"
)

func waitHTTP(t *testing.T, want bool, timeout time.Duration) bool {
	t.Helper()
	deadline := time.Now().Add(timeout)
	c := &http.Client{Timeout: 800 * time.Millisecond}
	for time.Now().Before(deadline) {
		resp, err := c.Get("http://127.0.0.1:5244/api/public/settings")
		up := err == nil && resp.StatusCode == 200
		if resp != nil {
			resp.Body.Close()
		}
		if up == want {
			return true
		}
		time.Sleep(200 * time.Millisecond)
	}
	return false
}

func TestRestartInProcess(t *testing.T) {
	dir := t.TempDir()
	for round := 1; round <= 3; round++ {
		t.Logf("round %d: start", round)
		if r := startForTest(dir); r != 0 {
			t.Fatalf("round %d: start returned %d", round, r)
		}
		if !waitHTTP(t, true, 20*time.Second) {
			t.Fatalf("round %d: service never became reachable after start", round)
		}
		t.Logf("round %d: up, stopping", round)
		if r := OpenListStop(); r != 0 {
			t.Logf("round %d: stop returned %d", round, r)
		}
		if !waitHTTP(t, false, 10*time.Second) {
			t.Fatalf("round %d: service still reachable after stop", round)
		}
	}
	fmt.Println("restart ok")
}
