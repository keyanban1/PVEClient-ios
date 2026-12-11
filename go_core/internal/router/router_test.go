package router

import (
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
)

type mockTSDialer struct {
	running bool
	dialFn  func(ctx context.Context, network, addr string) (net.Conn, error)
}

func (m *mockTSDialer) IsRunning() bool { return m.running }
func (m *mockTSDialer) DialContext(ctx context.Context, network, addr string) (net.Conn, error) {
	if m.dialFn != nil {
		return m.dialFn(ctx, network, addr)
	}
	var d net.Dialer
	return d.DialContext(ctx, network, addr)
}

func newFakePVEServer(t *testing.T) *httptest.Server {
	t.Helper()
	return httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"data":[{"realm":"pam","type":"pam"}]}`))
	}))
}

func TestProbePriorityAndFailover(t *testing.T) {
	lanSrv := newFakePVEServer(t)
	defer lanSrv.Close()
	tsSrv := newFakePVEServer(t)
	defer tsSrv.Close()
	pubSrv := newFakePVEServer(t)
	defer pubSrv.Close()

	dialer := &mockTSDialer{running: true}
	r := NewRouter(dialer)

	if err := r.Configure(TargetConfig{
		ServerID:         "pve-1",
		LanURL:           lanSrv.URL,
		TailscaleURL:     tsSrv.URL,
		PublicURL:        pubSrv.URL,
		RouteMode:        RouteAuto,
		AllowInsecureTLS: true,
	}); err != nil {
		t.Fatalf("configure: %v", err)
	}

	st := r.Probe(context.Background())
	if st.ActiveRoute != RouteLAN {
		t.Fatalf("expected LAN priority, got %s", st.ActiveRoute)
	}
	if st.CertFingerprint == "" {
		t.Fatalf("expected non-empty SHA-256 cert fingerprint")
	}

	// Shut down LAN -> should fail over to Tailscale.
	lanSrv.Close()
	st = r.Probe(context.Background())
	if st.ActiveRoute != RouteTailscale {
		t.Fatalf("expected Tailscale failover, got %s", st.ActiveRoute)
	}

	// Mark Tailscale offline -> should fail over to Public.
	dialer.running = false
	st = r.Probe(context.Background())
	if st.ActiveRoute != RoutePublic {
		t.Fatalf("expected Public failover, got %s", st.ActiveRoute)
	}
}

func TestManualRouteLockingAndFingerprintPinning(t *testing.T) {
	pubSrv := newFakePVEServer(t)
	defer pubSrv.Close()

	r := NewRouter(&mockTSDialer{running: false})
	if err := r.Configure(TargetConfig{
		ServerID:         "pve-pin",
		PublicURL:        pubSrv.URL,
		RouteMode:        RoutePublic,
		AllowInsecureTLS: true,
	}); err != nil {
		t.Fatalf("configure: %v", err)
	}

	st := r.Probe(context.Background())
	if !st.Probes[RoutePublic].Reachable {
		t.Fatalf("expected public endpoint reachable: %+v", st.Probes[RoutePublic])
	}
	fp := st.CertFingerprint

	// Configure with wrong fingerprint -> probe should fail TLS verification.
	if err := r.Configure(TargetConfig{
		ServerID:            "pve-pin",
		PublicURL:           pubSrv.URL,
		RouteMode:           RoutePublic,
		AllowInsecureTLS:    true,
		ExpectedFingerprint: "00:11:22:33",
	}); err != nil {
		t.Fatalf("configure mismatch pin: %v", err)
	}
	st = r.Probe(context.Background())
	if st.Probes[RoutePublic].Reachable {
		t.Fatalf("expected fingerprint mismatch to fail TLS verification")
	}

	// Configure with exact fingerprint -> should succeed.
	if err := r.Configure(TargetConfig{
		ServerID:            "pve-pin",
		PublicURL:           pubSrv.URL,
		RouteMode:           RoutePublic,
		AllowInsecureTLS:    false,
		ExpectedFingerprint: fp,
	}); err != nil {
		t.Fatalf("configure exact pin: %v", err)
	}
	st = r.Probe(context.Background())
	if !st.Probes[RoutePublic].Reachable {
		t.Fatalf("expected exact fingerprint pin to succeed: %+v", st.Probes[RoutePublic])
	}

	// Locking an unconfigured route should return an error.
	if _, err := r.SetMode(RouteLAN); err == nil {
		t.Fatalf("expected error when locking unconfigured LAN route")
	}
}

func TestLanUrlFallbackOverTailscaleSubnetRouter(t *testing.T) {
	remoteLanSrv := newFakePVEServer(t)
	defer remoteLanSrv.Close()

	// Simulate an unreachable direct LAN address (127.0.0.1:1), while tsDialer
	// routes it to the real server (simulating a Tailscale subnet router).
	tsDialer := &mockTSDialer{
		running: true,
		dialFn: func(ctx context.Context, network, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, network, remoteLanSrv.Listener.Addr().String())
		},
	}

	r := NewRouter(tsDialer)
	if err := r.Configure(TargetConfig{
		ServerID:         "pve-subnet",
		LanURL:           "https://127.0.0.1:1", // unreachable directly
		TailscaleURL:     "",                    // intentionally omitted
		RouteMode:        RouteAuto,
		AllowInsecureTLS: true,
	}); err != nil {
		t.Fatalf("configure: %v", err)
	}

	st := r.Probe(context.Background())
	if st.ActiveRoute != RouteTailscale {
		t.Fatalf("expected LanURL to fall back over Tailscale subnet router, got %s (probes=%+v)", st.ActiveRoute, st.Probes)
	}
}
