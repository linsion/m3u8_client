//go:build mydouyin_web && ios

package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"net"
	"net/http"
	"path/filepath"
	"sync"
	"time"
	"unsafe"

	"douyin/internal/core"
	"douyin/internal/netproxy"
	"douyin/internal/plugin"
	"douyin/internal/securestore"
	"douyin/internal/webclient"
)

var (
	iosMu     sync.Mutex
	iosServer *http.Server
	iosEngine *core.Core
	iosCancel context.CancelFunc
	iosAddr   string
)

//export MyDouyinStartLocal
func MyDouyinStartLocal(addrC *C.char, dataDirC *C.char, passwordC *C.char, proxyC *C.char) *C.char {
	addr := C.GoString(addrC)
	dataDir := C.GoString(dataDirC)
	password := C.GoString(passwordC)
	proxy := C.GoString(proxyC)

	if addr == "" {
		addr = "127.0.0.1:18081"
	}
	if _, err := netproxy.Parse(proxy); err != nil {
		return C.CString("invalid proxy URL")
	}

	iosMu.Lock()
	defer iosMu.Unlock()

	if iosServer != nil {
		stopLocked()
	}

	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return C.CString(err.Error())
	}

	sealer, err := securestore.Default()
	if err != nil {
		_ = ln.Close()
		return C.CString(err.Error())
	}
	securestore.Use(sealer)

	ctx, cancel := context.WithCancel(context.Background())
	engine, err := core.Start(dataDir, filepath.Join(dataDir, "cache"), core.Config{
		DeviceName:      "MyDouyin iOS",
		AppVersion:      webclient.Version,
		Platform:        plugin.PlatformWeb,
		HostVersion:     webclient.Version,
		SystemProxy:     proxy,
		EnableRemoteWeb: false,
	})
	if err != nil {
		cancel()
		_ = ln.Close()
		return C.CString(err.Error())
	}

	srv := &http.Server{
		Handler:           webclient.New(engine.Info(), password),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       90 * time.Second,
		BaseContext:       func(net.Listener) context.Context { return ctx },
	}
	iosServer = srv
	iosEngine = engine
	iosCancel = cancel
	iosAddr = ln.Addr().String()

	go func() {
		_ = srv.Serve(ln)
	}()
	return C.CString("")
}

func stopLocked() {
	if iosCancel != nil {
		iosCancel()
		iosCancel = nil
	}
	if iosServer != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		_ = iosServer.Shutdown(ctx)
		_ = iosServer.Close()
		cancel()
		iosServer = nil
	}
	if iosEngine != nil {
		_ = iosEngine.Close()
		iosEngine = nil
	}
	iosAddr = ""
}

//export MyDouyinStopLocal
func MyDouyinStopLocal() {
	iosMu.Lock()
	defer iosMu.Unlock()
	stopLocked()
}

//export MyDouyinIsRunning
func MyDouyinIsRunning() C.int {
	iosMu.Lock()
	defer iosMu.Unlock()
	if iosServer != nil {
		return 1
	}
	return 0
}

//export MyDouyinFreeString
func MyDouyinFreeString(s *C.char) {
	if s != nil {
		C.free(unsafe.Pointer(s))
	}
}

func main() {}
