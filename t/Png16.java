// A second 16-bit pixel oracle, independent of libpng and of Go.
//
// com.sun.imageio.plugins.png.PNGImageReader is Java, written from the
// spec by Sun and then Oracle: the signature walk, the chunk parsing, the
// five filter predictors, Adam7 and the 16-bit sample assembly are all in
// that file, and none of it is libpng. What it does share with libpng is
// the DEFLATE half: java.util.zip.Inflater goes through libz, which
// libpng also uses, so this agrees with libpng about inflating and
// disagrees independently about everything after it. Measured rather than
// assumed: decoding a 16-bit file maps libz and libzip and no libpng at
// all.
//
// That makes it weaker than Go here, whose compress/flate is its own
// code, and still worth having, because the defects this item is about
// live after inflate: byte order, the low byte, truncation to 8 bits.
//
// Output is a netpbm PAM, maxval 65535, 4 channels, big-endian, the shape
// pngc writes.
//
// Usage: java Png16 OUTDIR file.png...
// Prints one line per file: "ok NAME" or "refuse NAME reason".

import java.awt.image.BufferedImage;
import java.awt.image.Raster;
import java.io.BufferedOutputStream;
import java.io.File;
import java.io.OutputStream;
import java.nio.file.Files;
import java.nio.file.Paths;
import javax.imageio.ImageIO;

public class Png16 {

    public static void main(String[] args) throws Exception {
        if (args.length < 2) {
            System.err.println("usage: java Png16 OUTDIR file.png...");
            System.exit(2);
        }
        // Decode on this thread with no on-disk cache, so nothing is
        // written outside OUTDIR.
        ImageIO.setUseCache(false);
        String outdir = args[0];
        for (int i = 1; i < args.length; i++) {
            String path = args[i];
            String name = new File(path).getName().replaceFirst("\\.png$", "");
            try {
                System.out.println(one(outdir, path, name));
            } catch (Exception e) {
                System.out.println("refuse " + name + " " + e);
            }
        }
    }

    private static String one(String outdir, String path, String name)
            throws Exception {
        BufferedImage im = ImageIO.read(new File(path));
        if (im == null) {
            return "refuse " + name + " no reader claimed the file";
        }
        Raster r = im.getRaster();
        int[] bits = im.getSampleModel().getSampleSize();
        // The refusal that matters. A reader that hands back 8 bits agrees
        // with the right answer on every high byte, so it would pass a
        // comparison while knowing nothing about half the data. Named and
        // counted, never promoted to 16 bits and compared.
        for (int b = 0; b < bits.length; b++) {
            if (bits[b] != 16) {
                return "refuse " + name + " band " + b + " is " + bits[b]
                        + " bits, not 16";
            }
        }
        int nb = r.getNumBands();
        if (nb < 1 || nb > 4) {
            return "refuse " + name + " " + nb + " bands";
        }
        int w = im.getWidth(), h = im.getHeight();
        byte[] out = new byte[w * h * 8];
        int k = 0;
        for (int y = 0; y < h; y++) {
            for (int x = 0; x < w; x++) {
                int rr, gg, bb, aa;
                // getSample returns the stored sample, not a composited
                // one: no premultiplication and no colour conversion, so
                // the integers here are the integers the file holds.
                if (nb <= 2) {           // grey, or grey plus alpha
                    rr = gg = bb = r.getSample(x, y, 0);
                    aa = nb == 2 ? r.getSample(x, y, 1) : 0xffff;
                } else {                 // RGB, or RGB plus alpha
                    rr = r.getSample(x, y, 0);
                    gg = r.getSample(x, y, 1);
                    bb = r.getSample(x, y, 2);
                    aa = nb == 4 ? r.getSample(x, y, 3) : 0xffff;
                }
                // Big-endian, clause 7.1. Written out a byte at a time
                // rather than through anything that might pick host order.
                k = put(out, k, rr);
                k = put(out, k, gg);
                k = put(out, k, bb);
                k = put(out, k, aa);
            }
        }
        try (OutputStream o = new BufferedOutputStream(
                Files.newOutputStream(Paths.get(outdir, name + ".pam")))) {
            o.write(("P7\nWIDTH " + w + "\nHEIGHT " + h
                    + "\nDEPTH 4\nMAXVAL 65535\nTUPLTYPE RGB_ALPHA\nENDHDR\n")
                    .getBytes("US-ASCII"));
            o.write(out);
        }
        return "ok " + name;
    }

    private static int put(byte[] d, int k, int v) {
        d[k] = (byte) (v >>> 8);
        d[k + 1] = (byte) v;
        return k + 2;
    }
}
