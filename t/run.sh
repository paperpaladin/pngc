#!/bin/sh
# The oracle. Nothing here compares this decoder against my own reading of the
# PNG spec; every assertion is a question put to something I did not write:
#
#   1. PngSuite's naming convention. A file whose name starts with x is
#      deliberately corrupt and MUST be rejected; everything else MUST decode.
#      Willem van Schaik decided which is which, not me.
#   2. libpng, reached through gdk-pixbuf-thumbnailer, for the actual pixels.
#   3. Python's zlib, for the inflated IDAT stream, byte for byte, before any
#      filtering has had a chance to be wrong.
#   4. Matched pairs inside PngSuite that the corpus itself declares equal:
#      interlaced against non-interlaced, one IDAT against nine, zlib level 0
#      against level 9.
#   5. AddressSanitizer and UBSan, via `make test-asan`.
#
# Usage: t/run.sh [path-to-pngc-binary]

IN=${1:-./pngc}
case $IN in /*) ;; *) IN="$PWD/$IN" ;; esac
R=$(cd "$(dirname "$0")/.." && pwd)

# shortcut: scratch dir is keyed on the binary name, so `make test` and
# `make test-asan` can run side by side but two runs of the SAME binary still
# collide. Append $$ if that ever becomes a real workflow. Deliberately under
# the repo and never /tmp: other agents share this machine.
D=$R/t/tmp/$(basename "$IN")
rm -rf "$D"
mkdir -p "$D"

pass=0
fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); printf 'FAIL: %s\n' "$1"; }

# ------------------------------------------------------------------ corpus
# The whole PngSuite if we can get it, the committed subset otherwise. Both
# are scored, and which one ran is printed, so a passing run can never be a
# run that quietly tested forty files instead of a hundred and seventy-six.
TGZ=$R/.scratch/PngSuite-2017jul19.tgz
SUM=0294b244c95a8342c01b00010cf34abdcabc7c6a34fd0fe1bd963917537bfdc8
S=$R/.scratch/suite
if [ ! -d "$S" ]; then
	mkdir -p "$R/.scratch"
	[ -f "$TGZ" ] || curl -sS -o "$TGZ" \
		http://www.schaik.com/pngsuite/PngSuite-2017jul19.tgz 2>/dev/null
	if [ -f "$TGZ" ] && [ "$(sha256sum < "$TGZ" | cut -d' ' -f1)" = "$SUM" ]; then
		mkdir -p "$S" && tar xzf "$TGZ" -C "$S"
	else
		rm -f "$TGZ"
	fi
fi
if [ -d "$S" ]; then
	MODE=full
	WANT_VALID=162
	WANT_CORRUPT=14
else
	MODE=subset
	S=$R/t/png
	WANT_VALID=40
	WANT_CORRUPT=14
fi

# How many of each this binary is expected to get right. Asserted, not
# reported: a decoder that regresses to 100 has to fail the suite, and a
# decoder that improves has to come here and say so.
#
# TAKEN FROM THE MODE, not hardcoded. These were literal 162s while
# WANT_VALID dropped to 40 in subset mode, so the subset branch compared a
# count that tops out at 40 against 162 and COULD NOT PASS -- two failures,
# every time, on any clone without the corpus and without the network. The
# README meanwhile documented that run as "scores 40/40 and 14/14", which
# is exactly what the suite's own summary line printed while going red.
#
# Reproduced before fixing: with .scratch removed and the fetch stubbed
# out, `decoded 40 valid files, expected 162` and `libpng agreed on 40
# files, expected 162`.
# There were three GOT_* variables here -- GOT_VALID, GOT_CORRUPT, GOT_PIX --
# each assigned from its WANT_* counterpart and never reassigned. They were a
# "how much is implemented yet" allowance from when the decoder was partial,
# and they made two branches unreachable: `elif [ "$GOT_VALID" = "$WANT_VALID" ]`
# is unconditionally true, so the `note: not decoded yet` arms below it could
# never run, and the comment claiming the count was the real assertion
# described a mode the file could no longer enter. The decoder decodes all of
# them now, so the allowance is gone and a rejected valid file is a failure,
# named.

# ------------------------------------------------- 1. the corpus, scored
nvalid=0
ncorrupt=0
nreason=0

# What is wrong with each x file, in pngc's words. The faults themselves are
# PngSuite's: its own index says xcs has the bad checksum, xd* the bad depth
# and so on, so a file refused for something else means a guard is missing and
# a later one happened to cover for it.
reason() {
	case $1 in
	xs?n0g01|xcrn0g04|xlfn0g04) echo 'bad PNG signature' ;;
	xhdn0g08|xcsn0g01) echo 'chunk CRC-32 mismatch' ;;
	xc?n??08) echo 'undefined colour type' ;;
	xd?n2c08) echo 'bit depth is not 1, 2, 4, 8 or 16' ;;
	xdtn0g01) echo 'no IDAT' ;;
	*) echo 'no reason listed for this file' ;;
	esac
}

for f in "$S"/*.png; do
	b=$(basename "$f" .png)
	"$IN" "$f" > "$D/out" 2>"$D/err"
	rc=$?
	case $b in
	x*)	# must be rejected, exactly 1, and with nothing on stdout
		if [ "$rc" = 1 ] && [ ! -s "$D/out" ]; then
			ncorrupt=$((ncorrupt+1))
			if [ "$(cat "$D/err")" = "pngc: $(reason "$b")" ]; then
				nreason=$((nreason+1))
			else
				bad "$b: want '$(reason "$b")', got '$(cat "$D/err")'"
			fi
		elif [ "$rc" != 1 ] && [ "$rc" != 0 ]; then
			bad "$b: exit $rc, not a clean rejection"
		elif [ "$rc" = 1 ]; then
			bad "$b: rejected but wrote $(wc -c < "$D/out") bytes to stdout"
		fi
		;;
	*)	if [ "$rc" = 0 ]; then
			nvalid=$((nvalid+1))
		else
			bad "$b: valid file rejected ($(cat "$D/err"))"
		fi
		;;
	esac
done

if [ "$nvalid" = "$WANT_VALID" ]; then ok
else bad "decoded $nvalid valid files, expected $WANT_VALID"; fi
if [ "$ncorrupt" = "$WANT_CORRUPT" ]; then ok
else bad "rejected $ncorrupt corrupt files, expected $WANT_CORRUPT"; fi
if [ "$nreason" = "$WANT_CORRUPT" ]; then ok
else bad "$nreason corrupt files rejected for the right reason, expected $WANT_CORRUPT"; fi

# ------------------------ 2. Python's zlib agrees with our inflate, exactly
# Splits the decoder in half. If this passes, every later failure is in the
# filtering, unpacking or interlacing and not in the DEFLATE core; if it fails,
# nothing downstream is worth looking at. zlib is not my code, so this is a
# real second opinion and not a round trip.
zbad=0
zn=0
for f in "$S"/*.png; do
	case $(basename "$f") in x*) continue ;; esac
	"$IN" -z "$f" > "$D/ours" 2>/dev/null || { zbad=$((zbad+1)); continue; }
	python3 "$R/t/oracle.py" idat "$f" > "$D/theirs" 2>/dev/null \
		|| { bad "oracle.py could not inflate $(basename "$f")"; continue; }
	zn=$((zn+1))
	cmp -s "$D/ours" "$D/theirs" || {
		zbad=$((zbad+1))
		bad "inflate: $(basename "$f") differs from python zlib"
	}
done
# Every valid file, regardless of how much of the pixel pipeline exists yet:
# -z stops before the filters, so this count is WANT_VALID.
if [ "$zbad" = 0 ] && [ "$zn" = "$WANT_VALID" ]; then ok
else bad "inflate vs zlib: $zn compared, want $WANT_VALID; $zbad differ"; fi

# Our chunk CRC-32 against zlib.crc32.
#
# This check used to invoke oracle.py and NOTHING ELSE -- it asked Python
# whether the corpus files had correct CRCs, which is a fact about PngSuite
# and not about pngc. It would have passed with the CRC code deleted. And
# the `case` line skipped xcs* and xhd*, which are the only two files in the
# corpus that have a bad CRC, so the counter it guarded could never be
# incremented either. Doubly vacuous, while README and PLAN both call
# zlib.crc32 an oracle that "separately judges our chunk CRC-32".
#
# pngc has no CRC-reporting mode, so its CRC behaviour is observable only
# through accept/reject. The assertion is therefore one-directional and
# true: every file zlib says carries a bad chunk CRC must be REFUSED. The
# converse does not hold -- a file with sound CRCs can still be refused for
# one of the other things x*.png files do wrong -- and claiming it would be
# the overreach that made the old check meaningless.
crcbad=0
ncrc=0
for f in "$S"/*.png; do
	python3 "$R/t/oracle.py" crc "$f" 2>/dev/null | grep -q BAD || continue
	ncrc=$((ncrc+1))
	if "$IN" "$f" >/dev/null 2>&1; then
		crcbad=$((crcbad+1))
		bad "zlib.crc32 says $(basename "$f") has a bad chunk CRC, and we accepted it"
	fi
done
[ "$crcbad" = 0 ] && ok
# Without this, the section above passes on any corpus containing no bad
# CRC at all -- which is the state the old `case` line manufactured.
if [ "$ncrc" -gt 0 ]; then ok
else bad "no corpus file has a bad chunk CRC, so the CRC oracle tested nothing"; fi

# --------------------------- 3. the filters, against a forward implementation
# oracle.py filters random scanlines FORWARDS; pngc reverses them. A shared
# misreading of a predictor therefore cannot cancel out -- it shows up as a
# byte mismatch. Every colour type at 8 and 16 bits, 23x17 so that no row
# length is a round number, each written once per filter type and once with a
# different filter on every scanline.
mkdir -p "$D/filt"
nfilt=0
python3 "$R/t/oracle.py" mkfilt "$D/filt" > "$D/filt/index"
for name in $(cat "$D/filt/index"); do
	"$IN" -r "$D/filt/$name.png" > "$D/filt/$name.got" 2>"$D/err" || {
		bad "filter fixture $name: $(cat "$D/err")"
		continue
	}
	if cmp -s "$D/filt/$name.raw" "$D/filt/$name.got"; then nfilt=$((nfilt+1))
	else bad "filter fixture $name: unfiltered bytes differ"; fi
done
if [ "$nfilt" = 50 ]; then ok
else bad "filter fixtures: $nfilt of 50 matched"; fi

# The same fixtures again, all the way through to RGBA this time. libpng can
# only ever check the HIGH byte of a 16-bit sample, because gdk-pixbuf hands
# back 8-bit pixels -- so until this existed, zeroing every low byte left the
# entire suite green. The expected payloads are expanded from the random bytes
# Python generated, which is what pins where each one lands.
nrgba=0
for name in $(cat "$D/filt/index"); do
	case $name in paeth_*) continue ;; esac
	c=${name#*_c}; c=${c%%_*}
	dep=${name##*_d}
	python3 "$R/t/oracle.py" pam "$D/filt/$name.raw" "$c" "$dep" > "$D/want"
	"$IN" "$D/filt/$name.png" > "$D/p.pam" 2>"$D/err" || {
		bad "rgba fixture $name: $(cat "$D/err")"
		continue
	}
	hdr=$(head -c 200 "$D/p.pam" | grep -abo ENDHDR | cut -d: -f1)
	tail -c +$((hdr + 8)) "$D/p.pam" > "$D/got"
	if cmp -s "$D/want" "$D/got"; then nrgba=$((nrgba+1))
	else bad "rgba fixture $name: payload differs from the expected RGBA"; fi
done
if [ "$nrgba" = 48 ]; then ok
else bad "rgba fixtures: $nrgba of 48 matched"; fi

# ----------------------------------- 4. libpng decides what the pixels are
# The real oracle. gdk-pixbuf-thumbnailer is libpng, and asking it for a
# thumbnail at the image's own size gives back the same pixels written out as
# a plain 8-bit non-interlaced PNG. Decoding that and comparing tests every
# hard path -- 1/2/4-bit packing, 16-bit big-endian samples, palettes, tRNS,
# Adam7 -- against an implementation written by other people.
#
# The simple path it routes through is not taken on trust: it is the same path
# the forward-filter fixtures above pin byte for byte, and its inflate output
# is already compared against Python's zlib.
#
# Dimensions come from oracle.py reading IHDR, not from us, because -s must be
# the image's own longest side: gdk-pixbuf scales DOWN to fit but will happily
# scale UP past it.
npix=0
nskip=0
if command -v gdk-pixbuf-thumbnailer > /dev/null; then
	for f in "$S"/*.png; do
		b=$(basename "$f" .png)
		case $b in x*) continue ;; esac
		"$IN" "$f" > "$D/ours.pam" 2>/dev/null || {
			nskip=$((nskip+1))
			continue
		}
		set -- $(python3 "$R/t/oracle.py" dims "$f")
		side=$1
		[ "$2" -gt "$side" ] && side=$2
		gdk-pixbuf-thumbnailer -s "$side" "$f" "$D/ref.png" 2>/dev/null || {
			bad "$b: libpng refused a file we accepted"
			continue
		}
		"$IN" "$D/ref.png" > "$D/theirs.pam" 2>"$D/err" || {
			bad "$b: cannot decode libpng's own output: $(cat "$D/err")"
			continue
		}
		msg=$(python3 "$R/t/oracle.py" cmp8 "$D/ours.pam" "$D/theirs.pam")
		if [ $? = 0 ]; then
			npix=$((npix+1))
		else
			bad "$b: disagrees with libpng: $msg"
		fi
	done
	if [ "$npix" = "$WANT_VALID" ]; then ok
	else bad "libpng agreed on $npix files, expected $WANT_VALID"; fi
else
	bad "gdk-pixbuf-thumbnailer missing: the pixel oracle did not run"
fi

# ------------- 5. all sixteen bits, from two readers that are not libpng
# libpng is reached here through gdk-pixbuf, which hands back 8-bit pixels,
# so section 4 agrees about high bytes and knows nothing about the other
# half of every 16-bit sample. Item 16 covered the low bytes with fixtures
# Python generated, which is our plumbing against our own expansion rule.
# This is the second opinion that rule never had.
#
# Two readers, deliberately not a second libpng wrapper, since a wrapper
# would be the same code answering twice:
#
#   Go's image/png.      `go list -deps image/png` names only Go's own
#                        standard library, and compress/flate is Go's
#                        DEFLATE rather than zlib. No libpng, no libz, and
#                        the built binary links nothing. Fully unrelated.
#   Java's ImageIO.      com.sun.imageio.plugins.png.PNGImageReader is
#                        Java: filters, Adam7 and 16-bit assembly all in
#                        that file. It inflates through java.util.zip,
#                        which is libz, so it shares the DEFLATE half with
#                        libpng and nothing after it. Measured by reading
#                        /proc/self/maps during a decode: libz and libzip
#                        mapped, no libpng.
#
# The comparison is per SAMPLE and the values are exact. Not scaled, not
# normalised, not reduced to 8 bits: a 16-bit sample is not an 8-bit one
# stretched, and the usual way a reader is wrong here is that it truncates,
# which leaves every high byte right. cmp16 refuses an 8-bit input rather
# than widening it, and refusals are counted apart from disagreements,
# because an oracle that could not answer is not an oracle that agreed.
#
# The file and sample counts come from IHDR via `oracle.py list16` and are
# asserted, not printed. Both must be non-zero: a corpus that went missing
# would otherwise compare nothing and report it as a pass.
python3 "$R/t/oracle.py" list16 "$S" > "$D/l16"
n16=$(wc -l < "$D/l16")
want16=$(awk '{s+=$2} END {print s+0}' "$D/l16")
if [ "$n16" -gt 0 ] && [ "$want16" -gt 0 ]; then ok
else bad "no 16-bit images in $S: the corpus is missing, nothing was compared"; fi

# name command... -> writes $D/<oracle>/<base>.pam per file, one status line each
mk16() {
	o=$1; shift
	mkdir -p "$D/$o"
	"$@" "$D/$o" $(awk -v s="$S" '{print s "/" $1 ".png"}' "$D/l16") \
		> "$D/$o.log" 2>&1
}

cmp16() {
	o=$1
	img=0; dis=0; ref=0; samp=0
	while read -r b n; do
		if ! grep -qxF "ok $b" "$D/$o.log"; then
			ref=$((ref+1))
			continue
		fi
		"$IN" "$S/$b.png" > "$D/ours16.pam" 2>/dev/null || {
			bad "16-bit: $b decodes for $o and not for us"
			continue
		}
		msg=$(python3 "$R/t/oracle.py" cmp16 "$D/ours16.pam" "$D/$o/$b.pam")
		case $? in
		0)	img=$((img+1)); samp=$((samp+msg)) ;;
		3)	ref=$((ref+1)); printf 'SKIP %s refused %s: %s\n' "$o" "$b" "$msg" ;;
		*)	dis=$((dis+1)); bad "$b: disagrees with $o: $msg" ;;
		esac
	done < "$D/l16"
	# Refusals are reported and are not failures. Disagreements are
	# failures. The two counts are separate on purpose.
	[ "$ref" = 0 ] || printf '%s refused %s of %s 16-bit files\n' \
		"$o" "$ref" "$n16"
	if [ "$img" = "$n16" ] && [ "$samp" = "$want16" ]; then ok
	else bad "$o agreed on $img of $n16 16-bit files and $samp of $want16 samples ($dis disagreed, $ref refused)"; fi
}

# Go. A build failure or a missing toolchain is a loud skip, not a pass:
# libpng and the item-16 fixtures still run, so this is one oracle among
# several, the case METHOD says to skip loudly rather than refuse over.
if command -v go > /dev/null && go build -o "$D/png16" "$R/t/png16.go" 2>"$D/goerr"; then
	mk16 go "$D/png16"
	cmp16 go
else
	printf 'SKIP Go 16-bit oracle: %s\n' \
		"$(command -v go > /dev/null && head -1 "$D/goerr" || echo 'go not installed')"
fi

if command -v javac > /dev/null && command -v java > /dev/null \
   && javac -d "$D/cls" "$R/t/Png16.java" 2>"$D/javaerr"; then
	mk16 java java -cp "$D/cls" Png16
	cmp16 java
else
	printf 'SKIP Java 16-bit oracle: %s\n' \
		"$(command -v javac > /dev/null && head -1 "$D/javaerr" || echo 'javac not installed')"
fi

# ------------------- 6. equalities the corpus itself declares, not me
# The check that catches an Adam7 or filter bug which merely "produces an
# image". PngSuite's naming convention says these files differ only in how the
# same pixels were written, so their decoded output has to be identical --
# byte for byte, not approximately. Nothing here is my opinion about what the
# image looks like; it is somebody else's statement that two files agree.
#
#   basi<X>  vs basn<X>      interlaced vs not, 15 pairs
#   s##i3p0# vs s##n3p0#     the same, at every size from 1x1 to 40x40
#   oi1/2/4/9                one IDAT vs two vs four vs nine
#   z00/03/06/09             zlib level 0 vs 3 vs 6 vs 9
#   bg*                      a bKGD chunk a non-compositing decoder ignores
#   ps*, pp0, ch*            sPLT and hIST, likewise ignored
dec() {
	"$IN" "$S/$1.png" > "$D/g.pam" 2>"$D/err" || {
		printf 'unreadable'
		return
	}
	md5sum < "$D/g.pam" | cut -d" " -f1
}
same() {
	first=""
	for m in "$@"; do
		[ -f "$S/$m.png" ] || return 0   # subset mode: group not present
	done
	for m in "$@"; do
		h=$(dec "$m")
		case $h in unreadable) bad "equality: $m does not decode"; return ;; esac
		if [ -z "$first" ]; then first=$h; firstn=$m
		elif [ "$h" != "$first" ]; then
			bad "equality: $m and $firstn must decode identically"
			return
		fi
	done
	ok
}

for t in 0g01 0g02 0g04 0g08 0g16 2c08 2c16 3p01 3p02 3p04 3p08 \
         4a08 4a16 6a08 6a16; do
	same "basn$t" "basi$t"
done
for t in 01i3p01:01n3p01 02i3p01:02n3p01 03i3p01:03n3p01 04i3p01:04n3p01 \
         05i3p02:05n3p02 06i3p02:06n3p02 07i3p02:07n3p02 08i3p02:08n3p02 \
         09i3p02:09n3p02 32i3p04:32n3p04 33i3p04:33n3p04 34i3p04:34n3p04 \
         35i3p04:35n3p04 36i3p04:36n3p04 37i3p04:37n3p04 38i3p04:38n3p04 \
         39i3p04:39n3p04 40i3p04:40n3p04; do
	same "s${t%%:*}" "s${t##*:}"
done
same oi1n0g16 oi2n0g16 oi4n0g16 oi9n0g16 basn0g16
same oi1n2c16 oi2n2c16 oi4n2c16 oi9n2c16 basn2c16
same z00n2c08 z03n2c08 z06n2c08 z09n2c08
same basi4a08 bgai4a08
same basn4a08 bgbn4a08
same basi4a16 bgai4a16
same basn4a16 bggn4a16
same basn6a08 bgan6a08 bgwn6a08
same basn6a16 bgan6a16 bgyn6a16
same basn0g08 ps1n0g08 ps2n0g08
same basn2c16 pp0n2c16 ps1n2c16 ps2n2c16
same basn3p04 ch1n3p04
same basn3p08 ch2n3p08

# And one inequality, because a comparison harness that silently compares two
# empty files reports every group above as passing. This is the assertion that
# proves the ones above are looking at something.
if [ "$(dec basn0g01)" = "$(dec basn0g02)" ]; then
	bad "equality harness is vacuous: 1-bit and 2-bit grey came out the same"
else
	ok
fi

# ------------------------- 7. IDAT chunk boundaries must mean nothing
# Clause 4.1.3 allows any number of IDAT chunks of any lengths, zero included,
# and the zlib stream is their concatenation. A decoder that treats a chunk
# boundary as a stream boundary -- or that stops at the first empty IDAT --
# breaks on files like these, and oi9n0g16 in the corpus is the mild version.
# Every variant below must decode to exactly what the original does, except
# the all-empty one, which has no zlib stream at all and must be refused.
for src in basn6a08 basi3p04 basn0g16; do
	[ -f "$S/$src.png" ] || continue
	mkdir -p "$D/sp"
	rm -f "$D/sp"/*.png
	want=$("$IN" "$S/$src.png" | md5sum)
	nsp=0
	for name in $(python3 "$R/t/oracle.py" mksplit "$D/sp" "$S/$src.png"); do
		if [ "$name" = allempty ]; then
			"$IN" "$D/sp/$name.png" > "$D/out" 2>/dev/null
			if [ $? = 1 ] && [ ! -s "$D/out" ]; then nsp=$((nsp+1))
			else bad "$src/allempty: a PNG with no zlib data was accepted"; fi
			continue
		fi
		got=$("$IN" "$D/sp/$name.png" 2>"$D/err" | md5sum)
		if [ "$got" = "$want" ]; then nsp=$((nsp+1))
		else bad "$src/$name: differs from the original ($(cat "$D/err"))"; fi
	done
	if [ "$nsp" = 8 ]; then ok
	else bad "$src: $nsp of 8 IDAT-split variants decoded"; fi
done

# ----------------------------- 8. nothing may crash, whatever the bytes
# Every truncation of a real PNG and 200 single-byte mutations of it. The
# assertion is deliberately not "all rejected": it is exit 0 or exit 1 and
# nothing else -- no signal, no sanitizer abort (which is why SANOPT sets
# exitcode=86), and no partial image on stdout from a run that then failed.
# A segfault is also a nonzero exit, so "nonzero" would not be a test.
mkdir -p "$D/fz"
rm -f "$D/fz"/*.png
FZ=$S/basn6a08.png
nfz=0
nacc=0
ntry=0
for name in $(python3 "$R/t/oracle.py" mkfuzz "$D/fz" "$FZ"); do
	ntry=$((ntry+1))
	"$IN" "$D/fz/$name.png" > "$D/out" 2>/dev/null
	rc=$?
	case $rc in
	0)	nacc=$((nacc+1)); nfz=$((nfz+1)) ;;
	1)	if [ -s "$D/out" ]; then
			bad "fuzz $name: rejected but wrote $(wc -c < "$D/out") bytes"
		else
			nfz=$((nfz+1))
		fi ;;
	*)	bad "fuzz $name: exit $rc" ;;
	esac
done
if [ "$nfz" = "$ntry" ] && [ "$ntry" -gt 300 ]; then ok
else bad "fuzz: $nfz of $ntry inputs handled cleanly"; fi
# Every truncation is short and every mutation flips a bit, so nothing in this
# set should decode. Asserted rather than merely observed: if that ever stops
# being true it is worth being told.
if [ "$nacc" = 0 ]; then ok
else bad "fuzz: $nacc corrupted inputs were accepted"; fi

# ------------------- 9. the chunk rules PngSuite does not have a file for
# PngSuite's x*.png cover bad signatures, bad CRCs, bad IHDR fields and a
# missing IDAT. The rest of clause 4 and clause 11 has no file in the corpus,
# so these are built here: duplicate and misordered IHDR, PLTE and tRNS, a
# palette in a greyscale image, more palette entries than the depth can index,
# an index past the end of the palette, every wrong tRNS length, a tRNS key
# above the bit depth, an unknown CRITICAL chunk, a non-alphabetic chunk type,
# a length with the high bit set, data after IEND, a missing IEND, and an IDAT
# run interrupted by another chunk.
#
# Every one has a correct signature and correct CRC-32s, so only the rule
# under test can catch it, and each asserts the exact rejection reason -- a
# different guard firing would hide the fact that the right one is absent.
#
# Two of them are CONTROLS that must be ACCEPTED, built by the same helper
# with nothing wrong. Without those, every rejection here could be the
# fixture generator emitting a broken IDAT, and the suite would be green for
# a reason that has nothing to do with the rules.
mkdir -p "$D/seq"
nseq=0
nseqtry=0
for name_msg in $(python3 "$R/t/oracle.py" mkseq "$D/seq" | tr " " ":"); do
	name=${name_msg%%:*}
	msg=$(printf '%s' "${name_msg#*:}" | tr ":" " ")
	nseqtry=$((nseqtry+1))
	"$IN" "$D/seq/$name.png" > "$D/out" 2>"$D/err"
	rc=$?
	if [ "$msg" = ACCEPT ]; then
		if [ "$rc" = 0 ] && [ -s "$D/out" ]; then nseq=$((nseq+1))
		else bad "$name: control file rejected ($(cat "$D/err"))"; fi
	elif [ "$rc" != 1 ]; then
		bad "$name: exit $rc, not a clean rejection"
	elif [ -s "$D/out" ]; then
		bad "$name: rejected but wrote to stdout"
	elif grep -qi "$msg" "$D/err"; then
		nseq=$((nseq+1))
	else
		bad "$name: wrong reason: want '$msg', got '$(cat "$D/err")'"
	fi
done
if [ "$nseq" = "$nseqtry" ] && [ "$nseqtry" -ge 29 ]; then ok
else bad "chunk rules: $nseq of $nseqtry"; fi

# -------------------------------- 10. hostile headers must not be believed
# Width x height x bytes-per-pixel is the classic image-decoder overflow, and
# a crafted IHDR is the whole attack: correct signature, correct CRCs, and
# dimensions whose product does not fit the machine. These assert the exact
# rejection, not merely "exit 1", because the wrong guard firing would hide
# the fact that the right one is missing.
mkdir -p "$D/bad"
# The exit status of mkbad is checked, and the number of cases is pinned.
# This is the one section in this file with no count assertion -- every other
# has `WANT_VALID`, `= 50`, `= 48`, `= 8`, `-gt 300`, `-ge 29`. Without one, a
# mkbad that emitted nothing (or crashed, since the redirect hid its status)
# left an empty badlist, ran zero assertions and exited 0: the six crafted
# IHDR rejections that README.md spends a whole section arguing are
# load-bearing would simply not have happened.
if ! python3 "$R/t/oracle.py" mkbad "$D/bad" > "$D/badlist"; then
	bad "oracle.py mkbad failed, so the hostile-header cases did not run"
fi
nbad=0
while read -r name msg; do
	nbad=$((nbad + 1))
	"$IN" "$D/bad/$name.png" > "$D/out" 2>"$D/err"
	rc=$?
	if [ "$rc" != 1 ]; then
		bad "$name: exit $rc, not a clean rejection"
	elif [ -s "$D/out" ]; then
		bad "$name: rejected but wrote to stdout"
	elif ! grep -qi "$msg" "$D/err"; then
		bad "$name: rejected for the wrong reason: $(cat "$D/err")"
	else
		ok
	fi
done < "$D/badlist"
if [ "$nbad" -eq 6 ]; then
	ok
else
	bad "hostile headers: $nbad cases, expected 6"
fi

# ----------------------------------------- 11. the interface it presents
# Cheap, and each one has been wrong in some program at some point.
a=$("$IN" "$S/basn6a08.png" | md5sum)
b=$("$IN" < "$S/basn6a08.png" | md5sum)
[ "$a" = "$b" ] && ok || bad "stdin and a file argument gave different output"
"$IN" -h > "$D/usage" 2>&1
[ $? = 0 ] && [ -s "$D/usage" ] && ok || bad "-h must print usage and exit 0"
"$IN" --nonsense > "$D/out" 2>/dev/null
[ $? = 2 ] && ok || bad "an unknown flag must exit 2, not 0 or 1"
"$IN" "$D/does-not-exist.png" > "$D/out" 2>/dev/null
[ $? = 1 ] && [ ! -s "$D/out" ] && ok || bad "a missing file must exit 1"
# A PAM a third party can read: the header netpbm specifies, and a payload
# exactly WIDTH*HEIGHT*4*(1 or 2) bytes long.
"$IN" "$S/basn2c16.png" > "$D/p.pam"
head -c 64 "$D/p.pam" | grep -q "^P7" && ok || bad "PAM does not start with P7"
exp=$((32 * 32 * 4 * 2))
hdr=$(head -c 200 "$D/p.pam" | grep -abo ENDHDR | cut -d: -f1)
got=$(($(wc -c < "$D/p.pam") - hdr - 7))
[ "$got" = "$exp" ] && ok || bad "PAM payload is $got bytes, want $exp"

printf '\nPngSuite (%s): %d/%d valid decoded, %d/%d corrupt rejected\n' \
	"$MODE" "$nvalid" "$WANT_VALID" "$ncorrupt" "$WANT_CORRUPT"
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
