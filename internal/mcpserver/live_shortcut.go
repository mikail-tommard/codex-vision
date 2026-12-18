package mcpserver

import (
	"context"
	"errors"
	"slices"
	"strings"
	"time"

	"example.com/codex-vision/internal/platform"
)

// LiveShortcut runs a single local command from the panel, never from a model
// or a screen string. Only the explicit text search needs an image.
// All input uses the ordinary action pipeline, including native revalidation.
func (s *Service) LiveShortcut(ctx context.Context, kind, label, speed string) (platform.Rect, error) {
	return s.liveShortcut(ctx, kind, label, speed, 1, nil)
}

// LiveButton holds one observed control, never a click or an authorization.
// The panel discards it on a changed transcript, scope, timeout or new turn.
type LiveButton struct {
	window  platform.Window
	control platform.UIControl
	context *platform.UIContext
	until   time.Time
}

func (s *Service) PreviewButton(ctx context.Context, label string) (platform.Rect, *LiveButton, error) {
	var button LiveButton
	r, err := s.liveShortcut(ctx, "hint", label, "rapid", 1, &button)
	if err != nil || button.context == nil || button.control.Identity == "" {
		return r, nil, err
	}
	return r, &button, nil
}

func (s *Service) UseLiveButton(ctx context.Context, kind, label, speed string, candidate *LiveButton) (platform.Rect, error) {
	if candidate == nil || (kind != "point" && kind != "click") {
		return platform.Rect{}, errors.New("invalid prepared button")
	}
	return s.liveShortcut(ctx, kind, label, speed, 1, candidate)
}

// LiveNavigation is restricted to a final, explicit panel command. It never
// clicks, types, switches apps, reads pixels or retries failed input.
func (s *Service) LiveNavigation(ctx context.Context, kind, speed string, count int) error {
	if count < 2 || count > 5 {
		return errors.New("invalid navigation count")
	}
	switch kind {
	case "up", "down", "PAGEUP", "PAGEDOWN", "TAB":
		_, err := s.liveShortcut(ctx, kind, "", speed, count, nil)
		return err
	}
	return errors.New("unsupported repeated navigation")
}

func (s *Service) liveShortcut(ctx context.Context, kind, label, speed string, count int, candidate *LiveButton) (platform.Rect, error) {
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
	if err != nil || !w.Bounds.Valid() || w.ID == "" {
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
		var button *platform.UIControl
		var document *platform.UIContext
		if candidate != nil && kind != "hint" {
			// Skip only discovery. The ordinary input gate still resolves
			// the document, unique selector and identity AFTER any approval.
			if time.Now().After(candidate.until) || !sameAgentWindow(candidate.window, w) ||
				candidate.window.Title != w.Title || !strings.EqualFold(candidate.control.Label, label) {
				return empty, errors.New("speech target changed")
			}
			button, document = &candidate.control, candidate.context
		} else {
			raw, err := s.readControls(ctx, w, limit)
			if err != nil || raw.Truncated {
				return empty, errors.New("incomplete controls")
			}
			document = raw.Context
			for i, c := range raw.Controls {
				if c.Role == "AXButton" && strings.EqualFold(c.Label, label) {
					if button != nil {
						return empty, errors.New("ambiguous button")
					}
					button = &raw.Controls[i]
				}
			}
		}
		if button == nil || !w.Bounds.Includes(button.Bounds) {
			return empty, errors.New("button not found")
		}
		target = button.Bounds
		if kind == "hint" {
			if candidate != nil {
				*candidate = LiveButton{window: w, control: *button, context: document, until: time.Now().Add(time.Second)}
			}
			return target, nil
		}
		if button.Enabled == nil || !*button.Enabled || button.Identity == "" || document == nil {
			return empty, errors.New("button disabled or no native identity")
		}
		a.ControlExpected = button
		a.ContextExpected = document
		a.ControlUniqueSelector = true
		a.ControlFoldLabel = true
		a.ControlMaxNodes = limit
		a.X, a.Y = target.X+target.Width/2, target.Y+target.Height/2
		a.Tool = "mouse_move"
		if kind == "click" {
			a.Tool = "mouse_click"
			a.Button = "left"
			a.Count = 1
		}
	case "up", "down":
		// In Apple Terminal a wheel event targets the pointer, which can
		// still be over the panel. Page keys go to the focused terminal.
		// Require both grants and use the normal keyboard approval path.
		if w.Process == "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal" &&
			s.Config.LocalApproval && slices.Contains(s.Config.Allow, "mouse_scroll") && slices.Contains(s.Config.Allow, "keyboard_press") {
			a.Tool = "keyboard_press"
			a.Keys = []string{"PAGEUP"}
			if kind == "down" {
				a.Keys[0] = "PAGEDOWN"
			}
			break
		}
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
	for i := range count {
		if i > 0 {
			// Give the target a turn through its event loop and stop before
			// the next input if focus or the document changed.
			select {
			case <-ctx.Done():
				return empty, ctx.Err()
			case <-time.After(50 * time.Millisecond):
			}
			if err := s.chargeRead(); err != nil {
				return empty, err
			}
			fresh, err := s.agentWindow(ctx, w.ID)
			if err != nil || !sameAgentWindow(fresh, w) || fresh.Title != w.Title || s.Session.ObservationError() != nil ||
				s.recovery.status().Required || s.Observer.Status().State == "running" {
				return empty, errors.New("navigation context changed")
			}
		}
		if _, err := s.action(ctx, a); err != nil {
			return empty, err
		}
	}
	return target, nil
}
