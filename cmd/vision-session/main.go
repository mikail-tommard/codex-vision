//go:build darwin && cgo

// vision-session is a private stdio helper launched by Codex Vision.app.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"image"
	"io"
	"log/slog"
	"os"
	"os/signal"
	"runtime"
	"sync/atomic"
	"syscall"

	"example.com/codex-vision/internal/config"
	"example.com/codex-vision/internal/live"
	"example.com/codex-vision/internal/platform"
	"example.com/codex-vision/internal/platform/macos"
	"example.com/codex-vision/internal/platform/mock"
)

func init() { runtime.LockOSThread() }

// Exercise the real panel protocol without opening ScreenCaptureKit, AX or
// any host display. Both synthetic monitors stay still for repeatable tests.
type mockPanel struct{ mock.Desktop }

type mockStream struct {
	desktop *mockPanel
	bounds  platform.Rect
	closed  atomic.Bool
}

func (d *mockPanel) OpenDisplayStream(ctx context.Context, ms []platform.Monitor) (platform.DisplayStream, error) {
	b, err := platform.Bounds(ms)
	if err != nil {
		return nil, err
	}
	return &mockStream{desktop: d, bounds: b}, ctx.Err()
}

func (s *mockStream) Revision(ctx context.Context) (uint64, error) {
	if s.closed.Load() {
		return 0, errors.New("mock stream closed")
	}
	return 1, ctx.Err()
}

func (s *mockStream) Latest(ctx context.Context) (image.Image, uint64, error) {
	v, err := s.Revision(ctx)
	if err != nil {
		return nil, 0, err
	}
	im, err := s.desktop.Capture(ctx, s.bounds)
	return im, v, err
}

func (s *mockStream) Close() { s.closed.Store(true) }

func run() error {
	path := flag.String("config", "", "path to Vision config")
	cli := flag.String("codex", "codex", "absolute Codex CLI path or codex on PATH")
	assist := flag.Bool("assist", false, "allow the input already granted by the local config")
	synthetic := flag.Bool("mock", false, "synthetic desktop, no access to the Mac")
	media := flag.String("media", "", "text-only request: notes, check, sources or question")
	flag.Parse()
	if *media != "" {
		if *assist || *synthetic || *path != "" {
			return errors.New("Для текста видео доступ к рабочему столу не предусмотрен")
		}
		ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer cancel()
		return live.RunMedia(ctx, *cli, *media, os.Stdin, os.Stdout)
	}
	cfg, err := config.Load(*path)
	if err != nil {
		return errors.New("Не удалось прочитать конфигурацию Codex Vision. Проверьте JSON и права.")
	}
	if *assist && cfg.Mode != "assist" {
		return errors.New("Для управления нужен локальный конфиг в режиме assist. Доступны подсказки.")
	}
	if !*assist {
		cfg.Mode = "observe"
	}
	start := func() error { return serve(*cli, cfg, *synthetic) }
	if *synthetic {
		return start()
	}
	return macos.RunBackgroundApp(start)
}

func serve(executable string, cfg config.Config, synthetic bool) error {
	var err error
	var desktop platform.Desktop
	var audit io.Writer = io.Discard
	if synthetic {
		desktop = &mockPanel{}
	} else {
		desktop, err = macos.New()
		if err != nil {
			return errors.New("macOS не предоставила доступ к рабочему столу")
		}
		f, err := os.OpenFile(cfg.AuditFile, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0600)
		if err != nil {
			return fmt.Errorf("Не удалось открыть журнал Codex Vision")
		}
		defer f.Close()
		audit = f
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	desk, err := live.Connect(ctx, cfg, desktop, slog.New(slog.NewJSONHandler(audit, nil)))
	if err != nil {
		return errors.New("Не удалось подключиться к локальному MCP")
	}
	defer desk.Close()
	return live.Run(ctx, executable, desk, os.Stdin, os.Stdout)
}

func main() {
	if err := run(); err != nil && !errors.Is(err, context.Canceled) {
		json.NewEncoder(os.Stdout).Encode(map[string]string{"type": "fatal", "text": err.Error()})
		os.Exit(1)
	}
}
