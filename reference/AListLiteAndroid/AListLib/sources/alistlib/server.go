package alistlib

import (
	"context"
	"errors"
	"fmt"
	"github.com/OpenListTeam/OpenList/v4/alistlib/internal"
	"github.com/OpenListTeam/OpenList/v4/cmd"
	"github.com/OpenListTeam/OpenList/v4/cmd/flags"
	"github.com/OpenListTeam/OpenList/v4/internal/bootstrap"
	"github.com/OpenListTeam/OpenList/v4/internal/conf"
	"github.com/OpenListTeam/OpenList/v4/internal/db"
	"github.com/OpenListTeam/OpenList/v4/pkg/utils"
	"github.com/OpenListTeam/OpenList/v4/server"
	"github.com/gin-gonic/gin"
	log "github.com/sirupsen/logrus"
	"net"
	"net/http"
	"os"
	"strconv"
	"sync"
	"time"
)

type LogCallback interface {
	OnLog(level int16, msg string)
}

type Event interface {
	OnStartError(t string, err string)
	OnShutdown(t string)
}

var event Event
var logFormatter *internal.MyFormatter

func Init(e Event, cb LogCallback) error {
	event = e
	cmd.Init()
	logFormatter = &internal.MyFormatter{
		OnLog: cb.OnLog,
	}
	if utils.Log == nil {
		return errors.New("utils.log is nil")
	} else {
		utils.Log.SetFormatter(logFormatter)
	}
	return nil
}

var (
	srvMu                    sync.Mutex
	httpSrv, httpsSrv, unixSrv *http.Server
)

func notifyStartError(t string, err error) {
	utils.Log.Errorf("failed to start %s: %s", t, err.Error())
	if event != nil {
		event.OnStartError(t, err.Error())
	}
}

func IsRunning(t string) bool {
	srvMu.Lock()
	defer srvMu.Unlock()
	switch t {
	case "http":
		return httpSrv != nil
	case "https":
		return httpsSrv != nil
	case "unix":
		return unixSrv != nil
	}
	return httpSrv != nil && httpsSrv != nil && unixSrv != nil
}

// Start starts the server
func Start() {
	if conf.Conf.DelayedStart != 0 {
		utils.Log.Infof("delayed start for %d seconds", conf.Conf.DelayedStart)
		time.Sleep(time.Duration(conf.Conf.DelayedStart) * time.Second)
	}
	bootstrap.InitOfflineDownloadTools()
	bootstrap.LoadStorages()
	bootstrap.InitTaskManager()
	if !flags.Debug && !flags.Dev {
		gin.SetMode(gin.ReleaseMode)
	}
	r := gin.New()
	r.Use(gin.LoggerWithWriter(log.StandardLogger().Out), gin.RecoveryWithWriter(log.StandardLogger().Out))
	server.Init(r)
	if conf.Conf.Scheme.HttpPort != -1 {
		httpBase := fmt.Sprintf("%s:%d", conf.Conf.Scheme.Address, conf.Conf.Scheme.HttpPort)
		utils.Log.Infof("start HTTP server @ %s", httpBase)
		srv := &http.Server{Addr: httpBase, Handler: r, ReadHeaderTimeout: 15 * time.Second}
		srvMu.Lock()
		httpSrv = srv
		srvMu.Unlock()
		go func() {
			err := srv.ListenAndServe()
			if err != nil && !errors.Is(err, http.ErrServerClosed) {
				srvMu.Lock()
				if httpSrv == srv {
					httpSrv = nil
				}
				srvMu.Unlock()
				notifyStartError("http", err)
			}
		}()
	}
	if conf.Conf.Scheme.HttpsPort != -1 {
		httpsBase := fmt.Sprintf("%s:%d", conf.Conf.Scheme.Address, conf.Conf.Scheme.HttpsPort)
		utils.Log.Infof("start HTTPS server @ %s", httpsBase)
		srv := &http.Server{Addr: httpsBase, Handler: r, ReadHeaderTimeout: 15 * time.Second}
		srvMu.Lock()
		httpsSrv = srv
		srvMu.Unlock()
		go func() {
			err := srv.ListenAndServeTLS(conf.Conf.Scheme.CertFile, conf.Conf.Scheme.KeyFile)
			if err != nil && !errors.Is(err, http.ErrServerClosed) {
				srvMu.Lock()
				if httpsSrv == srv {
					httpsSrv = nil
				}
				srvMu.Unlock()
				notifyStartError("https", err)
			}
		}()
	}
	if conf.Conf.Scheme.UnixFile != "" {
		utils.Log.Infof("start unix server @ %s", conf.Conf.Scheme.UnixFile)
		srv := &http.Server{Handler: r, ReadHeaderTimeout: 15 * time.Second}
		srvMu.Lock()
		unixSrv = srv
		srvMu.Unlock()
		go func() {
			listener, err := net.Listen("unix", conf.Conf.Scheme.UnixFile)
			if err != nil {
				srvMu.Lock()
				if unixSrv == srv {
					unixSrv = nil
				}
				srvMu.Unlock()
				notifyStartError("unix", err)
				return
			}
			// set socket file permission
			mode, err := strconv.ParseUint(conf.Conf.Scheme.UnixFilePerm, 8, 32)
			if err != nil {
				utils.Log.Errorf("failed to parse socket file permission: %+v", err)
			} else {
				err = os.Chmod(conf.Conf.Scheme.UnixFile, os.FileMode(mode))
				if err != nil {
					utils.Log.Errorf("failed to chmod socket file: %+v", err)
				}
			}
			err = srv.Serve(listener)
			if err != nil && !errors.Is(err, http.ErrServerClosed) {
				srvMu.Lock()
				if unixSrv == srv {
					unixSrv = nil
				}
				srvMu.Unlock()
				notifyStartError("unix", err)
			}
		}()
	}
}

func Release() {
	db.Close()
}

// Shutdown timeout毫秒
func Shutdown(timeout int64) (err error) {
	timeoutDuration := time.Duration(timeout) * time.Millisecond
	utils.Log.Println("Shutdown server...")
	srvMu.Lock()
	h, hs, u := httpSrv, httpsSrv, unixSrv
	httpSrv, httpsSrv, unixSrv = nil, nil, nil
	srvMu.Unlock()

	var firstErr error
	if h != nil {
		if e := shutdown(h, timeoutDuration); e != nil && firstErr == nil {
			firstErr = e
		}
		utils.Log.Println("Server HTTP Shutdown")
	}
	if hs != nil {
		if e := shutdown(hs, timeoutDuration); e != nil && firstErr == nil {
			firstErr = e
		}
		utils.Log.Println("Server HTTPS Shutdown")
	}
	if u != nil {
		if e := shutdown(u, timeoutDuration); e != nil && firstErr == nil {
			firstErr = e
		}
		utils.Log.Println("Server UNIX Shutdown")
	}
	Release()
	return firstErr
}

func shutdown(srv *http.Server, timeout time.Duration) error {
	if srv == nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	return srv.Shutdown(ctx)
}
