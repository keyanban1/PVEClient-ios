package tsmanager

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/pveclient/go_core/internal/applog"
	"tailscale.com/ipn"
	"tailscale.com/tsnet"
)

// Dialer abstracts dialing over Tailscale so the router/proxy can be unit tested
// without bringing up a live Tailscale control plane connection.
type Dialer interface {
	DialContext(ctx context.Context, network, address string) (net.Conn, error)
	IsRunning() bool
}

// StartConfig holds parameters to start the embedded tsnet node.
type StartConfig struct {
	Hostname     string `json:"hostname"`
	AuthKey      string `json:"authKey,omitempty"`
	ControlURL   string `json:"controlUrl,omitempty"` // Optional custom Headscale URL
	Ephemeral    bool   `json:"ephemeral,omitempty"`
	AcceptRoutes *bool  `json:"acceptRoutes,omitempty"` // Defaults to true so advertised LAN subnets work out of the box
}

// PeerInfo describes a peer device visible in the Tailnet.
type PeerInfo struct {
	ID       string   `json:"id"`
	HostName string   `json:"hostName"`
	DNSName  string   `json:"dnsName"`
	IPs      []string `json:"ips"`
	OS       string   `json:"os"`
	Online   bool     `json:"online"`
	Active   bool     `json:"active"`
}

// Status represents the current state of the embedded Tailscale node.
type Status struct {
	Started      bool       `json:"started"`
	BackendState string     `json:"backendState"` // Stopped, Starting, NeedsLogin, Running, NeedsMachineAuth, NoState
	AuthURL      string     `json:"authUrl,omitempty"`
	SelfHostname string     `json:"selfHostname,omitempty"`
	SelfDNSName  string     `json:"selfDnsName,omitempty"`
	SelfIPs      []string   `json:"selfIps,omitempty"`
	TailnetName  string     `json:"tailnetName,omitempty"`
	ControlURL   string     `json:"controlUrl,omitempty"`
	AcceptRoutes bool       `json:"acceptRoutes"`
	SubnetRoutes []string   `json:"subnetRoutes,omitempty"`
	Peers        []PeerInfo `json:"peers,omitempty"`
	LastError    string     `json:"lastError,omitempty"`
}

// Manager manages the lifecycle of an embedded tailscale.com/tsnet.Server.
type Manager struct {
	mu           sync.RWMutex
	stateDir     string
	logger       *applog.Logger
	srv          *tsnet.Server
	started      bool
	acceptRoutes bool
	prefsApplied bool
	lastConfig   StartConfig
	lastError    string
	cancelWatch  context.CancelFunc
}

// NewManager creates a new Manager persisting Tailscale state under stateDir.
func NewManager(stateDir string, logger *applog.Logger) *Manager {
	return &Manager{
		stateDir:     stateDir,
		logger:       logger,
		acceptRoutes: true,
	}
}

// Start brings up the embedded tsnet server asynchronously so callers can poll
// Status() for NeedsLogin AuthURL or Running state without blocking.
func (m *Manager) Start(cfg StartConfig) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	wantAcceptRoutes := true
	if cfg.AcceptRoutes != nil {
		wantAcceptRoutes = *cfg.AcceptRoutes
	}

	if m.srv != nil {
		// Already running; if config changed meaningfully, restart cleanly.
		if m.lastConfig.ControlURL == cfg.ControlURL &&
			(cfg.AuthKey == "" || m.lastConfig.AuthKey == cfg.AuthKey) {
			if m.acceptRoutes != wantAcceptRoutes {
				m.acceptRoutes = wantAcceptRoutes
				m.prefsApplied = false
				srv := m.srv
				go m.applyRoutePrefs(context.Background(), srv, wantAcceptRoutes)
			}
			return nil
		}
		_ = m.stopLocked()
	}

	hostname := strings.TrimSpace(cfg.Hostname)
	if hostname == "" {
		hostname = "pveclient-ios"
	}

	dir := m.stateDir
	if dir == "" {
		base, err := os.UserConfigDir()
		if err != nil {
			base = os.TempDir()
		}
		dir = filepath.Join(base, "pveclient", "tsnet")
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		m.lastError = fmt.Sprintf("create state dir: %v", err)
		return err
	}

	logf := func(format string, args ...any) {}
	if m.logger != nil {
		logf = m.logger.TsnetLogf
	}
	srv := &tsnet.Server{
		Dir:        dir,
		Hostname:   hostname,
		AuthKey:    strings.TrimSpace(cfg.AuthKey),
		ControlURL: strings.TrimSpace(cfg.ControlURL),
		Ephemeral:  cfg.Ephemeral,
		Logf:       logf,
	}

	m.logger.Info("tsnet", "starting embedded tsnet node hostname=%s controlUrl=%q hasAuthKey=%v", hostname, strings.TrimSpace(cfg.ControlURL), strings.TrimSpace(cfg.AuthKey) != "")
	if err := srv.Start(); err != nil {
		m.lastError = err.Error()
		m.logger.Error("tsnet", "tsnet start failed: %v", err)
		_ = srv.Close()
		return fmt.Errorf("tsnet start: %w", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	m.srv = srv
	m.started = true
	m.acceptRoutes = wantAcceptRoutes
	m.prefsApplied = false
	m.lastConfig = cfg
	m.lastError = ""
	m.cancelWatch = cancel

	// Apply RouteAll (accept subnet routes) and kick initial LocalClient status so interactive login generates AuthURL promptly.
	go func(s *tsnet.Server, watchCtx context.Context, accept bool) {
		m.applyRoutePrefs(watchCtx, s, accept)
		lc, err := s.LocalClient()
		if err != nil {
			m.setLastError(err.Error())
			return
		}
		pollCtx, pollCancel := context.WithTimeout(watchCtx, 15*time.Second)
		defer pollCancel()
		if _, err := lc.Status(pollCtx); err != nil && !errors.Is(err, context.Canceled) {
			m.setLastError(err.Error())
		}
	}(srv, ctx, wantAcceptRoutes)

	return nil
}

func (m *Manager) applyRoutePrefs(ctx context.Context, s *tsnet.Server, acceptRoutes bool) {
	lc, err := s.LocalClient()
	if err != nil {
		m.logger.Warn("tsnet", "LocalClient unavailable for EditPrefs: %v", err)
		return
	}
	editCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	_, err = lc.EditPrefs(editCtx, &ipn.MaskedPrefs{
		Prefs: ipn.Prefs{
			RouteAll: acceptRoutes,
		},
		RouteAllSet: true,
	})
	if err != nil {
		m.logger.Error("tsnet", "EditPrefs(RouteAll=%v) failed: %v", acceptRoutes, err)
		return
	}
	m.mu.Lock()
	m.prefsApplied = true
	m.mu.Unlock()
	m.logger.Info("tsnet", "applied EditPrefs(RouteAll=%v) for subnet routing", acceptRoutes)
}

// Stop shuts down the embedded tsnet server while keeping persisted state on disk.
func (m *Manager) Stop() error {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.stopLocked()
}

func (m *Manager) stopLocked() error {
	if m.cancelWatch != nil {
		m.cancelWatch()
		m.cancelWatch = nil
	}
	var err error
	if m.srv != nil {
		err = m.srv.Close()
		m.srv = nil
	}
	m.started = false
	return err
}

// Logout logs out the embedded Tailscale node and removes local state so a fresh
// login (or switching between Tailscale and Headscale) can occur cleanly.
func (m *Manager) Logout(ctx context.Context) error {
	m.mu.Lock()
	srv := m.srv
	dir := m.stateDir
	m.mu.Unlock()

	if srv != nil {
		if lc, err := srv.LocalClient(); err == nil {
			logoutCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
			_ = lc.Logout(logoutCtx)
			cancel()
		}
		_ = m.Stop()
	}

	if dir != "" {
		_ = os.RemoveAll(dir)
	}
	m.setLastError("")
	return nil
}

// EnsureOnline wakes/re-checks the embedded node (e.g., when iOS returns from background).
func (m *Manager) EnsureOnline(ctx context.Context) Status {
	m.mu.RLock()
	srv := m.srv
	cfg := m.lastConfig
	m.mu.RUnlock()

	if srv == nil && cfg.Hostname != "" {
		_ = m.Start(cfg)
	}
	return m.Status(ctx)
}

// Status queries the current backend state, AuthURL, Self info, and Tailnet peers.
func (m *Manager) Status(ctx context.Context) Status {
	m.mu.RLock()
	srv := m.srv
	started := m.started
	acceptRoutes := m.acceptRoutes
	prefsApplied := m.prefsApplied
	lastErr := m.lastError
	controlURL := m.lastConfig.ControlURL
	m.mu.RUnlock()

	if !started || srv == nil {
		return Status{
			Started:      false,
			BackendState: "Stopped",
			ControlURL:   controlURL,
			AcceptRoutes: acceptRoutes,
			LastError:    lastErr,
		}
	}

	lc, err := srv.LocalClient()
	if err != nil {
		return Status{
			Started:      true,
			BackendState: "Starting",
			ControlURL:   controlURL,
			AcceptRoutes: acceptRoutes,
			LastError:    err.Error(),
		}
	}

	qCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()

	st, err := lc.Status(qCtx)
	if err != nil {
		return Status{
			Started:      true,
			BackendState: "Starting",
			ControlURL:   controlURL,
			AcceptRoutes: acceptRoutes,
			LastError:    err.Error(),
		}
	}

	if st.BackendState == "Running" && !prefsApplied {
		go m.applyRoutePrefs(context.Background(), srv, acceptRoutes)
	}

	actualAcceptRoutes := acceptRoutes
	if prefs, pErr := lc.GetPrefs(qCtx); pErr == nil && prefs != nil {
		actualAcceptRoutes = prefs.RouteAll
	}

	res := Status{
		Started:      true,
		BackendState: st.BackendState,
		AuthURL:      st.AuthURL,
		ControlURL:   controlURL,
		AcceptRoutes: actualAcceptRoutes,
		LastError:    lastErr,
	}

	if st.CurrentTailnet != nil {
		res.TailnetName = st.CurrentTailnet.Name
	}

	if st.Self != nil {
		res.SelfHostname = st.Self.HostName
		res.SelfDNSName = strings.TrimSuffix(st.Self.DNSName, ".")
		for _, ip := range st.Self.TailscaleIPs {
			res.SelfIPs = append(res.SelfIPs, ip.String())
		}
	}

	if len(st.Peer) > 0 {
		peers := make([]PeerInfo, 0, len(st.Peer))
		routeSet := make(map[string]struct{})
		for _, p := range st.Peer {
			if p == nil {
				continue
			}
			if p.PrimaryRoutes != nil {
				for _, pfx := range p.PrimaryRoutes.AsSlice() {
					routeSet[pfx.String()] = struct{}{}
				}
			}
			ips := make([]string, 0, len(p.TailscaleIPs))
			for _, ip := range p.TailscaleIPs {
				ips = append(ips, ip.String())
			}
			peers = append(peers, PeerInfo{
				ID:       string(p.ID),
				HostName: p.HostName,
				DNSName:  strings.TrimSuffix(p.DNSName, "."),
				IPs:      ips,
				OS:       p.OS,
				Online:   p.Online,
				Active:   p.Active,
			})
		}
		sort.Slice(peers, func(i, j int) bool {
			if peers[i].Online != peers[j].Online {
				return peers[i].Online
			}
			return strings.ToLower(peers[i].HostName) < strings.ToLower(peers[j].HostName)
		})
		res.Peers = peers
		if len(routeSet) > 0 {
			routes := make([]string, 0, len(routeSet))
			for r := range routeSet {
				routes = append(routes, r)
			}
			sort.Strings(routes)
			res.SubnetRoutes = routes
		}
	}

	return res
}

// IsRunning returns true if the embedded tsnet node is up and in Running state.
func (m *Manager) IsRunning() bool {
	started, state := m.quickState(context.Background())
	return started && state == "Running"
}

// IsStarting returns true when tsnet has been started and is actively booting up
// (NoState / Starting) rather than Stopped, NeedsLogin, or already Running.
func (m *Manager) IsStarting() bool {
	started, state := m.quickState(context.Background())
	if !started {
		return false
	}
	return state == "Starting" || state == "NoState" || state == ""
}

// WaitUntilRunning blocks until the embedded tsnet node reaches Running state,
// enters a terminal non-running state (Stopped / NeedsLogin / NeedsMachineAuth),
// or ctx expires. Returns true if the node is Running.
func (m *Manager) WaitUntilRunning(ctx context.Context) bool {
	ticker := time.NewTicker(250 * time.Millisecond)
	defer ticker.Stop()

	for {
		started, state := m.quickState(ctx)
		if !started {
			return false
		}
		switch state {
		case "Running":
			m.mu.RLock()
			srv := m.srv
			accept := m.acceptRoutes
			applied := m.prefsApplied
			m.mu.RUnlock()
			if srv != nil && !applied {
				m.applyRoutePrefs(ctx, srv, accept)
			}
			return true
		case "Stopped", "NeedsLogin", "NeedsMachineAuth":
			return false
		}

		select {
		case <-ctx.Done():
			return false
		case <-ticker.C:
		}
	}
}

func (m *Manager) quickState(ctx context.Context) (bool, string) {
	m.mu.RLock()
	srv := m.srv
	started := m.started
	m.mu.RUnlock()

	if !started || srv == nil {
		return false, "Stopped"
	}
	lc, err := srv.LocalClient()
	if err != nil {
		return true, "Starting"
	}
	qCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	st, err := lc.Status(qCtx)
	if err != nil {
		return true, "Starting"
	}
	return true, st.BackendState
}

// DialContext dials a target over the Tailscale userspace network stack.
func (m *Manager) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	m.mu.RLock()
	srv := m.srv
	m.mu.RUnlock()

	if srv == nil {
		return nil, errors.New("tailscale tsnet is not started")
	}
	return srv.Dial(ctx, network, address)
}

func (m *Manager) setLastError(msg string) {
	m.mu.Lock()
	m.lastError = msg
	m.mu.Unlock()
}
