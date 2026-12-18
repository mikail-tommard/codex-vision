//go:build darwin && cgo

package macos

/*
#cgo LDFLAGS: -framework Vision
#include <stdlib.h>
#include "bridge.h"

int cv_find_text(const unsigned char *pixels, int width, int height, int stride, const char *label, cv_capture_rect *out);
*/
import "C"

import (
	"context"
	"errors"
	"image"
	"image/draw"
	"strings"
	"unsafe"

	"example.com/codex-vision/internal/platform"
)

// LocateText returns only the location of a unique visible phrase. It never
// returns the transcript, posts input or creates a target for another tool.
func (d *Desktop) LocateText(ctx context.Context, bounds platform.Rect, text string) (platform.Rect, error) {
	if !bounds.Valid() || bounds.Width > 12_000_000/bounds.Height {
		return platform.Rect{}, errors.New("window exceeds the local text search limit")
	}
	im, err := d.Capture(ctx, bounds)
	if err != nil {
		return platform.Rect{}, err
	}
	match, err := findText(ctx, im, text)
	if err != nil {
		return platform.Rect{}, err
	}
	match.X += bounds.X
	match.Y += bounds.Y
	return match, nil
}

// LocateImageText reuses the latest ScreenCaptureKit frame without another
// screenshot or a foreground check. Coordinates are relative to the image.
func (*Desktop) LocateImageText(ctx context.Context, im image.Image, text string) (platform.Rect, error) {
	return findText(ctx, im, text)
}

func (*Desktop) ReadVideoText(ctx context.Context, im *image.RGBA) ([]platform.VideoTextLine, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	width, height := im.Bounds().Dx(), im.Bounds().Dy()
	if width <= 0 || height <= 0 || width > 12_000_000/height || im.Stride < width*4 ||
		len(im.Pix) < (height-1)*im.Stride+width*4 {
		return nil, errors.New("invalid player crop")
	}
	var lines [32]C.cv_video_line
	n := int(C.cv_video_text((*C.uchar)(unsafe.Pointer(&im.Pix[0])), C.int(width), C.int(height),
		C.int(im.Stride), &lines[0], C.int(len(lines))))
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if n < 0 || n > len(lines) {
		return nil, errors.New("video text unavailable")
	}
	out := make([]platform.VideoTextLine, 0, n)
	for i := range n {
		b := lines[i].bounds
		out = append(out, platform.VideoTextLine{
			Bounds: platform.Rect{X: int(b.x), Y: int(b.y), Width: int(b.width), Height: int(b.height)},
			Text:   C.GoString(&lines[i].text[0]),
		})
	}
	return out, nil
}

func findText(ctx context.Context, im image.Image, text string) (platform.Rect, error) {
	width, height := im.Bounds().Dx(), im.Bounds().Dy()
	if width <= 0 || height <= 0 || width > 12_000_000/height || len(text) > 256 || strings.TrimSpace(text) == "" || strings.IndexByte(text, 0) >= 0 {
		return platform.Rect{}, errors.New("invalid search parameters")
	}
	if err := ctx.Err(); err != nil {
		return platform.Rect{}, err
	}
	rgba, ok := im.(*image.RGBA)
	if !ok {
		rgba = image.NewRGBA(image.Rect(0, 0, width, height))
		draw.Draw(rgba, rgba.Bounds(), im, im.Bounds().Min, draw.Src)
	}
	label := C.CString(text)
	defer C.free(unsafe.Pointer(label))
	var result C.cv_capture_rect
	status := C.cv_find_text((*C.uchar)(unsafe.Pointer(&rgba.Pix[0])), C.int(width), C.int(height), C.int(rgba.Stride), label, &result)
	if err := ctx.Err(); err != nil {
		return platform.Rect{}, err
	}
	rect := platform.Rect{X: int(result.x), Y: int(result.y), Width: int(result.width), Height: int(result.height)}
	if status != 1 || !rect.Valid() || !(platform.Rect{Width: width, Height: height}).Includes(rect) {
		return platform.Rect{}, errors.New("no unique text match")
	}
	return rect, nil
}
