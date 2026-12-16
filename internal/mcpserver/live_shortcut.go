package mcpserver

import (
	"context"
	"errors"
	"strings"
	"time"

	"example.com/codex-vision/internal/platform"
)

// LiveShortcut runs a single local command from the panel, never from a model
// or a screen string. Only the explicit text search needs an image.
// All input uses the ordinary action pipeline, including native revalidation.
func (s *Service) LiveShortcut(ctx context.Context, kind, label, speed string) (platform.Rect, error) {
	var empty platform.Rect
	ctx, cancel := context.WithTimeout(ctx, time.Duration(s.Config.TimeoutMS)*time.Millisecond)
	defer cancel()
	release, err := s.lockTool(ctx, "desktop_act")
	if err != nil {
		return empty, err
	}
	defer release()
	if !s.ForegroundCapture || s.recovery.status().Required || s.Observer.Status().State == "running" {
		return empty, errors.New("panel unavailable or task still active")
	}
	if err := s.Session.ObservationError(); err != nil {
		return empty, err
	}
	if err := s.chargeRead(); err != nil {
		return empty, err
	}
	w, err := s.agentWindow(ctx, "")
	if err != nil || !w.Bounds.Valid() {
		return empty, errors.New("no foreground window")
	}
	target := w.Bounds
	a := platform.Action{WindowID: w.ID, Motion: speed}
	switch kind {
	case "center":
		return w.Bounds, nil
	case "text":
		// OCR is strictly local, read-only and available to the panel only.
		// Its rectangle is never a control identity or a desktop_act view.
		reader, ok := s.Desktop.(interface {
			LocateText(context.Context, platform.Rect, string) (platform.Rect, error)
		})
		if !ok || !s.Config.Images || label == "" || len(label) > 256 || unicodeControl(label) {
			return empty, errors.New("local text search unavailable")
		}
		err = s.withLocalRead(ctx, func() error {
			if err := s.Session.ObservationError(); err != nil {
				return err
			}
			var e error
			target, e = reader.LocateText(ctx, w.Bounds, label)
			return e
		})
		if err != nil || !target.Valid() || !w.Bounds.Includes(target) {
			return empty, errors.New("text target unavailable")
		}
		fresh, err := s.agentWindow(ctx, w.ID)
		if err != nil || ctx.Err() != nil || s.Session.ObservationError() != nil ||
			!sameAgentWindow(fresh, w) || fresh.Title != w.Title {
			return empty, errors.New("text context changed")
		}
		return target, nil
	case "hint", "point", "click":
		if label == "" || len(label) > 256 || unicodeControl(label) {
			return empty, errors.New("invalid label")
		}
		const limit = 500
		raw, err := s.readControls(ctx, w, limit)
		if err != nil || raw.Truncated {
			return empty, errors.New("incomplete controls")
		}
		var button *platform.UIControl
		for i, c := range raw.Controls {
			if c.Role == "AXButton" && strings.EqualFold(c.Label, label) {
				if button != nil {
					return empty, errors.New("ambiguous button")
				}
				button = &raw.Controls[i]
			}
		}
		if button == nil || !w.Bounds.Includes(button.Bounds) {
			return empty, errors.New("button not found")
		}
		target = button.Bounds
		if kind == "hint" {
			return target, nil
		}
		if button.Enabled == nil || !*button.Enabled || button.Identity == "" || raw.Context == nil {
			return empty, errors.New("button disabled or no native identity")
		}
		a.ControlExpected = button
		a.ContextExpected = raw.Context
		a.ControlUniqueSelector = true
		a.ControlMaxNodes = limit
		a.X, a.Y = target.X+target.Width/2, target.Y+target.Height/2
		a.Tool = "mouse_move"
		if kind == "click" {
			a.Tool = "mouse_click"
			a.Button = "left"
			a.Count = 1
		}
	case "up", "down":
		a.Tool = "mouse_scroll"
		a.Delta = 360
		if kind == "down" {
			a.Delta = -360
		}
	case "PAGEUP", "PAGEDOWN", "TAB":
		a.Tool = "keyboard_press"
		a.Keys = []string{kind}
	default:
		return empty, errors.New("unknown local command")
	}
	s.views.mu.Lock()
	s.views.current = nil
	s.views.mu.Unlock()
	_, err = s.action(ctx, a)
	return target, err
}
