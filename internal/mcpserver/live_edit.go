package mcpserver

import (
	"context"
	"slices"
	"time"

	"example.com/codex-vision/internal/platform"
)

// A host-local hint for one exact view. The MCP schema, other clients,
// verified actions and sequences cannot opt in via a magic timeout value.
func (v *Service) BeginLiveEditReview(viewID string) func() {
	v.views.mu.Lock()
	defer v.views.mu.Unlock()
	view := v.views.current
	if !v.ForegroundCapture || v.Config.Mode != "assist" || view == nil || view.ID != viewID || v.views.review != nil {
		return func() {}
	}
	v.views.review = view
	return func() {
		v.views.mu.Lock()
		if v.views.review == view {
			v.views.review = nil
		}
		v.views.mu.Unlock()
	}
}

// Track only a known insertion site. Cursor position is not evidence of
// keyboard focus. Other batches retain the normal visual wait.
func (v *Service) liveEditPoint(ctx context.Context, w platform.Window, steps []platform.Action) *platform.Point {
	if len(steps) == 2 && steps[0].Tool == "mouse_click" && steps[0].Button == "left" && steps[1].Tool == "keyboard_type" {
		return &platform.Point{X: steps[0].X, Y: steps[0].Y}
	}
	if len(steps) != 1 || steps[0].Tool != "keyboard_type" {
		return nil
	}
	reader, ok := v.Desktop.(interface {
		InsertionPoint(context.Context, platform.Window) (platform.Point, bool)
	})
	if !ok {
		return nil
	}
	check, cancel := context.WithTimeout(ctx, 25*time.Millisecond)
	defer cancel()
	windows, err := v.Session.DescribeWindows(check, []platform.Window{w})
	if err != nil || len(windows) != 1 || windows[0].ProcessAllowed == nil || !*windows[0].ProcessAllowed ||
		!slices.Contains(v.Config.AllowedProcesses, windows[0].AllowedProcess) {
		return nil
	}
	point, ok := reader.InsertionPoint(check, w)
	if !ok || check.Err() != nil || !w.Bounds.Contains(point.X, point.Y) {
		return nil
	}
	return &point
}
