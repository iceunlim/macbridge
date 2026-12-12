package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/iceunlim/macbridge/internal/relay"
)

func main() {
	configPath := flag.String("config", "relay.json", "path to relay JSON config")
	flag.Parse()

	logger := slog.New(slog.NewTextHandler(os.Stdout, &slog.HandlerOptions{Level: slog.LevelInfo}))

	raw, err := os.ReadFile(*configPath)
	if err != nil {
		logger.Error("failed to read relay config", "path", *configPath, "err", err)
		os.Exit(1)
	}

	var cfg relay.Config
	if err := json.Unmarshal(raw, &cfg); err != nil {
		logger.Error("failed to parse relay config", "err", err)
		os.Exit(1)
	}
	if cfg.Listen == "" {
		cfg.Listen = "127.0.0.1:8443"
	}

	srv, err := relay.NewServer(cfg, logger)
	if err != nil {
		logger.Error("failed to initialize relay", "err", err)
		os.Exit(1)
	}

	httpServer := &http.Server{
		Addr:              cfg.Listen,
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	go func() {
		logger.Info("macbridge-relay listening", "addr", cfg.Listen, "pairs", len(cfg.Pairs))
		if err := httpServer.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			logger.Error("http server failed", "err", err)
			stop()
		}
	}()

	<-ctx.Done()
	logger.Info("shutting down macbridge-relay")
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = httpServer.Shutdown(shutdownCtx)
}
