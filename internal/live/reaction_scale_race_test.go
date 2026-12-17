//go:build race

package live

// Instrumented Full HD JPEG encoding can itself exhaust the 500 ms action
// deadline on CI. At 640x360 the same edits hit the same 320x180 grid cells.
const editFrameDivisor = 3
