package mcpserver

import (
	"context"
	"crypto/sha256"
	"errors"
	"image"
	"slices"
	"strings"
	"sync/atomic"
	"time"

	"example.com/codex-vision/internal/observation"
	"example.com/codex-vision/internal/platform"
	"example.com/codex-vision/internal/vision"
)

// LiveSnapshot is read-only. Its identifier is deliberately separate from
// agentView: it can never authorize desktop_act, mouse input or window focus.
type LiveSnapshot struct {
	ID       string
	View     LiveView
	Monitors []platform.Monitor
	Windows  []platform.Window
	Window   *platform.Window
	Image    []byte
	MIME     string
	Digest   [32]byte
	Expires  time.Time
	Sequence uint64
	sample   observation.VisualSample
}

// LiveStream belongs to a single panel session. No MCP tool can open it.
// The OS replaces the most recent surfaces between tasks. Only tasks request
// encoded images. Opt-in video labels use a local crop without encoding.
type LiveStream struct {
	service  *Service
	displays []platform.Monitor
	source   platform.DisplayStream
	closed   atomic.Bool
}

// Check on a new human request, and once more if the first tool still
// finds the guard latched. Never activate a window or accept a mismatch.
func (s *Service) RecheckPanelFocus(ctx context.Context) {
	if !s.ForegroundCapture || !s.recovery.status().Required {
		return
	}
	var current platform.Window
	err := s.panelRead(ctx, func(ctx context.Context) error {
		var err error
		current, err = s.observationForeground(ctx)
		return err
	})
	if err == nil && current.Bounds.Valid() && current.Process != "" {
		s.recovery.confirm(current.ID)
	}
}

func (s *Service) OpenLiveStream(ctx context.Context) (*LiveStream, error) {
	provider, ok := s.Desktop.(platform.DisplayStreamer)
	if !s.ForegroundCapture || !s.Config.Images || !ok {
		return nil, errors.New("live display streaming unavailable")
	}
	st := &LiveStream{service: s}
	err := s.panelRead(ctx, func(ctx context.Context) error {
		s.mu.Lock()
		existing := s.panelStream != nil
		s.mu.Unlock()
		if existing {
			return errors.New("display stream already open")
		}
		ms, err := s.Desktop.Monitors(ctx)
		if err != nil {
			return err
		}
		b, err := platform.Bounds(ms)
		if err != nil {
			return err
		}
		if err := vision.Validate(image.Rect(0, 0, b.Width, b.Height)); err != nil {
			return err
		}
		st.displays = slices.Clone(ms)
		st.source, err = provider.OpenDisplayStream(ctx, ms)
		if err != nil {
			return err
		}
		if st.source == nil {
			return errors.New("missing stream source")
		}
		// panelRead serializes concurrent opens on the observation lane.
		s.mu.Lock()
		s.panelStream = st
		s.mu.Unlock()
		return nil
	})
	if err != nil {
		st.Close()
		return nil, err
	}
	return st, nil
}

func (st *LiveStream) Close() {
	if st == nil || st.closed.Swap(true) {
		return
	}
	if st.source != nil {
		st.source.Close()
	}
	st.service.mu.Lock()
	if st.service.panelStream == st {
		st.service.panelStream = nil
	}
	st.service.mu.Unlock()
}

func (st *LiveStream) Revision(ctx context.Context) (uint64, error) {
	if st.closed.Load() || !st.service.Config.Images {
		return 0, errors.New("display stream is closed")
	}
	if err := st.service.Session.ObservationError(); err != nil {
		return 0, err
	}
	ms, err := st.service.Desktop.Monitors(ctx)
	if err != nil || !slices.Equal(ms, st.displays) {
		return 0, errors.New("display layout changed")
	}
	return st.source.Revision(ctx)
}

func (st *LiveStream) Snapshot(ctx context.Context, previous *LiveSnapshot) (*LiveSnapshot, error) {
	return st.snapshot(ctx, previous, 1920)
}

// CompactOverview accompanies an independent full-detail foreground view.
// The display layout and the read-only view's desktop bounds stay unchanged.
func (st *LiveStream) CompactOverview(ctx context.Context) (*LiveSnapshot, error) {
	return st.snapshot(ctx, nil, 960)
}

func (st *LiveStream) snapshot(ctx context.Context, previous *LiveSnapshot, maxWidth int) (*LiveSnapshot, error) {
	if st.closed.Load() {
		return nil, errors.New("display stream is closed")
	}
	return st.service.liveScreen(ctx, "desktop", st, previous, maxWidth)
}

// LocateText reads the already shared display surface, even when Accessibility
// cannot determine the focused window. It produces only a local highlight.
func (st *LiveStream) LocateText(ctx context.Context, label string) (platform.Rect, error) {
	var target platform.Rect
	reader, ok := st.service.Desktop.(interface {
		LocateImageText(context.Context, image.Image, string) (platform.Rect, error)
	})
	if !ok || !st.service.Config.Images || st.closed.Load() || label == "" || len(label) > 256 || unicodeControl(label) {
		return target, errors.New("live text search unavailable")
	}
	err := st.service.panelRead(ctx, func(ctx context.Context) error {
		if _, err := st.Revision(ctx); err != nil {
			return err
		}
		b, err := platform.Bounds(st.displays)
		if err != nil {
			return err
		}
		im, revision, err := st.source.Latest(ctx)
		if err != nil || revision == 0 || im == nil || im.Bounds() != image.Rect(0, 0, b.Width, b.Height) {
			return errors.New("no current display image")
		}
		hit, err := reader.LocateImageText(ctx, im, label)
		if err != nil || !hit.Valid() || !(platform.Rect{Width: b.Width, Height: b.Height}).Includes(hit) {
			return errors.New("no unique text match")
		}
		if _, err := st.Revision(ctx); err != nil {
			return err
		}
		hit.X += b.X
		hit.Y += b.Y
		for _, display := range st.displays {
			if display.Bounds.Includes(hit) {
				target = hit
				return nil
			}
		}
		return errors.New("text outside displays")
	})
	if err != nil {
		return platform.Rect{}, err
	}
	return target, nil
}

func (s *Service) panelRead(ctx context.Context, read func(context.Context) error) error {
	if !s.ForegroundCapture {
		return errors.New("only available in the panel")
	}
	ctx, cancel := context.WithTimeout(ctx, time.Duration(s.Config.TimeoutMS)*time.Millisecond)
	defer cancel()
	unlock, err := s.lockTool(ctx, "desktop_observe")
	if err != nil {
		return err
	}
	defer unlock()
	return s.withLocalRead(ctx, func() error {
		if err := s.Session.ObservationError(); err != nil {
			return err
		}
		if err := s.chargeRead(); err != nil {
			return err
		}
		if err := read(ctx); err != nil {
			return err
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		return s.Session.ObservationError()
	})
}

func (s *Service) LiveWindows(ctx context.Context) ([]platform.Window, error) {
	var windows []platform.Window
	err := s.panelRead(ctx, func(ctx context.Context) error {
		var err error
		windows, err = s.Desktop.Windows(ctx)
		return err
	})
	if err != nil {
		return nil, err
	}
	return windows, nil
}

// MissingLiveForeground identifies a gap in the native foreground read.
// Permission failures, ambiguous targets and mismatched windows are distinct.
func MissingLiveForeground(reason string) bool {
	return reason == "no visible foreground window" ||
		strings.HasPrefix(reason, "cannot read focused application (native error -25212;") ||
		strings.HasPrefix(reason, "cannot read focused application (native error -25204;") ||
		strings.HasPrefix(reason, "no accessible focused window (native error -25212;")
}

// The panel can resign key status just before macOS publishes the next
// focused window. Allow one short read-only recheck for that gap. Never
// retry activation, input, identity mismatches or the final focus check.
func (s *Service) observationForeground(ctx context.Context) (platform.Window, error) {
	w, err := s.Desktop.Active(ctx)
	if err == nil || !s.ForegroundCapture || ctx.Err() != nil || w.ID != "" {
		return w, err
	}
	if !MissingLiveForeground(err.Error()) {
		return w, err
	}
	select {
	case <-ctx.Done():
		return platform.Window{}, ctx.Err()
	case <-time.After(45 * time.Millisecond):
	}
	if err := s.Session.ObservationError(); err != nil {
		return platform.Window{}, err
	}
	return s.Desktop.Active(ctx)
}

// LiveInputWindow identifies a candidate for an early desktop_observe.
// It never changes focus or creates a view. Observation and actuation still
// validate the requested window independently.
func (s *Service) LiveInputWindow(ctx context.Context) string {
	return s.liveInputWindow(ctx, nil)
}

// LiveRefreshWindow rejects a changed document or capture scope before the
// panel requests an additional observation of an unconfirmed action.
func (s *Service) LiveRefreshWindow(ctx context.Context, expected platform.Window) string {
	return s.liveInputWindow(ctx, &expected)
}

func (s *Service) liveInputWindow(ctx context.Context, expected *platform.Window) string {
	if !s.ForegroundCapture || s.Config.Mode != "assist" || !s.Config.Images || s.recovery.status().Required {
		return ""
	}
	var id string
	err := s.panelRead(ctx, func(ctx context.Context) error {
		read := s.Desktop.Active
		if expected == nil {
			read = s.observationForeground
		}
		w, err := read(ctx)
		if err != nil {
			return err
		}
		if !w.Bounds.Valid() || w.Process == "" || w.ID == "" {
			return nil
		}
		if expected != nil && (!sameAgentWindow(w, *expected) || w.Title != expected.Title) {
			return nil
		}
		// Use the same native process verification as desktop_observe.
		// A signed clone retains its raw path for window identity checks.
		windows, err := s.Session.DescribeWindows(ctx, []platform.Window{w})
		if err != nil {
			return err
		}
		// The panel's current list can be narrower than the session grants.
		// Check the verified grant against both, never the clone name alone.
		info := windows[0]
		if info.ProcessAllowed != nil && *info.ProcessAllowed && slices.Contains(s.Config.AllowedProcesses, info.AllowedProcess) {
			id = w.ID
		}
		return nil
	})
	if err != nil {
		return ""
	}
	return id
}

func windowByID(windows []platform.Window, id string) (*platform.Window, error) {
	var found *platform.Window
	for i, w := range windows {
		if w.ID != id {
			continue
		}
		if found != nil || !w.Bounds.Valid() || w.Process == "" {
			return nil, errors.New("ambiguous window")
		}
		found = &windows[i]
	}
	if found == nil {
		return nil, errors.New("window unavailable")
	}
	return found, nil
}

// Capture only the scope granted by the panel for this turn. Never use a
// display crop as a substitute for a hidden or unavailable application window.
func (s *Service) LiveScreen(ctx context.Context, id string) (*LiveSnapshot, error) {
	return s.liveScreen(ctx, id, nil, nil, 1920)
}

func (s *Service) liveScreen(ctx context.Context, id string, stream *LiveStream, previous *LiveSnapshot, maxWidth int) (*LiveSnapshot, error) {
	if !s.Config.Images || id == "" {
		return nil, errors.New("screen sharing is disabled")
	}
	var shot LiveSnapshot
	err := s.panelRead(ctx, func(ctx context.Context) error {
		var im image.Image
		var err error
		if id == "desktop" {
			shot.Monitors, err = s.Desktop.Monitors(ctx)
			if err != nil {
				return err
			}
			shot.View.Bounds, err = platform.Bounds(shot.Monitors)
			if err != nil {
				return err
			}
		} else {
			shot.Windows, err = s.Desktop.Windows(ctx)
			if err != nil {
				return err
			}
			shot.Window, err = windowByID(shot.Windows, id)
			if err != nil {
				return err
			}
			shot.View.Bounds = shot.Window.Bounds
		}
		b := shot.View.Bounds
		if err = vision.Validate(image.Rect(0, 0, b.Width, b.Height)); err != nil {
			return err
		}
		if stream != nil {
			if stream.closed.Load() || !slices.Equal(shot.Monitors, stream.displays) {
				return errors.New("display stream or layout changed")
			}
			im, shot.Sequence, err = stream.source.Latest(ctx)
		} else if shot.Window == nil {
			im, err = s.Desktop.Capture(ctx, b)
		} else {
			provider, ok := s.Desktop.(interface {
				CaptureWindow(context.Context, platform.Window) (image.Image, error)
			})
			if !ok {
				return errors.New("isolated window capture unavailable")
			}
			im, err = provider.CaptureWindow(ctx, *shot.Window)
		}
		if err != nil {
			return err
		}
		if im == nil || im.Bounds().Dx() != b.Width || im.Bounds().Dy() != b.Height {
			return errors.New("incorrect snapshot dimensions")
		}
		if err = s.Session.ObservationError(); err != nil {
			return err
		}
		if stream != nil {
			if stream.closed.Load() || shot.Sequence == 0 {
				return errors.New("no current display frame")
			}
			shot.sample = observation.SampleVisual(im)
			if previous != nil && previous.Sequence != 0 && !shot.sample.ChangedFrom(previous.sample) {
				// Return only the sequence so a blinking caret cannot trigger
				// repeated encodes or consume the model's context.
				shot = LiveSnapshot{Sequence: shot.Sequence}
				return nil
			}
		}
		shot.Image, shot.MIME, shot.View.Width, shot.View.Height, err = vision.Encode(ctx, im, "jpeg", 85, maxWidth)
		if err != nil {
			return err
		}
		shot.Digest = sha256.Sum256(shot.Image)
		if shot.Window != nil {
			current, err := s.Desktop.Windows(ctx)
			if err != nil {
				return err
			}
			w, err := windowByID(current, id)
			if err != nil || !sameAgentWindow(*w, *shot.Window) || w.Title != shot.Window.Title {
				return errors.New("window changed during capture")
			}
			shot.Windows = nil
		} else {
			// A browser/editor can have no matching Accessibility window.
			// Inventory is supplementary to an authorized display frame.
			// Only query it for frames that will actually be delivered.
			if windows, e := s.Desktop.Windows(ctx); e == nil {
				shot.Windows = windows
			}
			current, err := s.Desktop.Monitors(ctx)
			if err != nil || !slices.Equal(current, shot.Monitors) {
				return errors.New("display layout changed")
			}
		}
		if stream != nil && stream.closed.Load() {
			return errors.New("display stream ended during capture")
		}
		shot.Expires = time.Now().Add(20 * time.Second)
		shot.ID, err = opaqueID()
		return err
	})
	if err != nil {
		return nil, err
	}
	return &shot, nil
}

func (s *Service) LiveScreenOverlay(ctx context.Context, shot *LiveSnapshot) (LiveView, error) {
	if shot == nil || shot.Window != nil || !s.Config.Images || !time.Now().Before(shot.Expires) {
		return LiveView{}, errors.New("only current visible desktop snapshots can be annotated")
	}
	err := s.panelRead(ctx, func(ctx context.Context) error {
		current, err := s.Desktop.Monitors(ctx)
		if err != nil || !slices.Equal(current, shot.Monitors) {
			return errors.New("display layout changed")
		}
		return nil
	})
	return shot.View, err
}
