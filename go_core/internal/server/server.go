package server

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/pveclient/go_core/internal/applog"
	"github.com/pveclient/go_core/internal/proxy"
	"github.com/pveclient/go_core/internal/router"
	"github.com/pveclient/go_core/internal/tsmanager"
	"github.com/pveclient/go_core/internal/webassets"
)

// Config holds initialization options for the local bridge server.
type Config struct {
	StateDir       string `json:"stateDir"`
	LogDir         string `json:"logDir,omitempty"`
	BindAddr       string `json:"bindAddr,omitempty"`       // default "127.0.0.1:0"
	Token          string `json:"token,omitempty"`          // optional fixed token for local debugging
	LoggingEnabled *bool  `json:"loggingEnabled,omitempty"` // defaults to true
}

// StartInfo is returned to the host app after starting the bridge server.
type StartInfo struct {
	Port  int    `json:"port"`
	Token string `json:"token"`
	Error string `json:"error,omitempty"`
}

// BridgeServer hosts the local loopback HTTP/WebSocket API used by Flutter.
type BridgeServer struct {
	mu       sync.Mutex
	token    string
	port     int
	listener net.Listener
	httpSrv  *http.Server
	logger   *applog.Logger
	tsMgr    *tsmanager.Manager
	router   *router.Router
	pveProxy *proxy.PVEProxy
}

// New creates a BridgeServer with default tsnet manager and rotating file logger.
func New(cfg Config) (*BridgeServer, error) {
	logDir := cfg.LogDir
	if logDir == "" && cfg.StateDir != "" {
		logDir = cfg.StateDir
	}
	logger := applog.New(logDir)
	if cfg.LoggingEnabled != nil {
		logger.SetEnabled(*cfg.LoggingEnabled)
	}
	tsMgr := tsmanager.NewManager(cfg.StateDir, logger)
	srv, err := NewWithDialer(tsMgr, tsMgr, logger)
	if err != nil {
		return nil, err
	}
	if strings.TrimSpace(cfg.Token) != "" {
		srv.token = strings.TrimSpace(cfg.Token)
	}
	return srv, nil
}

// NewWithDialer creates a BridgeServer with an injectable Tailscale dialer (for tests).
func NewWithDialer(tsMgr *tsmanager.Manager, dialer tsmanager.Dialer, logger *applog.Logger) (*BridgeServer, error) {
	tok, err := generateToken()
	if err != nil {
		return nil, err
	}
	r := router.NewRouter(dialer)
	p := proxy.NewPVEProxy(r, logger)

	return &BridgeServer{
		token:    tok,
		logger:   logger,
		tsMgr:    tsMgr,
		router:   r,
		pveProxy: p,
	}, nil
}

// Start begins listening on loopback (127.0.0.1:0 by default) and returns StartInfo.
func (s *BridgeServer) Start(bindAddr string) (StartInfo, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.listener != nil {
		return StartInfo{Port: s.port, Token: s.token}, nil
	}

	if strings.TrimSpace(bindAddr) == "" {
		bindAddr = "127.0.0.1:0"
	}

	ln, err := net.Listen("tcp", bindAddr)
	if err != nil {
		return StartInfo{Error: err.Error()}, err
	}

	tcpAddr, ok := ln.Addr().(*net.TCPAddr)
	if !ok {
		_ = ln.Close()
		return StartInfo{Error: "unexpected listener address"}, errors.New("unexpected listener address")
	}

	s.listener = ln
	s.port = tcpAddr.Port
	s.httpSrv = &http.Server{
		Handler:           s.buildMux(),
		ReadHeaderTimeout: 15 * time.Second,
	}

	go func() {
		_ = s.httpSrv.Serve(ln)
	}()

	s.logger.Info("server", "bridge server listening on 127.0.0.1:%d", s.port)
	return StartInfo{
		Port:  s.port,
		Token: s.token,
	}, nil
}

// Stop gracefully closes the HTTP server and embedded Tailscale node.
func (s *BridgeServer) Stop(ctx context.Context) error {
	s.mu.Lock()
	srv := s.httpSrv
	ln := s.listener
	s.httpSrv = nil
	s.listener = nil
	s.mu.Unlock()

	var firstErr error
	if srv != nil {
		if err := srv.Shutdown(ctx); err != nil && !errors.Is(err, http.ErrServerClosed) {
			firstErr = err
		}
	} else if ln != nil {
		_ = ln.Close()
	}

	if s.tsMgr != nil {
		if err := s.tsMgr.Stop(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

// Token returns the bridge's bearer token.
func (s *BridgeServer) Token() string {
	return s.token
}

// Port returns the bound loopback port.
func (s *BridgeServer) Port() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.port
}

func (s *BridgeServer) buildMux() http.Handler {
	mux := http.NewServeMux()

	// Embedded offline noVNC & xterm.js static frontend assets.
	mux.Handle("/_bridge/novnc/", http.StripPrefix("/_bridge/novnc/", webassets.NoVNCHandler()))
	mux.Handle("/_bridge/xterm/", http.StripPrefix("/_bridge/xterm/", webassets.XtermHandler()))

	// Authenticated control, logs, and proxy endpoints.
	mux.Handle("/_bridge/health", s.requireAuth(http.HandlerFunc(s.handleHealth)))
	mux.Handle("/_bridge/logs", s.requireAuth(http.HandlerFunc(s.handleLogs)))
	mux.Handle("/_bridge/logs/clear", s.requireAuth(http.HandlerFunc(s.handleLogsClear)))
	mux.Handle("/_bridge/logs/config", s.requireAuth(http.HandlerFunc(s.handleLogsConfig)))
	mux.Handle("/_bridge/ts/start", s.requireAuth(http.HandlerFunc(s.handleTSStart)))
	mux.Handle("/_bridge/ts/stop", s.requireAuth(http.HandlerFunc(s.handleTSStop)))
	mux.Handle("/_bridge/ts/logout", s.requireAuth(http.HandlerFunc(s.handleTSLogout)))
	mux.Handle("/_bridge/ts/status", s.requireAuth(http.HandlerFunc(s.handleTSStatus)))
	mux.Handle("/_bridge/ts/wake", s.requireAuth(http.HandlerFunc(s.handleTSWake)))

	mux.Handle("/_bridge/target/configure", s.requireAuth(http.HandlerFunc(s.handleTargetConfigure)))
	mux.Handle("/_bridge/target/auth", s.requireAuth(http.HandlerFunc(s.handleTargetAuth)))
	mux.Handle("/_bridge/route/probe", s.requireAuth(http.HandlerFunc(s.handleRouteProbe)))
	mux.Handle("/_bridge/route/mode", s.requireAuth(http.HandlerFunc(s.handleRouteMode)))
	mux.Handle("/_bridge/route/state", s.requireAuth(http.HandlerFunc(s.handleRouteState)))

	mux.Handle("/_bridge/ws/pve", s.requireAuth(http.HandlerFunc(s.pveProxy.ServeWebSocket)))
	mux.Handle("/_bridge/pve/", s.requireAuth(s.pveProxy))

	return withLoopbackCORS(mux)
}

func withLoopbackCORS(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		origin := r.Header.Get("Origin")
		if strings.HasPrefix(origin, "http://localhost:") ||
			strings.HasPrefix(origin, "http://127.0.0.1:") ||
			origin == "http://localhost" ||
			origin == "http://127.0.0.1" {
			w.Header().Set("Access-Control-Allow-Origin", origin)
			w.Header().Set("Vary", "Origin")
			w.Header().Set("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS")
			w.Header().Set("Access-Control-Allow-Headers", "Content-Type, X-Bridge-Token, Authorization")
			if r.Method == http.MethodOptions {
				w.WriteHeader(http.StatusNoContent)
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}

func (s *BridgeServer) requireAuth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		supplied := r.Header.Get("X-Bridge-Token")
		if supplied == "" {
			supplied = r.URL.Query().Get("token")
		}
		if subtle.ConstantTimeCompare([]byte(supplied), []byte(s.token)) != 1 {
			writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "unauthorized bridge token"})
			return
		}
		next.ServeHTTP(w, r)
	})
}

func (s *BridgeServer) handleHealth(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"version": "1.0.0",
		"route":   s.router.State().ActiveRoute,
	})
}

func (s *BridgeServer) handleLogs(w http.ResponseWriter, r *http.Request) {
	limit := 500
	if raw := r.URL.Query().Get("limit"); raw != "" {
		if v, err := strconv.Atoi(raw); err == nil && v >= 0 {
			limit = v
		}
	}
	writeJSON(w, http.StatusOK, s.logger.Snapshot(limit))
}

func (s *BridgeServer) handleLogsClear(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	if err := s.logger.Clear(); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *BridgeServer) handleLogsConfig(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var payload struct {
		Enabled bool `json:"enabled"`
	}
	if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	s.logger.SetEnabled(payload.Enabled)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "enabled": s.logger.IsEnabled()})
}

func (s *BridgeServer) handleTSStart(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var cfg tsmanager.StartConfig
	if err := json.NewDecoder(r.Body).Decode(&cfg); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	if err := s.tsMgr.Start(cfg); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, s.tsMgr.Status(r.Context()))
}

func (s *BridgeServer) handleTSStop(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	if err := s.tsMgr.Stop(); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, s.tsMgr.Status(r.Context()))
}

func (s *BridgeServer) handleTSLogout(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	if err := s.tsMgr.Logout(r.Context()); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, s.tsMgr.Status(r.Context()))
}

func (s *BridgeServer) handleTSStatus(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.tsMgr.Status(r.Context()))
}

func (s *BridgeServer) handleTSWake(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	writeJSON(w, http.StatusOK, s.tsMgr.EnsureOnline(r.Context()))
}

func (s *BridgeServer) handleTargetConfigure(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var cfg router.TargetConfig
	if err := json.NewDecoder(r.Body).Decode(&cfg); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	if err := s.router.Configure(cfg); err != nil {
		s.logger.Error("router", "configure failed: %v", err)
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	st := s.router.State()
	s.logger.Info("router", "configured target=%s mode=%s active=%s", cfg.ServerID, cfg.RouteMode, st.ActiveRoute)
	writeJSON(w, http.StatusOK, st)
}

func (s *BridgeServer) handleTargetAuth(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var auth router.AuthConfig
	if err := json.NewDecoder(r.Body).Decode(&auth); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	s.router.UpdateAuth(auth)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *BridgeServer) handleRouteProbe(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	state := s.router.Probe(r.Context())
	s.logger.Info("router", "probe complete active=%s latency=%dms mode=%s", state.ActiveRoute, state.LatencyMs, state.Mode)
	for kind, pr := range state.Probes {
		if pr.Reachable {
			s.logger.Info("router", "  route=%s reachable latency=%dms", kind, pr.LatencyMs)
		} else {
			s.logger.Warn("router", "  route=%s unreachable err=%s", kind, pr.Error)
		}
	}
	writeJSON(w, http.StatusOK, state)
}

func (s *BridgeServer) handleRouteMode(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var payload struct {
		Mode router.RouteKind `json:"mode"`
	}
	if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	state, err := s.router.SetMode(payload.Mode)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error(), "state": state})
		return
	}
	writeJSON(w, http.StatusOK, state)
}

func (s *BridgeServer) handleRouteState(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.router.State())
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func generateToken() (string, error) {
	buf := make([]byte, 32)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf), nil
}
