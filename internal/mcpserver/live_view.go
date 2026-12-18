package mcpserver

import (
	"context"
	"errors"
	"time"

	"example.com/codex-vision/internal/observation"
	"example.com/codex-vision/internal/platform"
)

// LiveView is the geometry of a delivered image. It grants no input authority.
type LiveView struct {
	Bounds        platform.Rect
	Width, Height int
}

// Scope belongs to the local panel, independent of the model's view ID.
// The ordinary desktop_act preflight still rechecks the live foreground.
func (s *Service) LiveViewInWindow(viewID, windowID string) bool {
	s.views.mu.Lock()
	defer s.views.mu.Unlock()
	v := s.views.current
	return s.ForegroundCapture && v != nil && v.ID == viewID && v.Window.ID == windowID
}

// OverlayView rejects drawings over a replaced window or a stale image.
// The panel never obtains a native window handle.
func (s *Service) OverlayView(ctx context.Context, id string) (LiveView, error) {
	return s.overlayGeometry(ctx, id, true)
}

// CaptionPlacement uses only the coordinate system of a visible foreground
// image. Animation within the same player must not block positioning text.
// This does not create an action view or relax any input or drawing guard.
func (s *Service) CaptionPlacement(ctx context.Context, id string) (LiveView, error) {
	return s.overlayGeometry(ctx, id, false)
}

func (s *Service) overlayGeometry(ctx context.Context, id string, still bool) (LiveView, error) {
	v, err := s.liveView(ctx)
	if err != nil {
		return LiveView{}, err
	}
	if v.ID != id || v.ImageWidth <= 0 || v.ImageHeight <= 0 ||
		(still && v.ImageSequence != s.Observer.Status().Sequence) || !v.Region.Includes(v.ImageBounds) {
		return LiveView{}, errors.New("stale annotation image; call desktop_observe")
	}
	return LiveView{v.ImageBounds, v.ImageWidth, v.ImageHeight}, nil
}

func (s *Service) liveView(ctx context.Context) (*agentView, error) {
	if err := s.Session.ObservationError(); err != nil {
		return nil, err
	}
	s.views.mu.Lock()
	v := s.views.current
	s.views.mu.Unlock()
	if v == nil || !time.Now().Before(v.Expires) {
		return nil, errors.New("no current view")
	}
	w, err := s.agentWindow(ctx, v.Window.ID)
	if err != nil {
		return nil, err
	}
	status := s.Observer.Status()
	if status.State != "running" || status.ID != v.ObservationID ||
		status.FocusVersion != v.FocusVersion || !sameAgentWindow(w, v.Window) || w.Title != v.Window.Title {
		return nil, errors.New("view context changed")
	}
	return v, nil
}

// LiveUpdate is for the foreground panel's opt-in task feed. Do not consume the
// agent's next delivery, create a view, extend a session or authorize actions.
func (s *Service) LiveUpdate(ctx context.Context, after uint64) (*observation.Frame, error) {
	if !s.Config.Images || s.Observer.Status().Sequence <= after {
		return nil, nil
	}
	release, err := s.lockTool(ctx, "desktop_observe")
	if err != nil {
		return nil, err
	}
	defer release()
	v, err := s.liveView(ctx)
	if err != nil {
		return nil, err
	}
	if err := s.chargeRead(); err != nil {
		return nil, err
	}
	f, err := s.Observer.FocusedFrame(ctx, v.ObservationID, v.FocusVersion, max(after, v.ObservedSequence))
	if err != nil || f == nil {
		return nil, err
	}
	current, err := s.liveView(ctx)
	if err != nil || current != v || !v.Region.Includes(f.Bounds) {
		return nil, errors.New("live feed context changed")
	}
	return f, nil
}
