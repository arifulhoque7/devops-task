package main

import (
	"log/slog"
	"os"
	"strings"
	"time"
)

// config holds every runtime setting. All values come from environment
// variables so the same image runs unchanged in every environment.
type config struct {
	Port            string
	LogLevel        slog.Level
	Environment     string
	ShutdownTimeout time.Duration
	APIKey          string // sensitive: comes from a Secret, never logged
	ChaosEnabled    bool   // enables GET /error for alerting and runbook demos
}

func loadConfig() config {
	return config{
		Port:            getenv("PORT", "8080"),
		LogLevel:        parseLevel(getenv("LOG_LEVEL", "info")),
		Environment:     getenv("APP_ENV", "development"),
		ShutdownTimeout: parseDuration(getenv("SHUTDOWN_TIMEOUT", "15s"), 15*time.Second),
		APIKey:          os.Getenv("API_KEY"),
		ChaosEnabled:    getenv("CHAOS_ENABLED", "false") == "true",
	}
}

func getenv(key, fallback string) string {
	if v, ok := os.LookupEnv(key); ok && v != "" {
		return v
	}
	return fallback
}

func parseLevel(s string) slog.Level {
	var l slog.Level
	if err := l.UnmarshalText([]byte(strings.ToUpper(s))); err != nil {
		return slog.LevelInfo
	}
	return l
}

func parseDuration(s string, fallback time.Duration) time.Duration {
	d, err := time.ParseDuration(s)
	if err != nil || d <= 0 {
		return fallback
	}
	return d
}

// newLogger writes JSON lines to stdout and stamps every line with the
// service identity so log queries can filter by environment and version.
func newLogger(cfg config) *slog.Logger {
	h := slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: cfg.LogLevel})
	return slog.New(h).With("service", "devops-task", "env", cfg.Environment, "version", version)
}
