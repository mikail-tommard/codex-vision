package live

import (
	"context"
	"encoding/json"
	"io"
	"os"
	"strings"
	"testing"
	"time"
)

// Opt-in only. This consumes one signed-in Codex turn. No real desktop,
// user files, audio, real window metadata or native input are involved.
func TestModelReceivesChangedDesktop(t *testing.T) {
	if os.Getenv("CODEX_VISION_LIVE_MODEL_INTEGRATION") != "1" {
		t.Skip("requires explicit opt-in to a synthetic Codex request")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 75*time.Second)
	defer cancel()
	base, f := streamDesktop(t)
	cfg := base.svc.Config
	cfg.Mode = "observe"
	cfg.Allow = nil
	cfg.AllowedProcesses = nil
	d, err := Connect(ctx, cfg, f, base.svc.Log)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	input, writer := io.Pipe()
	output, events := io.Pipe()
	exit := make(chan error, 1)
	go func() {
		err := Run(ctx, "codex", d, input, events)
		events.CloseWithError(err)
		input.Close()
		exit <- err
	}()
	defer func() { writer.Close(); output.Close(); cancel(); <-exit }()
	read := json.NewDecoder(output)
	send := func(c command) {
		t.Helper()
		if err := json.NewEncoder(writer).Encode(c); err != nil {
			t.Fatal(err)
		}
	}
	started := time.Now()
	frames := 0
	answer := ""
	for {
		var e struct {
			Type, Text, Name string
			Count            int
		}
		if err := read.Decode(&e); err != nil {
			t.Fatal(err)
		}
		if e.Type != "delta" {
			t.Logf("%v %s %s", time.Since(started).Round(time.Millisecond), e.Type, e.Name)
		}
		switch e.Type {
		case "ready":
			send(command{Type: "live_start", Scope: "desktop"})
		case "live_ready":
			send(command{Type: "submit", Live: true, Scope: "desktop", Text: "Synthetic visual test. The solid background changes once after the first frame. Call desktop_overview exactly once for the latest image. Report the first color followed by the updated color, as two English words, with no punctuation."})
		case "frame":
			frames = e.Count
			if frames == 1 {
				f.source.white.Store(true)
				f.source.revision.Store(3)
			}
		case "tool":
			if e.Name != "desktop_overview" || frames > 1 {
				t.Fatal("model requested extra observation", e.Name)
			}
		case "answer":
			answer = e.Text
		case "fatal", "warning", "offline", "error":
			t.Fatal(e.Text)
		case "done":
			if frames != 2 || strings.ToLower(strings.TrimSpace(answer)) != "black white" || f.source.copies.Load() != 2 {
				t.Fatalf("expected the new color from a tool result, got %q with %d frames", answer, frames)
			}
			send(command{Type: "live_stop"})
		case "live_stopped":
			if frames != 2 || !f.source.closed.Load() {
				t.Fatal("unexpected stop")
			}
			return
		}
	}
}
