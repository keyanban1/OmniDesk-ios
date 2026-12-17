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

	"me.wsen.scrcpy-tsnet/pve/server"
)

var (
	pveInstanceMu sync.Mutex
	pveInstance   *server.BridgeServer
)

//export PveBridgeStart
func PveBridgeStart(configJSON *C.char) *C.char {
	pveInstanceMu.Lock()
	defer pveInstanceMu.Unlock()

	var cfg server.Config
	if configJSON != nil {
		raw := C.GoString(configJSON)
		if raw != "" {
			if err := json.Unmarshal([]byte(raw), &cfg); err != nil {
				return marshalPveC(server.StartInfo{Error: "invalid config json: " + err.Error()})
			}
		}
	}

	if pveInstance != nil {
		return marshalPveC(pveInstance.EnsureListening())
	}

	srv, err := server.New(cfg)
	if err != nil {
		return marshalPveC(server.StartInfo{Error: err.Error()})
	}

	info, err := srv.Start(cfg.BindAddr)
	if err != nil {
		return marshalPveC(server.StartInfo{Error: err.Error()})
	}

	pveInstance = srv
	return marshalPveC(info)
}

//export PveBridgeStop
func PveBridgeStop() {
	pveInstanceMu.Lock()
	srv := pveInstance
	pveInstance = nil
	pveInstanceMu.Unlock()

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

func marshalPveC(v any) *C.char {
	b, _ := json.Marshal(v)
	return C.CString(string(b))
}
