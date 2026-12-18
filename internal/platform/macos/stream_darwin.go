//go:build darwin && cgo

package macos

/*
#cgo LDFLAGS: -framework Accelerate -framework CoreVideo -framework CoreMedia
#include "bridge.h"
*/
import "C"

import (
	"context"
	"errors"
	"fmt"
	"image"
	"strconv"
	"sync"
	"unsafe"

	"example.com/codex-vision/internal/platform"
	"example.com/codex-vision/internal/vision"
)

type panelDisplay struct {
	handle unsafe.Pointer
	x, y   int
}

type displayStream struct {
	mu       sync.Mutex
	bounds   image.Rectangle
	displays []panelDisplay
}

func (d *Desktop) OpenDisplayStream(ctx context.Context, ms []platform.Monitor) (platform.DisplayStream, error) {
	bounds, err := platform.Bounds(ms)
	if err != nil {
		return nil, err
	}
	stream := &displayStream{bounds: image.Rect(0, 0, bounds.Width, bounds.Height)}
	if err := vision.Validate(stream.bounds); err != nil {
		return nil, err
	}
	if C.cv_stream_authorized() != 1 {
		return nil, errors.New("screen sharing unavailable")
	}
	for _, m := range ms {
		if err := ctx.Err(); err != nil {
			stream.Close()
			return nil, err
		}
		id, err := strconv.ParseUint(m.ID, 10, 32)
		if err != nil {
			stream.Close()
			return nil, errors.New("invalid display id")
		}
		r := m.Bounds
		target := image.Rect(r.X, r.Y, r.X+r.Width, r.Y+r.Height)
		handle := C.cv_stream_start(C.uint32_t(id), captureRect(target))
		if handle == nil {
			stream.Close()
			return nil, errors.New("ScreenCaptureKit could not start")
		}
		stream.displays = append(stream.displays, panelDisplay{handle, r.X - bounds.X, r.Y - bounds.Y})
	}
	return stream, nil
}

func (s *displayStream) Revision(ctx context.Context) (uint64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.revision(ctx)
}

func (s *displayStream) revision(ctx context.Context) (uint64, error) {
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	if len(s.displays) == 0 || C.cv_stream_authorized() != 1 {
		return 0, errors.New("screen stream unavailable")
	}
	var total uint64
	pending := false
	for _, part := range s.displays {
		rev := C.cv_stream_revision(part.handle)
		if rev < 0 {
			return 0, fmt.Errorf("display stream stopped (%d)", rev)
		}
		if rev == 0 {
			pending = true
		}
		total += uint64(rev)
	}
	if pending {
		return 0, nil
	}
	return total, nil
}

func (s *displayStream) Latest(ctx context.Context) (image.Image, uint64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	ready, err := s.revision(ctx)
	if err != nil {
		return nil, 0, err
	}
	if ready == 0 {
		return nil, 0, errors.New("waiting for first display frame")
	}
	out := image.NewRGBA(s.bounds)
	var sequence uint64
	for _, part := range s.displays {
		if err := ctx.Err(); err != nil {
			return nil, 0, err
		}
		buf := out.Pix[out.PixOffset(part.x, part.y):]
		rev := C.cv_stream_copy(part.handle, (*C.uchar)(unsafe.Pointer(&buf[0])), C.size_t(len(buf)), C.int(out.Stride))
		if rev <= 0 {
			return nil, 0, fmt.Errorf("copy display frame failed (%d)", rev)
		}
		sequence += uint64(rev)
	}
	if _, err := s.revision(ctx); err != nil {
		return nil, 0, err
	}
	return out, sequence, nil
}

// VideoFrame copies only the player from the selected display. It reuses
// the LIVE surface without rendering or allocating the rest of the desktop.
func (s *displayStream) VideoFrame(ctx context.Context, display int, crop platform.Rect) (*image.RGBA, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !crop.Valid() || crop.Width > 12_000_000/crop.Height || display < 0 || display >= len(s.displays) {
		return nil, errors.New("invalid player rectangle")
	}
	if ready, err := s.revision(ctx); err != nil || ready == 0 {
		return nil, errors.New("video frame unavailable")
	}
	out := image.NewRGBA(image.Rect(0, 0, crop.Width, crop.Height))
	r := image.Rect(crop.X, crop.Y, crop.X+crop.Width, crop.Y+crop.Height)
	if C.cv_stream_crop(s.displays[display].handle, captureRect(r), (*C.uchar)(unsafe.Pointer(&out.Pix[0])),
		C.size_t(len(out.Pix)), C.int(out.Stride)) <= 0 {
		return nil, errors.New("cannot copy video frame")
	}
	if _, err := s.revision(ctx); err != nil {
		return nil, err
	}
	return out, nil
}

func (s *displayStream) Close() {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, part := range s.displays {
		C.cv_stream_close(part.handle)
	}
	s.displays = nil
}
