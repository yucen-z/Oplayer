package main

import (
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/OpenListTeam/OpenList/v4/alistlib"
	"github.com/OpenListTeam/OpenList/v4/internal/conf"
	"github.com/OpenListTeam/OpenList/v4/ohosdns"
)

type dbgEvent struct{}

func (dbgEvent) OnStartError(t string, err string) { println("[event] start error:", t, err) }
func (dbgEvent) OnShutdown(t string)               { println("[event] shutdown:", t) }

type dbgLog struct{}

func (dbgLog) OnLog(level int16, msg string) { println("[log]", msg) }

func main() {
	dir := "/tmp/openlist"
	if len(os.Args) > 1 {
		dir = os.Args[1]
	}
	println("[dbg] data dir:", dir)
	ohosdns.EnsureResolver()
	alistlib.SetConfigData(dir)
	alistlib.SetConfigLogStd(true)
	if err := alistlib.Init(dbgEvent{}, dbgLog{}); err != nil {
		println("[dbg] init failed:", err.Error())
		os.Exit(2)
	}
	if conf.Conf != nil {
		conf.Conf.Scheme.Address = "127.0.0.1"
	}
	println("[dbg] init ok, starting")
	go alistlib.Start()
	time.Sleep(3 * time.Second)
	println("[dbg] isRunning(http) =", alistlib.IsRunning("http"))

	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGINT, syscall.SIGTERM)
	select {
	case <-sig:
	case <-time.After(60 * time.Second):
	}
	_ = alistlib.Shutdown(3000)
}
