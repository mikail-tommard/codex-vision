package mcpserver

import (
	"context"
	"errors"
	"image"
	"slices"
	"strings"
	"unicode/utf8"

	"example.com/codex-vision/internal/platform"
)

// VideoText is only called on the panel's private LIVE channel. It has no
// tool registration, encoded image, action view, history entry or transcript.
// The revision is meaningful only for the same crop in the same stream.
func (st *LiveStream) VideoText(ctx context.Context, region platform.Rect, after uint64) ([]platform.VideoTextLine, uint64, error) {
	source, canCrop := st.source.(interface {
		VideoFrame(context.Context, int, platform.Rect) (*image.RGBA, error)
	})
	reader, canRead := st.service.Desktop.(interface {
		ReadVideoText(context.Context, *image.RGBA) ([]platform.VideoTextLine, error)
	})
	display := slices.IndexFunc(st.displays, func(m platform.Monitor) bool { return m.Bounds.Includes(region) })
	if !canCrop || !canRead || display < 0 || region.Width < 160 || region.Height < 90 || region.Width > 12_000_000/region.Height {
		return nil, 0, errors.New("invalid or unavailable player")
	}
	revision, err := st.Revision(ctx)
	if err != nil || revision == 0 || revision == after {
		return nil, revision, err
	}
	local := region
	local.X -= st.displays[display].Bounds.X
	local.Y -= st.displays[display].Bounds.Y
	var frame *image.RGBA
	err = st.service.panelRead(ctx, func(ctx context.Context) error {
		if st.closed.Load() {
			return errors.New("display stream is closed")
		}
		var err error
		frame, err = source.VideoFrame(ctx, display, local)
		return err
	})
	if err != nil || frame == nil || frame.Bounds() != image.Rect(0, 0, region.Width, region.Height) {
		return nil, 0, errors.New("no current player image")
	}
	// Release the observation lane before Vision starts. Speech and user
	// actions must never wait for OCR. Recheck authorization after the read.
	lines, err := reader.ReadVideoText(ctx, frame)
	if err != nil {
		return nil, 0, err
	}
	if _, err := st.Revision(ctx); err != nil {
		return nil, 0, err
	}
	out := make([]platform.VideoTextLine, 0, 10)
	for _, line := range lines {
		if !(platform.Rect{Width: region.Width, Height: region.Height}).Includes(line.Bounds) ||
			len(line.Text) > 256 || !utf8.ValidString(line.Text) || unicodeControl(line.Text) {
			continue
		}
		line.Text = strings.Join(strings.Fields(line.Text), " ")
		latin := 0
		for _, r := range line.Text {
			if r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' {
				latin++
			}
		}
		if latin < 2 || latin*3 < utf8.RuneCountInString(line.Text) {
			continue
		}
		line.Bounds.X += region.X
		line.Bounds.Y += region.Y
		out = append(out, line)
	}
	// Prefer large, readable titles when the frame is very dense.
	slices.SortStableFunc(out, func(a, b platform.VideoTextLine) int { return b.Bounds.Height - a.Bounds.Height })
	return out[:min(len(out), 10)], revision, ctx.Err()
}
