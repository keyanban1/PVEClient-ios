package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/pveclient/go_core/internal/server"
)

// Standalone CLI runner for local debugging without Flutter.
func main() {
	stateDir := flag.String("state-dir", "", "Directory for persistent tsnet state")
	bindAddr := flag.String("bind", "127.0.0.1:0", "Loopback listen address")
	token := flag.String("token", "", "Optional fixed X-Bridge-Token (random if empty)")
	flag.Parse()

	srv, err := server.New(server.Config{
		StateDir: *stateDir,
		BindAddr: *bindAddr,
		Token:    *token,
	})
	if err != nil {
		log.Fatalf("init bridge: %v", err)
	}

	info, err := srv.Start(*bindAddr)
	if err != nil {
		log.Fatalf("start bridge: %v", err)
	}

	fmt.Printf("PVEBridge listening on http://127.0.0.1:%d\n", info.Port)
	fmt.Printf("X-Bridge-Token: %s\n", info.Token)

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, os.Interrupt, syscall.SIGTERM)
	<-sigCh

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = srv.Stop(ctx)
}
