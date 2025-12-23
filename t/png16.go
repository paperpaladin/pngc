// A 16-bit pixel oracle that shares no code with libpng.
//
// Go's image/png is a from-scratch reader, and `go list -deps image/png`
// names only Go's own standard library: compress/flate for DEFLATE, not
// zlib, and hash/crc32 and hash/adler32 for the checksums. The binary
// links nothing dynamically. So where libpng and this disagree, two
// unrelated readings of the spec disagree, which is the whole point of
// asking.
//
// libpng is reached here through gdk-pixbuf-thumbnailer, which hands back
// 8-bit pixels, so its agreement on a 16-bit file is agreement about high
// bytes. This tool writes the full 16 bits.
//
// Output is a netpbm PAM, maxval 65535, 4 channels, exactly the shape pngc
// writes, so the comparison is sample against sample with nothing
// normalised. Samples are written big-endian because that is what PAM
// means by maxval 65535, and because host order is the specific thing a
// 16-bit reader gets wrong.
//
// Usage: png16 OUTDIR file.png...
// Prints one line per file: "ok NAME" or "refuse NAME reason".
//
// A refusal is not a disagreement and the suite counts the two separately.
// The refusal that matters is an oracle handing back 8 bits: that agrees
// with everybody to within a rounding error while being wrong about half
// the data, so it is named and counted rather than compared.
package main

import (
	"bufio"
	"fmt"
	"image"
	"image/png"
	"os"
	"path/filepath"
	"strings"
)

// pam writes w*h RGBA64 samples, big-endian, behind a PAM header.
func pam(path string, w, h int, pix []byte) error {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	defer f.Close()
	b := bufio.NewWriter(f)
	fmt.Fprintf(b, "P7\nWIDTH %d\nHEIGHT %d\nDEPTH 4\nMAXVAL 65535\n"+
		"TUPLTYPE RGB_ALPHA\nENDHDR\n", w, h)
	if _, err := b.Write(pix); err != nil {
		return err
	}
	return b.Flush()
}

// rgba64 pulls the samples out of the concrete image type.
//
// Deliberately NOT via color.Color.RGBA(), which premultiplies alpha: that
// would silently rewrite every sample in a file with real transparency,
// and the comparison would then be against Go's compositing rather than
// against Go's decoding. The typed Pix slices are already big-endian in
// the order PAM wants.
func rgba64(im image.Image) ([]byte, string) {
	r := im.Bounds()
	w, h := r.Dx(), r.Dy()
	out := make([]byte, 0, w*h*8)
	switch s := im.(type) {
	case *image.NRGBA64:
		for y := 0; y < h; y++ {
			i := s.PixOffset(r.Min.X, r.Min.Y+y)
			out = append(out, s.Pix[i:i+w*8]...)
		}
	case *image.RGBA64:
		// Premultiplied. Equal to the stored samples only while every
		// alpha is opaque, which is the case Go produces this type for
		// (colour type 2 with no tRNS). Checked rather than assumed.
		for y := 0; y < h; y++ {
			i := s.PixOffset(r.Min.X, r.Min.Y+y)
			row := s.Pix[i : i+w*8]
			for x := 0; x < w; x++ {
				if row[x*8+6] != 0xff || row[x*8+7] != 0xff {
					return nil, "RGBA64 with non-opaque alpha is premultiplied"
				}
			}
			out = append(out, row...)
		}
	case *image.Gray16:
		for y := 0; y < h; y++ {
			i := s.PixOffset(r.Min.X, r.Min.Y+y)
			row := s.Pix[i : i+w*2]
			for x := 0; x < w; x++ {
				g0, g1 := row[x*2], row[x*2+1]
				out = append(out, g0, g1, g0, g1, g0, g1, 0xff, 0xff)
			}
		}
	default:
		// The failure this names is the one worth naming. An 8-bit type
		// here means the reader truncated, and a truncated sample agrees
		// with the high byte of the right answer.
		return nil, fmt.Sprintf("decoded to %T, which is not 16 bits per sample", im)
	}
	return out, ""
}

func main() {
	if len(os.Args) < 3 {
		fmt.Fprintln(os.Stderr, "usage: png16 OUTDIR file.png...")
		os.Exit(2)
	}
	outdir := os.Args[1]
	for _, p := range os.Args[2:] {
		name := strings.TrimSuffix(filepath.Base(p), ".png")
		f, err := os.Open(p)
		if err != nil {
			fmt.Printf("refuse %s %v\n", name, err)
			continue
		}
		im, err := png.Decode(f)
		f.Close()
		if err != nil {
			fmt.Printf("refuse %s %v\n", name, err)
			continue
		}
		pix, why := rgba64(im)
		if why != "" {
			fmt.Printf("refuse %s %s\n", name, why)
			continue
		}
		b := im.Bounds()
		if err := pam(filepath.Join(outdir, name+".pam"), b.Dx(), b.Dy(), pix); err != nil {
			fmt.Printf("refuse %s %v\n", name, err)
			continue
		}
		fmt.Printf("ok %s\n", name)
	}
}
