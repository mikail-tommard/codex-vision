package vision

import (
	"bytes"
	"context"
	"image"
	"image/color"
	"testing"
)

func TestImageEncodingAndResize(t *testing.T) {
	im := image.NewRGBA(image.Rect(10, 20, 110, 70))
	im.Set(10, 20, color.RGBA{255, 0, 0, 255})
	for _, format := range []string{"png", "jpeg"} {
		data, mime, w, h, e := Encode(context.Background(), im, format, 80, 50)
		if e != nil || w != 50 || h != 25 || mime != "image/"+format {
			t.Fatal(w, h, mime, e)
		}
		out, _, e := image.Decode(bytes.NewReader(data))
		if e != nil || out.Bounds().Dx() != 50 || out.Bounds().Dy() != 25 {
			t.Fatal(e)
		}
	}
	if _, _, _, _, e := Encode(context.Background(), im, "gif", 85, 0); e == nil {
		t.Fatal("invalid format")
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, _, _, _, e := Encode(ctx, im, "png", 85, 0); e == nil {
		t.Fatal("cancellation ignored")
	}
	if Validate(image.Rect(0, 0, 32000, 32000)) == nil {
		t.Fatal("pixel budget")
	}
}

func TestNativeResizeIdenticalToGeneric(t *testing.T) {
	parent := image.NewRGBA(image.Rect(-20, -40, 199, 101))
	for i := range parent.Pix {
		parent.Pix[i] = byte(i * 151)
	}
	im := parent.SubImage(image.Rect(-11, 4, 137, 95))
	for _, format := range []string{"jpeg", "png"} {
		for _, width := range []int{1, 3, 73, 147} {
			generic := struct{ image.Image }{im}
			want, _, _, _, err := Encode(t.Context(), generic, format, 85, width)
			got, _, _, _, err2 := Encode(t.Context(), im, format, 85, width)
			if err != nil || err2 != nil || !bytes.Equal(got, want) {
				t.Fatalf("changed pixels: %s %d", format, width)
			}
		}
	}
}

func BenchmarkPanelResize(b *testing.B) {
	im := image.NewRGBA(image.Rect(0, 0, 2560, 1440))
	for i := range im.Pix {
		im.Pix[i] = byte(i / 11)
	}
	for _, w := range []int{960, 1280, 1920} {
		b.Run(map[int]string{960: "overview", 1280: "window", 1920: "desktop"}[w], func(b *testing.B) {
			b.ReportAllocs()
			for b.Loop() {
				if _, _, _, _, err := Encode(b.Context(), im, "jpeg", 85, w); err != nil {
					b.Fatal(err)
				}
			}
		})
	}
}
