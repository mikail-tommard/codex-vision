//go:build darwin && cgo

package macos

import (
	"fmt"
	"os"
	"testing"
	"time"

	"example.com/codex-vision/internal/platform"
)

// Explicit local-only screen test. Inspect three swatches from a fixture.
// No pointer events, keyboard events, network, snapshots on disk or model.
func TestNativeContinuousDesktop(t *testing.T) {
	if os.Getenv("CODEX_VISION_NATIVE_STREAM_INTEGRATION") != "1" {
		t.Skip("requires an unlocked Mac and explicit screen streaming opt-in")
	}
	ctx, _, exe, stdin, reply := launchNativeFixture(t, true)
	if _, err := fmt.Fprintln(stdin, "pixels"); err != nil {
		t.Fatal(err)
	}
	reply(t, "PIXELS")
	d, err := New()
	if err != nil {
		t.Fatal(err)
	}
	ms, err := d.Monitors(ctx)
	if err != nil {
		t.Fatal(err)
	}
	desktop, err := platform.Bounds(ms)
	if err != nil {
		t.Fatal(err)
	}
	var box platform.Rect
	for deadline := time.Now().Add(2 * time.Second); time.Now().Before(deadline); {
		windows, err := d.Windows(ctx)
		if err != nil {
			t.Fatal(err)
		}
		for _, w := range windows {
			if platform.ProcessEqual(w.Process, exe) && w.Bounds.Width == 960 && w.Bounds.Height >= 540 && w.OnScreen != nil && *w.OnScreen {
				box = w.Bounds
				break
			}
		}
		if box.Valid() {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if !desktop.Includes(box) {
		t.Fatal("fixture is not fully visible")
	}
	started := time.Now()
	stream, err := d.OpenDisplayStream(ctx, ms)
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	var sequence uint64
	wait := func(covered bool) {
		t.Helper()
		deadline := time.Now().Add(6 * time.Second)
		for time.Now().Before(deadline) {
			revision, err := stream.Revision(ctx)
			if err != nil {
				t.Fatal(err)
			}
			if revision <= sequence {
				time.Sleep(15 * time.Millisecond)
				continue
			}
			before := time.Now()
			im, rev, err := stream.Latest(ctx)
			if err != nil {
				t.Fatal(err)
			}
			copyTime := time.Since(before)
			if rev < revision || im.Bounds().Dx() != desktop.Width || im.Bounds().Dy() != desktop.Height {
				t.Fatal("bad frame")
			}
			sequence = rev
			matches := true
			for i, pt := range [][2]int{{48, 48}, {912, 48}, {48, 492}} {
				r, g, b, a := im.At(box.X-desktop.X+pt[0], box.Y-desktop.Y+box.Height-540+pt[1]).RGBA()
				c := [3]uint32{r, g, b}
				if covered {
					matches = matches && max(r, g, b)-min(r, g, b) < 7000 && r > 9000 && r < 58000
				} else {
					matches = matches && a == 65535 && c[i] > 45000 && c[i] > 23000+max(c[(i+1)%3], c[(i+2)%3])
				}
			}
			if matches {
				t.Logf("verified display update, covered=%t, copy=%s, elapsed=%s", covered, copyTime, time.Since(started))
				return
			}
		}
		t.Fatal("no expected frame before deadline", covered, sequence)
	}
	wait(false)
	started = time.Now()
	if _, err := fmt.Fprintln(stdin, "cover"); err != nil {
		t.Fatal(err)
	}
	reply(t, "COVERED")
	wait(true)
	stream.Close()
	if _, _, err := stream.Latest(ctx); err == nil {
		t.Fatal("returned stale pixels after close")
	}
}
