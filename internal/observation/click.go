package observation

import (
	"fmt"
	"hash/maphash"
	"image"

	"example.com/codex-vision/internal/platform"
)

// Only the panel can request these fingerprints. Keep neither a second raw
// screenshot nor a reference to mutable sampler buffers in a delivered view.
// The cursor marker, JPEG encoding and model scaling happen on a separate path.
const clickTile = 16

type ClickReference struct {
	capture, area platform.Rect
	columns       int
	seed          maphash.Seed
	tiles         []uint64
}

func clickPixels(source image.Image, capture, area platform.Rect) *image.RGBA {
	src, ok := source.(*image.RGBA)
	if !ok || !capture.Includes(area) || src.Bounds().Size() != image.Pt(capture.Width, capture.Height) {
		return nil
	}
	if capture == area {
		return src
	}
	return view(src, capture, area).(*image.RGBA)
}

// Hash whole native tiles including the outermost partial row/column.
func (r *ClickReference) digest(src *image.RGBA, x, y int) uint64 {
	x += src.Rect.Min.X
	y += src.Rect.Min.Y
	w, h := 4*min(clickTile, src.Rect.Max.X-x), min(clickTile, src.Rect.Max.Y-y)
	var tile [clickTile * clickTile * 4]byte
	i := src.PixOffset(x, y)
	for row := range h {
		copy(tile[row*w:], src.Pix[i:i+w])
		i += src.Stride
	}
	return maphash.Bytes(r.seed, tile[:h*w])
}

func (f *Frame) bindClickReference(source image.Image, capture platform.Rect) {
	src := clickPixels(source, capture, f.Bounds)
	if src == nil {
		return
	}
	cols := (f.Bounds.Width + clickTile - 1) / clickTile
	rows := (f.Bounds.Height + clickTile - 1) / clickTile
	r := &ClickReference{capture: capture, area: f.Bounds, columns: cols, seed: maphash.MakeSeed(), tiles: make([]uint64, cols*rows)}
	for y := range rows {
		for x := range cols {
			r.tiles[y*cols+x] = r.digest(src, x*clickTile, y*clickTile)
		}
	}
	f.ClickReference = r
}

// ClickMatches runs inside the pre-input callback, after ActAndWait has
// obtained a fresh baseline and the host has checked the foreground. A slow
// window check may span more samples. Use the latest raw pixels, including
// changes that haven't reached the global stability threshold.
func (m *Manager) ClickMatches(id string, focus uint64, ref *ClickReference, x, y int) (bool, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if !m.opts.LocalClicks || m.waiters == 0 || m.preview == nil ||
		m.status.State != "running" || m.status.ID != id || m.focusEpoch != focus {
		return false, fmt.Errorf("stale view: observation or attention changed before click")
	}
	return ref.matches(m.actionSource, m.preview.Bounds, x, y), nil
}

func (r *ClickReference) matches(source image.Image, capture platform.Rect, x, y int) bool {
	if r == nil || !r.area.Contains(x, y) || capture != r.capture {
		return false
	}
	src := clickPixels(source, capture, r.area)
	if src == nil {
		return false
	}
	// Cover the label and nearby context, rounding out to whole tiles.
	// Accept no changed pixels here, even below the global change threshold.
	x, y = x-r.area.X, y-r.area.Y
	for row := max(0, y-32) / clickTile; row <= min(r.area.Height-1, y+32)/clickTile; row++ {
		for col := max(0, x-64) / clickTile; col <= min(r.area.Width-1, x+64)/clickTile; col++ {
			if r.digest(src, col*clickTile, row*clickTile) != r.tiles[row*r.columns+col] {
				return false
			}
		}
	}
	return true
}
