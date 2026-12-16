package observation

import (
	"bytes"
	"context"
	"image"
	_ "image/jpeg"
	"time"

	"example.com/codex-vision/internal/platform"
	"example.com/codex-vision/internal/vision"
)

// A delivery owns its metadata and shares only the immutable capture bytes.
type frameDelivery struct {
	frame             Frame
	selected          image.Rectangle // relative to the capture origin, in desktop units
	quality, maxWidth int
}

// FocusedFrame samples the existing task capture without advancing the MCP
// delta base. A changed focus or revocation during encoding discards the frame.
func (m *Manager) FocusedFrame(ctx context.Context, id string, focus, after uint64) (*Frame, error) {
	m.mu.Lock()
	current := func() bool {
		return id != "" && m.status.ID == id && m.status.Mode == "task" &&
			m.status.State == "running" && m.status.FocusVersion == focus &&
			m.opts.WatchRegion != nil && m.latest != nil && m.latest.Sequence > after
	}
	if !current() {
		m.mu.Unlock()
		return nil, nil
	}
	plan := focusedDelivery(m.latest, m.opts)
	m.mu.Unlock()
	frame, err := plan.render(ctx)
	if err != nil {
		return nil, err
	}
	if err := m.check(); err != nil {
		return nil, err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if !current() || m.latest.Bounds != plan.frame.Bounds || ctx.Err() != nil {
		return nil, ctx.Err()
	}
	m.status.ImagesReturned++
	return frame, nil
}

func focusedDelivery(frame *Frame, o Options) frameDelivery {
	full := *frame
	full.Diagnostics = copyDiagnostic(frame.Diagnostics)
	scope := frame.Bounds
	if o.WatchRegion != nil {
		scope = *o.WatchRegion
	}
	full.FullBounds = scope
	x, y := scope.X-full.Bounds.X, scope.Y-full.Bounds.Y
	return frameDelivery{full, image.Rect(x, y, x+scope.Width, y+scope.Height), o.Quality, o.ModelMaxWidth}
}

// Caller holds the manager lock while selecting the delta and its base.
func (m *Manager) regionDelivery(after uint64) frameDelivery {
	plan := focusedDelivery(m.latest, m.opts)
	full := &plan.frame
	selected := plan.selected
	base := uint64(0)
	kind := "full"
	imageReason := "no_accumulated_delta"
	switch {
	case !m.opts.Regions:
		imageReason = "regions_disabled"
	case m.pendingFull:
		imageReason = "context_refresh"
	case after != m.deliveredSequence:
		imageReason = "base_mismatch"
	case time.Since(m.lastFull) >= 30*time.Second:
		imageReason = "periodic_context"
	case !m.dirty.Empty():
		imageReason = "large_change"
	}
	if m.opts.Regions && !m.pendingFull && after == m.deliveredSequence && time.Since(m.lastFull) < 30*time.Second && !m.dirty.Empty() {
		dirty := m.dirty.Intersect(selected)
		if !dirty.Empty() && int64(dirty.Dx())*int64(dirty.Dy())*100 < int64(selected.Dx())*int64(selected.Dy())*60 {
			selected = dirty
			kind = "region"
			imageReason = "changed_region"
			base = m.deliveredSequence
		}
	}
	if full.Diagnostics != nil {
		full.Diagnostics.Delivery = "observation_next"
		full.Diagnostics.Image = imageReason
		full.Diagnostics.AccumulatedBounds = desktopRect(m.dirty, full.Bounds)
		if full.Sequence > m.deliveredSequence {
			full.Diagnostics.Coalesced = full.Sequence - m.deliveredSequence - 1
		}
	}
	plan.selected = selected
	full.BaseSequence = base
	full.Kind = kind
	return plan
}

// Prefer native pixels around a small stable edit. Keep a generous margin,
// never extend past the watched window, and keep the original frame for
// broad changes or if a detail would cost as many pixels as the whole image.
func (p frameDelivery) renderAction(ctx context.Context, source image.Image, change image.Rectangle) (*Frame, error) {
	f := p.frame
	area := p.selected
	change = change.Intersect(area)
	if source == nil || change.Empty() || source.Bounds().Size() != image.Pt(f.Bounds.Width, f.Bounds.Height) {
		return p.render(ctx)
	}
	w, h := min(area.Dx(), max(720, change.Dx()+320)), min(area.Dy(), max(448, change.Dy()+240))
	if w > p.maxWidth || int64(w)*int64(h)*100 >= int64(f.Width)*int64(f.Height)*55 {
		return p.render(ctx)
	}
	x := max(area.Min.X, min(area.Max.X-w, (change.Min.X+change.Max.X-w)/2))
	y := max(area.Min.Y, min(area.Max.Y-h, (change.Min.Y+change.Max.Y-h)/2))
	rect := image.Rect(x, y, x+w, y+h)
	if !rect.In(area) || !change.In(rect) {
		return p.render(ctx)
	}
	im := cropImage(source, rect.Add(source.Bounds().Min))
	f.Bounds.X += x
	f.Bounds.Y += y
	f.Bounds.Width, f.Bounds.Height = w, h
	if f.Cursor != nil && f.Bounds.Contains(f.Cursor.X, f.Cursor.Y) {
		im = vision.WithCursorMarker(im, f.Cursor.X-f.Bounds.X, f.Cursor.Y-f.Bounds.Y)
	}
	var err error
	f.Kind = "detail"
	f.Data, f.MIME, f.Width, f.Height, err = vision.Encode(ctx, im, "jpeg", max(85, p.quality), p.maxWidth)
	return &f, err
}

// Decode once, then encode directly from the selected pixels at delivery size.
func (p frameDelivery) render(ctx context.Context) (*Frame, error) {
	f := p.frame
	bounds := f.Bounds
	crop := p.selected != image.Rect(0, 0, bounds.Width, bounds.Height)
	if !crop && (p.maxWidth == 0 || f.Width <= p.maxWidth) {
		return &f, ctx.Err()
	}
	im, _, err := image.Decode(bytes.NewReader(f.Data))
	if err != nil {
		return nil, err
	}
	if crop {
		b := im.Bounds()
		// Round outward so a scaled capture still covers every requested edge.
		r := image.Rect(
			p.selected.Min.X*b.Dx()/bounds.Width,
			p.selected.Min.Y*b.Dy()/bounds.Height,
			(p.selected.Max.X*b.Dx()+bounds.Width-1)/bounds.Width,
			(p.selected.Max.Y*b.Dy()+bounds.Height-1)/bounds.Height,
		).Add(b.Min).Intersect(b)
		im = cropImage(im, r)
		x0, y0 := (r.Min.X-b.Min.X)*bounds.Width/b.Dx(), (r.Min.Y-b.Min.Y)*bounds.Height/b.Dy()
		x1, y1 := (r.Max.X-b.Min.X)*bounds.Width/b.Dx(), (r.Max.Y-b.Min.Y)*bounds.Height/b.Dy()
		f.Bounds = platform.Rect{X: bounds.X + x0, Y: bounds.Y + y0, Width: x1 - x0, Height: y1 - y0}
	}
	f.Data, f.MIME, f.Width, f.Height, err = vision.Encode(ctx, im, "jpeg", p.quality, p.maxWidth)
	if err != nil {
		return nil, err
	}
	return &f, nil
}

func nextInterval(base, current, ceiling time.Duration, unchanged int) time.Duration {
	if unchanged < 3 {
		return base
	}
	return min(ceiling, current*2)
}
