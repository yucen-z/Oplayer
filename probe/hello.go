package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"unsafe"
)

var (
	mu       sync.Mutex
	srv      *http.Server
	pingHits int64
)

//export HeGoAdd
func HeGoAdd(a, b C.int) C.int {
	return a + b
}

// HeGoPing 起来一堆 goroutine 再收敛，验证调度器和 runtime 初始化是否正常。
//
//export HeGoPing
func HeGoPing(n C.int) C.int {
	total := int(n)
	if total <= 0 {
		total = 64
	}
	var sum int64
	var wg sync.WaitGroup
	wg.Add(total)
	for i := 0; i < total; i++ {
		go func(i int) {
			defer wg.Done()
			atomic.AddInt64(&sum, int64(i))
		}(i)
	}
	wg.Wait()
	atomic.StoreInt64(&pingHits, sum)
	return C.int(sum % 1000)
}

// HeGoStartHTTP 在 0.0.0.0:port 起一个响应 /ping 的服务。
// 返回 0 表示监听成功，非 0 是失败码（1=已有实例 2=Listen 失败）。
//
//export HeGoStartHTTP
func HeGoStartHTTP(port C.int) C.int {
	mu.Lock()
	defer mu.Unlock()
	if srv != nil {
		return 1
	}
	addr := fmt.Sprintf("0.0.0.0:%d", int(port))
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return 2
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/ping", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprintf(w, `{"ok":true,"hits":%d}`, atomic.LoadInt64(&pingHits))
	})
	s := &http.Server{Handler: mux}
	srv = s
	go func() {
		_ = s.Serve(ln)
	}()
	return 0
}

//export HeGoStopHTTP
func HeGoStopHTTP() C.int {
	mu.Lock()
	defer mu.Unlock()
	if srv == nil {
		return 1
	}
	_ = srv.Close()
	srv = nil
	return 0
}

// HeGoReadFile 往沙箱目录写一个文件再读回，返回读到的字节数，负数为错误码。
//
//export HeGoReadFile
func HeGoReadFile(dir *C.char) C.int {
	if dir == nil {
		return -1
	}
	d := C.GoString(dir)
	p := filepath.Join(d, "hego_probe.txt")
	payload := []byte("harmonyos-probe-ok")
	if err := os.WriteFile(p, payload, 0o644); err != nil {
		return -2
	}
	got, err := os.ReadFile(p)
	if err != nil {
		return -3
	}
	return C.int(len(got))
}

// HeGoVersion 返回 runtime 版本字符串，方便日志里对版本。
//
//export HeGoVersion
func HeGoVersion() *C.char {
	return C.CString("go-probe/1.0")
}

//export HeGoFree
func HeGoFree(p *C.char) {
	C.free(unsafe.Pointer(p))
}

func main() {}
