package main

import (
	"encoding/json"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"syscall"
	"testing"
	"time"
)

func testServer(t *testing.T, chaos bool) (*server, http.Handler) {
	t.Helper()
	cfg := config{Port: "0", Environment: "test", ChaosEnabled: chaos}
	s := newServer(cfg, slog.New(slog.NewJSONHandler(io.Discard, nil)), newMetrics())
	return s, s.routes()
}

func do(t *testing.T, h http.Handler, path string) *httptest.ResponseRecorder {
	t.Helper()
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, path, nil))
	return rec
}

func TestRoot(t *testing.T) {
	_, h := testServer(t, false)
	rec := do(t, h, "/")

	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", rec.Code)
	}
	if ct := rec.Header().Get("Content-Type"); ct != "application/json" {
		t.Errorf("Content-Type = %q, want application/json", ct)
	}
	var body map[string]string
	if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
		t.Fatalf("body is not JSON: %v", err)
	}
	want := map[string]string{"message": "Hello from DevOps Task!", "status": "running", "version": version}
	for k, v := range want {
		if body[k] != v {
			t.Errorf("body[%q] = %q, want %q", k, body[k], v)
		}
	}
}

func TestHealthTurnsUnavailableWhileDraining(t *testing.T) {
	s, h := testServer(t, false)

	if rec := do(t, h, "/health"); rec.Code != http.StatusOK {
		t.Fatalf("healthy status = %d, want 200", rec.Code)
	}
	s.setShuttingDown()
	if rec := do(t, h, "/health"); rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("draining status = %d, want 503", rec.Code)
	}
}

func TestMetricsExposeRequestCountErrorsAndLatency(t *testing.T) {
	_, h := testServer(t, true)
	do(t, h, "/")
	do(t, h, "/error")
	do(t, h, "/no-such-page")

	body := do(t, h, "/metrics").Body.String()
	for _, want := range []string{
		`http_requests_total{code="200",method="GET",route="/"} 1`,
		`http_requests_total{code="500",method="GET",route="/error"} 1`,
		`http_requests_total{code="404",method="GET",route="unmatched"} 1`,
		`http_request_errors_total{method="GET",route="/error"} 1`,
		`http_request_duration_seconds_bucket{method="GET",route="/",le="0.005"}`,
		`app_build_info{version="` + version + `"} 1`,
	} {
		if !strings.Contains(body, want) {
			t.Errorf("metrics output missing %q", want)
		}
	}
}

func TestErrorEndpointOnlyWhenChaosEnabled(t *testing.T) {
	_, h := testServer(t, false)
	if rec := do(t, h, "/error"); rec.Code != http.StatusNotFound {
		t.Fatalf("status = %d, want 404 when chaos is disabled", rec.Code)
	}
}

func TestLoadConfigFromEnv(t *testing.T) {
	t.Setenv("PORT", "9090")
	t.Setenv("LOG_LEVEL", "debug")
	t.Setenv("APP_ENV", "staging")
	t.Setenv("SHUTDOWN_TIMEOUT", "not-a-duration")

	cfg := loadConfig()
	if cfg.Port != "9090" || cfg.LogLevel != slog.LevelDebug || cfg.Environment != "staging" {
		t.Errorf("unexpected config: %+v", cfg)
	}
	if cfg.ShutdownTimeout != 15*time.Second {
		t.Errorf("invalid duration should fall back to 15s, got %s", cfg.ShutdownTimeout)
	}
	if parseLevel("nonsense") != slog.LevelInfo {
		t.Error("unknown log level should fall back to info")
	}
}

// TestGracefulShutdownOnSIGTERM starts the real server, sends SIGTERM to the
// test process and checks that run returns cleanly instead of being killed.
func TestGracefulShutdownOnSIGTERM(t *testing.T) {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := strings.TrimPrefix(l.Addr().String(), "127.0.0.1:")
	_ = l.Close()

	cfg := config{Port: port, Environment: "test", ShutdownTimeout: 2 * time.Second}
	done := make(chan error, 1)
	go func() { done <- run(cfg, slog.New(slog.NewJSONHandler(io.Discard, nil))) }()

	deadline := time.Now().Add(3 * time.Second)
	for probe(port) != 0 {
		if time.Now().After(deadline) {
			t.Fatal("server did not become healthy")
		}
		time.Sleep(20 * time.Millisecond)
	}

	if err := syscall.Kill(syscall.Getpid(), syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("run returned error: %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("server did not shut down within 5s of SIGTERM")
	}
}
