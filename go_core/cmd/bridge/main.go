package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"sync"
	"time"
	"unsafe"

	"github.com/pveclient/go_core/internal/server"
)

var (
	instanceMu sync.Mutex
	instance   *server.BridgeServer
)

//export PveBridgeStart
func PveBridgeStart(configJSON *C.char) *C.char {
	instanceMu.Lock()
	defer instanceMu.Unlock()

	var cfg server.Config
	if configJSON != nil {
		raw := C.GoString(configJSON)
		if raw != "" {
			if err := json.Unmarshal([]byte(raw), &cfg); err != nil {
				return marshalC(server.StartInfo{Error: "invalid config json: " + err.Error()})
			}
		}
	}

	if instance != nil {
		return marshalC(server.StartInfo{
			Port:  instance.Port(),
			Token: instance.Token(),
		})
	}

	srv, err := server.New(cfg)
	if err != nil {
		return marshalC(server.StartInfo{Error: err.Error()})
	}

	info, err := srv.Start(cfg.BindAddr)
	if err != nil {
		return marshalC(server.StartInfo{Error: err.Error()})
	}

	instance = srv
	return marshalC(info)
}

//export PveBridgeStop
func PveBridgeStop() {
	instanceMu.Lock()
	srv := instance
	instance = nil
	instanceMu.Unlock()

	if srv != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = srv.Stop(ctx)
	}
}

//export PveBridgeFreeString
func PveBridgeFreeString(ptr *C.char) {
	if ptr != nil {
		C.free(unsafe.Pointer(ptr))
	}
}

func marshalC(v any) *C.char {
	b, _ := json.Marshal(v)
	return C.CString(string(b))
}

func main() {}
