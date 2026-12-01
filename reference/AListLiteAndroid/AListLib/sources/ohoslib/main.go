package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"fmt"
	"net"
	"sync"
	"time"
	"unsafe"

	// 必须排在最前：先补 os.Args，再让 pflag 之类的包级 init 跑。
	_ "github.com/OpenListTeam/OpenList/v4/ohosfix"

	"github.com/OpenListTeam/OpenList/v4/alistlib"
	"github.com/OpenListTeam/OpenList/v4/internal/conf"
	"github.com/OpenListTeam/OpenList/v4/internal/op"
	"github.com/OpenListTeam/OpenList/v4/ohosdns"
)

// 鸿蒙侧只做最小闭环：初始化（指定 data 目录）→ 启动 → 停止。
// 后续再加存储挂载、密码设置等。

var (
	mu        sync.Mutex
	started   bool
	startDone chan struct{}
	logRing   []string
	logMu     sync.Mutex
)

type ohosEvent struct{}

func (ohosEvent) OnStartError(t string, err string) {
	println("[openlist] start error:", t, err)
}

func (ohosEvent) OnShutdown(t string) {
	println("[openlist] shutdown:", t)
}

type ohosLog struct{}

func (ohosLog) OnLog(level int16, msg string) {
	println("[openlist]", msg)
	logMu.Lock()
	if len(logRing) > 200 {
		logRing = logRing[len(logRing)-200:]
	}
	logRing = append(logRing, msg)
	logMu.Unlock()
}

//export OpenListStart
func OpenListStart(dataDir *C.char) C.int {
	if dataDir == nil {
		return -1
	}
	return C.int(openListStartGo(C.GoString(dataDir)))
}

func openListStartGo(dataDir string) int {
	mu.Lock()
	defer mu.Unlock()
	if started {
		return 1
	}
	ohosdns.EnsureResolver()
	alistlib.SetConfigData(dataDir)
	alistlib.SetConfigLogStd(true)
	if err := alistlib.Init(ohosEvent{}, ohosLog{}); err != nil {
		println("[openlist] init failed:", err.Error())
		return -2
	}
	// 安全加固：仅监听本地回环，禁止局域网其他设备未鉴权访问个人网盘；同时收紧 CORS 来源。
	if conf.Conf != nil {
		conf.Conf.Scheme.Address = "127.0.0.1"
		port := conf.Conf.Scheme.HttpPort
		if port <= 0 {
			port = 5244
		}
		conf.Conf.Cors.AllowOrigins = []string{
			fmt.Sprintf("http://127.0.0.1:%d", port),
			fmt.Sprintf("http://localhost:%d", port),
		}
	}
	done := make(chan struct{})
	startDone = done
	go func() {
		defer close(done)
		alistlib.Start()
	}()
	// 预读代理：AVPlayer 一次只取 2MB，AList 每次 Range 有 ~400ms 回源开销，
	// 有效带宽贴着码率就会周期缓冲。这层用多连接预读抹掉那个开销。
	StartPrefetchServer()
	started = true
	return 0
}

//export OpenListStop
func OpenListStop() C.int {
	mu.Lock()
	if !started {
		mu.Unlock()
		return 1
	}
	done := startDone
	started = false
	mu.Unlock()

	// 等待 Start() 完成 httpSrv 赋值，避免启动与关闭竞态导致服务残留
	if done != nil {
		select {
		case <-done:
		case <-time.After(3 * time.Second):
		}
	}
	StopPrefetchServer()
	err := alistlib.Shutdown(3000)
	resetProcessState()
	if err != nil {
		println("[openlist] shutdown error:", err.Error())
		return -1
	}
	return 0
}

// resetProcessState 清掉跨“停止→启动”残留在进程里的状态。
// c-shared 库不会随停止卸载，这些全局量不清的话，重启后仍沿用坏掉的状态，只能杀后台恢复：
//   - 已挂载存储的驱动实例（含过期 token、后台刷新协程），重启时只会被覆盖不会被 Drop
//   - 30 分钟的直链/目录缓存，会继续返回失效的 CDN 链接
//   - “存储已加载”信号只能关闭一次，不重置的话第二次启动不再等待存储加载
//   - DNS 负缓存，断网期间写入的失败结果在恢复后仍生效
func resetProcessState() {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	for _, d := range op.GetAllStorages() {
		if err := d.Drop(ctx); err != nil {
			println("[openlist] drop storage failed:", d.GetStorage().MountPath, err.Error())
		}
	}
	op.ClearStorages()
	op.Cache.ClearAll()
	conf.ResetStoragesLoadSignal()
	ohosdns.FlushCache()
}

//export OpenListIsRunning
func OpenListIsRunning() C.int {
	// 直接探端口，比 alistlib.IsRunning 可靠：
	// Start() 是异步的，内部 httpSrv 赋值时机早于真正可服务。
	port := 5244
	if conf.Conf != nil && conf.Conf.Scheme.HttpPort > 0 {
		port = conf.Conf.Scheme.HttpPort
	}
	c, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), 300*time.Millisecond)
	if err != nil {
		return 0
	}
	_ = c.Close()
	return 1
}

//export OpenListVersion
func OpenListVersion() *C.char {
	return C.CString("openlist-ohos/0.2")
}

//export OpenListPrefetchToken
func OpenListPrefetchToken() *C.char {
	return C.CString(GetPrefetchToken())
}

//export OpenListFree
func OpenListFree(s *C.char) {
	if s != nil {
		C.free(unsafe.Pointer(s))
	}
}

func main() {}
